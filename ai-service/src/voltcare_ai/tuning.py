"""Hyperparameter tuning / time-series cross-validation of top candidates.

Each model's hyperparameters are tuned with expanding-window TimeSeriesSplit
inside the fit split, then tuned models are compared on the chronological
validation split (the most recent pre-test period). The best model/config by
validation PR-AUC is selected; the test split stays locked for final training.

Candidates are the top tree/boosting models from the validation benchmark:
LightGBM, CatBoost, XGBoost, HistGradientBoosting and Extra Trees.
"""

from __future__ import annotations

import argparse
import json
import time
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
import pandas as pd
from catboost import CatBoostClassifier
from scipy.special import expit
from lightgbm import LGBMClassifier
from sklearn.ensemble import ExtraTreesClassifier, HistGradientBoostingClassifier
from sklearn.metrics import (
    average_precision_score,
    brier_score_loss,
    f1_score,
    precision_score,
    recall_score,
    roc_auc_score,
)
from sklearn.model_selection import GridSearchCV, TimeSeriesSplit
from xgboost import XGBClassifier

META_COLS = ["timestamp", "station_id", "borne_id", "failure_next_24h"]
TARGET = "failure_next_24h"


def candidate_space(scale_pos_weight: float) -> dict[str, tuple[object, dict[str, list]]]:
    return {
        "LightGBM": (
            LGBMClassifier(
                subsample=0.8,
                colsample_bytree=0.8,
                class_weight="balanced",
                random_state=42,
                n_jobs=-1,
                verbose=-1,
            ),
            {
                "n_estimators": [300, 600],
                "learning_rate": [0.03, 0.08],
                "num_leaves": [15, 31],
                "min_child_samples": [20, 50],
            },
        ),
        "CatBoost": (
            CatBoostClassifier(
                auto_class_weights="Balanced",
                loss_function="Logloss",
                verbose=0,
                random_seed=42,
                thread_count=-1,
                allow_writing_files=False,
            ),
            {
                "iterations": [300, 600],
                "depth": [4, 6],
                "learning_rate": [0.03, 0.05],
                "l2_leaf_reg": [3.0, 10.0],
            },
        ),
        "XGBoost": (
            XGBClassifier(
                scale_pos_weight=scale_pos_weight,
                eval_metric="aucpr",
                tree_method="hist",
                subsample=0.8,
                colsample_bytree=0.8,
                random_state=42,
                n_jobs=-1,
            ),
            {
                "n_estimators": [300, 600],
                "max_depth": [3, 6],
                "learning_rate": [0.03, 0.08],
                "min_child_weight": [1, 5],
            },
        ),
        "HistGradientBoosting": (
            HistGradientBoostingClassifier(
                l2_regularization=1.0,
                class_weight="balanced",
                early_stopping=False,
                random_state=42,
            ),
            {
                "max_iter": [300, 600],
                "learning_rate": [0.03, 0.08],
                "max_leaf_nodes": [15, 31],
                "min_samples_leaf": [20, 50],
            },
        ),
        "Extra Trees": (
            ExtraTreesClassifier(
                class_weight="balanced_subsample",
                random_state=42,
                n_jobs=-1,
            ),
            {
                "n_estimators": [300, 600],
                "min_samples_leaf": [1, 5, 10],
                "max_features": ["sqrt", None],
            },
        ),
    }


def _proba(model, X: pd.DataFrame) -> np.ndarray:
    if hasattr(model, "predict_proba"):
        return model.predict_proba(X)[:, 1]
    return expit(model.decision_function(X))


