locals {
  clients = {
    "client-1" = "10.20.1.11"
    "client-2" = "10.20.1.12"
  }
}

data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"]

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }

  filter {
    name   = "architecture"
    values = ["x86_64"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

resource "aws_key_pair" "lab" {
  key_name   = "linux-breakfix-lab"
  public_key = trimspace(file(pathexpand(var.ssh_public_key_path)))
}

resource "aws_instance" "storage" {
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = "t3.small"
  subnet_id              = aws_subnet.lab.id
  private_ip             = "10.20.1.10"
  vpc_security_group_ids = [aws_security_group.ssh.id, aws_security_group.storage.id]
  key_name               = aws_key_pair.lab.key_name
  user_data = templatefile("${path.module}/cloud-init/storage.yaml.tftpl", {
    hostname            = "storage"
    setup_script_gz_b64 = base64gzip(file("${path.module}/cloud-init/storage-setup.sh"))
  })
  user_data_replace_on_change = true

  # T3 standard mode gets no launch credits, so cloud-init runs throttled at baseline.
  credit_specification {
    cpu_credits = "unlimited"
  }

  metadata_options {
    http_tokens = "required"
  }

  root_block_device {
    volume_type = "gp3"
    encrypted   = true
  }

  ebs_block_device {
    device_name           = "/dev/sdf"
    volume_size           = 5
    volume_type           = "gp3"
    encrypted             = true
    delete_on_termination = true
  }

  depends_on = [aws_route_table_association.lab]

  lifecycle {
    ignore_changes = [ami]
  }

  tags = {
    Name = "storage"
  }
}

resource "aws_instance" "client" {
  for_each = local.clients

  ami                    = data.aws_ami.ubuntu.id
  instance_type          = "t3.micro"
  subnet_id              = aws_subnet.lab.id
  private_ip             = each.value
  vpc_security_group_ids = [aws_security_group.ssh.id, aws_security_group.client.id]
  key_name               = aws_key_pair.lab.key_name
  user_data = templatefile("${path.module}/cloud-init/client.yaml.tftpl", {
    hostname            = each.key
    storage_dns         = aws_instance.storage.private_dns
    setup_script_gz_b64 = base64gzip(file("${path.module}/cloud-init/client-setup.sh"))
    app_script_gz_b64   = base64gzip(file("${path.module}/../app/breakfix_app.py"))
    app_service_gz_b64  = base64gzip(file("${path.module}/../app/breakfix-app.service"))
  })
  user_data_replace_on_change = true

  # T3 standard mode gets no launch credits, so cloud-init runs throttled at baseline.
  credit_specification {
    cpu_credits = "unlimited"
  }

  metadata_options {
    http_tokens = "required"
  }

  root_block_device {
    volume_type = "gp3"
    encrypted   = true
  }

  depends_on = [aws_route_table_association.lab]

  lifecycle {
    ignore_changes = [ami]
  }

  tags = {
    Name = each.key
  }
}
