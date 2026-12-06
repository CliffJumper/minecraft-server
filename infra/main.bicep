targetScope = 'resourceGroup'

@description('Azure region for all resources. Note: Azure Bastion Developer SKU (free) is supported in select regions such as westus, westcentralus, northcentralus, and canadacentral.')
param location string = resourceGroup().location

@description('Short alphanumeric prefix for Azure resource names (2-10 chars).')
@minLength(2)
@maxLength(10)
param namePrefix string = 'mc'

@description('Optional custom DNS label prefix (<dnsLabelPrefix>.<region>.cloudapp.azure.com). Leave empty to generate a unique deterministic label automatically.')
param dnsLabelPrefix string = ''

@description('Preset VM size tier. All preset tiers use diskless, Premium-SSD-capable x64 SKUs so you can scale freely up or down in-place without temp-disk resize errors.')
@allowed([
  'small'
  'medium'
  'large'
  'xlarge'
  'custom'
])
param vmTier string = 'small'

@description('Azure VM SKU used only when vmTier is set to "custom" (prefer diskless NVMe "s"-series v6/v7 SKUs such as Standard_E4as_v6 to maintain seamless cross-tier resizing).')
param customVmSize string = 'Standard_D4as_v6'

@description('Linux administrator username for private SSH via Azure Bastion.')
param adminUsername string = 'mcadmin'

@description('SSH public key (e.g., contents of ~/.ssh/id_ed25519.pub). Password authentication is disabled.')
@secure()
param adminSshPublicKey string

@description('IPv4 CIDRs allowed to connect to Minecraft TCP port 25565. Defaults to ["*"] so invited friends on dynamic home IPs can join while access is gated by the Minecraft whitelist.')
param allowedPlayerCidrs string[] = [
  '*'
]

@description('Azure Bastion SKU for private SSH administration (port 22 is never exposed to the public Internet). Developer is free in supported regions.')
@allowed([
  'Developer'
  'Basic'
  'Standard'
])
param bastionSku string = 'Developer'

@description('Minecraft Java server flavor run by itzg/minecraft-server.')
@allowed([
  'PAPER'
  'VANILLA'
  'FABRIC'
  'NEOFORGE'
])
param mcServerType string = 'PAPER'

@description('Pinned Minecraft game version (e.g., 26.3). Avoid LATEST so restarts never trigger an unreviewed world upgrade.')
param mcVersion string = '26.3'

@description('Pinned itzg/minecraft-server container image (release tag, optionally with @sha256 digest). Never use :latest.')
param mcServerImage string = 'itzg/minecraft-server:2026.10.0'

@description('Pinned itzg/mc-backup container image (release tag, optionally with @sha256 digest). Never use :latest.')
param mcBackupImage string = 'itzg/mc-backup:2026.9.3'

@description('Initial Minecraft usernames allowed to join (additional friends can be invited anytime via ./scripts/mc-ctl.sh allow <username>).')
param whitelistedUsers string[] = []

@description('Initial Minecraft operator (admin) usernames.')
param opsUsers string[] = []

@description('Minecraft world difficulty.')
@allowed([
  'peaceful'
  'easy'
  'normal'
  'hard'
])
param difficulty string = 'normal'

@description('Maximum concurrent players.')
@minValue(1)
@maxValue(200)
param maxPlayers int = 20

@description('Server chunk view distance (4-32).')
@minValue(4)
@maxValue(32)
param viewDistance int = 10

@description('Server Message of the Day shown in the Multiplayer menu.')
param motd string = 'Welcome to our Azure Minecraft Server!'

@description('Size in GiB of the persistent Premium SSD Managed Data Disk storing world saves.')
@minValue(16)
@maxValue(1024)
param dataDiskSizeGiB int = 32

@description('Interval between automatic RCON-coordinated backups to Azure Blob Storage (e.g., 6h, 12h, 24h).')
param backupInterval string = '6h'

@description('Number of days to retain automated world backups in Azure Blob Storage.')
@minValue(1)
@maxValue(365)
param backupRetentionDays int = 14

@description('Enable daily automatic VM deallocation safety net so compute billing stops if everyone forgets to shut down.')
param enableAutoShutdown bool = true

@description('Daily 24-hour auto-shutdown time in HHmm format (e.g., 0200 for 2:00 AM).')
param autoShutdownTime string = '0200'

@description('Windows time zone ID for auto-shutdown (e.g., Eastern Standard Time, Central Standard Time, Pacific Standard Time, UTC).')
param autoShutdownTimeZone string = 'Eastern Standard Time'

