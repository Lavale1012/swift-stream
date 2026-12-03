variable "aws_region" {
  description = "AWS region for every resource. The state backend's region is set separately in versions.tf."
  type        = string
  default     = "us-east-1"
}

variable "project_name" {
  description = "Prefix for resource names, such as the VPC's name."
  type        = string
  default     = "swift-stream"
}

variable "environment" {
  description = "Deployment environment, applied as the Environment tag."
  type        = string
  default     = "dev"
}

variable "vpc_cidr" {
  description = "IPv4 CIDR block for the VPC. Every subnet CIDR must fall inside it."
  type        = string
  default     = "10.0.0.0/16"

  validation {
    condition     = can(cidrhost(var.vpc_cidr, 0))
    error_message = "vpc_cidr must be a valid IPv4 CIDR block, such as 10.0.0.0/16."
  }
}

variable "availability_zones" {
  description = "Availability zones to spread subnets across, such as [\"us-east-1a\", \"us-east-1b\"]. An Application Load Balancer needs at least two."
  type        = list(string)

  validation {
    condition     = length(var.availability_zones) >= 2
    error_message = "Give at least two availability zones; an Application Load Balancer requires subnets in two or more."
  }
}

variable "private_subnet_cidrs" {
  description = "CIDR blocks for the private subnets, one per availability zone, in the same order."
  type        = list(string)
  default     = ["10.0.1.0/24", "10.0.2.0/24"]

  validation {
    condition     = length(var.private_subnet_cidrs) == length(var.availability_zones)
    error_message = "private_subnet_cidrs needs exactly one CIDR per availability zone."
  }
}

variable "public_subnet_cidrs" {
  description = "CIDR blocks for the public subnets, one per availability zone, in the same order."
  type        = list(string)
  default     = ["10.0.101.0/24", "10.0.102.0/24"]

  validation {
    condition     = length(var.public_subnet_cidrs) == length(var.availability_zones)
    error_message = "public_subnet_cidrs needs exactly one CIDR per availability zone."
  }
}

variable "enable_nat_gateway" {
  description = "Create NAT gateways so private subnets can reach the internet. Each NAT gateway bills hourly plus per GB processed."
  type        = bool
  default     = true
}

variable "enable_container_insights" {
  description = "Turn on CloudWatch Container Insights for the ECS cluster. Its metrics are billed as custom CloudWatch metrics."
  type        = bool
  default     = false
}

variable "log_retention_days" {
  description = "Days to keep CloudWatch log events."
  type        = number
  default     = 14
}

variable "raw_uploads_bucket_name" {
  description = "Name of the bucket that receives uploaded source videos. Must be globally unique."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.raw_uploads_bucket_name))
    error_message = "Bucket names are 3-63 characters of lowercase letters, digits, dots, and hyphens, starting and ending with a letter or digit."
  }
}

variable "processed_bucket_name" {
  description = "Name of the bucket that holds pipeline output (HLS renditions, audio, subtitles). Must be globally unique."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.processed_bucket_name))
    error_message = "Bucket names are 3-63 characters of lowercase letters, digits, dots, and hyphens, starting and ending with a letter or digit."
  }
}

variable "web_bucket_name" {
  description = "Name of the bucket that holds the built frontend. Must be globally unique."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.web_bucket_name))
    error_message = "Bucket names are 3-63 characters of lowercase letters, digits, dots, and hyphens, starting and ending with a letter or digit."
  }
}

variable "upload_cors_allowed_origins" {
  description = "Origins (scheme, host, and port) whose pages may upload to the raw uploads bucket from the browser."
  type        = list(string)
  default     = ["http://localhost:5173"]
}

variable "upload_expiration_days" {
  description = "Days after which uploaded source videos are deleted from the raw uploads bucket. A job, or a retry of it, that starts later than this fails because its source is gone."
  type        = number
  default     = 7

  validation {
    condition     = var.upload_expiration_days >= 1 && floor(var.upload_expiration_days) == var.upload_expiration_days
    error_message = "upload_expiration_days must be a whole number of days, at least 1."
  }
}

