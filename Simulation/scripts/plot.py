#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# ==============================================================================
# scripts/plot_results.py  (name illustrative; keep your actual filename)
#
# Purpose:
#  - Generate thesis-quality figures from the "collected" datasets produced by
#    the collection/aggregation step (tidy_timeseries.csv + group_summary.csv).
#
# Inputs:
#  - results/collected/tidy_timeseries.csv
#      * Long-form time series (all runs concatenated).
#      * If it is still in wide format, this script reshapes it via melt().
#  - results/collected/group_summary.csv
#      * Grouped steady-state statistics (mean/std/count) by:
#          (scenario, band_ghz, distance, offered_load_mbps)
#
# Outputs (directory tree under results/plots_thesis):
#  - steady/     : bar charts vs distance (mean ± 95% CI), per scenario/metric
#  - heatmaps/   : distance × band heatmaps, per scenario/metric
#  - udp_load/   : UDP curves vs offered load (mean ± 95% CI), per metric and distance
#  - timeseries/ : time-domain plots of metrics (mean ± 95% CI) across factors
#
# Plotting principles:
#  - Uses seaborn theme for consistent "paper" styling; exports PDF+PNG by default.
#  - Error bars use 95% CI (1.96 * std / sqrt(n)) when n>1.
#  - Category ordering is fixed (BANDS, DISTS, scenario ordering) to make figures
#    comparable across runs and to stabilize thesis layout.
#
# Usage examples:
#  - python3 scripts/plot_results.py
#  - python3 scripts/plot_results.py --formats pdf png svg --dpi 300
#  - python3 scripts/plot_results.py --in-dir results/collected --out-dir results/plots_thesis
# ==============================================================================

from __future__ import annotations

import argparse
from pathlib import Path
from typing import Iterable, Optional, Tuple

import numpy as np
import pandas as pd
import matplotlib.pyplot as plt
import seaborn as sns


# ============================================================
# Constants / ordering
# ============================================================

BANDS = ["2.4", "5", "6"]
DISTS = ["near", "mid", "far"]
SCEN_ORDER = {"tcp_dl": 0, "tcp_ul": 1, "udp": 2}


# ============================================================
# CLI progress bar (no external deps)
# ============================================================

def progress_bar(done: int, total: int, label: str = "", width: int = 28) -> None:
    """Lightweight in-place progress bar for long plotting phases."""
    if total <= 0:
        return
    ratio = min(max(done / total, 0.0), 1.0)
    filled = int(width * ratio)
    bar = "#" * filled + "-" * (width - filled)
    pct = 100.0 * ratio
    print(f"\r[{bar}] {done}/{total} ({pct:5.1f} %) {label}", end="", flush=True)
    if done >= total:
        print()


# ============================================================
# Utilities
# ============================================================

def project_root_from_this_file() -> Path:
    """Infer project root as scripts/.. to keep execution location-independent."""
    return Path(__file__).resolve().parent.parent


def ensure_dir(p: Path) -> None:
    """Create directory p (including parents) if missing."""
    p.mkdir(parents=True, exist_ok=True)


def normalize_band(x) -> str:
    """
    Normalize band labels to project canonical strings: "2.4", "5", "6".
    Accepts numeric values and string values.
    """
    if pd.isna(x):
        return ""
    try:
        v = float(x)
        if abs(v - 2.4) < 1e-9:
            return "2.4"
        if abs(v - 5.0) < 1e-9:
            return "5"
        if abs(v - 6.0) < 1e-9:
            return "6"
        return str(x)
    except Exception:
        return str(x)


def scenario_sort_key(s: str) -> int:
    """Stable scenario ordering for figures and legends."""
    return SCEN_ORDER.get(str(s), 99)


def safe_read_csv(path: Path) -> pd.DataFrame:
    """Read CSV with a helpful error message when the file is missing."""
    if not path.exists():
        raise FileNotFoundError(f"Missing file: {path}")
    return pd.read_csv(path)


def coerce_numeric(df: pd.DataFrame, cols: Iterable[str]) -> pd.DataFrame:
    """Coerce listed columns to numeric where present; invalid values become NaN."""
    for c in cols:
        if c in df.columns:
            df[c] = pd.to_numeric(df[c], errors="coerce")
    return df


