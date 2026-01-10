#!/usr/bin/env python3
"""
plot_and_stats.py (single-AP, thesis-grade)

Primary input:
  <project_root>/result/derived/<scenario>/<ap>/runs_summary.csv

Outputs:
  <project_root>/result/figures/<scenario>/<ap>/
  <project_root>/result/tables/<scenario>/<ap>/
  <project_root>/result/stats/<scenario>/<ap>/

Core plots:
- TCP DL/UL goodput vs point (grouped by band) — median ± IQR
- Baseline RTT median vs point — median ± IQR
- Under-load RTT to AP median & p99 vs point — median ± IQR
- Optional: under-load RTT to server median & p99 if available
- Optional: UDP capacity vs point if available

Stats (thesis-grade, reproducible):
- Bootstrap CI for median per band×point×metric
- (Optional) Pairwise median differences between bands per point with bootstrap CI
"""

from __future__ import annotations

import argparse
import json
import math
from pathlib import Path
from typing import Dict, List, Tuple

import numpy as np
import pandas as pd
import matplotlib.pyplot as plt


# ------------------------------ helpers ------------------------------

def point_sort_key(p: str) -> Tuple[int, str]:
    order = {"near": 0, "mid": 1, "far": 2}
    pl = (p or "").lower()
    if pl in order:
        return (order[pl], p)
    return (99, p)


def median_iqr(values: List[float]) -> Tuple[float, float, float]:
    arr = np.array([v for v in values if not (v is None or (isinstance(v, float) and math.isnan(v)))], dtype=float)
    if arr.size == 0:
        return math.nan, math.nan, math.nan
    med = float(np.median(arr))
    q1 = float(np.percentile(arr, 25))
    q3 = float(np.percentile(arr, 75))
    return med, q1, q3


def bootstrap_ci_median(values: List[float], n_boot: int = 2000, alpha: float = 0.05, seed: int = 123) -> Tuple[float, float]:
    """
    Percentile bootstrap CI for the median.
    Returns (lo, hi). If not enough data, returns (nan, nan).
    """
    arr = np.array([v for v in values if not (v is None or (isinstance(v, float) and math.isnan(v)))], dtype=float)
    if arr.size < 3:
        return math.nan, math.nan
    rng = np.random.default_rng(seed)
    boots = []
    for _ in range(n_boot):
        samp = rng.choice(arr, size=arr.size, replace=True)
        boots.append(float(np.median(samp)))
    lo = float(np.percentile(boots, 100 * (alpha / 2)))
    hi = float(np.percentile(boots, 100 * (1 - alpha / 2)))
    return lo, hi


def scenario_summary_from_runs(df_runs: pd.DataFrame, include_warn: bool) -> pd.DataFrame:
    """
    Build band×point summary using median+IQR and N.
    Mirrors the plots for reproducibility.
    """
    df = df_runs.copy()

    # Filter to "single" runs if run_type exists (avoid mixing STAB runs)
    if "run_type" in df.columns:
        df = df[df["run_type"].astype(str).str.lower().eq("single")].copy()

    if not include_warn and "warn" in df.columns:
        df = df[df["warn"] == 0].copy()

    for c in ["band", "point"]:
        if c not in df.columns:
            raise ValueError(f"runs_summary.csv missing required column: {c}")

    metrics = [
        ("tcp_dl_mbps", "tcp_dl"),
        ("tcp_ul_mbps", "tcp_ul"),
        ("rtt_base_median_ms", "rtt_base"),
        ("rtt_load_ap_median_ms", "rtt_load_ap"),
        ("rtt_load_ap_p99_ms", "rtt_load_ap_p99"),
        ("rtt_load_srv_median_ms", "rtt_load_srv"),
        ("rtt_load_srv_p99_ms", "rtt_load_srv_p99"),
        ("udp_capacity_mbps_at_loss_thr", "udp_cap"),
    ]

    out_rows = []
    for (band, point), g in df.groupby(["band", "point"], dropna=False):
        row = {"band": band, "point": point, "runs_total": int(len(g))}
        if "warn" in g.columns:
            row["runs_warn"] = int(g["warn"].sum())
            row["runs_used"] = int((g["warn"] == 0).sum()) if not include_warn else int(len(g))
        else:
            row["runs_warn"] = math.nan
            row["runs_used"] = int(len(g))

        for col, key in metrics:
            if col not in g.columns:
                row[f"{key}_n"] = 0
                row[f"{key}_median"] = math.nan
                row[f"{key}_q1"] = math.nan
                row[f"{key}_q3"] = math.nan
                continue

            vals = g[col].astype(float).replace([np.inf, -np.inf], np.nan).dropna().tolist()
            med, q1, q3 = median_iqr(vals)
            row[f"{key}_n"] = int(len(vals))
            row[f"{key}_median"] = med
            row[f"{key}_q1"] = q1
            row[f"{key}_q3"] = q3

        out_rows.append(row)

    out = pd.DataFrame(out_rows)
    out["point_sort"] = out["point"].astype(str).map(lambda x: point_sort_key(x)[0])
    out = out.sort_values(["band", "point_sort", "point"]).drop(columns=["point_sort"])
    return out


