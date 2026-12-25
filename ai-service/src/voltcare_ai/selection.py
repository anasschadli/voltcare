"""Feature selection for VoltCare fault-risk model.

Hybrid approach suited to a tabular, imbalanced classification problem:
1. Filter: drop constant features.
2. Embedded: Random Forest impurity importance on a chronological fit split.
3. Feature shuffling: permutation importance on the internal validation slice
   (average precision, appropriate for the 6.7% positive rate).
4. Redundancy filter: greedily drop features correlated >= threshold with an
   already-kept higher-ranked feature, then keep top features until they cover
   the configured share of positive permutation importance.

The held-out test split is only transformed, never used for selection.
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
    parser.add_argument("--train", type=Path, default=Path("data/processed/train_features.csv"))
    parser.add_argument("--test", type=Path, default=Path("data/processed/test_features.csv"))
    parser.add_argument("--out-dir", type=Path, default=Path("data/processed"))
    parser.add_argument("--val-fraction", type=float, default=0.15)
    parser.add_argument("--corr-threshold", type=float, default=0.95)
    parser.add_argument("--coverage", type=float, default=0.95)
    parser.add_argument("--min-features", type=int, default=8)
    parser.add_argument("--max-features", type=int, default=30)
    parser.add_argument("--n-repeats", type=int, default=8)
    args = parser.parse_args()

    train = pd.read_csv(args.train, parse_dates=["timestamp"])
    test = pd.read_csv(args.test, parse_dates=["timestamp"])
    feature_cols = [c for c in train.columns if c not in META_COLS]
    print(f"Input features: {len(feature_cols)}")

    # 1) Filter: drop constant features.
    vt = VarianceThreshold()
    vt.fit(train[feature_cols])
    kept = [c for c, keep in zip(feature_cols, vt.get_support()) if keep]
    dropped_constant = sorted(set(feature_cols) - set(kept))

    X_train = train[kept]
    y_train = train[TARGET]

    # Chronological internal validation slice for permutation importance/eval.
    timestamps = np.sort(train["timestamp"].unique())
    val_start = timestamps[max(1, int(len(timestamps) * (1 - args.val_fraction)))]
    fit_mask = train["timestamp"] < val_start
    X_fit, y_fit = X_train.loc[fit_mask], y_train.loc[fit_mask]
    X_val, y_val = X_train.loc[~fit_mask], y_train.loc[~fit_mask]
    print(f"Fit rows: {len(X_fit):,} · validation rows: {len(X_val):,}")

    # 2) Embedded: Random Forest impurity importance.
    rf_all = _fit_model(X_fit, y_fit)
    impurity = pd.Series(rf_all.feature_importances_, index=kept)
    baseline = _scores(rf_all, X_val, y_val)

    # 3) Feature shuffling: permutation importance on validation (PR-AUC drop).
    perm = permutation_importance(
        rf_all,
        X_val,
        y_val,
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

    # 4) Redundancy filter: greedy keep by rank, drop highly correlated redundancies.
    corr = X_train.corr().abs()
    dropped_correlated: list[dict] = []
    after_corr: list[str] = []
    for feature in ranking.index:
        if after_corr:
            duplicates = [k for k in after_corr if corr.loc[feature, k] >= args.corr_threshold]
            if duplicates:
                dropped_correlated.append(
                    {"feature": feature, "correlated_with": duplicates[0], "abs_corr": round(float(corr.loc[feature, duplicates[0]]), 3)}
                )
                continue
        after_corr.append(feature)

    # Keep top features covering the configured positive permutation importance.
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
        # Fallback if permutation importances are all non-positive.
        selected = list(ranking.index[: args.min_features])
    selected = [c for c in feature_cols if c in set(selected)]  # original column order

    # Compare validation scores with all features vs selected only.
    selected_eval = _scores(rf_all, X_val[selected], y_val) if set(selected) == set(kept) else None
    if selected_eval is None:
        rf_sel = _fit_model(X_fit[selected], y_fit)
        selected_eval = _scores(rf_sel, X_val[selected], y_val)

    # Transform train/test subsets. Test is untouched by selection logic.
    train_out = train[META_COLS + selected].copy()
    test_out = test[META_COLS + selected].copy()
    args.out_dir.mkdir(parents=True, exist_ok=True)
    train_path = args.out_dir / "train_selected.csv"
    test_path = args.out_dir / "test_selected.csv"
    train_out.to_csv(train_path, index=False)
    test_out.to_csv(test_path, index=False)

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
        "validation_baseline_all_features": baseline,
        "validation_with_selected_features": selected_eval,
        "split": {
            "val_start": str(val_start),
            "fit_rows": int(len(X_fit)),
            "validation_rows": int(len(X_val)),
        },
        "ranking": ranking_out.to_dict(orient="records"),
    }
    report_path = args.out_dir / "feature_selection_report.json"
    report_path.write_text(json.dumps(report, indent=2))

    print(f"Dropped constant: {len(dropped_constant)} · dropped correlated: {len(dropped_correlated)}")
    print(f"Selected {len(selected)} features: {selected}")
    print(f"Validation all features: {baseline}")
    print(f"Validation selected:     {selected_eval}")
    print(f"Wrote {train_path}, {test_path}, {features_path}, {report_path}")


if __name__ == "__main__":
    main()
