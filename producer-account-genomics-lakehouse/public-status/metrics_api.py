import json
import os
from datetime import UTC, datetime, timedelta

import boto3


REGION = os.environ["REGION"]
AIRFLOW_INSTANCE_ID = os.environ["AIRFLOW_INSTANCE_ID"]
PRODUCER_GLUE_JOB = os.environ["PRODUCER_GLUE_JOB"]
ANALYTICS_ROLE_ARN = os.environ.get("ANALYTICS_ROLE_ARN", "")
ANALYTICS_GLUE_JOB = os.environ.get("ANALYTICS_GLUE_JOB", "")
ANALYTICS_CLOUDTRAIL = os.environ.get("ANALYTICS_CLOUDTRAIL", "")
AIRFLOW_UI_URL = os.environ.get("AIRFLOW_UI_URL", "")
PRODUCER_DASHBOARD_NAME = os.environ.get("PRODUCER_DASHBOARD_NAME", "")
ANALYTICS_DASHBOARD = os.environ.get("ANALYTICS_DASHBOARD", "")


def cw_client():
    return boto3.client("cloudwatch", region_name=REGION)


def glue_client():
    return boto3.client("glue", region_name=REGION)


def assume_analytics_clients():
    if not ANALYTICS_ROLE_ARN:
        return None

    creds = boto3.client("sts", region_name=REGION).assume_role(
        RoleArn=ANALYTICS_ROLE_ARN,
        RoleSessionName="public-status-reader",
    )["Credentials"]
    kwargs = {
        "region_name": REGION,
        "aws_access_key_id": creds["AccessKeyId"],
        "aws_secret_access_key": creds["SecretAccessKey"],
        "aws_session_token": creds["SessionToken"],
    }
    return {
        "cloudwatch": boto3.client("cloudwatch", **kwargs),
        "glue": boto3.client("glue", **kwargs),
    }


def latest_metric(client, namespace, metric_name, dimensions, statistic, period=300, lookback_minutes=60):
    end = datetime.now(UTC)
    start = end - timedelta(minutes=lookback_minutes)
    datapoints = client.get_metric_statistics(
        Namespace=namespace,
        MetricName=metric_name,
        Dimensions=[{"Name": k, "Value": v} for k, v in dimensions.items()],
        StartTime=start,
        EndTime=end,
        Period=period,
        Statistics=[statistic],
    )["Datapoints"]
    if not datapoints:
        return None
    latest = max(datapoints, key=lambda dp: dp["Timestamp"])
    return {
        "value": round(float(latest[statistic]), 2),
        "timestamp": latest["Timestamp"].astimezone(UTC).isoformat(),
        "statistic": statistic,
    }


def latest_glue_run(client, job_name):
    runs = client.get_job_runs(JobName=job_name, MaxResults=1).get("JobRuns", [])
    if not runs:
        return None

    run = runs[0]
    completed = run.get("CompletedOn")
    started = run.get("StartedOn")
    timestamp = completed or started
    return {
        "value": run.get("JobRunState", "UNKNOWN"),
        "timestamp": timestamp.astimezone(UTC).isoformat() if timestamp else None,
        "run_id": run.get("Id"),
        "error": run.get("ErrorMessage"),
    }


def lambda_handler(event, context):
    producer = cw_client()
    producer_glue = glue_client()
    analytics = assume_analytics_clients()

    body = {
        "generated_at": datetime.now(UTC).isoformat(),
        "links": {
            "airflow_ui": AIRFLOW_UI_URL,
            "producer_dashboard": PRODUCER_DASHBOARD_NAME,
            "analytics_dashboard": ANALYTICS_DASHBOARD,
        },
        "producer": {
            "airflow_cpu": latest_metric(
                producer,
                "AWS/EC2",
                "CPUUtilization",
                {"InstanceId": AIRFLOW_INSTANCE_ID},
                "Average",
            ),
            "airflow_status_failed": latest_metric(
                producer,
                "AWS/EC2",
                "StatusCheckFailed",
                {"InstanceId": AIRFLOW_INSTANCE_ID},
                "Maximum",
            ),
            "glue_latest_run": latest_glue_run(producer_glue, PRODUCER_GLUE_JOB),
            "glue_failed_tasks": latest_metric(
                producer,
                "AWS/Glue",
                "glue.driver.aggregate.numFailedTasks",
                {"JobName": PRODUCER_GLUE_JOB},
                "Maximum",
            ),
        },
        "analytics": None,
    }

    if analytics:
        body["analytics"] = {
            "glue_latest_run": latest_glue_run(analytics["glue"], ANALYTICS_GLUE_JOB),
            "glue_failed_tasks": latest_metric(
                analytics["cloudwatch"],
                "AWS/Glue",
                "glue.driver.aggregate.numFailedTasks",
                {"JobName": ANALYTICS_GLUE_JOB},
                "Maximum",
            ),
            "cloudtrail_delivery_errors": latest_metric(
                analytics["cloudwatch"],
                "AWS/CloudTrail",
                "DeliveryErrors",
                {"TrailName": ANALYTICS_CLOUDTRAIL},
                "Sum",
            ),
        }

    return {
        "statusCode": 200,
        "headers": {
            "Access-Control-Allow-Origin": "*",
            "Content-Type": "application/json",
            "Cache-Control": "public, max-age=60",
        },
        "body": json.dumps(body),
    }
