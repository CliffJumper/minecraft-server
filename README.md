# Azure Minecraft Server (Java Edition) — Bicep Infrastructure

Production-grade Azure Bicep templates and local operational tooling to stand up a secure, resizable, state-preserving **Minecraft Java Edition** server on Ubuntu 24.04 LTS.

## Key Features

- **Zero Public SSH Exposure**: Port `22` is **never** open to the public Internet. Private SSH access uses **Azure Bastion (`Developer` SKU — free in supported regions)** via Azure's internal platform IP (`168.63.129.16/32`), while day-to-day server operations run from your local terminal via [`scripts/mc-ctl.sh`](./scripts/mc-ctl.sh).
- **Two-Layer Player Security**:
  - **In-Game Whitelist + Mojang Auth**: `ONLINE_MODE=TRUE`, `ENABLE_WHITELIST=TRUE`, and `ENFORCE_WHITELIST=TRUE` ensure only invited friends can join.
  - **Optional Network IP Allowlist**: Restrict TCP `25565` in the Azure NSG via `allowedPlayerCidrs` or leave `['*']` so invited friends on residential dynamic IPs don't get locked out when their ISP rotates IPs.
- **Permanent Address for Friends**: Static Standard Public IP paired with an Azure DNS hostname (`<dnsLabelPrefix>.<region>.cloudapp.azure.com`) that stays constant across stop, deallocate, and resize cycles.
- **Stop Billing While Preserving World State**:
  - World saves live on a dedicated **Premium SSD Managed Data Disk** (`/var/lib/minecraft`) configured with `deleteOption: 'Detach'` and `caching: 'None'` for crash-safe chunk durability.
  - Stopping via `./scripts/mc-ctl.sh stop` (or the daily **Auto-Shutdown Safety Net**) flushes chunks via RCON, uploads a fresh backup to Azure Blob Storage, and **deallocates** the VM so hourly compute billing drops to **\$0.00/hr**.
