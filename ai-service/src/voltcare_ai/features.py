"""Feature engineering, encoding, discretization, transformation and scaling.

Uses scikit-learn transformers inside a reusable Pipeline:
1. Feature generation (domain-derived columns)
2. Feature encoding (OneHotEncoder for status / station)
3. Discretization (KBinsDiscretizer quantile bins)
4. Feature transformation (skew-aware: identity under linear assumption,
   Yeo-Johnson PowerTransformer when distribution is skewed)
5. Feature scaling (StandardScaler)

Feature selection is intentionally left for a later stage.
Fitted on a chronological training split to avoid leakage into the test split.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path

import joblib
import numpy as np
import pandas as pd
from scipy.stats import skew
from sklearn.base import BaseEstimator, TransformerMixin
from sklearn.compose import ColumnTransformer
from sklearn.impute import SimpleImputer
from sklearn.pipeline import Pipeline
from sklearn.preprocessing import (
    KBinsDiscretizer,
    OneHotEncoder,
    PowerTransformer,
    StandardScaler,
)

CATEGORICAL_COLS = ["status", "station_id"]
DISCRETIZE_COLS = ["temperature_c", "voltage_v", "install_age_days"]
BINARY_COLS = [
    "is_charging",
    "is_faulted",
    "has_error",
    "error_E01",
    "error_E02",
    "error_E03",
    "error_E04",
    "error_E05",
    "is_peak_hour",
]
BASE_NUMERIC_COLS = [
    "rated_power_kw",
    "install_age_days",
    "session_duration_min",
    "power_kw",
    "voltage_v",
    "current_a",
    "temperature_c",
    "soc_pct",
    "hour_sin",
    "hour_cos",
    "day_of_week",
    "load_ratio",
    "temp_excess",
    "voltage_drop",
    "energy_delta_kwh",
    "temp_roll24_mean",
    "temp_roll24_max",
    "error_roll24_count",
    "power_roll24_mean",
]
GENERATED_NUMERIC_COLS = [
    "age_years",
    "temp_roll_delta",
    "temp_load_interaction",
    "voltage_drop_ratio",
    "error_rate_24h",
    "energy_kwh_per_hour",
]
GENERATED_COLS = GENERATED_NUMERIC_COLS + ["is_peak_hour"]
NUMERIC_COLS = BASE_NUMERIC_COLS + GENERATED_NUMERIC_COLS


class FeatureGenerator(BaseEstimator, TransformerMixin):
    """Generate domain-derived features from processed telemetry."""

    def fit(self, X, y=None):
        self.feature_names_in_ = np.asarray(X.columns, dtype=object)
        return self

    def transform(self, X):
        df = pd.DataFrame(X).copy()
        hour = pd.to_datetime(df["timestamp"]).dt.hour

        df["age_years"] = df["install_age_days"] / 365.0
        df["temp_roll_delta"] = df["temperature_c"] - df["temp_roll24_mean"]
        df["temp_load_interaction"] = df["temp_excess"] * df["load_ratio"]
        df["voltage_drop_ratio"] = df["voltage_drop"] / 690.0
        df["error_rate_24h"] = df["error_roll24_count"] / 96.0  # 96 x 15-min intervals/day
        duration_hours = df["session_duration_min"] / 60.0
        df["energy_kwh_per_hour"] = np.where(
            duration_hours > 0, df["energy_delta_kwh"] / duration_hours, 0.0
        )
        df["is_peak_hour"] = hour.isin([7, 8, 9, 17, 18, 19, 20]).astype(int)
        return df

    def get_feature_names_out(self, input_features=None):
        base = list(input_features if input_features is not None else self.feature_names_in_)
        return np.asarray(base + [c for c in GENERATED_COLS if c not in base], dtype=object)


class SkewAwareTransformer(BaseEstimator, TransformerMixin):
    """Keep near-symmetric columns linear; reshape skewed ones with Yeo-Johnson."""

    def __init__(self, threshold: float = 1.0):
        self.threshold = threshold

    def fit(self, X, y=None):
        arr = np.asarray(X, dtype=float)
        self.n_features_in_ = arr.shape[1]
        with np.errstate(invalid="ignore"):
            self.skew_ = skew(arr, axis=0, nan_policy="omit")
        self.skew_ = np.nan_to_num(self.skew_, nan=0.0)
        self.use_power_ = np.abs(self.skew_) > self.threshold
        if self.use_power_.sum() > 0:
            self.power_ = PowerTransformer(method="yeo-johnson", standardize=False)
            self.power_.fit(arr[:, self.use_power_])
        else:
            self.power_ = None
        return self

    def transform(self, X):
        arr = np.asarray(X, dtype=float).copy()
        if self.power_ is not None and self.use_power_.any():
            arr[:, self.use_power_] = self.power_.transform(arr[:, self.use_power_])
        return arr

    def get_feature_names_out(self, input_features=None):
        if input_features is None:
            return np.asarray([f"x{i}" for i in range(self.n_features_in_)], dtype=object)
        return np.asarray(input_features, dtype=object)


def build_preprocessor(
    bins: int = 5,
    skew_threshold: float = 1.0,
) -> Pipeline:
    categorical_pipe = Pipeline(
        [
            ("imputer", SimpleImputer(strategy="most_frequent")),
            ("onehot", OneHotEncoder(handle_unknown="ignore", sparse_output=False)),
        ]
    )
    discretize_pipe = Pipeline(
        [
            ("imputer", SimpleImputer(strategy="median")),
            (
                "bins",
                KBinsDiscretizer(
                    n_bins=bins,
                    encode="ordinal",
                    strategy="quantile",
                    subsample=None,
                ),
            ),
        ]
    )
    numeric_pipe = Pipeline(
        [
            ("imputer", SimpleImputer(strategy="median")),
            ("transform", SkewAwareTransformer(threshold=skew_threshold)),
            ("scaler", StandardScaler()),
        ]
    )
    binary_pipe = Pipeline(
        [
            ("imputer", SimpleImputer(strategy="most_frequent")),
        ]
    )

    preprocess = ColumnTransformer(
        [
            ("cat", categorical_pipe, CATEGORICAL_COLS),
            ("disc", discretize_pipe, DISCRETIZE_COLS),
            ("bin", binary_pipe, BINARY_COLS),
            ("num", numeric_pipe, NUMERIC_COLS),
        ],
        remainder="drop",
        verbose_feature_names_out=True,
    )
    return Pipeline(
        [
            ("generate", FeatureGenerator()),
            ("preprocess", preprocess),
        ]
    )


def _to_frame(array: np.ndarray, input_df: pd.DataFrame, preprocessor: Pipeline) -> pd.DataFrame:
    names = preprocessor.named_steps["preprocess"].get_feature_names_out()
    features = pd.DataFrame(array, columns=names).reset_index(drop=True)
    meta = input_df[["timestamp", "station_id", "borne_id", "failure_next_24h"]].reset_index(drop=True)
    return pd.concat([meta, features], axis=1)


def main() -> None:
    parser = argparse.ArgumentParser(description="VoltCare feature engineering pipeline")
    parser.add_argument("--in", dest="inp", type=Path, default=Path("data/processed/borne_features.csv"))
    parser.add_argument("--out-dir", type=Path, default=Path("data/processed"))
    parser.add_argument("--model-out", type=Path, default=Path("models/preprocessor.joblib"))
    parser.add_argument("--test-fraction", type=float, default=0.2)
    parser.add_argument("--bins", type=int, default=5)
    parser.add_argument("--skew-threshold", type=float, default=1.0)
    args = parser.parse_args()

    df = pd.read_csv(args.inp, parse_dates=["timestamp"])
    df = df.sort_values(["timestamp", "borne_id"]).reset_index(drop=True)

    # Chronological split: fit all transformers on train only.
    timestamps = np.sort(df["timestamp"].unique())
    cutoff_pos = max(1, int(len(timestamps) * (1 - args.test_fraction)))
    cutoff = timestamps[cutoff_pos - 1]
    train_df = df[df["timestamp"] <= cutoff].reset_index(drop=True)
    test_df = df[df["timestamp"] > cutoff].reset_index(drop=True)

    pipeline = build_preprocessor(bins=args.bins, skew_threshold=args.skew_threshold)
    train_array = pipeline.fit_transform(train_df)
    test_array = pipeline.transform(test_df)

    train_ready = _to_frame(train_array, train_df, pipeline)
    test_ready = _to_frame(test_array, test_df, pipeline)

    args.out_dir.mkdir(parents=True, exist_ok=True)
    train_path = args.out_dir / "train_features.csv"
    test_path = args.out_dir / "test_features.csv"
    train_ready.to_csv(train_path, index=False)
    test_ready.to_csv(test_path, index=False)

    args.model_out.parent.mkdir(parents=True, exist_ok=True)
    joblib.dump(pipeline, args.model_out)

    # Report transformation decisions based on training skew values.
    num_pipe = pipeline.named_steps["preprocess"].named_transformers_["num"]
    skew_transform = num_pipe.named_steps["transform"]
    skew_report = {
        col: {
            "skew": round(float(s), 3),
            "transformation": "yeo-johnson" if bool(flag) else "identity (linear)",
        }
        for col, s, flag in zip(NUMERIC_COLS, skew_transform.skew_, skew_transform.use_power_)
    }
    preprocess = pipeline.named_steps["preprocess"]
    report = {
        "input_rows": len(df),
        "train_rows": len(train_df),
        "test_rows": len(test_df),
        "train_cutoff": str(cutoff),
        "output_features": len(train_ready.columns) - 4,
        "output_columns": list(train_ready.columns),
        "steps": {
            "generated_features": GENERATED_COLS,
            "encoded_categorical": CATEGORICAL_COLS,
            "discretized": {"columns": DISCRETIZE_COLS, "n_bins": args.bins, "strategy": "quantile"},
            "binary_passthrough": BINARY_COLS,
            "transformed_and_scaled": NUMERIC_COLS,
        },
        "numeric_transformations": skew_report,
        "train_positive_rate": round(float(train_ready["failure_next_24h"].mean()), 4),
        "test_positive_rate": round(float(test_ready["failure_next_24h"].mean()), 4),
    }
    report_path = args.out_dir / "feature_pipeline_report.json"
    report_path.write_text(json.dumps(report, indent=2))

    print(f"Train: {len(train_df):,} rows · Test: {len(test_df):,} rows (cutoff {cutoff})")
    print(f"Output features: {report['output_features']}")
    print(f"Skew-transformed columns: {sum(skew_transform.use_power_)}/{len(NUMERIC_COLS)}")
    print(f"Wrote {train_path}, {test_path}, {report_path}, {args.model_out}")


if __name__ == "__main__":
    main()
