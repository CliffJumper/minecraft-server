@description('Azure region for networking resources.')
param location string

@description('Naming prefix for resources.')
param namePrefix string

@description('Tags applied to all networking resources.')
param tags object = {}

@description('Globally unique DNS label prefix for the Minecraft server Public IP (<dnsLabelPrefix>.<region>.cloudapp.azure.com).')
@minLength(3)
@maxLength(63)
param dnsLabelPrefix string

@description('List of source IPv4 CIDRs allowed to reach TCP 25565. Use ["*"] to allow invited friends from any residential IP (relying on the Minecraft server whitelist).')
param allowedPlayerCidrs string[] = [
  '*'
]

@description('Azure Bastion SKU. Developer is free, requires no subnet/PIP, and supports select regions (e.g., westus, westcentralus, northcentralus, canadacentral).')
@allowed([
  'Developer'
  'Basic'
  'Standard'
])
param bastionSku string = 'Developer'

@description('Address prefix for the Virtual Network.')
param vnetAddressPrefix string = '10.20.0.0/16'

@description('Address prefix for the Minecraft VM subnet.')
param vmSubnetPrefix string = '10.20.1.0/24'

@description('Address prefix for AzureBastionSubnet (only created when bastionSku is Basic or Standard).')
param bastionSubnetPrefix string = '10.20.2.0/26'

var allowAnyPlayerIp = empty(allowedPlayerCidrs) || contains(allowedPlayerCidrs, '*') || contains(allowedPlayerCidrs, 'Internet')
var useDedicatedBastion = bastionSku != 'Developer'
// Azure Bastion Developer connects from Azure's internal platform host IP 168.63.129.16/32
var sshSourcePrefix = bastionSku == 'Developer' ? '168.63.129.16/32' : bastionSubnetPrefix

var subnets = concat(
  [
    {
      name: 'mc-subnet'
      properties: {
        addressPrefix: vmSubnetPrefix
        networkSecurityGroup: {
          id: nsg.id
        }
        serviceEndpoints: [
          {
            service: 'Microsoft.Storage'
          }
        ]
      }
    }
  ],
  useDedicatedBastion
    ? [
        {
          name: 'AzureBastionSubnet'
          properties: {
            addressPrefix: bastionSubnetPrefix
          }
        }
      ]
    : []
)

resource nsg 'Microsoft.Network/networkSecurityGroups@2025-05-01' = {
  name: '${namePrefix}-mc-nsg'
  location: location
  tags: tags
  properties: {
    securityRules: [
      {
        name: 'Allow-Minecraft-Java-Inbound'
        properties: {
          description: 'Allow Minecraft Java Edition client traffic on TCP 25565.'
          protocol: 'Tcp'
          sourcePortRange: '*'
          destinationPortRange: '25565'
          sourceAddressPrefix: allowAnyPlayerIp ? '*' : null
          sourceAddressPrefixes: allowAnyPlayerIp ? null : allowedPlayerCidrs
          destinationAddressPrefix: '*'
          access: 'Allow'
          priority: 100
          direction: 'Inbound'
        }
      }
      {
        name: 'Allow-Bastion-SSH-Inbound'
        properties: {
          description: 'Allow private SSH strictly from Azure Bastion (never exposed to Internet).'
          protocol: 'Tcp'
          sourcePortRange: '*'
          destinationPortRange: '22'
          sourceAddressPrefix: sshSourcePrefix
          destinationAddressPrefix: '*'
          access: 'Allow'
          priority: 110
          direction: 'Inbound'
        }
      }
      {
        name: 'Deny-Other-Internet-Inbound'
        properties: {
          description: 'Explicitly deny all other inbound traffic from the public Internet.'
          protocol: '*'
          sourcePortRange: '*'
          destinationPortRange: '*'
          sourceAddressPrefix: 'Internet'
          destinationAddressPrefix: '*'
          access: 'Deny'
          priority: 4096
          direction: 'Inbound'
        }
      }
    ]
  }
}

resource publicIp 'Microsoft.Network/publicIPAddresses@2025-05-01' = {
  name: '${namePrefix}-mc-pip'
  location: location
  tags: tags
  sku: {
    name: 'Standard'
    tier: 'Regional'
  }
  properties: {
    publicIPAllocationMethod: 'Static'
    publicIPAddressVersion: 'IPv4'
    dnsSettings: {
      domainNameLabel: toLower(dnsLabelPrefix)
    }
  }
}

resource vnet 'Microsoft.Network/virtualNetworks@2025-05-01' = {
  name: '${namePrefix}-vnet'
  location: location
  tags: tags
  properties: {
    addressSpace: {
      addressPrefixes: [
        vnetAddressPrefix
      ]
    }
    subnets: subnets
  }
}

resource bastionPublicIp 'Microsoft.Network/publicIPAddresses@2025-05-01' = if (useDedicatedBastion) {
  name: '${namePrefix}-bastion-pip'
  location: location
  tags: tags
  sku: {
    name: 'Standard'
    tier: 'Regional'
  }
  properties: {
    publicIPAllocationMethod: 'Static'
    publicIPAddressVersion: 'IPv4'
  }
}

resource bastionHost 'Microsoft.Network/bastionHosts@2025-05-01' = {
  name: '${namePrefix}-bastion'
  location: location
  tags: tags
  sku: {
    name: bastionSku
  }
  properties: useDedicatedBastion
    ? {
        enableTunneling: bastionSku == 'Standard'
        ipConfigurations: [
          {
            name: 'bastionIpConfig'
            properties: {
              subnet: {
                id: resourceId('Microsoft.Network/virtualNetworks/subnets', vnet.name, 'AzureBastionSubnet')
              }
              publicIPAddress: {
                id: bastionPublicIp.id
              }
            }
          }
        ]
      }
    : {
        virtualNetwork: {
          id: vnet.id
        }
      }
}

output vnetId string = vnet.id
output vmSubnetId string = vnet.properties.subnets[0].id
output publicIpId string = publicIp.id
output publicIpAddress string = publicIp.properties.ipAddress
output fqdn string = publicIp.properties.dnsSettings.fqdn
output bastionName string = bastionHost.name
