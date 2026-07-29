output "analytics_account_id" {
  description = "The shared analytics account ID."
  value       = var.analytics_account_id
}

output "genomics_resource_link" {
  description = "Local Glue database resource-linked to the genomics producer."
  value       = aws_glue_catalog_database.genomics_link.name
}

output "local_analytics_database" {
  description = "Local Glue database that stores the consumer account's materialized analytics tables."
  value       = aws_glue_catalog_database.analytics_local.name
}

output "variant_analytics_job_name" {
  description = "Glue PySpark variant-analytics job."
  value       = aws_glue_job.variant_analytics.name
}

output "athena_workgroup" {
  description = "Run governed queries over the shared variant tables here."
  value       = aws_athena_workgroup.variants.name
}

output "lf_admin_role_arn" {
  description = "Dedicated Lake Formation admin role for the analytics account."
  value       = aws_iam_role.lf_admin.arn
}

output "analytics_glue_role_arn" {
  description = "Provide this to the producers so they can grant it access (KMS/LF/assume-role)."
  value       = aws_iam_role.analytics_glue.arn
}

output "sagemaker_role_arn" {
  description = "SageMaker execution role (pass to ml/pipeline.py)."
  value       = aws_iam_role.sagemaker.arn
}

output "model_package_group" {
  description = "SageMaker Model Registry group for the ancestry classifier."
  value       = aws_sagemaker_model_package_group.ancestry.model_package_group_name
}

output "sagemaker_pipeline_name" {
  description = "SageMaker pipeline name for the ancestry classifier."
  value       = "ancestry-classifier"
}

output "airflow_orchestrator_role_arn" {
  description = "Role Project5's Airflow assumes to orchestrate this account (null unless enabled). Feed to Project5's Airflow env."
  value       = var.enable_cross_account_orchestration ? aws_iam_role.airflow_orchestrator[0].arn : null
}

output "operations_dashboard_name" {
  description = "CloudWatch dashboard for consumer-side operations."
  value       = aws_cloudwatch_dashboard.operations.dashboard_name
}

output "operations_topic_arn" {
  description = "SNS topic for consumer-side operational alarms."
  value       = aws_sns_topic.operations.arn
}

output "status_reader_role_arn" {
  description = "Cross-account role that the producer's public status page assumes to read analytics CloudWatch metrics."
  value       = aws_iam_role.status_reader.arn
}
