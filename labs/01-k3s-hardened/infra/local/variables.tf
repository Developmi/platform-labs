variable "lab_name" {
  description = "Prefix for libvirt resources in Lab 01"
  type        = string
  default     = "lab1"
}

variable "network_name" {
  description = "Libvirt NAT network name"
  type        = string
  default     = "lab1net"
}

variable "network_bridge" {
  description = "Linux bridge interface name for the lab network"
  type        = string
  default     = "lab1br0"
}

variable "network_cidr" {
  description = "CIDR for the isolated lab NAT network"
  type        = string
  default     = "10.77.0.0/24"
}

variable "server_vcpu" {
  description = "vCPUs allocated to lab1-server"
  type        = number
  default     = 2
}

variable "server_ram_mib" {
  description = "Fixed RAM in MiB allocated to lab1-server (no balloon)"
  type        = number
  default     = 3072
}

variable "server_disk_gb" {
  description = "Disk size in GB allocated to lab1-server"
  type        = number
  default     = 20
}

variable "agent_1_vcpu" {
  description = "vCPUs allocated to lab1-agent-1"
  type        = number
  default     = 2
}

variable "agent_1_ram_mib" {
  description = "Fixed RAM in MiB allocated to lab1-agent-1 (no balloon)"
  type        = number
  default     = 2560
}

variable "agent_1_disk_gb" {
  description = "Disk size in GB allocated to lab1-agent-1"
  type        = number
  default     = 20
}

variable "agent_2_vcpu" {
  description = "vCPUs allocated to lab1-agent-2"
  type        = number
  default     = 2
}

variable "agent_2_ram_mib" {
  description = "Fixed RAM in MiB allocated to lab1-agent-2 (no balloon)"
  type        = number
  default     = 2560
}

variable "agent_2_disk_gb" {
  description = "Disk size in GB allocated to lab1-agent-2"
  type        = number
  default     = 20
}