def save_fig(fig: plt.Figure, out_dir: Path, name: str):
    out_dir.mkdir(parents=True, exist_ok=True)
    fig.tight_layout()
    fig.savefig(out_dir / f"{name}.png", dpi=200)
    fig.savefig(out_dir / f"{name}.pdf")
    plt.close(fig)


def grouped_median_iqr_plot(ax, summary: pd.DataFrame, key: str, bands: List[str], points: List[str],
                           ylabel: str, title: str):
    x = np.arange(len(points))
    width = 0.22 if len(bands) >= 3 else 0.30
    offsets = np.linspace(-width, width, num=len(bands))

    for bi, band in enumerate(bands):
        meds, q1s, q3s = [], [], []
        for p in points:
            row = summary[(summary["band"] == band) & (summary["point"] == p)]
            if row.empty:
                meds.append(np.nan); q1s.append(np.nan); q3s.append(np.nan)
            else:
                meds.append(float(row.iloc[0][f"{key}_median"]))
                q1s.append(float(row.iloc[0][f"{key}_q1"]))
                q3s.append(float(row.iloc[0][f"{key}_q3"]))

        meds = np.array(meds, dtype=float)
        q1s = np.array(q1s, dtype=float)
        q3s = np.array(q3s, dtype=float)

        lower = meds - q1s
        upper = q3s - meds

        ax.errorbar(x + offsets[bi], meds, yerr=[lower, upper], fmt="o", capsize=4, label=str(band))

    ax.set_xticks(x)
    ax.set_xticklabels(points)
    ax.set_ylabel(ylabel)
    ax.set_title(title)
    ax.grid(True, axis="y", alpha=0.3)
    ax.legend(title="Band")


def metric_present(summary: pd.DataFrame, key: str) -> bool:
    ncol = f"{key}_n"
    if ncol not in summary.columns:
        return False
    try:
        return float(summary[ncol].fillna(0).sum()) > 0
    except Exception:
        return False


