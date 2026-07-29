"""
Airflow DAG - orchestrates the Path A cross-account genomics flow.

Runs on the standalone Airflow instance in the Project5 (genomics producer)
account. One DAG drives the whole pipeline, spanning two accounts:

  1. ingest     Glue vcf_to_iceberg (this account)  1000G VCF -> Iceberg tables
  2. analytics  Glue variant_analytics (project6)   summaries + local tables
  3. train      SageMaker pipeline (project6)        ancestry classifier

Steps 2–3 run in the project6 analytics account: the Airflow instance role
assumes the project6 orchestrator role (ANALYTICS_ORCHESTRATOR_ROLE_ARN) and
drives Glue + SageMaker there. Data is assumed already staged in the lakehouse
by scripts/fetch_1000g.sh.

Wire the env vars via Airflow Variables / the instance environment.
"""

from __future__ import annotations

import os
import time
from datetime import datetime, timedelta

import boto3
from airflow import DAG
from airflow.operators.python import PythonOperator
from airflow.providers.amazon.aws.operators.glue import GlueJobOperator

REGION = os.environ.get("AWS_REGION", "us-east-2")

# This account (project5)
PROJ5_GLUE_JOB = os.environ.get("PROJ5_GLUE_JOB", "genomics-xacct-vcf-to-iceberg")

# Cross-account (project6)
ORCH_ROLE_ARN = os.environ.get("ANALYTICS_ORCHESTRATOR_ROLE_ARN", "")
PROJ6_GLUE_JOB = os.environ.get("PROJ6_GLUE_JOB", "biolake-analytics-variant-analytics")
SAGEMAKER_PIPELINE = os.environ.get("SAGEMAKER_PIPELINE", "ancestry-classifier")

POLL_SECS = 30


def _analytics_session() -> boto3.session.Session:
    """Assume the project6 orchestrator role; return a boto3 session in that account."""
    creds = boto3.client("sts").assume_role(
        RoleArn=ORCH_ROLE_ARN, RoleSessionName="airflow-orchestrator"
    )["Credentials"]
    return boto3.session.Session(
        aws_access_key_id=creds["AccessKeyId"],
        aws_secret_access_key=creds["SecretAccessKey"],
        aws_session_token=creds["SessionToken"],
        region_name=REGION,
    )


def run_project6_glue(**_) -> None:
    glue = _analytics_session().client("glue")
    run_id = glue.start_job_run(JobName=PROJ6_GLUE_JOB)["JobRunId"]
    while True:
        state = glue.get_job_run(JobName=PROJ6_GLUE_JOB, RunId=run_id)["JobRun"]["JobRunState"]
        if state in ("SUCCEEDED",):
            return
        if state in ("FAILED", "TIMEOUT", "STOPPED"):
            raise RuntimeError(f"project6 Glue job {PROJ6_GLUE_JOB} ended {state}")
        time.sleep(POLL_SECS)


def run_sagemaker_pipeline(**_) -> None:
    sm = _analytics_session().client("sagemaker")
    arn = sm.start_pipeline_execution(PipelineName=SAGEMAKER_PIPELINE)["PipelineExecutionArn"]
    while True:
        status = sm.describe_pipeline_execution(PipelineExecutionArn=arn)["PipelineExecutionStatus"]
        if status == "Succeeded":
            return
        if status in ("Failed", "Stopped"):
            raise RuntimeError(f"SageMaker pipeline {SAGEMAKER_PIPELINE} ended {status}")
        time.sleep(POLL_SECS)


default_args = {"owner": "bioinformatics", "retries": 1, "retry_delay": timedelta(minutes=5)}

with DAG(
    dag_id="genomics_pipeline",
    description="Path A: 1000G ingest -> cross-account analytics -> ancestry model",
    schedule=None,  # trigger manually / on new data drop
    start_date=datetime(2026, 1, 1),
    catchup=False,
    default_args=default_args,
    tags=["genomics", "cross-account", "iceberg", "sagemaker"],
) as dag:

    ingest = GlueJobOperator(
        task_id="ingest_vcf_to_iceberg",
        job_name=PROJ5_GLUE_JOB,
        region_name=REGION,
        wait_for_completion=True,
    )

    analytics = PythonOperator(
        task_id="cross_account_variant_analytics",
        python_callable=run_project6_glue,
    )

    train = PythonOperator(
        task_id="cross_account_ancestry_training",
        python_callable=run_sagemaker_pipeline,
    )

    ingest >> analytics >> train
