variable "aws_region" {
  description = "AWS workload Region."
  type        = string
  default     = "us-east-1"
}

variable "resource_prefix" {
  description = "Prefix used consistently for workload resources."
  type        = string
  default     = "escalateiq"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,23}$", var.resource_prefix))
    error_message = "Use 2 to 24 lowercase letters, digits, or hyphens, beginning with a letter."
  }
}

variable "monthly_budget_limit_usd" {
  description = "Monthly account-wide AWS Budgets notification threshold in USD."
  type        = number
  default     = 5
  validation {
    condition     = var.monthly_budget_limit_usd > 0
    error_message = "The budget must be greater than zero."
  }
}

variable "alert_email" {
  description = "Optional address for SNS and budget email notifications."
  type        = string
  default     = ""
  sensitive   = true
  validation {
    condition     = var.alert_email == "" || can(regex("^[^@ ]+@[^@ ]+\\.[^@ ]+$", var.alert_email))
    error_message = "Provide a valid email address or an empty string."
  }
}

variable "model_id" {
  description = "Bedrock model or inference profile ID with Converse, structured outputs, and guardrail support."
  type        = string
  default     = "us.anthropic.claude-haiku-4-5-20251001-v1:0"
  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9.:-]+$", var.model_id))
    error_message = "Use a Bedrock foundation model ID or system inference profile ID."
  }
}

variable "model_destination_regions" {
  description = "Exact foundation model destinations for a cross-Region profile. Set to [] for an in-Region model."
  type        = set(string)
  default     = ["us-east-1", "us-east-2", "us-west-2"]
  validation {
    condition     = alltrue([for region in var.model_destination_regions : can(regex("^[a-z]{2}(-[a-z]+)+-[0-9]+$", region))])
    error_message = "Enter valid AWS Region identifiers."
  }
}

variable "github_repo" {
  description = "Case-sensitive GitHub repository trusted for OIDC."
  type        = string
  default     = "Pacman006/escalateiq-aws-demo"
  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repo))
    error_message = "Use owner/repository."
  }
}

variable "enable_github_oidc" {
  description = "Manage the GitHub deployment role. Bootstrap and change the role with a separate administrator identity."
  type        = bool
  default     = false
}

variable "create_github_oidc_provider" {
  description = "Create the GitHub OIDC provider. Set false when the account already has the provider."
  type        = bool
  default     = false
}

variable "state_bucket" {
  description = "Existing Terraform S3 backend bucket. Required when enabling GitHub OIDC."
  type        = string
  default     = ""
  validation {
    condition     = var.state_bucket == "" || can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.state_bucket))
    error_message = "Provide an S3 bucket name."
  }
}

variable "state_key" {
  description = "Exact object key used for Terraform state and its adjacent lock."
  type        = string
  default     = "escalateiq/terraform.tfstate"
  validation {
    condition     = can(regex("^[A-Za-z0-9._/-]+$", var.state_key))
    error_message = "Use a nonempty state key without wildcard characters."
  }
}