def savefig_multi(out_base: Path, formats: Tuple[str, ...], dpi: int) -> None:
    """
    Save the current matplotlib figure to multiple formats.
    - Vector formats: PDF/SVG saved without explicit DPI.
    - Raster formats: DPI applied.
    """
    plt.tight_layout()
    for fmt in formats:
        p = out_base.with_suffix(f".{fmt}")
        if fmt.lower() in ("pdf", "svg"):
            plt.savefig(p)
        else:
            plt.savefig(p, dpi=dpi)
    plt.close()


def flatten_group_summary_columns(group_df: pd.DataFrame) -> pd.DataFrame:
    """
    Flatten MultiIndex columns (if any) into single strings:
      (metric, stat) -> "metric_stat"
    """
    df = group_df.copy()
    if isinstance(df.columns, pd.MultiIndex):
        df.columns = ["_".join([str(x) for x in tup if str(x) != ""]) for tup in df.columns]
    return df


def apply_plot_style() -> None:
    """Centralized style setup to keep all figures consistent and thesis-friendly."""
    sns.set_theme(style="whitegrid", context="paper", font_scale=1.2)
    plt.rcParams.update(
        {
            "figure.figsize": (7.2, 4.2),
            "figure.dpi": 120,
            "savefig.bbox": "tight",
            "axes.titlesize": 13,
            "axes.labelsize": 12,
            "legend.fontsize": 10,
            "xtick.labelsize": 10,
            "ytick.labelsize": 10,
            "axes.grid": True,
            "grid.alpha": 0.25,
            "axes.spines.top": False,
            "axes.spines.right": False,
        }
    )


def ordered_categories(df: pd.DataFrame) -> pd.DataFrame:
    """
    Apply ordered categorical types to ensure stable axis ordering:
      - band_ghz: 2.4, 5, 6
      - distance: near, mid, far
      - scenario: tcp_dl, tcp_ul, udp (if present)
    """
    out = df.copy()
    if "band_ghz" in out.columns:
        out["band_ghz"] = out["band_ghz"].map(normalize_band)
        out["band_ghz"] = pd.Categorical(out["band_ghz"], categories=BANDS, ordered=True)
    if "distance" in out.columns:
        out["distance"] = pd.Categorical(out["distance"], categories=DISTS, ordered=True)
    if "scenario" in out.columns:
        sc = sorted(out["scenario"].dropna().unique(), key=scenario_sort_key)
        out["scenario"] = pd.Categorical(out["scenario"], categories=sc, ordered=True)
    return out


def ci95_halfwidth(std: pd.Series, n: pd.Series) -> pd.Series:
    """
    Half-width of the 95% confidence interval for the mean (normal approximation):
      hw = 1.96 * std / sqrt(n)
    CI is only defined for n>1; n<=1 returns NaN.
    """
    with np.errstate(divide="ignore", invalid="ignore"):
        hw = 1.96 * std / np.sqrt(n)
    return hw.where(n > 1)


# ============================================================
# Steady-state plots (group_summary)
# ============================================================

def plot_steady_distance_bars(
    g: pd.DataFrame,
    scenario: str,
    metric: str,
    out_dir: Path,
    formats: Tuple[str, ...],
    dpi: int,
) -> None:
    """
    Steady-state bar chart:
      x-axis: distance class
      grouped bars: band
      y-axis: metric mean (with 95% CI error bars)
    For UDP, if multiple offered loads exist, a separate figure is emitted per load.
    """
    mean_col = f"{metric}_mean"
    std_col = f"{metric}_std"
    n_col = f"{metric}_count"

    df = g[g["scenario"] == scenario].copy()
    if df.empty or mean_col not in df.columns:
        return

    if scenario == "udp" and df["offered_load_mbps"].notna().any():
        loads = sorted(df["offered_load_mbps"].dropna().unique())
        for load in loads:
            sub = df[np.isclose(df["offered_load_mbps"], load)]
            _plot_one_bar(sub, scenario, metric, out_dir, formats, dpi, suffix=f"load{int(load)}")
    else:
        _plot_one_bar(df, scenario, metric, out_dir, formats, dpi, None)


