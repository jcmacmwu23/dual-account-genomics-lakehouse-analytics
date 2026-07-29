"""
Variant analytics - PySpark on AWS Glue 4.0.

Runs in the ANALYTICS account. Reads project5's shared genomics tables
(variants, genotypes, samples) - governed cross-account via Lake Formation and
read by assuming project5's data-access role - writes cohort summaries, and
materializes the genotypes + samples locally so the SageMaker ancestry model
needs no cross-account access.

  outputs (local Iceberg):
    variant_frequency  per-variant allele frequency
    sample_burden      per-sample alt-allele totals
    genotypes          local copy (for the ML tier)
    samples            local copy (superpopulation labels, for the ML tier)

Glue job arguments:
  --genomics_role / --genomics_db / --genomics_producer_account / --analytics_bucket
"""

import sys

import boto3
from awsglue.context import GlueContext
from awsglue.job import Job
from awsglue.utils import getResolvedOptions
from pyspark.context import SparkContext
from pyspark.sql import functions as F

ARGS = getResolvedOptions(
    sys.argv,
    [
        "JOB_NAME",
        "genomics_role",
        "genomics_db",
        "genomics_warehouse",
        "genomics_producer_account",
        "analytics_bucket",
        "local_analytics_db",
    ],
)


def assume(role_arn: str, session: str) -> dict:
    return boto3.client("sts").assume_role(RoleArn=role_arn, RoleSessionName=session)["Credentials"]


def main() -> None:
    sc = SparkContext()
    glue = GlueContext(sc)
    spark = glue.spark_session

    creds = assume(ARGS["genomics_role"], "variant-analytics")

    # Source catalog: project5's Glue/Iceberg, scoped to the assumed-role creds.
    p = "spark.sql.catalog.genomics"
    spark.conf.set(p, "org.apache.iceberg.spark.SparkCatalog")
    spark.conf.set(f"{p}.catalog-impl", "org.apache.iceberg.aws.glue.GlueCatalog")
    spark.conf.set(f"{p}.io-impl", "org.apache.iceberg.aws.s3.S3FileIO")
    spark.conf.set(f"{p}.glue.id", ARGS["genomics_producer_account"])
    spark.conf.set(f"{p}.warehouse", ARGS["genomics_warehouse"])
    spark.conf.set(f"{p}.client.credentials-provider",
                   "software.amazon.awssdk.auth.credentials.StaticCredentialsProvider")
    spark.conf.set(f"{p}.client.credentials-provider.access-key-id", creds["AccessKeyId"])
    spark.conf.set(f"{p}.client.credentials-provider.secret-access-key", creds["SecretAccessKey"])
    spark.conf.set(f"{p}.client.credentials-provider.session-token", creds["SessionToken"])

    db = ARGS["genomics_db"]
    variants = spark.table(f"genomics.{db}.variants")
    genotypes = spark.table(f"genomics.{db}.genotypes").cache()
    samples = spark.table(f"genomics.{db}.samples")

    # --- cohort summaries -------------------------------------------------
    variant_frequency = variants.select("chrom", "pos", "ref", "alt", "af").orderBy(F.desc("af"))
    sample_burden = genotypes.groupBy("sample_id").agg(
        F.sum("dosage").alias("total_alt_alleles"),
        F.count(F.when(F.col("dosage") > 0, True)).alias("n_variant_sites"),
    )

    # --- local lakehouse (Iceberg) ---------------------------------------
    warehouse = f"s3://{ARGS['analytics_bucket']}/analytics/"
    lp = "spark.sql.catalog.local"
    spark.conf.set(lp, "org.apache.iceberg.spark.SparkCatalog")
    spark.conf.set(f"{lp}.catalog-impl", "org.apache.iceberg.aws.glue.GlueCatalog")
    spark.conf.set(f"{lp}.io-impl", "org.apache.iceberg.aws.s3.S3FileIO")
    spark.conf.set(f"{lp}.warehouse", warehouse)

    local_db = ARGS["local_analytics_db"]

    def write(df, name):
        df.writeTo(f"local.{local_db}.{name}") \
            .using("iceberg").tableProperty("format-version", "2").createOrReplace()

    write(variant_frequency, "variant_frequency")
    write(sample_burden, "sample_burden")
    write(genotypes, "genotypes")   # materialized for the ML tier
    write(samples, "samples")       # superpopulation labels for the ML tier

    genotypes.unpersist()
    print("materialized analytics summaries and local ML tables")

    job = Job(glue)
    job.init(ARGS["JOB_NAME"], ARGS)
    job.commit()


if __name__ == "__main__":
    main()
