# Project6 — Shared Genomics Analytics Account

A **shared analytics (consumer) account** that reads a governed genomic data
domain owned by another account via **Lake Formation cross-account sharing**.
The analytics account holds **no source data** — it receives an LF grant on
Project5's variant tables, resource-links them locally, and runs analytics
over them.

This is the **cross-account Lake Formation** pattern: the producer (Project5's
genomics-data account) decides exactly what the consumer can see; the consumer
never holds standing access to the source.

## Architecture

```
AWS Organization
│
├── Producer: genomics-data   (Project5 Account A)  ── LF grant ─┐  (RAM share)
│        Iceberg variant tables                                  │
├── Genomics pipeline compute (Project5 Account B)               │  (unchanged)
│        Nextflow/Batch                                          ▼
└── Consumer: analytics  (THIS project — account 542337759160)
        resource-links the variant tables, runs variant analytics + ML,
        Athena for governed queries. Holds no source data.
```

**Why it's a strong story:** the producer enforces table/column access through
Lake Formation, so the analytics account can never see more than Project5
chooses to share, and it reads only by assuming the producer's data-access
role — no standing cross-account access.

## How access works

1. **Project5 grants** SELECT to this account's Glue role via Lake Formation
   (the `share_to_analytics_account_id` add-on). The grant arrives as a **RAM
   share**.
2. This account **accepts the RAM share** (manual) and **resource-links** the
   producer database locally.
3. The **analytics job reads by assuming Project5's data-access role**, so it
   holds no standing access; it writes summary tables as local Iceberg.
4. **Athena** in this account queries the resource-linked variant tables for
   governed ad-hoc analysis.

## Two tiers: pipeline, then analysis/ML

PySpark shows up twice, in two *different* roles — worth being precise about,
since "PySpark" is an engine, not a job type:

```
Glue PySpark ─────────► summary Iceberg tables   TIER 1: PIPELINE (variant analytics)
   (jobs/variant_analytics.py)
        │
        ├── Athena SQL ──────────────────────────  ad-hoc governed queries
        │
        ▼
SageMaker Processing (PySpark) ─► feature matrix  TIER 2: ANALYSIS-prep (feature eng)
   (ml/feature_engineering.py)
        ▼
SageMaker Training (XGBoost) ───► model           TIER 2: ANALYSIS (the ML)
        ▼
SageMaker Model Registry                          batch/registry only — no idle endpoint
   (ml/pipeline.py wires the steps)
```

- **Tier 1 — PySpark on Glue** = the data pipeline (variant frequency + sample
  burden summaries over the shared tables).
- **Tier 2 — SageMaker** = feature engineering + training of an **ancestry
  classifier**: predict a sample's **superpopulation** (AFR/AMR/EAS/EUR/SAS)
  from its genotype profile — the classic population-structure task, using the
  labels the 1000 Genomes panel provides. The ML tier reads the local
  genotypes + samples tables that Tier 1 materialized, so it needs no
  cross-account access.

## Layout

```
terraform/
  main.tf          KMS, S3, LF admin + genomics resource link + grant,
                   Glue job role + Glue job, Athena, CloudTrail audit,
                   SageMaker execution role + Model Registry group
                   (targets a PRE-EXISTING analytics account via assume-role)
  variables.tf     Genomics producer account ID / DB name / data-access role ARN
  outputs.tf
  terraform.tfvars.example
jobs/
  variant_analytics.py         TIER 1 - Glue PySpark: assume producer, read shared variants, write summaries
ml/                            TIER 2 - SageMaker ancestry classifier
  feature_engineering.py       SageMaker Processing PySpark: genotype matrix + superpopulation label
  train.py                     SageMaker XGBoost training entry point (binary PASS/fail)
  pipeline.py                  SageMaker SDK: Processing -> Training -> RegisterModel
```

## One-time prerequisites (the account already exists)

You provisioned the analytics account separately, so do this once before the
deploy order below:

1. **Invite it into the Org.** From the management account:
   ```bash
   aws organizations invite-account-to-organization --target Id=<ANALYTICS_ACCT_ID>,Type=ACCOUNT
   ```
   Then, signed into the analytics account, accept the handshake
   (`aws organizations accept-handshake --handshake-id <id>`).
2. **Match Project5's region** — the analytics account must be in the **same
   region** as Project5's genomics-data account for cross-account Lake Formation
   (and SageMaker) to read the shared tables.

## Deploy order

This project depends on Project5's producer-side add-on. Order:

1. **Project5 add-on** — apply Project5 with `share_to_analytics_account_id`
   set to this account's ID (grants genomics → analytics). See
   `project5.../terraform`.
2. **This project** — fill `terraform.tfvars` from Project5's
   `terraform output` (account ID, database name, data-access role ARN), then
   apply it with analytics-account credentials, for example:
   ```bash
   AWS_PROFILE=analytics terraform -chdir=terraform init
   AWS_PROFILE=analytics terraform -chdir=terraform apply
   ```
3. **Accept the RAM share** in this account (RAM → *Shared with me*), then
   confirm the resource link resolves in Lake Formation.
4. **Run the variant-analytics Glue job** (materializes the local tables), then
   the ML pipeline:
   ```bash
   python ml/pipeline.py \
     --role   $(terraform -chdir=terraform output -raw sagemaker_role_arn) \
     --bucket <analytics_bucket_name> \
     --group  $(terraform -chdir=terraform output -raw model_package_group) \
     --local-analytics-db $(terraform -chdir=terraform output -raw local_analytics_database) \
     --run
   ```
   Upserts the Processing→Training→Register pipeline and starts one run; no
   endpoint is deployed, the model lands in the registry as
   *PendingManualApproval*.

> Chicken-and-egg note: Project5's data-access role must trust *this* account's
> `...-glue-job-role`, but that role is created here. The references cross
> Terraform states (by account ID / ARN string), so there's no Terraform
> cycle — apply Project5 with this account's ID + the role name, then apply
> here. If you prefer, apply this project once to mint the role ARN, wire it
> into Project5, then re-apply.

## Gotchas

- **Same region as Project5.** Cross-account LF sharing is same-region only.
- **Same-Org sharing is smoother** — LF can grant to the Org/OU and RAM shares
  to Org members can auto-accept; still verify the accept step.
- **Run Tier 1 before the ML pipeline.** `variant_analytics.py` materializes
  tables in the local analytics Glue database (default `analytics`), including
  `genotypes` and `samples`, which `feature_engineering.py` reads.
- **Feature width is capped** (`--max_variants`, default 2000) so the pivot to a
  sample × variant matrix stays manageable; raise it for more signal.

## Cost

Consumer-side costs are usage-based: Glue join runs (~$0.05–0.15 each), Athena
scans (cents), tiny S3/KMS (~$1/mo key). CloudTrail's first trail is free.

**SageMaker tier** is pay-per-job and **~$0 when idle** (no endpoint):
- Processing (PySpark, 2× ml.m5.xlarge, ~15 min) ≈ $0.10–0.20/run
- Training (XGBoost, 1× ml.m5.large, short) ≈ $0.03–0.10/run
- Model Registry: free.

Two things to keep it cheap: **don't deploy an endpoint** (batch/registry only,
as configured), and if you open a **Studio notebook, stop it** — a running
`ml.t3.medium` kernel bills ~$0.05/hr while up. Small first-2-months free-tier
allowances (Studio notebook / training hours) usually cover a demo. The account
adds no fixed cost beyond its KMS key — see each project's cost doc.
