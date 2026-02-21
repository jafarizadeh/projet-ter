#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# ==============================================================================
# scripts/collect_results.py  (name illustrative; keep your actual filename)
#
# Purpose:
#  - Convert per-run raw KPI time series (results/raw/*.csv) into thesis-ready,
#    analysis-friendly datasets:
#      1) tidy_timeseries.csv      : concatenated long-form time series (all runs)
#      2) steady_state_summary.csv : per-run summary computed over a tail window
#      3) group_summary.csv        : grouped aggregates across seeds (mean/std/count)
#      4) schema_report.md         : quick QA report listing detected columns
#
# Inputs:
#  - Raw CSV files named with the project run_id convention:
#      <scenario>_band<2.4|5|6>_dist<near|mid|far>_seed<N>[_load<M>].csv
#    Example:
#      tcp_dl_band5_distmid_seed2.csv
#      udp_band2.4_distfar_seed1_load50.csv
#
# Key design choices:
#  - Metadata is derived from the filename (parse_meta) to keep the pipeline
#    robust even if older CSVs miss some factor columns.
#  - Numeric columns are coerced to float where possible; non-numeric values
#    become NaN to avoid hard failures during aggregation.
#  - "Steady state" is approximated by a trailing time window of length
#    --tail-sec (default 10s) over the last timestamps of each run.
#  - group_summary flattens the MultiIndex column structure produced by pandas
#    groupby().agg() so downstream plotting scripts can use simple column names.
#
# Usage:
#  - python3 scripts/collect_results.py
#  - python3 scripts/collect_results.py --tail-sec 15
#  - python3 scripts/collect_results.py --raw-dir results/raw --out-dir results/collected
# ==============================================================================

from __future__ import annotations

import argparse
import glob
import os
import re
from pathlib import Path
from typing import Dict, List

import numpy as np
import pandas as pd


# ============================================================
# Project helpers
# ============================================================

def project_root() -> Path:
    """Return project root as <this_file>/.. (scripts/..)."""
    return Path(__file__).resolve().parent.parent


def ensure_dir(p: Path) -> None:
    """Create directory p (including parents) if missing."""
    p.mkdir(parents=True, exist_ok=True)


# ============================================================
# Filename → metadata
# ============================================================

# Contract: run_id matches file stem and encodes the experiment factors.
FNAME_RE = re.compile(
    r"^(?P<scenario>tcp_dl|tcp_ul|udp)"
    r"_band(?P<band>2\.4|5|6)"
    r"_dist(?P<dist>near|mid|far)"
    r"_seed(?P<seed>\d+)"
    r"(?:_load(?P<load>\d+))?"
    r"\.csv$"
)


def parse_meta(fname: str) -> Dict:
    """
    Parse filename into factor metadata used by the analysis pipeline.

    For TCP runs, offered_load_mbps is set to 0.0 (not applicable).
    For UDP runs, offered_load_mbps is read from the optional _load suffix.
    """
    m = FNAME_RE.match(fname)
    if not m:
        raise ValueError(f"Cannot parse metadata from filename: {fname}")

    return {
        "scenario": m.group("scenario"),
        "band_ghz": m.group("band"),
        "distance": m.group("dist"),
        "seed": int(m.group("seed")),
        "offered_load_mbps": float(m.group("load")) if m.group("load") else 0.0,
        "run_id": fname.replace(".csv", ""),
    }


# ============================================================
# Normalization of raw CSV
# ============================================================

# Columns expected to be numeric in the unified dataset; missing columns are ignored.
NUMERIC_COLS = [
    "time_s",
    "throughput_mbps",
    "throughput_mbps_avg",
    "rtt_ms",
    "jitter_ms",
    "loss_pct",
    "loss_counter_pct",
    "tx_packets",
    "rx_packets",
    "rx_bytes_total",
    "rx_bytes_delta",
    "distance_m",
    "flow_count",
    # RSSI
    "rssi_dbm_sta_last",
    "rssi_dbm_sta_avg",
    "rssi_dbm_sta_min",
    "rssi_dbm_sta_max",
    "rssi_dbm_ap_last",
    "rssi_dbm_ap_avg",
    "rssi_dbm_ap_min",
    "rssi_dbm_ap_max",
    # Probe
    "probe_rtt_samples",
    "probe_rtt_p50_ms",
    "probe_rtt_p95_ms",
    "probe_rtt_p99_ms",
]


