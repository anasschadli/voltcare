"""Compare candidate models on the chronological validation split.

Candidates: linear baselines (Logistic Regression, Ridge), bagged trees
(Random Forest, Extra Trees) and boosted trees (HistGradientBoosting,
LightGBM, XGBoost, CatBoost).

Models are trained on the fit split and evaluated on the validation split only.
The locked test split is never read here.
Primary metric: PR-AUC (average precision) because only ~7% of rows are positive.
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
from lightgbm import LGBMClassifier
from sklearn.ensemble import (
    ExtraTreesClassifier,
    HistGradientBoostingClassifier,
    RandomForestClassifier,
)
from sklearn.linear_model import LogisticRegression, RidgeClassifier
from sklearn.metrics import (
    average_precision_score,
    brier_score_loss,
    f1_score,
    precision_recall_curve,
    precision_score,
    recall_score,
    roc_auc_score,
    roc_curve,
)
from scipy.special import expit
from xgboost import XGBClassifier

META_COLS = ["timestamp", "station_id", "borne_id", "failure_next_24h"]
TARGET = "failure_next_24h"


def build_candidates(scale_pos_weight: float) -> dict[str, object]:
    return {
        "Logistic Regression (L2)": LogisticRegression(
            max_iter=2000, class_weight="balanced", random_state=42
        ),
        "Ridge Classifier": RidgeClassifier(alpha=1.0, class_weight="balanced", random_state=42),
        "Random Forest": RandomForestClassifier(
            n_estimators=300,
            min_samples_leaf=5,
            class_weight="balanced_subsample",
            random_state=42,
            n_jobs=-1,
        ),
        "Extra Trees": ExtraTreesClassifier(
            n_estimators=300,
            min_samples_leaf=5,
            class_weight="balanced_subsample",
            random_state=42,
            n_jobs=-1,
        ),
        "HistGradientBoosting": HistGradientBoostingClassifier(
            max_iter=400,
            learning_rate=0.05,
            max_leaf_nodes=31,
            l2_regularization=1.0,
            class_weight="balanced",
            early_stopping=False,
            random_state=42,
        ),
        "LightGBM": LGBMClassifier(
            n_estimators=400,
            learning_rate=0.05,
            num_leaves=31,
            subsample=0.8,
            colsample_bytree=0.8,
            class_weight="balanced",
            random_state=42,
            n_jobs=-1,
            verbose=-1,
        ),
        "XGBoost": XGBClassifier(
            n_estimators=400,
            learning_rate=0.05,
            max_depth=6,
            subsample=0.8,
            colsample_bytree=0.8,
            scale_pos_weight=scale_pos_weight,
            eval_metric="aucpr",
            tree_method="hist",
            random_state=42,
            n_jobs=-1,
        ),
        "CatBoost": CatBoostClassifier(
            iterations=400,
            learning_rate=0.05,
            depth=6,
            auto_class_weights="Balanced",
            loss_function="Logloss",
            verbose=0,
            random_seed=42,
            thread_count=-1,
            allow_writing_files=False,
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
    parser = argparse.ArgumentParser(description="VoltCare model selection experiment")
    parser.add_argument("--fit", dest="fit_path", type=Path, default=Path("data/processed/fit_selected.csv"))
    parser.add_argument("--val", dest="val_path", type=Path, default=Path("data/processed/val_selected.csv"))
    parser.add_argument("--out-dir", type=Path, default=Path("reports/model_selection"))
    args = parser.parse_args()

    fit_df = pd.read_csv(args.fit_path, parse_dates=["timestamp"])
    val_df = pd.read_csv(args.val_path, parse_dates=["timestamp"])
    feature_cols = [c for c in fit_df.columns if c not in META_COLS]
    X_fit, y_fit = fit_df[feature_cols], fit_df[TARGET]
    X_val, y_val = val_df[feature_cols], val_df[TARGET]
    scale_pos_weight = float((y_fit == 0).sum()) / float((y_fit == 1).sum())

    print(f"Features: {len(feature_cols)} · fit rows: {len(X_fit):,} · val rows: {len(X_val):,}")
    print(f"Positive rate fit/val: {y_fit.mean():.3%} / {y_val.mean():.3%}")

    results: list[dict] = []
    curves: dict[str, dict] = {}
    for name, model in build_candidates(scale_pos_weight).items():
        start = time.perf_counter()
        model.fit(X_fit, y_fit)
        elapsed = time.perf_counter() - start
        proba = _proba(model, X_val)
        row = {
            "model": name,
            "fit_seconds": round(elapsed, 2),
            **_metrics(y_val, proba),
        }
        results.append(row)
        fpr, tpr, _ = roc_curve(y_val, proba)
        prec, rec, _ = precision_recall_curve(y_val, proba)
        curves[name] = {"fpr": fpr, "tpr": tpr, "precision": prec, "recall": rec}
        print(
            f"{name:26s} AP={row['average_precision']:.4f} "
            f"ROC={row['roc_auc']:.4f} F1={row['f1@0.5']:.4f} "
            f"time={elapsed:.1f}s"
        )

    table = pd.DataFrame(results).sort_values("average_precision", ascending=False)
    args.out_dir.mkdir(parents=True, exist_ok=True)
    table.to_csv(args.out_dir / "leaderboard.csv", index=False)
    (args.out_dir / "results.json").write_text(json.dumps(results, indent=2))

    # ROC + PR curve diagrams.
    fig, axes = plt.subplots(1, 2, figsize=(13, 5))
    for name, data in curves.items():
        axes[0].plot(data["fpr"], data["tpr"], label=name, linewidth=1.4)
        axes[1].plot(data["recall"], data["precision"], label=name, linewidth=1.4)
    axes[0].plot([0, 1], [0, 1], "k--", linewidth=1)
    axes[0].set_title("ROC curves — validation")
    axes[0].set_xlabel("False positive rate")
    axes[0].set_ylabel("True positive rate")
    axes[0].grid(alpha=0.3)
    axes[1].set_title("Precision-Recall curves — validation")
    axes[1].set_xlabel("Recall")
    axes[1].set_ylabel("Precision")
    axes[1].grid(alpha=0.3)
    axes[1].legend(fontsize=7)
    fig.tight_layout()
    fig.savefig(args.out_dir / "curves.png", dpi=140, bbox_inches="tight")
    plt.close(fig)

    # Markdown leaderboard.
    lines = [
        "# VoltCare model selection — validation leaderboard",
        "",
        f"Fit rows: {len(X_fit):,} · validation rows: {len(X_val):,} · features: {len(feature_cols)}",
        f"Positive rate fit/val: {y_fit.mean():.2%} / {y_val.mean():.2%}",
        "",
        "Models trained on fit split, evaluated on chronological validation split; test split locked.",
        "",
        "| Model | PR-AUC | ROC-AUC | Brier | Precision@0.5 | Recall@0.5 | F1@0.5 | Fit time (s) |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for _, row in table.iterrows():
        lines.append(
            f"| {row['model']} | {row['average_precision']:.4f} | {row['roc_auc']:.4f} | "
            f"{row['brier']:.4f} | {row['precision@0.5']:.4f} | {row['recall@0.5']:.4f} | "
            f"{row['f1@0.5']:.4f} | {row['fit_seconds']:.1f} |"
        )
    lines += ["", "![ROC and PR curves](curves.png)"]
    (args.out_dir / "leaderboard.md").write_text("\n".join(lines) + "\n")

    print("\nTop model by PR-AUC:", table.iloc[0]["model"])
    print(f"Wrote {args.out_dir}/leaderboard.md, leaderboard.csv, results.json, curves.png")


if __name__ == "__main__":
    main()
