# VoltCare AI/ML service

Predicts the failure risk (0–100) of each charging station (`Borne__c`) from
OCPP-style telemetry, served by FastAPI (BF-04 in the CDC).

## Does OCPP provide data?

No. The `ocpp` library is a protocol implementation (WebSocket charge point /
central system), not a dataset. OCPP defines *what* a charge point reports:

| OCPP message / measurand | Column in our dataset |
| --- | --- |
| `MeterValues` · `Energy.Active.Import.Register` | `energy_register_kwh` |
| `MeterValues` · `Power.Active.Import` | `power_kw` |
| `MeterValues` · `Current.Import` | `current_a` |
| `MeterValues` · `Voltage` | `voltage_v` |
| `MeterValues` · `Temperature` | `temperature_c` |
| `MeterValues` · `SoC` | `soc_pct` |
| `StartTransaction` / `StopTransaction` | `session_duration_min` |
| `StatusNotification` | `status` (`Disponible`, `En charge`, `Hors service`) |
| Vendor error code | `error_code` |

The CDC already lists the mitigation for the absence of real fault data:
*"Pas de données réelles de pannes → Jeu de données généré par le simulateur"*.
So `simulator.py` produces a labelled dataset shaped like real OCPP telemetry.

Faults are temporally simulated rather than sampled independently per row:
each borne accumulates hidden degradation from usage load (`usage_cycles_total`),
heat (`temperature_c`), voltage sag (`voltage_v`) and time since maintenance
(`days_since_maintenance`); warning error sequences (`error_streak`,
`error_code`) precede fault transitions; a fault sets `Hors service` for a
2–6h repair window and resets maintenance state. The target
`failure_next_24h` is **forward-looking**: 1 when a new fault starts in the
next 24h (strictly future steps). The simulation runs one extra horizon day
internally so the final day of output rows has complete labels (no
end-of-series censoring), then drops that extra day.

## Generate data

```bash
uv run voltcare-simulate --bornes 20 --days 21 --interval-min 15
# -> data/raw/borne_measurements.csv
```

Output columns: timestamp, station/borne ids, rated power, install age,
`days_since_maintenance`, `usage_cycles_total`, status, session duration,
energy register, power, voltage, current, temperature, SoC, `error_streak`,
error code, and the forward-looking target `failure_next_24h` (0/1).

## Clean and featurize data

```bash
uv run voltcare-preprocess
# -> data/processed/borne_features.csv, data/processed/processing_report.json
```

Steps:
- parse timestamps, enforce numeric types, drop missing values/duplicates
- validate allowed statuses, error codes, and physical ranges
- drop faulted rows missing an error code; non-faulted warning error codes are allowed
- sort per borne by time
- add cyclical hour features, status/fault flags, error-code one-hots,
  `load_ratio`, `temp_excess`, `voltage_drop`, per-interval `energy_delta_kwh`,
  and rolling 24h temperature/error/power context
- add per-borne causal temporal features: lags/deltas and trailing rolling
  stats (1h/6h/24h windows) of `voltage_v`, `temperature_c`, `error_streak`
  and `days_since_maintenance`, plus `hours_since_last_fault`,
  `hours_since_last_error`, `hours_since_last_warning`,
  `fault_roll24_count` and `error_roll6_count`
- drop raw `error_code` (one-hot encoded) and cumulative `energy_register_kwh`
  (replaced by per-interval delta)

## Exploratory data analysis

```bash
uv run voltcare-eda
# -> reports/figures/*.png and reports/eda_summary.md
```

Generates 8 diagrams: class imbalance, failure rate by status, error code,
temperature bins and hour of day, temperature distribution by outcome,
correlation heatmap, and daily failure-rate/temperature trend.

## Feature engineering pipeline

```bash
uv run voltcare-features
# -> data/processed/fit_features.csv, val_features.csv, test_features.csv,
#    feature_pipeline_report.json, models/preprocessor.joblib
```

