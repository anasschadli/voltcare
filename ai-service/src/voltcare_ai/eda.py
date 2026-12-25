"""Exploratory data analysis for VoltCare telemetry.

Reads data/processed/borne_features.csv, writes summary stats to
reports/eda_summary.md and diagrams to reports/figures/*.png.
"""

from __future__ import annotations

import argparse
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
import pandas as pd

ERROR_CODES = ["E01", "E02", "E03", "E04", "E05"]
TEMP_BINS = [-np.inf, 20, 30, 40, 45, 50, 60, np.inf]


def _save(fig: plt.Figure, path: Path) -> None:
    fig.tight_layout()
    fig.savefig(path, dpi=140, bbox_inches="tight")
    plt.close(fig)


def plot_target_distribution(df: pd.DataFrame, out: Path) -> None:
    counts = df["failure_next_24h"].value_counts().reindex([0, 1]).fillna(0)
    pct = counts / len(df) * 100
    fig, ax = plt.subplots(figsize=(6, 4))
    bars = ax.bar(["No failure", "Failure"], counts.values, color=["#4c72b0", "#dd8452"])
    for bar, p in zip(bars, pct.values):
        ax.text(bar.get_x() + bar.get_width() / 2, bar.get_height(), f"{p:.2f}%", ha="center", va="bottom")
    ax.set_title("Target distribution: failure_next_24h")
    ax.set_ylabel("Rows")
    ax.grid(axis="y", alpha=0.3)
    _save(fig, out / "01_target_distribution.png")


def plot_failure_by_status(df: pd.DataFrame, out: Path) -> None:
    rate = df.groupby("status")["failure_next_24h"].mean().mul(100).reindex(
        ["Disponible", "En charge", "Hors service"]
    )
    fig, ax = plt.subplots(figsize=(7, 4))
    bars = ax.bar(rate.index, rate.values, color=["#55a868", "#4c72b0", "#c44e52"])
    for bar in bars:
        ax.text(bar.get_x() + bar.get_width() / 2, bar.get_height(), f"{bar.get_height():.1f}%", ha="center", va="bottom")
    ax.set_title("Failure rate by station status")
    ax.set_ylabel("Failure rate (%)")
    ax.grid(axis="y", alpha=0.3)
    _save(fig, out / "02_failure_by_status.png")


def plot_failure_by_error_code(df: pd.DataFrame, out: Path) -> None:
    rates = {"NONE": df.loc[df["has_error"] == 0, "failure_next_24h"].mean()}
    counts = {"NONE": int((df["has_error"] == 0).sum())}
    for code in ERROR_CODES:
        mask = df[f"error_{code}"] == 1
        rates[code] = df.loc[mask, "failure_next_24h"].mean() if mask.any() else np.nan
        counts[code] = int(mask.sum())
    series = pd.Series(rates).mul(100)
    fig, ax = plt.subplots(figsize=(7, 4))
    bars = ax.bar(series.index, series.values, color="#8172b3")
    for bar, code in zip(bars, series.index):
        ax.text(
            bar.get_x() + bar.get_width() / 2,
            bar.get_height(),
            f"{bar.get_height():.1f}%\nn={counts[code]}",
            ha="center",
            va="bottom",
            fontsize=8,
        )
    ax.set_title("Failure rate by error code")
    ax.set_ylabel("Failure rate (%)")
    ax.grid(axis="y", alpha=0.3)
    _save(fig, out / "03_failure_by_error_code.png")


