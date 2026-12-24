terraform {
  required_version = ">= 1.11, < 2.0"
  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = "= 2.17.0"
    }
  }
  backend "s3" {}
}

provider "helm" {
  kubernetes {
    config_path    = pathexpand(var.kubeconfig_path)
    config_context = var.kubeconfig_context
  }
}

variable "environment" {
  type = string
  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "Use dev or prod."
  }
}
variable "kubeconfig_path" {
  type = string
}
variable "kubeconfig_context" {
  type = string
}
variable "monitoring_values_file" {
  type = string
}
variable "ingress_ip" {
  description = "Pass the reserved ingress_ipv4 output from the cloud configuration."
  type        = string
}
