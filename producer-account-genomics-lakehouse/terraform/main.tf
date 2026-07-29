terraform {
  required_version = ">= 1.5"
  required_providers {
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.5"
    }
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

# ===========================================================================
# PROVIDER  (single account)
#
# Project5 deploys into the shared account alongside projects 1-4. The one
# cross-account boundary is the Lake Formation share to the project6 analytics
# account (var.share_to_analytics_account_id) - see the LF grants below.
# ===========================================================================
provider "aws" {
  region = var.aws_region
}

data "aws_caller_identity" "current" {}

locals {
  account_id      = data.aws_caller_identity.current.account_id
  share_analytics = var.share_to_analytics_account_id != ""
  analytics_glue_role_arn = local.share_analytics ? (
    "arn:aws:iam::${var.share_to_analytics_account_id}:role/${var.analytics_glue_role_name}"
  ) : ""
  analytics_status_reader_role_arn = local.share_analytics ? (
    "arn:aws:iam::${var.share_to_analytics_account_id}:role/${var.analytics_status_reader_role_name}"
  ) : ""
  public_status_bucket_name = "${var.project_name}-status-${local.account_id}"
  public_status_api_origin  = trimsuffix(replace(aws_lambda_function_url.public_status.function_url, "https://", ""), "/")
}

# ===========================================================================
# KMS  (encrypts the lakehouse)
# ===========================================================================
resource "aws_kms_key" "lake" {
  description             = "${var.project_name} genomics lakehouse CMK"
  enable_key_rotation     = true
  deletion_window_in_days = 7

  # Root admin = the account manages the key via IAM. Same-account roles (the
  # compute roles below) get key access through their IAM policies; the project6
  # analytics role reaches it by assuming the same-account data-access role.
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [{
        Sid       = "AccountAdmin"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${local.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      }],
      local.share_analytics ? [{
        Sid    = "AllowAnalyticsGlueDecrypt"
        Effect = "Allow"
        Principal = {
          AWS = local.analytics_glue_role_arn
        }
        Action = [
          "kms:Decrypt",
          "kms:DescribeKey"
        ]
        Resource = "*"
      }] : []
    )
  })
}

resource "aws_kms_alias" "lake" {
  name          = "alias/${var.project_name}-lake"
  target_key_id = aws_kms_key.lake.key_id
}

# ===========================================================================
# S3 LAKEHOUSE ZONES  (raw / curated / results)
# ===========================================================================
resource "aws_s3_bucket" "lake" {
  bucket = var.lake_bucket_name
}

resource "aws_s3_bucket_versioning" "lake" {
  bucket = aws_s3_bucket.lake.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "lake" {
  bucket = aws_s3_bucket.lake.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.lake.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "lake" {
  bucket                  = aws_s3_bucket.lake.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_policy" "lake_cross_account_read" {
  count  = local.share_analytics ? 1 : 0
  bucket = aws_s3_bucket.lake.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowAnalyticsGlueListResults"
        Effect = "Allow"
        Principal = {
          AWS = local.analytics_glue_role_arn
        }
        Action   = ["s3:ListBucket"]
        Resource = [aws_s3_bucket.lake.arn]
      },
      {
        Sid    = "AllowAnalyticsGlueReadResultsObjects"
        Effect = "Allow"
        Principal = {
          AWS = local.analytics_glue_role_arn
        }
        Action   = ["s3:GetObject"]
        Resource = ["${aws_s3_bucket.lake.arn}/results/*"]
      }
    ]
  })
}

# ===========================================================================
# GLUE CATALOG + LAKE FORMATION
#
# The variants Iceberg database is registered with Lake Formation and shared
# cross-account to the project6 analytics account (delivered as a RAM invite
# that project6 must accept - see README).
# ===========================================================================
resource "aws_glue_catalog_database" "variants" {
  name         = "${replace(var.project_name, "-", "_")}_variants"
  location_uri = "s3://${aws_s3_bucket.lake.bucket}/results/"
}

