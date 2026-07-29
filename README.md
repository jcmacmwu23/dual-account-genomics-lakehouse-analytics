# Dual-Account Genomics Lakehouse and Analytics

This repository packages a complete two-account AWS genomics platform:

- a **producer account** that ingests genomics data into governed Apache Iceberg tables
- an **analytics account** that consumes the shared data through Lake Formation and runs downstream analytics and ML
- an **operations layer** with Airflow orchestration, CloudWatch monitoring, alarms, and a public status page

## Public Operations Dashboard

- Public status page: [https://d3nagsrar4iv9x.cloudfront.net](https://d3nagsrar4iv9x.cloudfront.net)

This public mirror surfaces selected CloudWatch-backed operational signals for the producer and analytics environments. It is the easiest place to check whether the demo platform looks healthy without signing into AWS first. The Airflow UI is linked from that page, but Airflow itself still requires login.

The dashboard currently highlights:

- producer Glue latest run status
- analytics Glue latest run status
- selected Airflow health signals
- selected producer and analytics operational metrics mirrored from CloudWatch

## End-to-End Overview

The platform is split across two AWS accounts:

1. **Producer account**
   - stores raw, curated, and results data in S3
   - runs the Glue ingest job that converts VCF data into governed Iceberg tables
   - manages the Glue Catalog, Lake Formation permissions, Athena access, and Airflow orchestration
   - shares the genomics data domain to the analytics account through Lake Formation and RAM
2. **Analytics account**
   - accepts the producer's Lake Formation share and creates local resource links
   - runs cross-account analytics jobs against the shared genomics tables
   - materializes analytics-side summary tables
   - hosts downstream SageMaker assets for feature engineering, training, and model registration

## Architecture

```text
Producer account
  S3 raw / curated / results zones
  Glue Catalog + Lake Formation
  Iceberg variant tables
  Athena
  Airflow
  Glue ingest job
        |
        | Lake Formation share + RAM
        v
Analytics account
  Resource-linked genomics tables
  Glue analytics job
  Athena
  SageMaker processing + training + model registry
```

## Pipeline Flow

The intended demo flow is:

1. sample 1000 Genomes VCF data is staged into the producer account
2. the producer Glue job transforms the VCF into Iceberg tables such as `variants`, `genotypes`, and `samples`
3. Airflow orchestrates the producer-side ingest and the analytics-side follow-on steps
4. the analytics Glue job reads the shared genomics tables through the approved cross-account access pattern
5. analytics outputs feed downstream ML assets in SageMaker

## Repository Layout

```text
dual-account-genomics-lakehouse-analytics/
  producer-account-genomics-lakehouse/
    dags/
    docs/
    jobs/
    scripts/
    terraform/
  analytics-account-shared-analytics/
    jobs/
    ml/
    terraform/
```

## Subfolder Overview

### `producer-account-genomics-lakehouse`

This folder contains the producer-side lakehouse implementation. It covers:

- S3, KMS, Glue, Lake Formation, Athena, IAM, and Airflow infrastructure
- the `vcf_to_iceberg` Glue PySpark job for VCF-to-Iceberg ingestion
- the `genomics_pipeline` Airflow DAG for orchestrating ingest and cross-account follow-on work
- deployment docs, cost notes, and sample-data helpers

This account is the data owner. It decides what the analytics account can read and exposes only the governed share required for the demo.

### `analytics-account-shared-analytics`

This folder contains the consumer-side analytics environment. It covers:

- Terraform for analytics-account S3, KMS, Glue, Athena, CloudTrail, and SageMaker assets
- the `variant_analytics.py` Glue job that reads producer-owned shared tables and writes local analytics outputs
- the `ml/` pipeline code for feature engineering, training, and model registration
- the account-side setup for resource links and governed analytics access

This account does not own the source genomics domain. It consumes only the producer-approved shared data and keeps analytics outputs local.

## Deployment Order

For a clean setup, deploy in this order:

1. deploy the **producer account** infrastructure
2. enable the **Lake Formation share** to the analytics account
3. deploy the **analytics account** infrastructure
4. accept or confirm the RAM share and resource-link setup in the analytics account
5. stage sample data and run the pipeline through Airflow

## Operational Monitoring

The deployed project includes:

- CloudWatch-backed operational metrics
- SNS alerting
- a public CloudFront-hosted status page
- Airflow UI access for DAG and task monitoring

Primary public operations link:

- [Genomics Lakehouse Status Dashboard](https://d3nagsrar4iv9x.cloudfront.net)

The public status page is intended as the lightweight external view, while the full AWS consoles remain private and authenticated.

## Notes

- This repo was assembled from the active refactor copies used during deployment and debugging.
- Local Terraform state, provider cache files, large sample artifacts, and other machine-specific files were intentionally excluded.
- The checked-in code reflects the latest refactor and deployment fixes across Airflow, Glue, Lake Formation, CloudWatch, SNS, and the public status page.
