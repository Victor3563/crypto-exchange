resource "aws_vpc" "regional" {
  for_each             = var.regions
  region               = each.key
  cidr_block           = each.value.cidr
  enable_dns_hostnames = true
  tags                 = { Name = "${local.name}-${each.key}" }
}

resource "aws_internet_gateway" "public" {
  for_each = var.regions
  region   = each.key
  vpc_id   = aws_vpc.regional[each.key].id
}

resource "aws_subnet" "public" {
  for_each          = local.subnets
  region            = each.value.region
  availability_zone = each.key
  vpc_id            = aws_vpc.regional[each.value.region].id
  cidr_block        = each.value.public
  tags = {
    "kubernetes.io/role/elb"                                   = "1"
    "kubernetes.io/cluster/${local.name}-${each.value.region}" = "shared"
  }
}

resource "aws_subnet" "private" {
  for_each          = local.subnets
  region            = each.value.region
  availability_zone = each.key
  vpc_id            = aws_vpc.regional[each.value.region].id
  cidr_block        = each.value.private
  tags              = { "kubernetes.io/role/internal-elb" = "1" }
}

resource "aws_route_table" "internet" {
  for_each = var.regions
  region   = each.key
  vpc_id   = aws_vpc.regional[each.key].id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.public[each.key].id
  }
}

resource "aws_route_table_association" "internet" {
  for_each       = local.subnets
  region         = each.value.region
  subnet_id      = aws_subnet.public[each.key].id
  route_table_id = aws_route_table.internet[each.value.region].id
}

resource "aws_eip" "nat" {
  for_each = local.subnets
  region   = each.value.region
  domain   = "vpc"
}

resource "aws_nat_gateway" "zone" {
  for_each      = local.subnets
  region        = each.value.region
  allocation_id = aws_eip.nat[each.key].id
  subnet_id     = aws_subnet.public[each.key].id
  depends_on    = [aws_route_table_association.internet]
}

resource "aws_route_table" "private" {
  for_each = local.subnets
  region   = each.value.region
  vpc_id   = aws_vpc.regional[each.value.region].id
}

resource "aws_route" "egress" {
  for_each               = local.subnets
  region                 = each.value.region
  route_table_id         = aws_route_table.private[each.key].id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.zone[each.key].id
}

resource "aws_route_table_association" "private" {
  for_each       = local.subnets
  region         = each.value.region
  subnet_id      = aws_subnet.private[each.key].id
  route_table_id = aws_route_table.private[each.key].id
}

# У каждого региона есть прямой путь и в Токио, и в Сингапур.
locals {
  hubs = ["ap-northeast-1", "ap-southeast-1"]
  peers = { for pair in setproduct(keys(var.regions), keys(var.regions)) :
    join("_", pair) => { a = pair[0], b = pair[1] }
    if pair[0] < pair[1] && length(setintersection(toset(pair), toset(local.hubs))) > 0
  }
  routes = merge([for zone, subnet in local.subnets : {
    for id, peer in local.peers : "${zone}_${id}" => {
      zone   = zone
      region = subnet.region
      target = peer.a == subnet.region ? peer.b : peer.a
      peer   = id
    } if contains([peer.a, peer.b], subnet.region)
  }]...)
}

resource "aws_vpc_peering_connection" "link" {
  for_each    = local.peers
  region      = each.value.a
  vpc_id      = aws_vpc.regional[each.value.a].id
  peer_region = each.value.b
  peer_vpc_id = aws_vpc.regional[each.value.b].id
}

resource "aws_vpc_peering_connection_accepter" "link" {
  for_each                  = local.peers
  region                    = each.value.b
  vpc_peering_connection_id = aws_vpc_peering_connection.link[each.key].id
  auto_accept               = true
}

resource "aws_route" "peer" {
  for_each                  = local.routes
  region                    = each.value.region
  route_table_id            = aws_route_table.private[each.value.zone].id
  destination_cidr_block    = var.regions[each.value.target].cidr
  vpc_peering_connection_id = aws_vpc_peering_connection_accepter.link[each.value.peer].id
}
