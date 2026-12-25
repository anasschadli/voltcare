"""Probability calibration and decision-threshold tuning on validation.

The base model is trained on the fit split; calibration is fit from
time-series out-of-fold scores inside the fit split (never on validation),
so the validation split remains clean for choosing the calibrator and tuning
the decision threshold. The locked test split is evaluated once at the end.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path

import joblib
import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np
import pandas as pd
from scipy.special import expit, logit
from sklearn.calibration import calibration_curve
from sklearn.isotonic import IsotonicRegression
from sklearn.linear_model import LogisticRegression
from sklearn.metrics import (
    average_precision_score,
    brier_score_loss,
    confusion_matrix,
    f1_score,
    log_loss,
    precision_recall_curve,
    precision_score,
    recall_score,
    roc_auc_score,
)
from sklearn.model_selection import TimeSeriesSplit

from voltcare_ai.training import build_model

META_COLS = ["timestamp", "station_id", "borne_id", "failure_next_24h"]
TARGET = "failure_next_24h"


def raw_score(model, X: pd.DataFrame) -> np.ndarray:
    if hasattr(model, "decision_function"):
        return np.asarray(model.decision_function(X)).ravel()
    proba = np.clip(model.predict_proba(X)[:, 1], 1e-6, 1 - 1e-6)
    return logit(proba)


def fit_calibrator(method: str, scores: np.ndarray, y: np.ndarray):
    if method == "sigmoid":
        calibrator = LogisticRegression(alpha=1e-6, solver="lbfgs", max_iter=1000)
        calibrator.fit(scores.reshape(-1, 1), y)
        return calibrator
    if method == "isotonic":
        calibrator = IsotonicRegression(out_of_bounds="clip", y_min=0.0, y_max=1.0)
        calibrator.fit(scores, y)
        return calibrator
    raise ValueError(f"Unknown calibration method: {method}")


def calibrated_proba(base_model, method: str | None, calibrator, X: pd.DataFrame) -> np.ndarray:
    if method is None:
        if hasattr(base_model, "predict_proba"):
            return base_model.predict_proba(X)[:, 1]
        return expit(raw_score(base_model, X))
    scores = raw_score(base_model, X)
    if method == "sigmoid":
        return calibrator.predict_proba(scores.reshape(-1, 1))[:, 1]
    return np.asarray(calibrator.predict(scores))


def ece(y: pd.Series, proba: np.ndarray, n_bins: int = 10) -> float:
    edges = np.linspace(0.0, 1.0, n_bins + 1)
    ids = np.clip(np.digitize(proba, edges[1:-1]), 0, n_bins - 1)
    total = 0.0
    for b in range(n_bins):
        mask = ids == b
        if mask.any():
            total += mask.mean() * abs(float(proba[mask].mean()) - float(y.to_numpy()[mask].mean()))
    return round(float(total), 4)


def threshold_metrics(y: pd.Series, proba: np.ndarray, threshold: float) -> dict:
    pred = (proba >= threshold).astype(int)
    tn, fp, fn, tp = confusion_matrix(y, pred, labels=[0, 1]).ravel()
    return {
        "threshold": round(float(threshold), 3),
        "precision": round(float(precision_score(y, pred, zero_division=0)), 4),
        "recall": round(float(recall_score(y, pred, zero_division=0)), 4),
        "f1": round(float(f1_score(y, pred, zero_division=0)), 4),
        "confusion_matrix": {"tn": int(tn), "fp": int(fp), "fn": int(fn), "tp": int(tp)},
    }


def probability_metrics(y: pd.Series, proba: np.ndarray) -> dict:
    return {
        "average_precision": round(float(average_precision_score(y, proba)), 4),
        "roc_auc": round(float(roc_auc_score(y, proba)), 4),
        "brier": round(float(brier_score_loss(y, proba)), 4),
        "log_loss": round(float(log_loss(y, proba, labels=[0, 1])), 4),
        "ece_10": ece(y, proba),
    }


def tune_threshold(y: pd.Series, proba: np.ndarray) -> float:
    thresholds = np.round(np.arange(0.01, 0.991, 0.01), 2)
    f1s = [f1_score(y, (proba >= t).astype(int), zero_division=0) for t in thresholds]
    return float(thresholds[int(np.argmax(f1s))])


def main() -> None:
    parser = argparse.ArgumentParser(description="VoltCare probability calibration and threshold tuning")
    parser.add_argument("--fit", type=Path, default=Path("data/processed/fit_selected.csv"))
    parser.add_argument("--val", type=Path, default=Path("data/processed/val_selected.csv"))
    parser.add_argument("--test", type=Path, default=Path("data/processed/test_selected.csv"))
    parser.add_argument("--best-params", type=Path, default=Path("data/processed/best_params.json"))
    parser.add_argument("--preprocessor", type=Path, default=Path("models/preprocessor.joblib"))
    parser.add_argument("--out-dir", type=Path, default=Path("reports/calibration"))
    parser.add_argument("--model-out", type=Path, default=Path("models/voltcare_model_calibrated.joblib"))
    parser.add_argument("--oof-splits", type=int, default=4)
    args = parser.parse_args()

    fit_df = pd.read_csv(args.fit, parse_dates=["timestamp"]).sort_values("timestamp")
    val_df = pd.read_csv(args.val, parse_dates=["timestamp"]).sort_values("timestamp")
    test_df = pd.read_csv(args.test, parse_dates=["timestamp"]).sort_values("timestamp")
    best = json.loads(args.best_params.read_text())
    feature_cols = [c for c in fit_df.columns if c not in META_COLS]
    X_fit, y_fit = fit_df[feature_cols], fit_df[TARGET]
    X_val, y_val = val_df[feature_cols], val_df[TARGET]
    X_test, y_test = test_df[feature_cols], test_df[TARGET]
    scale_pos_weight = float((y_fit == 0).sum()) / float((y_fit == 1).sum())
    print(f"Model: {best['model']} {best['params']}")
    print(f"Fit {len(X_fit):,} · Val {len(X_val):,} · Test {len(X_test):,}")

    # Out-of-fold scores inside fit only -> calibrator never sees validation/test.
    tscv = TimeSeriesSplit(n_splits=args.oof_splits)
    oof = np.full(len(X_fit), np.nan)
    for train_idx, cal_idx in tscv.split(X_fit):
        fold_model = build_model(best["model"], best["params"], scale_pos_weight=scale_pos_weight)
        fold_model.fit(X_fit.iloc[train_idx], y_fit.iloc[train_idx])
        oof[cal_idx] = raw_score(fold_model, X_fit.iloc[cal_idx])
    oof_mask = ~np.isnan(oof)
    oof_scores, oof_y = oof[oof_mask], y_fit.to_numpy()[oof_mask]
    print(f"OOF calibration rows: {len(oof_scores):,} (TimeSeriesSplit {args.oof_splits})")

    base_model = build_model(best["model"], best["params"], scale_pos_weight=scale_pos_weight)
    base_model.fit(X_fit, y_fit)

    calibrators: dict[str, object] = {}
    method_results: dict[str, dict] = {}
    for method in [None, "sigmoid", "isotonic"]:
        label = "uncalibrated" if method is None else method
        calibrator = fit_calibrator(method, oof_scores, oof_y) if method else None
        calibrators[label] = calibrator
        val_proba = calibrated_proba(base_model, method, calibrator, X_val)
        method_results[label] = probability_metrics(y_val, val_proba)
        print(f"Val {label:12s}: {method_results[label]}")
    chosen_label = min(method_results, key=lambda k: method_results[k]["brier"])
    chosen_method = None if chosen_label == "uncalibrated" else chosen_label
    chosen_calibrator = calibrators[chosen_label]
    print(f"Chosen calibration on validation (lowest Brier): {chosen_label}")

    val_proba = calibrated_proba(base_model, chosen_method, chosen_calibrator, X_val)
    tuned_threshold = tune_threshold(y_val, val_proba)
    val_at_tuned = threshold_metrics(y_val, val_proba, tuned_threshold)
    print(f"Tuned threshold on validation (best F1): {tuned_threshold:.2f} -> {val_at_tuned}")

    # Locked test: evaluate once with the chosen calibrator and threshold.
    test_proba = calibrated_proba(base_model, chosen_method, chosen_calibrator, X_test)
    test_proba_metrics = probability_metrics(y_test, test_proba)
    test_at_tuned = threshold_metrics(y_test, test_proba, tuned_threshold)
    test_at_05 = threshold_metrics(y_test, test_proba, 0.5)
    test_at_07 = threshold_metrics(y_test, test_proba, 0.7)
    print(f"Locked test calibrated: {test_proba_metrics}")
    print(f"  @ tuned {tuned_threshold:.2f}: {test_at_tuned}")
    print(f"  @ 0.5: {test_at_05}")
    print(f"  @ 0.7: {test_at_07}")

    # Save artifact bundle: preprocessor fit on fit + base model + calibrator + threshold.
    preprocessor = joblib.load(args.preprocessor)
    selected_features = list(feature_cols)
    all_names = list(preprocessor.named_steps["preprocess"].get_feature_names_out())
    selected_idx = [all_names.index(f) for f in selected_features]
    artifact = {
        "preprocessor": preprocessor,
        "selected_features": selected_features,
        "selected_indices": selected_idx,
        "model": base_model,
        "calibration_method": chosen_method,
        "calibrator": chosen_calibrator,
        "threshold": tuned_threshold,
        "model_name": best["model"],
        "params": best["params"],
        "training_rows": int(len(X_fit)),
        "validation_rows": int(len(X_val)),
        "val_metrics": method_results,
        "tuned_threshold_val_metrics": val_at_tuned,
    }
    args.model_out.parent.mkdir(parents=True, exist_ok=True)
    joblib.dump(artifact, args.model_out)

    # Plots: calibration before/after on validation, threshold curve on validation,
    # and locked-test calibration/PR curves.
    args.out_dir.mkdir(parents=True, exist_ok=True)
    fig, axes = plt.subplots(2, 2, figsize=(12, 9))
    for label, method in [("uncalibrated", None), ("sigmoid", "sigmoid"), ("isotonic", "isotonic")]:
        proba = calibrated_proba(base_model, method, calibrators[label], X_val)
        prob_true, prob_pred = calibration_curve(y_val, proba, n_bins=10, strategy="quantile")
        axes[0, 0].plot(prob_pred, prob_true, marker="o", label=label)
    axes[0, 0].plot([0, 1], [0, 1], "k--", linewidth=1)
    axes[0, 0].set_title("Validation calibration curves")
    axes[0, 0].set_xlabel("Mean predicted probability")
    axes[0, 0].set_ylabel("Fraction of positives")
    axes[0, 0].legend()
    axes[0, 0].grid(alpha=0.3)

    thresholds = np.linspace(0.01, 0.99, 99)
    precisions = [precision_score(y_val, val_proba >= t, zero_division=0) for t in thresholds]
    recalls = [recall_score(y_val, val_proba >= t, zero_division=0) for t in thresholds]
    f1s = [f1_score(y_val, val_proba >= t, zero_division=0) for t in thresholds]
    axes[0, 1].plot(thresholds, precisions, label="Precision")
    axes[0, 1].plot(thresholds, recalls, label="Recall")
    axes[0, 1].plot(thresholds, f1s, label="F1")
    axes[0, 1].axvline(tuned_threshold, color="k", linestyle="--", label=f"tuned={tuned_threshold:.2f}")
    axes[0, 1].set_title("Validation threshold tuning")
    axes[0, 1].set_xlabel("Threshold")
    axes[0, 1].legend()
    axes[0, 1].grid(alpha=0.3)

    for label, method, cal in [
        ("uncalibrated", None, None),
        (chosen_label, chosen_method, chosen_calibrator),
    ]:
        proba = calibrated_proba(base_model, method, cal, X_test)
        prob_true, prob_pred = calibration_curve(y_test, proba, n_bins=10, strategy="quantile")
        axes[1, 0].plot(prob_pred, prob_true, marker="o", label=label)
    axes[1, 0].plot([0, 1], [0, 1], "k--", linewidth=1)
    axes[1, 0].set_title("Locked test calibration curves")
    axes[1, 0].set_xlabel("Mean predicted probability")
    axes[1, 0].set_ylabel("Fraction of positives")
    axes[1, 0].legend()
    axes[1, 0].grid(alpha=0.3)

    prec, rec, _ = precision_recall_curve(y_test, test_proba)
    axes[1, 1].plot(rec, prec, color="#dd8452", label=f"AP = {test_proba_metrics['average_precision']:.4f}")
    axes[1, 1].set_title("Locked test precision-recall (calibrated)")
    axes[1, 1].set_xlabel("Recall")
    axes[1, 1].set_ylabel("Precision")
    axes[1, 1].legend()
    axes[1, 1].grid(alpha=0.3)
    fig.tight_layout()
    fig.savefig(args.out_dir / "calibration_threshold.png", dpi=140, bbox_inches="tight")
    plt.close(fig)

    report = {
        "model": best["model"],
        "params": best["params"],
        "calibration_method_chosen": chosen_label,
        "selection_criterion": "lowest Brier score on validation",
        "validation_calibration_candidates": method_results,
        "tuned_threshold": tuned_threshold,
        "threshold_criterion": "max F1 on validation",
        "validation_at_tuned_threshold": val_at_tuned,
        "locked_test_probability_metrics": test_proba_metrics,
        "locked_test_at_tuned_threshold": test_at_tuned,
        "locked_test_at_0.5": test_at_05,
        "locked_test_at_0.7_risk_rule": test_at_07,
        "artifact": str(args.model_out),
    }
    (args.out_dir / "metrics.json").write_text(json.dumps(report, indent=2))

    lines = [
        "# VoltCare calibration and threshold tuning",
        "",
        f"- Model: `{best['model']}` {best['params']}",
        f"- Calibration chosen on validation (Brier): **{chosen_label}**",
        f"- Tuned threshold on validation (max F1): **{tuned_threshold:.2f}**",
        "",
        "## Validation probability metrics",
        "",
        "| Calibration | PR-AUC | ROC-AUC | Brier | Log loss | ECE |",
        "| --- | ---: | ---: | ---: | ---: | ---: |",
    ]
    for label, m in method_results.items():
        lines.append(
            f"| {label} | {m['average_precision']:.4f} | {m['roc_auc']:.4f} | "
            f"{m['brier']:.4f} | {m['log_loss']:.4f} | {m['ece_10']:.4f} |"
        )
    lines += [
        "",
        "## Locked test evaluation (single pass)",
        "",
        f"- PR-AUC: {test_proba_metrics['average_precision']:.4f}",
        f"- ROC-AUC: {test_proba_metrics['roc_auc']:.4f}",
        f"- Brier: {test_proba_metrics['brier']:.4f}",
        f"- Log loss: {test_proba_metrics['log_loss']:.4f}",
        f"- ECE: {test_proba_metrics['ece_10']:.4f}",
        "",
        "| Threshold | Precision | Recall | F1 |",
        "| ---: | ---: | ---: | ---: |",
        f"| tuned {tuned_threshold:.2f} | {test_at_tuned['precision']:.4f} | {test_at_tuned['recall']:.4f} | {test_at_tuned['f1']:.4f} |",
        f"| 0.50 | {test_at_05['precision']:.4f} | {test_at_05['recall']:.4f} | {test_at_05['f1']:.4f} |",
        f"| 0.70 (risk rule) | {test_at_07['precision']:.4f} | {test_at_07['recall']:.4f} | {test_at_07['f1']:.4f} |",
        "",
        "![Calibration and threshold](calibration_threshold.png)",
        "",
        f"Artifact: `{args.model_out}` (preprocessor + model + calibrator + threshold).",
    ]
    (args.out_dir / "report.md").write_text("\n".join(lines) + "\n")
    print(f"Saved calibrated artifact: {args.model_out}")
    print(f"Wrote {args.out_dir}/report.md, metrics.json, calibration_threshold.png")


if __name__ == "__main__":
    main()
