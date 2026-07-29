"""
Stage 2 - PySpark on AWS Glue 4.0.

Ingests the pre-called 1000 Genomes chr20 VCF (multi-sample) plus the sample
panel into three governed Iceberg tables. Runs in-account; the resulting tables
are what get shared cross-account to project6 via Lake Formation.

  variants   - one row per site  (chrom, pos, ref, alt, qual, filter, af, is_pass)
  genotypes  - long format        (variant_id, sample_id, dosage 0/1/2)
                filtered to common biallelic SNPs to keep it demo-sized
  samples    - the panel          (sample_id, population, superpopulation)

Run as a Glue job with:
  --datalake-formats iceberg
  --lake_bucket    <lake bucket name>
  --glue_database  <governed Iceberg database>

Inputs (staged by scripts/fetch_1000g.sh):
  s3://<lake_bucket>/results/vcf/    multi-sample VCF(s)
  s3://<lake_bucket>/raw/panel/      the 1000G sample panel (TSV)
"""

import sys

from awsglue.context import GlueContext
from awsglue.job import Job
from awsglue.utils import getResolvedOptions
from pyspark.context import SparkContext
from pyspark.sql import functions as F

ARGS = getResolvedOptions(sys.argv, ["JOB_NAME", "lake_bucket", "glue_database"])

MIN_AF = 0.05  # keep common variants for the genotype matrix / ancestry model
DEFAULT_MAX_SAMPLES = 250


def optional_arg(name: str, default: str) -> str:
    """Read an optional Glue-style --arg value from sys.argv."""
    flag = f"--{name}"
    if flag in sys.argv:
        idx = sys.argv.index(flag)
        if idx + 1 < len(sys.argv):
            return sys.argv[idx + 1]
    return default


def dosage(gt_col):
    """VCF GT ('0|0', '0/1', '1|1', '.') -> alt-allele dosage 0/1/2 (null if missing)."""
    alleles = F.split(F.regexp_replace(gt_col, r"\|", "/"), "/")

    def count(a):
        return F.when(a == ".", None).when(a == "0", F.lit(0)).otherwise(F.lit(1))

    return count(alleles.getItem(0)) + count(alleles.getItem(1))


def iceberg_table(db: str, table: str) -> str:
    """Quote the Glue database name because it contains a hyphen."""
    return f"glue_catalog.`{db}`.`{table}`"


def main() -> None:
    sc = SparkContext()
    glue = GlueContext(sc)
    spark = glue.spark_session
    db = ARGS["glue_database"]
    max_samples = int(optional_arg("max_samples", str(DEFAULT_MAX_SAMPLES)))

    warehouse = f"s3://{ARGS['lake_bucket']}/results/"
    spark.conf.set("spark.sql.catalog.glue_catalog", "org.apache.iceberg.spark.SparkCatalog")
    spark.conf.set("spark.sql.catalog.glue_catalog.warehouse", warehouse)
    spark.conf.set("spark.sql.catalog.glue_catalog.catalog-impl", "org.apache.iceberg.aws.glue.GlueCatalog")
    spark.conf.set("spark.sql.catalog.glue_catalog.io-impl", "org.apache.iceberg.aws.s3.S3FileIO")

    # --- Read the VCF (directory read handles .vcf and .vcf.gz) -----------
    raw = spark.read.text(f"s3://{ARGS['lake_bucket']}/results/vcf/")
    header = raw.filter(F.col("value").startswith("#CHROM")).first()
    sample_names = header["value"].split("\t")[9:9 + max_samples]

    data = raw.filter(~F.col("value").startswith("#"))
    base = data.select(F.split(F.col("value"), "\t").alias("f")).cache()

    af_expr = F.regexp_extract(F.col("f")[7], r"(?:^|;)AF=([0-9.eE-]+)", 1).cast("double")

    # --- variants (site-level) -------------------------------------------
    variants = (
        base.select(
            F.concat_ws("_", F.col("f")[0], F.col("f")[1], F.col("f")[3], F.col("f")[4]).alias("variant_id"),
            F.col("f")[0].alias("chrom"),
            F.col("f")[1].cast("long").alias("pos"),
            F.col("f")[3].alias("ref"),
            F.col("f")[4].alias("alt"),
            F.col("f")[5].cast("double").alias("qual"),
            F.col("f")[6].alias("filter"),
            af_expr.alias("af"),
        )
        .withColumn("is_pass", F.col("filter") == "PASS")
    )
    variants.createOrReplaceTempView("variants_tmp")
    spark.sql(
        f"""
        CREATE OR REPLACE TABLE {iceberg_table(db, "variants")}
        USING iceberg
        PARTITIONED BY (chrom)
        TBLPROPERTIES ('format-version'='2')
        AS SELECT * FROM variants_tmp
        """
    )

    # --- genotypes (long; common biallelic SNPs only) --------------------
    # Keep the demo tractable by limiting the number of samples exploded.
    gts = F.expr(f"slice(f, 10, {max_samples})")
    snp = (
        base.select(
            F.concat_ws("_", F.col("f")[0], F.col("f")[1], F.col("f")[3], F.col("f")[4]).alias("variant_id"),
            F.length(F.col("f")[3]).alias("rlen"),
            F.length(F.col("f")[4]).alias("alen"),
            af_expr.alias("af"),
            gts.alias("gts"),
        )
        .filter((F.col("rlen") == 1) & (F.col("alen") == 1) & (F.col("af") >= MIN_AF) & (F.col("af") <= 1 - MIN_AF))
    )

    idx_df = spark.createDataFrame(
        [(i, s) for i, s in enumerate(sample_names)], ["idx", "sample_id"]
    )
    genotypes = (
        snp.select("variant_id", F.posexplode("gts").alias("idx", "gt"))
        .join(F.broadcast(idx_df), "idx")
        .withColumn("dosage", dosage(F.col("gt")))
        .select("variant_id", "sample_id", "dosage")
        .na.drop()
    )
    genotypes.createOrReplaceTempView("genotypes_tmp")
    spark.sql(
        f"""
        CREATE OR REPLACE TABLE {iceberg_table(db, "genotypes")}
        USING iceberg
        TBLPROPERTIES ('format-version'='2')
        AS SELECT * FROM genotypes_tmp
        """
    )

    # --- samples (panel: sample -> superpopulation) ----------------------
    panel = spark.read.option("sep", "\t").option("header", "true") \
        .csv(f"s3://{ARGS['lake_bucket']}/raw/panel/")
    samples = panel.select(
        F.col("sample").alias("sample_id"),
        F.col("pop").alias("population"),
        F.col("super_pop").alias("superpopulation"),
    )
    samples.createOrReplaceTempView("samples_tmp")
    spark.sql(
        f"""
        CREATE OR REPLACE TABLE {iceberg_table(db, "samples")}
        USING iceberg
        TBLPROPERTIES ('format-version'='2')
        AS SELECT * FROM samples_tmp
        """
    )

    base.unpersist()
    print(f"loaded sample panel and wrote Iceberg tables using up to {len(sample_names)} samples")

    job = Job(glue)
    job.init(ARGS["JOB_NAME"], ARGS)
    job.commit()


if __name__ == "__main__":
    main()
