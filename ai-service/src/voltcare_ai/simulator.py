"""Generate OCPP-shaped charging-station telemetry for VoltCare.

The CDC assumes no real fault data is available, so the dataset is produced
by a simulator. Columns mirror what a real charge point reports through
OCPP MeterValues / StatusNotification / StartTransaction / StopTransaction.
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
ERROR_WEIGHTS = np.array([0.35, 0.15, 0.20, 0.15, 0.15])


def _sigmoid(x: np.ndarray) -> np.ndarray:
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

    start = pd.Timestamp("2026-10-12 00:00:00")
    steps_per_day = 24 * 60 // interval_min
    n_steps = days * steps_per_day
    timestamps = pd.date_range(start, periods=n_steps, freq=f"{interval_min}min")
    hours = timestamps.hour.to_numpy() + timestamps.minute.to_numpy() / 60.0

    # Per-borne latent health: starts high, degrades over the horizon.
    health = rng.uniform(70, 98, size=bornes)
    degrade_rate = rng.uniform(0.02, 0.12, size=bornes)

    # Per-borne cumulative energy registers (Wh) and session state.
    energy_register = rng.uniform(5_000, 50_000, size=bornes)
    active_session = np.zeros(bornes, dtype=bool)
    session_start_step = np.zeros(bornes, dtype=int)

    rows: list[dict] = []
    for step, ts in enumerate(timestamps):
        hour = hours[step]
        # Daily ambient temperature (Marocco-like): cool at night, warm at 15h.
        ambient = 18.0 + 10.0 * np.sin((hour - 9.0) / 24.0 * 2 * np.pi) + rng.normal(0, 0.8, size=bornes)
        health = np.clip(health - degrade_rate / steps_per_day + rng.normal(0, 0.01, size=bornes), 5, 100)

        for i in range(bornes):
            # Driving demand peaks morning and evening.
            demand = 0.15 + 0.45 * (
                np.exp(-((hour - 8.5) ** 2) / 4.0) + np.exp(-((hour - 19.0) ** 2) / 5.0)
            )
            if not active_session[i]:
                active_session[i] = rng.random() < demand * 0.35
                if active_session[i]:
                    session_start_step[i] = step

            faulty = rng.random() < 0.004 + 0.05 * (1 - health[i] / 100)
            error_code = ""
            if faulty:
                error_code = rng.choice(ERROR_CODES, p=ERROR_WEIGHTS)

            if faulty:
                status = "Hors service"  # OCPP: Faulted
                active_session[i] = False
                power_kw = 0.0
                current_a = 0.0
                voltage_v = rng.normal(400, 8)  # 3-phase nominal
                temp_c = ambient[i] + 25 + rng.normal(0, 2.0)
                session_duration = 0.0
                soc = rng.uniform(15, 90)
            elif active_session[i]:
                status = "En charge"  # OCPP: Charging
                degradation_penalty = (100 - health[i]) / 100
                power_kw = max(0.5, rated_power[i] * rng.uniform(0.85, 1.0) * (1 - 0.35 * degradation_penalty))
                current_a = power_kw * 1000 / (3 * 230)
                voltage_v = rng.normal(230 * 3, 4) - 12 * degradation_penalty
                temp_c = ambient[i] + 12 + 0.8 * power_kw + 18 * degradation_penalty + rng.normal(0, 1.2)
                session_duration = (step - session_start_step[i]) * interval_min
                soc = min(95.0, 20 + session_duration / 4.0)
                energy_register[i] += power_kw * (interval_min / 60) * 1000
                # End of session randomly or once battery is full.
                if rng.random() < 0.18 or soc >= 94:
                    active_session[i] = False
            else:
                status = "Disponible"  # OCPP: Available
                power_kw = 0.0
                current_a = 0.0
                voltage_v = rng.normal(230 * 3, 2)
                temp_c = ambient[i] + 3 + rng.normal(0, 1.0)
                session_duration = 0.0
                soc = rng.uniform(20, 80)

            # Risk of failure in the next 24h: driven by temperature,
            # faults, age and latent health.
            overheat = max(0.0, temp_c - 45.0)
            logit = (
                -4.0
                + 0.075 * overheat
                + 2.6 * float(faulty)
                + 0.0007 * install_age_days[i]
                + 0.035 * (100 - health[i])
                + 0.015 * max(0.0, 16.0 - voltage_v / 3)
            )
            risk = float(_sigmoid(logit))
            failure_next_24h = int(rng.random() < risk)

            rows.append(
                {
                    "timestamp": ts,
                    "station_id": borne_station[i],
                    "borne_id": borne_ids[i],
                    "rated_power_kw": float(rated_power[i]),
                    "install_age_days": int(install_age_days[i]),
                    "status": status,
                    "session_duration_min": float(session_duration),
                    "energy_register_kwh": round(float(energy_register[i] / 1000.0), 3),
                    "power_kw": round(float(max(0.0, power_kw)), 3),
                    "voltage_v": round(float(voltage_v), 2),
                    "current_a": round(float(current_a), 2),
                    "temperature_c": round(float(temp_c), 2),
                    "soc_pct": round(float(soc), 1),
                    "error_code": error_code,
                    "risk_score": round(risk * 100.0, 2),
                    "failure_next_24h": failure_next_24h,
                }
            )

    return pd.DataFrame(rows)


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
    print(f"Faulted status share: {(df['status'] == 'Hors service').mean():.2%}")


if __name__ == "__main__":
    main()
