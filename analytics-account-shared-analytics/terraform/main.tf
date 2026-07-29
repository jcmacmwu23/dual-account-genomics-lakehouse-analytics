terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

# ===========================================================================
# PROVIDER
#   aws.analytics - The shared analytics (consumer) account.
#
# Deploy this stack with credentials that already belong to the analytics
# account, e.g. `AWS_PROFILE=analytics terraform apply`. Since we have direct
# credentials for the target account, Terraform does not need to assume an
# intermediate role here.
#
# This account is a pure CONSUMER: it holds no source data. It receives a
# Lake Formation cross-account grant from the genomics-data producer
# (project5 Account A - Iceberg variant tables), resource-links it locally,
# and runs variant analytics over it.
# ===========================================================================
provider "aws" {
  alias  = "analytics"
  region = var.aws_region
}

locals {
  analytics_account_id            = var.analytics_account_id
  producer_airflow_role_arn       = "arn:aws:iam::${var.genomics_producer_account_id}:role/${var.producer_airflow_role_name}"
  producer_status_reader_role_arn = "arn:aws:iam::${var.genomics_producer_account_id}:role/${var.producer_status_reader_role_name}"
}

# ===========================================================================
# KMS + S3  (analytics lakehouse: variant-analytics outputs, scripts, Athena results)
# ===========================================================================
resource "aws_kms_key" "analytics" {
  provider                = aws.analytics
  description             = "${var.project_name} shared-analytics CMK"
  enable_key_rotation     = true
  deletion_window_in_days = 7
}

resource "aws_kms_alias" "analytics" {
  provider      = aws.analytics
  name          = "alias/${var.project_name}-analytics"
  target_key_id = aws_kms_key.analytics.key_id
}

resource "aws_s3_bucket" "analytics" {
  provider = aws.analytics
  bucket   = var.analytics_bucket_name
}

