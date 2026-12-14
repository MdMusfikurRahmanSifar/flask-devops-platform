variable "github_repo" {
  description = "GitHub repository in format owner/repo"
  type        = string
}

variable "aws_region" {
  description = "AWS region"
  type        = string
  default     = "ap-south-1"
}

variable "ecr_repo" {
  description = "ECR repository name"
  type        = string
  default     = "flask-devops-platform"
}
