"""Generate OCPP-shaped charging-station telemetry for VoltCare.

The CDC assumes no real fault data is available, so the dataset is produced
by a simulator. Columns mirror what a real charge point reports through
OCPP MeterValues / StatusNotification / StartTransaction / StopTransaction.

Faults are simulated as temporal transitions: each borne accumulates hidden
degradation (stress) driven by usage, heat and time since maintenance, emits
warning error sequences, and eventually transitions to ``Hors service`` for a
repair window. The target ``failure_next_24h`` is forward-looking: 1 when a
new fault starts in the next 24h (strictly future steps).
"""

from __future__ import annotations

import argparse
from pathlib import Path

import numpy as np
import pandas as pd

STATIONS = {
    "ST-CASA-01": {"sector": "Casablanca Centre", "lat": 33.5731, "lon": -7.5898},
    "ST-RABAT-01": {"sector": "Rabat Agdal", "lat": 33.9716, "lon": -6.8498},
    "ST-MARRAKECH-01": {"sector": "Marrakech Gueliz", "lat": 31.6295, "lon": -7.9811},
}

ERROR_CODES = ["E01", "E02", "E03", "E04", "E05"]
# E01 over-temperature, E02 ground fault, E03 connector lock,
# E04 communication loss, E05 over-voltage.
WARNING_WEIGHTS = np.array([0.35, 0.15, 0.20, 0.15, 0.15])
FAULT_WEIGHTS = np.array([0.30, 0.30, 0.15, 0.10, 0.15])


def _sigmoid(x):
    return 1.0 / (1.0 + np.exp(-x))


