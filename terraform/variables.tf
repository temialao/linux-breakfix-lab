variable "region" {
  description = "AWS region for the lab."
  type        = string
  default     = "eu-west-2"
}

variable "my_ip_cidr" {
  description = "Operator public IPv4 address in CIDR notation (for example 203.0.113.10/32)."
  type        = string

  validation {
    condition     = can(cidrhost(var.my_ip_cidr, 0)) && can(regex("^([0-9]{1,3}\\.){3}[0-9]{1,3}/32$", var.my_ip_cidr))
    error_message = "my_ip_cidr must be a single IPv4 address with a /32 prefix, such as 203.0.113.10/32."
  }
}

variable "nfs_ingress_enabled" {
  description = "Allow TCP 2049 (NFS) ingress to the storage security group from the lab subnet."
  type        = bool
  default     = true
}

variable "ssh_public_key_path" {
  description = "Path to the SSH public key used for EC2 access."
  type        = string
  default     = "~/.ssh/breakfix-lab.pub"
}