# Dedicated Lake Formation admin role (preferred over naming the account root).
resource "aws_iam_role" "lf_admin" {
  name = "${var.project_name}-lf-admin"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { AWS = "arn:aws:iam::${local.account_id}:root" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "lf_admin" {
  role       = aws_iam_role.lf_admin.name
  policy_arn = "arn:aws:iam::aws:policy/AWSLakeFormationDataAdmin"
}

# LF admins: the lf_admin role + whatever principals run Terraform / administer
# governance. The identity you APPLY with must be in this list, or the first LF
# grant fails with AccessDenied. Set lf_admin_principal_arns in tfvars.
resource "aws_lakeformation_data_lake_settings" "this" {
  admins = concat([aws_iam_role.lf_admin.arn], var.lf_admin_principal_arns)
}

# Register the results zone so LF (not just IAM) governs the Iceberg tables.
resource "aws_lakeformation_resource" "results_zone" {
  arn        = "${aws_s3_bucket.lake.arn}/results"
  depends_on = [aws_lakeformation_data_lake_settings.this]
}

# Same-account: let the Glue job create/read the variant tables under LF.
resource "aws_lakeformation_permissions" "glue_db" {
  principal   = aws_iam_role.glue_job.arn
  permissions = ["CREATE_TABLE", "DESCRIBE", "ALTER"]
  database {
    catalog_id = local.account_id
    name       = aws_glue_catalog_database.variants.name
  }
  lifecycle {
    ignore_changes = [
      permissions,
      permissions_with_grant_option,
    ]
  }
  depends_on = [aws_lakeformation_data_lake_settings.this]
}

resource "aws_lakeformation_permissions" "glue_loc" {
  principal   = aws_iam_role.glue_job.arn
  permissions = ["DATA_LOCATION_ACCESS"]
  data_location { arn = "${aws_s3_bucket.lake.arn}/results" }
  depends_on = [aws_lakeformation_resource.results_zone]
}

# --- Cross-account grant to the project6 analytics account (optional) -------
resource "aws_lakeformation_permissions" "db_to_analytics" {
  count                         = local.share_analytics ? 1 : 0
  principal                     = var.share_to_analytics_account_id
  permissions                   = ["DESCRIBE"]
  permissions_with_grant_option = ["DESCRIBE"]
  database {
    catalog_id = local.account_id
    name       = aws_glue_catalog_database.variants.name
  }
  depends_on = [aws_lakeformation_data_lake_settings.this]
}

resource "aws_lakeformation_permissions" "tables_to_analytics" {
  count                         = local.share_analytics ? 1 : 0
  principal                     = var.share_to_analytics_account_id
  permissions                   = ["SELECT", "DESCRIBE"]
  permissions_with_grant_option = ["SELECT", "DESCRIBE"]
  table {
    catalog_id    = local.account_id
    database_name = aws_glue_catalog_database.variants.name
    wildcard      = true
  }
  depends_on = [aws_lakeformation_data_lake_settings.this]
}

resource "aws_glue_resource_policy" "analytics_catalog_share" {
  count = local.share_analytics ? 1 : 0

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowAnalyticsCatalogRead"
        Effect = "Allow"
        Principal = {
          AWS = local.analytics_glue_role_arn
        }
        Action = [
          "glue:GetDatabase",
          "glue:GetDatabases",
          "glue:GetTable",
          "glue:GetTables",
          "glue:GetPartitions"
        ]
        Resource = [
          "arn:aws:glue:${var.aws_region}:${local.account_id}:catalog",
          "arn:aws:glue:${var.aws_region}:${local.account_id}:database/${aws_glue_catalog_database.variants.name}",
          "arn:aws:glue:${var.aws_region}:${local.account_id}:table/${aws_glue_catalog_database.variants.name}/*"
        ]
      }
    ]
  })

  depends_on = [
    aws_glue_catalog_database.variants,
    aws_lakeformation_permissions.db_to_analytics,
    aws_lakeformation_permissions.tables_to_analytics,
  ]
}

