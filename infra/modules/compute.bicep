@description('Azure region for compute and disk resources.')
param location string

@description('Naming prefix for resources.')
param namePrefix string

@description('Tags applied to compute and disk resources.')
param tags object = {}

@description('Resolved Azure VM SKU size (must be a diskless Premium-SSD-capable x64 SKU for seamless cross-tier resizing).')
param vmSize string

@description('Linux administrator username for SSH access via Azure Bastion.')
param adminUsername string

@description('Administrator SSH public key (e.g., ssh-ed25519 AAAA...). Password login is disabled.')
@secure()
param adminSshPublicKey string

@description('Resource ID of the Minecraft VM subnet.')
param vmSubnetId string

@description('Resource ID of the Static Standard Public IP.')
param publicIpId string

@description('Resource ID of the User-Assigned Managed Identity for keyless Blob backups.')
param uamiId string

@description('Client ID of the User-Assigned Managed Identity.')
param uamiClientId string

@description('Name of the Azure Storage Account storing off-VM world backups.')
param storageAccountName string

@description('Name of the Azure Storage Blob container storing off-VM world backups.')
param backupContainerName string

@description('Size in GiB of the persistent Premium SSD Managed Data Disk mounted at /var/lib/minecraft.')
@minValue(16)
@maxValue(1024)
param dataDiskSizeGiB int = 32

@description('Install Microsoft Entra ID SSH login extension (AADSSHLoginForLinux) in addition to SSH key auth.')
param enableEntraSshLogin bool = false

@description('Enable Encryption at Host (requires Microsoft.Compute/EncryptionAtHost feature registered in subscription).')
param enableEncryptionAtHost bool = true

@description('Storage controller interface for the VM. Azure v6/v7 VM series require NVMe.')
@allowed([
  'NVMe'
  'SCSI'
])
param diskControllerType string = 'NVMe'

@description('Enable Azure Accelerated Networking (SR-IOV/MANA) on the VM NIC for lower packet latency. Supported across all preset Dv6 tiers.')
param enableAcceleratedNetworking bool = true

@description('Minecraft Java server implementation supported by itzg/minecraft-server.')
@allowed([
  'PAPER'
  'VANILLA'
  'FABRIC'
  'NEOFORGE'
])
param mcServerType string = 'PAPER'

@description('Pinned Minecraft version (e.g., 26.3). Avoid LATEST so restarts never trigger an unreviewed world upgrade.')
param mcVersion string = '26.3'

@description('Pinned itzg/minecraft-server image reference. Use an immutable release tag, optionally with @sha256 digest.')
param mcServerImage string = 'itzg/minecraft-server:2026.10.0'

@description('Pinned itzg/mc-backup image reference. Use an immutable release tag, optionally with @sha256 digest.')
param mcBackupImage string = 'itzg/mc-backup:2026.9.3'

@description('Initial Minecraft usernames allowed on the server whitelist.')
param whitelistedUsers string[] = []

@description('Initial Minecraft operator (admin) usernames.')
param opsUsers string[] = []

@description('Minecraft gameplay difficulty.')
@allowed([
  'peaceful'
  'easy'
  'normal'
  'hard'
])
param difficulty string = 'normal'

@description('Maximum concurrent players allowed.')
@minValue(1)
@maxValue(200)
param maxPlayers int = 20

@description('Server chunk view distance (4-32).')
@minValue(4)
@maxValue(32)
param viewDistance int = 10

@description('Server Message of the Day displayed in the Minecraft multiplayer list.')
param motd string = 'Welcome to our Azure Minecraft Server!'

@description('Interval between automatic RCON-coordinated backups to Azure Blob Storage (e.g., 6h, 12h, 24h).')
param backupInterval string = '6h'

@description('Days to keep backups before pruning.')
@minValue(1)
@maxValue(365)
param backupRetentionDays int = 14

@description('Enable daily automatic VM deallocation safety net.')
param enableAutoShutdown bool = true

@description('Daily 24-hour auto-shutdown time in HHmm format (e.g., 0200 for 2:00 AM).')
param autoShutdownTime string = '0200'

@description('Windows time zone ID for the daily auto-shutdown schedule (e.g., Eastern Standard Time, Central Standard Time, Pacific Standard Time, UTC).')
param autoShutdownTimeZone string = 'Eastern Standard Time'

@description('Optional email address to notify 30 minutes prior to scheduled daily shutdown.')
param autoShutdownNotificationEmail string = ''

var rawCloudInit = loadTextContent('../scripts/cloud-init.yaml')
var escapedMotd = replace(motd, '"', '\\"')

var renderedCloudInit = replace(
  replace(
    replace(
      replace(
        replace(
          replace(
            replace(
              replace(
                replace(
                  replace(
                    replace(
                      replace(
                        replace(
                          replace(rawCloudInit, '__ADMIN_USERNAME__', adminUsername),
                          '__MC_SERVER_TYPE__',
                          mcServerType
                        ),
                        '__MC_VERSION__',
                        mcVersion
                      ),
                      '__WHITELIST_USERS__',
                      join(whitelistedUsers, ',')
                    ),
                    '__OPS_USERS__',
                    join(opsUsers, ',')
                  ),
                  '__DIFFICULTY__',
                  difficulty
                ),
                '__MAX_PLAYERS__',
                string(maxPlayers)
              ),
              '__VIEW_DISTANCE__',
              string(viewDistance)
            ),
            '__MOTD__',
            escapedMotd
          ),
          '__BACKUP_INTERVAL__',
          backupInterval
        ),
        '__BACKUP_RETENTION_DAYS__',
        string(backupRetentionDays)
      ),
      '__BACKUP_CONTAINER_NAME__',
      backupContainerName
    ),
    '__STORAGE_ACCOUNT_NAME__',
    storageAccountName
  ),
  '__UAMI_CLIENT_ID__',
  uamiClientId
)