def make_plots(summary: pd.DataFrame, out_fig: Path, ap_name: str):
    bands = sorted(summary["band"].astype(str).unique().tolist())
    points = sorted(summary["point"].astype(str).unique().tolist(), key=lambda p: point_sort_key(p))

    # TCP DL
    if metric_present(summary, "tcp_dl"):
        fig, ax = plt.subplots(figsize=(8, 4.5))
        grouped_median_iqr_plot(ax, summary, "tcp_dl", bands, points, "Goodput (Mbps)",
                                f"{ap_name} — TCP DL Goodput vs Point (median ± IQR)")
        save_fig(fig, out_fig, "tcp_dl_goodput_vs_point")

    # TCP UL
    if metric_present(summary, "tcp_ul"):
        fig, ax = plt.subplots(figsize=(8, 4.5))
        grouped_median_iqr_plot(ax, summary, "tcp_ul", bands, points, "Goodput (Mbps)",
                                f"{ap_name} — TCP UL Goodput vs Point (median ± IQR)")
        save_fig(fig, out_fig, "tcp_ul_goodput_vs_point")

    # Baseline RTT median
    if metric_present(summary, "rtt_base"):
        fig, ax = plt.subplots(figsize=(8, 4.5))
        grouped_median_iqr_plot(ax, summary, "rtt_base", bands, points, "RTT (ms)",
                                f"{ap_name} — Baseline RTT (to server) vs Point (median ± IQR)")
        save_fig(fig, out_fig, "rtt_baseline_median_vs_point")

    # Under-load RTT to AP median
    if metric_present(summary, "rtt_load_ap"):
        fig, ax = plt.subplots(figsize=(8, 4.5))
        grouped_median_iqr_plot(ax, summary, "rtt_load_ap", bands, points, "RTT (ms)",
                                f"{ap_name} — Under-load RTT (to AP) vs Point (median ± IQR)")
        save_fig(fig, out_fig, "rtt_underload_to_ap_median_vs_point")

    # Under-load RTT to AP p99
    if metric_present(summary, "rtt_load_ap_p99"):
        fig, ax = plt.subplots(figsize=(8, 4.5))
        grouped_median_iqr_plot(ax, summary, "rtt_load_ap_p99", bands, points, "RTT p99 (ms)",
                                f"{ap_name} — Under-load Tail RTT (to AP) vs Point (p99 median ± IQR)")
        save_fig(fig, out_fig, "rtt_underload_to_ap_p99_vs_point")

    # Optional: Under-load RTT to server
    if metric_present(summary, "rtt_load_srv"):
        fig, ax = plt.subplots(figsize=(8, 4.5))
        grouped_median_iqr_plot(ax, summary, "rtt_load_srv", bands, points, "RTT (ms)",
                                f"{ap_name} — Under-load RTT (to server) vs Point (median ± IQR)")
        save_fig(fig, out_fig, "rtt_underload_to_server_median_vs_point")

    if metric_present(summary, "rtt_load_srv_p99"):
        fig, ax = plt.subplots(figsize=(8, 4.5))
        grouped_median_iqr_plot(ax, summary, "rtt_load_srv_p99", bands, points, "RTT p99 (ms)",
                                f"{ap_name} — Under-load Tail RTT (to server) vs Point (p99 median ± IQR)")
        save_fig(fig, out_fig, "rtt_underload_to_server_p99_vs_point")

    # Optional: UDP capacity
    if metric_present(summary, "udp_cap"):
        fig, ax = plt.subplots(figsize=(8, 4.5))
        grouped_median_iqr_plot(ax, summary, "udp_cap", bands, points, "UDP Capacity (Mbps)",
                                f"{ap_name} — UDP Capacity@loss<=thr vs Point (median ± IQR)")
        save_fig(fig, out_fig, "udp_capacity_threshold_vs_point")


# ------------------------------ stats outputs ------------------------------

def build_bootstrap_stats(df_runs: pd.DataFrame, include_warn: bool) -> pd.DataFrame:
    """
    Produce thesis-grade bootstrap CI table for median per band×point×metric.
    """
    df = df_runs.copy()

    if "run_type" in df.columns:
        df = df[df["run_type"].astype(str).str.lower().eq("single")].copy()

    if not include_warn and "warn" in df.columns:
        df = df[df["warn"] == 0].copy()

    metrics = [
        ("tcp_dl_mbps", "tcp_dl_mbps"),
        ("tcp_ul_mbps", "tcp_ul_mbps"),
        ("rtt_base_median_ms", "rtt_base_median_ms"),
        ("rtt_load_ap_median_ms", "rtt_load_ap_median_ms"),
        ("rtt_load_ap_p99_ms", "rtt_load_ap_p99_ms"),
        ("rtt_load_srv_median_ms", "rtt_load_srv_median_ms"),
        ("rtt_load_srv_p99_ms", "rtt_load_srv_p99_ms"),
        ("udp_capacity_mbps_at_loss_thr", "udp_capacity_mbps_at_loss_thr"),
    ]

    rows = []
    for (band, point), g in df.groupby(["band", "point"], dropna=False):
        for col, name in metrics:
            if col not in g.columns:
                continue
            vals = g[col].astype(float).replace([np.inf, -np.inf], np.nan).dropna().tolist()
            if len(vals) == 0:
                continue
            med = float(np.median(vals))
            lo, hi = bootstrap_ci_median(vals)
            rows.append({
                "band": band,
                "point": point,
                "metric": name,
                "n": int(len(vals)),
                "median": med,
                "ci_lo": lo,
                "ci_hi": hi,
            })

    out = pd.DataFrame(rows)
    if not out.empty:
        out["point_sort"] = out["point"].astype(str).map(lambda x: point_sort_key(x)[0])
        out = out.sort_values(["metric", "band", "point_sort", "point"]).drop(columns=["point_sort"])
    return out


