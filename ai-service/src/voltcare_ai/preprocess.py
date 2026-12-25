"""Clean and featurize the simulated OCPP telemetry.

Reads data/raw/borne_measurements.csv and writes
data/processed/borne_features.csv plus a processing report.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path

import numpy as np
import pandas as pd

ALLOWED_STATUSES = {"Disponible", "En charge", "Hors service"}
ERROR_CODES = ["E01", "E02", "E03", "E04", "E05"]

# Plausibility bounds for a 3-phase AC charging station (voltage is line-to-line).
RANGE_RULES: dict[str, tuple[float, float]] = {
    "temperature_c": (-20.0, 100.0),
    "voltage_v": (0.0, 800.0),
    "current_a": (0.0, 80.0),
    "power_kw": (0.0, 50.0),
    "soc_pct": (0.0, 100.0),
    "session_duration_min": (0.0, 24 * 60.0),
    "rated_power_kw": (0.0, 50.0),
    "install_age_days": (0.0, 20 * 365.0),
    "days_since_maintenance": (0.0, 20 * 365.0),
    "usage_cycles_total": (0.0, 100_000.0),
    "error_streak": (0.0, 1_000.0),
}

NUMERIC_COLS = list(RANGE_RULES)
REQUIRED_COLS = [
    "timestamp",
    "station_id",
    "borne_id",
    "status",
    "error_code",
    "failure_next_24h",
    *NUMERIC_COLS,
]


def clean(df: pd.DataFrame) -> tuple[pd.DataFrame, dict]:
    report: dict[str, int] = {"raw_rows": len(df)}
    missing_cols = [c for c in REQUIRED_COLS if c not in df.columns]
    if missing_cols:
        raise ValueError(f"Missing required columns: {missing_cols}")

    df = df.copy()
    df["error_code"] = df["error_code"].fillna("NONE").astype(str).str.strip().str.upper()
    df["timestamp"] = pd.to_datetime(df["timestamp"], errors="coerce")
    bad_ts = df["timestamp"].isna().sum()
    df = df[df["timestamp"].notna()]
    report["dropped_bad_timestamp"] = int(bad_ts)

    for col in NUMERIC_COLS:
        df[col] = pd.to_numeric(df[col], errors="coerce")
    df["failure_next_24h"] = pd.to_numeric(df["failure_next_24h"], errors="coerce")
    missing_required = df[REQUIRED_COLS].isna().any(axis=1).sum()
    df = df.dropna(subset=["timestamp", "station_id", "borne_id", "status", "failure_next_24h", *NUMERIC_COLS])
    report["dropped_missing_values"] = int(missing_required)

    before = len(df)
    df = df.drop_duplicates(subset=["borne_id", "timestamp"], keep="last")
    report["dropped_duplicates"] = int(before - len(df))

    df["status"] = df["status"].astype(str).str.strip()
    before = len(df)
    df = df[df["status"].isin(ALLOWED_STATUSES)]
    report["dropped_unknown_status"] = int(before - len(df))

    before = len(df)
    df = df[df["error_code"].isin(["NONE", *ERROR_CODES])]
    report["dropped_unknown_error_code"] = int(before - len(df))

    range_mask = np.ones(len(df), dtype=bool)
    for col, (lo, hi) in RANGE_RULES.items():
        range_mask &= df[col].between(lo, hi).to_numpy()
    report["dropped_out_of_range"] = int((~range_mask).sum())
    df = df[range_mask]

    def is_faulted(s: str) -> int:
        return int(s == "Hors service")

    # Faulted stations must report an error code; non-faulted stations may
    # report warning error codes before a failure.
    consistent = df.apply(
        lambda r: (not is_faulted(r["status"])) or (r["error_code"] != "NONE"),
        axis=1,
    )
    report["dropped_faulted_without_error"] = int((~consistent).sum())
    df = df[consistent]

    df["failure_next_24h"] = df["failure_next_24h"].astype(int)
    df = df.sort_values(["borne_id", "timestamp"]).reset_index(drop=True)
    report["clean_rows"] = len(df)
    return df, report


EVENT_NEVER_HOURS = 999.0
TEMPORAL_COLS = [
    "voltage_lag1",
    "voltage_lag4",
    "voltage_lag24",
    "voltage_lag96",
    "voltage_delta1",
    "voltage_delta4",
    "voltage_delta24",
    "voltage_delta96",
    "voltage_roll6_mean",
    "voltage_roll6_min",
    "voltage_roll6_std",
    "voltage_roll24_mean",
    "voltage_roll24_min",
    "voltage_roll24_std",
    "temp_lag1",
    "temp_lag4",
    "temp_lag24",
    "temp_lag96",
    "temp_delta1",
    "temp_delta4",
    "temp_delta24",
    "temp_delta96",
    "temp_roll6_mean",
    "temp_roll6_std",
    "temp_roll24_std",
    "error_streak_lag1",
    "error_streak_lag4",
    "error_streak_lag24",
    "error_streak_delta1",
    "error_streak_delta4",
    "error_streak_delta24",
    "error_streak_roll6_max",
    "error_streak_roll6_mean",
    "error_streak_roll24_max",
    "error_streak_roll24_mean",
    "days_since_maintenance_lag1",
    "days_since_maintenance_lag24",
    "days_since_maintenance_delta1",
    "days_since_maintenance_delta24",
    "error_roll6_count",
    "fault_roll24_count",
    "hours_since_last_fault",
    "hours_since_last_error",
    "hours_since_last_warning",
]


def _rolling_by_borne(df: pd.DataFrame, col: str, window: str, how: str) -> np.ndarray:
    """Trailing time-based rolling statistic per borne (causal, no future data)."""
    values = np.empty(len(df), dtype=float)
    for _, group in df.groupby("borne_id", sort=False):
        series = group.set_index("timestamp")[col]
        stat = series.rolling(window, min_periods=1).agg(how)
        values[group.index.to_numpy()] = stat.to_numpy()
    return values


def _hours_since_last_event(df: pd.DataFrame, event_mask: pd.Series) -> pd.Series:
    """Hours since the most recent event per borne (current row included)."""
    event_time = df["timestamp"].where(event_mask)
    last_time = event_time.groupby(df["borne_id"], sort=False).ffill()
    hours = (df["timestamp"] - last_time).dt.total_seconds() / 3600.0
    return hours.fillna(EVENT_NEVER_HOURS).clip(lower=0.0)


def add_features(df: pd.DataFrame) -> pd.DataFrame:
    df = df.copy()
    df = df.sort_values(["borne_id", "timestamp"]).reset_index(drop=True)

    # Time features (cyclical so 23:45 and 00:00 stay close).
    hour = df["timestamp"].dt.hour + df["timestamp"].dt.minute / 60.0
    df["hour_sin"] = np.sin(2 * np.pi * hour / 24.0)
    df["hour_cos"] = np.cos(2 * np.pi * hour / 24.0)
    df["day_of_week"] = df["timestamp"].dt.dayofweek

    # Status / fault indicators.
    df["is_charging"] = (df["status"] == "En charge").astype(int)
    df["is_faulted"] = (df["status"] == "Hors service").astype(int)
    df["has_error"] = (df["error_code"] != "NONE").astype(int)
    for code in ERROR_CODES:
        df[f"error_{code}"] = (df["error_code"] == code).astype(int)

    # Derived physical signals.
    df["load_ratio"] = (df["power_kw"] / df["rated_power_kw"]).clip(0.0, 1.5)
    df["temp_excess"] = (df["temperature_c"] - 45.0).clip(lower=0.0)
    df["voltage_drop"] = (690.0 - df["voltage_v"]).clip(lower=0.0)

    # Energy delivered since the previous measurement instead of the cumulative register.
    grouped = df.groupby("borne_id", sort=False)
    df["energy_delta_kwh"] = grouped["energy_register_kwh"].diff().clip(lower=0.0).fillna(0.0)

    # Rolling 24h context per borne (time-based window).
    rolling_specs = [
        ("temperature_c", "mean", "temp_roll24_mean"),
        ("temperature_c", "max", "temp_roll24_max"),
        ("has_error", "sum", "error_roll24_count"),
        ("power_kw", "mean", "power_roll24_mean"),
    ]
    for col, how, name in rolling_specs:
        df[name] = _rolling_by_borne(df, col, "24h", how)

    # Temporal per-borne features: lags, deltas and trailing rolling stats of
    # physical/error/maintenance signals, plus time since last fault/error.
    # All are causal (they only use the current row and past observations).
    lag_groups = [
        ("voltage_v", "voltage", (1, 4, 24, 96)),
        ("temperature_c", "temp", (1, 4, 24, 96)),
        ("error_streak", "error_streak", (1, 4, 24)),
        ("days_since_maintenance", "days_since_maintenance", (1, 24)),
    ]
    for src, short, lags in lag_groups:
        for lag in lags:
            df[f"{short}_lag{lag}"] = grouped[src].shift(lag)
        for lag in lags:
            df[f"{short}_delta{lag}"] = df[src] - df[f"{short}_lag{lag}"]

    rolling_groups = [
        ("voltage_v", "voltage_roll6_mean", "6h", "mean"),
        ("voltage_v", "voltage_roll6_min", "6h", "min"),
        ("voltage_v", "voltage_roll6_std", "6h", "std"),
        ("voltage_v", "voltage_roll24_mean", "24h", "mean"),
        ("voltage_v", "voltage_roll24_min", "24h", "min"),
        ("voltage_v", "voltage_roll24_std", "24h", "std"),
        ("temperature_c", "temp_roll6_mean", "6h", "mean"),
        ("temperature_c", "temp_roll6_std", "6h", "std"),
        ("temperature_c", "temp_roll24_std", "24h", "std"),
        ("error_streak", "error_streak_roll6_max", "6h", "max"),
        ("error_streak", "error_streak_roll6_mean", "6h", "mean"),
        ("error_streak", "error_streak_roll24_max", "24h", "max"),
        ("error_streak", "error_streak_roll24_mean", "24h", "mean"),
        ("has_error", "error_roll6_count", "6h", "sum"),
        ("is_faulted", "fault_roll24_count", "24h", "sum"),
    ]
    for src, name, window, how in rolling_groups:
        df[name] = _rolling_by_borne(df, src, window, how)

    df["hours_since_last_fault"] = _hours_since_last_event(df, df["is_faulted"] == 1)
    df["hours_since_last_error"] = _hours_since_last_event(df, df["has_error"] == 1)
    warning_mask = (df["has_error"] == 1) & (df["is_faulted"] == 0)
    df["hours_since_last_warning"] = _hours_since_last_event(df, warning_mask)

    # Drop synthetic leak/identifier columns: risk_score is derived from the
    # same latent signals that produce the label, and raw error_code is encoded.
    drop_cols = ["risk_score", "error_code", "energy_register_kwh"]
    df = df.drop(columns=[c for c in drop_cols if c in df.columns])
    return df.reset_index(drop=True)


def main() -> None:
    parser = argparse.ArgumentParser(description="Clean and featurize VoltCare telemetry")
    parser.add_argument("--in", dest="inp", type=Path, default=Path("data/raw/borne_measurements.csv"))
    parser.add_argument("--out", dest="out", type=Path, default=Path("data/processed/borne_features.csv"))
    parser.add_argument("--report", type=Path, default=Path("data/processed/processing_report.json"))
    args = parser.parse_args()

    raw = pd.read_csv(args.inp)
    cleaned, report = clean(raw)
    features = add_features(cleaned)

    args.out.parent.mkdir(parents=True, exist_ok=True)
    features.to_csv(args.out, index=False)
    report["feature_rows"] = len(features)
    report["feature_columns"] = list(features.columns)
    report["failure_positive_rate"] = round(float(features["failure_next_24h"].mean()), 4)
    args.report.write_text(json.dumps(report, indent=2))

    print(f"Raw rows: {report['raw_rows']:,} -> clean: {report['clean_rows']:,}")
    print(f"Dropped: { {k: v for k, v in report.items() if k.startswith('dropped_')} }")
    print(f"Features: {len(features.columns)} columns · positives {report['failure_positive_rate']:.2%}")
    print(f"Wrote {args.out}")


if __name__ == "__main__":
    main()
