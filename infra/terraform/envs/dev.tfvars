environment        = "dev"
kubernetes_version = "1.34"
regions = {
  ap-northeast-1 = {
    cidr           = "10.40.0.0/16"
    zones          = ["ap-northeast-1a"]
    node_type      = "m6i.2xlarge"
    nodes_per_zone = 1
    databases      = ["finance", "history", "market", "identity"]
  }
}
storage = {
  finance  = { instance = "t3.micro", volumes = 1, gib = 1, iops = 3000, throughput = 125 }
  history  = { instance = "t3.micro", volumes = 1, gib = 1, iops = 3000, throughput = 125 }
  market   = { instance = "t3.micro", volumes = 1, gib = 1, iops = 3000, throughput = 125 }
  identity = { instance = "t3.micro", volumes = 1, gib = 1, iops = 3000, throughput = 125 }
}
