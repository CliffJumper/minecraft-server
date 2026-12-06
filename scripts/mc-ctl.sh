#!/usr/bin/env bash
# ==============================================================================
# mc-ctl.sh — Local Management CLI for the Azure Minecraft Java Server
# ==============================================================================
# Manages VM lifecycle (start, graceful save + deallocate, tier scaling),
# player whitelist invitations, RCON commands, and Azure Blob backups from your
# local terminal using Azure CLI — with zero public SSH exposure.
# ==============================================================================
set -euo pipefail

RESOURCE_GROUP="${MC_RESOURCE_GROUP:-}"
VM_NAME="${MC_VM_NAME:-}"

declare_tier_sku() {
  case "$1" in
    small)  echo "Standard_D2als_v6" ;;
    medium) echo "Standard_D2as_v6"  ;;
    large)  echo "Standard_D4as_v6"  ;;
    xlarge) echo "Standard_D8as_v6"  ;;
    *)      echo "$1" ;;
  esac
}

sku_to_tier_label() {
  case "$1" in
    Standard_D2als_v6|Standard_B2als_v2) echo "small (2 vCPU / 4 GiB RAM)" ;;
    Standard_D2as_v6|Standard_D2as_v5)   echo "medium (2 vCPU / 8 GiB RAM)" ;;
    Standard_D4as_v6|Standard_D4as_v5)   echo "large (4 vCPU / 16 GiB RAM)" ;;
    Standard_D8as_v6|Standard_D8as_v5)   echo "xlarge (8 vCPU / 32 GiB RAM)" ;;
    *)                                   echo "custom ($1)" ;;
  esac
}

usage() {
  cat <<'EOF'
Usage:
  ./scripts/mc-ctl.sh [-g <resource-group>] [-n <vm-name>] <command> [args]

Environment Variables:
  MC_RESOURCE_GROUP   Default Azure Resource Group name (avoids passing -g every time)
  MC_VM_NAME          Optional Azure VM name (auto-discovered in resource group if omitted)

Commands:
  status                        Show VM power/billing state, size tier, server address, and port status
  start                         Start a deallocated server and wait until Minecraft TCP :25565 is ready
  stop                          Flush world save, push final Blob backup, and deallocate VM ($0 compute billing)
  scale <tier|sku> [--no-start] Resize VM tier (small | medium | large | xlarge | <AzureSKU>) safely
  allow <mc-username>           Invite a friend by adding their Minecraft Java username to the whitelist
  disallow <mc-username>        Remove a Minecraft Java username from the whitelist
  op <mc-username>              Grant Minecraft operator permissions to a player
  deop <mc-username>            Revoke Minecraft operator permissions from a player
  rcon "<command>"              Execute an arbitrary Minecraft RCON command (e.g., "list" or "time set day")
  backup                        Trigger an immediate RCON-coordinated world backup to Azure Blob Storage
  backups                       List world backup archives in Azure Blob Storage (uses Entra login)
  new-world [options]           Back up current world, wipe world dimensions, and generate a fresh world
                                  Options: --seed "<seed>" | --no-backup | -y, --yes
  update-images [options]       Pin/bump container images and Minecraft version on the running VM
                                  (backs up first, pulls, and restarts gracefully)
                                  Options: --mc-image <ref> | --backup-image <ref> | --mc-version <ver>

Examples:
  export MC_RESOURCE_GROUP="rg-minecraft"
  ./scripts/mc-ctl.sh status
  ./scripts/mc-ctl.sh allow Steve
  ./scripts/mc-ctl.sh new-world --seed "-4189766944005902899"
  ./scripts/mc-ctl.sh stop
  ./scripts/mc-ctl.sh scale large
  ./scripts/mc-ctl.sh start
EOF
}

require_az() {
  if ! command -v az >/dev/null 2>&1; then
    echo "Error: Azure CLI ('az') is not installed. Install via 'brew install azure-cli'." >&2
    exit 1
  fi
}

resolve_targets() {
  if [ -z "${RESOURCE_GROUP}" ]; then
    echo "Error: Resource group is required. Pass '-g <resource-group>' or export MC_RESOURCE_GROUP=<name>." >&2
    exit 1
  fi

  if [ -z "${VM_NAME}" ]; then
    VM_NAME="$(az vm list -g "${RESOURCE_GROUP}" --query "[?tags.Workload=='MinecraftServer'].name | [0]" -o tsv)"
    if [ -z "${VM_NAME}" ]; then
      VM_NAME="$(az vm list -g "${RESOURCE_GROUP}" --query "[0].name" -o tsv)"
    fi
    if [ -z "${VM_NAME}" ]; then
      echo "Error: Could not auto-discover a VM in resource group '${RESOURCE_GROUP}'." >&2
      exit 1
    fi
  fi
}

