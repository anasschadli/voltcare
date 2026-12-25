"""Feature selection for VoltCare fault-risk model.

Hybrid approach suited to a tabular, imbalanced classification problem:
1. Filter: drop constant features (fit on inner training slice).
2. Embedded: Random Forest impurity importance on an inner chronological train
   slice carved from the fit split.
3. Feature shuffling: permutation importance on an inner chronological
   selection slice (average precision, appropriate for the 6.7% positive rate).
4. Redundancy filter: correlation computed on the inner train slice only;
   greedily drop features correlated >= threshold with an already-kept
   higher-ranked feature, then keep top features until they cover the
   configured share of positive permutation importance.

The outer validation split is untouched during selection and used only to
compare all features vs selected features. The test split is never used for
selection or evaluation here — it is only column-subsetted for later stages.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path

import numpy as np
import pandas as pd
from sklearn.ensemble import RandomForestClassifier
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


def _fit_model(X: pd.DataFrame, y: pd.Series) -> RandomForestClassifier:
    model = RandomForestClassifier(
        n_estimators=300,
        min_samples_leaf=5,
        class_weight="balanced_subsample",
        random_state=42,
        n_jobs=-1,
    )
    model.fit(X, y)
    return model


def main() -> None:
    parser = argparse.ArgumentParser(description="VoltCare feature selection")
    parser.add_argument("--fit", dest="fit_path", type=Path, default=Path("data/processed/fit_features.csv"))
    parser.add_argument("--val", dest="val_path", type=Path, default=Path("data/processed/val_features.csv"))
    parser.add_argument("--test", dest="test_path", type=Path, default=Path("data/processed/test_features.csv"))
    parser.add_argument("--out-dir", type=Path, default=Path("data/processed"))
    parser.add_argument("--inner-val-fraction", type=float, default=0.15)
    parser.add_argument("--corr-threshold", type=float, default=0.95)
    parser.add_argument("--coverage", type=float, default=0.95)
    parser.add_argument("--min-features", type=int, default=8)
    parser.add_argument("--max-features", type=int, default=30)
    parser.add_argument("--n-repeats", type=int, default=8)
    args = parser.parse_args()

    fit_df = pd.read_csv(args.fit_path, parse_dates=["timestamp"])
    val_df = pd.read_csv(args.val_path, parse_dates=["timestamp"])
    test_df = pd.read_csv(args.test_path, parse_dates=["timestamp"])
    feature_cols = [c for c in fit_df.columns if c not in META_COLS]
    print(f"Input features: {len(feature_cols)}")

    # Inner chronological split inside fit: selection logic never sees outer val/test.
    timestamps = np.sort(fit_df["timestamp"].unique())
    inner_start_pos = max(1, int(len(timestamps) * (1 - args.inner_val_fraction)))
    inner_start = timestamps[inner_start_pos]
    inner_fit_mask = fit_df["timestamp"] < inner_start
    inner_sel_mask = fit_df["timestamp"] >= inner_start
    X_inner_fit = fit_df.loc[inner_fit_mask, feature_cols]
    y_inner_fit = fit_df.loc[inner_fit_mask, TARGET]
    X_inner_sel = fit_df.loc[inner_sel_mask, feature_cols]
    y_inner_sel = fit_df.loc[inner_sel_mask, TARGET]
    print(f"Inner fit rows: {len(X_inner_fit):,} · inner selection rows: {len(X_inner_sel):,}")

    # 1) Filter: drop constant features, determined on inner fit only.
    vt = VarianceThreshold()
    vt.fit(X_inner_fit)
    kept = [c for c, keep in zip(feature_cols, vt.get_support()) if keep]
    dropped_constant = sorted(set(feature_cols) - set(kept))

    # 2) Embedded: Random Forest impurity importance on inner fit.
    rf_inner = _fit_model(X_inner_fit[kept], y_inner_fit)
    impurity = pd.Series(rf_inner.feature_importances_, index=kept)

    # 3) Feature shuffling: permutation importance on inner selection slice.
    perm = permutation_importance(
        rf_inner,
        X_inner_sel[kept],
        y_inner_sel,
        scoring="average_precision",
        n_repeats=args.n_repeats,
        random_state=42,
        n_jobs=-1,
    )
    perm_mean = pd.Series(perm.importances_mean, index=kept)
    perm_std = pd.Series(perm.importances_std, index=kept)

    ranking = pd.DataFrame(
        {
            "impurity": impurity,
            "perm_mean": perm_mean,
            "perm_std": perm_std,
        }
    ).sort_values(["perm_mean", "impurity"], ascending=False)

    # 4) Redundancy filter: correlation on inner fit only.
    corr = X_inner_fit[kept].corr().abs()
    dropped_correlated: list[dict] = []
    after_corr: list[str] = []
    for feature in ranking.index:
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

    positive = ranking.loc[after_corr, "perm_mean"].clip(lower=0.0)
    total_positive = float(positive.sum())
    selected: list[str] = []
    if total_positive > 0:
        cumulative = 0.0
        for feature in positive.sort_values(ascending=False).index:
            selected.append(feature)
            cumulative += float(positive[feature])
            coverage = cumulative / total_positive
            if coverage >= args.coverage and len(selected) >= args.min_features:
                break
            if len(selected) >= args.max_features:
                break
    if len(selected) < args.min_features:
        selected = list(ranking.index[: args.min_features])
    selected = [c for c in feature_cols if c in set(selected)]  # original column order

    # Outer validation evaluation: models fit on full fit split, val untouched
    # during selection; test remains locked for the modeling stage.
    y_fit = fit_df[TARGET]
    y_val = val_df[TARGET]
    rf_all_eval = _fit_model(fit_df[kept], y_fit)
    baseline = _scores(rf_all_eval, val_df[kept], y_val)
    rf_sel_eval = _fit_model(fit_df[selected], y_fit)
    selected_eval = _scores(rf_sel_eval, val_df[selected], y_val)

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
        "input_features": len(feature_cols),
        "selected_count": len(selected),
        "selected_features": selected,
        "dropped_constant": dropped_constant,
        "dropped_correlated": dropped_correlated,
        "coverage": args.coverage,
        "corr_threshold": args.corr_threshold,
        "inner_split": {
            "inner_start": str(inner_start),
            "inner_fit_rows": int(len(X_inner_fit)),
            "inner_selection_rows": int(len(X_inner_sel)),
        },
        "outer_validation": {
            "rows": int(len(val_df)),
            "all_features": baseline,
            "selected_features": selected_eval,
        },
        "ranking": ranking_out.to_dict(orient="records"),
    }
    report_path = args.out_dir / "feature_selection_report.json"
    report_path.write_text(json.dumps(report, indent=2))

    print(f"Dropped constant: {len(dropped_constant)} · dropped correlated: {len(dropped_correlated)}")
    print(f"Selected {len(selected)} features: {selected}")
    print(f"Outer validation all features: {baseline}")
    print(f"Outer validation selected:     {selected_eval}")
    print(f"Wrote {fit_out_path}, {val_out_path}, {test_out_path}, {features_path}, {report_path}")


if __name__ == "__main__":
    main()
