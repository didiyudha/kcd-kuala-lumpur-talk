# WireGuard Stage 1 — kubeadm + Manual Mesh + Hand-Built CNI

A self-contained walkthrough for building a 3-node Kubernetes cluster on EC2, where all pod-to-pod traffic between nodes traverses a WireGuard tunnel **you configured by hand**, with a CNI built from the reference plugins (no Calico, no Cilium, no Flannel).

By the end you'll have:

- A working `kubeadm` cluster with 1 control plane + 2 workers
- A WireGuard mesh with 3 peers, configured manually on each node
- A CNI that's just `bridge` + `host-local` + `portmap` and a single JSON file
- Static routes that send pod-CIDR traffic across the encrypted tunnel
- Two pods on different workers that can ping each other, with the encrypted hop visible on `ens5` and the cleartext pod IPs visible on `wg0`

Everything Stage 0 taught you about WireGuard carries over directly — this stage layers Kubernetes networking on top of the same tunnel mechanism.

---

## Table of Contents

1. [Architecture overview](#1-architecture-overview)
2. [Prerequisites](#2-prerequisites)
3. [Part 1 — Provision with Terraform](#part-1--provision-with-terraform)
4. [Part 2 — SSH in and verify the hosts](#part-2--ssh-in-and-verify-the-hosts)
5. [Part 3 — Bootstrap the control plane with kubeadm](#part-3--bootstrap-the-control-plane-with-kubeadm)
6. [Part 4 — Join the workers](#part-4--join-the-workers)
7. [Part 5 — Inspect the (still broken) cluster](#part-5--inspect-the-still-broken-cluster)
8. [Part 6 — Build the WireGuard mesh](#part-6--build-the-wireguard-mesh)
9. [Part 7 — Hand-build the CNI](#part-7--hand-build-the-cni)
10. [Part 8 — Add static routes for pod CIDRs](#part-8--add-static-routes-for-pod-cidrs)
11. [Part 9 — Verify pod-to-pod across nodes](#part-9--verify-pod-to-pod-across-nodes)
12. [Part 10 — Observe the encryption boundary](#part-10--observe-the-encryption-boundary)
13. [Part 11 — Persist across reboots](#part-11--persist-across-reboots)
14. [Part 12 — Debugging](#part-12--debugging)
15. [Part 13 — Teardown](#part-13--teardown)
16. [What you actually built](#what-you-actually-built)

---

## 1. Architecture overview

### Address plan

| Layer | CIDR | Purpose |
|---|---|---|
| VPC underlay | `172.31.0.0/16` | EC2 `ens5` interfaces, what WireGuard rides on top of |
| WireGuard tunnel | `10.55.0.0/24` | `wg0` interfaces, one IP per node |
| Pod network | `10.244.0.0/16` | Pod IPs, allocated as `/24` per node by kubeadm's controller-manager |
| Service network | `10.96.0.0/12` | kubeadm default; kube-proxy handles this via iptables |

### Per-node identities

| Node | Role | `ens5` (private) | `wg0` (tunnel) | Pod CIDR (planned) |
|---|---|---|---|---|
| cp | control-plane | from Terraform output | `10.55.0.1/24` | `10.244.0.0/24` |
| w1 | worker | from Terraform output | `10.55.0.2/24` | `10.244.1.0/24` |
| w2 | worker | from Terraform output | `10.55.0.3/24` | `10.244.2.0/24` |

Kubeadm's controller-manager allocates pod CIDRs from `10.244.0.0/16` to nodes in join order — verify the actual assignment after joining (Part 5).

### Topology

```
                       ┌────────────────────┐
                       │   cp  (10.55.0.1)  │
                       │   pods 10.244.0/24 │
                       └─────┬──────────┬───┘
                             │          │
                  WireGuard  │          │  WireGuard
                  UDP 51820  │          │  UDP 51820
                             │          │
        ┌────────────────────┴───┐  ┌───┴────────────────────┐
        │   w1  (10.55.0.2)      │  │   w2  (10.55.0.3)      │
        │   pods 10.244.1/24     │◄─┤   pods 10.244.2/24     │
        └────────────────────────┘  └────────────────────────┘
                              WireGuard
                              UDP 51820

  Full mesh: 3 nodes × 2 peers each = 6 [Peer] blocks total across configs.
```

### What runs where

| Component | cp | w1 | w2 | Type |
|---|---|---|---|---|
| kube-apiserver | ✓ | | | static pod |
| etcd | ✓ | | | static pod |
| kube-controller-manager | ✓ | | | static pod |
| kube-scheduler | ✓ | | | static pod |
| kubelet | ✓ | ✓ | ✓ | systemd unit |
| containerd | ✓ | ✓ | ✓ | systemd unit |
| kube-proxy | ✓ | ✓ | ✓ | DaemonSet pod |
| CoreDNS | (scheduled by k8s) | (scheduled by k8s) | (scheduled by k8s) | Deployment |
| **wg-quick@wg0** | ✓ | ✓ | ✓ | systemd unit |
| **CNI plugins** | ✓ | ✓ | ✓ | binaries in /opt/cni/bin |

The bold rows are what you'll set up by hand. Everything else kubeadm handles.

---

## 2. Prerequisites

- Stage 0 complete (you understand WireGuard at the protocol level)
- AWS account with EC2 permissions and default VPC
- Terraform `>= 1.5`
- `kubectl` on your laptop (optional but useful)
- ~2 hours

---

## Part 1 — Provision with Terraform

### 1.1 Directory layout

```
wireguard-stage-1/terraform/
├── versions.tf
├── variables.tf
├── main.tf
├── outputs.tf
└── terraform.tfvars.example
```

(Refer to the provided files for full source.)

### 1.2 What this Terraform creates

- 3 × `t3.small` EC2 instances (`wg-k8s-cp`, `wg-k8s-w1`, `wg-k8s-w2`) in the first subnet of the default VPC
- 1 security group permitting:
  - TCP 22 from your IP (SSH)
  - TCP 6443 from your IP (K8s API — so you can `kubectl` from your laptop)
  - All TCP between SG members (covers etcd, kubelet, NodePort, etc.)
  - UDP 51820 between SG members (WireGuard)
  - ICMP between SG members (sanity pings)
- 1 ED25519 keypair, saved as `wg-k8s.pem`
- Cloud-init that pre-installs on every node:
  - `containerd` configured with the systemd cgroup driver
  - `kubelet`, `kubeadm`, `kubectl` (held to a specific version stream)
  - `wireguard`, `wireguard-tools`, `tcpdump`, `jq`
  - `containernetworking-plugins` (gets you `/opt/cni/bin/{bridge,host-local,loopback,portmap,...}`)
  - Required kernel modules (`overlay`, `br_netfilter`) and sysctls (`net.ipv4.ip_forward=1`, `net.bridge.bridge-nf-call-iptables=1`)
  - Swap disabled

What it deliberately does **not** do: run `kubeadm init`, write any `wg0.conf`, or create any CNI config. Those are the manual exercises.

### 1.3 Apply

```bash
cd wireguard-stage-1/terraform/
terraform init
terraform apply
```

Type `yes`. ~90 seconds.

### 1.4 Get the connection info

```bash
terraform output quick_reference
```

You'll see something like:

```
┌────────┬───────────────┬───────────────┬──────────────────────┬─────────────────┐
│  Node  │   Public IP   │  Private IP   │   Tunnel IP (wg0)    │   Pod CIDR      │
├────────┼───────────────┼───────────────┼──────────────────────┼─────────────────┤
│  cp    │ 13.x.x.x      │ 172.31.1.10   │   10.55.0.1/24       │  10.244.0.0/24  │
│  w1    │ 54.y.y.y      │ 172.31.2.20   │   10.55.0.2/24       │  10.244.1.0/24  │
│  w2    │ 18.z.z.z      │ 172.31.3.30   │   10.55.0.3/24       │  10.244.2.0/24  │
└────────┴───────────────┴───────────────┴──────────────────────┴─────────────────┘
```

Substitute your actual IPs everywhere the walkthrough uses these placeholders. Three SSH terminals — one per node — is what you want.

---

## Part 2 — SSH in and verify the hosts

Open three terminals. From the Terraform directory:

```bash
# Terminal 1 — cp
ssh -i ./wg-k8s.pem ubuntu@$(terraform output -json nodes | jq -r '.cp.public_ip')

# Terminal 2 — w1
ssh -i ./wg-k8s.pem ubuntu@$(terraform output -json nodes | jq -r '.w1.public_ip')

# Terminal 3 — w2
ssh -i ./wg-k8s.pem ubuntu@$(terraform output -json nodes | jq -r '.w2.public_ip')
```

On **all three** nodes, confirm cloud-init finished and prerequisites are present:

```bash
sudo cloud-init status --wait
test -f /var/log/userdata-complete && echo "user_data done"
which kubeadm kubelet kubectl containerd wg wg-quick
ls /opt/cni/bin/
```

Expected `/opt/cni/bin/` contents:
```
bandwidth  bridge  dhcp  firewall  host-device  host-local  ipvlan
loopback   macvlan portmap ptp     sbr          static     tuning
vlan       vrf
```

Verify swap is off, kernel modules loaded, and forwarding enabled:

```bash
swapon --show          # should print nothing
lsmod | grep -E 'overlay|br_netfilter'
sysctl net.ipv4.ip_forward net.bridge.bridge-nf-call-iptables
```

If any of those fail, the user_data didn't complete. Re-run as needed:

```bash
sudo cloud-init status --long
```

---

## Part 3 — Bootstrap the control plane with kubeadm

On **cp** (Terminal 1):

```bash
sudo kubeadm init \
  --pod-network-cidr=10.244.0.0/16 \
  --apiserver-advertise-address=$(hostname -I | awk '{print $1}') \
  --upload-certs
```

Breakdown of the flags:

- `--pod-network-cidr=10.244.0.0/16` — the cluster CIDR that controller-manager will subdivide into per-node `/24` chunks via `--allocate-node-cidrs=true`. This becomes the value you'll plug into `AllowedIPs` for each peer.
- `--apiserver-advertise-address` — the IP the apiserver binds to and advertises in the cluster certs. Using the EC2 private IP keeps the API reachable on the VPC. `hostname -I | awk '{print $1}'` resolves to `ens5`'s address.
- `--upload-certs` — uploads control-plane certs as a Secret so additional control-plane nodes could join later. Not needed for our single-cp setup, but harmless.

Init takes 60–90 seconds. On success, the last block of output gives you:

```
Your Kubernetes control-plane has initialized successfully!

To start using your cluster, you need to run the following as a regular user:

  mkdir -p $HOME/.kube
  sudo cp -i /etc/kubernetes/admin.conf $HOME/.kube/config
  sudo chown $(id -u):$(id -g) $HOME/.kube/config

...

Then you can join any number of worker nodes by running the following on each as root:

kubeadm join 172.31.1.10:6443 --token abc123.xxxxxxx \
    --discovery-token-ca-cert-hash sha256:abcdef...
```

**Copy the `kubeadm join ...` command** — you'll paste it on w1 and w2 in Part 4. The token expires in 24h. If you need a fresh one later: `sudo kubeadm token create --print-join-command`.

Configure `kubectl` on cp:

```bash
mkdir -p $HOME/.kube
sudo cp -i /etc/kubernetes/admin.conf $HOME/.kube/config
sudo chown $(id -u):$(id -g) $HOME/.kube/config
```

Verify the control plane is alive:

```bash
kubectl get pods -n kube-system
```

You'll see something like:

```
NAME                         READY   STATUS    RESTARTS   AGE
coredns-xxx-yyy              0/1     Pending   0          1m   ← waiting on CNI
coredns-xxx-zzz              0/1     Pending   0          1m   ← waiting on CNI
etcd-cp                      1/1     Running   0          1m
kube-apiserver-cp            1/1     Running   0          1m
kube-controller-manager-cp   1/1     Running   0          1m
kube-proxy-xxxxx             1/1     Running   0          1m
kube-scheduler-cp            1/1     Running   0          1m
```

CoreDNS pods are `Pending` because they need pod networking, which doesn't exist yet. That's correct — we haven't built the CNI.

```bash
kubectl get nodes
```

You'll see `cp` as `NotReady`:

```
NAME   STATUS     ROLES           AGE   VERSION
cp     NotReady   control-plane   2m    v1.31.x
```

The `Ready` condition flips to `True` when kubelet finds a working CNI. Don't worry — this is the expected intermediate state.

### 3.1 (Optional) Copy kubeconfig to your laptop

If you want to `kubectl` from your laptop without SSHing every time:

```bash
# On your laptop, from the Terraform directory
scp -i ./wg-k8s.pem ubuntu@$(terraform output -raw control_plane_public_ip):~/.kube/config /tmp/wg-k8s-config
# Rewrite the server address to the public IP
sed -i.bak "s#server:.*#server: https://$(terraform output -raw control_plane_public_ip):6443#" /tmp/wg-k8s-config
export KUBECONFIG=/tmp/wg-k8s-config
kubectl get nodes
```

The apiserver cert was issued for both the private IP and `kubernetes.default.svc.cluster.local`, **not** for the public IP, so you'll need `--insecure-skip-tls-verify=true` *or* edit the cert SANs (the latter requires re-issuing). For the lab, `--insecure-skip-tls-verify` is fine:

```bash
kubectl --insecure-skip-tls-verify get nodes
```

---

## Part 4 — Join the workers

On **w1** (Terminal 2), paste the `kubeadm join` command from Part 3 (with `sudo`):

```bash
sudo kubeadm join 172.31.1.10:6443 --token abc123.xxxxxxx \
    --discovery-token-ca-cert-hash sha256:abcdef...
```

Output:

```
[preflight] Running pre-flight checks
[preflight] Reading configuration from the cluster...
...
This node has joined the cluster:
* Certificate signing request was sent to apiserver and a response was received.
* The Kubelet was informed of the new secure connection details.

Run 'kubectl get nodes' on the control-plane to see this node join the cluster.
```

Repeat on **w2** (Terminal 3).

Back on cp:

```bash
kubectl get nodes
```

```
NAME   STATUS     ROLES           AGE     VERSION
cp     NotReady   control-plane   8m      v1.31.x
w1     NotReady   <none>          2m      v1.31.x
w2     NotReady   <none>          1m      v1.31.x
```

All three nodes joined but `NotReady` — still no CNI. That's expected.

---

## Part 5 — Inspect the (still broken) cluster

Before fixing things, look at what the controller-manager already did. From cp:

```bash
kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}: {.spec.podCIDR}{"\n"}{end}'
```

Output:

```
cp: 10.244.0.0/24
w1: 10.244.1.0/24
w2: 10.244.2.0/24
```

This is the key fact for everything that follows: **kubeadm's controller-manager has already allocated a unique `/24` to each node**, written into the immutable `Node.Spec.PodCIDR` field. Your CNI's IPAM and your WireGuard `AllowedIPs` need to match these CIDRs exactly.

If your allocation differs from the table in Part 1 (e.g. w1 got `.2.0/24` and w2 got `.1.0/24`), use what `kubectl` actually shows — substitute consistently throughout the rest of the walkthrough.

You can also see the planned config on each node:

```bash
# On any worker
ls /etc/cni/net.d/
```

Empty — no CNI config exists yet. This is why kubelet won't mark the node `Ready`.

```bash
# On any node
journalctl -u kubelet --no-pager | grep -i "network plugin" | tail -5
```

You'll see repeated messages like:

```
Network plugin returns error: cni plugin not initialized
```

Kubelet checks for `/etc/cni/net.d/*.conflist` on every container creation. With no config present, it errors out and leaves the node not-ready. The fix is what we're about to do in Parts 6, 7, 8.

---

## Part 6 — Build the WireGuard mesh

### 6.1 Generate keys on every node

On **each of cp, w1, w2**:

```bash
sudo install -d -m 700 /etc/wireguard
sudo sh -c '(umask 077; wg genkey | tee /etc/wireguard/privatekey | wg pubkey > /etc/wireguard/publickey)'
sudo cat /etc/wireguard/publickey
```

Copy the three public keys to a scratch file on your laptop:

```
pub_cp: <paste from cp>
pub_w1: <paste from w1>
pub_w2: <paste from w2>
```

Also note the three private IPs (from `terraform output quick_reference`).

### 6.2 Write `wg0.conf` on cp

```bash
sudo tee /etc/wireguard/wg0.conf > /dev/null <<'EOF'
[Interface]
PrivateKey = PASTE_priv_cp
Address    = 10.55.0.1/24
ListenPort = 51820

# Peer: w1
[Peer]
PublicKey  = PASTE_pub_w1
AllowedIPs = 10.55.0.2/32, 10.244.1.0/24
Endpoint   = 172.31.2.20:51820
PersistentKeepalive = 25

# Peer: w2
[Peer]
PublicKey  = PASTE_pub_w2
AllowedIPs = 10.55.0.3/32, 10.244.2.0/24
Endpoint   = 172.31.3.30:51820
PersistentKeepalive = 25
EOF
sudo chmod 600 /etc/wireguard/wg0.conf
sudo vi /etc/wireguard/wg0.conf
```

Substitute:
- `PASTE_priv_cp` → contents of `/etc/wireguard/privatekey` on cp
- `PASTE_pub_w1`, `PASTE_pub_w2` → from your scratch file
- `172.31.2.20`, `172.31.3.30` → w1's and w2's actual private IPs

**The crucial Stage-1 change**: `AllowedIPs` is a comma-separated list with two CIDRs:
- `10.55.0.2/32` — w1's tunnel IP
- `10.244.1.0/24` — w1's pod CIDR (from `kubectl get node w1 -o jsonpath='{.spec.podCIDR}'`)

This is what makes pod traffic ride the tunnel. Any packet destined to `10.244.1.x` matches this peer entry → encrypted to `pub_w1` → sent to w1's endpoint.

### 6.3 Write `wg0.conf` on w1

```bash
sudo tee /etc/wireguard/wg0.conf > /dev/null <<'EOF'
[Interface]
PrivateKey = PASTE_priv_w1
Address    = 10.55.0.2/24
ListenPort = 51820

# Peer: cp
[Peer]
PublicKey  = PASTE_pub_cp
AllowedIPs = 10.55.0.1/32, 10.244.0.0/24
Endpoint   = 172.31.1.10:51820
PersistentKeepalive = 25

# Peer: w2
[Peer]
PublicKey  = PASTE_pub_w2
AllowedIPs = 10.55.0.3/32, 10.244.2.0/24
Endpoint   = 172.31.3.30:51820
PersistentKeepalive = 25
EOF
sudo chmod 600 /etc/wireguard/wg0.conf
sudo vi /etc/wireguard/wg0.conf
```

### 6.4 Write `wg0.conf` on w2

```bash
sudo tee /etc/wireguard/wg0.conf > /dev/null <<'EOF'
[Interface]
PrivateKey = PASTE_priv_w2
Address    = 10.55.0.3/24
ListenPort = 51820

# Peer: cp
[Peer]
PublicKey  = PASTE_pub_cp
AllowedIPs = 10.55.0.1/32, 10.244.0.0/24
Endpoint   = 172.31.1.10:51820
PersistentKeepalive = 25

# Peer: w1
[Peer]
PublicKey  = PASTE_pub_w1
AllowedIPs = 10.55.0.2/32, 10.244.1.0/24
Endpoint   = 172.31.2.20:51820
PersistentKeepalive = 25
EOF
sudo chmod 600 /etc/wireguard/wg0.conf
sudo vi /etc/wireguard/wg0.conf
```

### 6.5 Sanity-check the peer table

Before bringing up, verify the mesh is symmetric. Each pubkey should appear in exactly **two** `[Peer]` blocks across the three configs (once on each of the two nodes that aren't itself).

The shape that has to be right:

| In config of | `[Peer]` PublicKey is | `AllowedIPs` for that peer |
|---|---|---|
| cp | pub_w1 | 10.55.0.2/32, 10.244.1.0/24 |
| cp | pub_w2 | 10.55.0.3/32, 10.244.2.0/24 |
| w1 | pub_cp | 10.55.0.1/32, 10.244.0.0/24 |
| w1 | pub_w2 | 10.55.0.3/32, 10.244.2.0/24 |
| w2 | pub_cp | 10.55.0.1/32, 10.244.0.0/24 |
| w2 | pub_w1 | 10.55.0.2/32, 10.244.1.0/24 |

Six peer blocks total across the cluster. Each row in this table corresponds to one peer block.

### 6.6 Bring up the tunnels

On **each** node:

```bash
sudo wg-quick up wg0
```

Verify on every node:

```bash
ip addr show wg0
sudo wg show
```

You want to see (on cp):

```
interface: wg0
  public key: <pub_cp>
  ...

peer: <pub_w1>
  endpoint: 172.31.2.20:51820
  allowed ips: 10.55.0.2/32, 10.244.1.0/24
  latest handshake: 5 seconds ago
  ...

peer: <pub_w2>
  endpoint: 172.31.3.30:51820
  allowed ips: 10.55.0.3/32, 10.244.2.0/24
  latest handshake: 7 seconds ago
  ...
```

Cross-tunnel pings should work:

```bash
# From cp
ping -c 2 10.55.0.2   # w1
ping -c 2 10.55.0.3   # w2

# From w1
ping -c 2 10.55.0.1   # cp
ping -c 2 10.55.0.3   # w2
```

Also notice the routing table now has pod-CIDR routes installed automatically by `wg-quick`:

```bash
ip route show
```

```
default via 172.31.0.1 dev ens5 ...
10.55.0.0/24 dev wg0 proto kernel scope link src 10.55.0.1
10.244.1.0/24 dev wg0 scope link    ← from cp's AllowedIPs for w1
10.244.2.0/24 dev wg0 scope link    ← from cp's AllowedIPs for w2
172.31.0.0/20 dev ens5 ...
```

`wg-quick` reads each peer's `AllowedIPs` and adds a route for any CIDR that isn't already on-link via the `Address`. That's why pod traffic across nodes will find its way into `wg0` without any explicit `ip route add` from you — except for one important detail covered in Part 8.

---

## Part 7 — Hand-build the CNI

This is where most of the conceptual leap happens. You're going to drop a single JSON file at `/etc/cni/net.d/10-bridge.conflist` on each node, and that — combined with the binaries already at `/opt/cni/bin/` — is your entire CNI.

### 7.1 What kubelet does when it needs a pod sandbox

When kubelet wants to create a pod, it asks containerd to create the sandbox. containerd in turn:

1. Reads `/etc/cni/net.d/*.conflist` (lexically first wins)
2. For each plugin listed in the conf, invokes the binary at `/opt/cni/bin/<plugin-name>`
3. Passes a JSON spec via stdin and environment variables (`CNI_COMMAND=ADD`, `CNI_CONTAINERID=...`, `CNI_NETNS=/var/run/netns/...`, etc.)
4. The plugin sets up the namespace's network interfaces and prints the result JSON to stdout

So "writing a CNI" at this level is: pick which plugins to chain, write the JSON, ensure the binaries exist.

### 7.2 Plugins we'll chain

| Plugin | What it does |
|---|---|
| `bridge` | Creates a Linux bridge on the host (e.g. `cni0`), creates a veth pair, puts one end in the pod netns and the other on the bridge |
| `host-local` | IPAM — allocates an IP from a configured CIDR by writing files under `/var/lib/cni/networks/<network-name>/` |
| `portmap` | Sets up iptables DNAT rules for any `hostPort` declared on the pod |

### 7.3 The CNI config

On **each node**, write `/etc/cni/net.d/10-bridge.conflist`. The only value that differs per node is the IPAM `subnet`.

**On cp** (Pod CIDR `10.244.0.0/24`):

```bash
sudo tee /etc/cni/net.d/10-bridge.conflist > /dev/null <<'EOF'
{
  "cniVersion": "1.0.0",
  "name": "wg-k8s-net",
  "plugins": [
    {
      "type": "bridge",
      "bridge": "cni0",
      "isGateway": true,
      "ipMasq": false,
      "hairpinMode": true,
      "ipam": {
        "type": "host-local",
        "ranges": [
          [
            { "subnet": "10.244.0.0/24" }
          ]
        ],
        "routes": [
          { "dst": "0.0.0.0/0" }
        ]
      }
    },
    {
      "type": "portmap",
      "capabilities": { "portMappings": true }
    }
  ]
}
EOF
```

**On w1** (Pod CIDR `10.244.1.0/24`): same file, change the subnet to `10.244.1.0/24`.

**On w2** (Pod CIDR `10.244.2.0/24`): same file, change the subnet to `10.244.2.0/24`.

You can confirm per-node CIDR before writing:

```bash
kubectl get node $(hostname) -o jsonpath='{.spec.podCIDR}'    # on cp (kubectl works)
# on workers, get it from the cp:
ssh ... 'kubectl get node w1 -o jsonpath="{.spec.podCIDR}"'
```

### 7.4 Field-by-field breakdown

| Field | Why this value |
|---|---|
| `cniVersion: 1.0.0` | Recent spec; matches the plugins shipped with `containernetworking-plugins` |
| `name: wg-k8s-net` | Logical network name. IPAM state lives under `/var/lib/cni/networks/wg-k8s-net/` keyed by this name. |
| `bridge: cni0` | Linux bridge interface name. Convention; could be anything. |
| `isGateway: true` | Assigns the first IP in the CIDR (e.g. `10.244.1.1`) to the bridge itself. Pods use this as their default gateway. |
| `ipMasq: false` | **Important**: don't masquerade pod-CIDR traffic to the node's IP. We want pod IPs preserved end-to-end (that's the whole point of having a pod network). Masquerading would break cross-node communication because the receiving node would see node IPs, not pod IPs. |
| `hairpinMode: true` | Allows a pod to reach itself via its Service IP if it happens to be the backend. Without this, kube-proxy's DNAT to your own IP loops back at the bridge but is dropped because Linux bridges don't reflect packets out the same port by default. |
| `ipam.type: host-local` | The reference IPAM plugin. Doesn't talk to any control plane; just tracks allocations in `/var/lib/cni/networks/`. Perfectly fine because each node owns its own non-overlapping `/24`. |
| `ipam.ranges[*].subnet` | The per-node `/24` from `Node.Spec.PodCIDR`. |
| `ipam.routes` | Routes to install inside the pod's netns. `0.0.0.0/0` makes the bridge gateway the pod's default route, so all pod-egress goes via the bridge → host routing → wg0 (for other pod CIDRs) or default route (for everything else). |
| `portmap` plugin | Chained second. Doesn't touch the netns; only adds iptables NAT rules for `hostPort`. |

### 7.5 Wait — what's missing?

You may have noticed: nothing in this CNI config knows about WireGuard, knows about other nodes, or installs any routes for cross-node pod traffic. That's deliberate. The reference plugins are **local** — they configure the pod's namespace and the bridge on the host, nothing else.

Cross-node routing is what Part 8 sets up. Without it, pods on w1 can talk to other pods on w1 (via the bridge) but not to pods on w2.

### 7.6 Watch kubelet flip nodes to Ready

The moment a valid `/etc/cni/net.d/*.conflist` appears, kubelet retries sandbox creation. Within ~30 seconds:

```bash
kubectl get nodes
```

```
NAME   STATUS   ROLES           AGE   VERSION
cp     Ready    control-plane   15m   v1.31.x
w1     Ready    <none>          10m   v1.31.x
w2     Ready    <none>          9m    v1.31.x
```

And CoreDNS comes up:

```bash
kubectl get pods -n kube-system
```

```
coredns-xxx-yyy              1/1     Running   0          15m
coredns-xxx-zzz              1/1     Running   0          15m
```

Each CoreDNS pod has an IP from the pod CIDR of the node it landed on. `kubectl get pods -n kube-system -o wide` shows you which.

---

## Part 8 — Add static routes for pod CIDRs

Pause and ask yourself: do pods on different nodes already have connectivity?

```bash
kubectl run test-cp --image=nicolaka/netshoot --restart=Never --overrides='{"spec":{"nodeName":"cp"}}' -- sleep 3600
kubectl run test-w1 --image=nicolaka/netshoot --restart=Never --overrides='{"spec":{"nodeName":"w1"}}' -- sleep 3600
kubectl wait --for=condition=Ready pod/test-cp pod/test-w1 --timeout=60s
kubectl get pods -o wide
```

Pick the pod IP of `test-w1` (say `10.244.1.5`). Try pinging it from `test-cp`:

```bash
kubectl exec test-cp -- ping -c 3 10.244.1.5
```

**It works.** Surprise! Why?

Because in Part 6.6 you saw that `wg-quick` already added these routes to the kernel:

```
10.244.1.0/24 dev wg0 scope link
10.244.2.0/24 dev wg0 scope link
```

This was a side effect of putting the pod CIDRs into `AllowedIPs`. `wg-quick` walks every peer's `AllowedIPs` and adds routes for any CIDR not already on-link. So as soon as the WireGuard mesh came up, cross-node pod routing was already in place.

### 8.1 What if I had used `wg setconf` instead of `wg-quick`?

If you'd brought up the interface manually (`ip link add`, `wg setconf`, `ip addr add`, `ip link set up`), the routes would *not* have been added — `wg setconf` is the low-level config loader and doesn't touch the routing table. You'd then need to add them by hand:

```bash
# On cp, manually
sudo ip route add 10.244.1.0/24 dev wg0
sudo ip route add 10.244.2.0/24 dev wg0
```

The fact that `wg-quick` automates this is the entire reason it exists. The mental model is: **`AllowedIPs` is simultaneously the cryptokey routing table (peer selection) and the kernel routing table (interface selection)**, and `wg-quick` synchronizes the two.

### 8.2 Verify the routes look right

On each node:

```bash
ip route show
```

You should see routes for the **other** two nodes' pod CIDRs via `wg0`, but not for the local node's CIDR (which lives on `cni0`):

```
# On cp
10.244.0.0/24 dev cni0 proto kernel scope link src 10.244.0.1  ← local
10.244.1.0/24 dev wg0 scope link                                 ← to w1
10.244.2.0/24 dev wg0 scope link                                 ← to w2
```

`cni0` doesn't appear until the first pod is created on the node — the bridge is created lazily by the bridge plugin on first invocation.

---

## Part 9 — Verify pod-to-pod across nodes

If you ran the test in Part 8, you've already done this. Let's do a cleaner verification.

```bash
# Two pods, pinned to different workers
kubectl run nshoot-1 --image=nicolaka/netshoot --restart=Never \
  --overrides='{"spec":{"nodeName":"w1"}}' -- sleep 3600
kubectl run nshoot-2 --image=nicolaka/netshoot --restart=Never \
  --overrides='{"spec":{"nodeName":"w2"}}' -- sleep 3600
kubectl wait --for=condition=Ready pod/nshoot-1 pod/nshoot-2 --timeout=60s

kubectl get pods -o wide
```

Output:

```
NAME       READY  STATUS   IP            NODE
nshoot-1   1/1    Running  10.244.1.5    w1
nshoot-2   1/1    Running  10.244.2.4    w2
```

Now test connectivity in both directions:

```bash
# Ping nshoot-2 from nshoot-1
kubectl exec nshoot-1 -- ping -c 3 10.244.2.4

# Ping nshoot-1 from nshoot-2
kubectl exec nshoot-2 -- ping -c 3 10.244.1.5
```

Both should succeed. Optional: confirm DNS works through CoreDNS:

```bash
kubectl exec nshoot-1 -- nslookup kubernetes.default
```

Should resolve `kubernetes.default.svc.cluster.local` to `10.96.0.1` (the cluster's first Service IP, the apiserver).

---

## Part 10 — Observe the encryption boundary

Same exercise as Stage 0 §8, but now carrying real pod-to-pod traffic.

### 10.1 Set up captures on w2

Two SSH terminals on w2:

**w2-terminal-1** (encrypted UDP on the EC2 interface):

```bash
PHYS=$(ip route get 8.8.8.8 | awk '{print $5; exit}')
sudo tcpdump -i $PHYS 'udp port 51820' -n -vv
```

**w2-terminal-2** (cleartext on wg0):

```bash
sudo tcpdump -i wg0 -n -vv
```

### 10.2 Generate pod-to-pod traffic from w1

From your kubectl session:

```bash
kubectl exec nshoot-1 -- ping -c 5 10.244.2.4
```

### 10.3 What you'll see

**On `ens5` (w2-terminal-1):**

```
14:30:01.123 IP 172.31.2.20.51820 > 172.31.3.30.51820: UDP, length 128
14:30:01.124 IP 172.31.3.30.51820 > 172.31.2.20.51820: UDP, length 128
```

Encrypted UDP between the EC2 node IPs. The fact that this carries pod traffic is completely invisible to the underlying VPC — as far as AWS routing is concerned, this is just two EC2 hosts talking UDP.

**On `wg0` (w2-terminal-2):**

```
14:30:01.123 IP 10.244.1.5 > 10.244.2.4: ICMP echo request, id 12345, seq 1, length 64
14:30:01.124 IP 10.244.2.4 > 10.244.1.5: ICMP echo reply, id 12345, seq 1, length 64
```

Cleartext ICMP with **pod IPs as source and destination**. The pods have no idea they're talking through an encrypted tunnel — they just see each other at routable IPs.

This is the moment that earns every minute spent in Parts 6–8. Pod traffic is end-to-end encrypted between nodes, with the encryption transparent to applications.

### 10.4 The full hop list

A packet from `nshoot-1` (pod on w1) to `nshoot-2` (pod on w2) traverses:

1. Inside `nshoot-1`'s netns → veth → bridge `cni0` on w1
2. Routed by w1's kernel: dest `10.244.2.0/24` matches `dev wg0`
3. WireGuard kernel module on w1: matches peer for w2 → encrypts with session key → wraps in UDP
4. UDP packet via `ens5` → VPC routing → w2's `ens5`
5. WireGuard kernel module on w2: decrypts → verifies inner src IP is in peer w1's AllowedIPs → emits cleartext on `wg0`
6. Routed by w2's kernel: dest `10.244.2.4` matches `dev cni0`
7. Bridge `cni0` → veth → inside `nshoot-2`'s netns

Seven distinct hops, three of them inside the kernel networking stack on each side. tcpdump on `wg0` shows you the boundary between steps 5 and 6; tcpdump on `ens5` shows you the boundary between steps 4 and 5.

---

## Part 11 — Persist across reboots

Tunnel persistence — on **each** node:

```bash
sudo systemctl enable wg-quick@wg0
```

Test by rebooting one worker:

```bash
sudo reboot
# Wait ~60s, SSH back in
sudo wg show
ip route show
kubectl get pods -o wide   # (from cp)
```

The tunnel should come back, pod routes should reappear, and any pods on that worker should be reachable again.

CNI persistence is automatic — the conf file at `/etc/cni/net.d/10-bridge.conflist` is on disk; containerd re-reads it on every sandbox creation.

---

## Part 12 — Debugging

### 12.1 Node won't go Ready

Symptoms: `kubectl get nodes` shows `NotReady` for one or more nodes.

```bash
# On the affected node
journalctl -u kubelet -f
```

Look for:
- `cni plugin not initialized` → no conf file at `/etc/cni/net.d/`
- `failed to find plugin "bridge"` → `/opt/cni/bin/bridge` missing (check `containernetworking-plugins` is installed)
- `failed to set bridge addr: cni0 already has an IP address different from ...` → stale bridge from previous run; `sudo ip link del cni0` and retry

### 12.2 Pod stuck in ContainerCreating

```bash
kubectl describe pod <pod-name>
```

Look at events. Common ones:
- `NetworkPlugin cni failed to set up pod` → CNI failure; check `journalctl -u kubelet` for the exact plugin error
- `failed to allocate for range 0` → IPAM exhausted; check `/var/lib/cni/networks/wg-k8s-net/` for leaked allocations; delete files for IPs that aren't actually in use

### 12.3 Cross-node pod ping fails

Layer-by-layer:

```bash
# Layer 1: WireGuard tunnel up between the two nodes?
# On the source node:
ping -c 2 <dest-node-wg0-ip>      # should work
sudo wg show                       # latest handshake fresh?

# Layer 2: Does the source node have a route to the dest pod CIDR via wg0?
ip route get <dest-pod-ip>
# Expected: "via 10.55.0.X dev wg0 src 10.244.X.X"

# Layer 3: Does the source node send packets to wg0 and they leave encrypted?
sudo tcpdump -i wg0 host <dest-pod-ip>
sudo tcpdump -i ens5 udp port 51820 and host <dest-node-private-ip>

# Layer 4: Does the dest node receive and decrypt?
# On the dest node:
sudo tcpdump -i ens5 udp port 51820
sudo tcpdump -i wg0 host <source-pod-ip>

# Layer 5: Does the dest node route correctly to its pod?
ip route get <dest-pod-ip>
# Expected: "dev cni0 src 10.244.X.1"
```

If layer 1 fails: WireGuard issue — re-check pubkeys and Endpoints (see Stage 0 §11).
If layer 2 fails: pod CIDR not in any peer's `AllowedIPs`, or `wg-quick down/up wg0` needed to re-add routes.
If layer 3 succeeds but layer 4 doesn't: SG blocking UDP 51820? AllowedIPs mismatch on receive?
If layer 5 fails: bridge `cni0` not up; first pod on that node hasn't been created yet?

### 12.4 The encryption-boundary cross-check

The most powerful single test:

```bash
# Terminal 1 on dest node
sudo tcpdump -i wg0 host <source-pod-ip> -n

# Trigger traffic, e.g. ping from source pod

# If terminal 1 shows the ICMP cleartext:
#   - WG decrypted successfully
#   - Kernel routed it onto wg0
#   - Problem is downstream: bridge or pod netns

# If terminal 1 is silent but `tcpdump -i ens5 udp port 51820` shows packets arriving:
#   - WG dropped the packet — most likely AllowedIPs source-check failed
#   - Turn on debug: echo 'module wireguard +p' | sudo tee /sys/kernel/debug/dynamic_debug/control
```

### 12.5 Useful one-shot diagnostics

```bash
# All node IPs and CIDRs at a glance
kubectl get nodes -o custom-columns=NAME:.metadata.name,POD_CIDR:.spec.podCIDR,INTERNAL_IP:.status.addresses[?\(@.type==\"InternalIP\"\)].address

# All WG peer state on a node
sudo wg show all dump

# All routes on a node, filtered to pod CIDRs
ip route show | grep 10.244

# All current IPAM allocations on a node
ls /var/lib/cni/networks/wg-k8s-net/ 2>/dev/null
```

---

## Part 13 — Teardown

### 13.1 Reset kubeadm cleanly (optional, for re-doing)

On each node, before destroying:

```bash
sudo kubeadm reset --force
sudo rm -rf /etc/cni/net.d/* /var/lib/cni/networks/* /var/lib/etcd
sudo wg-quick down wg0 || true
sudo systemctl disable wg-quick@wg0 || true
sudo iptables -F && sudo iptables -t nat -F && sudo iptables -t mangle -F
```

### 13.2 Destroy infrastructure

```bash
cd wireguard-stage-1/terraform/
terraform destroy
```

---

## What you actually built

A working Kubernetes cluster with:

- **3 nodes** bootstrapped by `kubeadm`
- **Pod networking** provided by 90 lines of JSON + the reference CNI plugins (no daemon, no controller, no operator)
- **Cross-node encryption** provided by a hand-configured WireGuard mesh — every cross-node pod packet traverses ChaCha20-Poly1305
- **Standard Kubernetes semantics** — Services work via kube-proxy iptables, DNS via CoreDNS, Deployments work, anti-affinity works, anything that only needs pod-IP-to-pod-IP connectivity works

And — more importantly — a **mental model** for what every "real" CNI is automating. When you read Cilium's WireGuard code, or Calico's WireGuard mode, or Kilo, the entire architecture will be legible:

| What you did manually | What a CNI automates |
|---|---|
| Generated keypair on each node | Same — usually at first start, persisted to a file or Secret |
| Pasted pubkeys into peer configs | Watches `Node` objects for a pubkey annotation, programs the local wg0 peer table |
| Wrote `[Peer]` blocks with `AllowedIPs` covering pod CIDRs | Reads `Node.Spec.PodCIDR` (or its own IPAM), writes equivalent peer table via netlink |
| Set `Endpoint` to each node's private IP | Reads `Node.Status.addresses[InternalIP]`, sets endpoint |
| Wrote `/etc/cni/net.d/10-bridge.conflist` per node | The CNI installer writes its own conflist; the CNI plugin reads node-local config from a ConfigMap or its agent |
| Relied on `wg-quick` to add pod-CIDR routes | The CNI agent installs the same routes (or uses eBPF to bypass the routing table entirely, like Cilium) |

The mechanism is identical. The automation is what scales it from 3 nodes to 500.

### Where to go from here

- **Stage 1.5**: Remove kube-proxy. Re-init the cluster with `kubeadm init --skip-phases=addon/kube-proxy`. Now `ClusterIP` Services don't work — pods can only reach each other by pod IP. Understand exactly why (no iptables DNAT for Service IPs), then either write iptables rules by hand or read how Cilium replaces kube-proxy with eBPF.
- **Stage 2**: Replace your manual setup with [Kilo](https://github.com/squat/kilo). It's a single binary that does exactly what you just did, automated. Read its source — ~3500 lines of Go, very legible — and recognize every piece.
- **Stage 3**: Switch to Cilium with WireGuard transparent encryption enabled. Now you're looking at a real production-grade CNI, and you have the context to read its WireGuard module and understand exactly what it's doing.

Done.
