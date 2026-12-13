variable "project" {
  type        = string
  description = "Project name, used as a prefix for every resource"
  default     = "devops-task"
}

variable "environment" {
  type        = string
  description = "Deployment environment"
  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be staging or production."
  }
}

variable "aws_region" {
  type    = string
  default = "ap-southeast-1"
}

variable "instance_type" {
  type    = string
  default = "t3.micro" # Free Tier eligible
}

variable "root_volume_size_gb" {
  type    = number
  default = 16 # AL2023 snapshot is 8 GB; Free Tier covers up to 30 GB of gp3
}

variable "app_port" {
  type        = number
  description = "Public port the app is served on (mapped to container port 8080)"
  default     = 80
}

variable "allowed_http_cidrs" {
  type        = list(string)
  description = "CIDRs allowed to reach the app port"
  default     = ["0.0.0.0/0"]
}

variable "log_retention_days" {
  type        = number
  description = "CloudWatch Logs retention for container logs"
  default     = 14
}

variable "app_log_level" {
  type    = string
  default = "INFO"
}

variable "initial_image_tag" {
  type        = string
  description = "Image tag to start on first boot. Empty = wait for the first CI deploy."
  default     = ""
}

variable "ecr_repository_name" {
  type        = string
  description = "ECR repository created by the shared stack"
  default     = "devops-task-app"
}

variable "github_repository" {
  type        = string
  description = "owner/repo whose GitHub Actions environment may deploy to this instance"
}

variable "github_oidc_sub_prefix" {
  type        = string
  description = "Subject prefix for GitHub's immutable OIDC subject (sub_claim_prefix). Empty = classic format only."
  default     = ""
}
