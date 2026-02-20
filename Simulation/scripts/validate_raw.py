#!/usr/bin/env python3
# -*- coding: utf-8 -*-

from __future__ import annotations

import argparse
import math
import re
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Tuple

import pandas as pd


# -----------------------------
# Expectations / contracts
# -----------------------------
BASE_REQUIRED = {
    "time_s",
    "throughput_mbps",
    "rtt_ms",          # your pipeline uses rtt_ms (one-way delay mean)
    "jitter_ms",
    "loss_pct",
    "tx_packets",
    "rx_packets",
    "scenario",
    "band_ghz",
    "distance",
    "distance_m",
    "seed",
    "offered_load_mbps",
    "run_id",
}

# Optional columns (present in your CsvLogger schema)
OPTIONAL_COLS = {
    "loss_counter_pct",
    "flow_count",
    "rx_bytes_total",
    "rx_bytes_delta",
    "throughput_mbps_avg",
    "rssi_dbm_sta_last", "rssi_dbm_sta_avg", "rssi_dbm_sta_min", "rssi_dbm_sta_max",
    "rssi_dbm_ap_last",  "rssi_dbm_ap_avg",  "rssi_dbm_ap_min",  "rssi_dbm_ap_max",
    "probe_rtt_samples", "probe_rtt_p50_ms", "probe_rtt_p95_ms", "probe_rtt_p99_ms",
}

BANDS = {"2.4", "5", "6"}
DISTS = {"near", "mid", "far"}
SCENS = {"tcp_dl", "tcp_ul", "udp"}


# -----------------------------
# Helpers
# -----------------------------
def is_finite(x) -> bool:
    try:
        return math.isfinite(float(x))
    except Exception:
        return False


def as_float(x):
    try:
        return float(x)
    except Exception:
        return float("nan")


def as_int(x):
    try:
        # allow "123.0"
        return int(float(x))
    except Exception:
        return None


RUNID_RE_TCP = re.compile(r"^(tcp_dl|tcp_ul)_band(2\.4|5|6)_dist(near|mid|far)_seed(\d+)$")
RUNID_RE_UDP = re.compile(r"^(udp)_band(2\.4|5|6)_dist(near|mid|far)_seed(\d+)_load([0-9]+(?:\.[0-9]+)?)$")


@dataclass
class CheckResult:
    ok: bool
    reasons: List[str]


def parse_run_id(run_id: str) -> Dict[str, str]:
    m = RUNID_RE_TCP.match(run_id)
    if m:
        scen, band, dist, seed = m.groups()
        return {"scenario": scen, "band": band, "distance": dist, "seed": seed, "load": ""}
    m = RUNID_RE_UDP.match(run_id)
    if m:
        scen, band, dist, seed, load = m.groups()
        return {"scenario": scen, "band": band, "distance": dist, "seed": seed, "load": load}
    return {}


def read_csv(path: Path) -> pd.DataFrame:
    return pd.read_csv(path)


def coerce_numeric(df: pd.DataFrame, cols: List[str]) -> None:
    for c in cols:
        if c in df.columns:
            df[c] = pd.to_numeric(df[c], errors="coerce")


def monotonic_non_decreasing(s: pd.Series) -> bool:
    v = pd.to_numeric(s, errors="coerce").dropna().values
    if len(v) < 2:
        return True
    return bool((v[1:] >= v[:-1]).all())


def roughly_expected_rows(df: pd.DataFrame, sim_time: float, warmup: float, log_step: float) -> Tuple[int, int]:
    """
    expected ticks: t = warmup .. sim_time inclusive step log_step
    -> n = floor((sim_time - warmup)/log_step) + 1
    """
    if log_step <= 0:
        return (0, 0)
    if warmup >= sim_time:
        return (0, 0)
    n = int(math.floor((sim_time - warmup) / log_step + 1e-9)) + 1
    return (max(n - 1, 0), n + 1)  # allow small tolerance (missing/extra 1 row)


