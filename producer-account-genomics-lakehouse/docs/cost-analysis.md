# Project5 — Cost Analysis

Region: **us-east-2**. Prices are on-demand list as of mid-2026 and rounded;
treat them as planning estimates, not a bill. The whole project is sized to sit
in the low-single-digit dollars/month if you follow the idle discipline below.

## TL;DR

| Scenario | Est. monthly cost | What it means |
|---|---|---|
| **Idle** (provisioned, nothing running, Airflow EC2 **stopped**) | **~$2–3** | KMS key + a little EBS/S3. This is your resting cost. |
| **Active demo month** (~a dozen pipeline runs, Airflow up ~20 hrs) | **~$5–7** | Add short EC2 uptime, a few Glue + Batch runs, trivial Athena scans. |
| **Careless** (Airflow EC2 left on 24/7, Config recording) | **~$18–25** | The t3.small running all month is the whole difference. |

**The single biggest cost lever is the Airflow EC2 runtime.** Stop the instance
when you are not demoing and this project rounds to "a KMS key and pocket change."

## Line-by-line

### Always-on (resting cost)

| Service | Basis | Est. / mo | Notes |
|---|---|---|---|
| **KMS** — lakehouse CMK | $1.00 per key + $0.03 / 10k requests | **~$1.00** | The one unavoidable charge. Requests are negligible at demo scale. |
| **EBS** — Airflow root volume | 8 GB gp3 @ ~$0.08/GB-mo | **~$0.64** | Billed even while the EC2 instance is *stopped* (volume persists). |
| **S3** — lakehouse + scripts + Athena results | $0.023/GB-mo Standard | **~$0.05–0.30** | With a chr20-subset dataset you're storing well under a few GB. |
| **CloudTrail** | 1st management-event trail free | **$0.00** | We only log management events. Data events would cost — we don't enable them. |
| Lake Formation / RAM / IAM | — | **$0.00** | All free. The governance + cross-account-sharing layer costs nothing. |
| **AWS Config** (optional) | $0.003 per config item | **~$1–3** | Only if you enable recording. Off by default in this scaffold — turn on for the demo, off after. |

**Resting subtotal: ~$2–3/mo** (or ~$1.70 if you skip Config).

### Per-run / usage-based (only when the pipeline runs)

| Service | Basis | Est. / run | Notes |
|---|---|---|---|
| **AWS Batch on Fargate Spot** (Stage 1, Nextflow) | ~$0.012/vCPU-hr + ~$0.0013/GB-hr (Spot, ~70% off) | **~$0.10–0.50** | Short germline call on a tiny reference. Spot keeps it cheap; tear down the compute env between runs. |
| **AWS Glue 4.0** (Stage 2, PySpark) | $0.44 per DPU-hour, 1-min minimum | **~$0.05–0.15** | 2× G.1X workers + driver for ~5–10 min. Glue 4.0 bills per-second after the 1-min floor. |
| **Athena** (query Iceberg) | $5 per TB scanned, 10 MB min/query | **~$0.00** | MB-scale scans on partitioned Iceberg → fractions of a cent per query. |
| **EC2 t3.small** (Airflow) | ~$0.0208/hr on-demand | **~$0.02/hr** | ~$0.42 for a 20-hr demo month; **~$15/mo if left on 24/7**. |
| **Cross-account data transfer** | S3 ↔ Glue/Batch, same region | **$0.00** | Intra-region transfer to compute is free. Cross-*account* in the same region doesn't add transfer cost. |

A full active demo month (~12 runs + ~20 hrs of Airflow) lands around **$5–7 all-in**.

## Cost-control checklist

- [ ] **Stop the Airflow EC2** whenever you're not demoing — the largest avoidable cost. (Standalone Airflow keeps DAG state on-box, so stop/start is safe.)
- [ ] **Tear down the Batch compute environment** between runs so no Fargate capacity lingers.
- [ ] Keep data tiny — a **chr20 subset**, not whole genomes.
- [ ] Run Batch on **Fargate Spot**, not on-demand.
- [ ] Turn **AWS Config off** after capturing screenshots if you enabled it.
- [ ] **`terraform destroy` when done** — single account, so nothing lingers;
      the KMS key enters its 7-day deletion window and stops billing after that.

## Why not MWAA?

Amazon MWAA has **no free tier and no scale-to-zero** — the smallest `mw1.small`
environment runs **~$0.49/hr ≈ $350+/mo just to exist**. Choosing self-managed
Airflow on a stoppable t3.small is the difference between a ~$5/mo portfolio
project and a ~$350/mo one. If you ever want the MWAA line on your resume, spin
one up for a day to capture screenshots (~$12) and destroy it.

## The cross-account share is free architecture

Sharing the variant tables to the Project6 analytics account adds **~$0 of
recurring cost** — Lake Formation, RAM, and cross-account IAM are all free. You
pay for the same KMS/S3/EC2/Glue/Batch either way. The cross-account governance
story is, in dollar terms, essentially free.
