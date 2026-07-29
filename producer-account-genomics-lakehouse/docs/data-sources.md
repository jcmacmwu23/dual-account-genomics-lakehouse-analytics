# Project5 — Data Sources (demo)

Path A: ingest **pre-called 1000 Genomes** variants (no variant calling). Small,
free, real, and rich enough to drive Project6's cohort analytics and the
ancestry ML.

## Source: 1000 Genomes Project (AWS Registry of Open Data)

Public bucket `s3://1000genomes` (region **us-east-1**, no credentials — use
`--no-sign-request`). Phase 3 release:

| File | S3 key | ~Size | Use |
|---|---|---|---|
| chr20 genotypes VCF | `release/20130502/ALL.chr20.phase3_shapeit2_mvncall_integrated_v5b.20130502.genotypes.vcf.gz` | ~300 MB | variants + per-sample genotypes |
| chr20 index | same key + `.tbi` | small | region subsetting |
| Sample panel | `release/20130502/integrated_call_samples_v3.20130502.ALL.panel` | ~30 KB | sample → population → **superpopulation** (EUR/EAS/AFR/AMR/SAS) |

**Subset to keep it tiny.** The full chr20 VCF has 2,504 samples; grab a small
region (e.g. `20:1-10,000,000`) so the demo stays Free-Tier-sized. The fetch
script (`scripts/fetch_1000g.sh`) does this with `bcftools` if available.

## What lands where

```
s3://<lake_bucket>/results/vcf/chr20.subset.vcf   # pre-called variants (Stage-1 output stand-in)
s3://<lake_bucket>/raw/panel/samples.panel        # sample -> superpopulation labels
```

Then run the Glue `vcf_to_iceberg` job to catalog the VCF into the governed
Iceberg `variants` database, which is what gets shared to Project6.

## How the data drives each downstream piece

- **Project6 cohort analytics** — per-variant allele frequency and per-sample
  variant burden come straight from the multi-sample genotypes.
- **Ancestry ML (the swapped target)** — build a sample × variant genotype
  matrix (0/1/2 alt-allele dosage), label each sample with its **superpopulation**
  from the panel file, and train a classifier to predict ancestry from genotype.
  Classic population-genetics task; the labels are handed to you in the panel.

## Notes

- **Cross-region transfer:** source is us-east-1, your lake is us-east-2. For a
  chr20 subset this is a few MB — negligible. (Run the fetch from anywhere.)
- **Multi-sample schema:** these VCFs carry `FORMAT` + one column per sample, so
  the transforms must parse genotypes (see the "transforms to update" note in
  the project README / summary), not just the 8 mandatory columns.
- **GIAB alternative:** if you later want the full FASTQ→VCF pipeline (Path B),
  `s3://giab` has NA12878/HG001 reads + truth VCFs.