# ===========================================================================
# CROSS-ACCOUNT DATA-ACCESS ROLE  (assumed by the project6 analytics account)
#
# Only created when sharing is enabled. project6's Glue role assumes this to
# read the variant data; project6 holds no standing access otherwise.
# ===========================================================================
resource "aws_iam_role" "data_access" {
  count = local.share_analytics ? 1 : 0
  name  = "${var.project_name}-xacct-data-access"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { AWS = local.analytics_glue_role_arn }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "data_access" {
  count = local.share_analytics ? 1 : 0
  name  = "${var.project_name}-xacct-data-access"
  role  = aws_iam_role.data_access[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ReadResults"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:ListBucket"]
        Resource = [aws_s3_bucket.lake.arn, "${aws_s3_bucket.lake.arn}/results/*"]
      },
      {
        Sid      = "UseLakeKey"
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:DescribeKey"]
        Resource = [aws_kms_key.lake.arn]
      },
      {
        Sid      = "GlueCatalog"
        Effect   = "Allow"
        Action   = ["glue:GetTable", "glue:GetTables", "glue:GetDatabase", "glue:GetPartitions"]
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

resource "aws_lakeformation_permissions" "data_access_db" {
  count       = local.share_analytics ? 1 : 0
  principal   = aws_iam_role.data_access[0].arn
  permissions = ["DESCRIBE"]
  database {
    catalog_id = local.account_id
    name       = aws_glue_catalog_database.variants.name
  }
  lifecycle {
    ignore_changes = [
      permissions,
      permissions_with_grant_option,
    ]
  }
  depends_on = [aws_lakeformation_data_lake_settings.this]
}

resource "aws_lakeformation_permissions" "data_access_tables" {
  count       = local.share_analytics ? 1 : 0
  principal   = aws_iam_role.data_access[0].arn
  permissions = ["SELECT", "DESCRIBE"]
  table {
    catalog_id    = local.account_id
    database_name = aws_glue_catalog_database.variants.name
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

resource "aws_lakeformation_permissions" "data_access_location" {
  count       = local.share_analytics ? 1 : 0
  principal   = aws_iam_role.data_access[0].arn
  permissions = ["DATA_LOCATION_ACCESS"]
  data_location {
    arn = "${aws_s3_bucket.lake.arn}/results"
  }
  depends_on = [aws_lakeformation_resource.results_zone]
}

resource "aws_lakeformation_permissions" "analytics_glue_db" {
  count       = local.share_analytics ? 1 : 0
  principal   = local.analytics_glue_role_arn
  permissions = ["DESCRIBE"]
  database {
    catalog_id = local.account_id
    name       = aws_glue_catalog_database.variants.name
  }
  lifecycle {
    ignore_changes = [
      permissions,
      permissions_with_grant_option,
    ]
  }
  depends_on = [aws_lakeformation_data_lake_settings.this]
}

resource "aws_lakeformation_permissions" "analytics_glue_tables" {
  count       = local.share_analytics ? 1 : 0
  principal   = local.analytics_glue_role_arn
  permissions = ["SELECT", "DESCRIBE"]
  table {
    catalog_id    = local.account_id
    database_name = aws_glue_catalog_database.variants.name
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
# ATHENA  (query the governed Iceberg tables; proves LF works)
# ===========================================================================
resource "aws_s3_bucket" "athena_results" {
  bucket = "${var.lake_bucket_name}-athena"
}

resource "aws_athena_workgroup" "variants" {
  name = "${var.project_name}-variants"
  configuration {
    result_configuration {
      output_location = "s3://${aws_s3_bucket.athena_results.bucket}/output/"
      encryption_configuration {
        encryption_option = "SSE_KMS"
        kms_key_arn       = aws_kms_key.lake.arn
      }
    }
  }
}

# ===========================================================================
# WORKLOAD ROLES  (same account; direct access to the lakehouse)
#
#   batch_job - Nextflow/Batch (Stage 1) job role
#   glue_job  - Glue PySpark (Stage 2) job role
# ===========================================================================
data "aws_iam_policy_document" "lakehouse_access" {
  statement {
    sid       = "LakeReadWrite"
    effect    = "Allow"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket"]
    resources = [aws_s3_bucket.lake.arn, "${aws_s3_bucket.lake.arn}/*"]
  }
  statement {
    sid       = "ReadScriptsBucket"
    effect    = "Allow"
    actions   = ["s3:GetObject", "s3:ListBucket"]
    resources = [aws_s3_bucket.scripts.arn, "${aws_s3_bucket.scripts.arn}/*"]
  }
  statement {
    sid       = "UseLakeKey"
    effect    = "Allow"
    actions   = ["kms:Decrypt", "kms:GenerateDataKey", "kms:DescribeKey"]
    resources = [aws_kms_key.lake.arn]
  }
  statement {
    sid       = "GlueCatalog"
    effect    = "Allow"
    actions   = ["glue:GetTable", "glue:GetTables", "glue:GetDatabase", "glue:GetPartitions", "glue:CreateTable", "glue:UpdateTable"]
    resources = ["*"]
  }
  statement {
    sid       = "LakeFormationVend"
    effect    = "Allow"
    actions   = ["lakeformation:GetDataAccess"]
    resources = ["*"]
  }
}

resource "aws_iam_role" "batch_job" {
  name = "${var.project_name}-batch-job-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "batch_job" {
  name   = "lakehouse-access"
  role   = aws_iam_role.batch_job.id
  policy = data.aws_iam_policy_document.lakehouse_access.json
}

resource "aws_iam_role" "glue_job" {
  name = "${var.project_name}-glue-job-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "glue.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "glue_service" {
  role       = aws_iam_role.glue_job.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSGlueServiceRole"
}

resource "aws_iam_role_policy" "glue_job" {
  name   = "lakehouse-access"
  role   = aws_iam_role.glue_job.id
  policy = data.aws_iam_policy_document.lakehouse_access.json
}

# ===========================================================================
# STAGE 2 GLUE PYSPARK JOB  (VCF -> Iceberg tables, in-account)
# ===========================================================================
resource "aws_s3_bucket" "scripts" {
  bucket = var.scripts_bucket_name
}

resource "aws_s3_object" "vcf_to_iceberg" {
  bucket = aws_s3_bucket.scripts.id
  key    = "jobs/vcf_to_iceberg.py"
  source = "${path.module}/../jobs/vcf_to_iceberg.py"
  etag   = filemd5("${path.module}/../jobs/vcf_to_iceberg.py")
}

resource "aws_s3_object" "airflow_dag" {
  bucket = aws_s3_bucket.scripts.id
  key    = "dags/genomics_pipeline.py"
  source = "${path.module}/../dags/genomics_pipeline.py"
  etag   = filemd5("${path.module}/../dags/genomics_pipeline.py")
}

resource "aws_glue_job" "vcf_to_iceberg" {
  name              = "${var.project_name}-vcf-to-iceberg"
  role_arn          = aws_iam_role.glue_job.arn
  glue_version      = "4.0"
  worker_type       = "G.2X"
  number_of_workers = 4
  timeout           = 60

  command {
    name            = "glueetl"
    script_location = "s3://${aws_s3_bucket.scripts.bucket}/jobs/vcf_to_iceberg.py"
    python_version  = "3"
  }

  default_arguments = {
    "--datalake-formats"                 = "iceberg"
    "--lake_bucket"                      = var.lake_bucket_name
    "--glue_database"                    = aws_glue_catalog_database.variants.name
    "--max_samples"                      = "250"
    "--enable-metrics"                   = "true"
    "--enable-continuous-cloudwatch-log" = "true"
    "--job-language"                     = "python"
  }
}

# ===========================================================================
# AIRFLOW ON EC2  (orchestrator; stop the instance when idle)
#
# Standalone Airflow on a t3.small. The DAG in ../dags/genomics_pipeline.py
# triggers Stage 1 (Batch) then Stage 2 (Glue).
# ===========================================================================
data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["al2023-ami-*-x86_64"]
  }
}

data "aws_vpc" "default" {
  default = true
}

resource "aws_iam_role" "airflow_ec2" {
  name = "${var.project_name}-airflow-ec2"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "airflow_orchestrate" {
  name = "orchestrate"
  role = aws_iam_role.airflow_ec2.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        Sid    = "LocalPipeline"
        Effect = "Allow"
        Action = [
          "batch:SubmitJob", "batch:DescribeJobs", "batch:TerminateJob",
          "glue:StartJobRun", "glue:GetJobRun", "glue:GetJobRuns"
        ]
        Resource = "*"
      },
      {
        Sid      = "ReadAirflowDagFromScriptsBucket"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:ListBucket"]
        Resource = [aws_s3_bucket.scripts.arn, "${aws_s3_bucket.scripts.arn}/*"]
      }
      ], local.share_analytics ? [
      {
        # Assume the project6 orchestrator role to trigger the cross-account
        # analytics Glue job + SageMaker pipeline from one DAG.
        Sid      = "AssumeAnalyticsOrchestrator"
        Effect   = "Allow"
        Action   = "sts:AssumeRole"
        Resource = "arn:aws:iam::${var.share_to_analytics_account_id}:role/${var.analytics_orchestrator_role_name}"
      }
    ] : [])
  })
}

resource "aws_iam_role_policy_attachment" "airflow_ssm" {
  role       = aws_iam_role.airflow_ec2.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "airflow" {
  name = "${var.project_name}-airflow"
  role = aws_iam_role.airflow_ec2.name
}

resource "aws_security_group" "airflow_public" {
  name        = "${var.project_name}-airflow-public"
  description = "Public Airflow web access on port 8080."
  vpc_id      = data.aws_vpc.default.id

  ingress {
    description = "Public Airflow UI"
    from_port   = 8080
    to_port     = 8080
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_instance" "airflow" {
  ami                         = data.aws_ami.al2023.id
  instance_type               = "t3.small"
  iam_instance_profile        = aws_iam_instance_profile.airflow.name
  associate_public_ip_address = true
  monitoring                  = true
  vpc_security_group_ids      = [aws_security_group.airflow_public.id]
  user_data_replace_on_change = true

  user_data = <<-EOF
    #!/bin/bash
    set -euxo pipefail
    dnf install -y python3.11 python3.11-pip
    python3.11 -m pip install "apache-airflow==2.9.*" apache-airflow-providers-amazon

    install -d -o ec2-user -g ec2-user /home/ec2-user/airflow
    install -d -o ec2-user -g ec2-user /home/ec2-user/airflow/dags
    install -d -o ec2-user -g ec2-user /home/ec2-user/airflow/logs
    install -d -o ec2-user -g ec2-user /home/ec2-user/airflow/plugins

    aws s3 cp s3://${aws_s3_bucket.scripts.bucket}/dags/genomics_pipeline.py /home/ec2-user/airflow/dags/genomics_pipeline.py
    chown ec2-user:ec2-user /home/ec2-user/airflow/dags/genomics_pipeline.py

    cat >/etc/sysconfig/airflow <<'ENVVARS'
    AIRFLOW_HOME=/home/ec2-user/airflow
    AWS_REGION=${var.aws_region}
    AIRFLOW__CORE__LOAD_EXAMPLES=False
    PROJ5_GLUE_JOB=${aws_glue_job.vcf_to_iceberg.name}
    ANALYTICS_ORCHESTRATOR_ROLE_ARN=arn:aws:iam::${var.share_to_analytics_account_id}:role/${var.analytics_orchestrator_role_name}
    PROJ6_GLUE_JOB=biolake-analytics-variant-analytics
    SAGEMAKER_PIPELINE=ancestry-classifier
    ENVVARS

    chown ec2-user:ec2-user /etc/sysconfig/airflow

    su - ec2-user -c 'AIRFLOW_HOME=/home/ec2-user/airflow airflow db migrate'
    su - ec2-user -c 'AIRFLOW_HOME=/home/ec2-user/airflow airflow users create --username admin --password admin --firstname Bio --lastname IT --role Admin --email admin@example.com || true'

    cat >/etc/systemd/system/airflow-standalone.service <<'SERVICE'
    [Unit]
    Description=Apache Airflow Standalone
    After=network.target

    [Service]
    Type=simple
    User=ec2-user
    Group=ec2-user
    EnvironmentFile=/etc/sysconfig/airflow
    WorkingDirectory=/home/ec2-user/airflow
    ExecStart=/usr/local/bin/airflow standalone
    Restart=on-failure
    RestartSec=10

    [Install]
    WantedBy=multi-user.target
    SERVICE

    systemctl daemon-reload
    systemctl enable airflow-standalone
    systemctl start airflow-standalone
  EOF

  tags = {
    Name = "${var.project_name}-airflow"
  }
}

# ===========================================================================
# CLOUDWATCH MONITORING  (lightweight operations view + basic alarms)
# ===========================================================================
resource "aws_cloudwatch_dashboard" "operations" {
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
          title   = "Airflow EC2 Health"
          view    = "timeSeries"
          stacked = false
          region  = var.aws_region
          metrics = [
            ["AWS/EC2", "CPUUtilization", "InstanceId", aws_instance.airflow.id],
            [".", "StatusCheckFailed", ".", "."]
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
          title   = "Producer Glue Job"
          view    = "timeSeries"
          stacked = false
          region  = var.aws_region
          metrics = [
            ["AWS/Glue", "glue.driver.aggregate.elapsedTime", "JobName", aws_glue_job.vcf_to_iceberg.name],
            [".", "glue.driver.aggregate.numFailedTasks", ".", "."]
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
          title   = "Producer Athena Workgroup"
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
        x      = 12
        y      = 6
        width  = 12
        height = 6
        properties = {
          title   = "Lakehouse Storage"
          view    = "timeSeries"
          stacked = false
          region  = var.aws_region
          metrics = [
            ["AWS/S3", "BucketSizeBytes", "BucketName", aws_s3_bucket.lake.bucket, "StorageType", "StandardStorage"],
            [".", "NumberOfObjects", ".", ".", "StorageType", "AllStorageTypes"]
          ]
        }
      }
    ]
  })
}

data "archive_file" "public_status_lambda" {
  type        = "zip"
  source_file = "${path.module}/../public-status/metrics_api.py"
  output_path = "${path.module}/.terraform/public-status-metrics.zip"
}

resource "aws_iam_role" "public_status_reader" {
  name = "${var.project_name}-public-status-reader"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "public_status_reader" {
  name = "metrics-read"
  role = aws_iam_role.public_status_reader.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        Sid      = "Logs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "arn:aws:logs:${var.aws_region}:${local.account_id}:*"
      },
      {
        Sid    = "ReadProducerMetrics"
        Effect = "Allow"
        Action = [
          "cloudwatch:GetMetricData",
          "cloudwatch:GetMetricStatistics",
          "cloudwatch:ListMetrics",
          "glue:GetJobRun",
          "glue:GetJobRuns"
        ]
        Resource = "*"
      }
      ], local.share_analytics ? [
      {
        Sid      = "AssumeAnalyticsStatusReader"
        Effect   = "Allow"
        Action   = "sts:AssumeRole"
        Resource = local.analytics_status_reader_role_arn
      }
    ] : [])
  })
}

