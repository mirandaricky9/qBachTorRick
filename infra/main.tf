terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    http = {
      source  = "hashicorp/http"
      version = "~> 3.4"
    }
  }
}

provider "aws" {
  region              = var.aws_region
  profile             = "bach-guest-admin"
  allowed_account_ids = ["181786506129"]

  default_tags {
    tags = {
      Project = "qBachTorRick"
    }
  }
}

variable "aws_region" {
  description = "AWS region in which to create the resources."
  type        = string
  default     = "us-west-1"
}

variable "instance_type" {
  description = "EC2 instance type compatible with the amd64 Ubuntu image."
  type        = string
  default     = "t3.micro"
}

variable "ssh_key_name" {
  description = "Name for the EC2 SSH key pair created from your public key."
  type        = string
  default     = "qbachtorrick"
}

variable "ssh_public_key_path" {
  description = "Path to an existing SSH public key on the machine running OpenTofu."
  type        = string
}

# Public IP of the machine running tofu; SSH is allowed only from there.
data "http" "my_ip" {
  url = "https://checkip.amazonaws.com"
}

locals {
  my_ip_cidr = "${chomp(data.http.my_ip.response_body)}/32"
}

variable "dht_port" {
  description = "Public UDP DHT port; use the same port in each node's config.json."
  type        = number
  default     = 6881

  validation {
    condition     = var.dht_port >= 1 && var.dht_port <= 65535 && floor(var.dht_port) == var.dht_port
    error_message = "dht_port must be in [1, 65535]."
  }
}

variable "instance_count" {
  description = "Number of DHT node instances (one node per instance)."
  type        = number
  default     = 10
}

variable "peer_port" {
  description = "TCP peer port; written into each node's config.json."
  type        = number
  default     = 9000
}

variable "peer_cidrs" {
  description = "IPv4 CIDRs allowed to reach the DHT (UDP) and peer (TCP) ports, e.g. your home IPs. Must also cover the instances' own public IPs."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

resource "aws_key_pair" "dht" {
  key_name   = var.ssh_key_name
  public_key = file(pathexpand(var.ssh_public_key_path))
}

resource "aws_vpc" "dht" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true
}

resource "aws_subnet" "public" {
  vpc_id     = aws_vpc.dht.id
  cidr_block = "10.0.1.0/24"
}

resource "aws_internet_gateway" "dht" {
  vpc_id = aws_vpc.dht.id
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.dht.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.dht.id
  }
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

resource "aws_security_group" "dht" {
  name_prefix = "qbachtorrick-"
  description = "Public DHT traffic and restricted SSH access"
  vpc_id      = aws_vpc.dht.id
}

resource "aws_vpc_security_group_ingress_rule" "ssh" {
  security_group_id = aws_security_group.dht.id
  description       = "SSH from the machine that ran tofu"
  cidr_ipv4         = local.my_ip_cidr
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
}

resource "aws_vpc_security_group_ingress_rule" "cluster" {
  security_group_id            = aws_security_group.dht.id
  description                  = "All traffic between qBachTorRick nodes over private IPs"
  referenced_security_group_id = aws_security_group.dht.id
  ip_protocol                  = "-1"
}

resource "aws_vpc_security_group_ingress_rule" "dht_public" {
  count             = length(var.peer_cidrs)
  security_group_id = aws_security_group.dht.id
  description       = "DHT (UDP) from home machines and other instances public IPs"
  cidr_ipv4         = var.peer_cidrs[count.index]
  ip_protocol       = "udp"
  from_port         = var.dht_port
  to_port           = var.dht_port
}

resource "aws_vpc_security_group_ingress_rule" "peer_public" {
  count             = length(var.peer_cidrs)
  security_group_id = aws_security_group.dht.id
  description       = "Peer connections (TCP) from home machines and other instances public IPs"
  cidr_ipv4         = var.peer_cidrs[count.index]
  ip_protocol       = "tcp"
  from_port         = var.peer_port
  to_port           = var.peer_port
}

resource "aws_vpc_security_group_egress_rule" "outbound" {
  security_group_id = aws_security_group.dht.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

resource "aws_instance" "dht" {
  count = var.instance_count

  ami           = data.aws_ami.ubuntu.id
  instance_type = var.instance_type
  subnet_id     = aws_subnet.public.id
  # Fixed private IPs (10.0.1.10, .11, ...) so each config.json can be written at boot.
  private_ip                  = cidrhost(aws_subnet.public.cidr_block, 10 + count.index)
  associate_public_ip_address = true
  vpc_security_group_ids      = [aws_security_group.dht.id]
  key_name                    = aws_key_pair.dht.key_name

  user_data = templatefile("${path.module}/bootstrap.sh.tftpl", {
    node_ip      = cidrhost(aws_subnet.public.cidr_block, 10 + count.index)
    bootstrap_ip = count.index == 0 ? "" : cidrhost(aws_subnet.public.cidr_block, 10)
    dht_port     = var.dht_port
    peer_port    = var.peer_port
  })

  # t3 defaults to "unlimited" CPU credits, which can bill for sustained CPU use.
  # "standard" throttles instead of charging.
  credit_specification {
    cpu_credits = "standard"
  }

  tags = {
    Name = "qbachtorrick-${count.index + 1}"
  }

  depends_on = [aws_route_table_association.public]
}

output "public_ips" {
  description = "Public IPv4 addresses of the DHT instances (for SSH), in node order."
  value       = aws_instance.dht[*].public_ip
}

output "private_ips" {
  description = "Private IPv4 addresses the nodes use to reach each other, in node order."
  value       = aws_instance.dht[*].private_ip
}


output "ssh_allowed_from" {
  value = local.my_ip_cidr
}