def plot_temperature_vs_failure(df: pd.DataFrame, out: Path) -> None:
    fig, axes = plt.subplots(1, 2, figsize=(11, 4))
    for label, name, color in [(0, "No failure", "#4c72b0"), (1, "Failure", "#dd8452")]:
        values = df.loc[df["failure_next_24h"] == label, "temperature_c"]
        axes[0].hist(values, bins=40, alpha=0.55, label=name, color=color, density=True)
    axes[0].set_title("Temperature distribution by outcome")
    axes[0].set_xlabel("Temperature (°C)")
    axes[0].set_ylabel("Density")
    axes[0].legend()
    axes[0].grid(alpha=0.3)

    data = [df.loc[df["failure_next_24h"] == 0, "temperature_c"], df.loc[df["failure_next_24h"] == 1, "temperature_c"]]
    axes[1].boxplot(data, tick_labels=["No failure", "Failure"], patch_artist=True)
    axes[1].set_title("Temperature by outcome")
    axes[1].set_ylabel("Temperature (°C)")
    axes[1].grid(axis="y", alpha=0.3)
    _save(fig, out / "04_temperature_vs_failure.png")


def plot_failure_by_temp_bin(df: pd.DataFrame, out: Path) -> None:
    bins = pd.cut(df["temperature_c"], bins=TEMP_BINS)
    grouped = df.groupby(bins, observed=False)["failure_next_24h"].agg(["mean", "count"])
    grouped["rate"] = grouped["mean"] * 100
    labels = [f"{int(interval.left) if np.isfinite(interval.left) else '-∞'}-"
              f"{int(interval.right) if np.isfinite(interval.right) else '+∞'}"
              for interval in grouped.index]
    fig, ax = plt.subplots(figsize=(8, 4))
    bars = ax.bar(labels, grouped["rate"].values, color="#c44e52")
    for bar, count in zip(bars, grouped["count"].values):
        ax.text(bar.get_x() + bar.get_width() / 2, bar.get_height(), f"n={count}", ha="center", va="bottom", fontsize=8)
    ax.set_title("Failure rate by temperature bin (°C)")
    ax.set_xlabel("Temperature bin (°C)")
    ax.set_ylabel("Failure rate (%)")
    ax.grid(axis="y", alpha=0.3)
    _save(fig, out / "05_failure_by_temp_bin.png")


def plot_failure_by_hour(df: pd.DataFrame, out: Path) -> None:
    hourly = df.groupby(df["timestamp"].dt.hour)["failure_next_24h"].mean().mul(100)
    fig, ax = plt.subplots(figsize=(8, 4))
    ax.plot(hourly.index, hourly.values, marker="o", color="#4c72b0")
    ax.set_title("Failure rate by hour of day")
    ax.set_xlabel("Hour")
    ax.set_ylabel("Failure rate (%)")
    ax.set_xticks(range(0, 24, 2))
    ax.grid(alpha=0.3)
    _save(fig, out / "06_failure_by_hour.png")


def plot_correlation_heatmap(df: pd.DataFrame, out: Path) -> None:
    numeric = df.select_dtypes(include="number").drop(columns=["borne_id"], errors="ignore")
    corr = numeric.corr(numeric_only=True)
    fig, ax = plt.subplots(figsize=(13, 11))
    im = ax.imshow(corr.values, cmap="coolwarm", vmin=-1, vmax=1)
    ax.set_xticks(range(len(corr.columns)))
    ax.set_yticks(range(len(corr.columns)))
    ax.set_xticklabels(corr.columns, rotation=90, fontsize=8)
    ax.set_yticklabels(corr.columns, fontsize=8)
    fig.colorbar(im, ax=ax, fraction=0.046, pad=0.04)
    ax.set_title("Correlation heatmap (numeric features)")
    _save(fig, out / "07_correlation_heatmap.png")