resource "aws_lambda_function" "public_status" {
  function_name    = "${var.project_name}-public-status"
  filename         = data.archive_file.public_status_lambda.output_path
  source_code_hash = data.archive_file.public_status_lambda.output_base64sha256
  role             = aws_iam_role.public_status_reader.arn
  handler          = "metrics_api.lambda_handler"
  runtime          = "python3.11"
  timeout          = 30

  environment {
    variables = {
      REGION                  = var.aws_region
      AIRFLOW_INSTANCE_ID     = aws_instance.airflow.id
      PRODUCER_GLUE_JOB       = aws_glue_job.vcf_to_iceberg.name
      ANALYTICS_ROLE_ARN      = local.analytics_status_reader_role_arn
      ANALYTICS_GLUE_JOB      = "biolake-analytics-variant-analytics"
      ANALYTICS_CLOUDTRAIL    = "biolake-analytics-analytics"
      AIRFLOW_UI_URL          = "http://${aws_instance.airflow.public_ip}:8080"
      PRODUCER_DASHBOARD_NAME = aws_cloudwatch_dashboard.operations.dashboard_name
      ANALYTICS_DASHBOARD     = "biolake-analytics-ops"
    }
  }
}

resource "aws_lambda_function_url" "public_status" {
  function_name      = aws_lambda_function.public_status.function_name
  authorization_type = "NONE"

  cors {
    allow_origins = ["*"]
    allow_methods = ["GET"]
    allow_headers = ["content-type"]
  }
}