# -----------------------------
# Core checks
# -----------------------------
def check_file(path: Path, sim_time: float, warmup: float, log_step: float, strict_rowcount: bool) -> CheckResult:
    reasons: List[str] = []

    if not path.exists() or path.stat().st_size == 0:
        return CheckResult(False, ["missing_or_empty_file"])

    try:
        df = read_csv(path)
    except Exception as e:
        return CheckResult(False, [f"csv_read_error: {e}"])

    if df.empty:
        return CheckResult(False, ["empty_dataframe"])

    # Column presence
    cols = set(df.columns)
    missing = sorted(BASE_REQUIRED - cols)
    if missing:
        reasons.append(f"missing_required_columns={missing}")

    # Basic domain checks for factor columns
    for c in ["scenario", "band_ghz", "distance"]:
        if c in df.columns:
            bad = df[c].dropna().astype(str).map(lambda x: x not in (SCENS if c=="scenario" else BANDS if c=="band_ghz" else DISTS))
            if bad.any():
                reasons.append(f"invalid_values_in_{c}")

    # Numeric sanity
    numeric_cols = [
        "time_s", "throughput_mbps", "rtt_ms", "jitter_ms", "loss_pct",
        "tx_packets", "rx_packets", "distance_m", "seed", "offered_load_mbps",
        "rx_bytes_total", "rx_bytes_delta", "throughput_mbps_avg",
        "loss_counter_pct",
        "probe_rtt_samples", "probe_rtt_p50_ms", "probe_rtt_p95_ms", "probe_rtt_p99_ms",
        "rssi_dbm_sta_last", "rssi_dbm_sta_avg", "rssi_dbm_sta_min", "rssi_dbm_sta_max",
        "rssi_dbm_ap_last", "rssi_dbm_ap_avg", "rssi_dbm_ap_min", "rssi_dbm_ap_max",
    ]
    coerce_numeric(df, numeric_cols)

    # time_s monotonic + range
    if "time_s" in df.columns:
        if not monotonic_non_decreasing(df["time_s"]):
            reasons.append("time_s_not_monotonic")
        tmin = as_float(df["time_s"].min())
        tmax = as_float(df["time_s"].max())
        if not (is_finite(tmin) and is_finite(tmax)):
            reasons.append("time_s_non_numeric")
        else:
            if tmin < warmup - 1e-6:
                reasons.append(f"time_s_starts_before_warmup(tmin={tmin})")
            if tmax > sim_time + 1.0:
                reasons.append(f"time_s_exceeds_sim_time(tmax={tmax})")

    # Rowcount expectation (optional strict)
    if strict_rowcount and "time_s" in df.columns:
        lo, hi = roughly_expected_rows(df, sim_time, warmup, log_step)
        n = len(df)
        if not (lo <= n <= hi):
            reasons.append(f"rowcount_out_of_expected_range(n={n}, expected~{lo}..{hi})")

    # run_id consistency (with file name)
    if "run_id" in df.columns:
        rid = str(df["run_id"].dropna().iloc[0]) if df["run_id"].dropna().shape[0] else ""
        if rid:
            stem = path.stem
            if stem != rid:
                reasons.append(f"run_id_mismatch_filename(file={stem}, csv={rid})")

            parsed = parse_run_id(rid)
            if not parsed:
                reasons.append("run_id_format_unexpected")
            else:
                # compare factor columns if present
                if "scenario" in df.columns and df["scenario"].dropna().shape[0]:
                    if str(df["scenario"].dropna().iloc[0]) != parsed["scenario"]:
                        reasons.append("scenario_mismatch_run_id")
                if "band_ghz" in df.columns and df["band_ghz"].dropna().shape[0]:
                    if str(df["band_ghz"].dropna().iloc[0]) != parsed["band"]:
                        reasons.append("band_mismatch_run_id")
                if "distance" in df.columns and df["distance"].dropna().shape[0]:
                    if str(df["distance"].dropna().iloc[0]) != parsed["distance"]:
                        reasons.append("distance_mismatch_run_id")
                if "seed" in df.columns and df["seed"].dropna().shape[0]:
                    s0 = as_int(df["seed"].dropna().iloc[0])
                    if s0 is not None and str(s0) != parsed["seed"]:
                        reasons.append("seed_mismatch_run_id")

                # offered_load rules
                if parsed["scenario"] == "udp":
                    # offered_load_mbps should be finite & match load (loosely)
                    if "offered_load_mbps" in df.columns and df["offered_load_mbps"].dropna().shape[0]:
                        ol = as_float(df["offered_load_mbps"].dropna().iloc[0])
                        if not is_finite(ol) or ol <= 0:
                            reasons.append("udp_offered_load_invalid")
                        else:
                            load = as_float(parsed["load"])
                            if is_finite(load) and abs(ol - load) > 1e-6:
                                reasons.append(f"udp_offered_load_mismatch(run_id={load}, csv={ol})")
                else:
                    # tcp: offered_load_mbps should be empty/NaN or 0 (we allow any but report if weird)
                    if "offered_load_mbps" in df.columns and df["offered_load_mbps"].dropna().shape[0]:
                        ol = as_float(df["offered_load_mbps"].dropna().iloc[0])
                        if is_finite(ol) and abs(ol) > 1e-9:
                            reasons.append(f"tcp_offered_load_nonzero({ol})")

    # Throughput/loss bounds (soft)
    if "loss_pct" in df.columns and df["loss_pct"].dropna().shape[0]:
        lp_min = as_float(df["loss_pct"].min())
        lp_max = as_float(df["loss_pct"].max())
        if is_finite(lp_min) and lp_min < -1e-6:
            reasons.append("loss_pct_negative")
        if is_finite(lp_max) and lp_max > 100.0 + 1e-6:
            reasons.append("loss_pct_over_100")

    if "throughput_mbps" in df.columns and df["throughput_mbps"].dropna().shape[0]:
        th_min = as_float(df["throughput_mbps"].min())
        if is_finite(th_min) and th_min < -1e-9:
            reasons.append("throughput_negative")

    ok = (len(reasons) == 0)
    return CheckResult(ok, reasons)


