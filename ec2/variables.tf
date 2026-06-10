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
