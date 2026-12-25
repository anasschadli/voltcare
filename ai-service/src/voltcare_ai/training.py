"""Final model training and one-shot evaluation on the locked test split.

Uses the tuned model + parameters chosen by time-series CV. The preprocessing
pipeline is refit on fit+validation (all non-test data), the selected feature
list is reused from the selection stage, and the test split is evaluated once
for the final report.
"""

from __future__ import annotations

import argparse
import json
import platform
from pathlib import Path

import joblib
import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
import pandas as pd
from catboost import CatBoostClassifier
from lightgbm import LGBMClassifier
from scipy.special import expit
from sklearn.calibration import calibration_curve
from sklearn.ensemble import (
    ExtraTreesClassifier,
    HistGradientBoostingClassifier,
    RandomForestClassifier,
)
from sklearn.linear_model import LogisticRegression, RidgeClassifier
from sklearn.metrics import (
    average_precision_score,
    brier_score_loss,
    confusion_matrix,
    precision_recall_curve,
    precision_score,
    recall_score,
    f1_score,
    roc_auc_score,
    roc_curve,
)
from xgboost import XGBClassifier

from voltcare_ai.features import build_preprocessor

META_COLS = ["timestamp", "station_id", "borne_id", "failure_next_24h"]
TARGET = "failure_next_24h"


def build_model(name: str, params: dict, scale_pos_weight: float = 1.0):
    params = dict(params)
    if name == "Logistic Regression (L2)":
        return LogisticRegression(
            max_iter=2000, class_weight="balanced", random_state=42, **params
        )
    if name == "Ridge Classifier":
        return RidgeClassifier(class_weight="balanced", random_state=42, **params)
    if name == "Random Forest":
        return RandomForestClassifier(
            class_weight="balanced_subsample", random_state=42, n_jobs=-1, **params
        )
    if name == "Extra Trees":
        return ExtraTreesClassifier(
            class_weight="balanced_subsample", random_state=42, n_jobs=-1, **params
        )
    if name == "HistGradientBoosting":
        return HistGradientBoostingClassifier(
            class_weight="balanced",
            early_stopping=False,
            random_state=42,
            **params,
        )
    if name == "LightGBM":
        return LGBMClassifier(
            class_weight="balanced",
            random_state=42,
            n_jobs=-1,
            verbose=-1,
            **params,
        )
    if name == "XGBoost":
        return XGBClassifier(
            scale_pos_weight=scale_pos_weight,
            eval_metric="aucpr",
            tree_method="hist",
            random_state=42,
            n_jobs=-1,
            **params,
        )
    if name == "CatBoost":
        return CatBoostClassifier(
            auto_class_weights="Balanced",
            loss_function="Logloss",
            verbose=0,
            random_seed=42,
            thread_count=-1,
            allow_writing_files=False,
            **params,
        )
    raise ValueError(f"Unknown model: {name}")


def _proba(model, X: pd.DataFrame) -> np.ndarray:
    if hasattr(model, "predict_proba"):
        return model.predict_proba(X)[:, 1]
    return expit(model.decision_function(X))


