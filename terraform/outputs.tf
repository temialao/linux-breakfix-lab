locals {
  instances = merge(
    { storage = aws_instance.storage },
    aws_instance.client,
  )
}

output "public_ips" {
  description = "Public IPv4 addresses keyed by host name."
  value       = { for name, inst in local.instances : name => inst.public_ip }
}

output "private_ips" {
  description = "Private IPv4 addresses keyed by host name."
  value       = { for name, inst in local.instances : name => inst.private_ip }
}

output "private_dns" {
  description = "Private DNS names keyed by host name."
  value       = { for name, inst in local.instances : name => inst.private_dns }
}

output "ssh_commands" {
  description = "Ready-to-paste SSH commands keyed by host name."
  value = {
    for name, inst in local.instances :
    name => "ssh -i ~/.ssh/breakfix-lab -o UserKnownHostsFile=~/.ssh/breakfix-lab_known_hosts -o StrictHostKeyChecking=accept-new ubuntu@${inst.public_ip}"
  }
}
