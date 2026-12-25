variable "region" {
  description = "AWS region for the deployment."
  type        = string
  default     = "ap-south-1"
}

variable "instance_type" {
  description = "EC2 instance type for the Ubuntu Docker host."
  type        = string
  default     = "t3.medium"
}

variable "ssh_public_key_path" {
  description = "Path to the public SSH key to import into EC2."
  type        = string
  default     = "~/.ssh/ecom.pub"
}

variable "ssh_cidr" {
  description = "IPv4 CIDR allowed to reach SSH, such as 203.0.113.10/32."
  type        = string

  validation {
    condition     = can(cidrnetmask(var.ssh_cidr))
    error_message = "ssh_cidr must be a valid IPv4 CIDR, such as 203.0.113.10/32."
  }
}