get_power_state() {
  az vm get-instance-view -g "${RESOURCE_GROUP}" -n "${VM_NAME}" \
    --query "instanceView.statuses[?starts_with(code, 'PowerState/')].displayStatus | [0]" -o tsv
}

get_server_fqdn() {
  az network public-ip list -g "${RESOURCE_GROUP}" \
    --query "[?dnsSettings.fqdn!=null].dnsSettings.fqdn | [0]" -o tsv
}

get_server_ip() {
  az network public-ip list -g "${RESOURCE_GROUP}" \
    --query "[?dnsSettings.fqdn!=null].ipAddress | [0]" -o tsv
}

validate_mc_username() {
  local user="$1"
  if [[ ! "${user}" =~ ^[A-Za-z0-9_]{3,16}$ ]]; then
    echo "Error: '${user}' is not a valid Minecraft Java username (3-16 alphanumeric/underscore chars)." >&2
    exit 1
  fi
}

run_vm_script() {
  local script_body="$1"
  local script_b64 output rc
  script_b64="$(printf '%s\n' "${script_body}" | base64 | tr -d '\n')"
  output="$(az vm run-command invoke \
    --resource-group "${RESOURCE_GROUP}" \
    --name "${VM_NAME}" \
    --command-id RunShellScript \
    --scripts "printf '%s' '${script_b64}' | base64 -d | /bin/bash; printf '\n__MC_RC__:%s\n' \"\$?\"" \
    --query "value[0].message" -o tsv)"
  rc="$(printf '%s\n' "${output}" | sed -n 's/^__MC_RC__:\([0-9][0-9]*\)$/\1/p' | tail -n 1)"
  printf '%s\n' "${output}" | grep -v '^__MC_RC__:' || true
  if [ -n "${rc}" ] && [ "${rc}" -ne 0 ]; then
    return "${rc}"
  fi
}

vm_ensure_backup_config_snippet() {
  cat <<'EOS'
if [ -f /opt/minecraft/docker-compose.yml ] && ! grep -q 'RCLONE_CONFIG_AZURE_NO_CHECK_CONTAINER' /opt/minecraft/docker-compose.yml; then
  echo "[mc-ctl] Updating minecraft-backup staging mount and Azure rclone config..."
  mkdir -p /var/lib/minecraft/backups
  chown -R 1000:1000 /var/lib/minecraft/backups
  chmod 0755 /var/lib/minecraft/backups
  python3 - <<'PY'
import re
from pathlib import Path

p = Path('/opt/minecraft/docker-compose.yml')
txt = p.read_text()

txt = re.sub(
    r'^([ \t]*)RCLONE_REMOTE:\s*"azure:([^"]+)"',
    r'\1RCLONE_REMOTE: "azure"\n\1RCLONE_DEST_DIR: "\2"',
    txt,
    flags=re.M,
)

if 'RCLONE_CONFIG_AZURE_NO_CHECK_CONTAINER' not in txt:
    txt = re.sub(
        r'^([ \t]*)(RCLONE_CONFIG_AZURE_MSI_CLIENT_ID:\s*"[^"]+")',
        r'\1\2\n\1RCLONE_CONFIG_AZURE_NO_CHECK_CONTAINER: "true"',
        txt,
        flags=re.M,
    )

txt = re.sub(r'PRUNE_BACKUPS_DAYS:\s*"[^"]+"', 'PRUNE_BACKUPS_DAYS: "2"', txt)

if '/var/lib/minecraft/backups:/backups' not in txt:
    txt = re.sub(
        r'^([ \t]*)-\s*/var/lib/minecraft/data:/data:ro\s*$',
        r'\1- /var/lib/minecraft/data:/data:ro\n\1- /var/lib/minecraft/backups:/backups',
        txt,
        flags=re.M,
    )

p.write_text(txt)
PY
  docker compose --project-directory /opt/minecraft up -d backup
  sleep 2
fi
EOS
}

