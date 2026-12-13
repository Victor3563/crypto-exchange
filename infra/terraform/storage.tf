data "aws_ami" "ubuntu" {
  for_each    = var.regions
  region      = each.key
  most_recent = true
  owners      = ["099720109477"]
  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }
}

locals {
  db_host = { finance = 20, history = 21, identity = 22, market = 23 }
  servers = merge([for zone, subnet in local.subnets : {
    for db in var.regions[subnet.region].databases : "${zone}-${db}" => {
      db       = db
      zone     = zone
      region   = subnet.region
      ip       = cidrhost(subnet.private, local.db_host[db])
      hardware = var.storage[db]
      members  = { for az in var.regions[subnet.region].zones : az => cidrhost(local.subnets[az].private, local.db_host[db]) }
    }
  }]...)
}

resource "aws_security_group" "db" {
  for_each = var.regions
  region   = each.key
  name     = "${local.name}-postgres"
  vpc_id   = aws_vpc.regional[each.key].id
  ingress {
    description = "PostgreSQL and replication"
    protocol    = "tcp"
    from_port   = 5432
    to_port     = 5432
    cidr_blocks = [for r, c in var.regions : c.cidr if r == each.key || contains(local.hubs, each.key) || contains(local.hubs, r)]
  }
  ingress {
    description = "etcd"
    protocol    = "tcp"
    from_port   = 2379
    to_port     = 2380
    self        = true
  }
  ingress {
    description = "Patroni"
    protocol    = "tcp"
    from_port   = 8008
    to_port     = 8008
    self        = true
  }
  egress {
    protocol    = "-1"
    from_port   = 0
    to_port     = 0
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_instance" "postgres" {
  for_each               = local.servers
  region                 = each.value.region
  ami                    = data.aws_ami.ubuntu[each.value.region].id
  instance_type          = each.value.hardware.instance
  subnet_id              = aws_subnet.private[each.value.zone].id
  private_ip             = each.value.ip
  vpc_security_group_ids = [aws_security_group.db[each.value.region].id]
  iam_instance_profile   = aws_iam_instance_profile.database[each.value.region].name
  root_block_device {
    encrypted   = true
    volume_type = "gp3"
    volume_size = 24
  }
  dynamic "ebs_block_device" {
    for_each = range(each.value.hardware.volumes)
    content {
      device_name           = "/dev/sd${substr("fghij", ebs_block_device.value, 1)}"
      volume_type           = "gp3"
      volume_size           = each.value.hardware.gib
      throughput            = each.value.hardware.throughput
      iops                  = each.value.hardware.iops
      encrypted             = true
      delete_on_termination = var.environment == "dev"
    }
  }
  metadata_options {
    http_tokens = "required"
  }
  user_data = join("\n", [
    "#!/bin/bash",
    "set -euo pipefail",
    "DB=${each.value.db}",
    "REGION=${each.value.region}",
    "ZONE=${each.value.zone}",
    "NODE_IP=${each.value.ip}",
    "SCOPE=${local.name}-${each.value.region}-${each.value.db}",
    "BUCKET=${aws_s3_bucket.archive[each.value.region].bucket}",
    "DISKS=${each.value.hardware.volumes}",
    "MEMBERS=${join(",", [for az, ip in each.value.members : "${az}=http://${ip}:2380"])}",
    "REMOTE=${each.value.region == "ap-southeast-1" && each.value.db == "finance" ? join(",", [for az in var.regions["ap-northeast-1"].zones : cidrhost(local.subnets[az].private, 20)]) : ""}",
    file("${path.module}/postgres/install.sh")
  ])
  tags       = { Name = "${local.name}-${each.key}" }
  depends_on = [aws_route.egress, aws_route_table_association.private, aws_iam_role_policy.database]
}

output "database_addresses" {
  value = { for name, db in aws_instance.postgres : name => db.private_ip }
}