resource "aws_lambda_permission" "public_status_url" {
  statement_id           = "AllowPublicStatusFunctionUrl"
  action                 = "lambda:InvokeFunctionUrl"
  function_name          = aws_lambda_function.public_status.function_name
  principal              = "*"
  function_url_auth_type = "NONE"
}

resource "aws_lambda_permission" "public_status_invoke" {
  statement_id  = "AllowPublicStatusInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.public_status.function_name
  principal     = "*"
}

resource "aws_s3_bucket" "public_status" {
  bucket = local.public_status_bucket_name
}

resource "aws_s3_bucket_public_access_block" "public_status" {
  bucket                  = aws_s3_bucket.public_status.id
  block_public_acls       = false
  block_public_policy     = false
  ignore_public_acls      = false
  restrict_public_buckets = false
}

resource "aws_s3_bucket_website_configuration" "public_status" {
  bucket = aws_s3_bucket.public_status.id

  index_document {
    suffix = "index.html"
  }
}

resource "aws_s3_bucket_policy" "public_status" {
  bucket = aws_s3_bucket.public_status.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "PublicRead"
      Effect    = "Allow"
      Principal = "*"
      Action    = "s3:GetObject"
      Resource  = "${aws_s3_bucket.public_status.arn}/*"
    }]
  })

  depends_on = [aws_s3_bucket_public_access_block.public_status]
}