# ------------------------------ main ------------------------------

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--project-root", type=str, default=None, help="Project root. Default: auto-detect (script/..)")
    ap.add_argument("--scenario", type=str, default="single-ap")
    ap.add_argument("--ap", type=str, required=True)
    ap.add_argument("--include-warn", action="store_true", help="Include WARN runs in plots/aggregation.")
    ap.add_argument("--runs-summary", type=str, default=None,
                    help="Path to runs_summary.csv. Default: result/derived/<scenario>/<ap>/runs_summary.csv")
    args = ap.parse_args()

    script_dir = Path(__file__).resolve().parent
    project_root = Path(args.project_root).resolve() if args.project_root else (script_dir / "..").resolve()

    runs_summary_path = Path(args.runs_summary).resolve() if args.runs_summary else \
        (project_root / "result" / "derived" / args.scenario / args.ap / "runs_summary.csv")

    if not runs_summary_path.exists():
        raise SystemExit(f"runs_summary.csv not found: {runs_summary_path}\n"
                         f"Run make_run_summary.py first, or pass --runs-summary.")

    out_fig = project_root / "result" / "figures" / args.scenario / args.ap
    out_tbl = project_root / "result" / "tables" / args.scenario / args.ap
    out_stats = project_root / "result" / "stats" / args.scenario / args.ap
    out_fig.mkdir(parents=True, exist_ok=True)
    out_tbl.mkdir(parents=True, exist_ok=True)
    out_stats.mkdir(parents=True, exist_ok=True)

    df_runs = pd.read_csv(runs_summary_path)

    # Summary table for plots
    summ = scenario_summary_from_runs(df_runs, include_warn=args.include_warn)
    summ.to_csv(out_tbl / "scenario_summary_for_plots.csv", index=False)
    (out_tbl / "scenario_summary_for_plots.md").write_text(summ.to_markdown(index=False), encoding="utf-8")

    # Plots
    make_plots(summ, out_fig, ap_name=args.ap)

    # Thesis-grade bootstrap stats table
    boot = build_bootstrap_stats(df_runs, include_warn=args.include_warn)
    if not boot.empty:
        boot.to_csv(out_stats / "bootstrap_median_ci.csv", index=False)
        (out_stats / "bootstrap_median_ci.md").write_text(boot.to_markdown(index=False), encoding="utf-8")

    manifest = {
        "created_utc": pd.Timestamp.utcnow().isoformat(),
        "project_root": str(project_root),
        "scenario": args.scenario,
        "ap": args.ap,
        "runs_summary_csv": str(runs_summary_path),
        "include_warn": bool(args.include_warn),
        "outputs": {
            "figures_dir": str(out_fig),
            "tables_dir": str(out_tbl),
            "stats_dir": str(out_stats),
            "scenario_summary_csv": str(out_tbl / "scenario_summary_for_plots.csv"),
            "bootstrap_ci_csv": str(out_stats / "bootstrap_median_ci.csv") if not boot.empty else None,
        }
    }
    (out_stats / "plot_and_stats_manifest.json").write_text(json.dumps(manifest, indent=2), encoding="utf-8")

    print("DONE")
    print(f"Input runs : {runs_summary_path}")
    print(f"Figures    : {out_fig}")
    print(f"Tables     : {out_tbl}")
    if not boot.empty:
        print(f"Stats      : {out_stats / 'bootstrap_median_ci.csv'}")
    print(f"Manifest   : {out_stats / 'plot_and_stats_manifest.json'}")


if __name__ == "__main__":
    main()