def _plot_one_bar(
    df: pd.DataFrame,
    scenario: str,
    metric: str,
    out_dir: Path,
    formats: Tuple[str, ...],
    dpi: int,
    suffix: Optional[str],
) -> None:
    """
    Implementation of the grouped distance×band bar chart for a single scenario (and optional UDP load).
    """
    mean_col = f"{metric}_mean"
    std_col = f"{metric}_std"
    n_col = f"{metric}_count"

    d = ordered_categories(df)
    d = coerce_numeric(d, [mean_col, std_col, n_col])
    d["ci95"] = ci95_halfwidth(d[std_col], d[n_col])

    # Pivot to distance rows and band columns for grouped bars.
    pv = (
        d.pivot_table(index="distance", columns="band_ghz", values=mean_col, aggfunc="mean")
        .reindex(DISTS)
        .reindex(columns=BANDS)
    )
    pv_ci = (
        d.pivot_table(index="distance", columns="band_ghz", values="ci95", aggfunc="mean")
        .reindex(DISTS)
        .reindex(columns=BANDS)
    )

    x = np.arange(len(DISTS))
    width = 0.8 / len(BANDS)

    plt.figure()
    ax = plt.gca()

    for i, b in enumerate(BANDS):
        xpos = x + i * width - (len(BANDS) - 1) * width / 2
        ax.bar(xpos, pv[b], width, label=f"{b} GHz")
        ax.errorbar(xpos, pv[b], yerr=pv_ci[b], fmt="none", capsize=3)

    ax.set_xticks(x)
    ax.set_xticklabels(DISTS)
    ax.set_xlabel("Distance class")
    ax.set_ylabel(metric.replace("_", " "))
    title = f"{scenario}: {metric.replace('_', ' ')} (mean ±95% CI)"
    if suffix:
        title += f" @ {suffix}"
    ax.set_title(title)
    ax.legend()

    fname = f"steady_bar_{scenario}_{metric}" + (f"_{suffix}" if suffix else "")
    savefig_multi(out_dir / fname, formats, dpi)


def plot_heatmap_distance_band(
    g: pd.DataFrame,
    scenario: str,
    metric: str,
    out_dir: Path,
    formats: Tuple[str, ...],
    dpi: int,
) -> None:
    """
    Heatmap:
      rows: distance class
      cols: band
      cells: metric mean
    For UDP, emits one heatmap per offered load.
    """
    mean_col = f"{metric}_mean"
    df = g[g["scenario"] == scenario]
    if df.empty or mean_col not in df.columns:
        return

    df = ordered_categories(df)

    def draw(hdf: pd.DataFrame, suffix: Optional[str]) -> None:
        pv = (
            hdf.pivot_table(index="distance", columns="band_ghz", values=mean_col, aggfunc="mean")
            .reindex(DISTS)
            .reindex(columns=BANDS)
        )
        plt.figure(figsize=(7.2, 4.6))
        sns.heatmap(
            pv,
            annot=True,
            fmt=".2f",
            linewidths=0.5,
            cbar_kws={"label": metric.replace("_", " ")},
        )
        title = f"{scenario}: heatmap {metric.replace('_', ' ')}"
        if suffix:
            title += f" @ {suffix}"
        plt.title(title)
        plt.xlabel("Band (GHz)")
        plt.ylabel("Distance class")

        fname = f"steady_heat_{scenario}_{metric}" + (f"_{suffix}" if suffix else "")
        savefig_multi(out_dir / fname, formats, dpi)

    if scenario == "udp" and df["offered_load_mbps"].notna().any():
        for load in sorted(df["offered_load_mbps"].dropna().unique()):
            draw(df[np.isclose(df["offered_load_mbps"], load)], f"load{int(load)}")
    else:
        draw(df, None)

# ============================================================
# UDP load curves (group_summary)
# ============================================================

