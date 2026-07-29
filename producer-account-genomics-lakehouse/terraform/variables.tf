variable "aws_region" {
  description = "Region to deploy into. Must match the project6 analytics account for LF sharing."
  type        = string
  default     = "us-east-2"
}

variable "project_name" {
  description = "Prefix for all resource names."
  type        = string
  default     = "genomics-xacct"
}

variable "lake_bucket_name" {
  description = "Globally-unique S3 bucket name for the lakehouse (raw/curated/results zones)."
  type        = string
}

variable "scripts_bucket_name" {
  description = "Globally-unique S3 bucket name for Glue job scripts."
  type        = string
}

variable "lf_admin_principal_arns" {
  description = "IAM principal ARNs (besides the lf_admin role) to make Lake Formation admins. MUST include the identity you run Terraform as, or the first LF grant fails."
  type        = list(string)
  default     = []
}

# --- Optional: share variant tables with the project6 analytics account ----
variable "share_to_analytics_account_id" {
  description = "Account ID of the shared-analytics account (project6). Empty = don't share."
  type        = string
  default     = ""
}

variable "analytics_glue_role_name" {
  description = "Name of the analytics account's Glue job role (allowed to assume the data-access role)."
  type        = string
  default     = "biolake-analytics-glue-job-role"
}

variable "analytics_orchestrator_role_name" {
  description = "Name of the analytics account's orchestrator role that Airflow assumes to trigger its Glue job + SageMaker pipeline."
  type        = string
  default     = "biolake-analytics-airflow-orchestrator"
}

variable "analytics_status_reader_role_name" {
  description = "Name of the analytics account role that the public status Lambda assumes to read selected CloudWatch metrics."
  type        = string
  default     = "biolake-analytics-status-reader"
}

variable "alarm_email" {
  description = "Email address subscribed to producer-side operational alarms."
  type        = string
}
