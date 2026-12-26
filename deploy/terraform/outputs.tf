output "ip" {
  description = "Public Elastic IPv4 address for DNS and Ansible."
  value       = aws_eip.app.public_ip
}