def normalize_raw(df: pd.DataFrame, meta: Dict) -> pd.DataFrame:
    """
    Normalize a single-run raw DataFrame into a consistent schema.

    Steps:
      1) Copy the DataFrame (do not mutate caller data).
      2) Inject filename-derived factor metadata as columns.
      3) Apply backward-compatible aliases (delay_ms -> rtt_ms).
      4) Coerce known numeric columns to numeric (invalid -> NaN).
    """
    df = df.copy()

    # Inject metadata (ensures factor columns exist for downstream groupby).
    for k, v in meta.items():
        df[k] = v

    # Backward compatibility aliases
    if "delay_ms" in df.columns and "rtt_ms" not in df.columns:
        df["rtt_ms"] = df["delay_ms"]

    # Force numeric for known metric columns
    for c in NUMERIC_COLS:
        if c in df.columns:
            df[c] = pd.to_numeric(df[c], errors="coerce")

    return df


# ============================================================
# Steady-state helpers
# ============================================================

def quantiles(series: pd.Series, qs=(0.5, 0.95, 0.99)) -> Dict[str, float]:
    """
    Compute quantiles over a series with NaN filtering.
    Returns dict keys p50/p95/p99 by default; NaN if no data.
    """
    s = pd.to_numeric(series, errors="coerce").dropna()
    if s.empty:
        return {f"p{int(q*100)}": np.nan for q in qs}
    qv = s.quantile(qs)
    return {f"p{int(q*100)}": float(qv.loc[q]) for q in qs}


def last_valid(series: pd.Series) -> float:
    """Return last finite value in series; NaN if none."""
    s = pd.to_numeric(series, errors="coerce").dropna()
    return float(s.iloc[-1]) if not s.empty else np.nan


# ============================================================
# Main
# ============================================================