variable "job_max_receive_count" {
  description = "Deliveries a job message gets before SQS moves it to the dead-letter queue. Must stay below the worker's maxAttempts (5 in worker/main.go), or the worker deletes failing messages before they reach the DLQ."
  type        = number
  default     = 3

  validation {
    condition     = var.job_max_receive_count >= 1 && var.job_max_receive_count < 5
    error_message = "job_max_receive_count must be between 1 and 4, below the worker's maxAttempts of 5."
  }
}

variable "job_retention_days" {
  description = "Days an unprocessed job message stays in the job queue before SQS discards it."
  type        = number
  default     = 4

  validation {
    condition     = var.job_retention_days >= 1 && var.job_retention_days <= 14
    error_message = "SQS keeps messages for 1 to 14 days."
  }
}

variable "dlq_retention_days" {
  description = "Days a failed job message stays in the dead-letter queue, for inspection or redrive."
  type        = number
  default     = 14

  validation {
    condition     = var.dlq_retention_days >= 1 && var.dlq_retention_days <= 14
    error_message = "SQS keeps messages for 1 to 14 days."
  }
}

variable "force_destroy_buckets" {
  description = "Let terraform destroy delete the S3 buckets even when they still hold objects, deleting the objects too. Keep this off outside dev."
  type        = bool
  default     = true
}

variable "force_delete_repositories" {
  description = "Let terraform destroy delete the ECR repositories even when they still hold images, deleting the images too. Keep this off outside dev."
  type        = bool
  default     = true
}

variable "ecr_images_to_keep" {
  description = "Tagged images each ECR repository keeps; older ones expire. Enough to roll back a few deploys."
  type        = number
  default     = 10

  validation {
    condition     = var.ecr_images_to_keep >= 1 && floor(var.ecr_images_to_keep) == var.ecr_images_to_keep
    error_message = "ecr_images_to_keep must be a whole number, at least 1."
  }
}

variable "worker_image_tag" {
  description = "Tag of the worker image in ECR to run, normally the git commit SHA it was built from. Empty until the first push."
  type        = string
  default     = ""
}

variable "worker_desired_count" {
  description = "Worker tasks to run. Each one bills while it runs, busy or idle. Needs worker_image_tag."
  type        = number
  default     = 0

  validation {
    condition     = var.worker_desired_count == 0 || var.worker_image_tag != ""
    error_message = "Set worker_image_tag to a pushed image before running worker tasks."
  }
}

variable "worker_cpu" {
  description = "CPU units per worker task (1024 = 1 vCPU). FFmpeg is CPU-bound, so this sets encoding speed."
  type        = number
  default     = 2048
}

variable "worker_memory" {
  description = "Memory per worker task, in MiB. Fargate allows only certain CPU and memory pairs; 2048 CPU takes 4096 to 16384."
  type        = number
  default     = 4096
}

variable "api_image_tag" {
  description = "Tag of the API image in ECR to run, normally the git commit SHA it was built from. Empty until the first push."
  type        = string
  default     = ""
}

variable "api_desired_count" {
  description = "API tasks to run. Each one bills while it runs. Needs api_image_tag."
  type        = number
  default     = 0

  validation {
    condition     = var.api_desired_count == 0 || var.api_image_tag != ""
    error_message = "Set api_image_tag to a pushed image before running API tasks."
  }
}

variable "api_cpu" {
  description = "CPU units per API task (1024 = 1 vCPU). The API only signs URLs and reads or writes small DynamoDB items, so the smallest size is enough."
  type        = number
  default     = 256
}

variable "api_memory" {
  description = "Memory per API task, in MiB. Fargate allows 512 to 2048 with 256 CPU."
  type        = number
  default     = 512
}

variable "monthly_budget_usd" {
  description = "Monthly AWS spend, in US dollars, that the budget alerts are measured against. Covers the whole account."
  type        = number
  default     = 25

  validation {
    condition     = var.monthly_budget_usd > 0
    error_message = "monthly_budget_usd must be more than 0."
  }
}

variable "budget_alert_emails" {
  description = "Email addresses that receive the budget alerts."
  type        = list(string)

  validation {
    condition     = length(var.budget_alert_emails) > 0 && alltrue([for e in var.budget_alert_emails : can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", e))])
    error_message = "Give at least one email address, each of the form name@example.com."
  }
}

variable "tags" {
  description = "Extra tags added to every resource, on top of Project, Environment and Terraform."
  type        = map(string)
  default     = {}
}