- **Seamless Multi-Tier VM Scaling**:
  - Preset tiers (`small`, `medium`, `large`, `xlarge`) all use **diskless, NVMe + Premium-SSD-capable (`s`) x64 AMD EPYC Genoa `Dv6` SKUs** with Accelerated Networking enabled, avoiding Azure's temp-disk and controller boundary resize errors.
  - On every boot, `mc-prepare-env.sh` automatically inspects VM RAM and tunes the JVM heap (`75%` of RAM with Aikar's G1GC flags)—no manual config edits after resizing.
- **Keyless Azure Blob Storage Backups**:
  - `itzg/mc-backup` coordinates RCON `save-off` / `save-all flush` / `save-on` and streams `.tar.zst` archives to Azure Blob Storage using `rclone` with **User-Assigned Managed Identity** (`allowSharedKeyAccess: false`, zero storage keys on disk).

---

## VM Sizing Tiers

| `vmTier` | Azure VM SKU | vCPU / RAM | Auto-Tuned JVM Heap | Recommended Players | Est. Running Compute Cost* |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `small` | `Standard_D2als_v6` | 2 vCPU / 4 GiB | ~2.5 GiB | 1–5 players | ~\$0.080/hr |
| `medium` | `Standard_D2as_v6` | 2 vCPU / 8 GiB | ~6.0 GiB | 5–12 players | ~\$0.096/hr |
| `large` | `Standard_D4as_v6` | 4 vCPU / 16 GiB | ~12.0 GiB | 12–25 players | ~\$0.192/hr |
| `xlarge` | `Standard_D8as_v6` | 8 vCPU / 32 GiB | ~24.0 GiB | 25+ / modpacks | ~\$0.384/hr |
| `custom` | `customVmSize` | Custom | Auto (`75%` RAM) | Custom | Varies |

*\*When deallocated (`./scripts/mc-ctl.sh stop`), VM compute charges are **\$0.00/hr**. Only storage + static IP remain (~\$8–\$11/month for a 32 GiB Premium SSD + OS disk + Static IP + Blob backups).*

---

## Prerequisites

1. **Azure CLI** (`brew install azure-cli`) signed into your Azure subscription:
   ```bash
   az login
   az account set --subscription "<YOUR_SUBSCRIPTION_ID_OR_NAME>"
   az provider register --namespace Microsoft.Compute --wait
   az provider register --namespace Microsoft.DevTestLab --wait
   ```
2. **An SSH keypair** on your local machine (used when connecting through Azure Bastion):
   ```bash
   # Generate an Ed25519 keypair if you don't already have one:
   ssh-keygen -t ed25519 -C "minecraft-admin" -f ~/.ssh/id_ed25519
   ```

---

## Quick Start Deployment

### 1. Configure Parameters
[`infra/main.bicepparam`](./infra/main.bicepparam) is a committed template with neutral values. Copy it to a gitignored personal file and edit that:
```bash
cp infra/main.bicepparam infra/main.local.bicepparam
```
Settings to review:
- `location`: Configured as `'northcentralus'` (which supports the free Azure Bastion `Developer` SKU; other North American `Developer`-supported regions include `'westus'`, `'westcentralus'`, and `'canadacentral'`. For any other region, set `bastionSku = 'Basic'` or `'Standard'`).
- `opsUsers` / `whitelistedUsers`: Add your Minecraft Java username and any friends you want pre-invited.
- `autoShutdownTime` & `autoShutdownTimeZone`: Daily safety-net deallocation schedule (template default `0200` `UTC`).

### 2. Deploy with Azure CLI
```bash
export MC_RESOURCE_GROUP="rg-minecraft"
export MC_LOCATION="northcentralus"
export MC_SSH_PUBLIC_KEY="$(cat ~/.ssh/id_ed25519.pub)"   # required — deployment fails if unset

# 1. Create the Resource Group
az group create --name "${MC_RESOURCE_GROUP}" --location "${MC_LOCATION}"

# 2. Deploy the Bicep stack
az deployment group create \
  --resource-group "${MC_RESOURCE_GROUP}" \
  --template-file infra/main.bicep \
  --parameters infra/main.local.bicepparam
```

At the end of the deployment (~2–3 minutes for Azure resources, plus ~3 minutes on first boot for `cloud-init` to install Docker and download PaperMC), Bicep outputs `minecraftServerAddress` (for example, `mc-a1b2c3d4.northcentralus.cloudapp.azure.com:25565`).

---

## Day-to-Day Operations (`scripts/mc-ctl.sh`)

Set `MC_RESOURCE_GROUP` in your terminal session (or pass `-g <rg-name>`):

```bash
export MC_RESOURCE_GROUP="rg-minecraft"
```

### Check Server Status & Address
```bash
./scripts/mc-ctl.sh status
```

### Invite or Remove Friends (Whitelist)
```bash
# Invite a friend by their Minecraft Java username:
./scripts/mc-ctl.sh allow FriendUsername

# Grant operator status to yourself or a trusted admin:
./scripts/mc-ctl.sh op YourUsername

# Remove a player from the whitelist:
./scripts/mc-ctl.sh disallow FriendUsername
```
Share the `Server Address` shown by `./scripts/mc-ctl.sh status` (`<fqdn>:25565`) with your invited friends—they enter it in **Minecraft: Java Edition -> Multiplayer -> Add Server**.

### Shutdown (Save State & Pause Compute Billing)
```bash
./scripts/mc-ctl.sh stop
```
This flushes all world chunks via RCON, uploads a fresh `.tar.zst` backup to Azure Blob Storage, cleanly stops the container, and runs `az vm deallocate` so compute billing drops to \$0/hr.

### Restore / Start Back Up Later
```bash
./scripts/mc-ctl.sh start
```
Boots the VM back up on the exact same DNS hostname and IP, mounts the persistent world disk, and polls TCP `25565` until the server is ready for players.

### Scale Between Smaller & Larger VM Sizes
Scale up before a big weekend session, and scale back down afterward:
```bash
# Scale up to 4 vCPU / 16 GiB RAM (saves & deallocates if running, resizes, and restarts with ~12 GiB JVM heap):
./scripts/mc-ctl.sh scale large

# Or resize while keeping the server stopped/deallocated until later:
./scripts/mc-ctl.sh scale small --no-start
```
*(You can also scale declaratively by changing `vmTier` in `infra/main.local.bicepparam` and re-running `az deployment group create`.)*

### Respawn / Generate a Brand-New World
Back up the current world to Azure Blob Storage, wipe `world`, `world_nether`, and `world_the_end` (preserving your whitelist, ops, and plugins/mods), and generate a fresh world:
```bash
# Generate a new random world (prompts for confirmation and backs up current world first):
./scripts/mc-ctl.sh new-world

# Generate a new world with a specific seed:
./scripts/mc-ctl.sh new-world --seed "-4189766944005902899"

# Skip confirmation and pre-wipe backup:
./scripts/mc-ctl.sh new-world --no-backup --yes
```

### Pinned Versions & Upgrades
Container images and the Minecraft version are pinned (never `:latest` / `LATEST`) so a restart can't pull unreviewed code or upgrade your world. A world upgrade can't be undone: an older server can't open a world that a newer one has saved.

Pins live in `infra/main.local.bicepparam` (template: [`main.bicepparam`](./infra/main.bicepparam)) (`mcVersion`, `mcServerImage`, `mcBackupImage`) and apply to **new** deployments. Azure doesn't re-run cloud-init on an existing VM, so bump a running server with:
```bash
# Takes a Blob backup first, rewrites the pins, pulls, and restarts gracefully:
./scripts/mc-ctl.sh update-images \
  --mc-image itzg/minecraft-server:<release> \
  --backup-image itzg/mc-backup:<release> \
  --mc-version <x.y[.z]>
```
Then update `main.local.bicepparam` (and the template, if you want the new default) to the same values so a rebuild matches.

Before bumping, read the release notes ([minecraft-server](https://github.com/itzg/docker-minecraft-server/releases), [mc-backup](https://github.com/itzg/docker-mc-backup/releases)) and confirm your server type (e.g., Paper) supports the new Minecraft version.

**Optional digest pinning.** A tag can be re-pointed by its publisher, but a digest can't. To pin exactly what you tested:
```bash
docker buildx imagetools inspect itzg/minecraft-server:<release> --format '{{json .Manifest.Digest}}'
```
Then use `itzg/minecraft-server:<release>@sha256:<digest>`. Do the same for `itzg/mc-backup`.

---

## Private SSH Access (Zero Public Port 22)

When you want an interactive Linux shell on the VM:
1. Open the **Azure Portal** -> navigate to your VM (`mc-mc-vm`) in `rg-minecraft`.
2. Click **Connect** -> **Bastion**.
3. Set **Authentication Type** to **SSH Private Key from Local File**, enter username `mcadmin`, select `~/.ssh/id_ed25519`, and click **Connect**.

Useful commands once inside the VM:
```bash
# Follow live Minecraft server logs:
docker logs -f minecraft-server

# Open an interactive RCON console:
docker exec -it minecraft-server rcon-cli

# Inspect systemd status & auto-calculated JVM heap:
systemctl status minecraft.service
cat /var/lib/minecraft/config/runtime.env
```

---

## Managing & Restoring Backups

### Trigger or List Backups from Your Mac
```bash
# Trigger an immediate live backup:
./scripts/mc-ctl.sh backup

# List backups stored in Azure Blob Storage:
# (Note: requires 'Storage Blob Data Reader' or 'Contributor' assigned to your Azure user account)
./scripts/mc-ctl.sh backups
```

### Restoring a Backup Archive on the VM
1. Connect to the VM via **Azure Bastion** in the Azure Portal.
2. Stop the server container while keeping the VM running:
   ```bash
   sudo docker compose --project-directory /opt/minecraft stop mc
   ```
3. List and copy the desired `.tar.zst` archive from Azure Blob Storage using the `minecraft-backup` container's built-in Managed Identity config:
   ```bash
   docker exec minecraft-backup rclone ls azure:backups
   docker exec minecraft-backup rclone copy "azure:backups/<archive-name>.tar.zst" /tmp
   docker cp "minecraft-backup:/tmp/<archive-name>.tar.zst" /tmp/restore.tar.zst
   ```
4. Replace `/var/lib/minecraft/data` and start the server back up:
   ```bash
   sudo mv /var/lib/minecraft/data /var/lib/minecraft/data.bak.$(date +%s)
   sudo mkdir -p /var/lib/minecraft/data
   sudo tar --zstd -xf /tmp/restore.tar.zst -C /var/lib/minecraft/data
   sudo chown -R 1000:1000 /var/lib/minecraft/data
   sudo systemctl restart minecraft.service
   ```

---

## Secret Scanning
A [gitleaks](https://github.com/gitleaks/gitleaks) pre-commit hook blocks commits containing secrets. Enable it once per clone:
```bash
brew install pre-commit
pre-commit install
pre-commit run --all-files   # optional: scan the whole tree now
```
Personal values belong in `infra/*.local.bicepparam`, which is gitignored.

---

## Repository Structure

```text
.
├── .pre-commit-config.yaml         # gitleaks secret scan on every commit
├── bicepconfig.json                 # Bicep analyzer & security linter rules
├── README.md                        # Deployment & operations guide
├── infra/
│   ├── main.bicep                   # Entrypoint orchestrating network, storage, and compute
│   ├── main.bicepparam              # Parameter template (neutral values; copy to main.local.bicepparam)
│   ├── modules/
│   │   ├── compute.bicep            # Trusted Launch Ubuntu 24.04 VM, Data Disk, Auto-Shutdown
│   │   ├── network.bicep            # VNet, NSG, Static Public IP + DNS, Azure Bastion
│   │   └── storage.bicep            # User-Assigned MI, keyless Storage Account, RBAC, Lifecycle
│   └── scripts/
│       └── cloud-init.yaml          # Idempotent disk formatting, Docker, dynamic RAM, systemd
└── scripts/
    └── mc-ctl.sh                    # Local CLI helper (status, start, stop, scale, allow, backup, update-images)
```
