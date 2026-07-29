"""
Feature engineering - PySpark, runs inside a SageMaker Processing job.

Builds the training matrix for an ANCESTRY classifier: predict a sample's
superpopulation (AFR/AMR/EAS/EUR/SAS) from its genotype profile - the classic
population-structure task, using the labels the 1000 Genomes panel hands you.

Reads the LOCAL tables that Tier 1 (jobs/variant_analytics.py) materialized, so
this job needs no cross-account access.

  input:  local.<analytics_db>.genotypes (variant_id, sample_id, dosage)
          local.<analytics_db>.samples   (sample_id, superpopulation)
  output: feature matrix CSV         (label in col 0, no header)

The label column is the integer-encoded superpopulation; the mapping is written
alongside as label_mapping.csv for inference/interpretation.
"""

import argparse

from pyspark.sql import SparkSession
from pyspark.sql import functions as F

# Fixed label encoding so training and inference agree.
SUPERPOPS = ["AFR", "AMR", "EAS", "EUR", "SAS"]


def build_spark(analytics_bucket: str) -> SparkSession:
    return (
        SparkSession.builder.appName("ancestry-fe")
        .config("spark.sql.catalog.local", "org.apache.iceberg.spark.SparkCatalog")
        .config("spark.sql.catalog.local.catalog-impl", "org.apache.iceberg.aws.glue.GlueCatalog")
        .config("spark.sql.catalog.local.io-impl", "org.apache.iceberg.aws.s3.S3FileIO")
        .config("spark.sql.catalog.local.warehouse", f"s3://{analytics_bucket}/analytics/")
        .getOrCreate()
    )


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--analytics_bucket", required=True)
    ap.add_argument("--local_analytics_db", default="analytics")
    ap.add_argument("--max_variants", type=int, default=2000,
                    help="Cap on variants used as features (keeps the pivot wide-but-manageable).")
    ap.add_argument("--output_path", default="/opt/ml/processing/output")
    args = ap.parse_args()

    spark = build_spark(args.analytics_bucket)
    genotypes = spark.table(f"local.{args.local_analytics_db}.genotypes")
    samples = spark.table(f"local.{args.local_analytics_db}.samples")

    # Pick a bounded, deterministic set of variants to use as features.
    top_variants = (
        genotypes.groupBy("variant_id").count()
        .orderBy(F.desc("count"), F.asc("variant_id"))
        .limit(args.max_variants)
    )
    gt = genotypes.join(F.broadcast(top_variants.select("variant_id")), "variant_id")

    # sample x variant dosage matrix (missing dosage -> 0).
    matrix = gt.groupBy("sample_id").pivot("variant_id").agg(F.first("dosage")).na.fill(0)

    # Attach + encode the superpopulation label.
    label_map = F.create_map([x for sp in SUPERPOPS for x in (F.lit(sp), F.lit(SUPERPOPS.index(sp)))])
    labeled = (
        matrix.join(samples.select("sample_id", "superpopulation"), "sample_id")
        .withColumn("label", label_map[F.col("superpopulation")])
        .na.drop(subset=["label"])
    )

    feature_cols = [c for c in matrix.columns if c != "sample_id"]
    (
        labeled.select(["label"] + feature_cols)
        .coalesce(1)
        .write.mode("overwrite").option("header", "false")
        .csv(f"{args.output_path}/features")
    )

    # Persist the label mapping next to the features.
    mapping = spark.createDataFrame(
        [(SUPERPOPS.index(sp), sp) for sp in SUPERPOPS], ["label", "superpopulation"]
    )
    mapping.coalesce(1).write.mode("overwrite").option("header", "true") \
        .csv(f"{args.output_path}/label_mapping")

    print(f"Wrote {labeled.count()} samples x {len(feature_cols)} variant features "
          f"for ancestry classification ({len(SUPERPOPS)} classes)")


if __name__ == "__main__":
    main()
