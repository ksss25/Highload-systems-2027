variable "environment" {
  type = string
  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "Use dev or prod."
  }
}
variable "folder_id" {
  description = "Target folder. Replace the example in the tfvars before deployment."
  type        = string
}
variable "zones" {
  type = map(string)
}
variable "admin_cidr" {
  description = "CIDR of the runner accessing the public Kubernetes API."
  type        = string
}
variable "node" {
  type = object({
    per_zone = number
    cores    = number
    memory   = number
    disk_gib = number
  })
}
variable "postgres" {
  type = object({
    preset   = string
    disk_gib = number
  })
}
variable "kafka" {
  type = object({
    brokers    = number
    partitions = number
    min_isr    = number
    preset     = string
    disk_gib   = number
  })
}
variable "postgres_password" {
  description = "From the deployment secret store. Do not put it in a tfvars file."
  type        = string
  sensitive   = true
}
variable "kafka_password" {
  description = "From the deployment secret store. Do not put it in a tfvars file."
  type        = string
  sensitive   = true
}
