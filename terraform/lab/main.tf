# Optional practice environment: two small instances (Amazon Linux 2023 and Ubuntu 24.04)
# in their own VPC, running nginx, with no inbound rules at all.
# The lab creates its own VPC because a default VPC is not guaranteed to have an
# internet gateway, and without a route out the SSM agent never registers.
# Costs about $0.5/day. Run `terraform destroy` when you are done.

terraform {
  required_version = ">= 1.6"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0"
    }
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = var.tags
  }
}

variable "region" {
  type    = string
  default = "ap-northeast-2"
}

variable "instance_profile_name" {
  description = "instance_profile_name output of terraform/core"
  type        = string
}

variable "instance_type" {
  type    = string
  default = "t3.micro"
}

variable "role_tag" {
  description = "Role tag value. The inventory turns it into the role_<value> group."
  type        = string
  default     = "web"
}

variable "tags" {
  type = map(string)
  default = {
    Project = "ansible-over-ssm"
    Env     = "lab"
  }
}

resource "aws_vpc" "lab" {
  cidr_block           = "10.88.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = { Name = "ansible-over-ssm-lab" }
}

resource "aws_internet_gateway" "lab" {
  vpc_id = aws_vpc.lab.id
}

resource "aws_subnet" "lab" {
  vpc_id                  = aws_vpc.lab.id
  cidr_block              = "10.88.1.0/24"
  availability_zone       = "${var.region}a"
  map_public_ip_on_launch = true
}

resource "aws_route_table" "lab" {
  vpc_id = aws_vpc.lab.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.lab.id
  }
}

resource "aws_route_table_association" "lab" {
  subnet_id      = aws_subnet.lab.id
  route_table_id = aws_route_table.lab.id
}

data "aws_ssm_parameter" "ami" {
  for_each = {
    al2023 = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
    ubuntu = "/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
  }

  name = each.value
}

# Outbound only. The SSM agent connects out; nothing connects in.
resource "aws_security_group" "lab" {
  name        = "ansible-over-ssm-lab"
  description = "No inbound rules. SSM agent needs outbound 443 only."
  vpc_id      = aws_vpc.lab.id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

locals {
  user_data = {
    al2023 = <<-EOT
      #!/bin/bash
      dnf install -y nginx
      systemctl enable --now nginx
    EOT
    ubuntu = <<-EOT
      #!/bin/bash
      apt-get update
      DEBIAN_FRONTEND=noninteractive apt-get install -y nginx
      systemctl enable --now nginx
    EOT
  }
}

resource "aws_instance" "lab" {
  for_each = data.aws_ssm_parameter.ami

  ami                    = each.value.value
  instance_type          = var.instance_type
  subnet_id              = aws_subnet.lab.id
  vpc_security_group_ids = [aws_security_group.lab.id]
  iam_instance_profile   = var.instance_profile_name
  user_data              = local.user_data[each.key]

  metadata_options {
    http_tokens = "required"
  }

  root_block_device {
    encrypted = true
  }

  tags = {
    Name = "ansible-over-ssm-lab-${each.key}"
    Role = var.role_tag
  }

  # The route out must exist before the agent starts, or it backs off for minutes.
  depends_on = [aws_route_table_association.lab]

  lifecycle {
    ignore_changes = [ami]
  }
}

output "instances" {
  value = { for k, v in aws_instance.lab : k => v.id }
}