Chronological fit / validation / test split (20% test, 15% of the remainder as
validation, no shuffling). Every learned transform is fit on the **fit split
only**, then applied blind to validation and test.
1. **Feature generation** — `age_years`, `temp_roll_delta`,
   `temp_load_interaction`, `voltage_drop_ratio`, `error_rate_24h`,
   `energy_kwh_per_hour`, `is_peak_hour`, `degradation_proxy`, `usage_intensity`
2. **Feature encoding** — `OneHotEncoder` for `status` and `station_id`
3. **Discretization** — `KBinsDiscretizer` (quantile, 5 bins, ordinal) for
   `temperature_c`, `voltage_v`, `install_age_days`
4. **Feature transformation** — per-column skewness on train: near-symmetric
   columns kept under the linear assumption (`|skew| <= 1`), skewed columns
   reshaped with Yeo-Johnson (`PowerTransformer`)
5. **Feature scaling** — `StandardScaler` on numeric columns
6. Binary/flag columns pass through unchanged.

## Feature selection

```bash
uv run voltcare-select
# -> data/processed/fit_selected.csv, val_selected.csv, test_selected.csv,
#    selected_features.json, feature_selection_report.json
```

LightGBM-based selection (selector fit on fit only; test is never evaluated here):
1. **Filter** — drop constant features (`VarianceThreshold`) on the fit split
2. **Feature shuffling** — fit LightGBM on fit, compute permutation importance
   (average precision, 5 repeats) on the chronological validation split
3. **Redundancy filter** — greedy drop of features correlated `|r| >= 0.95`
   (correlation computed on fit) with a higher-ranked kept feature
4. **Subset size** — evaluate top-k subsets from 5 to 30 features and pick the
   k maximizing validation PR-AUC (tie-break ROC-AUC, smaller k).

Because validation chooses the subset, its selection score is optimistic; the
locked test split remains the unbiased final estimate.

## Model selection

```bash
uv run voltcare-model-select
# -> reports/model_selection/leaderboard.md, leaderboard.csv, results.json, curves.png
```

Compares Logistic Regression, Ridge Classifier, Random Forest, Extra Trees,
HistGradientBoosting, LightGBM, XGBoost and CatBoost on the chronological
validation split (fit split only for training; test split locked). Primary
metric is PR-AUC due to class imbalance; reports ROC-AUC, Brier, precision,
recall and F1 at 0.5.

## Hyperparameter tuning

```bash
uv run voltcare-tune
# -> reports/tuning/leaderboard.md, leaderboard.csv, results.json,
#    cv_comparison.png and data/processed/best_params.json
```

Tunes the top candidates (LightGBM, CatBoost, XGBoost, HistGradientBoosting,
Extra Trees) with `GridSearchCV` + expanding-window `TimeSeriesSplit`
inside the fit split. Tuned models are compared on the chronological
validation split and the best model by validation PR-AUC is selected; the test
split remains locked. The chosen model and parameters are saved to
`data/processed/best_params.json` for final training.

## Final model training

```bash
uv run voltcare-train
# -> models/voltcare_model.joblib
#    reports/final_model/training_report.md, metrics.json, test_evaluation.png
```

Trains the tuned model on fit + validation (all non-test data) with the
preprocessing pipeline refit on those rows, then evaluates once on the locked
test split. Saves a single inference bundle (preprocessor, selected feature
indices, model) to `models/voltcare_model.joblib`.

## Calibration and threshold tuning

```bash
uv run voltcare-calibrate
# -> models/voltcare_model_calibrated.joblib
#    reports/calibration/report.md, metrics.json, calibration_threshold.png
```

Keeps the CDC fixed ticket threshold (0.70). Fits out-of-fold scores with
`TimeSeriesSplit` inside the fit split, compares uncalibrated vs sigmoid
(Platt) vs isotonic calibration on validation F1 at that fixed threshold,
refits the preprocessor and model on all non-test data (fit + validation),
and evaluates the locked test split once. The saved bundle includes
preprocessor, model, optional calibrator and the fixed threshold.
