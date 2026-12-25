"""Calibration selection and fixed-threshold evaluation on validation.

The CDC ticket rule uses a fixed risk threshold of 0.70. We compare
uncalibrated, sigmoid (Platt) and isotonic calibration on validation at that
fixed threshold (choosing by F1), using out-of-fold scores inside the fit
split so validation is not seen during calibration fitting.

The final artifact is then trained on all non-test data (fit + validation):
preprocessing refit there, base model refit, and if a calibrator is chosen it
is fitted from out-of-fold scores inside the non-test data. The locked test
split is evaluated once at the fixed 0.70 threshold.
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

from voltcare_ai.features import build_preprocessor
from voltcare_ai.training import build_model

META_COLS = ["timestamp", "station_id", "borne_id", "failure_next_24h"]
TARGET = "failure_next_24h"
CANDIDATE_METHODS = [None, "sigmoid", "isotonic"]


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


def oof_scores_for(model_name: str, params: dict, X: pd.DataFrame, y: pd.Series, spw: float, n_splits: int = 4):
    oof = np.full(len(X), np.nan)
    for train_idx, cal_idx in TimeSeriesSplit(n_splits=n_splits).split(X):
        fold_model = build_model(model_name, params, scale_pos_weight=spw)
        fold_model.fit(X.iloc[train_idx], y.iloc[train_idx])
        oof[cal_idx] = raw_score(fold_model, X.iloc[cal_idx])
    mask = ~np.isnan(oof)
    return oof[mask], y.to_numpy()[mask]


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
        "threshold": round(float(threshold), 2),
        "precision": round(float(precision_score(y, pred, zero_division=0)), 4),
        "recall": round(float(recall_score(y, pred, zero_division=0)), 4),
        "f1": round(float(f1_score(y, pred, zero_division=0)), 4),
        "flagged": int(pred.sum()),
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


def main() -> None:
    parser = argparse.ArgumentParser(description="VoltCare calibration selection and fixed-threshold evaluation")
    parser.add_argument("--fit", type=Path, default=Path("data/processed/fit_selected.csv"))
    parser.add_argument("--val", type=Path, default=Path("data/processed/val_selected.csv"))
    parser.add_argument("--raw", type=Path, default=Path("data/processed/borne_features.csv"))
    parser.add_argument("--split-report", type=Path, default=Path("data/processed/feature_pipeline_report.json"))
    parser.add_argument("--best-params", type=Path, default=Path("data/processed/best_params.json"))
    parser.add_argument("--threshold", type=float, default=0.70)
    parser.add_argument("--out-dir", type=Path, default=Path("reports/calibration"))
    parser.add_argument("--model-out", type=Path, default=Path("models/voltcare_model_calibrated.joblib"))
    parser.add_argument("--oof-splits", type=int, default=4)
    args = parser.parse_args()

    fit_df = pd.read_csv(args.fit, parse_dates=["timestamp"]).sort_values("timestamp")
    val_df = pd.read_csv(args.val, parse_dates=["timestamp"]).sort_values("timestamp")
    best = json.loads(args.best_params.read_text())
    feature_cols = [c for c in fit_df.columns if c not in META_COLS]
    X_fit, y_fit = fit_df[feature_cols], fit_df[TARGET]
    X_val, y_val = val_df[feature_cols], val_df[TARGET]
    spw_fit = float((y_fit == 0).sum()) / float((y_fit == 1).sum())
    print(f"Model: {best['model']} {best['params']} · fixed threshold {args.threshold:.2f}")

    # 1) Fit-only model + OOF calibrators to select calibration on validation.
    oof_fit_scores, oof_fit_y = oof_scores_for(
        best["model"], best["params"], X_fit, y_fit, spw_fit, args.oof_splits
    )
    base_fit_only = build_model(best["model"], best["params"], scale_pos_weight=spw_fit)
    base_fit_only.fit(X_fit, y_fit)

    method_results: dict[str, dict] = {}
    calibrators_fit: dict[str, object] = {}
    for method in CANDIDATE_METHODS:
        label = "uncalibrated" if method is None else method
        calibrator = fit_calibrator(method, oof_fit_scores, oof_fit_y) if method else None
        calibrators_fit[label] = calibrator
        val_proba = calibrated_proba(base_fit_only, method, calibrator, X_val)
        metrics = probability_metrics(y_val, val_proba)
        at_t = threshold_metrics(y_val, val_proba, args.threshold)
        method_results[label] = {**metrics, "at_threshold": at_t}
        print(f"Val {label:12s}: F1@{args.threshold:.2f}={at_t['f1']:.4f} "
              f"P={at_t['precision']:.4f} R={at_t['recall']:.4f} Brier={metrics['brier']:.4f}")

    # Choose by F1 at the fixed threshold, tie-break precision then lower Brier.
    chosen_label = max(
        method_results,
        key=lambda k: (
            method_results[k]["at_threshold"]["f1"],
            method_results[k]["at_threshold"]["precision"],
            -method_results[k]["brier"],
        ),
    )
    chosen_method = None if chosen_label == "uncalibrated" else chosen_label
    print(f"Chosen calibration at fixed threshold: {chosen_label}")

    # 2) Final artifact: train on all non-test data (fit + validation).
    raw = pd.read_csv(args.raw, parse_dates=["timestamp"]).sort_values(["timestamp", "borne_id"])
    split_report = json.loads(args.split_report.read_text())
    test_start = pd.Timestamp(split_report["split"]["test_start"])
    train_raw = raw[raw["timestamp"] < test_start].reset_index(drop=True)
    test_raw = raw[raw["timestamp"] >= test_start].reset_index(drop=True)

    preprocessor = build_preprocessor()
    train_matrix = preprocessor.fit_transform(train_raw)
    test_matrix = preprocessor.transform(test_raw)
    all_names = list(preprocessor.named_steps["preprocess"].get_feature_names_out())
    missing = [f for f in feature_cols if f not in all_names]
    if missing:
        raise ValueError(f"Selected features missing from preprocessor output: {missing}")
    selected_idx = [all_names.index(f) for f in feature_cols]
    X_train_all = pd.DataFrame(train_matrix[:, selected_idx], columns=feature_cols)
    X_test = pd.DataFrame(test_matrix[:, selected_idx], columns=feature_cols)
    y_train_all = train_raw[TARGET].reset_index(drop=True)
    y_test = test_raw[TARGET].reset_index(drop=True)
    spw_all = float((y_train_all == 0).sum()) / float((y_train_all == 1).sum())

    final_calibrator = None
    if chosen_method is not None:
        oof_scores, oof_y = oof_scores_for(
            best["model"], best["params"], X_train_all, y_train_all, spw_all, args.oof_splits
        )
        final_calibrator = fit_calibrator(chosen_method, oof_scores, oof_y)

    final_model = build_model(best["model"], best["params"], scale_pos_weight=spw_all)
    final_model.fit(X_train_all, y_train_all)
    print(f"Final artifact trained on {len(X_train_all):,} non-test rows (fit+val)")

    # 3) Locked test: one evaluation at the fixed threshold.
    test_proba = calibrated_proba(final_model, chosen_method, final_calibrator, X_test)
    test_prob_metrics = probability_metrics(y_test, test_proba)
    test_at_fixed = threshold_metrics(y_test, test_proba, args.threshold)
    test_at_04 = threshold_metrics(y_test, test_proba, 0.40)
    test_at_05 = threshold_metrics(y_test, test_proba, 0.50)
    print(f"Locked test evaluation: {test_prob_metrics}")
    print(f"  @ {args.threshold:.2f}: {test_at_fixed}")
    print(f"  @ 0.40: {test_at_04}")

    artifact = {
        "preprocessor": preprocessor,
        "selected_features": feature_cols,
        "selected_indices": selected_idx,
        "model": final_model,
        "calibration_method": chosen_method,
        "calibrator": final_calibrator,
        "threshold": args.threshold,
        "model_name": best["model"],
        "params": best["params"],
        "training_rows": int(len(X_train_all)),
        "validation_calibration_results": method_results,
        "locked_test_metrics": {
            "probability": test_prob_metrics,
            "at_threshold": test_at_fixed,
        },
    }
    args.model_out.parent.mkdir(parents=True, exist_ok=True)
    joblib.dump(artifact, args.model_out)

    # Plots.
    args.out_dir.mkdir(parents=True, exist_ok=True)
    fig, axes = plt.subplots(2, 2, figsize=(12, 9))
    for method in CANDIDATE_METHODS:
        label = "uncalibrated" if method is None else method
        proba = calibrated_proba(base_fit_only, method, calibrators_fit[label], X_val)
        prob_true, prob_pred = calibration_curve(y_val, proba, n_bins=10, strategy="quantile")
        axes[0, 0].plot(prob_pred, prob_true, marker="o", label=label)
    axes[0, 0].plot([0, 1], [0, 1], "k--", linewidth=1)
    axes[0, 0].set_title("Validation calibration curves")
    axes[0, 0].set_xlabel("Mean predicted probability")
    axes[0, 0].set_ylabel("Fraction of positives")
    axes[0, 0].legend()
    axes[0, 0].grid(alpha=0.3)

    val_proba_chosen = calibrated_proba(base_fit_only, chosen_method, calibrators_fit[chosen_label], X_val)
    thresholds = np.linspace(0.01, 0.99, 99)
    axes[0, 1].plot(thresholds, [precision_score(y_val, val_proba_chosen >= t, zero_division=0) for t in thresholds], label="Precision")
    axes[0, 1].plot(thresholds, [recall_score(y_val, val_proba_chosen >= t, zero_division=0) for t in thresholds], label="Recall")
    axes[0, 1].plot(thresholds, [f1_score(y_val, val_proba_chosen >= t, zero_division=0) for t in thresholds], label="F1")
    axes[0, 1].axvline(args.threshold, color="k", linestyle="--", label=f"fixed={args.threshold:.2f}")
    axes[0, 1].set_title("Validation threshold curves")
    axes[0, 1].set_xlabel("Threshold")
    axes[0, 1].legend()
    axes[0, 1].grid(alpha=0.3)

    for label, method, cal in [
        ("uncalibrated", None, None),
        (chosen_label, chosen_method, final_calibrator),
    ]:
        proba = calibrated_proba(final_model, method, cal, X_test)
        prob_true, prob_pred = calibration_curve(y_test, proba, n_bins=10, strategy="quantile")
        axes[1, 0].plot(prob_pred, prob_true, marker="o", label=label)
    axes[1, 0].plot([0, 1], [0, 1], "k--", linewidth=1)
    axes[1, 0].set_title("Locked test calibration curves")
    axes[1, 0].set_xlabel("Mean predicted probability")
    axes[1, 0].set_ylabel("Fraction of positives")
    axes[1, 0].legend()
    axes[1, 0].grid(alpha=0.3)

    prec, rec, _ = precision_recall_curve(y_test, test_proba)
    axes[1, 1].plot(rec, prec, color="#dd8452", label=f"AP = {test_prob_metrics['average_precision']:.4f}")
    axes[1, 1].set_title("Locked test precision-recall")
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
        "fixed_threshold": args.threshold,
        "calibration_method_chosen": chosen_label,
        "selection_criterion": f"max F1 at fixed threshold {args.threshold:.2f} on validation",
        "validation_calibration_candidates": method_results,
        "final_training_rows": int(len(X_train_all)),
        "locked_test_probability_metrics": test_prob_metrics,
        "locked_test_at_threshold": test_at_fixed,
        "locked_test_at_0.4": test_at_04,
        "locked_test_at_0.5": test_at_05,
        "artifact": str(args.model_out),
    }
    (args.out_dir / "metrics.json").write_text(json.dumps(report, indent=2))

    lines = [
        "# VoltCare calibration and fixed-threshold evaluation",
        "",
        f"- Model: `{best['model']}` {best['params']}",
        f"- Fixed CDC threshold: **{args.threshold:.2f}**",
        f"- Calibration chosen on validation (max F1 at fixed threshold): **{chosen_label}**",
        f"- Final artifact trained on all non-test data: {len(X_train_all):,} rows (fit + validation)",
        "- Test split evaluated once (no censoring: simulation generated an extra horizon day for labels)",
        "",
        "## Validation calibration candidates",
        "",
        "| Calibration | PR-AUC | ROC-AUC | Brier | Log loss | ECE | Precision@0.7 | Recall@0.7 | F1@0.7 |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for label, m in method_results.items():
        t = m["at_threshold"]
        lines.append(
            f"| {label} | {m['average_precision']:.4f} | {m['roc_auc']:.4f} | {m['brier']:.4f} | "
            f"{m['log_loss']:.4f} | {m['ece_10']:.4f} | {t['precision']:.4f} | {t['recall']:.4f} | {t['f1']:.4f} |"
        )
    lines += [
        "",
        "## Locked test evaluation (single pass)",
        "",
        f"- PR-AUC: {test_prob_metrics['average_precision']:.4f}",
        f"- ROC-AUC: {test_prob_metrics['roc_auc']:.4f}",
        f"- Brier: {test_prob_metrics['brier']:.4f}",
        f"- Log loss: {test_prob_metrics['log_loss']:.4f}",
        f"- ECE: {test_prob_metrics['ece_10']:.4f}",
        "",
        "| Threshold | Flagged | Precision | Recall | F1 |",
        "| ---: | ---: | ---: | ---: | ---: |",
        f"| {args.threshold:.2f} (CDC fixed) | {test_at_fixed['flagged']} | {test_at_fixed['precision']:.4f} | {test_at_fixed['recall']:.4f} | {test_at_fixed['f1']:.4f} |",
        f"| 0.50 | {test_at_05['flagged']} | {test_at_05['precision']:.4f} | {test_at_05['recall']:.4f} | {test_at_05['f1']:.4f} |",
        f"| 0.40 | {test_at_04['flagged']} | {test_at_04['precision']:.4f} | {test_at_04['recall']:.4f} | {test_at_04['f1']:.4f} |",
        "",
        "![Calibration and threshold](calibration_threshold.png)",
        "",
        f"Artifact: `{args.model_out}` (preprocessor fit on all non-test data + model + calibrator + fixed threshold).",
    ]
    (args.out_dir / "report.md").write_text("\n".join(lines) + "\n")
    print(f"Saved artifact: {args.model_out}")
    print(f"Wrote {args.out_dir}/report.md, metrics.json, calibration_threshold.png")


if __name__ == "__main__":
    main()
