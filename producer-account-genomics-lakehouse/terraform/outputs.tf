output "account_id" {
  description = "The account this project deploys into (the genomics producer)."
  value       = data.aws_caller_identity.current.account_id
}

output "lake_bucket" {
  description = "Lakehouse bucket."
  value       = aws_s3_bucket.lake.bucket
}

output "variants_database" {
  description = "Glue database of variant tables (feed to project6 genomics_database)."
  value       = aws_glue_catalog_database.variants.name
}

output "cross_account_role_arn" {
  description = "Role project6 assumes to read the variant data (feed to project6 genomics_data_access_role_arn). Null unless sharing is enabled."
  value       = local.share_analytics ? aws_iam_role.data_access[0].arn : null
}

output "lf_admin_role_arn" {
  description = "Dedicated Lake Formation admin role (assume this to administer governance)."
  value       = aws_iam_role.lf_admin.arn
}

output "glue_job_name" {
  description = "Stage 2 PySpark job (VCF -> Iceberg)."
  value       = aws_glue_job.vcf_to_iceberg.name
}

output "athena_workgroup" {
  description = "Query the governed Iceberg tables here."
  value       = aws_athena_workgroup.variants.name
}

output "airflow_public_ip" {
  description = "Airflow UI at http://<ip>:8080 when the instance is running."
  value       = aws_instance.airflow.public_ip
}

output "airflow_ui_url" {
  description = "Public Airflow web UI URL."
  value       = "http://${aws_instance.airflow.public_ip}:8080"
}

output "operations_dashboard_name" {
  description = "CloudWatch dashboard for producer-side operations."
  value       = aws_cloudwatch_dashboard.operations.dashboard_name
}

output "operations_topic_arn" {
  description = "SNS topic for producer-side operational alarms."
  value       = aws_sns_topic.operations.arn
}

output "public_status_page_url" {
  description = "Anonymous public status page that mirrors selected CloudWatch metrics, fronted by CloudFront."
  value       = "https://${aws_cloudfront_distribution.public_status.domain_name}"
}

output "public_status_api_url" {
  description = "Public metrics API path behind the CloudFront status page."
  value       = "https://${aws_cloudfront_distribution.public_status.domain_name}/api"
}

output "public_status_cloudfront_domain" {
  description = "CloudFront distribution domain for the public status dashboard."
  value       = aws_cloudfront_distribution.public_status.domain_name
}
