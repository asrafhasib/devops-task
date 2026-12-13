# Account-level resources shared by staging and production:
#   - ECR repository (one image, promoted across environments by digest/tag)
#   - GitHub Actions OIDC identity provider
#   - CI role that may push images (assumable only from the main branch)
#
#   cd terraform/shared
#   terraform init -backend-config=../backend/shared.hcl
#   terraform apply -var="github_repository=<owner>/<repo>"

terraform {
  required_version = ">= 1.10.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
  backend "s3" {}
}

variable "aws_region" {
  type    = string
  default = "ap-southeast-1"
}

variable "project" {
  type    = string
  default = "devops-task"
}

variable "ecr_repository_name" {
  type    = string
  default = "devops-task-app"
}

variable "github_repository" {
  type        = string
  description = "owner/repo allowed to push images"
}

variable "github_oidc_sub_prefix" {
  type        = string
  description = "Subject prefix for GitHub's immutable OIDC subject (sub_claim_prefix). Empty = classic format only."
  default     = ""
}

variable "create_github_oidc_provider" {
  type        = bool
  description = "Only one GitHub OIDC provider can exist per account; set false if it already exists"
  default     = true
}

provider "aws" {
  region = var.aws_region
  default_tags {
    tags = { Project = var.project, ManagedBy = "terraform", Stack = "shared" }
  }
}

# ------------------------------ ECR ------------------------------
resource "aws_ecr_repository" "app" {
  name                 = var.ecr_repository_name
  image_tag_mutability = "IMMUTABLE" # a tag always points to the same image -> safe rollbacks

  image_scanning_configuration {
    scan_on_push = true # second opinion next to Trivy in CI
  }

  encryption_configuration {
    encryption_type = "AES256"
  }
}

resource "aws_ecr_lifecycle_policy" "app" {
  repository = aws_ecr_repository.app.name
  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Expire untagged images after 7 days"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 7
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Keep the 30 most recent images (enough rollback history)"
        selection = {
          tagStatus   = "any"
          countType   = "imageCountMoreThan"
          countNumber = 30
        }
        action = { type = "expire" }
      }
    ]
  })
}

# --------------------------- GitHub OIDC ---------------------------
resource "aws_iam_openid_connect_provider" "github" {
  count          = var.create_github_oidc_provider ? 1 : 0
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
  # AWS no longer validates the thumbprint for GitHub's OIDC endpoint, but the
  # argument is still accepted; leaving it empty lets AWS manage it.
}

data "aws_iam_openid_connect_provider" "github" {
  count = var.create_github_oidc_provider ? 0 : 1
  url   = "https://token.actions.githubusercontent.com"
}

locals {
  oidc_provider_arn = var.create_github_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : data.aws_iam_openid_connect_provider.github[0].arn
}

data "aws_iam_policy_document" "ci_push_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values = compact([
        "repo:${var.github_repository}:ref:refs/heads/main",
        var.github_oidc_sub_prefix == "" ? "" : "${var.github_oidc_sub_prefix}:ref:refs/heads/main",
      ])
    }
  }
}

resource "aws_iam_role" "ci_push" {
  name                 = "${var.project}-github-ci-push"
  assume_role_policy   = data.aws_iam_policy_document.ci_push_trust.json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "ci_push" {
  statement {
    sid       = "EcrAuth"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"] # this action does not support resource-level permissions
  }
  statement {
    sid = "EcrPushPull"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:DescribeImages",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart",
    ]
    resources = [aws_ecr_repository.app.arn]
  }
}

resource "aws_iam_role_policy" "ci_push" {
  name   = "ecr-push"
  role   = aws_iam_role.ci_push.id
  policy = data.aws_iam_policy_document.ci_push.json
}

output "ecr_repository_url" {
  value = aws_ecr_repository.app.repository_url
}

output "ci_push_role_arn" {
  description = "GitHub repo variable AWS_CI_PUSH_ROLE_ARN"
  value       = aws_iam_role.ci_push.arn
}

output "github_oidc_provider_arn" {
  value = local.oidc_provider_arn
}