def plot_daily_trend(df: pd.DataFrame, out: Path) -> None:
    daily = df.set_index("timestamp").resample("D").agg(
        failure_rate=("failure_next_24h", "mean"),
        mean_temp=("temperature_c", "mean"),
        faulty=("is_faulted", "mean"),
    )
    fig, ax1 = plt.subplots(figsize=(10, 4))
    ax1.plot(daily.index, daily["failure_rate"] * 100, color="#c44e52", label="Failure rate (%)")
    ax1.set_ylabel("Failure rate (%)", color="#c44e52")
    ax1.tick_params(axis="y", labelcolor="#c44e52")
    ax1.grid(alpha=0.3)
    ax2 = ax1.twinx()
    ax2.plot(daily.index, daily["mean_temp"], color="#4c72b0", label="Mean temperature (°C)")
    ax2.set_ylabel("Mean temperature (°C)", color="#4c72b0")
    ax2.tick_params(axis="y", labelcolor="#4c72b0")
    ax1.set_title("Daily failure rate and mean temperature")
    fig.autofmt_xdate()
    _save(fig, out / "08_daily_trend.png")


def write_summary(df: pd.DataFrame, path: Path) -> None:
    target_rate = df["failure_next_24h"].mean() * 100
    status_rates = df.groupby("status")["failure_next_24h"].mean().mul(100).sort_values(ascending=False)
    temp_corr = df[["temperature_c", "failure_next_24h"]].corr().iloc[0, 1]
    top_corr = (
        df.select_dtypes(include="number")
        .corr(numeric_only=True)["failure_next_24h"]
        .drop("failure_next_24h")
        .abs()
        .sort_values(ascending=False)
        .head(8)
    )
    lines = [
        "# VoltCare EDA summary",
        "",
        f"- Rows: {len(df):,}",
        f"- Bornes: {df['borne_id'].nunique()} · stations: {df['station_id'].nunique()}",
        f"- Positive rate (`failure_next_24h`): {target_rate:.2f}%",
        f"- Temperature vs failure correlation: {temp_corr:.3f}",
        "",
        "## Failure rate by status",
        "",
        *[f"- {k}: {v:.2f}%" for k, v in status_rates.items()],
        "",
        "## Strongest correlations with target (absolute)",
        "",
        *[f"- {k}: {v:.3f}" for k, v in top_corr.items()],
        "",
        "## Diagrams",
        "",
        "- `01_target_distribution.png` — class imbalance",
        "- `02_failure_by_status.png` — failure rate per status",
        "- `03_failure_by_error_code.png` — failure rate per error code",
        "- `04_temperature_vs_failure.png` — temperature distribution/boxplot",
        "- `05_failure_by_temp_bin.png` — failure rate by temperature bin",
        "- `06_failure_by_hour.png` — failure rate by hour of day",
        "- `07_correlation_heatmap.png` — numeric feature correlations",
        "- `08_daily_trend.png` — daily failure rate vs mean temperature",
    ]
    path.write_text("\n".join(lines) + "\n")


def main() -> None:
    parser = argparse.ArgumentParser(description="Run VoltCare EDA and generate diagrams")
    parser.add_argument("--in", dest="inp", type=Path, default=Path("data/processed/borne_features.csv"))
    parser.add_argument("--figures", type=Path, default=Path("reports/figures"))
    parser.add_argument("--summary", type=Path, default=Path("reports/eda_summary.md"))
    args = parser.parse_args()

    df = pd.read_csv(args.inp, parse_dates=["timestamp"])
    args.figures.mkdir(parents=True, exist_ok=True)
    args.summary.parent.mkdir(parents=True, exist_ok=True)

    plot_target_distribution(df, args.figures)
    plot_failure_by_status(df, args.figures)
    plot_failure_by_error_code(df, args.figures)
    plot_temperature_vs_failure(df, args.figures)
    plot_failure_by_temp_bin(df, args.figures)
    plot_failure_by_hour(df, args.figures)
    plot_correlation_heatmap(df, args.figures)
    plot_daily_trend(df, args.figures)
    write_summary(df, args.summary)

    print(f"Rows: {len(df):,} · positive rate: {df['failure_next_24h'].mean():.2%}")
    print(f"Wrote 8 figures to {args.figures} and summary to {args.summary}")


if __name__ == "__main__":
    main()