wait_for_mc_port() {
  local host="$1"
  echo "Waiting for Minecraft Java Server (${host}:25565) to finish booting and loading spawn chunks..."
  for i in $(seq 1 60); do
    if nc -z -G 3 "${host}" 25565 >/dev/null 2>&1 || nc -z -w 3 "${host}" 25565 >/dev/null 2>&1; then
      echo "Server is ONLINE! Connect in Minecraft Multiplayer at: ${host}:25565"
      return 0
    fi
    printf '.'
    sleep 5
  done
  echo ""
  echo "Note: VM started, but TCP 25565 is still initializing (first boot downloads Docker + PaperMC and takes ~3-5 minutes)."
}

cmd_status() {
  resolve_targets
  local power_state vm_size fqdn ip tier_desc port_state
  power_state="$(get_power_state)"
  vm_size="$(az vm show -g "${RESOURCE_GROUP}" -n "${VM_NAME}" --query "hardwareProfile.vmSize" -o tsv)"
  fqdn="$(get_server_fqdn)"
  ip="$(get_server_ip)"
  tier_desc="$(sku_to_tier_label "${vm_size}")"

  port_state="Offline"
  if [ "${power_state}" = "VM running" ] && [ -n "${fqdn}" ]; then
    if nc -z -G 2 "${fqdn}" 25565 >/dev/null 2>&1 || nc -z -w 2 "${fqdn}" 25565 >/dev/null 2>&1; then
      port_state="Accepting Players (:25565 open)"
    else
      port_state="Starting / Loading World..."
    fi
  fi

  echo "=========================================================="
  echo " Azure Minecraft Server Status"
  echo "=========================================================="
  echo " Resource Group : ${RESOURCE_GROUP}"
  echo " VM Name        : ${VM_NAME}"
  echo " Power State    : ${power_state} $( [ "${power_state}" = "VM deallocated" ] && echo '(Compute billing PAUSED)' || true )"
  echo " VM Size / Tier : ${tier_desc} [${vm_size}]"
  echo " Server Address : ${fqdn}:25565"
  echo " Public IPv4    : ${ip}"
  echo " Game Port      : ${port_state}"
  echo "=========================================================="
}

cmd_start() {
  resolve_targets
  local power_state fqdn
  power_state="$(get_power_state)"
  if [ "${power_state}" = "VM running" ]; then
    echo "VM '${VM_NAME}' is already running."
  else
    echo "Starting VM '${VM_NAME}' in '${RESOURCE_GROUP}'..."
    az vm start -g "${RESOURCE_GROUP}" -n "${VM_NAME}"
  fi

  fqdn="$(get_server_fqdn)"
  if [ -n "${fqdn}" ]; then
    wait_for_mc_port "${fqdn}"
  fi
}

cmd_stop() {
  resolve_targets
  local power_state
  power_state="$(get_power_state)"

  if [ "${power_state}" = "VM deallocated" ]; then
    echo "VM '${VM_NAME}' is already stopped and deallocated (compute billing is paused)."
    return 0
  fi

  if [ "${power_state}" = "VM running" ]; then
    echo "Saving Minecraft world, flushing chunks, and uploading backup to Azure Blob Storage..."
    run_vm_script "$(vm_ensure_backup_config_snippet)
/usr/local/bin/mc-graceful-stop.sh" || echo "Warning: graceful stop script returned non-zero; proceeding with VM deallocation."
  fi

  echo "Deallocating VM '${VM_NAME}' so compute billing drops to \$0/hr..."
  az vm deallocate -g "${RESOURCE_GROUP}" -n "${VM_NAME}"
  echo "Done! VM '${VM_NAME}' is deallocated and world state is safely preserved."
}

