output "vpc_id" {
  description = "VPC id."
  value       = module.vpc.vpc_id
}

output "availability_zones" {
  description = "Zones this VPC spans."
  value       = local.azs
}

output "private_subnet_ids" {
  description = "Private subnet ids, where nodes and endpoints live."
  value       = module.vpc.private_subnets
}

output "isolated_subnet_ids" {
  description = "Subnets with no route to the internet, for the data tier."
  value       = module.vpc.intra_subnets
}

output "public_subnet_ids" {
  description = "Public subnet ids, which only hold NAT gateways and load balancer ENIs."
  value       = module.vpc.public_subnets
}

output "nat_public_ips" {
  description = "Egress addresses, for allowlisting at third parties."
  value       = module.vpc.nat_public_ips
}
