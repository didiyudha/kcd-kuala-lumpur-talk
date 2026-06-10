# ---------------------------------------------------------------------------
# Lookups
# ---------------------------------------------------------------------------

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

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

data "http" "my_ip" {
  count = var.ssh_allowed_cidr == null ? 1 : 0
  url   = "https://checkip.amazonaws.com"
}

locals {
  ssh_cidr = var.ssh_allowed_cidr != null ? var.ssh_allowed_cidr : "${chomp(data.http.my_ip[0].response_body)}/32"

  common_tags = {
    Project = var.name_prefix
    Lab     = "wireguard-stage-1"
  }

  # 1 control plane + 2 workers
  node_roles = {
    cp = "control-plane"
    w1 = "worker"
    w2 = "worker"
  }
}

# ---------------------------------------------------------------------------
# SSH keypair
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
#
#   From operator (your IP):
#     - SSH (TCP 22)
#     - K8s API (TCP 6443) so kubectl works from your laptop
#
#   Between SG members (intra-cluster):
#     - All TCP   — covers etcd 2379-2380, kubelet 10250, scheduler 10259,
#                   controller-manager 10257, NodePort 30000-32767
#     - UDP 51820 — WireGuard
#     - All ICMP  — sanity pings
#
# (Intra-SG "all TCP" is fine for a lab. In production you'd narrow it.)
# ---------------------------------------------------------------------------

resource "aws_security_group" "k8s" {
  name        = "${var.name_prefix}-sg"
  description = "K8s + WireGuard lab"
  vpc_id      = data.aws_vpc.default.id
  tags        = local.common_tags
}

resource "aws_vpc_security_group_ingress_rule" "ssh" {
  security_group_id = aws_security_group.k8s.id
  description       = "SSH from operator"
  cidr_ipv4         = local.ssh_cidr
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
}

resource "aws_vpc_security_group_ingress_rule" "kube_api" {
  security_group_id = aws_security_group.k8s.id
  description       = "Kubernetes API from operator"
  cidr_ipv4         = local.ssh_cidr
  ip_protocol       = "tcp"
  from_port         = 6443
  to_port           = 6443
}

resource "aws_vpc_security_group_ingress_rule" "intra_tcp" {
  security_group_id            = aws_security_group.k8s.id
  description                  = "All TCP between cluster nodes"
  referenced_security_group_id = aws_security_group.k8s.id
  ip_protocol                  = "tcp"
  from_port                    = 0
  to_port                      = 65535
}

resource "aws_vpc_security_group_ingress_rule" "wireguard_udp" {
  security_group_id            = aws_security_group.k8s.id
  description                  = "WireGuard UDP between SG members"
  referenced_security_group_id = aws_security_group.k8s.id
  ip_protocol                  = "udp"
  from_port                    = 51820
  to_port                      = 51820
}

resource "aws_vpc_security_group_ingress_rule" "icmp" {
  security_group_id            = aws_security_group.k8s.id
  description                  = "ICMP between SG members"
  referenced_security_group_id = aws_security_group.k8s.id
  ip_protocol                  = "icmp"
  from_port                    = -1
  to_port                      = -1
}

resource "aws_vpc_security_group_egress_rule" "all" {
  security_group_id = aws_security_group.k8s.id
  description       = "Allow all outbound"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# ---------------------------------------------------------------------------
# user_data: install containerd, kubeadm/kubelet/kubectl, WireGuard, CNI
# plugins. Disable swap. Load required kernel modules. Tune sysctls.
#
# Deliberately does NOT run `kubeadm init` or write any wg0.conf — those are
# the manual exercises.
# ---------------------------------------------------------------------------

locals {
  user_data = <<-EOF
    #!/bin/bash
    set -euxo pipefail

    # ---- Disable swap (kubelet requires this by default) ----
    swapoff -a || true
    sed -i '/ swap / s/^/#/' /etc/fstab

    # ---- Kernel modules and sysctls for K8s networking ----
    cat <<MOD > /etc/modules-load.d/k8s.conf
    overlay
    br_netfilter
    MOD
    modprobe overlay
    modprobe br_netfilter

    cat <<SYS > /etc/sysctl.d/k8s.conf
    net.bridge.bridge-nf-call-iptables  = 1
    net.bridge.bridge-nf-call-ip6tables = 1
    net.ipv4.ip_forward                 = 1
    SYS
    sysctl --system

    # ---- Base packages ----
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
      apt-transport-https ca-certificates curl gpg \
      containerd wireguard wireguard-tools tcpdump jq \
      containernetworking-plugins

    # ---- containerd config with systemd cgroup driver ----
    mkdir -p /etc/containerd
    containerd config default | \
      sed 's/SystemdCgroup = false/SystemdCgroup = true/' \
      > /etc/containerd/config.toml
    systemctl restart containerd
    systemctl enable containerd

    # ---- Kubernetes apt repo (pkgs.k8s.io) ----
    mkdir -p /etc/apt/keyrings
    curl -fsSL https://pkgs.k8s.io/core:/stable:/v${var.k8s_version}/deb/Release.key | \
      gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
    echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v${var.k8s_version}/deb/ /" \
      > /etc/apt/sources.list.d/kubernetes.list
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y kubelet kubeadm kubectl
    apt-mark hold kubelet kubeadm kubectl

    # ---- Ensure /opt/cni/bin is populated (it is, by containernetworking-plugins) ----
    ls /opt/cni/bin > /var/log/cni-plugins-installed.log || true

    # ---- Done. Manual steps from here. ----
    touch /var/log/userdata-complete
  EOF
}

# ---------------------------------------------------------------------------
# Three EC2 instances
# ---------------------------------------------------------------------------

resource "aws_instance" "node" {
  for_each = local.node_roles

  ami                         = data.aws_ami.ubuntu.id
  instance_type               = var.instance_type
  subnet_id                   = data.aws_subnets.default.ids[0]
  vpc_security_group_ids      = [aws_security_group.k8s.id]
  key_name                    = aws_key_pair.this.key_name
  associate_public_ip_address = true

  root_block_device {
    volume_size = 20
    volume_type = "gp3"
    encrypted   = true
  }

  user_data                   = local.user_data
  user_data_replace_on_change = false

  tags = merge(local.common_tags, {
    Name = "${var.name_prefix}-${each.key}"
    Role = each.value
  })
}