resource "aws_s3_bucket_server_side_encryption_configuration" "analytics" {
  provider = aws.analytics
  bucket   = aws_s3_bucket.analytics.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.analytics.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "analytics" {
  provider                = aws.analytics
  bucket                  = aws_s3_bucket.analytics.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# ===========================================================================
# LAKE FORMATION - consumer side
#
# Producers grant to THIS account (see the project3/project5 add-ons); those
# grants arrive as RAM shares that must be accepted (manual, see README).
# Here we: set a dedicated LF admin, resource-link both producer databases,
# and sub-grant SELECT to the analytics Glue job role.
# ===========================================================================
resource "aws_iam_role" "lf_admin" {
  provider = aws.analytics
  name     = "${var.project_name}-lf-admin"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { AWS = "arn:aws:iam::${local.analytics_account_id}:root" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "lf_admin" {
  provider   = aws.analytics
  role       = aws_iam_role.lf_admin.name
  policy_arn = "arn:aws:iam::aws:policy/AWSLakeFormationDataAdmin"
}

resource "aws_lakeformation_data_lake_settings" "this" {
  provider = aws.analytics
  admins = [
    aws_iam_role.lf_admin.arn,
  ]
}

resource "aws_glue_catalog_database" "analytics_local" {
  provider     = aws.analytics
  name         = var.local_analytics_database
  location_uri = "s3://${aws_s3_bucket.analytics.bucket}/analytics/"
}

# Resource link: local pointer to the genomics producer database shared via
# LF/RAM (project5's variant tables).
resource "aws_glue_catalog_database" "genomics_link" {
  provider = aws.analytics
  name     = "${var.project_name}_genomics"
  target_database {
    catalog_id    = var.genomics_producer_account_id
    database_name = var.genomics_database
  }
}

# Grant DESCRIBE on the local resource link itself.
resource "aws_lakeformation_permissions" "genomics_link_describe" {
  provider    = aws.analytics
  principal   = aws_iam_role.analytics_glue.arn
  permissions = ["DESCRIBE"]
  database {
    catalog_id = local.analytics_account_id
    name       = aws_glue_catalog_database.genomics_link.name
  }
  lifecycle {
    ignore_changes = [
      permissions,
      permissions_with_grant_option,
    ]
  }
  depends_on = [aws_lakeformation_data_lake_settings.this]
}

resource "aws_lakeformation_permissions" "genomics_link_tables" {
  provider    = aws.analytics
  principal   = aws_iam_role.analytics_glue.arn
  permissions = ["SELECT", "DESCRIBE"]
  table {
    catalog_id    = local.analytics_account_id
    database_name = aws_glue_catalog_database.genomics_link.name
    wildcard      = true
  }
  lifecycle {
    ignore_changes = [
      permissions,
      permissions_with_grant_option,
    ]
  }
  depends_on = [aws_lakeformation_data_lake_settings.this]
}

# ===========================================================================
# ANALYTICS GLUE JOB ROLE  (reads the genomics producer by assuming its
# data-access role; writes analytics outputs into the local lakehouse)
# ===========================================================================
resource "aws_iam_role" "analytics_glue" {
  provider = aws.analytics
  name     = "${var.project_name}-glue-job-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "glue.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "analytics_glue_service" {
  provider   = aws.analytics
  role       = aws_iam_role.analytics_glue.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSGlueServiceRole"
}

# Assume the genomics producer's cross-account data-access role to read the
# variant data, plus write to the local lakehouse and use the local CMK.
resource "aws_iam_role_policy" "analytics_glue" {
  provider = aws.analytics
  name     = "analytics-job"
  role     = aws_iam_role.analytics_glue.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "AssumeProducerRole"
        Effect   = "Allow"
        Action   = "sts:AssumeRole"
        Resource = [var.genomics_data_access_role_arn]
      },
      {
        Sid    = "ReadProducerLakeDirectly"
        Effect = "Allow"
        Action = ["s3:GetObject", "s3:ListBucket"]
        Resource = [
          "arn:aws:s3:::${var.genomics_lake_bucket_name}",
          "arn:aws:s3:::${var.genomics_lake_bucket_name}/results/*"
        ]
      },
      {
        Sid      = "UseProducerLakeKeyDirectly"
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:DescribeKey"]
        Resource = [var.genomics_kms_key_arn]
      },
      {
        Sid      = "WriteAnalyticsOutputs"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:ListBucket"]
        Resource = [aws_s3_bucket.analytics.arn, "${aws_s3_bucket.analytics.arn}/*"]
      },
      {
        Sid      = "ReadScriptsBucket"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:ListBucket"]
        Resource = [aws_s3_bucket.scripts.arn, "${aws_s3_bucket.scripts.arn}/*"]
      },
      {
        Sid      = "UseAnalyticsKey"
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:GenerateDataKey", "kms:DescribeKey"]
        Resource = [aws_kms_key.analytics.arn]
      },
      {
        Sid      = "GlueCatalog"
        Effect   = "Allow"
        Action   = ["glue:GetTable", "glue:GetTables", "glue:GetDatabase", "glue:GetDatabases", "glue:GetPartitions", "glue:CreateTable", "glue:UpdateTable"]
        Resource = "*"
      },
      {
        Sid      = "LakeFormationVend"
        Effect   = "Allow"
        Action   = ["lakeformation:GetDataAccess"]
        Resource = "*"
      }
    ]
  })
}

resource "aws_iam_role_policy" "analytics_glue_local_db" {
  provider = aws.analytics
  name     = "analytics-local-db"
  role     = aws_iam_role.analytics_glue.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "ManageLocalAnalyticsCatalog"
      Effect   = "Allow"
      Action   = ["glue:GetDatabase", "glue:GetDatabases", "glue:CreateTable", "glue:GetTable", "glue:GetTables", "glue:UpdateTable", "glue:GetPartitions"]
      Resource = "*"
    }]
  })
}

# ---------------------------------------------------------------------------
# Variant analytics (PySpark on Glue 4.0) - reads project5's shared variant
# tables via the LF cross-account grant and writes a summary Iceberg table.
# ---------------------------------------------------------------------------
resource "aws_s3_bucket" "scripts" {
  provider = aws.analytics
  bucket   = var.scripts_bucket_name
}