def _threshold_metrics(y: pd.Series, proba: np.ndarray, threshold: float) -> dict:
    pred = (proba >= threshold).astype(int)
    tn, fp, fn, tp = confusion_matrix(y, pred, labels=[0, 1]).ravel()
    return {
        "threshold": threshold,
        "precision": round(float(precision_score(y, pred, zero_division=0)), 4),
        "recall": round(float(recall_score(y, pred, zero_division=0)), 4),
        "f1": round(float(f1_score(y, pred, zero_division=0)), 4),
        "confusion_matrix": {"tn": int(tn), "fp": int(fp), "fn": int(fn), "tp": int(tp)},
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="VoltCare final model training")
    parser.add_argument("--raw", type=Path, default=Path("data/processed/borne_features.csv"))
    parser.add_argument("--split-report", type=Path, default=Path("data/processed/feature_pipeline_report.json"))
    parser.add_argument("--selected", type=Path, default=Path("data/processed/selected_features.json"))
    parser.add_argument("--best-params", type=Path, default=Path("data/processed/best_params.json"))
    parser.add_argument("--out-dir", type=Path, default=Path("reports/final_model"))
    parser.add_argument("--model-out", type=Path, default=Path("models/voltcare_model.joblib"))
    args = parser.parse_args()

    raw = pd.read_csv(args.raw, parse_dates=["timestamp"]).sort_values(["timestamp", "borne_id"])
    split_report = json.loads(args.split_report.read_text())
    test_start = pd.Timestamp(split_report["split"]["test_start"])
    selected_features = json.loads(args.selected.read_text())
    best = json.loads(args.best_params.read_text())

    train_raw = raw[raw["timestamp"] < test_start].reset_index(drop=True)
    test_raw = raw[raw["timestamp"] >= test_start].reset_index(drop=True)
    print(
        f"Final train (fit+val): {len(train_raw):,} rows · locked test: {len(test_raw):,} rows "
        f"(test start {test_start})"
    )
    print(f"Model: {best['model']} {best['params']}")

    # Refit all learned preprocessing on all non-test data now that model
    # selection/tuning is complete; test is transformed once and never fitted.
    preprocessor = build_preprocessor()
    train_matrix = preprocessor.fit_transform(train_raw)
    test_matrix = preprocessor.transform(test_raw)
    all_names = list(preprocessor.named_steps["preprocess"].get_feature_names_out())
    missing = [f for f in selected_features if f not in all_names]
    if missing:
        raise ValueError(f"Selected features missing from preprocessor output: {missing}")
    selected_idx = [all_names.index(f) for f in selected_features]

    X_train = pd.DataFrame(train_matrix[:, selected_idx], columns=selected_features)
    X_test = pd.DataFrame(test_matrix[:, selected_idx], columns=selected_features)
    y_train = train_raw[TARGET].reset_index(drop=True)
    y_test = test_raw[TARGET].reset_index(drop=True)
    scale_pos_weight = float((y_train == 0).sum()) / float((y_train == 1).sum())

    model = build_model(best["model"], best["params"], scale_pos_weight=scale_pos_weight)
    model.fit(X_train, y_train)

    test_proba = _proba(model, X_test)
    test_metrics = {
        "rows": int(len(y_test)),
        "positive_rate": round(float(y_test.mean()), 4),
        "average_precision": round(float(average_precision_score(y_test, test_proba)), 4),
        "roc_auc": round(float(roc_auc_score(y_test, test_proba)), 4),
        "brier": round(float(brier_score_loss(y_test, test_proba)), 4),
        "at_0.5": _threshold_metrics(y_test, test_proba, 0.5),
        "risk_rule_0.7": _threshold_metrics(y_test, test_proba, 0.7),
    }
    print(
        f"Locked test: PR-AUC={test_metrics['average_precision']:.4f} "
        f"ROC-AUC={test_metrics['roc_auc']:.4f} Brier={test_metrics['brier']:.4f}"
    )
    print(f"  threshold 0.5: {test_metrics['at_0.5']}")
    print(f"  risk rule 0.7: {test_metrics['risk_rule_0.7']}")

    # Persist a single inference artifact bundle (preprocessor + selector + model).
    args.model_out.parent.mkdir(parents=True, exist_ok=True)
    artifact = {
        "preprocessor": preprocessor,
        "selected_features": selected_features,
        "selected_indices": selected_idx,
        "model": model,
        "model_name": best["model"],
        "params": best["params"],
        "test_start": str(test_start),
        "training_rows": int(len(train_raw)),
        "test_metrics": test_metrics,
        "python_version": platform.python_version(),
    }
    joblib.dump(artifact, args.model_out)

    # Diagrams: ROC, PR, calibration, coefficients/feature importance.
    args.out_dir.mkdir(parents=True, exist_ok=True)
    fig, axes = plt.subplots(2, 2, figsize=(12, 9))
    fpr, tpr, _ = roc_curve(y_test, test_proba)
    axes[0, 0].plot(fpr, tpr, color="#4c72b0", label=f"ROC-AUC = {test_metrics['roc_auc']:.4f}")
    axes[0, 0].plot([0, 1], [0, 1], "k--", linewidth=1)
    axes[0, 0].set_title("ROC curve — locked test")
    axes[0, 0].set_xlabel("False positive rate")
    axes[0, 0].set_ylabel("True positive rate")
    axes[0, 0].legend()
    axes[0, 0].grid(alpha=0.3)

    prec, rec, _ = precision_recall_curve(y_test, test_proba)
    axes[0, 1].plot(rec, prec, color="#dd8452", label=f"PR-AUC = {test_metrics['average_precision']:.4f}")
    axes[0, 1].set_title("Precision-Recall curve — locked test")
    axes[0, 1].set_xlabel("Recall")
    axes[0, 1].set_ylabel("Precision")
    axes[0, 1].legend()
    axes[0, 1].grid(alpha=0.3)

    prob_true, prob_pred = calibration_curve(y_test, test_proba, n_bins=10, strategy="quantile")
    axes[1, 0].plot(prob_pred, prob_true, marker="o", color="#55a868")
    axes[1, 0].plot([0, 1], [0, 1], "k--", linewidth=1)
    axes[1, 0].set_title("Calibration curve — locked test")
    axes[1, 0].set_xlabel("Mean predicted probability")
    axes[1, 0].set_ylabel("Fraction of positives")
    axes[1, 0].grid(alpha=0.3)

    if hasattr(model, "coef_"):
        coefs = pd.Series(np.ravel(model.coef_), index=selected_features).sort_values()
        colors = ["#c44e52" if v < 0 else "#4c72b0" for v in coefs.values]
        axes[1, 1].barh(coefs.index, coefs.values, color=colors)
        axes[1, 1].set_title("Model coefficients")
        axes[1, 1].tick_params(axis="y", labelsize=7)
    elif hasattr(model, "feature_importances_"):
        imps = pd.Series(model.feature_importances_, index=selected_features).sort_values()
        axes[1, 1].barh(imps.index, imps.values, color="#4c72b0")
        axes[1, 1].set_title("Feature importance")
        axes[1, 1].tick_params(axis="y", labelsize=7)
    else:
        axes[1, 1].text(0.5, 0.5, "No coefficients available", ha="center", va="center")
        axes[1, 1].set_axis_off()
    axes[1, 1].grid(axis="x", alpha=0.3)
    fig.tight_layout()
    fig.savefig(args.out_dir / "test_evaluation.png", dpi=140, bbox_inches="tight")
    plt.close(fig)

    report = {
        "model": best["model"],
        "params": best["params"],
        "selected_features": selected_features,
        "training_rows": int(len(train_raw)),
        "test_start": str(test_start),
        "locked_test_metrics": test_metrics,
        "artifact": str(args.model_out),
    }
    (args.out_dir / "metrics.json").write_text(json.dumps(report, indent=2))

    lines = [
        "# VoltCare final model report",
        "",
        f"- Model: `{best['model']}` with params `{best['params']}`",
        f"- Training rows (fit + validation): {len(train_raw):,}",
        f"- Selected features: {len(selected_features)}",
        f"- Locked test rows: {len(test_raw):,} (from {test_start})",
        "",
        "## Locked test metrics",
        "",
        "| Metric | Value |",
        "| --- | ---: |",
        f"| PR-AUC (average precision) | {test_metrics['average_precision']:.4f} |",
        f"| ROC-AUC | {test_metrics['roc_auc']:.4f} |",
        f"| Brier score | {test_metrics['brier']:.4f} |",
        f"| Precision @ 0.5 | {test_metrics['at_0.5']['precision']:.4f} |",
        f"| Recall @ 0.5 | {test_metrics['at_0.5']['recall']:.4f} |",
        f"| F1 @ 0.5 | {test_metrics['at_0.5']['f1']:.4f} |",
        f"| Precision @ 0.7 (risk rule) | {test_metrics['risk_rule_0.7']['precision']:.4f} |",
        f"| Recall @ 0.7 (risk rule) | {test_metrics['risk_rule_0.7']['recall']:.4f} |",
        f"| F1 @ 0.7 (risk rule) | {test_metrics['risk_rule_0.7']['f1']:.4f} |",
        "",
        "![Test evaluation](test_evaluation.png)",
        "",
        "Inference artifact: `models/voltcare_model.joblib` (preprocessor + selected feature indices + model).",
        "Note: class-weighted training improves imbalance recall but makes probabilities miscalibrated; "
        "the CDC's risk > 70 ticket rule should be calibrated (e.g. CalibratedClassifierCV or threshold tuned on validation) before production.",
    ]
    (args.out_dir / "training_report.md").write_text("\n".join(lines) + "\n")

    print(f"Saved model artifact: {args.model_out}")
    print(f"Wrote {args.out_dir}/metrics.json, training_report.md, test_evaluation.png")


if __name__ == "__main__":
    main()
