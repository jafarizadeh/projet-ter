#!/usr/bin/env python3
import argparse
import os
import glob
from pathlib import Path

import pandas as pd
import numpy as np


def project_root_from_this_file() -> Path:
    # scripts/summary.py  -> project root = parent of scripts/
    return Path(__file__).resolve().parent.parent


def safe_read_csv(path: str) -> pd.DataFrame:
    try:
        return pd.read_csv(path)
    except Exception as e:
        raise RuntimeError(f"Failed to read CSV: {path} -> {e}") from e


def ensure_numeric(df: pd.DataFrame, cols: list[str]) -> None:
    for c in cols:
        if c in df.columns:
            df[c] = pd.to_numeric(df[c], errors="coerce")


def quantiles(series: pd.Series, qs=(0.5, 0.95, 0.99)) -> dict:
    s = pd.to_numeric(series, errors="coerce").dropna()
    if s.empty:
        return {f"p{int(q*100)}": np.nan for q in qs}
    qv = s.quantile(list(qs), interpolation="linear")
    out = {}
    for q in qs:
        out[f"p{int(q*100)}"] = float(qv.loc[q])
    return out


def main():
    root = project_root_from_this_file()

    default_raw_dir = root / "results" / "raw"
    default_out_dir = root / "results" / "collected"

    ap = argparse.ArgumentParser(
        description="Collect ter-sim raw CSVs into tidy datasets for plotting."
    )
    ap.add_argument("--raw-dir", default=str(default_raw_dir), help="Path to results/raw")
    ap.add_argument("--out-dir", default=str(default_out_dir), help="Output directory")
    ap.add_argument("--pattern", default="*.csv", help="Glob pattern inside raw-dir")
    ap.add_argument("--exclude", nargs="*", default=["manifest.csv"], help="CSV filenames to exclude")
    ap.add_argument(
        "--tail-seconds",
        type=float,
        default=10.0,
        help="Steady-state window: last N seconds of each run (based on time_s)",
    )
    ap.add_argument(
        "--end-row-only",
        action="store_true",
        help="For steady-state summary, use only the last row per run (instead of tail window).",
    )
    args = ap.parse_args()

    raw_dir = Path(args.raw_dir).resolve()
    out_dir = Path(args.out_dir).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    if not raw_dir.exists():
        raise SystemExit(f"Raw dir not found: {raw_dir}")

    paths = sorted(glob.glob(str(raw_dir / args.pattern)))
    paths = [p for p in paths if os.path.basename(p) not in set(args.exclude)]

    if not paths:
        raise SystemExit(
            f"No CSV files found in {raw_dir} with pattern {args.pattern} (excluding {args.exclude})."
        )

    frames = []
    for p in paths:
        df = safe_read_csv(p)
        if df.empty:
            continue

        df["source_file"] = os.path.basename(p)

        expected_num = [
            "time_s", "throughput_mbps", "rtt_ms", "jitter_ms", "loss_pct", "loss_counter_pct",
            "tx_packets", "rx_packets", "distance_m", "seed", "offered_load_mbps",
            "rx_bytes_total", "rx_bytes_delta", "throughput_mbps_avg",
            # RSSI (optional)
            "rssi_dbm_sta_last", "rssi_dbm_sta_avg", "rssi_dbm_sta_min", "rssi_dbm_sta_max",
            "rssi_dbm_ap_last", "rssi_dbm_ap_avg", "rssi_dbm_ap_min", "rssi_dbm_ap_max",
            # Probe (optional)
            "probe_rtt_samples", "probe_rtt_p50_ms", "probe_rtt_p95_ms", "probe_rtt_p99_ms",
        ]
        ensure_numeric(df, expected_num)

        for c in ["scenario", "band_ghz", "distance", "run_id"]:
            if c not in df.columns:
                df[c] = np.nan

        frames.append(df)

    all_df = pd.concat(frames, ignore_index=True)

    tidy_path = out_dir / "tidy_timeseries.csv"
    all_df.to_csv(tidy_path, index=False)

    summaries = []
    for run_id, g in all_df.groupby("run_id", dropna=False):
        if g.empty:
            continue

        g = g.sort_values("time_s")

        if args.end_row_only:
            w = g.tail(1)
        else:
            tmax = float(pd.to_numeric(g["time_s"], errors="coerce").max())
            w = g[pd.to_numeric(g["time_s"], errors="coerce") >= (tmax - args.tail_seconds)]

        thr_mean = float(pd.to_numeric(w["throughput_mbps"], errors="coerce").mean())
        loss_mean = float(pd.to_numeric(w["loss_pct"], errors="coerce").mean())

        rtt_q = quantiles(w["rtt_ms"], (0.5, 0.95, 0.99))
        jit_q = quantiles(w["jitter_ms"], (0.5, 0.95, 0.99))

        def last_non_nan(col: str) -> float:
            if col not in w.columns:
                return np.nan
            s = pd.to_numeric(w[col], errors="coerce").dropna()
            return float(s.iloc[-1]) if not s.empty else np.nan

        out = {
            "run_id": run_id,
            "t_first": float(pd.to_numeric(g["time_s"], errors="coerce").min()),
            "t_last": float(pd.to_numeric(g["time_s"], errors="coerce").max()),
            "n_rows": int(len(g)),
            "n_rows_window": int(len(w)),
            "throughput_mean_mbps": thr_mean,
            "loss_mean_pct": loss_mean,
            "rtt_p50_ms": rtt_q["p50"],
            "rtt_p95_ms": rtt_q["p95"],
            "rtt_p99_ms": rtt_q["p99"],
            "jitter_p50_ms": jit_q["p50"],
            "jitter_p95_ms": jit_q["p95"],
            "jitter_p99_ms": jit_q["p99"],
            "probe_rtt_samples_last": last_non_nan("probe_rtt_samples"),
            "probe_rtt_p50_ms_last": last_non_nan("probe_rtt_p50_ms"),
            "probe_rtt_p95_ms_last": last_non_nan("probe_rtt_p95_ms"),
            "probe_rtt_p99_ms_last": last_non_nan("probe_rtt_p99_ms"),
        }

        for k in ["scenario", "band_ghz", "distance", "distance_m", "seed", "offered_load_mbps"]:
            if k in g.columns:
                s = g[k].dropna()
                out[k] = s.iloc[0] if not s.empty else np.nan
            else:
                out[k] = np.nan

        summaries.append(out)

    steady_df = pd.DataFrame(summaries)
    steady_path = out_dir / "steady_state_summary.csv"
    steady_df.to_csv(steady_path, index=False)

    grp_cols = ["scenario", "band_ghz", "distance", "offered_load_mbps"]
    agg_cols = [
        "throughput_mean_mbps", "loss_mean_pct",
        "rtt_p50_ms", "rtt_p95_ms", "rtt_p99_ms",
        "probe_rtt_p50_ms_last", "probe_rtt_p95_ms_last", "probe_rtt_p99_ms_last",
    ]
    for c in grp_cols:
        if c not in steady_df.columns:
            steady_df[c] = np.nan

    group_df = (
        steady_df
        .groupby(grp_cols, dropna=False)[agg_cols]
        .agg(["mean", "std", "count"])
        .reset_index()
    )
    group_path = out_dir / "group_summary.csv"
    group_df.to_csv(group_path, index=False)

    print("Project root:", root)
    print("Read from:", raw_dir)
    print("Wrote:")
    print(" -", tidy_path)
    print(" -", steady_path)
    print(" -", group_path)


if __name__ == "__main__":
    main()