var renderedCloudInitWithImages = replace(
  replace(renderedCloudInit, '__MC_IMAGE__', mcServerImage),
  '__BACKUP_IMAGE__',
  mcBackupImage
)

resource dataDisk 'Microsoft.Compute/disks@2025-01-02' = {
  name: '${namePrefix}-mc-world-disk'
  location: location
  tags: tags
  sku: {
    name: 'Premium_LRS'
  }
  properties: {
    creationData: {
      createOption: 'Empty'
    }
    diskSizeGB: dataDiskSizeGiB
    publicNetworkAccess: 'Disabled'
    networkAccessPolicy: 'DenyAll'
  }
}

resource nic 'Microsoft.Network/networkInterfaces@2025-05-01' = {
  name: '${namePrefix}-mc-nic'
  location: location
  tags: tags
  properties: {
    // Supported across all preset Dv6 tiers (2+ vCPU) for lower Minecraft TCP latency
    enableAcceleratedNetworking: enableAcceleratedNetworking
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          privateIPAllocationMethod: 'Dynamic'
          subnet: {
            id: vmSubnetId
          }
          publicIPAddress: {
            id: publicIpId
          }
        }
      }
    ]
  }
}

resource vm 'Microsoft.Compute/virtualMachines@2025-04-01' = {
  name: '${namePrefix}-mc-vm'
  location: location
  tags: tags
  identity: {
    type: enableEntraSshLogin ? 'SystemAssigned, UserAssigned' : 'UserAssigned'
    userAssignedIdentities: {
      '${uamiId}': {}
    }
  }
  properties: {
    hardwareProfile: {
      vmSize: vmSize
    }
    securityProfile: {
      securityType: 'TrustedLaunch'
      encryptionAtHost: enableEncryptionAtHost ? true : null
      uefiSettings: {
        secureBootEnabled: true
        vTpmEnabled: true
      }
    }
    storageProfile: {
      diskControllerType: diskControllerType
      imageReference: {
        publisher: 'Canonical'
        offer: 'ubuntu-24_04-lts'
        sku: 'server'
        version: 'latest'
      }
      osDisk: {
        name: '${namePrefix}-mc-os-disk'
        createOption: 'FromImage'
        caching: 'ReadWrite'
        deleteOption: 'Delete'
        diskSizeGB: 30
        managedDisk: {
          storageAccountType: 'Premium_LRS'
        }
      }
      dataDisks: [
        {
          lun: 0
          name: dataDisk.name
          createOption: 'Attach'
          // Caching 'None' ensures region/chunk fsync writes flush directly to durable Premium SSD storage
          caching: 'None'
          // Detach protects world state even if the VM resource itself is deleted
          deleteOption: 'Detach'
          managedDisk: {
            id: dataDisk.id
          }
        }
      ]
    }
    osProfile: {
      computerName: '${namePrefix}-mc'
      adminUsername: adminUsername
      customData: base64(renderedCloudInitWithImages)
      linuxConfiguration: {
        disablePasswordAuthentication: true
        ssh: {
          publicKeys: [
            {
              path: '/home/${adminUsername}/.ssh/authorized_keys'
              keyData: adminSshPublicKey
            }
          ]
        }
        patchSettings: {
          patchMode: 'AutomaticByPlatform'
          assessmentMode: 'AutomaticByPlatform'
          automaticByPlatformSettings: {
            rebootSetting: 'IfRequired'
            bypassPlatformSafetyChecksOnUserSchedule: true
          }
        }
      }
    }
    networkProfile: {
      networkInterfaces: [
        {
          id: nic.id
          properties: {
            deleteOption: 'Detach'
          }
        }
      ]
    }
    diagnosticsProfile: {
      bootDiagnostics: {
        enabled: true
      }
    }
  }
}

resource aadSshExtension 'Microsoft.Compute/virtualMachines/extensions@2025-04-01' = if (enableEntraSshLogin) {
  parent: vm
  name: 'AADSSHLoginForLinux'
  location: location
  tags: tags
  properties: {
    publisher: 'Microsoft.Azure.ActiveDirectory'
    type: 'AADSSHLoginForLinux'
    typeHandlerVersion: '1.0'
    autoUpgradeMinorVersion: true
  }
}

resource autoShutdownSchedule 'Microsoft.DevTestLab/schedules@2018-09-15' = {
  name: 'shutdown-computevm-${vm.name}'
  location: location
  tags: tags
  properties: {
    status: enableAutoShutdown ? 'Enabled' : 'Disabled'
    taskType: 'ComputeVmShutdownTask'
    dailyRecurrence: {
      time: autoShutdownTime
    }
    timeZoneId: autoShutdownTimeZone
    targetResourceId: vm.id
    notificationSettings: {
      status: !empty(autoShutdownNotificationEmail) ? 'Enabled' : 'Disabled'
      emailRecipient: !empty(autoShutdownNotificationEmail) ? autoShutdownNotificationEmail : null
      timeInMinutes: 30
      notificationLocale: 'en'
    }
  }
}

output vmId string = vm.id
output vmName string = vm.name
output dataDiskId string = dataDisk.id
output resolvedVmSize string = vmSize