cmd_scale() {
  if [ $# -lt 1 ]; then
    echo "Error: Missing target tier or VM SKU. Example: ./scripts/mc-ctl.sh scale large" >&2
    exit 1
  fi

  local target_input="$1"
  shift
  local no_start="false"
  if [ "${1:-}" = "--no-start" ]; then
    no_start="true"
  fi

  resolve_targets
  local target_sku current_sku was_running power_state
  target_sku="$(declare_tier_sku "${target_input}")"
  current_sku="$(az vm show -g "${RESOURCE_GROUP}" -n "${VM_NAME}" --query "hardwareProfile.vmSize" -o tsv)"
  power_state="$(get_power_state)"
  was_running="false"

  if [ "${current_sku}" = "${target_sku}" ]; then
    echo "VM '${VM_NAME}' is already sized at ${target_sku} ($(sku_to_tier_label "${target_sku}"))."
    return 0
  fi

  if [ "${power_state}" != "VM deallocated" ]; then
    was_running="true"
    echo "VM is currently active (${power_state}). Saving world and deallocating before cross-tier resize..."
    cmd_stop
  fi

  echo "Resizing '${VM_NAME}' from ${current_sku} -> ${target_sku} ($(sku_to_tier_label "${target_sku}"))..."
  az vm resize -g "${RESOURCE_GROUP}" -n "${VM_NAME}" --size "${target_sku}" -o none
  echo "Resize complete! JVM heap will automatically re-tune on next boot."

  if [ "${was_running}" = "true" ] && [ "${no_start}" = "false" ]; then
    cmd_start
  fi
}

cmd_rcon() {
  if [ $# -lt 1 ]; then
    echo "Error: Provide an RCON command string, e.g. ./scripts/mc-ctl.sh rcon \"list\"" >&2
    exit 1
  fi
  resolve_targets
  local power_state encoded_cmd
  power_state="$(get_power_state)"
  if [ "${power_state}" != "VM running" ]; then
    echo "Error: VM '${VM_NAME}' is '${power_state}'. Start it first with './scripts/mc-ctl.sh start'." >&2
    exit 1
  fi

  encoded_cmd="$(printf '%s' "$*" | base64 | tr -d '\n')"
  run_vm_script "CMD=\$(echo '${encoded_cmd}' | base64 -d); docker exec minecraft-server rcon-cli \"\${CMD}\""
}

cmd_backup() {
  resolve_targets
  local power_state
  power_state="$(get_power_state)"
  if [ "${power_state}" != "VM running" ]; then
    echo "Error: VM '${VM_NAME}' must be running to trigger a live RCON backup." >&2
    exit 1
  fi
  echo "Triggering immediate RCON-coordinated world backup to Azure Blob Storage..."
  run_vm_script "set -euo pipefail
$(vm_ensure_backup_config_snippet)
docker exec minecraft-backup backup now"
}

cmd_backups() {
  if [ -z "${RESOURCE_GROUP}" ]; then
    echo "Error: Resource group is required (-g <resource-group> or MC_RESOURCE_GROUP)." >&2
    exit 1
  fi
  local storage_account
  storage_account="${MC_STORAGE_ACCOUNT:-$(az storage account list -g "${RESOURCE_GROUP}" --query "[?tags.Workload=='MinecraftServer'].name | [0]" -o tsv)}"
  if [ -z "${storage_account}" ]; then
    storage_account="$(az storage account list -g "${RESOURCE_GROUP}" --query "[0].name" -o tsv)"
  fi
  if [ -z "${storage_account}" ]; then
    echo "Error: Could not find a backup Storage Account in '${RESOURCE_GROUP}'." >&2
    exit 1
  fi

  echo "Backups in Storage Account '${storage_account}' (container: backups):"
  az storage blob list \
    --account-name "${storage_account}" \
    --container-name backups \
    --auth-mode login \
    --query "[].{Name:name, SizeMiB:properties.contentLength, LastModified:properties.lastModified}" \
    -o table
}

cmd_new_world() {
  local seed=""
  local skip_backup="false"
  local auto_yes="false"

  while [ $# -gt 0 ]; do
    case "$1" in
      --seed)
        if [ $# -lt 2 ]; then
          echo "Error: --seed requires a value (e.g., --seed \"12345\")." >&2
          exit 1
        fi
        seed="$2"
        shift 2
        ;;
      --no-backup)
        skip_backup="true"
        shift
        ;;
      -y|--yes)
        auto_yes="true"
        shift
        ;;
      *)
        echo "Error: Unknown option for new-world: '$1'" >&2
        echo "Usage: ./scripts/mc-ctl.sh new-world [--seed \"<seed>\"] [--no-backup] [-y|--yes]" >&2
        exit 1
        ;;
    esac
  done

  resolve_targets
  local power_state fqdn seed_b64 confirm
  power_state="$(get_power_state)"
  if [ "${power_state}" != "VM running" ]; then
    echo "Error: VM '${VM_NAME}' is '${power_state}'. Start it first with './scripts/mc-ctl.sh start'." >&2
    exit 1
  fi

  if [ "${auto_yes}" != "true" ]; then
    echo "WARNING: This will delete the active Overworld, Nether, and End on '${VM_NAME}' (${RESOURCE_GROUP})"
    echo "         while preserving your whitelist, ops, and plugins/mods."
    if [ "${skip_backup}" = "true" ]; then
      echo "         Pre-wipe Azure Blob backup: SKIPPED (--no-backup)"
    else
      echo "         Pre-wipe Azure Blob backup: ENABLED"
    fi
    if [ -n "${seed}" ]; then
      echo "         New world seed            : ${seed}"
    else
      echo "         New world seed            : <random>"
    fi
    printf "Proceed with generating a new world? [y/N]: "
    read -r confirm
    case "${confirm}" in
      [yY]|[yY][eE][sS]) ;;
      *)
        echo "Aborted."
        exit 0
        ;;
    esac
  fi

  seed_b64="$(printf '%s' "${seed}" | base64 | tr -d '\n')"

  if [ "${skip_backup}" != "true" ]; then
    echo "Backing up current world to Azure Blob Storage before wiping..."
    run_vm_script "set -euo pipefail
