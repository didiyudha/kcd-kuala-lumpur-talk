output "nodes" {
  description = "Per-node connection details."
  value = {
    for k, inst in aws_instance.node : k => {
      role        = local.node_roles[k]
      public_ip   = inst.public_ip
      private_ip  = inst.private_ip
      ssh_command = "ssh -i ${local_sensitive_file.private_key.filename} ubuntu@${inst.public_ip}"
    }
  }
}

output "control_plane_public_ip" {
  description = "Public IP of the control-plane node (for kubectl from your laptop)."
  value       = aws_instance.node["cp"].public_ip
}

output "control_plane_private_ip" {
  description = "Private IP of the control-plane node (kubeadm uses this internally)."
  value       = aws_instance.node["cp"].private_ip
}

output "ssh_key_path" {
  description = "Local path to the generated SSH private key."
  value       = local_sensitive_file.private_key.filename
}

output "ssh_allowed_cidr" {
  description = "Source CIDR allowed to SSH and reach the K8s API."
  value       = local.ssh_cidr
}

output "quick_reference" {
  description = "Copy/paste reference table for the walkthrough."
  value       = <<-EOT

    ┌────────┬───────────────┬───────────────┬──────────────────────┬─────────────────┐
    │  Node  │   Public IP   │  Private IP   │   Tunnel IP (wg0)    │   Pod CIDR      │
    ├────────┼───────────────┼───────────────┼──────────────────────┼─────────────────┤
    │  cp    │ ${format("%-13s", aws_instance.node["cp"].public_ip)} │ ${format("%-13s", aws_instance.node["cp"].private_ip)} │   10.55.0.1/24       │  10.244.0.0/24  │
    │  w1    │ ${format("%-13s", aws_instance.node["w1"].public_ip)} │ ${format("%-13s", aws_instance.node["w1"].private_ip)} │   10.55.0.2/24       │  10.244.1.0/24  │
    │  w2    │ ${format("%-13s", aws_instance.node["w2"].public_ip)} │ ${format("%-13s", aws_instance.node["w2"].private_ip)} │   10.55.0.3/24       │  10.244.2.0/24  │
    └────────┴───────────────┴───────────────┴──────────────────────┴─────────────────┘

    Pod CIDRs above are the planned allocation. Kubeadm's controller-manager
    actually decides per-node CIDRs at join time — verify with:
      kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}: {.spec.podCIDR}{"\n"}{end}'
  EOT
}
