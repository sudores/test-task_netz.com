variable "name" {
  description = "Name for the VPC and everything in it. Also the cluster name, which is what the EKS discovery tags are keyed on."
  type        = string
}

variable "vpc_cidr" {
  description = "VPC CIDR. Must be a /16: the subnet layout divides it into /20 private and /24 public subnets."
  type        = string

  validation {
    condition     = can(cidrnetmask(var.vpc_cidr)) && tonumber(split("/", var.vpc_cidr)[1]) == 16
    error_message = "vpc_cidr must be a valid /16. The subnet layout is computed from that assumption."
  }
}

variable "single_nat_gateway" {
  description = "One NAT gateway for the whole VPC instead of one per zone. Cheaper, and a correlated failure."
  type        = bool
  default     = false
}

variable "flow_logs" {
  description = "Enable VPC flow logs to CloudWatch."
  type        = bool
  default     = true
}

variable "flow_log_retention_days" {
  description = <<-EOT
    Retention for the flow log group. Shorter than the other log groups on
    purpose: flow logs are by far the most voluminous thing here and are used
    for answering "what talked to what last week", not for audit history.
  EOT
  type        = number
  default     = 30
}

variable "private_registry_endpoints" {
  description = <<-EOT
    Create interface endpoints for ECR (api + dkr). Each costs roughly 7 USD a
    month per zone; image pulls that would otherwise cross the NAT gateway cost
    data processing per GB. Worth it where image churn is high.
  EOT
  type        = bool
  default     = false
}

variable "tags" {
  description = "Extra tags, merged over the provider's default_tags."
  type        = map(string)
  default     = {}
}