resource "aws_s3_object" "public_status_index" {
  bucket       = aws_s3_bucket.public_status.id
  key          = "index.html"
  content_type = "text/html; charset=utf-8"
  content = templatefile("${path.module}/../public-status/index.html.tftpl", {
    api_url           = "/api"
    airflow_ui_url    = "http://${aws_instance.airflow.public_ip}:8080"
    producer_account  = local.account_id
    analytics_account = var.share_to_analytics_account_id
  })
}

resource "aws_cloudfront_distribution" "public_status" {
  enabled             = true
  is_ipv6_enabled     = true
  comment             = "Public genomics status dashboard"
  default_root_object = "index.html"

  origin {
    domain_name = aws_s3_bucket_website_configuration.public_status.website_endpoint
    origin_id   = "public-status-site"

    custom_origin_config {
      http_port              = 80
      https_port             = 443
      origin_protocol_policy = "http-only"
      origin_ssl_protocols   = ["TLSv1.2"]
    }
  }

  origin {
    domain_name = local.public_status_api_origin
    origin_id   = "public-status-api"

    custom_origin_config {
      http_port              = 80
      https_port             = 443
      origin_protocol_policy = "https-only"
      origin_ssl_protocols   = ["TLSv1.2"]
    }
  }

  default_cache_behavior {
    allowed_methods  = ["GET", "HEAD"]
    cached_methods   = ["GET", "HEAD"]
    target_origin_id = "public-status-site"

    forwarded_values {
      query_string = false

      cookies {
        forward = "none"
      }
    }

    viewer_protocol_policy = "redirect-to-https"
    min_ttl                = 0
    default_ttl            = 300
    max_ttl                = 3600
  }

  ordered_cache_behavior {
    path_pattern     = "/api"
    allowed_methods  = ["GET", "HEAD", "OPTIONS"]
    cached_methods   = ["GET", "HEAD"]
    target_origin_id = "public-status-api"

    forwarded_values {
      query_string = false

      headers = [
        "Origin",
        "Access-Control-Request-Headers",
        "Access-Control-Request-Method",
      ]

      cookies {
        forward = "none"
      }
    }

    viewer_protocol_policy = "redirect-to-https"
    min_ttl                = 0
    default_ttl            = 60
    max_ttl                = 300
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = true
  }
}

