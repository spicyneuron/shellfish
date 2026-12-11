# Translate Shellfish access rules into Fence settings.
.rules | {
  filesystem: {
    defaultDenyRead: true,
    allowRead: .read,
    allowWrite: .write,
    allowExecute: .execute,
    denyRead: .deny_read,
    denyWrite: .deny_write
  },
  network: {
    allowedDomains: .domains,
    allowLocalBinding: .local_bind,
    allowLocalOutbound: .local_outbound,
    allowLocalOutboundPorts: .local_ports
  },
  allowPty: .pty,
  command: {useDefaults: true}
}
