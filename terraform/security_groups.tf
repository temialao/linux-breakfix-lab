resource "aws_security_group" "ssh" {
  name        = "lab-ssh"
  description = "SSH access from operator IP and allow-all outbound"
  vpc_id      = aws_vpc.lab.id

  tags = {
    Name = "lab-ssh"
  }
}

resource "aws_vpc_security_group_ingress_rule" "ssh_from_operator" {
  security_group_id = aws_security_group.ssh.id
  description       = "SSH from operator IP"
  cidr_ipv4         = var.my_ip_cidr
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
}

resource "aws_vpc_security_group_egress_rule" "ssh_all_outbound" {
  security_group_id = aws_security_group.ssh.id
  description       = "Allow all outbound traffic"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

resource "aws_security_group" "storage" {
  name        = "lab-storage"
  description = "NFS, iSCSI and ICMP from lab subnet"
  vpc_id      = aws_vpc.lab.id

  tags = {
    Name = "lab-storage"
  }
}

resource "aws_vpc_security_group_ingress_rule" "storage_nfs" {
  count = var.nfs_ingress_enabled ? 1 : 0

  security_group_id = aws_security_group.storage.id
  description       = "NFS from lab subnet"
  cidr_ipv4         = aws_subnet.lab.cidr_block
  ip_protocol       = "tcp"
  from_port         = 2049
  to_port           = 2049
}

resource "aws_vpc_security_group_ingress_rule" "storage_iscsi" {
  security_group_id = aws_security_group.storage.id
  description       = "iSCSI from lab subnet"
  cidr_ipv4         = aws_subnet.lab.cidr_block
  ip_protocol       = "tcp"
  from_port         = 3260
  to_port           = 3260
}

resource "aws_vpc_security_group_ingress_rule" "storage_icmp" {
  security_group_id = aws_security_group.storage.id
  description       = "ICMP from lab subnet"
  cidr_ipv4         = aws_subnet.lab.cidr_block
  ip_protocol       = "icmp"
  from_port         = -1
  to_port           = -1
}

resource "aws_security_group" "client" {
  name        = "lab-client"
  description = "App HTTP and ICMP access for lab clients"
  vpc_id      = aws_vpc.lab.id

  tags = {
    Name = "lab-client"
  }
}

resource "aws_vpc_security_group_ingress_rule" "client_http_from_subnet" {
  security_group_id = aws_security_group.client.id
  description       = "HTTP 8080 from lab subnet"
  cidr_ipv4         = aws_subnet.lab.cidr_block
  ip_protocol       = "tcp"
  from_port         = 8080
  to_port           = 8080
}

resource "aws_vpc_security_group_ingress_rule" "client_icmp_from_subnet" {
  security_group_id = aws_security_group.client.id
  description       = "ICMP from lab subnet"
  cidr_ipv4         = aws_subnet.lab.cidr_block
  ip_protocol       = "icmp"
  from_port         = -1
  to_port           = -1
}

resource "aws_vpc_security_group_ingress_rule" "client_http_from_operator" {
  security_group_id = aws_security_group.client.id
  description       = "HTTP 8080 from operator IP"
  cidr_ipv4         = var.my_ip_cidr
  ip_protocol       = "tcp"
  from_port         = 8080
  to_port           = 8080
}
