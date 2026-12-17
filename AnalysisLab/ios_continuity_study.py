"""Synteettinen jatkuvuus- ja segmenttitutkimus iOS-viitteelle (ios-android-lab-10-v2).

Ei oikean kuoron hyväksyntäväite. Aja AnalysisLab-hakemistossa:
    .venv/bin/python ios_continuity_study.py
Tuottaa IOS_CONTINUITY_STUDY.json.
"""
import json
from pathlib import Path
import time

import numpy as np

from fixtures import choir, RATE
from ios_reference import Config, analyze, analysis_circle, with_time


def expected_cents(case, t):
    """Odotettu drift sentteinä ajan funktiona; None jos ei määritelty."""
    if case == "fall30":
        return -30 * t / 30
    if case == "fall120":
        return -120 * t / 30
    if case == "gap32":
        # 15 s lohko keskiarvoistaa driftin yli signaaliosan [0,12] tai [44,56].
        lo, hi = t - 7.5, t + 7.5
        a, b = max(lo, 0.0), min(hi, 12.0)
        if a < b:
            return -5 * (a + b) / 2
        a, b = max(lo, 44.0), min(hi, 56.0)
        return 0.0 if a < b else None
    return 0.0


def build(case):
    if case == "stable":
        return choir(seconds=30, changing=True), {}
    if case == "fall30":
        return choir(seconds=30, drift=-30), {}
    if case == "fall120":
        return choir(seconds=30, drift=-120), {}
    if case == "gap32":
        # Tässä aineistossa 32 s hiljaisuus jättää hyväksyttyjen pisteiden väliin yli 15 s.
        silence = np.zeros(int(RATE * 32))
        return np.concatenate((choir(seconds=12, drift=-60), silence, choir(seconds=12))), {}
    if case == "gap5":
        silence = np.zeros(int(RATE * 5))
        return np.concatenate((choir(seconds=12, drift=-60), silence, choir(seconds=12))), {}
    if case == "practice":
        return choir(seconds=30), {"excluded": ((10.0, 40.0),)}
    if case == "clipped":
        return np.sign(choir(seconds=30)), {}
    if case == "antiphase":
        return np.column_stack((choir(seconds=30), -choir(seconds=30))), {}
    raise ValueError(case)


def metrics(case, points):
    rows = with_time(points, RATE)
    good = [r for r in rows if r["cents"] is not None]
    errors = []
    for r in good:
        want = expected_cents(case, r["time_seconds"])
        if want is not None:
            errors.append(abs(analysis_circle(r["cents"], want)))
    coverage = len(good) / len(rows) if rows else 0.0
    segments = max((r["segment"] for r in rows), default=-1) + 1
    row = dict(case=case, points=len(rows), coverage=coverage, segments=segments,
               median_error_cents=float(np.median(errors)) if errors else None,
               p95_error_cents=float(np.percentile(errors, 95)) if errors else None,
               maximum_error_cents=max(errors) if errors else None,
               reasons=sorted({r["reason"] for r in rows}))
    if case == "gap32":
        pre = [r for r in good if r["time_seconds"] < 12]
        post = [r for r in good if r["time_seconds"] >= 36]
        row["gap_reset_verified"] = (segments == 2 and bool(pre) and bool(post)
                                     and pre[-1]["cents"] < -30
                                     and max(abs(r["cents"]) for r in post) < 5)
        row["passed"] = bool(row["gap_reset_verified"])
    elif case == "gap5":
        post = [r for r in good if r["time_seconds"] >= 17]
        clamped = bool(post) and abs(post[0]["cents"]) > 20 and segments == 1
        row["continuity_clamped"] = clamped
        row["passed"] = clamped
    elif case == "practice":
        excluded_nil = [r for r in rows if r["reason"] == "PRACTICE"]
        row["practice_points"] = len(excluded_nil)
        row["passed"] = len(excluded_nil) >= 2 and all(r["time_seconds"] >= 15
                                                       for r in excluded_nil)
    elif case == "clipped":
        row["passed"] = any(r["reason"] == "CLIPPED" for r in rows) and not good
    elif case == "antiphase":
        row["passed"] = bool(good) and segments == 1 and row["p95_error_cents"] is not None \
            and row["p95_error_cents"] <= 5
    else:
        row["passed"] = bool(coverage >= 0.5 and row["p95_error_cents"] is not None
                             and row["p95_error_cents"] <= 5)
    return row


def main():
    results = []
    for case in ("stable", "fall30", "fall120", "gap32", "gap5", "practice", "clipped", "antiphase"):
        signal, kwargs = build(case)
        start = time.monotonic()
        points = analyze(signal, RATE, Config(), kwargs.get("excluded", ()))
        row = metrics(case, points)
        row["runtime_seconds"] = time.monotonic() - start
        results.append(row)
        print(row, flush=True)
    payload = {"version": "ios-android-lab-10-v2", "sample_rate": RATE, "experimental": True,
               "real_choir_validated": False, "results": results}
    path = Path(__file__).with_name("IOS_CONTINUITY_STUDY.json")
    path.write_text(json.dumps(payload, indent=2), encoding="utf-8")
    print(f"kirjoitettiin {path.name}")


if __name__ == "__main__":
    main()
