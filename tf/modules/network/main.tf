# ---------------------------------------------------------------------------
# Network.
#
# Wraps the community VPC module, pinned to a commit rather than a version
# range, and presents a deliberately narrow interface: a /16, a list of AZs, and
# two behavioural switches. The subnet layout, the discovery tags EKS needs and
# the endpoint decisions are implementation details of this module -- callers
# neither see nor set them, which is what makes the upstream module swappable.
# ---------------------------------------------------------------------------

# Zone selection belongs here rather than in the caller: which zones a VPC uses
# is a property of the VPC, and the caller has no business knowing zone names in
# order to ask for three of them.
data "aws_availability_zones" "available" {
  state = "available"

  # Local and Wavelength zones need opt-in and cannot host managed node groups.
  # Excluding them keeps selection deterministic.
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  # Every zone the region offers. There is no az_count knob: spreading across
  # all of them costs nothing (subnets are free, and a single NAT gateway does
  # not multiply with them) and a region-specific number is a value that has to
  # be maintained for no benefit.
  azs = sort(data.aws_availability_zones.available.names)

  # Layout inside the /16. Private subnets grow upwards from the bottom, the two
  # /24 tiers are pinned to the top two /20 blocks, so adding a zone never
  # renumbers anything and the two cannot collide in a region with many zones:
  #
  #   private   /20   cidrsubnet(cidr, 4, i)         10.x.0.0    upwards
  #   isolated  /24   cidrsubnet(cidr, 8, 224 + i)   10.x.224.0  upwards
  #   public    /24   cidrsubnet(cidr, 8, 240 + i)   10.x.240.0  upwards
  #
  # Private subnets are /20 (4091 usable) because pod IPs come from the subnet
  # with the VPC CNI, so they are sized for pods rather than nodes. Public and
  # isolated subnets only hold NAT gateways, load balancer ENIs and the data
  # tier, so a /24 each is generous.
  private_subnets = [for i in range(length(local.azs)) : cidrsubnet(var.vpc_cidr, 4, i)]
  public_subnets  = [for i in range(length(local.azs)) : cidrsubnet(var.vpc_cidr, 8, 240 + i)]

  # Isolated: a route table with no NAT gateway and no internet gateway at all.
  # This is where the database belongs, and anything else that must not reach
  # the internet even by accident -- "private" subnets can still make outbound
  # connections, which is a different guarantee. Reachable through the gateway
  # endpoint below, so S3 still works without any egress.
  isolated_subnets = [for i in range(length(local.azs)) : cidrsubnet(var.vpc_cidr, 8, 224 + i)]

  tags = merge(var.tags, { Component = "network" })
}

module "vpc" {
  # Pinned to the commit behind v6.9.0. A registry version pin trusts the
  # registry to keep that version immutable; a commit pin does not have to.
  source = "git::https://github.com/terraform-aws-modules/terraform-aws-vpc.git?ref=de96717ffa9ef9315ea14687055c0d53f85db5c6" # v6.9.0

  name = var.name
  cidr = var.vpc_cidr
  azs  = local.azs

  private_subnets = local.private_subnets
  public_subnets  = local.public_subnets
  intra_subnets   = local.isolated_subnets

  # With one private subnet per zone, a non-single NAT configuration already
  # places one gateway per zone, so a zone's egress never depends on another
  # zone being healthy. No one_nat_gateway_per_az needed.
  enable_nat_gateway = true
  single_nat_gateway = var.single_nat_gateway

  enable_dns_hostnames = true
  enable_dns_support   = true

  # Nodes live in private subnets and are reached through the API server or SSM,
  # never by public IP.
  map_public_ip_on_launch = false

  # An unmanaged default security group with an allow-all rule is the most
  # common way a "private" VPC turns out not to be.
  manage_default_security_group  = true
  default_security_group_ingress = []
  default_security_group_egress  = []

  enable_flow_log                                 = var.flow_logs
  create_flow_log_cloudwatch_log_group            = var.flow_logs
  create_flow_log_cloudwatch_iam_role             = var.flow_logs
  flow_log_cloudwatch_log_group_retention_in_days = var.flow_log_retention_days
  flow_log_max_aggregation_interval               = 60

  public_subnet_tags = {
    # Tells the load balancer controller which subnets may host internet-facing
    # load balancers. Auto Mode's built-in controller uses the same convention.
    "kubernetes.io/role/elb" = "1"
  }

  intra_subnet_tags = {
    "zenith.ai/tier" = "isolated"
  }

  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = "1"

    # Not required by Auto Mode, which learns its subnets from the cluster
    # configuration. Kept because it is what a self-installed Karpenter would
    # discover, and that is the documented fallback if Auto Mode ever has to be
    # unwound (see docs/decisions/0002-auto-mode-over-karpenter.md).
    "karpenter.sh/discovery" = var.name
  }

  tags = local.tags
}

# ---------------------------------------------------------------------------
# Endpoints
# ---------------------------------------------------------------------------

# Free, and it keeps S3 traffic (image layers, assets, state) off the NAT
# gateway entirely. There is no reason not to have this in every VPC.
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = module.vpc.vpc_id
  service_name      = "com.amazonaws.${data.aws_region.current.region}.s3"
  vpc_endpoint_type = "Gateway"
  # Including the isolated route tables is what makes S3 reachable from subnets
  # that have no egress at all.
  route_table_ids = concat(
    module.vpc.private_route_table_ids,
    module.vpc.public_route_table_ids,
    module.vpc.intra_route_table_ids,
  )

  tags = merge(local.tags, { Name = "${var.name}-s3" })
}

data "aws_region" "current" {}

resource "aws_security_group" "endpoints" {
  count = var.private_registry_endpoints ? 1 : 0

  name        = "${var.name}-vpce"
  description = "HTTPS from inside the VPC to interface endpoints"
  vpc_id      = module.vpc.vpc_id

  tags = merge(local.tags, { Name = "${var.name}-vpce" })
}

resource "aws_vpc_security_group_ingress_rule" "endpoints_https" {
  count = var.private_registry_endpoints ? 1 : 0

  security_group_id = aws_security_group.endpoints[0].id
  description       = "HTTPS from the VPC"
  cidr_ipv4         = var.vpc_cidr
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_endpoint" "ecr" {
  for_each = var.private_registry_endpoints ? toset(["api", "dkr"]) : toset([])

  vpc_id              = module.vpc.vpc_id
  service_name        = "com.amazonaws.${data.aws_region.current.region}.ecr.${each.key}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = module.vpc.private_subnets
  security_group_ids  = [aws_security_group.endpoints[0].id]
  private_dns_enabled = true

  tags = merge(local.tags, { Name = "${var.name}-ecr-${each.key}" })
}
