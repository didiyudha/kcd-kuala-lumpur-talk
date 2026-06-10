# ---------------------------------------------------------------------------
# Lookups
# ---------------------------------------------------------------------------

# Latest Ubuntu 24.04 LTS (Noble) amd64 server AMI, published by Canonical.
data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"]

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd*/ubuntu-noble-24.04-amd64-server-*"]
  }
  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

# Use the default VPC and grab its first subnet. Same subnet for both nodes
# keeps things simple; intra-VPC routing handles UDP 51820 either way.
data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

# Auto-detect the operator's current public IP when ssh_allowed_cidr is unset.
data "http" "my_ip" {
  count = var.ssh_allowed_cidr == null ? 1 : 0
  url   = "https://checkip.amazonaws.com"
}

locals {
  ssh_cidr = var.ssh_allowed_cidr != null ? var.ssh_allowed_cidr : "${chomp(data.http.my_ip[0].response_body)}/32"

  common_tags = {
    Project = var.name_prefix
    Lab     = "wireguard-stage-0"
  }
}

# ---------------------------------------------------------------------------
# SSH keypair (generated locally, registered with EC2, .pem saved to disk)
# ---------------------------------------------------------------------------

resource "tls_private_key" "ssh" {
  algorithm = "ED25519"
}

resource "aws_key_pair" "this" {
  key_name   = "${var.name_prefix}-key"
  public_key = tls_private_key.ssh.public_key_openssh
  tags       = local.common_tags
}

resource "local_sensitive_file" "private_key" {
  filename        = "${path.module}/${var.name_prefix}.pem"
  content         = tls_private_key.ssh.private_key_openssh
  file_permission = "0600"
}

# ---------------------------------------------------------------------------
# Security group
#   - SSH from operator (auto-detected IP unless overridden)
#   - UDP 51820 between SG members  (WireGuard)
#   - ICMP between SG members       (sanity pings)
#   - Egress: allow all
# ---------------------------------------------------------------------------

resource "aws_security_group" "wireguard" {
  name        = "${var.name_prefix}-sg"
  description = "WireGuard lab: SSH from operator, WG/ICMP between nodes"
  vpc_id      = data.aws_vpc.default.id
  tags        = local.common_tags
}

resource "aws_vpc_security_group_ingress_rule" "ssh" {
  security_group_id = aws_security_group.wireguard.id
  description       = "SSH from operator"
  cidr_ipv4         = local.ssh_cidr
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
}

resource "aws_vpc_security_group_ingress_rule" "wireguard_udp" {
  security_group_id            = aws_security_group.wireguard.id
  description                  = "WireGuard UDP between SG members"
  referenced_security_group_id = aws_security_group.wireguard.id
  ip_protocol                  = "udp"
  from_port                    = 51820
  to_port                      = 51820
}

resource "aws_vpc_security_group_ingress_rule" "icmp" {
  security_group_id            = aws_security_group.wireguard.id
  description                  = "ICMP between SG members"
  referenced_security_group_id = aws_security_group.wireguard.id
  ip_protocol                  = "icmp"
  from_port                    = -1
  to_port                      = -1
}

resource "aws_vpc_security_group_egress_rule" "all" {
  security_group_id = aws_security_group.wireguard.id
  description       = "Allow all outbound"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# ---------------------------------------------------------------------------
# The two EC2 instances
#
# user_data only installs packages; wg0.conf, key generation, and `wg-quick
# up` are deliberately left as manual steps — that's the point of Stage 0.
# ---------------------------------------------------------------------------

resource "aws_instance" "node" {
  for_each = toset(["a", "b"])

  ami                         = data.aws_ami.ubuntu.id
  instance_type               = var.instance_type
  subnet_id                   = data.aws_subnets.default.ids[0]
  vpc_security_group_ids      = [aws_security_group.wireguard.id]
  key_name                    = aws_key_pair.this.key_name
  associate_public_ip_address = true

  root_block_device {
    volume_size = 8
    volume_type = "gp3"
    encrypted   = true
  }

  user_data = <<-EOF
    #!/bin/bash
    set -euo pipefail
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
      wireguard wireguard-tools tcpdump
  EOF

  tags = merge(local.common_tags, {
    Name = "${var.name_prefix}-node-${each.key}"
    Role = "wg-node"
  })
}
