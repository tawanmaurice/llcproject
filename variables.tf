variable "aws_region" {
  description = "AWS region to deploy to"
  type        = string
  default     = "us-east-1"
}

variable "project_name" {
  description = "Name prefix for project resources"
  type        = string
  default     = "bedrock-llm-demo"
}

variable "bedrock_model_id" {
  description = "Bedrock model to invoke"
  type        = string
  default     = "anthropic.claude-3-haiku-20240307-v1:0"
}

variable "api_key" {
  description = "Shared secret for simple header auth (leave empty to disable)"
  type        = string
  sensitive   = true
  default     = ""
}
