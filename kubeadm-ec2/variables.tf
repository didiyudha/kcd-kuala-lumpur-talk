variable "region" {
  description = "AWS region for the lab."
  type        = string
  default     = "ap-southeast-1"
}

variable "instance_type" {
  description = "EC2 instance type. t3.small gives kubeadm enough RAM (2GB)."
  type        = string
  default     = "t3.small"
}

variable "ssh_allowed_cidr" {
  description = "CIDR allowed to SSH and to reach the K8s API. When null, your current public IP is auto-detected and used as a /32."
  type        = string
  default     = null
}

variable "name_prefix" {
  description = "Name prefix applied to all resources."
  type        = string
  default     = "wg-k8s"
}

variable "k8s_version" {
  description = "Kubernetes version stream for the apt repo (e.g. 1.31, 1.32)."
  type        = string
  default     = "1.31"
}
