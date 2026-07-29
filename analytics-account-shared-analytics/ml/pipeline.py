"""
SageMaker Pipeline - ancestry (superpopulation) classifier.

Defines and (optionally) runs a three-step pipeline in the analytics account:

  1. Processing  - PySpark feature engineering (ml/feature_engineering.py) reads
                   the local genotypes + samples tables -> feature matrix in S3.
  2. Training    - built-in XGBoost fits a 5-class superpopulation classifier.
  3. RegisterModel - registers the trained model into the Model Registry group.

No inference endpoint is deployed - batch/registry only, so nothing bills while
idle. Genomics-only target (1000 Genomes superpopulation labels).

Prereq: run the Tier-1 Glue job (variant_analytics.py) first so the local
analytics database already contains the genotypes and samples tables.

Run from a machine with credentials in the analytics account:

  python ml/pipeline.py \
      --role   $(terraform -chdir=terraform output -raw sagemaker_role_arn) \
      --bucket <analytics_bucket_name> \
      --group  $(terraform -chdir=terraform output -raw model_package_group) \
      --local-analytics-db $(terraform -chdir=terraform output -raw local_analytics_database) \
      --run
"""

import argparse
from pathlib import Path

import boto3
import sagemaker
from sagemaker.inputs import TrainingInput
from sagemaker.processing import ProcessingOutput
from sagemaker.spark.processing import PySparkProcessor
from sagemaker.workflow.pipeline import Pipeline
from sagemaker.workflow.steps import ProcessingStep, TrainingStep
from sagemaker.workflow.step_collections import RegisterModel
from sagemaker.xgboost.estimator import XGBoost


def build_pipeline(role: str, bucket: str, group: str, region: str, local_analytics_db: str) -> Pipeline:
    boto_session = boto3.Session(region_name=region)
    sess = sagemaker.Session(boto_session=boto_session)
    prefix = f"s3://{bucket}/ml"
    ml_dir = Path(__file__).resolve().parent

    # --- Step 1: PySpark feature engineering (Processing) -----------------
    spark_processor = PySparkProcessor(
        base_job_name="ancestry-fe",
        framework_version="3.3",
        role=role,
        instance_count=2,
        instance_type="ml.m5.xlarge",
        sagemaker_session=sess,
    )
    step_fe = ProcessingStep(
        name="FeatureEngineering",
        processor=spark_processor,
        outputs=[ProcessingOutput(
            output_name="features",
            source="/opt/ml/processing/output/features",
            destination=f"{prefix}/features",
        )],
        code=str(ml_dir / "feature_engineering.py"),
        job_arguments=["--analytics_bucket", bucket, "--local_analytics_db", local_analytics_db],
    )

    # --- Step 2: XGBoost training (5-class ancestry) ----------------------
    xgb = XGBoost(
        entry_point="train.py",
        source_dir=str(ml_dir),
        framework_version="1.7-1",
        role=role,
        instance_count=1,
        instance_type="ml.m5.large",
        output_path=f"{prefix}/model",
        sagemaker_session=sess,
        hyperparameters={
            "num_round": 150,
            "max_depth": 6,
            "objective": "multi:softprob",
            "num_class": 5,
            "eval_metric": "mlogloss",
        },
    )
    step_train = TrainingStep(
        name="TrainAncestry",
        estimator=xgb,
        inputs={"train": TrainingInput(
            s3_data=step_fe.properties.ProcessingOutputConfig.Outputs["features"].S3Output.S3Uri,
            content_type="text/csv",
        )},
    )

    # --- Step 3: register into the Model Registry -------------------------
    step_register = RegisterModel(
        name="RegisterAncestry",
        estimator=xgb,
        model_data=step_train.properties.ModelArtifacts.S3ModelArtifacts,
        content_types=["text/csv"],
        response_types=["text/csv"],
        inference_instances=["ml.m5.large"],
        transform_instances=["ml.m5.large"],
        model_package_group_name=group,
        approval_status="PendingManualApproval",
    )

    return Pipeline(
        name="ancestry-classifier",
        steps=[step_fe, step_train, step_register],
        sagemaker_session=sess,
    )


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--role", required=True)
    ap.add_argument("--bucket", required=True)
    ap.add_argument("--group", required=True)
    ap.add_argument("--region", default="us-east-2")
    ap.add_argument("--local-analytics-db", default="analytics")
    ap.add_argument("--run", action="store_true", help="Start an execution after upserting.")
    args = ap.parse_args()

    pipeline = build_pipeline(args.role, args.bucket, args.group, args.region, args.local_analytics_db)
    pipeline.upsert(role_arn=args.role)
    print(f"Upserted pipeline: {pipeline.name}")

    if args.run:
        execution = pipeline.start()
        print(f"Started execution: {execution.arn}")


if __name__ == "__main__":
    main()
