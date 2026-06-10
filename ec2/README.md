# WireGuard Lab — Terraform

Provisions two Ubuntu 24.04 EC2 instances in the default VPC for the WireGuard Stage 0 exercise.

## What it creates

- 2 × `t3.micro` EC2 instances (`wg-lab-node-a`, `wg-lab-node-b`) in the first subnet of the default VPC
- 1 security group permitting:
  - TCP 22 from your current public IP (auto-detected via `checkip.amazonaws.com`)
  - UDP 51820 between SG members (WireGuard)
  - ICMP between SG members (sanity pings)
- 1 ED25519 SSH keypair, with the private key saved as `wg-lab.pem` alongside the `.tf` files
- `wireguard`, `wireguard-tools`, and `tcpdump` pre-installed via cloud-init

The instances are intentionally *not* configured for WireGuard. Key generation, `wg0.conf`, and `wg-quick up` are the manual exercise.

## Prerequisites

- Terraform `>= 1.5`
- AWS credentials in the environment (e.g. `AWS_PROFILE`, `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`, or an SSO session)
- The credentials need permissions for EC2 (instances, key pairs, security groups) and the ability to read the default VPC

## Usage

```bash
terraform init
terraform apply
```

After apply completes:

```bash
# All outputs at once
terraform output

# Just the SSH commands
terraform output ssh_commands
```

The `node_a_private_ip` and `node_b_private_ip` outputs are the values to plug into each peer's `wg0.conf` as `Endpoint`.

## Variables

| Variable | Default | Notes |
|---|---|---|
| `region` | `ap-southeast-1` | Override for other regions, e.g. `ap-southeast-3` for Jakarta |
| `instance_type` | `t3.micro` | Plenty for this lab |
| `ssh_allowed_cidr` | _auto-detected_ | Override if your IP changes mid-session |
| `name_prefix` | `wg-lab` | Applied to all resource names |

Override via `terraform.tfvars` (see `terraform.tfvars.example`) or `-var` flags.

## Cleanup

```bash
terraform destroy
```

The local `wg-lab.pem` is tracked in state and removed on destroy.
