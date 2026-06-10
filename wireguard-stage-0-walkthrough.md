# WireGuard Stage 0 — Two EC2 VMs, End-to-End Walkthrough

A self-contained lab for building a working WireGuard tunnel between two Ubuntu 24.04 EC2 instances. No Kubernetes yet — this stage is purely about understanding WireGuard itself as a foundation for later Kubernetes networking work.

---

## Table of Contents

1. [Overview](#1-overview)
2. [Prerequisites](#2-prerequisites)
3. [Part 1 — Provisioning with Terraform](#part-1--provisioning-with-terraform)
4. [Part 2 — SSH In and Verify the Hosts](#part-2--ssh-in-and-verify-the-hosts)
5. [Part 3 — Tunnel Addressing Scheme](#part-3--tunnel-addressing-scheme)
6. [Part 4 — Generate Keypairs](#part-4--generate-keypairs)
7. [Part 5 — Write `wg0.conf` on Both Nodes](#part-5--write-wg0conf-on-both-nodes)
8. [Part 6 — Bring Up the Interface](#part-6--bring-up-the-interface)
9. [Part 7 — Verify the Tunnel Works](#part-7--verify-the-tunnel-works)
10. [Part 8 — Watch the Encryption Boundary](#part-8--watch-the-encryption-boundary)
11. [Part 9 — Watch a Handshake on the Wire](#part-9--watch-a-handshake-on-the-wire)
12. [Part 10 — Persist Across Reboots](#part-10--persist-across-reboots)
13. [Part 11 — Debugging](#part-11--debugging)
14. [Part 12 — Teardown](#part-12--teardown)
15. [What's Next — Stage 1 Preview](#whats-next--stage-1-preview)

---

## 1. Overview

### What you'll build

Two Ubuntu 24.04 EC2 instances in the same VPC, connected by a point-to-point WireGuard tunnel. By the end you'll be able to:

- ping each node's tunnel IP from the other
- observe the same ICMP packet encrypted on the underlying network interface and cleartext on `wg0`
- watch the Noise IKpsk2 handshake happen in real time
- diagnose any of the common misconfigurations from the symptoms alone

### Topology

```
┌─────────────────────┐                              ┌─────────────────────┐
│      Node A         │                              │      Node B         │
│                     │                              │                     │
│  ens5: 172.31.1.10  │◄────  UDP 51820 ────────────►│  ens5: 172.31.2.20  │
│  wg0:  10.55.0.1/24 │       (encrypted)            │  wg0:  10.55.0.2/24 │
│                     │                              │                     │
└─────────────────────┘                              └─────────────────────┘
        │                                                       │
        └────── ping 10.55.0.2 ──── traverses wg0 ──────────────┘
                (cleartext on wg0, ciphertext on ens5)
```

### Why this matters

Every CNI that does node-to-node encryption — Cilium WireGuard, Calico WireGuard, Kilo — automates exactly what you're about to do by hand: keypair generation, peer table construction, `AllowedIPs` as cryptokey routing, and persistent UDP listener. Doing it manually once makes the CNI implementations legible afterwards.

---

## 2. Prerequisites

| Requirement | Notes |
|---|---|
| AWS account | Needs EC2 permissions (instances, key pairs, security groups) plus default VPC read |
| Terraform | `>= 1.5` |
| AWS credentials in environment | `AWS_PROFILE`, `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`, or SSO session |
| SSH client | Anything OpenSSH-compatible |
| ~1 hour | Bulk of the time is setup; the actual WireGuard config is 10 minutes |

Cost: two `t3.micro` instances and an Elastic IP-less public IP run roughly $0.02/hour combined. `terraform destroy` at the end zeroes the bill.

---

## Part 1 — Provisioning with Terraform

### 1.1 Directory layout

Create a fresh directory with these six files:

```
wireguard-lab-terraform/
├── versions.tf
├── variables.tf
├── main.tf
├── outputs.tf
├── terraform.tfvars.example
└── README.md
```

### 1.2 `versions.tf`

```hcl
terraform {
  required_version = ">= 1.5"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.0"
    }
    http = {
      source  = "hashicorp/http"
      version = "~> 3.0"
    }
  }
}

provider "aws" {
  region = var.region
}
```

### 1.3 `variables.tf`

```hcl
variable "region" {
  description = "AWS region for the lab."
  type        = string
  default     = "ap-southeast-1"
}

variable "instance_type" {
  description = "EC2 instance type. t3.micro is plenty for the WireGuard lab."
  type        = string
  default     = "t3.micro"
}

variable "ssh_allowed_cidr" {
  description = "CIDR allowed to SSH. When null, your current public IP is auto-detected and used as a /32."
  type        = string
  default     = null
}

variable "name_prefix" {
  description = "Name prefix applied to all resources."
  type        = string
  default     = "wg-lab"
}
```

### 1.4 `main.tf`

```hcl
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
```

### 1.5 `outputs.tf`

```hcl
output "node_a_public_ip" {
  description = "Public IP of Node A (for SSH)."
  value       = aws_instance.node["a"].public_ip
}

output "node_a_private_ip" {
  description = "Private IP of Node A. Use this as Endpoint in Node B's wg0.conf."
  value       = aws_instance.node["a"].private_ip
}

output "node_b_public_ip" {
  description = "Public IP of Node B (for SSH)."
  value       = aws_instance.node["b"].public_ip
}

output "node_b_private_ip" {
  description = "Private IP of Node B. Use this as Endpoint in Node A's wg0.conf."
  value       = aws_instance.node["b"].private_ip
}

output "ssh_key_path" {
  description = "Local path to the generated SSH private key."
  value       = local_sensitive_file.private_key.filename
}

output "ssh_commands" {
  description = "Ready-to-paste SSH commands for each node."
  value = {
    node_a = "ssh -i ${local_sensitive_file.private_key.filename} ubuntu@${aws_instance.node["a"].public_ip}"
    node_b = "ssh -i ${local_sensitive_file.private_key.filename} ubuntu@${aws_instance.node["b"].public_ip}"
  }
}

output "ssh_allowed_cidr" {
  description = "Source CIDR allowed to SSH (auto-detected unless overridden)."
  value       = local.ssh_cidr
}
```

### 1.6 `terraform.tfvars.example`

```hcl
# Copy to terraform.tfvars and uncomment/edit as needed.

# region           = "ap-southeast-3"     # Jakarta
# instance_type    = "t3.small"
# ssh_allowed_cidr = "203.0.113.5/32"     # Override auto-detected operator IP
# name_prefix      = "wg-lab"
```

### 1.7 Apply

```bash
cd wireguard-lab-terraform/
terraform init
terraform apply
```

Confirm the plan, type `yes`. After ~60 seconds:

```bash
terraform output
```

You'll see:

```
node_a_private_ip = "172.31.x.x"
node_a_public_ip  = "13.x.x.x"
node_b_private_ip = "172.31.y.y"
node_b_public_ip  = "54.y.y.y"
ssh_commands      = {
  "node_a" = "ssh -i ./wg-lab.pem ubuntu@13.x.x.x"
  "node_b" = "ssh -i ./wg-lab.pem ubuntu@54.y.y.y"
}
ssh_key_path      = "./wg-lab.pem"
```

Keep these handy — you'll need the private IPs in Part 5.

### 1.8 Design choices, explained

- **Default VPC, first subnet.** Both nodes in the same subnet. Cross-subnet/cross-AZ adds nothing pedagogically at this stage.
- **SG self-reference.** UDP 51820 and ICMP rules use `referenced_security_group_id` pointing at the SG itself. "From anything else in this SG." When you add a third node in Stage 1, you change nothing — new instances attached to this SG automatically inherit mesh permission.
- **Operator IP auto-detection.** `data "http" "my_ip"` hits `checkip.amazonaws.com` at plan time. Re-run `terraform apply` if your IP changes (laptop moved networks, ISP rotated you).
- **ED25519 SSH key, saved as `.pem`.** Modern, fast, smaller. The `local_sensitive_file` tracks the key in state so `terraform destroy` cleans it up.
- **user_data installs but does not configure.** `wireguard`, `wireguard-tools`, `tcpdump` are pre-installed. Everything WireGuard-specific is left to you — that's the lab.

---

## Part 2 — SSH In and Verify the Hosts

Open two terminals. From the Terraform directory:

```bash
# Terminal 1 — Node A
ssh -i ./wg-lab.pem ubuntu@$(terraform output -raw node_a_public_ip)

# Terminal 2 — Node B
ssh -i ./wg-lab.pem ubuntu@$(terraform output -raw node_b_public_ip)
```

On **both** nodes, confirm cloud-init finished and packages are present:

```bash
sudo cloud-init status --wait
which wg wg-quick tcpdump
sudo modprobe wireguard && lsmod | grep wireguard
```

Expected output for the last command:

```
wireguard             110592  0
curve25519_x86_64      32768  1 wireguard
libchacha20poly1305    16384  1 wireguard
...
```

If `which wg` returns nothing, cloud-init is still running. Wait, then re-check with `sudo cloud-init status`.

Note the private IPs from `terraform output`. Substitute them everywhere I write `172.31.1.10` (Node A) and `172.31.2.20` (Node B) in the sections below.

---

## Part 3 — Tunnel Addressing Scheme

WireGuard needs its own IP range that doesn't collide with anything routable on the host. The default VPC is `172.31.0.0/16`, so use `10.55.0.0/24` for the tunnel:

| Node | Underlying IP (ens5) | Tunnel IP (wg0) |
|---|---|---|
| Node A | `172.31.1.10` | `10.55.0.1/24` |
| Node B | `172.31.2.20` | `10.55.0.2/24` |

These tunnel IPs only exist inside the encrypted channel — they never appear in any underlying packet header. When you scale to a multi-node K8s cluster in Stage 1, this same range works fine; you just allocate `10.55.0.3`, `10.55.0.4`, etc.

---

## Part 4 — Generate Keypairs

On **Node A**:

```bash
sudo install -d -m 700 /etc/wireguard
sudo sh -c '(umask 077; wg genkey | tee /etc/wireguard/privatekey | wg pubkey > /etc/wireguard/publickey)'
sudo cat /etc/wireguard/publickey
```

What's happening:

- `wg genkey` emits a 32-byte Curve25519 scalar, base64-encoded into a 44-char string.
- `tee` writes that private key to disk *and* pipes it onward.
- `wg pubkey` reads the private key from stdin and derives the corresponding public key.
- The `(umask 077; ...)` subshell forces both files to mode `0600`.

The `cat` shows you Node A's public key — copy it to your clipboard or scratchpad as **`pubA`**.

Repeat the exact same commands on **Node B**. Copy that public key as **`pubB`**.

You now have:

| File | Node A | Node B | Distribution |
|---|---|---|---|
| `/etc/wireguard/privatekey` | `privA` | `privB` | Stays local. Never leaves the node. |
| `/etc/wireguard/publickey` | `pubA` | `pubB` | Share freely; goes in the other node's config |

---

## Part 5 — Write `wg0.conf` on Both Nodes

### 5.1 On Node A

```bash
sudo tee /etc/wireguard/wg0.conf > /dev/null <<'EOF'
[Interface]
PrivateKey = PASTE_privA_HERE
Address    = 10.55.0.1/24
ListenPort = 51820

[Peer]
PublicKey  = PASTE_pubB_HERE
AllowedIPs = 10.55.0.2/32
Endpoint   = 172.31.2.20:51820
EOF
sudo chmod 600 /etc/wireguard/wg0.conf
sudo vi /etc/wireguard/wg0.conf
```

In the editor, substitute the three placeholders:

| Placeholder | Replace with | Source |
|---|---|---|
| `PASTE_privA_HERE` | Node A's private key | `sudo cat /etc/wireguard/privatekey` on Node A |
| `PASTE_pubB_HERE` | Node B's public key | The string you copied from Node B in Part 4 |
| `172.31.2.20` | Node B's private IP | `terraform output node_b_private_ip` |

### 5.2 On Node B

Mirror image:

```bash
sudo tee /etc/wireguard/wg0.conf > /dev/null <<'EOF'
[Interface]
PrivateKey = PASTE_privB_HERE
Address    = 10.55.0.2/24
ListenPort = 51820

[Peer]
PublicKey  = PASTE_pubA_HERE
AllowedIPs = 10.55.0.1/32
Endpoint   = 172.31.1.10:51820
EOF
sudo chmod 600 /etc/wireguard/wg0.conf
sudo vi /etc/wireguard/wg0.conf
```

Substitute:

| Placeholder | Replace with | Source |
|---|---|---|
| `PASTE_privB_HERE` | Node B's private key | `sudo cat /etc/wireguard/privatekey` on Node B |
| `PASTE_pubA_HERE` | Node A's public key | The string you copied from Node A in Part 4 |
| `172.31.1.10` | Node A's private IP | `terraform output node_a_private_ip` |

### 5.3 Field-by-field reference

| Field | Purpose | Common mistake |
|---|---|---|
| `[Interface] PrivateKey` | This node's secret. Literal base64 string. | Pasting a path instead of the key contents |
| `[Interface] Address` | The IP/mask of `wg0` itself. The `/24` adds a route to `10.55.0.0/24 dev wg0` automatically. | Using `/32` — breaks routing to other tunnel IPs |
| `[Interface] ListenPort` | UDP port for incoming WG datagrams. | Mismatch with SG rule (we use 51820 everywhere) |
| `[Peer] PublicKey` | The *other* node's public key — its identity. | Pasting your own pubkey here — silent handshake failure |
| `[Peer] AllowedIPs` | Cryptokey routing: "encrypt traffic to these IPs through this peer" *and* "after decrypting, accept inner packets only from these source IPs." | Too narrow (peer's actual IP not covered → drops). Too wide (claims another peer's range → routing ambiguity) |
| `[Peer] Endpoint` | Where to send the UDP packets — peer's reachable IP + port. | Using the public IP when only private routing is configured |

### 5.4 Asymmetries to double-check

Before bringing up, verify these differ between the two configs:

- `Address`: `.1/24` on A vs `.2/24` on B
- `AllowedIPs`: `.2/32` on A vs `.1/32` on B (each side lists the *other* node's tunnel IP)
- `Endpoint`: each side has the *other* node's private IP
- `PrivateKey` is local; `PublicKey` (in `[Peer]`) is remote

The single most common bug at this step is pasting your own pubkey into your own `[Peer]` block. Cross-check: `sudo cat /etc/wireguard/publickey` on each node and verify the *other* node's config has that exact string in `[Peer] PublicKey`.

---

## Part 6 — Bring Up the Interface

On **both** nodes:

```bash
sudo wg-quick up wg0
```

Expected output (on Node A):

```
[#] ip link add wg0 type wireguard
[#] wg setconf wg0 /dev/fd/63
[#] ip -4 address add 10.55.0.1/24 dev wg0
[#] ip link set mtu 8921 up dev wg0
```

What `wg-quick` actually does, broken down:

1. `ip link add wg0 type wireguard` — creates the kernel WireGuard interface
2. `wg setconf wg0 <stripped config>` — feeds the cryptographic config to the kernel module via netlink
3. `ip addr add 10.55.0.1/24 dev wg0` — assigns the tunnel address
4. `ip link set wg0 up` — brings it online
5. Adds routes for any `AllowedIPs` not already covered by the address prefix

You could run all of this by hand with `ip` and `wg` commands and skip `wg-quick` — useful for understanding, but `wg-quick` is the conventional path.

Verify the interface exists:

```bash
ip -d link show wg0
ip addr show wg0
```

You should see `wg0` with `10.55.0.1/24` (or `.2` on Node B), state `UNKNOWN` — this is normal for layer-3 tunnel devices.

---

## Part 7 — Verify the Tunnel Works

### 7.1 Ping

From **Node A**:

```bash
ping -c 4 10.55.0.2
```

If everything is right, this works on the first try. The first ICMP packet triggers the Noise handshake (adds ~150ms to the first reply), subsequent packets ride the established session.

### 7.2 Inspect tunnel state

```bash
sudo wg show
```

Expected output:

```
interface: wg0
  public key: <pubA>
  private key: (hidden)
  listening port: 51820

peer: <pubB>
  endpoint: 172.31.2.20:51820
  allowed ips: 10.55.0.2/32
  latest handshake: 12 seconds ago
  transfer: 532 B received, 532 B sent
  persistent keepalive: every 25 seconds
```

The crucial line is **`latest handshake: N seconds ago`** — this means peer authentication succeeded.

If it says `latest handshake: never`, jump to [Part 11 — Debugging](#part-11--debugging).

---

## Part 8 — Watch the Encryption Boundary

This is the part that makes everything click. You'll capture the same packet twice — once encrypted on the underlying network interface, once cleartext on `wg0`.

### 8.1 Set up two tcpdump sessions on Node B

Open a second SSH session to Node B so you have two terminals on it.

**B-terminal-1** — capture the encrypted UDP on the EC2 interface:

```bash
PHYS=$(ip route get 8.8.8.8 | awk '{print $5; exit}')
echo "Primary interface: $PHYS"
sudo tcpdump -i $PHYS 'udp port 51820' -n -vv
```

(EC2 Ubuntu's primary interface is usually `ens5`.)

**B-terminal-2** — capture the cleartext on wg0:

```bash
sudo tcpdump -i wg0 -n -vv
```

### 8.2 Generate traffic from Node A

```bash
ping -c 1 10.55.0.2
```

### 8.3 What you'll see

**B-terminal-1 (`ens5`):**

```
14:23:01.123456 IP 172.31.1.10.51820 > 172.31.2.20.51820: UDP, length 128
```

A UDP datagram between the EC2 private IPs. ~120 bytes. The payload is opaque ciphertext — tcpdump shows no useful structure inside.

**B-terminal-2 (`wg0`):**

```
14:23:01.123789 IP 10.55.0.1 > 10.55.0.2: ICMP echo request, id 12345, seq 1, length 64
14:23:01.124012 IP 10.55.0.2 > 10.55.0.1: ICMP echo reply, id 12345, seq 1, length 64
```

A clean ICMP echo request/reply between the tunnel IPs. Fully decoded by tcpdump.

**Same packet, two observation points, encryption boundary in between.** The WireGuard kernel module is what sits between the two captures. Once you've seen this, you'll never need to re-derive how tunnel encapsulation works.

---

## Part 9 — Watch a Handshake on the Wire

Handshakes refresh every ~2 minutes when traffic flows, or on the first packet after a session expires. Force one immediately:

```bash
# On Node A
sudo wg-quick down wg0 && sudo wg-quick up wg0
ping -c 1 10.55.0.2
```

With tcpdump still running on `udp port 51820` in B-terminal-1, you'll see a specific sequence:

| Packet | Size | Direction | Contents |
|---|---|---|---|
| 1. Handshake initiation | 148 bytes | A → B | Ephemeral pubkey, encrypted static pubkey, encrypted timestamp |
| 2. Handshake response | 92 bytes | B → A | B's ephemeral pubkey, encrypted confirmation |
| 3. Data packets | ~120 bytes | A ↔ B | The actual ICMP, now wrapped in WG transport packets |

That's the Noise IKpsk2 pattern. One RTT to establish, then symmetric ChaCha20-Poly1305 + Poly1305 MAC for the duration of the session (rekey every ~2 min or 2^60 messages).

### 9.1 Kernel debug for deeper visibility

```bash
echo 'module wireguard +p' | sudo tee /sys/kernel/debug/dynamic_debug/control
sudo dmesg -wT
```

Now run the down/up/ping cycle again — `dmesg` shows handshake states, keepalives, rekeys, and rejection reasons in real time. Output looks like:

```
[Wed May 22 14:30:01 2026] wireguard: wg0: Receiving handshake initiation from peer 1 (172.31.1.10:51820)
[Wed May 22 14:30:01 2026] wireguard: wg0: Sending handshake response to peer 1 (172.31.1.10:51820)
[Wed May 22 14:30:01 2026] wireguard: wg0: Keypair 5 created for peer 1
```

Turn it off when done:

```bash
echo 'module wireguard -p' | sudo tee /sys/kernel/debug/dynamic_debug/control
```

---

## Part 10 — Persist Across Reboots

On both nodes:

```bash
sudo systemctl enable wg-quick@wg0
```

This enables a templated systemd unit (`wg-quick@.service`) parameterized by the interface name. At boot, it runs `wg-quick up wg0`, which reads `/etc/wireguard/wg0.conf`.

Verify:

```bash
systemctl status wg-quick@wg0
```

Test it for real:

```bash
sudo reboot
# Wait ~60s
ssh -i ./wg-lab.pem ubuntu@<node-a-public-ip>
sudo wg show
```

`latest handshake` should show a value within the last couple of minutes, no manual intervention required.

---

## Part 11 — Debugging

WireGuard fails silently by design. The protocol doesn't ACK rejected handshakes (to avoid being a fingerprinting oracle), so misconfiguration looks identical to "peer is offline." Investigate in this order.

### 11.1 Are UDP packets even arriving?

On **Node B**:

```bash
sudo tcpdump -i ens5 'udp port 51820' -n -vv
```

On **Node A**, force a handshake:

```bash
sudo wg-quick down wg0 && sudo wg-quick up wg0 && ping -c 1 10.55.0.2
```

**If B sees nothing**, the problem is below WireGuard:

| Cause | How to verify | Fix |
|---|---|---|
| SG missing UDP 51820 rule | `aws ec2 describe-security-groups --group-ids <id>` | Re-apply Terraform; check `wireguard_udp` rule exists |
| Wrong `Endpoint` in Node A's config | `grep Endpoint /etc/wireguard/wg0.conf` | Match against `terraform output node_b_private_ip` |
| Node B's wg0 not listening | `sudo ss -ulnp \| grep 51820` | Run `sudo wg-quick up wg0` again |

### 11.2 Packets arriving but no handshake?

WireGuard-level mismatch:

| Cause | Symptom | Fix |
|---|---|---|
| Wrong `PublicKey` on one side | `latest handshake: never` despite UDP traffic | `sudo wg show wg0 public-key` on each node, compare with the other node's `[Peer] PublicKey` line. Re-paste if mismatched. |
| `AllowedIPs` too narrow | Ping fails before any UDP is even sent | Verify peer's tunnel IP is inside the configured CIDR |
| System clock skew | dmesg shows "invalid initiation message" | `sudo systemctl restart systemd-timesyncd; sudo chronyc -a 'burst 4/4'` if chronyd present |

### 11.3 Handshake succeeds, ping fails?

Host routing or AllowedIPs reverse-check:

| Cause | How to verify | Fix |
|---|---|---|
| Route missing | `ip route get 10.55.0.2` doesn't say `dev wg0` | Check `Address` prefix length in config — should be `/24` not `/32` |
| Reverse AllowedIPs check fails | dmesg (with debug on) shows "invalid source IP" | Ensure peer's tunnel IP is in their `AllowedIPs` |
| MTU issue (rare on plain tunnels) | Large pings fail, small ones work | `ping -s 1400 -M do 10.55.0.2`; lower wg0 MTU if needed |

### 11.4 Useful diagnostics

```bash
# Live tunnel state
sudo wg show

# Just the handshake age
sudo wg show wg0 latest-handshakes

# Byte counters
sudo wg show wg0 transfer

# Detailed link state
ip -d link show wg0

# Effective routes
ip route show
ip route get 10.55.0.2

# Active UDP listeners
sudo ss -ulnp | grep 51820

# Kernel-level WG debug (turn on/off as needed)
echo 'module wireguard +p' | sudo tee /sys/kernel/debug/dynamic_debug/control
sudo dmesg -wT
```

---

## Part 12 — Teardown

### 12.1 Tear down WireGuard on a single node

```bash
sudo systemctl disable wg-quick@wg0
sudo wg-quick down wg0
sudo rm /etc/wireguard/wg0.conf /etc/wireguard/privatekey /etc/wireguard/publickey
```

### 12.2 Destroy the AWS infrastructure

From your local Terraform directory:

```bash
terraform destroy
```

This removes the EC2 instances, security group, key pair, and the local `wg-lab.pem` (since it's tracked in state).

---

## What's Next — Stage 1 Preview

Once Stage 0 is solid, Stage 1 layers Kubernetes on top of this same tunnel architecture. The deltas:

| Element | Stage 0 | Stage 1 |
|---|---|---|
| Nodes | 2 plain VMs | 3 VMs: 1 control plane + 2 workers, bootstrapped with kubeadm |
| What rides the tunnel | A single ICMP between tunnel IPs | All pod-to-pod traffic across nodes |
| `AllowedIPs` per peer | `<peer>/32` (just the tunnel IP) | `<peer's pod CIDR>` (e.g. `10.244.1.0/24`) |
| Routes | Implicit from the `/24` interface address | Explicit per-peer: `ip route add <peer pod cidr> dev wg0` |
| CNI | None | Reference CNI plugins (`bridge` + `host-local`), no daemon, static `/etc/cni/net.d/10-bridge.conflist` |
| Key distribution | Manual copy-paste once | Manual per-node, with pubkey published as a Node annotation |
| Pod IPAM | N/A | `host-local` reading `Node.Spec.PodCIDR` allocated by kubeadm's controller-manager |

The WireGuard layer itself stays identical. Stage 1 is fundamentally "the Stage 0 tunnel, plus pod networking on top, plus enough host routing to let pods traverse it."

When you can comfortably explain *why* each line of `wg0.conf` is what it is, *what* each tcpdump capture shows, and *which* misconfiguration produces *which* symptom — Stage 0 is done and you're ready for Stage 1.
