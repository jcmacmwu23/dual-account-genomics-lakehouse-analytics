"""
Training entry point for the SageMaker XGBoost estimator.

Fits an ANCESTRY classifier: predict a sample's superpopulation (5 classes)
from its genotype profile, using the matrix produced by feature_engineering.py.
Runs inside SageMaker's managed XGBoost container.

SageMaker convention:
  * training data is mounted at /opt/ml/input/data/train  (label in col 0, no header)
  * the fitted model is written to /opt/ml/model
  * hyperparameters arrive as CLI args
"""

import argparse
import os

import pandas as pd
import xgboost as xgb


def load(train_dir: str) -> tuple[pd.DataFrame, pd.Series]:
    frames = [
        pd.read_csv(os.path.join(train_dir, f), header=None)
        for f in os.listdir(train_dir) if f.endswith(".csv")
    ]
    data = pd.concat(frames, ignore_index=True)
    return data.iloc[:, 1:], data.iloc[:, 0]


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--num_round", type=int, default=150)
    ap.add_argument("--max_depth", type=int, default=6)
    ap.add_argument("--eta", type=float, default=0.2)
    ap.add_argument("--num_class", type=int, default=5)
    ap.add_argument("--objective", default="multi:softprob")
    ap.add_argument("--eval_metric", default="mlogloss")
    ap.add_argument("--train", default=os.environ.get("SM_CHANNEL_TRAIN", "/opt/ml/input/data/train"))
    ap.add_argument("--model_dir", default=os.environ.get("SM_MODEL_DIR", "/opt/ml/model"))
    args = ap.parse_args()

    X, y = load(args.train)
    dtrain = xgb.DMatrix(X, label=y)

    booster = xgb.train(
        params={
            "max_depth": args.max_depth,
            "eta": args.eta,
            "objective": args.objective,
            "num_class": args.num_class,
            "eval_metric": args.eval_metric,
        },
        dtrain=dtrain,
        num_boost_round=args.num_round,
        evals=[(dtrain, "train")],
    )

    os.makedirs(args.model_dir, exist_ok=True)
    booster.save_model(os.path.join(args.model_dir, "xgboost-model"))
    print(f"Trained ancestry classifier on {X.shape[0]} samples "
          f"x {X.shape[1]} genotype features, {args.num_class} classes")


if __name__ == "__main__":
    main()
