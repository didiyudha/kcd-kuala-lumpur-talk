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
