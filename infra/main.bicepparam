using './main.bicep'

// TEMPLATE — committed with neutral values. Copy to main.local.bicepparam (gitignored)
// for your personal settings:  cp infra/main.bicepparam infra/main.local.bicepparam

// ============================================================================
// Core Azure & Region Settings
// ============================================================================
// Tip: 'westus', 'westcentralus', 'northcentralus', and 'canadacentral' support
// the free Azure Bastion Developer SKU. If deploying to another region, set
// bastionSku = 'Basic' or 'Standard'.
param location = 'northcentralus'
param namePrefix = 'mc'

// Optional friendly DNS prefix -> <dnsLabelPrefix>.<location>.cloudapp.azure.com
// Leave '' to auto-generate a globally unique hostname.
param dnsLabelPrefix = ''

// ============================================================================
// Sizing Tier (Scale Anytime via ./scripts/mc-ctl.sh scale <tier> or redeploy)
// ============================================================================
// 'small'  -> Standard_D2als_v6 (2 vCPU,  4 GiB RAM) - 1-5 players   (~$0.080/hr)
// 'medium' -> Standard_D2as_v6  (2 vCPU,  8 GiB RAM) - 5-12 players  (~$0.096/hr)
// 'large'  -> Standard_D4as_v6  (4 vCPU, 16 GiB RAM) - 12-25 players (~$0.192/hr)
// 'xlarge' -> Standard_D8as_v6  (8 vCPU, 32 GiB RAM) - 25+ players   (~$0.384/hr)
param vmTier = 'small'

// ============================================================================
// Admin SSH & Network Security
// ============================================================================
param adminUsername = 'mcadmin'

// Set MC_SSH_PUBLIC_KEY in your shell before deploying:
//   export MC_SSH_PUBLIC_KEY="$(cat ~/.ssh/id_ed25519.pub)"
// No default on purpose: the build fails loudly if the variable is unset.
param adminSshPublicKey = readEnvironmentVariable('MC_SSH_PUBLIC_KEY')

param bastionSku = 'Developer'

// Leave ['*'] to let invited friends connect from residential dynamic IPs (whitelist is enforced in-game),
// or restrict to explicit friend IPv4 CIDRs, e.g. ['203.0.113.10/32', '198.51.100.42/32'].
param allowedPlayerCidrs = [
  '*'
]

// ============================================================================
// Minecraft Java Server Settings
// ============================================================================
param mcServerType = 'PAPER'

// Pinned versions — bump deliberately after reviewing release notes and taking a backup.
// Upgrades are one-way: an upgraded world cannot be opened by an older server version.
// For digest pinning, append @sha256:<digest> (see README "Pinned Versions & Upgrades").
param mcVersion = '26.3'
param mcServerImage = 'itzg/minecraft-server:2026.10.0@sha256:5a2ab74ae179c11e2dbbce67f307cdcf2c1257b3abb0f654d3a310b3d8ea57da'
param mcBackupImage = 'itzg/mc-backup:2026.9.3@sha256:3ff6a1e8fa15ca4e4440b118676cf58c611a4079d4da8fe792b04a9a13619f16'

// Set your Minecraft Java username and initial friends in main.local.bicepparam:
param opsUsers = []
param whitelistedUsers = []

param difficulty = 'normal'
param maxPlayers = 20
param viewDistance = 10
param motd = 'Welcome to our Azure Minecraft Server!'

// ============================================================================
// State Persistence, Blob Backups & Auto-Shutdown Safety Net
// ============================================================================
param dataDiskSizeGiB = 32
param backupInterval = '6h'
param backupRetentionDays = 14

param enableAutoShutdown = true
param autoShutdownTime = '0200'
param autoShutdownTimeZone = 'UTC' // Windows time zone ID, e.g. 'Eastern Standard Time'
param autoShutdownNotificationEmail = ''