@description('Optional email address notified 30 minutes before scheduled daily auto-shutdown.')
param autoShutdownNotificationEmail string = ''

@description('Additional resource tags.')
param tags object = {}

var uniqueSuffix = uniqueString(resourceGroup().id)
var effectiveDnsLabel = !empty(dnsLabelPrefix) ? dnsLabelPrefix : '${toLower(namePrefix)}-${take(uniqueSuffix, 8)}'

// Diskless + Premium-SSD-capable ('s') NVMe x64 AMD EPYC Genoa v6 SKUs guarantee error-free in-place resizing
var vmTierSizeMap = {
  small: 'Standard_D2als_v6' // 2 vCPU,  4 GiB RAM (~2.5 GiB JVM Heap) - 1-5 players
  medium: 'Standard_D2as_v6' // 2 vCPU,  8 GiB RAM (~6.0 GiB JVM Heap) - 5-12 players
  large: 'Standard_D4as_v6'  // 4 vCPU, 16 GiB RAM (~12.0 GiB JVM Heap) - 12-25 players
  xlarge: 'Standard_D8as_v6' // 8 vCPU, 32 GiB RAM (~24.0 GiB JVM Heap) - 25+ players / heavy mods
  custom: customVmSize
}

var selectedVmSize = vmTierSizeMap[vmTier]

var mergedTags = union(
  {
    Workload: 'MinecraftServer'
    Edition: 'Java'
    ManagedBy: 'Bicep'
  },
  tags
)

module network './modules/network.bicep' = {
  name: '${namePrefix}-network-deploy'
  params: {
    location: location
    namePrefix: namePrefix
    tags: mergedTags
    dnsLabelPrefix: effectiveDnsLabel
    allowedPlayerCidrs: allowedPlayerCidrs
    bastionSku: bastionSku
  }
}

module storage './modules/storage.bicep' = {
  name: '${namePrefix}-storage-deploy'
  params: {
    location: location
    namePrefix: namePrefix
    uniqueSuffix: uniqueSuffix
    tags: mergedTags
    vmSubnetId: network.outputs.vmSubnetId
    backupContainerName: 'backups'
    backupRetentionDays: backupRetentionDays
  }
}

module compute './modules/compute.bicep' = {
  name: '${namePrefix}-compute-deploy'
  params: {
    location: location
    namePrefix: namePrefix
    tags: mergedTags
    vmSize: selectedVmSize
    adminUsername: adminUsername
    adminSshPublicKey: adminSshPublicKey
    vmSubnetId: network.outputs.vmSubnetId
    publicIpId: network.outputs.publicIpId
    uamiId: storage.outputs.uamiId
    uamiClientId: storage.outputs.uamiClientId
    storageAccountName: storage.outputs.storageAccountName
    backupContainerName: storage.outputs.backupContainerName
    dataDiskSizeGiB: dataDiskSizeGiB
    mcServerType: mcServerType
    mcVersion: mcVersion
    mcServerImage: mcServerImage
    mcBackupImage: mcBackupImage
    whitelistedUsers: whitelistedUsers
    opsUsers: opsUsers
    difficulty: difficulty
    maxPlayers: maxPlayers
    viewDistance: viewDistance
    motd: motd
    backupInterval: backupInterval
    backupRetentionDays: backupRetentionDays
    enableAutoShutdown: enableAutoShutdown
    autoShutdownTime: autoShutdownTime
    autoShutdownTimeZone: autoShutdownTimeZone
    autoShutdownNotificationEmail: autoShutdownNotificationEmail
  }
}

@description('Address to share with invited friends in the Minecraft Multiplayer menu.')
output minecraftServerAddress string = '${network.outputs.fqdn}:25565'

@description('Permanent DNS hostname of the Minecraft server.')
output minecraftServerFqdn string = network.outputs.fqdn

@description('Static IPv4 address of the Minecraft server.')
output publicIpAddress string = network.outputs.publicIpAddress

@description('Azure VM resource name (used by ./scripts/mc-ctl.sh).')
output vmName string = compute.outputs.vmName

@description('Active Azure VM SKU deployed.')
output currentVmSize string = compute.outputs.resolvedVmSize

@description('Azure Storage Account holding keyless off-VM world backups.')
output backupStorageAccountName string = storage.outputs.storageAccountName

@description('Azure Bastion resource name for private browser-based SSH access in the Azure Portal.')
output bastionHostName string = network.outputs.bastionName
