locals {
  name           = "${var.project}-${var.environment}"
  log_group_name = "/${var.project}/${var.environment}/app"
  ecr_registry   = split("/", data.aws_ecr_repository.app.repository_url)[0]
  initial_image  = var.initial_image_tag == "" ? "" : "${data.aws_ecr_repository.app.repository_url}:${var.initial_image_tag}"
}

# ----------------------------- network -----------------------------
data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "default-for-az"
    values = ["true"]
  }
}

resource "aws_security_group" "app" {
  name        = "${local.name}-app"
  description = "${local.name}: HTTP in to the app only; no SSH (use SSM Session Manager)"
  vpc_id      = data.aws_vpc.default.id

  tags = { Name = "${local.name}-app" }
}

resource "aws_vpc_security_group_ingress_rule" "http" {
  for_each          = toset(var.allowed_http_cidrs)
  security_group_id = aws_security_group.app.id
  description       = "App HTTP"
  ip_protocol       = "tcp"
  from_port         = var.app_port
  to_port           = var.app_port
  cidr_ipv4         = each.value
}

# Outbound: HTTPS only (ECR, SSM, CloudWatch Logs and the AL2023 dnf repos are all HTTPS).
resource "aws_vpc_security_group_egress_rule" "https" {
  security_group_id = aws_security_group.app.id
  description       = "HTTPS to AWS APIs and registries"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

# ------------------------------ compute ------------------------------
# Latest Amazon Linux 2023 (SSM agent, AWS CLI and dnf docker package available).
data "aws_ssm_parameter" "al2023_ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

resource "aws_instance" "app" {
  ami                    = data.aws_ssm_parameter.al2023_ami.value
  instance_type          = var.instance_type
  subnet_id              = data.aws_subnets.default.ids[0]
  vpc_security_group_ids = [aws_security_group.app.id]
  iam_instance_profile   = aws_iam_instance_profile.app.name

  user_data = templatefile("${path.module}/user_data.sh.tftpl", {
    aws_region        = var.aws_region
    environment       = var.environment
    log_group_name    = aws_cloudwatch_log_group.app.name
    ecr_registry      = local.ecr_registry
    initial_image     = local.initial_image
    app_port          = var.app_port
    app_log_level     = var.app_log_level
    deploy_script_b64 = filebase64("${path.module}/../scripts/deploy-app.sh")
  })
  user_data_replace_on_change = true

  metadata_options {
    http_tokens                 = "required" # IMDSv2 only
    http_put_response_hop_limit = 1          # containers cannot reach instance credentials
    http_endpoint               = "enabled"
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_size_gb
    encrypted             = true
    delete_on_termination = true
  }

  lifecycle {
    ignore_changes = [ami] # new AMIs are rolled out deliberately, not on every plan
  }

  tags = { Name = "${local.name}-app" }

  depends_on = [aws_cloudwatch_log_group.app]
}

# ------------------------------ logging ------------------------------
resource "aws_cloudwatch_log_group" "app" {
  name              = local.log_group_name
  retention_in_days = var.log_retention_days
}
