environment        = "prod"
kubernetes_version = "1.34"
regions = {
  ap-northeast-1 = {
    cidr           = "10.40.0.0/16"
    zones          = ["ap-northeast-1a", "ap-northeast-1c", "ap-northeast-1d"]
    node_type      = "r6i.12xlarge"
    nodes_per_zone = 1
    databases      = ["finance", "history", "market", "identity"]
  }
  ap-southeast-1 = {
    cidr           = "10.41.0.0/16"
    zones          = ["ap-southeast-1a", "ap-southeast-1b", "ap-southeast-1c"]
    node_type      = "r6i.12xlarge"
    nodes_per_zone = 1
    databases      = ["finance", "history", "market", "identity"]
  }
  eu-central-1 = {
    cidr           = "10.42.0.0/16"
    zones          = ["eu-central-1a", "eu-central-1b", "eu-central-1c"]
    node_type      = "m6i.8xlarge"
    nodes_per_zone = 1
    databases      = ["market", "identity"]
  }
  us-east-1 = {
    cidr           = "10.43.0.0/16"
    zones          = ["us-east-1a", "us-east-1b", "us-east-1c"]
    node_type      = "m6i.8xlarge"
    nodes_per_zone = 1
    databases      = ["market", "identity"]
  }
  sa-east-1 = {
    cidr           = "10.44.0.0/16"
    zones          = ["sa-east-1a", "sa-east-1b", "sa-east-1c"]
    node_type      = "m6i.8xlarge"
    nodes_per_zone = 1
    databases      = ["market", "identity"]
  }
}
storage = {
  finance  = { instance = "r6i.32xlarge", volumes = 4, gib = 12288, iops = 16000, throughput = 1600 }
  history  = { instance = "r6i.16xlarge", volumes = 5, gib = 49152, iops = 8000, throughput = 600 }
  market   = { instance = "r6i.4xlarge", volumes = 1, gib = 24576, iops = 8000, throughput = 500 }
  identity = { instance = "m6i.large", volumes = 1, gib = 20, iops = 3000, throughput = 125 }
}