def main() -> None:
    """
    Pipeline:
      A) Load and normalize all raw runs into one "tidy" table.
      B) Summarize each run over the tail window -> steady_state_summary.csv
      C) Aggregate across seeds (and load, for UDP) -> group_summary.csv
      D) Emit a minimal schema_report.md for QA / debugging.
    """
    ap = argparse.ArgumentParser(description="Collect ter-sim raw CSVs into thesis-ready summaries.")
    ap.add_argument("--raw-dir", default="", help="results/raw (auto if empty)")
    ap.add_argument("--out-dir", default="", help="results/collected (auto if empty)")
    ap.add_argument("--tail-sec", type=float, default=10.0, help="Steady-state window (seconds)")
    args = ap.parse_args()

    root = project_root()

    raw_dir = Path(args.raw_dir) if args.raw_dir else root / "results" / "raw"
    out_dir = Path(args.out_dir) if args.out_dir else root / "results" / "collected"
    ensure_dir(out_dir)

    # Discover per-run CSVs (ignore manifest.csv if present).
    paths = sorted(
        p for p in glob.glob(str(raw_dir / "*.csv"))
        if not p.endswith("manifest.csv")
    )

    if not paths:
        raise SystemExit("No raw CSV files found.")

    # --------------------------------------------------------
    # Load + normalize all runs
    # --------------------------------------------------------
    frames: List[pd.DataFrame] = []

    for p in paths:
        fname = os.path.basename(p)
        meta = parse_meta(fname)

        df0 = pd.read_csv(p)
        if df0.empty:
            continue

        frames.append(normalize_raw(df0, meta))

    # Concatenate into a single tidy table (long-form time series for all runs).
    all_df = pd.concat(frames, ignore_index=True)

    # --------------------------------------------------------
    # 1) tidy_timeseries.csv
    # --------------------------------------------------------
    tidy_path = out_dir / "tidy_timeseries.csv"
    all_df.to_csv(tidy_path, index=False)

    # --------------------------------------------------------
    # 2) steady_state_summary.csv
    # --------------------------------------------------------
    # Per-run: compute metrics over the last --tail-sec seconds of available samples.
    steady_rows = []

    for run_id, g in all_df.groupby("run_id"):
        g = g.sort_values("time_s")

        # Tail window based on the run's last timestamp (robust to small timing drift).
        tmax = g["time_s"].max()
        w = g[g["time_s"] >= (tmax - args.tail_sec)]

        rtt_q = quantiles(w.get("rtt_ms", pd.Series(dtype=float)))
        jit_q = quantiles(w.get("jitter_ms", pd.Series(dtype=float)))

        row = {
            "run_id": run_id,
            "scenario": g["scenario"].iloc[0],
            "band_ghz": g["band_ghz"].iloc[0],
            "distance": g["distance"].iloc[0],
            "seed": g["seed"].iloc[0],
            "offered_load_mbps": g["offered_load_mbps"].iloc[0],

            "throughput_mean_mbps": w["throughput_mbps"].mean(),
            "loss_mean_pct": w["loss_pct"].mean(),

            "rtt_p50_ms": rtt_q["p50"],
            "rtt_p95_ms": rtt_q["p95"],
            "rtt_p99_ms": rtt_q["p99"],

            "jitter_p50_ms": jit_q["p50"],
            "jitter_p95_ms": jit_q["p95"],
            "jitter_p99_ms": jit_q["p99"],

            # Probe RTT percentiles are already "per-interval" outputs in the raw CSV;
            # taking the last valid sample in the tail window provides a stable snapshot.
            "probe_rtt_p50_ms_last": last_valid(w.get("probe_rtt_p50_ms")),
            "probe_rtt_p95_ms_last": last_valid(w.get("probe_rtt_p95_ms")),
            "probe_rtt_p99_ms_last": last_valid(w.get("probe_rtt_p99_ms")),

            # RSSI: average of per-interval averages over the tail window.
            "rssi_sta_avg_mean_dbm": w.get("rssi_dbm_sta_avg").mean(),
            "rssi_ap_avg_mean_dbm": w.get("rssi_dbm_ap_avg").mean(),
        }

        steady_rows.append(row)

    steady_df = pd.DataFrame(steady_rows)
    steady_path = out_dir / "steady_state_summary.csv"
    steady_df.to_csv(steady_path, index=False)

    # --------------------------------------------------------
    # 3) group_summary.csv (CRITICAL PART)
    # --------------------------------------------------------
    # Aggregate across repeated runs (seeds) at each factor point.
    # For TCP, offered_load_mbps is 0.0 (placeholder) and still participates in the key.
    GROUP_KEYS = ["scenario", "band_ghz", "distance", "offered_load_mbps"]

    METRICS = [
        "throughput_mean_mbps",
        "loss_mean_pct",
        "rtt_p50_ms", "rtt_p95_ms", "rtt_p99_ms",
        "jitter_p50_ms", "jitter_p95_ms", "jitter_p99_ms",
        "probe_rtt_p50_ms_last",
        "probe_rtt_p95_ms_last",
        "probe_rtt_p99_ms_last",
        "rssi_sta_avg_mean_dbm",
        "rssi_ap_avg_mean_dbm",
    ]

    group_df = (
        steady_df
        .groupby(GROUP_KEYS, observed=False)[METRICS]
        .agg(["mean", "std", "count"])
    )

    # Flatten MultiIndex columns: <metric>_<stat> (plot.py friendly).
    group_df.columns = [
        f"{metric}_{stat}" for (metric, stat) in group_df.columns
    ]
    group_df = group_df.reset_index()

    group_path = out_dir / "group_summary.csv"
    group_df.to_csv(group_path, index=False)

    # --------------------------------------------------------
    # 4) schema_report.md (QA)
    # --------------------------------------------------------
    # Minimal report: counts + observed column set (useful when schemas evolve).
    report = [
        "# ter-sim data schema report",
        "",
        f"- Raw files: **{len(paths)}**",
        f"- Total rows: **{len(all_df)}**",
        f"- Runs: **{all_df['run_id'].nunique()}**",
        "",
        "## Columns",
        "",
        ", ".join(sorted(all_df.columns)),
    ]

    (out_dir / "schema_report.md").write_text("\n".join(report), encoding="utf-8")

    print("[OK] Written:")
    print(" -", tidy_path)
    print(" -", steady_path)
    print(" -", group_path)
    print(" -", out_dir / "schema_report.md")


if __name__ == "__main__":
    main()