output "instance_id" {
  description = "GitHub environment variable EC2_INSTANCE_ID"
  value       = aws_instance.app.id
}

output "public_ip" {
  value = aws_instance.app.public_ip
}

output "app_url" {
  description = "GitHub environment variable APP_URL"
  value       = "http://${aws_instance.app.public_dns}${var.app_port == 80 ? "" : ":${var.app_port}"}"
}

output "deploy_role_arn" {
  description = "GitHub environment variable AWS_DEPLOY_ROLE_ARN"
  value       = aws_iam_role.deploy.arn
}

output "log_group_name" {
  value = aws_cloudwatch_log_group.app.name
}

output "ssm_session_command" {
  description = "Shell on the instance without SSH"
  value       = "aws ssm start-session --target ${aws_instance.app.id} --region ${var.aws_region}"
}