def plot_udp_load_curves(
    g: pd.DataFrame,
    metric: str,
    out_dir: Path,
    formats: Tuple[str, ...],
    dpi: int,
) -> None:
    """
    UDP curves:
      x-axis: offered load (Mbps)
      y-axis: metric mean (with 95% CI shaded)
      one figure per distance, line per band
    """
    scenario = "udp"
    mean_col = f"{metric}_mean"
    std_col = f"{metric}_std"
    n_col = f"{metric}_count"

    df = g[g["scenario"] == scenario].copy()
    if df.empty or mean_col not in df.columns:
        return

    df = ordered_categories(df)
    df = coerce_numeric(df, [mean_col, std_col, n_col, "offered_load_mbps"])
    df = df[df["offered_load_mbps"].notna()].copy()
    if df.empty:
        return

    df["ci95"] = ci95_halfwidth(df[std_col], df[n_col])

    for dist in DISTS:
        sub = df[df["distance"] == dist].copy()
        if sub.empty:
            continue

        plt.figure()
        ax = plt.gca()

        for band in BANDS:
            s = sub[sub["band_ghz"] == band].sort_values("offered_load_mbps")
            if s.empty:
                continue

            x = s["offered_load_mbps"].values
            y = s[mean_col].values
            ci = s["ci95"].values

            ax.plot(x, y, marker="o", linewidth=2, label=f"{band} GHz")
            if np.isfinite(ci).any():
                ax.fill_between(x, y - ci, y + ci, alpha=0.18)

        ax.set_xlabel("Offered load (Mbps)")
        ax.set_ylabel(metric.replace("_", " "))
        ax.set_title(f"udp: {metric.replace('_',' ')} vs load @ distance={dist}")
        ax.legend()
        ax.margins(x=0.02)

        fname = f"udp_curve_{metric}_dist{dist}"
        savefig_multi(out_dir / fname, formats, dpi)

# ============================================================
# Timeseries plots (tidy_timeseries)
# ============================================================

def plot_timeseries_metric(
    tidy: pd.DataFrame,
    scenario: str,
    metric: str,
    out_dir: Path,
    formats: Tuple[str, ...],
    dpi: int,
    max_lines: int,
) -> None:
    """
    Time-domain figure for one (scenario, metric).
    The plot shows mean time series with 95% CI shaded after aggregating over seeds.
    To prevent overly busy figures, the number of plotted lines is capped by max_lines.
    """
    needed = {"time_s", "scenario", "band_ghz", "distance", "metric", "value"}
    if not needed.issubset(tidy.columns):
        return

    df = tidy[(tidy["scenario"] == scenario) & (tidy["metric"] == metric)].copy()
    if df.empty:
        return

    df = ordered_categories(df)
    df = coerce_numeric(df, ["time_s", "value", "offered_load_mbps", "seed"])

    # Aggregate across runs for each time/bin and factor point.
    agg = (
        df.groupby(
            ["time_s", "band_ghz", "distance", "offered_load_mbps"],
            dropna=False,
            observed=False,
        )["value"]
        .agg(["mean", "std", "count"])
        .reset_index()
    )
    agg["ci95"] = ci95_halfwidth(agg["std"], agg["count"])

    # For UDP, optionally split by offered load (one figure per load).
    if scenario == "udp" and agg["offered_load_mbps"].notna().any():
        for load in sorted(agg["offered_load_mbps"].dropna().unique()):
            _draw_ts(
                agg[np.isclose(agg["offered_load_mbps"], load)],
                scenario, metric, out_dir, formats, dpi,
                suffix=f"load{int(load)}", max_lines=max_lines
            )
    else:
        _draw_ts(agg, scenario, metric, out_dir, formats, dpi, None, max_lines)


def _draw_ts(
    df: pd.DataFrame,
    scenario: str,
    metric: str,
    out_dir: Path,
    formats: Tuple[str, ...],
    dpi: int,
    suffix: Optional[str],
    max_lines: int,
) -> None:
    """
    Implementation detail: draws a single time-series figure from aggregated data.
    Lines are labeled as "<band>/<distance>".
    """
    plt.figure(figsize=(7.6, 4.6))
    ax = plt.gca()

    lines = 0
    for dist in DISTS:
        for band in BANDS:
            s = df[(df["distance"] == dist) & (df["band_ghz"] == band)]
            if s.empty:
                continue
            s = s.sort_values("time_s")
            ax.plot(s["time_s"], s["mean"], label=f"{band}/{dist}")
            ax.fill_between(s["time_s"], s["mean"] - s["ci95"], s["mean"] + s["ci95"], alpha=0.12)
            lines += 1
            if lines >= max_lines:
                break
        if lines >= max_lines:
            break

    ax.set_xlabel("Time (s)")
    ax.set_ylabel(metric.replace("_", " "))
    title = f"{scenario}: {metric.replace('_', ' ')} (mean ±95% CI)"
    if suffix:
        title += f" @ {suffix}"
    ax.set_title(title)
    ax.legend(fontsize=8, ncol=2)

    fname = f"ts_{scenario}_{metric}" + (f"_{suffix}" if suffix else "")
    savefig_multi(out_dir / fname, formats, dpi)