def generate_dataset(
    bornes: int = 20,
    days: int = 21,
    interval_min: int = 15,
    seed: int = 42,
) -> pd.DataFrame:
    rng = np.random.default_rng(seed)

    station_ids = list(STATIONS)
    borne_ids = [f"BORNE-{i:03d}" for i in range(1, bornes + 1)]
    borne_station = [station_ids[i % len(station_ids)] for i in range(bornes)]
    rated_power = rng.choice([7.4, 11.0, 22.0], size=bornes, p=[0.5, 0.3, 0.2])
    install_age_days = rng.integers(30, 1500, size=bornes)

    # Hidden per-borne state.
    stress = rng.uniform(0.10, 0.35, size=bornes)  # degradation propensity 0..1
    days_since_maint = rng.uniform(0.0, 180.0, size=bornes)
    usage_cycles = rng.integers(50, 500, size=bornes)
    energy_register = rng.uniform(2_000.0, 40_000.0, size=bornes)  # kWh
    repair_left = np.zeros(bornes, dtype=int)
    fault_code = np.full(bornes, "", dtype=object)
    active_error = np.full(bornes, "", dtype=object)
    error_streak = np.zeros(bornes, dtype=int)
    active_session = np.zeros(bornes, dtype=bool)
    session_start_step = np.zeros(bornes, dtype=int)

    start = pd.Timestamp("2026-10-12 00:00:00")
    steps_per_day = 24 * 60 // interval_min
    n_steps_model = days * steps_per_day
    horizon_steps = max(1, 24 * 60 // interval_min)
    # Simulate one extra horizon day so the final day of the modelling window
    # has complete forward-looking labels (no censoring at the end).
    n_steps = n_steps_model + horizon_steps
    dt_days = interval_min / (24.0 * 60.0)
    timestamps = pd.date_range(start, periods=n_steps, freq=f"{interval_min}min")
    hours = timestamps.hour.to_numpy() + timestamps.minute.to_numpy() / 60.0

    rows: list[dict] = []
    for step, ts in enumerate(timestamps):
        hour = hours[step]
        ambient = 18.0 + 10.0 * np.sin((hour - 9.0) / 24.0 * 2 * np.pi) + rng.normal(0, 0.8, size=bornes)

        for i in range(bornes):
            fault_started = 0
            load_ratio = 0.0

            if repair_left[i] > 0:
                status = "Hors service"
                error_code = fault_code[i]
                error_streak[i] += 1
                power_kw = 0.0
                current_a = 0.0
                voltage_v = rng.normal(400, 8)
                temp_c = ambient[i] + 26 + rng.normal(0, 2.0)
                session_duration = 0.0
                soc = rng.uniform(15, 90)
                days_since_maint[i] += dt_days
                repair_left[i] -= 1
                if repair_left[i] == 0:
                    # Repair completed: partial renewal, maintenance age reset.
                    stress[i] = rng.uniform(0.05, 0.22)
                    days_since_maint[i] = 0.0
                    active_error[i] = ""
                    error_streak[i] = 0
                    fault_code[i] = ""
                    active_session[i] = False
            else:
                days_since_maint[i] += dt_days
                demand = 0.15 + 0.45 * (
                    np.exp(-((hour - 8.5) ** 2) / 4.0) + np.exp(-((hour - 19.0) ** 2) / 5.0)
                )
                if not active_session[i] and rng.random() < demand * 0.35:
                    active_session[i] = True
                    session_start_step[i] = step
                    usage_cycles[i] += 1

                if active_session[i]:
                    load_ratio = max(0.35, rng.uniform(0.75, 1.0) * (1 - 0.3 * stress[i]))
                    power_kw = max(0.5, rated_power[i] * load_ratio)
                    current_a = power_kw * 1000.0 / (3 * 230.0)
                    voltage_v = 690.0 - 45.0 * stress[i] - 10.0 * (1 - load_ratio) + rng.normal(0, 3.0)
                    temp_c = ambient[i] + 9.0 + 0.8 * power_kw + 22.0 * stress[i] + rng.normal(0, 1.2)
                    session_duration = float((step - session_start_step[i]) * interval_min)
                    soc = min(95.0, 20.0 + session_duration / 4.0)
                    energy_register[i] += power_kw * (interval_min / 60.0)
                    if rng.random() < 0.18 or soc >= 94:
                        active_session[i] = False
                else:
                    power_kw = 0.0
                    current_a = 0.0
                    voltage_v = 690.0 - 35.0 * stress[i] + rng.normal(0, 2.0)
                    temp_c = ambient[i] + 3.0 + 14.0 * stress[i] + rng.normal(0, 1.0)
                    session_duration = 0.0
                    soc = rng.uniform(20, 80)

                # Hidden degradation grows with usage, heat and time.
                stress[i] += (
                    dt_days * (0.018 + 0.035 * load_ratio + 0.0025 * max(ambient[i], 0.0))
                    + rng.normal(0, 0.002)
                )
                if active_session[i] and rng.random() < 0.002:
                    stress[i] += rng.uniform(0.02, 0.06)  # occasional harsh session shock
                stress[i] = float(np.clip(stress[i], 0.02, 1.0))

                # Warning error sequence: persists for a few steps, more likely under stress.
                if active_error[i]:
                    if rng.random() < 0.35:
                        active_error[i] = ""
                        error_streak[i] = 0
                    else:
                        error_streak[i] += 1
                else:
                    err_p = (
                        0.0004
                        + 0.006 * stress[i]
                        + 0.002 * max(0.0, temp_c - 35.0) / 10.0
                    )
                    if rng.random() < err_p:
                        active_error[i] = str(rng.choice(ERROR_CODES, p=WARNING_WEIGHTS))
                        error_streak[i] = 1

                # Fault hazard: strongly driven by degradation, heat, active error,
                # maintenance age and usage load.
                has_error = 1.0 if active_error[i] else 0.0
                hazard_logit = (
                    -9.8
                    + 4.2 * stress[i]
                    + 0.10 * max(0.0, temp_c - 40.0)
                    + 1.8 * has_error
                    + 0.0035 * days_since_maint[i]
                    + 0.5 * load_ratio
                    + 0.25 * min(error_streak[i], 8)
                )
                fault_prob = float(_sigmoid(np.array(hazard_logit)))
                if rng.random() < fault_prob:
                    fault_started = 1
                    status = "Hors service"
                    fault_code[i] = str(rng.choice(ERROR_CODES, p=FAULT_WEIGHTS))
                    active_error[i] = fault_code[i]
                    error_code = fault_code[i]
                    error_streak[i] += 1
                    repair_left[i] = int(rng.integers(8, 25))  # 2-6h repair window
                    power_kw = 0.0
                    current_a = 0.0
                    voltage_v = rng.normal(400, 8)
                    temp_c = ambient[i] + 26 + rng.normal(0, 2.0)
                    session_duration = 0.0
                    active_session[i] = False
                else:
                    status = "En charge" if active_session[i] else "Disponible"
                    error_code = active_error[i]

            rows.append(
                {
                    "timestamp": ts,
                    "station_id": borne_station[i],
                    "borne_id": borne_ids[i],
                    "rated_power_kw": float(rated_power[i]),
                    "install_age_days": int(install_age_days[i]),
                    "days_since_maintenance": round(float(days_since_maint[i]), 2),
                    "usage_cycles_total": int(usage_cycles[i]),
                    "status": status,
                    "session_duration_min": round(float(session_duration), 2),
                    "energy_register_kwh": round(float(energy_register[i]), 3),
                    "power_kw": round(float(max(0.0, power_kw)), 3),
                    "voltage_v": round(float(voltage_v), 2),
                    "current_a": round(float(current_a), 2),
                    "temperature_c": round(float(temp_c), 2),
                    "soc_pct": round(float(soc), 1),
                    "error_streak": int(error_streak[i]),
                    "error_code": str(error_code) if error_code else None,
                    "_fault_start": fault_started,
                }
            )

    df = pd.DataFrame(rows)
    df = df.sort_values(["borne_id", "timestamp"]).reset_index(drop=True)

    # Forward-looking label: a new fault starts in the next 24h (steps t+1..t+horizon).
    df["failure_next_24h"] = (
        df.groupby("borne_id", sort=False)["_fault_start"]
        .transform(
            lambda s: s.rolling(window=horizon_steps, min_periods=1)
            .sum()
            .shift(-horizon_steps)
            .fillna(0)
            .gt(0)
            .astype(int)
        )
    )
    df = df.drop(columns=["_fault_start"])
    # Drop the extra label-horizon day from the output dataset.
    model_end = start + pd.Timedelta(days=days)
    df = df[df["timestamp"] < model_end]
    df = df.sort_values(["timestamp", "borne_id"]).reset_index(drop=True)
    return df


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate VoltCare OCPP-shaped telemetry CSV")
    parser.add_argument("--bornes", type=int, default=20)
    parser.add_argument("--days", type=int, default=21)
    parser.add_argument("--interval-min", type=int, default=15)
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument(
        "--out",
        type=Path,
        default=Path("data/raw/borne_measurements.csv"),
    )
    args = parser.parse_args()

    df = generate_dataset(
        bornes=args.bornes,
        days=args.days,
        interval_min=args.interval_min,
        seed=args.seed,
    )
    args.out.parent.mkdir(parents=True, exist_ok=True)
    df.to_csv(args.out, index=False)

    failures = int(df["failure_next_24h"].sum())
    print(f"Wrote {len(df):,} rows to {args.out}")
    print(f"Bornes: {df['borne_id'].nunique()} · days: {args.days}")
    print(f"Failure-positive rows: {failures:,} ({failures / len(df):.2%})")
    print(f"Faulted rows: {(df['status'] == 'Hors service').sum():,} ({(df['status'] == 'Hors service').mean():.2%})")
    print(f"Fault events: {int((df.groupby('borne_id')['status'].shift() != df['status']).mul(df['status'] == 'Hors service').sum())}")
    print(f"Warning rows (non-fault error): {((df['error_code'].notna()) & (df['status'] != 'Hors service')).sum():,}")


if __name__ == "__main__":
    main()
