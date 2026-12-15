locals {
  nodes = {
    "lab1-server" = {
      vcpu    = var.server_vcpu
      ram_mib = var.server_ram_mib
      disk_gb = var.server_disk_gb
      ip      = "10.77.0.10"
      mac     = "52:54:00:77:00:10"
      group   = "k3s_server"
    }
    "lab1-agent-1" = {
      vcpu    = var.agent_1_vcpu
      ram_mib = var.agent_1_ram_mib
      disk_gb = var.agent_1_disk_gb
      ip      = "10.77.0.11"
      mac     = "52:54:00:77:00:11"
      group   = "k3s_agents"
    }
    "lab1-agent-2" = {
      vcpu    = var.agent_2_vcpu
      ram_mib = var.agent_2_ram_mib
      disk_gb = var.agent_2_disk_gb
      ip      = "10.77.0.12"
      mac     = "52:54:00:77:00:12"
      group   = "k3s_agents"
    }
  }

  ssh_public_key = trimspace(file(pathexpand(var.ssh_public_key_path)))
}

resource "libvirt_network" "lab1net" {
  name      = var.network_name
  autostart = true

  forward = {
    mode = "nat"
  }

  bridge = {
    name = var.network_bridge
  }

  ips = [
    {
      family  = "ipv4"
      address = "10.77.0.1"
      prefix  = 24
      dhcp = {
        ranges = [
          {
            start = "10.77.0.100"
            end   = "10.77.0.200"
          }
        ]
        hosts = [
          for name, cfg in local.nodes : {
            mac  = cfg.mac
            ip   = cfg.ip
            name = name
          }
        ]
      }
    }
  ]
}

resource "libvirt_volume" "debian12_base" {
  name = "${var.lab_name}-debian12-base.qcow2"
  pool = "default"

  target = {
    format = {
      type = "qcow2"
    }
  }

  create = {
    content = {
      url = abspath(var.base_image_path)
    }
  }
}

resource "libvirt_volume" "os_disk" {
  for_each = local.nodes

  name     = "${each.key}.qcow2"
  pool     = "default"
  capacity = each.value.disk_gb * 1073741824

  target = {
    format = {
      type = "qcow2"
    }
  }

  backing_store = {
    path = libvirt_volume.debian12_base.path
    format = {
      type = "qcow2"
    }
  }
}

resource "libvirt_cloudinit_disk" "cloudinit" {
  for_each = local.nodes

  name = "${each.key}-cidata"

  meta_data = yamlencode({
    instance-id    = each.key
    local-hostname = each.key
  })

  network_config = yamlencode({
    version = 2
    ethernets = {
      eth0 = {
        match = {
          macaddress = each.value.mac
        }
        dhcp4 = true
      }
    }
  })

  user_data = <<-EOF
    #cloud-config
    hostname: ${each.key}
    fqdn: ${each.key}.lab1.local
    manage_etc_hosts: true
    users:
      - name: ${var.ssh_user}
        groups: sudo
        shell: /bin/bash
        sudo: ALL=(ALL) NOPASSWD:ALL
        ssh_authorized_keys:
          - ${local.ssh_public_key}
    ssh_pwauth: false
    package_update: false
    package_upgrade: false
  EOF
}

resource "libvirt_volume" "cloudinit_iso" {
  for_each = local.nodes

  name = "${each.key}-cidata.iso"
  pool = "default"

  target = {
    format = {
      type = "iso"
    }
  }

  create = {
    content = {
      url = libvirt_cloudinit_disk.cloudinit[each.key].path
    }
  }
}

resource "libvirt_domain" "vm" {
  for_each = local.nodes

  name                = each.key
  type                = "kvm"
  vcpu                = each.value.vcpu
  memory              = each.value.ram_mib
  memory_unit         = "MiB"
  current_memory      = each.value.ram_mib
  current_memory_unit = "MiB"
  running             = true

  # Reserve all guest RAM upfront so QEMU RSS is flat and preflight matches actual usage.
  memory_backing = {
    memory_allocation = {
      mode = "immediate"
    }
  }

  os = {
    type         = "hvm"
    type_arch    = "x86_64"
    type_machine = "q35"
    boot_devices = [{ dev = "hd" }]
  }

  features = {
    acpi = true
    apic = {}
  }

  cpu = {
    mode = "host-passthrough"
  }

  devices = {
    disks = [
      {
        driver = {
          name = "qemu"
          type = "qcow2"
        }
        source = {
          volume = {
            pool   = "default"
            volume = libvirt_volume.os_disk[each.key].name
          }
        }
        target = {
          dev = "vda"
          bus = "virtio"
        }
      },
      {
        driver = {
          name = "qemu"
          type = "raw"
        }
        source = {
          volume = {
            pool   = "default"
            volume = libvirt_volume.cloudinit_iso[each.key].name
          }
        }
        target = {
          dev = "vdb"
          bus = "virtio"
        }
        read_only = true
      }
    ]

    interfaces = [
      {
        model = {
          type = "virtio"
        }
        mac = {
          address = each.value.mac
        }
        source = {
          network = {
            network = libvirt_network.lab1net.name
          }
        }
      }
    ]

    mem_balloon = {
      model = "none"
    }

    serials = [
      {
        target = {
          port = 0
        }
      }
    ]

    consoles = [
      {
        target = {
          type = "serial"
          port = 0
        }
      }
    ]
  }
}

resource "local_file" "ansible_inventory" {
  filename        = "${path.module}/../../ansible/inventory.ini"
  file_permission = "0644"

  content = <<-EOF
    [k3s_server]
    lab1-server ansible_host=${local.nodes["lab1-server"].ip}

    [k3s_agents]
    lab1-agent-1 ansible_host=${local.nodes["lab1-agent-1"].ip}
    lab1-agent-2 ansible_host=${local.nodes["lab1-agent-2"].ip}

    [k3s_cluster:children]
    k3s_server
    k3s_agents

    [all:vars]
    ansible_user=${var.ssh_user}
    ansible_ssh_private_key_file=${pathexpand(var.ssh_private_key_path)}
    ansible_ssh_common_args=-o UserKnownHostsFile=${abspath("${path.module}/../../.secrets/known_hosts")}
  EOF
}