$(vm_ensure_backup_config_snippet)
if docker ps --format '{{.Names}}' | grep -qx 'minecraft-server'; then
  docker exec minecraft-server rcon-cli 'say [Server] Backing up and generating a new world...' || true
  docker exec minecraft-server rcon-cli save-all flush || true
fi
docker exec minecraft-backup backup now"
  fi

  echo "Stopping Minecraft container, clearing world dimensions, and restarting with fresh world..."
  run_vm_script "set -euo pipefail
NEW_SEED=\$(printf '%s' '${seed_b64}' | base64 -d)
docker compose --project-directory /opt/minecraft stop mc || true
rm -rf /var/lib/minecraft/data/world \
       /var/lib/minecraft/data/world_nether \
       /var/lib/minecraft/data/world_the_end

PROPS=/var/lib/minecraft/data/server.properties
if [ -f \"\${PROPS}\" ]; then
  grep -v '^level-seed=' \"\${PROPS}\" > \"\${PROPS}.tmp\" || true
  printf 'level-seed=%s\n' \"\${NEW_SEED}\" >> \"\${PROPS}.tmp\"
  mv \"\${PROPS}.tmp\" \"\${PROPS}\"
  chown 1000:1000 \"\${PROPS}\"
elif [ -n \"\${NEW_SEED}\" ]; then
  mkdir -p /var/lib/minecraft/data
  printf 'level-seed=%s\n' \"\${NEW_SEED}\" > \"\${PROPS}\"
  chown -R 1000:1000 /var/lib/minecraft/data
fi

systemctl reset-failed minecraft.service || true
systemctl restart minecraft.service"

  fqdn="$(get_server_fqdn)"
  if [ -n "${fqdn}" ]; then
    wait_for_mc_port "${fqdn}"
  fi
}

validate_image_ref() {
  local ref="$1" repo="$2"
  # Require an explicit, immutable-style tag (never :latest), optionally digest-pinned
  if [[ ! "${ref}" =~ ^${repo}:[A-Za-z0-9][A-Za-z0-9._-]{0,127}(@sha256:[a-f0-9]{64})?$ ]] || [[ "${ref}" =~ :latest(@|$) ]]; then
    echo "Error: '${ref}' must look like ${repo}:<release-tag>[@sha256:<64-hex>] and must not be :latest." >&2
    exit 1
  fi
}

cmd_update_images() {
  local mc_image="" backup_image="" mc_version=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --mc-image)     [ $# -ge 2 ] || { echo "Error: --mc-image requires a value." >&2; exit 1; }; mc_image="$2"; shift 2 ;;
      --backup-image) [ $# -ge 2 ] || { echo "Error: --backup-image requires a value." >&2; exit 1; }; backup_image="$2"; shift 2 ;;
      --mc-version)   [ $# -ge 2 ] || { echo "Error: --mc-version requires a value." >&2; exit 1; }; mc_version="$2"; shift 2 ;;
      *) echo "Error: Unknown option for update-images: '$1'" >&2; exit 1 ;;
    esac
  done

  if [ -z "${mc_image}${backup_image}${mc_version}" ]; then
    echo "Error: Provide at least one of --mc-image, --backup-image, --mc-version." >&2
    exit 1
  fi
  [ -z "${mc_image}" ] || validate_image_ref "${mc_image}" "itzg/minecraft-server"
  [ -z "${backup_image}" ] || validate_image_ref "${backup_image}" "itzg/mc-backup"
  if [ -n "${mc_version}" ] && [[ ! "${mc_version}" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]]; then
    echo "Error: --mc-version must be an explicit release such as 26.3 or 26.3.1 (not LATEST/SNAPSHOT)." >&2
    exit 1
  fi

  resolve_targets
  local power_state
  power_state="$(get_power_state)"
  if [ "${power_state}" != "VM running" ]; then
    echo "Error: VM '${VM_NAME}' is '${power_state}'. Start it first with './scripts/mc-ctl.sh start'." >&2
    exit 1
  fi

  echo "Backing up world, pinning images/version, pulling, and restarting gracefully..."
  run_vm_script "set -euo pipefail
$(vm_ensure_backup_config_snippet)
docker exec minecraft-backup backup now
MC_IMAGE='${mc_image}' BACKUP_IMAGE='${backup_image}' MC_VERSION='${mc_version}' python3 - <<'PY2'
import os, re
from pathlib import Path
p = Path('/opt/minecraft/docker-compose.yml')
t = p.read_text()
def pin(pattern, value):
    global t
    t, n = re.subn(pattern, lambda m: m.group(1) + value, t, flags=re.M)
    if n != 1:
        raise SystemExit('expected exactly one match for ' + pattern)
if os.environ['MC_IMAGE']:
    pin(r'^(\s*image:\s*)\S*itzg/minecraft-server\S*\s*$', os.environ['MC_IMAGE'])
if os.environ['BACKUP_IMAGE']:
    pin(r'^(\s*image:\s*)\S*itzg/mc-backup\S*\s*$', os.environ['BACKUP_IMAGE'])
if os.environ['MC_VERSION']:
    pin(r'^(\s*VERSION:\s*)\"[^\"]*\"\s*$', '\"' + os.environ['MC_VERSION'] + '\"')
p.write_text(t)
PY2
grep -nE 'image:|^ *VERSION:' /opt/minecraft/docker-compose.yml
docker compose --project-directory /opt/minecraft pull
systemctl restart minecraft.service"

  local fqdn
  fqdn="$(get_server_fqdn)"
  if [ -n "${fqdn}" ]; then
    wait_for_mc_port "${fqdn}"
  fi
}

