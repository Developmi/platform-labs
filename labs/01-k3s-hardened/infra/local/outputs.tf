output "nodes" {
  description = "Provisioned Lab 01 VMs and their fixed IPs"
  value = {
    for name, cfg in local.nodes : name => {
      ip      = cfg.ip
      vcpu    = cfg.vcpu
      ram_mib = cfg.ram_mib
    }
  }
}
