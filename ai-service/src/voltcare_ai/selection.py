"""Feature selection for the VoltCare fault-risk model.

Selection is tailored to the strongest model family (LightGBM):

1. Filter: drop constant features on the fit split.
2. Feature shuffling: fit LightGBM on the fit split and compute permutation
   importance (average precision) on the chronological validation split.
   The selector model never sees validation during fitting.
3. Redundancy filter: correlation computed on the fit split only; greedily
   drop features correlated >= threshold with a higher-ranked kept feature.
4. Subset size: refit LightGBM on the fit split for increasing top-k subsets
   and pick the k that maximizes validation average precision (tie-break
   ROC-AUC, then smaller k).

The test split is never read for selection or evaluation here; it is only
column-subsetted for later stages and remains locked for final evaluation.
Validation scores below are selection scores (optimistic); the locked test
split is the unbiased final estimate.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path

import numpy as np
import pandas as pd
from lightgbm import LGBMClassifier
from sklearn.feature_selection import VarianceThreshold
from sklearn.inspection import permutation_importance
from sklearn.metrics import average_precision_score, roc_auc_score

META_COLS = ["timestamp", "station_id", "borne_id", "failure_next_24h"]
TARGET = "failure_next_24h"


def _scores(model, X: pd.DataFrame, y: pd.Series) -> dict[str, float]:
    proba = model.predict_proba(X)[:, 1]
    return {
        "average_precision": round(float(average_precision_score(y, proba)), 4),
        "roc_auc": round(float(roc_auc_score(y, proba)), 4),
    }


def _fit_selector(X: pd.DataFrame, y: pd.Series, n_estimators: int = 300) -> LGBMClassifier:
    model = LGBMClassifier(
        n_estimators=n_estimators,
        learning_rate=0.05,
        num_leaves=31,
        min_child_samples=20,
        subsample=0.8,
        colsample_bytree=0.8,
        class_weight="balanced",
        random_state=42,
        n_jobs=-1,
        verbose=-1,
    )
    model.fit(X, y)
    return model


def main() -> None:
    parser = argparse.ArgumentParser(description="VoltCare feature selection")
    parser.add_argument("--fit", dest="fit_path", type=Path, default=Path("data/processed/fit_features.csv"))
    parser.add_argument("--val", dest="val_path", type=Path, default=Path("data/processed/val_features.csv"))
    parser.add_argument("--test", dest="test_path", type=Path, default=Path("data/processed/test_features.csv"))
    parser.add_argument("--out-dir", type=Path, default=Path("data/processed"))
    parser.add_argument("--corr-threshold", type=float, default=0.95)
    parser.add_argument("--min-features", type=int, default=5)
    parser.add_argument("--max-features", type=int, default=30)
    parser.add_argument("--n-repeats", type=int, default=5)
    args = parser.parse_args()

    fit_df = pd.read_csv(args.fit_path, parse_dates=["timestamp"]).sort_values("timestamp").reset_index(drop=True)
    val_df = pd.read_csv(args.val_path, parse_dates=["timestamp"]).sort_values("timestamp").reset_index(drop=True)
    test_df = pd.read_csv(args.test_path, parse_dates=["timestamp"])
    feature_cols = [c for c in fit_df.columns if c not in META_COLS]
    print(f"Input features: {len(feature_cols)}")

    y_fit = fit_df[TARGET]
    y_val = val_df[TARGET]

    # 1) Filter: drop constant features on the fit split only.
    vt = VarianceThreshold()
    vt.fit(fit_df[feature_cols])
    kept = [c for c, keep in zip(feature_cols, vt.get_support()) if keep]
    dropped_constant = sorted(set(feature_cols) - set(kept))

    # 2) Feature shuffling: selector fitted on fit, permutation importance on val.
    selector = _fit_selector(fit_df[kept], y_fit, n_estimators=400)
    gain = pd.Series(selector.feature_importances_, index=kept)
    perm = permutation_importance(
        selector,
        val_df[kept],
        y_val,
        scoring="average_precision",
        n_repeats=args.n_repeats,
        random_state=42,
        n_jobs=-1,
    )
    perm_mean = pd.Series(perm.importances_mean, index=kept)
    perm_std = pd.Series(perm.importances_std, index=kept)
    ranking_all = pd.DataFrame(
        {"gain": gain, "perm_mean": perm_mean, "perm_std": perm_std}
    ).sort_values(["perm_mean", "gain"], ascending=False)

    # 3) Correlation filter on fit split only; keep the higher-ranked feature.
    corr = fit_df[kept].corr().abs()
    dropped_correlated: list[dict] = []
    after_corr: list[str] = []
    for feature in ranking_all.index:
        if after_corr:
            duplicates = [k for k in after_corr if corr.loc[feature, k] >= args.corr_threshold]
            if duplicates:
                dropped_correlated.append(
                    {
                        "feature": feature,
                        "correlated_with": duplicates[0],
                        "abs_corr": round(float(corr.loc[feature, duplicates[0]]), 3),
                    }
                )
                continue
        after_corr.append(feature)
    ranking = ranking_all.loc[after_corr].copy()

    # 4) Subset size: evaluate increasing top-k subsets on validation.
    order = list(ranking.index)
    max_k = min(args.max_features, len(order))
    min_k = min(args.min_features, max_k)
    subset_curve: list[dict] = []
    best_k = min_k
    best_key = (-1.0, -1.0, 0)
    for k in range(min_k, max_k + 1):
        subset = order[:k]
        model_k = _fit_selector(fit_df[subset], y_fit)
        scores_k = _scores(model_k, val_df[subset], y_val)
        subset_curve.append({"k": k, **scores_k})
        key = (scores_k["average_precision"], scores_k["roc_auc"], -k)
        if key > best_key:
            best_key = key
            best_k = k

    selected = order[:best_k]
    selected = [c for c in feature_cols if c in set(selected)]  # original column order
    print(
        f"Dropped constant: {len(dropped_constant)} · dropped correlated: {len(dropped_correlated)} "
        f"· decorrelated candidates: {len(after_corr)} · best k: {best_k}"
    )

    # Reference validation scores: all variance-kept features vs selected subset.
    all_eval_model = _fit_selector(fit_df[kept], y_fit)
    baseline = _scores(all_eval_model, val_df[kept], y_val)
    selected_eval_model = _fit_selector(fit_df[selected], y_fit)
    selected_eval = _scores(selected_eval_model, val_df[selected], y_val)

    # Column-subset outputs only; test is not evaluated or transformed here.
    fit_out = fit_df[META_COLS + selected].copy()
    val_out = val_df[META_COLS + selected].copy()
    test_out = test_df[META_COLS + selected].copy()
    args.out_dir.mkdir(parents=True, exist_ok=True)
    fit_out_path = args.out_dir / "fit_selected.csv"
    val_out_path = args.out_dir / "val_selected.csv"
    test_out_path = args.out_dir / "test_selected.csv"
    fit_out.to_csv(fit_out_path, index=False)
    val_out.to_csv(val_out_path, index=False)
    test_out.to_csv(test_out_path, index=False)

    features_path = args.out_dir / "selected_features.json"
    features_path.write_text(json.dumps(selected, indent=2))

    ranking_out = ranking.reset_index().rename(columns={"index": "feature"})
    ranking_out["selected"] = ranking_out["feature"].isin(selected)
    ranking_out["dropped_correlated_with"] = ranking_out["feature"].map(
        {d["feature"]: d["correlated_with"] for d in dropped_correlated}
    )
    report = {
        "selector_model": "LightGBM",
        "input_features": len(feature_cols),
        "after_variance_filter": len(kept),
        "after_correlation_filter": len(after_corr),
        "selected_count": len(selected),
        "selected_features": selected,
        "dropped_constant": dropped_constant,
        "dropped_correlated": dropped_correlated,
        "corr_threshold": args.corr_threshold,
        "selection_criterion": "max validation average precision (tie-break ROC-AUC, smaller k)",
        "best_k": best_k,
        "validation_selection": {
            "rows": int(len(val_df)),
            "positive_rate": round(float(y_val.mean()), 4),
            "all_features": baseline,
            "selected_features": selected_eval,
            "note": "validation is used for selection; these scores are optimistic",
        },
        "subset_curve": subset_curve,
        "ranking": ranking_out.to_dict(orient="records"),
    }
    report_path = args.out_dir / "feature_selection_report.json"
    report_path.write_text(json.dumps(report, indent=2))

    print(f"Selected {len(selected)} features: {selected}")
    print(f"Selected validation:         {selected_eval}")
    print(f"Validation all features:     {baseline}")
    print(f"Wrote {fit_out_path}, {val_out_path}, {test_out_path}, {features_path}, {report_path}")


if __name__ == "__main__":
    main()