def _metrics(y: pd.Series, proba: np.ndarray) -> dict[str, float]:
    pred = (proba >= 0.5).astype(int)
    return {
        "average_precision": round(float(average_precision_score(y, proba)), 4),
        "roc_auc": round(float(roc_auc_score(y, proba)), 4),
        "brier": round(float(brier_score_loss(y, proba)), 4),
        "precision@0.5": round(float(precision_score(y, pred, zero_division=0)), 4),
        "recall@0.5": round(float(recall_score(y, pred, zero_division=0)), 4),
        "f1@0.5": round(float(f1_score(y, pred, zero_division=0)), 4),
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="VoltCare hyperparameter tuning")
    parser.add_argument("--fit", dest="fit_path", type=Path, default=Path("data/processed/fit_selected.csv"))
    parser.add_argument("--val", dest="val_path", type=Path, default=Path("data/processed/val_selected.csv"))
    parser.add_argument("--out-dir", type=Path, default=Path("reports/tuning"))
    parser.add_argument("--n-splits", type=int, default=3)
    parser.add_argument("--best-params", type=Path, default=Path("data/processed/best_params.json"))
    args = parser.parse_args()

    fit_df = pd.read_csv(args.fit_path, parse_dates=["timestamp"]).sort_values("timestamp")
    val_df = pd.read_csv(args.val_path, parse_dates=["timestamp"]).sort_values("timestamp")
    feature_cols = [c for c in fit_df.columns if c not in META_COLS]
    X_fit, y_fit = fit_df[feature_cols], fit_df[TARGET]
    X_val, y_val = val_df[feature_cols], val_df[TARGET]

    print(f"Features: {len(feature_cols)} · fit rows: {len(X_fit):,} · val rows: {len(X_val):,}")
    print(f"TimeSeriesSplit folds: {args.n_splits} (expanding window inside fit split)")

    cv = TimeSeriesSplit(n_splits=args.n_splits)
    scale_pos_weight = float((y_fit == 0).sum()) / float((y_fit == 1).sum())
    results: list[dict] = []
    for name, (estimator, grid) in candidate_space(scale_pos_weight).items():
        n_combos = int(np.prod([len(v) for v in grid.values()]))
        print(f"\nTuning {name}: {n_combos} configs × {args.n_splits} folds")
        search = GridSearchCV(
            estimator=estimator,
            param_grid=grid,
            scoring={"average_precision": "average_precision", "roc_auc": "roc_auc"},
            refit="average_precision",
            cv=cv,
            n_jobs=1,
            return_train_score=False,
        )
        start = time.perf_counter()
        search.fit(X_fit, y_fit)
        elapsed = time.perf_counter() - start

        best_idx = search.best_index_
        cv_results = search.cv_results_
        cv_ap = float(cv_results["mean_test_average_precision"][best_idx])
        cv_ap_std = float(cv_results["std_test_average_precision"][best_idx])
        cv_roc = float(cv_results["mean_test_roc_auc"][best_idx])

        # Compare tuned models on the chronological validation split.
        val_proba = _proba(search.best_estimator_, X_val)
        val_metrics = _metrics(y_val, val_proba)

        row = {
            "model": name,
            "best_params": search.best_params_,
            "cv_pr_auc_mean": round(cv_ap, 4),
            "cv_pr_auc_std": round(cv_ap_std, 4),
            "cv_roc_auc_mean": round(cv_roc, 4),
            "val_average_precision": val_metrics["average_precision"],
            "val_roc_auc": val_metrics["roc_auc"],
            "val_brier": val_metrics["brier"],
            "val_precision@0.5": val_metrics["precision@0.5"],
            "val_recall@0.5": val_metrics["recall@0.5"],
            "val_f1@0.5": val_metrics["f1@0.5"],
            "tune_seconds": round(elapsed, 1),
        }
        results.append(row)
        print(
            f"  best CV PR-AUC={row['cv_pr_auc_mean']:.4f} ± {row['cv_pr_auc_std']:.4f} "
            f"ROC={row['cv_roc_auc_mean']:.4f} | val AP={row['val_average_precision']:.4f} "
            f"ROC={row['val_roc_auc']:.4f} | {elapsed:.1f}s"
        )
        print(f"  params: {search.best_params_}")

    table = pd.DataFrame(results).sort_values("val_average_precision", ascending=False)
    chosen = table.iloc[0]
    args.out_dir.mkdir(parents=True, exist_ok=True)
    table.to_csv(args.out_dir / "leaderboard.csv", index=False)
    (args.out_dir / "results.json").write_text(json.dumps(results, indent=2))

    # Save selected model + params for the final training stage.
    best_payload = {
        "model": chosen["model"],
        "params": chosen["best_params"],
        "selection_metric": "val_average_precision",
        "cv_pr_auc_mean": float(chosen["cv_pr_auc_mean"]),
        "cv_pr_auc_std": float(chosen["cv_pr_auc_std"]),
        "val_average_precision": float(chosen["val_average_precision"]),
        "val_roc_auc": float(chosen["val_roc_auc"]),
    }
    args.best_params.parent.mkdir(parents=True, exist_ok=True)
    args.best_params.write_text(json.dumps(best_payload, indent=2))

    # Bar chart: CV PR-AUC mean ± std vs outer validation PR-AUC.
    fig, ax = plt.subplots(figsize=(9, 4.5))
    x = np.arange(len(table))
    width = 0.38
    ax.bar(
        x - width / 2,
        table["cv_pr_auc_mean"],
        width,
        yerr=table["cv_pr_auc_std"],
        capsize=4,
        label="CV PR-AUC (mean ± std)",
        color="#4c72b0",
    )
    ax.bar(
        x + width / 2,
        table["val_average_precision"],
        width,
        label="Validation PR-AUC",
        color="#dd8452",
    )
    ax.set_xticks(x)
    ax.set_xticklabels(table["model"], rotation=15, ha="right")
    ax.set_ylabel("PR-AUC")
    ax.set_title("Hyperparameter tuning: CV vs validation PR-AUC")
    ax.legend()
    ax.grid(axis="y", alpha=0.3)
    fig.tight_layout()
    fig.savefig(args.out_dir / "cv_comparison.png", dpi=140, bbox_inches="tight")
    plt.close(fig)

    lines = [
        "# VoltCare hyperparameter tuning — leaderboard",
        "",
        f"Expanding-window TimeSeriesSplit ({args.n_splits} folds) inside fit split "
        f"({len(X_fit):,} rows) tunes each model; validation ({len(X_val):,} rows) "
        "compares the tuned models.",
        "Selection criterion: validation PR-AUC. Test split remains locked.",
        "",
        "| Model | CV PR-AUC (mean ± std) | CV ROC-AUC | Val PR-AUC | Val ROC-AUC | Val Brier | Val F1@0.5 | Tune time (s) | Best params |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |",
    ]
    for _, row in table.iterrows():
        params_str = ", ".join(f"{k}={v}" for k, v in row["best_params"].items())
        lines.append(
            f"| {row['model']} | {row['cv_pr_auc_mean']:.4f} ± {row['cv_pr_auc_std']:.4f} | "
            f"{row['cv_roc_auc_mean']:.4f} | {row['val_average_precision']:.4f} | "
            f"{row['val_roc_auc']:.4f} | {row['val_brier']:.4f} | {row['val_f1@0.5']:.4f} | "
            f"{row['tune_seconds']:.1f} | {params_str} |"
        )
    lines += ["", "![CV comparison](cv_comparison.png)"]
    (args.out_dir / "leaderboard.md").write_text("\n".join(lines) + "\n")

    print(f"\nSelected by validation PR-AUC: {chosen['model']}")
    print(f"Best params written to {args.best_params}")
    print(f"Wrote {args.out_dir}/leaderboard.md, leaderboard.csv, results.json, cv_comparison.png")


if __name__ == "__main__":
    main()