resource "aws_s3_object" "analytics_job" {
  provider = aws.analytics
  bucket   = aws_s3_bucket.scripts.id
  key      = "jobs/variant_analytics.py"
  source   = "${path.module}/../jobs/variant_analytics.py"
  etag     = filemd5("${path.module}/../jobs/variant_analytics.py")
}

resource "aws_glue_job" "variant_analytics" {
  provider          = aws.analytics
  name              = "${var.project_name}-variant-analytics"
  role_arn          = aws_iam_role.analytics_glue.arn
  glue_version      = "4.0"
  worker_type       = "G.2X"
  number_of_workers = 3
  timeout           = 45

  command {
    name            = "glueetl"
    script_location = "s3://${aws_s3_bucket.scripts.bucket}/jobs/variant_analytics.py"
    python_version  = "3"
  }

  default_arguments = {
    "--datalake-formats"                 = "iceberg"
    "--genomics_role"                    = var.genomics_data_access_role_arn
    "--genomics_db"                      = var.genomics_database
    "--genomics_warehouse"               = "s3://${var.genomics_lake_bucket_name}/results/"
    "--genomics_producer_account"        = var.genomics_producer_account_id
    "--analytics_bucket"                 = var.analytics_bucket_name
    "--local_analytics_db"               = aws_glue_catalog_database.analytics_local.name
    "--enable-continuous-cloudwatch-log" = "true"
    "--job-language"                     = "python"
  }
}

# ===========================================================================
# ATHENA  (governed queries over the resource-linked variant tables)
# ===========================================================================
resource "aws_s3_bucket" "athena_results" {
  provider = aws.analytics
  bucket   = "${var.analytics_bucket_name}-athena"
}

resource "aws_athena_workgroup" "variants" {
  provider = aws.analytics
  name     = "${var.project_name}-variants"
  configuration {
    result_configuration {
      output_location = "s3://${aws_s3_bucket.athena_results.bucket}/output/"
      encryption_configuration {
        encryption_option = "SSE_KMS"
        kms_key_arn       = aws_kms_key.analytics.arn
      }
    }
  }
}

# ===========================================================================
# Audit trail: genomic data is sensitive, so keep CloudTrail on in this
# account too. Minimal CloudTrail -> encrypted log bucket.
# ===========================================================================
resource "aws_s3_bucket" "trail" {
  provider = aws.analytics
  bucket   = "${var.analytics_bucket_name}-trail"
}