# Parse global options
while [ $# -gt 0 ]; do
  case "$1" in
    -g|--resource-group)
      RESOURCE_GROUP="$2"
      shift 2
      ;;
    -n|--vm-name)
      VM_NAME="$2"
      shift 2
      ;;
    -h|--help|help)
      usage
      exit 0
      ;;
    *)
      break
      ;;
  esac
done

if [ $# -lt 1 ]; then
  usage
  exit 1
fi

require_az
SUBCOMMAND="$1"
shift

case "${SUBCOMMAND}" in
  status)
    cmd_status
    ;;
  start)
    cmd_start
    ;;
  stop)
    cmd_stop
    ;;
  scale)
    cmd_scale "$@"
    ;;
  allow)
    [ $# -eq 1 ] || { echo "Usage: ./scripts/mc-ctl.sh allow <mc-username>" >&2; exit 1; }
    validate_mc_username "$1"
    cmd_rcon "whitelist add $1"
    cmd_rcon "whitelist reload"
    ;;
  disallow)
    [ $# -eq 1 ] || { echo "Usage: ./scripts/mc-ctl.sh disallow <mc-username>" >&2; exit 1; }
    validate_mc_username "$1"
    cmd_rcon "whitelist remove $1"
    cmd_rcon "whitelist reload"
    ;;
  op)
    [ $# -eq 1 ] || { echo "Usage: ./scripts/mc-ctl.sh op <mc-username>" >&2; exit 1; }
    validate_mc_username "$1"
    cmd_rcon "op $1"
    ;;
  deop)
    [ $# -eq 1 ] || { echo "Usage: ./scripts/mc-ctl.sh deop <mc-username>" >&2; exit 1; }
    validate_mc_username "$1"
    cmd_rcon "deop $1"
    ;;
  rcon)
    cmd_rcon "$@"
    ;;
  backup)
    cmd_backup
    ;;
  backups)
    cmd_backups
    ;;
  new-world|reset-world)
    cmd_new_world "$@"
    ;;
  update-images)
    cmd_update_images "$@"
    ;;
  *)
    echo "Unknown command: ${SUBCOMMAND}" >&2
    usage
    exit 1
    ;;
esac
