# В dev рабочие узлы находятся в одной зоне. Для управления кластером EKS нужна подсеть и во второй зоне.
resource "aws_subnet" "control" {
  count             = var.environment == "dev" ? 1 : 0
  region            = "ap-northeast-1"
  availability_zone = "ap-northeast-1c"
  vpc_id            = aws_vpc.regional["ap-northeast-1"].id
  cidr_block        = cidrsubnet(var.regions["ap-northeast-1"].cidr, 4, 8)
  tags              = { Name = "exchange-dev-control" }
}
