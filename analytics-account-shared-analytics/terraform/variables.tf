variable "aws_region" {
  description = "Region for the analytics account (match the producers)."
  type        = string
  default     = "us-east-2"
}

variable "project_name" {
  description = "Prefix for resource names."
  type        = string
  default     = "biolake-analytics"
}

variable "local_analytics_database" {
  description = "Local Glue database that stores the consumer account's materialized analytics tables."
  type        = string
  default     = "analytics"
}

variable "analytics_account_id" {
  description = "Account ID of the pre-existing analytics account (invited into the Org)."
  type        = string
}

# --- Producer 1: genomics-data (project5 Account A) ------------------------
variable "genomics_producer_account_id" {
  description = "Account ID of project5's genomics-data account (catalog owner of the variant tables)."
  type        = string
}

variable "genomics_database" {
  description = "Glue database name shared from the genomics producer (e.g. genomics-xacct_variants)."
  type        = string
}

variable "genomics_data_access_role_arn" {
  description = "ARN of the cross-account data-access role in the genomics producer that this account assumes to read variant data."
  type        = string
}

variable "genomics_lake_bucket_name" {
  description = "Producer S3 lake bucket name so the analytics Glue catalog can point at the producer Iceberg warehouse."
  type        = string
}

variable "genomics_kms_key_arn" {
  description = "Producer KMS key ARN protecting the shared genomics lake bucket."
  type        = string
}

variable "enable_cross_account_orchestration" {
  description = "Create an orchestrator role Project5's Airflow assumes to trigger this account's Glue job + SageMaker pipeline."
  type        = bool
  default     = false
}

variable "producer_airflow_role_name" {
  description = "Name of the producer account Airflow EC2 role that may assume this account's orchestrator role."
  type        = string
  default     = "genomics-xacct-airflow-ec2"
}

variable "producer_status_reader_role_name" {
  description = "Name of the producer account Lambda role that may assume this account's CloudWatch status-reader role."
  type        = string
  default     = "genomics-xacct-public-status-reader"
}

# --- Buckets ---------------------------------------------------------------
variable "analytics_bucket_name" {
  description = "Globally-unique bucket for cohort/join outputs (Iceberg)."
  type        = string
}

variable "scripts_bucket_name" {
  description = "Globally-unique bucket for Glue job scripts."
  type        = string
}

variable "alarm_email" {
  description = "Email address subscribed to consumer-side operational alarms."
  type        = string
}
