#!/usr/bin/env bash
#
# Fetch a small chr20 subset of the 1000 Genomes Project (pre-called variants)
# plus the sample panel, and stage them in the lakehouse for Project5.
#
# Source: s3://1000genomes (AWS Registry of Open Data, us-east-1, public).
# See docs/data-sources.md.
#
# Usage:
#   LAKE_BUCKET=genomics-xacct-lake-<suffix> ./scripts/fetch_1000g.sh
#
# Optional env:
#   REGION   genomic region to subset (default 20:1-10000000)
#   WORKDIR  local scratch dir (default ./.data)
#
# Requires: awscli. bcftools + tabix are used to subset if present; otherwise
# the full chr20 VCF is uploaded (larger, but still works).

set -euo pipefail

: "${LAKE_BUCKET:?set LAKE_BUCKET to your Project5 lake bucket name}"
REGION="${REGION:-20:1-10000000}"
WORKDIR="${WORKDIR:-./.data}"

SRC="s3://1000genomes/release/20130502"
VCF="ALL.chr20.phase3_shapeit2_mvncall_integrated_v5a.20130502.genotypes.vcf.gz"
PANEL="integrated_call_samples_v3.20130502.ALL.panel"

mkdir -p "$WORKDIR"
cd "$WORKDIR"

echo ">> Downloading sample panel (superpopulation labels)"
aws s3 cp --no-sign-request "$SRC/$PANEL" samples.panel

echo ">> Downloading chr20 VCF + index (public, no-sign-request)"
aws s3 cp --no-sign-request "$SRC/$VCF" "$VCF"
aws s3 cp --no-sign-request "$SRC/$VCF.tbi" "$VCF.tbi"

if command -v bcftools >/dev/null 2>&1; then
  echo ">> Subsetting region $REGION with bcftools"
  bcftools view -r "$REGION" "$VCF" -Ov -o chr20.subset.vcf
  OUT="chr20.subset.vcf"
else
  echo ">> bcftools not found - uploading full chr20 VCF (larger)"
  OUT="$VCF"
fi

echo ">> Uploading to lakehouse"
aws s3 cp "$OUT"      "s3://$LAKE_BUCKET/results/vcf/$OUT"
aws s3 cp samples.panel "s3://$LAKE_BUCKET/raw/panel/samples.panel"

echo ">> Done."
echo "   variants: s3://$LAKE_BUCKET/results/vcf/$OUT"
echo "   panel:    s3://$LAKE_BUCKET/raw/panel/samples.panel"
echo "   Next: run the Glue vcf_to_iceberg job, then Project6."
