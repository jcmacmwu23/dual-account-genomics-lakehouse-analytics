# Project5 — Genomics Lakehouse + Cross-Account Sharing

A single-account genomics lakehouse that a Nextflow pipeline feeds and that is
**shared cross-account, via Lake Formation, to the Project6 analytics account**.
A Nextflow pipeline calls variants, a PySpark job writes governed **Apache
Iceberg** tables, **Lake Formation** governs them, and Athena proves it. The
whole thing is orchestrated by **Airflow**.

Deploys into the shared account alongside projects 1–4. The one cross-account
boundary is the LF share to Project6 (`542337759160`).

## Architecture

```
Shared account (with projects 1-4)               │ cross-account
                                                  │ Lake Formation
  S3: raw / curated / results zones (KMS)         │   grant
  Glue Catalog + Lake Formation ── register ──►   │──────────────►  Project6
    Iceberg variant tables (ACID, time-travel)    │   (RAM share)   analytics
  Athena workgroup (query Iceberg)                │                 account
  Data-access role  ◄── assumed by project6 ──────┘                 542337759160
                                                   (reads variants)
  Airflow on t3.small EC2 (orchestrates the whole flow; stop when idle)
  Glue 4.0 PySpark  vcf_to_iceberg  (1000G VCF ─► Iceberg tables, in-account)
```

**End-to-end flow (Path A):** the Airflow DAG orchestrates all three stages
across both accounts —
1. Glue `vcf_to_iceberg` (this account) builds the variant/genotype/sample
   Iceberg tables,
2. it assumes the Project6 orchestrator role and runs Project6's
   `variant_analytics` Glue job,
3. then starts Project6's SageMaker ancestry pipeline.

Project6 reads the shared tables through the Lake Formation grant. Athena here
queries the same tables. (Path B — full Batch/Nextflow FASTQ→VCF — plugs in as
an extra first stage; the DAG's ingest step becomes Stage 2.)

## Layout

```
terraform/         Single main.tf (one account) + variables/outputs
  main.tf          KMS, S3, Glue, Lake Formation (+ optional cross-account grant),
                   IAM roles, Athena, Airflow EC2
  variables.tf
  outputs.tf
  terraform.tfvars.example
jobs/
  vcf_to_iceberg.py    Stage 2 Glue PySpark: VCF → Iceberg, in-account
dags/
  genomics_pipeline.py Airflow DAG: Stage 1 (Batch) → Stage 2 (Glue)
```

## Data

Demo data is pre-called **1000 Genomes** chr20 variants (Path A). Fetch + stage
them with:

```bash
LAKE_BUCKET=genomics-xacct-lake-<suffix> ./scripts/fetch_1000g.sh
```

This lands a chr20 subset at `results/vcf/` and the sample panel (with
superpopulation labels) at `raw/panel/`. Then the Glue `vcf_to_iceberg` job
builds the `variants`, `genotypes`, and `samples` Iceberg tables. Details:
[docs/data-sources.md](docs/data-sources.md).

## Deploy

Apply with your **shared-account** credentials (same account as projects 1–4).
Single account — no Organization, no member accounts.

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars   # bucket names + lf_admin_principal_arns
terraform init
terraform apply
```

Set `share_to_analytics_account_id = "542337759160"` in tfvars to enable the
Project6 grant. Then, the manual step Terraform can't do:

1. **Accept the Lake Formation / RAM share in Project6.** The cross-account
   grant is delivered as a Resource Access Manager invitation to the analytics
   account. In Project6 → RAM → *Shared with me* → accept it, then create a
   resource link to `genomics_xacct_variants` (Project6's Terraform does this).

## Airflow orchestration (cross-account)

The DAG (`dags/genomics_pipeline.py`) runs the whole Path A flow end to end,
spanning both accounts:

```
ingest_vcf_to_iceberg            Glue vcf_to_iceberg      (this account)
        ▼
cross_account_variant_analytics  Glue variant_analytics   (Project6, assumed role)
        ▼
cross_account_ancestry_training  SageMaker pipeline        (Project6, assumed role)
```

**Two roles make the cross-account hop (standard assume-role pair):**

| Role | Account | Purpose |
|---|---|---|
| `genomics-xacct-airflow-ec2` | this account | Airflow's instance role. Runs the local Glue job; allowed to `sts:AssumeRole` into Project6. |
| `biolake-analytics-airflow-orchestrator` | Project6 | The role Airflow assumes inside Project6. Grants `glue:StartJobRun` + `sagemaker:StartPipelineExecution`. |

Airflow holds **no standing access** in Project6 — it borrows that role only for
the duration of the assumed session, scoped to "start that Glue job / pipeline."

The DAG needs the Airflow instance to know the Project6 orchestrator role + job
names — set these in the instance environment / Airflow Variables:

```bash
AWS_REGION=us-east-2
PROJ5_GLUE_JOB=genomics-xacct-vcf-to-iceberg
ANALYTICS_ORCHESTRATOR_ROLE_ARN=$(terraform -chdir=../project6.../terraform output -raw airflow_orchestrator_role_arn)
PROJ6_GLUE_JOB=biolake-analytics-variant-analytics
SAGEMAKER_PIPELINE=ancestry-classifier
```

The Airflow instance role is granted `sts:AssumeRole` on that orchestrator role
automatically when `share_to_analytics_account_id` is set. Project6 must be
applied with `enable_cross_account_orchestration = true`.

## Public URLs

Current public surfaces after deployment:

- Airflow UI: `http://3.133.138.232:8080`
- Public status dashboard (CloudFront): `terraform output -raw public_status_page_url`

The CloudFront dashboard mirrors selected CloudWatch metrics from both accounts
through a small public status page. The direct AWS CloudWatch dashboards remain
AWS-authenticated/private.

## Gotchas

- **`lf_admin_principal_arns` must include your deploy identity.** The IAM
  user/role you run `terraform apply` as must be a Lake Formation admin, or the
  first LF grant fails with AccessDenied. Set it in tfvars.
- **Same region as Project6.** Cross-account LF sharing is same-region only
  (both default `us-east-2`).
- **KMS costs ~$1/key/month** — the main unavoidable charge.
- **Stop the Airflow EC2 when idle.** Standalone Airflow keeps DAG state in a
  local metadata DB on the box, so stop/start is safe and ~$0 when stopped.

## Cost posture (Free-Tier-sized)

KMS (~$1/mo) + tiny S3/Glue/Athena scans + EC2 only when running ≈ a few
dollars/month if you stop the Airflow instance and tear down Batch compute
environments between runs. Keep the data tiny (a chr20 subset) and run Batch on
Spot. Full breakdown: [docs/cost-analysis.md](docs/cost-analysis.md).

## What this demonstrates

- A modern lakehouse: PySpark on Glue writing ACID Iceberg tables with schema
  evolution and time-travel, governed by Lake Formation.
- **Cross-account Lake Formation sharing** to a separate analytics account
  (Project6) — the producer decides what the consumer sees; the consumer holds
  no standing access (it assumes a scoped data-access role).
- Airflow orchestration across a scientific pipeline (Nextflow) and an
  analytics-engineering stage (PySpark) — showing where one ends and the other
  begins.

Stage 1 (Batch/Nextflow) is reused from **project2-nextflow-variant-calling**;
point that pipeline's S3 output at `s3://<lake_bucket>/results/vcf/` and attach
the `genomics-xacct-batch-job-role` as its job role.