resource "aws_sns_topic" "operations" {
  name = "${var.project_name}-ops-alerts"
}

resource "aws_sns_topic_subscription" "operations_email" {
  topic_arn = aws_sns_topic.operations.arn
  protocol  = "email"
  endpoint  = var.alarm_email
}

resource "aws_cloudwatch_metric_alarm" "airflow_status_failed" {
  alarm_name          = "${var.project_name}-airflow-status-failed"
  alarm_description   = "Airflow EC2 instance has a failed status check."
  namespace           = "AWS/EC2"
  metric_name         = "StatusCheckFailed"
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 2
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.operations.arn]
  ok_actions          = [aws_sns_topic.operations.arn]
  dimensions = {
    InstanceId = aws_instance.airflow.id
  }
}

resource "aws_cloudwatch_metric_alarm" "airflow_cpu_high" {
  alarm_name          = "${var.project_name}-airflow-cpu-high"
  alarm_description   = "Airflow EC2 CPU is high for a sustained period."
  namespace           = "AWS/EC2"
  metric_name         = "CPUUtilization"
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 3
  threshold           = 80
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.operations.arn]
  ok_actions          = [aws_sns_topic.operations.arn]
  dimensions = {
    InstanceId = aws_instance.airflow.id
  }
}

resource "aws_cloudwatch_metric_alarm" "producer_glue_failed_tasks" {
  alarm_name          = "${var.project_name}-vcf-to-iceberg-failed-tasks"
  alarm_description   = "The producer Glue job reported failed tasks."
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
    JobName = aws_glue_job.vcf_to_iceberg.name
  }
}

# ---------------------------------------------------------------------------
# Stage 1 (Batch/Nextflow) compute env, queue, and job definition are reused
# from Project2 (project2-nextflow-variant-calling). Point that pipeline's S3
# output at s3://<lake_bucket>/results/ and attach batch_job as its job role.
# Left out here to keep this config focused on the lakehouse + LF surface area.
# ---------------------------------------------------------------------------