data "aws_iam_policy_document" "trail" {
  provider = aws.analytics
  statement {
    sid       = "AWSCloudTrailAclCheck"
    actions   = ["s3:GetBucketAcl"]
    resources = [aws_s3_bucket.trail.arn]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
  }
  statement {
    sid       = "AWSCloudTrailWrite"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.trail.arn}/AWSLogs/${local.analytics_account_id}/*"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }
  }
}

resource "aws_s3_bucket_policy" "trail" {
  provider = aws.analytics
  bucket   = aws_s3_bucket.trail.id
  policy   = data.aws_iam_policy_document.trail.json
}

resource "aws_cloudtrail" "analytics" {
  provider                      = aws.analytics
  name                          = "${var.project_name}-analytics"
  s3_bucket_name                = aws_s3_bucket.trail.id
  include_global_service_events = true
  is_multi_region_trail         = true
  enable_log_file_validation    = true
  depends_on                    = [aws_s3_bucket_policy.trail]
}

# ===========================================================================
# SAGEMAKER ML TIER  (analysis layer, downstream of the variant tables)
#
# PySpark plays two DIFFERENT roles in this project:
#   * Glue PySpark  -> variant analytics (data pipeline / ETL, above).
#   * SageMaker Processing (PySpark) -> feature engineering (analysis-prep).
# Then a SageMaker Training job fits an ANCESTRY classifier (predict a sample's
# 1000 Genomes superpopulation from its genotype profile - a genomics-only
# target) and registers it in the Model Registry. No always-on endpoint
# (batch inference only), so the tier is ~$0 when idle.
#
# The ML tier reads the LOCAL genotypes + samples tables that Tier 1
# materialized, so it needs no cross-account access of its own.
#
# Terraform provisions the execution role + model registry. The Processing,
# Training, and Register steps are a SageMaker Pipeline defined + run from the
# SDK (../ml/pipeline.py) - jobs are runtime.
# ===========================================================================
resource "aws_iam_role" "sagemaker" {
  provider = aws.analytics
  name     = "${var.project_name}-sagemaker-exec"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "sagemaker.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "sagemaker" {
  provider = aws.analytics
  name     = "sagemaker-exec"
  role     = aws_iam_role.sagemaker.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "CohortAndArtifacts"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:ListBucket", "s3:DeleteObject"]
        Resource = [aws_s3_bucket.analytics.arn, "${aws_s3_bucket.analytics.arn}/*"]
      },
      {
        Sid      = "UseAnalyticsKey"
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:GenerateDataKey", "kms:DescribeKey"]
        Resource = [aws_kms_key.analytics.arn]
      },
      {
        Sid      = "ReadCohortCatalog"
        Effect   = "Allow"
        Action   = ["glue:GetTable", "glue:GetTables", "glue:GetDatabase", "glue:GetDatabases", "glue:GetPartitions", "lakeformation:GetDataAccess"]
        Resource = "*"
      },
      {
        Sid      = "PullBuiltinImages"
        Effect   = "Allow"
        Action   = ["ecr:GetAuthorizationToken", "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer"]
        Resource = "*"
      },
      {
        Sid      = "Logs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "*"
      }
    ]
  })
}

# SageMaker needs to pass its own execution role to the jobs it launches.
resource "aws_iam_role_policy" "sagemaker_passrole" {
  provider = aws.analytics
  name     = "sagemaker-passrole"
  role     = aws_iam_role.sagemaker.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "iam:PassRole"
      Resource = aws_iam_role.sagemaker.arn
      Condition = {
        StringEquals = { "iam:PassedToService" = "sagemaker.amazonaws.com" }
      }
    }]
  })
}

# Model Registry group that pipeline.py registers trained models into.
resource "aws_sagemaker_model_package_group" "ancestry" {
  provider                        = aws.analytics
  model_package_group_name        = "${var.project_name}-ancestry"
  model_package_group_description = "Ancestry (superpopulation) classifiers trained on 1000 Genomes genotypes."
}

# ===========================================================================
# CROSS-ACCOUNT ORCHESTRATION ROLE  (assumed by Project5's Airflow)
#
# Optional. When enabled, Project5's Airflow (running in the genomics producer
# account) assumes this role to trigger the analytics Glue job and the
# SageMaker pipeline in this account - so one DAG orchestrates the whole
# cross-account Path A flow. Trust is delegated to the producer account's IAM.
# ===========================================================================
resource "aws_iam_role" "airflow_orchestrator" {
  count    = var.enable_cross_account_orchestration ? 1 : 0
  provider = aws.analytics
  name     = "${var.project_name}-airflow-orchestrator"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { AWS = local.producer_airflow_role_arn }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "airflow_orchestrator" {
  count    = var.enable_cross_account_orchestration ? 1 : 0
  provider = aws.analytics
  name     = "orchestrate"
  role     = aws_iam_role.airflow_orchestrator[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "RunAnalyticsGlue"
        Effect   = "Allow"
        Action   = ["glue:StartJobRun", "glue:GetJobRun", "glue:GetJobRuns"]
        Resource = "*"
      },
      {
        Sid      = "RunSageMakerPipeline"
        Effect   = "Allow"
        Action   = ["sagemaker:StartPipelineExecution", "sagemaker:DescribePipelineExecution", "sagemaker:ListPipelineExecutionSteps"]
        Resource = "*"
      }
    ]
  })
}

resource "aws_iam_role" "status_reader" {
  provider = aws.analytics
  name     = "${var.project_name}-status-reader"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { AWS = local.producer_status_reader_role_arn }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "status_reader" {
  provider = aws.analytics
  name     = "cloudwatch-read"
  role     = aws_iam_role.status_reader.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ReadCloudWatchMetrics"
        Effect   = "Allow"
        Action   = ["cloudwatch:GetMetricData", "cloudwatch:GetMetricStatistics", "cloudwatch:ListMetrics"]
        Resource = "*"
      },
      {
        Sid      = "ReadAnalyticsGlueRuns"
        Effect   = "Allow"
        Action   = ["glue:GetJobRun", "glue:GetJobRuns"]
        Resource = "*"
      }
    ]
  })
}

# ===========================================================================
# CLOUDWATCH MONITORING  (consumer-side dashboard + basic alarms)
# ===========================================================================
resource "aws_cloudwatch_dashboard" "operations" {
  provider       = aws.analytics
  dashboard_name = "${var.project_name}-ops"
  dashboard_body = jsonencode({
    widgets = [
      {
        type   = "metric"
        x      = 0
        y      = 0
        width  = 12
        height = 6
        properties = {
          title   = "Analytics Glue Job"
          view    = "timeSeries"
          stacked = false
          region  = var.aws_region
          metrics = [
            ["AWS/Glue", "glue.driver.aggregate.elapsedTime", "JobName", aws_glue_job.variant_analytics.name],
            [".", "glue.driver.aggregate.numFailedTasks", ".", "."]
          ]
        }
      },
      {
        type   = "metric"
        x      = 12
        y      = 0
        width  = 12
        height = 6
        properties = {
          title   = "Analytics Athena Workgroup"
          view    = "timeSeries"
          stacked = false
          region  = var.aws_region
          metrics = [
            ["AWS/Athena", "ProcessedBytes", "WorkGroup", aws_athena_workgroup.variants.name],
            [".", "QuerySuccessful", ".", "."],
            [".", "QueryFailed", ".", "."]
          ]
        }
      },
      {
        type   = "metric"
        x      = 0
        y      = 6
        width  = 12
        height = 6
        properties = {
          title   = "Analytics Lakehouse Storage"
          view    = "timeSeries"
          stacked = false
          region  = var.aws_region
          metrics = [
            ["AWS/S3", "BucketSizeBytes", "BucketName", aws_s3_bucket.analytics.bucket, "StorageType", "StandardStorage"],
            [".", "NumberOfObjects", ".", ".", "StorageType", "AllStorageTypes"]
          ]
        }
      },
      {
        type   = "metric"
        x      = 12
        y      = 6
        width  = 12
        height = 6
        properties = {
          title   = "CloudTrail Health"
          view    = "timeSeries"
          stacked = false
          region  = var.aws_region
          metrics = [
            ["AWS/CloudTrail", "DeliveryErrors", "TrailName", aws_cloudtrail.analytics.name],
            [".", "DeliveryThrottling", ".", "."]
          ]
        }
      }
    ]
  })
}

resource "aws_sns_topic" "operations" {
  provider = aws.analytics
  name     = "${var.project_name}-ops-alerts"
}

resource "aws_sns_topic_subscription" "operations_email" {
  provider  = aws.analytics
  topic_arn = aws_sns_topic.operations.arn
  protocol  = "email"
  endpoint  = var.alarm_email
}

resource "aws_cloudwatch_metric_alarm" "analytics_glue_failed_tasks" {
  provider            = aws.analytics
  alarm_name          = "${var.project_name}-variant-analytics-failed-tasks"
  alarm_description   = "The analytics Glue job reported failed tasks."
  namespace           = "AWS/Glue"
  metric_name         = "glue.driver.aggregate.numFailedTasks"
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.operations.arn]
  ok_actions          = [aws_sns_topic.operations.arn]
  dimensions = {
    JobName = aws_glue_job.variant_analytics.name
  }
}

resource "aws_cloudwatch_metric_alarm" "cloudtrail_delivery_errors" {
  provider            = aws.analytics
  alarm_name          = "${var.project_name}-cloudtrail-delivery-errors"
  alarm_description   = "CloudTrail is reporting delivery errors in the analytics account."
  namespace           = "AWS/CloudTrail"
  metric_name         = "DeliveryErrors"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.operations.arn]
  ok_actions          = [aws_sns_topic.operations.arn]
  dimensions = {
    TrailName = aws_cloudtrail.analytics.name
  }
}