# ============================================================
# Main
# ============================================================

def main() -> None:
    """
    End-to-end plotting workflow:
      1) Load collected datasets (tidy_timeseries + group_summary).
      2) Create output subdirectories by plot family.
      3) Produce:
         - steady-state distance bars + heatmaps for selected metrics
         - UDP load curves for selected metrics
         - Time-series plots for all available metrics and scenarios
    """
    ap = argparse.ArgumentParser("Thesis-quality plots for ter-sim")
    ap.add_argument("--in-dir", default="")
    ap.add_argument("--out-dir", default="")
    ap.add_argument("--formats", nargs="*", default=["pdf", "png"])
    ap.add_argument("--dpi", type=int, default=260)
    ap.add_argument("--max-ts-lines", type=int, default=9)
    args = ap.parse_args()

    proj = project_root_from_this_file()

    base_in = Path(args.in_dir).resolve() if args.in_dir else proj / "results" / "collected"
    out_dir = Path(args.out_dir).resolve() if args.out_dir else proj / "results" / "plots_thesis"

    ensure_dir(out_dir)
    apply_plot_style()

    # Load inputs
    tidy = safe_read_csv(base_in / "tidy_timeseries.csv")
    group = flatten_group_summary_columns(safe_read_csv(base_in / "group_summary.csv"))
    group["band_ghz"] = group["band_ghz"].map(normalize_band)
    group = ordered_categories(group)

    # Output subdirectories
    out_steady = out_dir / "steady"
    out_heat = out_dir / "heatmaps"
    out_udp = out_dir / "udp_load"
    out_ts = out_dir / "timeseries"
    for d in [out_steady, out_heat, out_udp, out_ts]:
        ensure_dir(d)

    # Select a focused metric set for "steady" plots if present in group_summary.
    metrics = [
        m for m in [
            "throughput_mean_mbps",
            "loss_mean_pct",
            "rtt_p95_ms",
            "rtt_p99_ms",
            "jitter_p95_ms",
            "jitter_p99_ms",
            "probe_rtt_p95_ms_last",
            "probe_rtt_p99_ms_last",
        ]
        if f"{m}_mean" in group.columns
    ]

    scenarios = sorted(group["scenario"].dropna().unique(), key=scenario_sort_key)

    # ---- Steady + heatmaps
    total = len(scenarios) * len(metrics)
    done = 0
    print("==> Phase: steady + heatmaps")
    for s in scenarios:
        for m in metrics:
            plot_steady_distance_bars(group, s, m, out_steady, tuple(args.formats), args.dpi)
            plot_heatmap_distance_band(group, s, m, out_heat, tuple(args.formats), args.dpi)
            done += 1
            progress_bar(done, total, f"{s}/{m}")

    # ---- UDP load curves
    print("==> Phase: udp load curves")
    done = 0
    for m in metrics:
        plot_udp_load_curves(group, m, out_udp, tuple(args.formats), args.dpi)
        done += 1
        progress_bar(done, len(metrics), f"udp/{m}")

    # ---- Timeseries
    print("==> Phase: timeseries")
    # If tidy_timeseries.csv is wide (one column per metric), convert to long format.
    if "metric" not in tidy.columns:
        id_cols = [
            c for c in tidy.columns
            if c in ["time_s", "scenario", "band_ghz", "distance", "seed", "offered_load_mbps", "run_id"]
        ]
        val_cols = [c for c in tidy.columns if c not in id_cols]
        tidy = tidy.melt(id_vars=id_cols, value_vars=val_cols, var_name="metric", value_name="value")

    ts_metrics = sorted(tidy["metric"].dropna().unique())
    jobs = [(s, m) for s in scenarios for m in ts_metrics]
    done = 0
    for s, m in jobs:
        plot_timeseries_metric(tidy, s, m, out_ts, tuple(args.formats), args.dpi, args.max_ts_lines)
        done += 1
        progress_bar(done, len(jobs), f"{s}/{m}")

    print("\n==> Plotting finished successfully")
    print("Output:", out_dir)


if __name__ == "__main__":
    main()