def main() -> None:
    ap = argparse.ArgumentParser(description="Deep validation of ter-sim results/raw CSVs.")
    ap.add_argument("--raw-dir", default=None, help="Path to results/raw (default: <project>/results/raw)")
    ap.add_argument("--sim-time", type=float, default=60.0)
    ap.add_argument("--warmup", type=float, default=10.0)
    ap.add_argument("--log-step", type=float, default=1.0)
    ap.add_argument("--strict-rowcount", action="store_true")
    ap.add_argument("--limit", type=int, default=0, help="Only check first N files (0=all)")
    args = ap.parse_args()

    # infer project root from scripts/
    project_root = Path(__file__).resolve().parents[1]
    raw_dir = Path(args.raw_dir).resolve() if args.raw_dir else (project_root / "results" / "raw")

    print("== ter-sim raw deep validation ==")
    print(f"Raw dir:   {raw_dir}")
    print(f"Params:    sim_time={args.sim_time} warmup={args.warmup} log_step={args.log_step} strict_rowcount={args.strict_rowcount}")

    if not raw_dir.exists():
        raise SystemExit(f"Raw dir not found: {raw_dir}")

    files = sorted([p for p in raw_dir.glob("*.csv") if p.name != "manifest.csv"])
    if args.limit and args.limit > 0:
        files = files[: args.limit]

    ok_count = 0
    fail_count = 0

    failures: List[Tuple[Path, List[str]]] = []

    for p in files:
        res = check_file(p, args.sim_time, args.warmup, args.log_step, args.strict_rowcount)
        if res.ok:
            ok_count += 1
        else:
            fail_count += 1
            failures.append((p, res.reasons))

    print(f"Files:     {len(files)}")
    print(f"OK:        {ok_count}")
    print(f"FAIL:      {fail_count}")

    if fail_count:
        print("\n== FAILURES (first 50) ==")
        for p, reasons in failures[:50]:
            print(f"- {p.name}: {', '.join(reasons)}")
        if fail_count > 50:
            print(f"... ({fail_count-50} more)")

        raise SystemExit(2)

    print("[OK] All files passed deep validation.")


if __name__ == "__main__":
    main()