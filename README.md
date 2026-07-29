# Dual-Account Genomics Lakehouse and Analytics

This repository consolidates the finalized code for a two-account AWS genomics platform:

- `producer-account-genomics-lakehouse`
  - cross-account genomics lakehouse
  - Airflow orchestration
  - Glue ingest to Iceberg
  - public operations status page
- `analytics-account-shared-analytics`
  - shared analytics account
  - cross-account Glue analytics jobs
  - downstream ML assets
  - analytics-side Terraform and bootstrap code

## Layout

```text
dual-account-genomics-lakehouse-analytics/
  producer-account-genomics-lakehouse/
  analytics-account-shared-analytics/
```

## Notes

- This repo was assembled from the active refactor copies used during deployment and debugging.
- Local Terraform state, provider cache files, and other machine-specific artifacts were intentionally excluded.
- Airflow, Glue, Lake Formation, S3, KMS, CloudWatch, SNS, and the public status page changes are reflected in these checked-in sources.
