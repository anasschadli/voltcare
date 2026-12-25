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

## Generate data

```bash
uv run voltcare-simulate --bornes 20 --days 21 --interval-min 15
# -> data/raw/borne_measurements.csv
```

Output columns: timestamp, station/borne ids, rated power, install age,
status, session duration, energy register, power, voltage, current,
temperature, SoC, error code, `risk_score` (0–100), and the target
`failure_next_24h` (0/1).

## Clean and featurize data

```bash
uv run voltcare-preprocess
# -> data/processed/borne_features.csv, data/processed/processing_report.json
```

Steps:
- parse timestamps, enforce numeric types, drop missing values/duplicates
- validate allowed statuses, error codes, and physical ranges
- drop rows where fault status and error code disagree
- sort per borne by time
- add cyclical hour features, status/fault flags, error-code one-hots,
  `load_ratio`, `temp_excess`, `voltage_drop`, per-interval `energy_delta_kwh`,
  and rolling 24h temperature/error/power context
- drop `risk_score` (leakage: derived from the same latent signals as the label),
  raw `error_code` (one-hot encoded), and cumulative `energy_register_kwh`

## Exploratory data analysis

```bash
uv run voltcare-eda
# -> reports/figures/*.png and reports/eda_summary.md
```

Generates 8 diagrams: class imbalance, failure rate by status, error code,
temperature bins and hour of day, temperature distribution by outcome,
correlation heatmap, and daily failure-rate/temperature trend.
