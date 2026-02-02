#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
make_thesis_artifacts.py

Thesis-oriented plotting for Chapter 4 / T6 (Coverage / Spatial Performance).

This script is aligned with Chapter 4 "Reading Guide":
- Throughput (primary KPI): summarize by Band × Placement (near/mid/far), and show degradation vs distance.
- Latency: report distributions via CDF (ECDF).
- UDP behavior: report achieved behavior indicators available in the dataset (loss/jitter),
  (offered-load curves are only possible if an "offered_load" column exists).
- Heatmaps: keep heatmaps ONLY for matrix-like summaries (distance × band/frequency),
  not as the default for every metric.

Input (default):
  /home/lord/projet-ter/results/heatmap/single-ap/<ap>/heatmap_runs.csv

Output:
  /home/lord/projet-ter/results/heatmap/single-ap/<ap>/thesis_artifacts

Dependencies:
  pandas, numpy, plotly, kaleido

Run:
  python3 scripts/make_thesis_artifacts.py --ap u7pro
  python3 scripts/make_thesis_artifacts.py --ap u7pro --profile full
"""

from __future__ import annotations

import argparse
import math
from pathlib import Path
from typing import Optional, Tuple, List

import numpy as np
import pandas as pd

import plotly.express as px
import plotly.graph_objects as go


# ----------------------------
# Project paths / defaults
# ----------------------------

# Compute project root from script location: <root>/scripts/make_thesis_artifacts.py
SCRIPT_PATH = Path(__file__).resolve()
PROJECT_ROOT = SCRIPT_PATH.parents[1]  # /home/lord/projet-ter

BASE_DIR = PROJECT_ROOT / "results" / "heatmap" / "single-ap"
PX_TEMPLATE = "plotly_white"


# ----------------------------
# Small utilities
# ----------------------------

def safe_mkdir(p: Path) -> None:
    """Create directory (including parents) if missing."""
    p.mkdir(parents=True, exist_ok=True)


def normalize_band(x: Optional[str]) -> Optional[str]:
    """
    Normalize band labels into canonical strings:
      - 2.4g / 5g / 6g
    """
    if x is None or (isinstance(x, float) and math.isnan(x)):
        return None
    s = str(x).strip().lower()
    if s in ("2.4", "2g", "2.4g", "24g", "2p4g"):
        return "2.4g"
    if s in ("5", "5g", "5ghz"):
        return "5g"
    if s in ("6", "6g", "6ghz"):
        return "6g"
    return s


def normalize_percent_column(df: pd.DataFrame, col: str) -> pd.DataFrame:
    """
    Ensure a "percent" column is truly in 0..100.
    If it looks like a fraction (max <= 1.0), multiply by 100.
    """
    if col not in df.columns:
        return df
    s = pd.to_numeric(df[col], errors="coerce")
    if s.notna().any() and s.max() <= 1.0:
        df[col] = s * 100.0
    else:
        df[col] = s
    return df


def metric_exists(df: pd.DataFrame, col: str) -> bool:
    """True if the metric column exists and has at least one non-null value."""
    return col in df.columns and df[col].notna().any()


def save_plot(fig: go.Figure, out_dir: Path, name: str) -> None:
    """
    Save plot as both interactive HTML and thesis-friendly PNG.
    PNG export requires kaleido; if it fails, a warning file is written.
    """
    safe_mkdir(out_dir)

    png_path = out_dir / f"{name}.png"


    try:
        fig.write_image(str(png_path), scale=2)
    except Exception as e:
        (out_dir / f"{name}.PNG_EXPORT_FAILED.txt").write_text(
            "PNG export failed. Install kaleido:\n"
            "  pip install -U kaleido\n\n"
            f"Error:\n{e}\n",
            encoding="utf-8",
        )


# ----------------------------
# Data preparation (aligned with Chapter 4 semantics)
# ----------------------------

def add_frequency_labels(df: pd.DataFrame) -> pd.DataFrame:
    """
    Add display columns for frequency/band.
    For thesis plots, Chapter 4 comparisons are primarily by band (2.4/5/6).
    """
    df = df.copy()

    df["band_norm"] = df["band"].apply(normalize_band) if "band" in df.columns else None

    if "freq_ghz" in df.columns:
        df["freq_ghz_num"] = pd.to_numeric(df["freq_ghz"], errors="coerce")
    else:
        df["freq_ghz_num"] = np.nan

    # Prefer band labels for most figures; keep freq label for heatmap x-axis if desired.
    def _freq_label(row: pd.Series) -> Optional[str]:
        if pd.notna(row.get("freq_ghz_num", np.nan)):
            return f"{row['freq_ghz_num']:.3f} GHz"
        if pd.notna(row.get("band_norm", None)):
            return str(row["band_norm"])
        return None

    df["freq_label"] = df.apply(_freq_label, axis=1)
    return df


def add_placement_bins(
    df: pd.DataFrame,
    bins: Tuple[float, float] = (3.0, 10.0),
    labels: Tuple[str, str, str] = ("near", "mid", "far"),
) -> pd.DataFrame:
    """
    Chapter 4 describes results by placement: near/mid/far.
    If you only have distance_m, we create placements via bins:

      near: distance <= bins[0]
      mid : bins[0] < distance < bins[1]
      far : distance >= bins[1]

    Default for your dataset (1,3,6,10,15):
      bins=(3,10) => near={1,3}, mid={6}, far={10,15}
    """
    df = df.copy()
    if "distance_m" not in df.columns:
        df["placement"] = None
        return df

    x = pd.to_numeric(df["distance_m"], errors="coerce")

    near_max, far_min = bins
    l_near, l_mid, l_far = labels

    placement = pd.Series(index=df.index, dtype="object")
    placement[x <= near_max] = l_near
    placement[(x > near_max) & (x < far_min)] = l_mid
    placement[x >= far_min] = l_far

    df["placement"] = placement
    return df


def prepare_df(csv_path: Path) -> pd.DataFrame:
    """
    Read CSV and normalize/prepare columns needed by thesis plots.
    """
    df = pd.read_csv(csv_path)

    # Parse core fields
    df["distance_m"] = pd.to_numeric(df["distance_m"], errors="coerce") if "distance_m" in df.columns else np.nan
    df["created_utc_dt"] = pd.to_datetime(df["created_utc"], errors="coerce", utc=True) if "created_utc" in df.columns else pd.NaT

    # Normalize percent columns (your dataset has mixed conventions)
    df = normalize_percent_column(df, "dl_lost_percent")
    df = normalize_percent_column(df, "ul_lost_percent")
    df = normalize_percent_column(df, "ping_loss_percent")

    # Add band/frequency helper labels
    df = add_frequency_labels(df)

    # Add placement buckets (near/mid/far) from distance
    df = add_placement_bins(df, bins=(3.0, 10.0), labels=("near", "mid", "far"))

    return df


# ----------------------------
# Plot building blocks
# ----------------------------

def pivot_mean_distance_band(df: pd.DataFrame, value_col: str) -> pd.DataFrame:
    """
    Create a pivot table for heatmaps: index=distance, columns=band_norm, values=mean(metric).
    """
    if not all(c in df.columns for c in ["distance_m", "band_norm", value_col]):
        return pd.DataFrame()

    tmp = df.copy()
    tmp[value_col] = pd.to_numeric(tmp[value_col], errors="coerce")
    tmp = tmp[pd.notna(tmp["distance_m"]) & pd.notna(tmp["band_norm"]) & pd.notna(tmp[value_col])]
    if tmp.empty:
        return pd.DataFrame()

    p = tmp.pivot_table(index="distance_m", columns="band_norm", values=value_col, aggfunc="mean").sort_index()

    # Sort band columns in the expected order
    order = ["2.4g", "5g", "6g"]
    cols = [c for c in order if c in p.columns] + [c for c in p.columns if c not in order]
    p = p.reindex(cols, axis=1)

    # Make distance categorical labels for cleaner thesis heatmaps
    p.index = p.index.round(2).astype(str)
    return p


def make_heatmap_distance_band(
    df: pd.DataFrame,
    value_col: str,
    title: str,
    unit: str,
    out_dir: Path,
    name: str,
) -> None:
    """Heatmap for distance × band (mean value)."""
    p = pivot_mean_distance_band(df, value_col)
    if p.empty:
        return

    fig = px.imshow(
        p,
        aspect="auto",
        origin="lower",
        color_continuous_scale="Viridis",
        labels=dict(x="Band", y="Distance (m)", color=f"{value_col} ({unit})"),
        title=title,
        template=PX_TEMPLATE,
    )
    fig.update_layout(margin=dict(l=60, r=20, t=60, b=50), title_x=0.02)
    save_plot(fig, out_dir, name)


def make_heatmap_relative_drop(
    df: pd.DataFrame,
    value_col: str,
    title: str,
    out_dir: Path,
    name: str,
) -> None:
    """
    Heatmap of relative drop (%) per band:
      drop% = (best - value) / best * 100

    This is useful when the absolute metric is capped (e.g., DL throughput near 300 Mbps).
    """
    p = pivot_mean_distance_band(df, value_col)
    if p.empty:
        return

    p_num = p.copy()
    for c in p_num.columns:
        p_num[c] = pd.to_numeric(p_num[c], errors="coerce")

    best = p_num.max(axis=0)
    rel = (best - p_num).divide(best) * 100.0

    fig = px.imshow(
        rel,
        aspect="auto",
        origin="lower",
        color_continuous_scale="Viridis",
        labels=dict(x="Band", y="Distance (m)", color="Drop (%)"),
        title=title,
        template=PX_TEMPLATE,
    )
    fig.update_layout(margin=dict(l=60, r=20, t=60, b=50), title_x=0.02)
    save_plot(fig, out_dir, name)


def mean_ci_frame(df: pd.DataFrame, value_col: str, group_cols: List[str]) -> pd.DataFrame:
    """
    Compute mean and a simple 95% CI using SEM:
      CI = mean ± 1.96 * (std / sqrt(n))

    This matches the "compact cross-condition comparisons" spirit in Chapter 4.
    """
    tmp = df.copy()
    tmp[value_col] = pd.to_numeric(tmp[value_col], errors="coerce")
    tmp = tmp.dropna(subset=group_cols + [value_col])
    if tmp.empty:
        return pd.DataFrame()

    g = tmp.groupby(group_cols)[value_col].agg(["mean", "count", "std"]).reset_index()
    g["sem"] = g["std"] / np.sqrt(g["count"].clip(lower=1))
    g["ci_low"] = g["mean"] - 1.96 * g["sem"]
    g["ci_high"] = g["mean"] + 1.96 * g["sem"]
    return g


def make_line_vs_distance_by_band(
    df: pd.DataFrame,
    value_col: str,
    title: str,
    unit: str,
    out_dir: Path,
    name: str,
    y_from_zero: bool = True,
) -> None:
    """
    Line plot: mean(metric) vs distance, with band overlays and 95% CI.
    """
    need = ["distance_m", "band_norm", value_col]
    if not all(c in df.columns for c in need):
        return

    g = mean_ci_frame(df, value_col, group_cols=["band_norm", "distance_m"])
    if g.empty:
        return

    fig = go.Figure()
    for band in ["2.4g", "5g", "6g"]:
        gb = g[g["band_norm"] == band].sort_values("distance_m")
        if gb.empty:
            continue

        fig.add_trace(go.Scatter(
            x=gb["distance_m"], y=gb["mean"],
            mode="lines+markers",
            name=band,
        ))
        # CI band
        fig.add_trace(go.Scatter(
            x=pd.concat([gb["distance_m"], gb["distance_m"][::-1]]),
            y=pd.concat([gb["ci_high"], gb["ci_low"][::-1]]),
            fill="toself",
            line=dict(width=0),
            showlegend=False,
            opacity=0.2,
            name=f"{band} CI",
        ))

    fig.update_layout(
        template=PX_TEMPLATE,
        title=title,
        xaxis_title="Distance (m)",
        yaxis_title=f"{value_col} ({unit})",
        margin=dict(l=60, r=20, t=60, b=50),
        title_x=0.02,
        legend_title_text="Band",
    )

    fig.update_xaxes(tickformat=".2f")
    if y_from_zero:
        fig.update_yaxes(rangemode="tozero")

    save_plot(fig, out_dir, name)


def make_bar_band_by_placement(
    df: pd.DataFrame,
    value_col: str,
    title: str,
    unit: str,
    out_dir: Path,
    name: str,
) -> None:
    """
    Bar chart aligned with Chapter 4 comparisons:
    - Within a fixed placement across bands.
    We show mean with CI error bars.
    """
    need = ["placement", "band_norm", value_col]
    if not all(c in df.columns for c in need):
        return

    g = mean_ci_frame(df, value_col, group_cols=["placement", "band_norm"])
    if g.empty:
        return

    # enforce placement order
    placement_order = ["near", "mid", "far"]
    g["placement"] = pd.Categorical(g["placement"], categories=placement_order, ordered=True)

    fig = px.bar(
        g.sort_values(["placement", "band_norm"]),
        x="placement",
        y="mean",
        color="band_norm",
        barmode="group",
        error_y=(g["ci_high"] - g["mean"]),
        error_y_minus=(g["mean"] - g["ci_low"]),
        template=PX_TEMPLATE,
        title=title,
        labels={
            "placement": "Placement",
            "mean": f"{value_col} ({unit})",
            "band_norm": "Band",
        },
    )
    fig.update_layout(margin=dict(l=60, r=20, t=60, b=50), title_x=0.02)
    save_plot(fig, out_dir, name)


def make_cdf_by_placement_with_band_overlays(
    df: pd.DataFrame,
    value_col: str,
    title_prefix: str,
    unit: str,
    out_dir: Path,
    name_prefix: str,
) -> None:
    """
    CDF plots (ECDF) for latency-like metrics, per placement, with band overlays.
    This matches Chapter 4: "Latency (distributional reporting) ... presented as CDF plots".
    """
    if not metric_exists(df, value_col):
        return
    if "placement" not in df.columns or "band_norm" not in df.columns:
        return

    tmp = df.copy()
    tmp[value_col] = pd.to_numeric(tmp[value_col], errors="coerce")
    tmp = tmp.dropna(subset=["placement", "band_norm", value_col])
    if tmp.empty:
        return

    for placement in ["near", "mid", "far"]:
        dp = tmp[tmp["placement"] == placement]
        if dp.empty:
            continue

        fig = go.Figure()
        for band in ["2.4g", "5g", "6g"]:
            vals = np.sort(dp.loc[dp["band_norm"] == band, value_col].to_numpy())
            if len(vals) < 2:
                continue
            y = np.arange(1, len(vals) + 1) / len(vals)
            fig.add_trace(go.Scatter(x=vals, y=y, mode="lines", name=band))

        fig.update_layout(
            template=PX_TEMPLATE,
            title=f"{title_prefix} — {placement}",
            xaxis_title=f"{value_col} ({unit})",
            yaxis_title="CDF",
            margin=dict(l=60, r=20, t=60, b=50),
            title_x=0.02,
            legend_title_text="Band",
        )
        fig.update_yaxes(range=[0, 1])
        save_plot(fig, out_dir, f"{name_prefix}_{placement}")


def make_scatter_throughput_vs_rssi(
    df: pd.DataFrame,
    thr_col: str,
    out_dir: Path,
    name: str,
    title: str,
) -> None:
    """
    Scatter: throughput vs RSSI (signal_dbm), colored by band.
    Useful to explain *why* throughput degrades with path loss.
    """
    if not (metric_exists(df, thr_col) and metric_exists(df, "signal_dbm")):
        return
    if "band_norm" not in df.columns:
        return

    tmp = df.copy()
    tmp[thr_col] = pd.to_numeric(tmp[thr_col], errors="coerce")
    tmp["signal_dbm"] = pd.to_numeric(tmp["signal_dbm"], errors="coerce")
    tmp = tmp.dropna(subset=[thr_col, "signal_dbm", "band_norm"])
    if tmp.empty:
        return

    fig = px.scatter(
        tmp,
        x="signal_dbm",
        y=thr_col,
        color="band_norm",
        hover_data=[c for c in ["distance_m", "placement", "run_id"] if c in tmp.columns],
        template=PX_TEMPLATE,
        title=title,
        opacity=0.85,
        trendline="ols" if len(tmp) >= 20 else None,
    )
    fig.update_layout(margin=dict(l=60, r=20, t=60, b=50), title_x=0.02)
    save_plot(fig, out_dir, name)


def make_timeseries(
    df: pd.DataFrame,
    value_col: str,
    title: str,
    unit: str,
    out_dir: Path,
    name: str,
) -> None:
    """
    Time-domain evidence (Chapter 4 stability). Only plotted if created_utc is parseable.
    """
    if not metric_exists(df, value_col):
        return
    if "created_utc_dt" not in df.columns or df["created_utc_dt"].isna().all():
        return

    tmp = df.copy()
    tmp[value_col] = pd.to_numeric(tmp[value_col], errors="coerce")
    tmp = tmp.dropna(subset=["created_utc_dt", value_col])
    if tmp.empty:
        return

    fig = px.scatter(
        tmp.sort_values("created_utc_dt"),
        x="created_utc_dt",
        y=value_col,
        color="band_norm" if "band_norm" in tmp.columns else None,
        hover_data=[c for c in ["distance_m", "placement", "run_id"] if c in tmp.columns],
        template=PX_TEMPLATE,
        title=title,
        opacity=0.85,
    )
    fig.update_layout(
        margin=dict(l=60, r=20, t=60, b=50),
        title_x=0.02,
        xaxis_title="Time (UTC)",
        yaxis_title=f"{value_col} ({unit})",
    )
    save_plot(fig, out_dir, name)


# ----------------------------
# Main
# ----------------------------

def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--ap", required=True, help="AP name (e.g., u7pro)")
    parser.add_argument(
        "--csv",
        default="",
        help="Optional custom path to heatmap_runs.csv. If empty, uses the default per-AP path.",
    )
    parser.add_argument(
        "--profile",
        choices=["thesis", "full"],
        default="thesis",
        help="thesis: minimal plots aligned with Chapter 4 reading guide; full: also emit extra heatmaps/timeseries.",
    )
    args = parser.parse_args()

    ap = args.ap.strip()

    # Input CSV
    if args.csv.strip():
        csv_path = Path(args.csv).expanduser()
    else:
        csv_path = BASE_DIR / ap / "heatmap_runs.csv"

    if not csv_path.exists():
        raise SystemExit(f"CSV not found: {csv_path}")

    # Output directory
    out_dir = BASE_DIR / ap / "thesis_artifacts"
    safe_mkdir(out_dir)

    df = prepare_df(csv_path)

    # Traceability
    (out_dir / "INFO.txt").write_text(
        "Thesis artifacts generated from:\n"
        f"  {csv_path}\n\n"
        f"Rows: {len(df)}\n"
        f"Columns: {', '.join(df.columns)}\n\n"
        "Placement bins used:\n"
        "  near: distance <= 3m\n"
        "  mid : 3m < distance < 10m\n"
        "  far : distance >= 10m\n",
        encoding="utf-8",
    )

    # ----------------------------
    # Throughput (Primary KPI) — Chapter 4
    # ----------------------------
    # 1) Compare within placement across bands (bar)
    make_bar_band_by_placement(df, "ul_mbps", "UL Throughput by Placement (Band overlays)", "Mbps", out_dir, "bar_ul_by_placement")

    # 2) Degradation vs distance (line)
    make_line_vs_distance_by_band(df, "ul_mbps", "UL Throughput vs Distance (by Band)", "Mbps", out_dir, "line_ul_vs_distance", y_from_zero=True)

    # 3) Heatmap summary (keep only where it makes sense)
    make_heatmap_distance_band(df, "ul_mbps", "Heatmap: UL Throughput (mean) — distance × band", "Mbps", out_dir, "heatmap_ul_mbps")

    # DL is capped in many setups; add a relative drop heatmap for interpretability
    make_heatmap_relative_drop(df, "dl_mbps", "Heatmap: DL Throughput Drop (%) — distance × band", out_dir, "heatmap_dl_drop_percent")

    # Explain throughput via RSSI correlation
    make_scatter_throughput_vs_rssi(df, "ul_mbps", out_dir, "scatter_ul_vs_rssi", "UL Throughput vs RSSI (colored by band)")

    # ----------------------------
    # RSSI and Latency — Chapter 4
    # ----------------------------
    make_heatmap_distance_band(df, "signal_dbm", "Heatmap: RSSI (Signal dBm) — distance × band", "dBm", out_dir, "heatmap_signal_dbm")
    make_line_vs_distance_by_band(df, "signal_dbm", "RSSI vs Distance (by Band)", "dBm", out_dir, "line_rssi_vs_distance", y_from_zero=False)

    # Latency: CDF per placement with band overlays
    make_cdf_by_placement_with_band_overlays(
        df, "ping_rtt_avg_ms", "CDF: Ping RTT (avg samples)", "ms", out_dir, "cdf_ping_rtt_avg_ms"
    )
    # Heatmap summary for RTT (mean)
    make_heatmap_distance_band(df, "ping_rtt_avg_ms", "Heatmap: Ping RTT (mean) — distance × band", "ms", out_dir, "heatmap_ping_rtt_avg_ms")

    # ----------------------------
    # UDP behavior (loss / jitter) — Chapter 4
    # ----------------------------
    # Note: offered-load curves require an offered-load column; not present in your current CSV.
    make_heatmap_distance_band(df, "dl_lost_percent", "Heatmap: DL UDP Loss — distance × band", "%", out_dir, "heatmap_dl_udp_loss_percent")
    make_heatmap_distance_band(df, "ul_lost_percent", "Heatmap: UL UDP Loss — distance × band", "%", out_dir, "heatmap_ul_udp_loss_percent")
    make_heatmap_distance_band(df, "dl_jitter_ms", "Heatmap: DL UDP Jitter — distance × band", "ms", out_dir, "heatmap_dl_udp_jitter_ms")
    make_heatmap_distance_band(df, "ul_jitter_ms", "Heatmap: UL UDP Jitter — distance × band", "ms", out_dir, "heatmap_ul_udp_jitter_ms")

    make_line_vs_distance_by_band(df, "dl_lost_percent", "DL UDP Loss vs Distance (by Band)", "%", out_dir, "line_dl_udp_loss_vs_distance", y_from_zero=True)
    make_line_vs_distance_by_band(df, "ul_lost_percent", "UL UDP Loss vs Distance (by Band)", "%", out_dir, "line_ul_udp_loss_vs_distance", y_from_zero=True)
    make_line_vs_distance_by_band(df, "dl_jitter_ms", "DL UDP Jitter vs Distance (by Band)", "ms", out_dir, "line_dl_udp_jitter_vs_distance", y_from_zero=True)
    make_line_vs_distance_by_band(df, "ul_jitter_ms", "UL UDP Jitter vs Distance (by Band)", "ms", out_dir, "line_ul_udp_jitter_vs_distance", y_from_zero=True)

    # ----------------------------
    # Stability / Timeseries (optional / full profile)
    # ----------------------------
    if args.profile == "full":
        make_timeseries(df, "ul_mbps", "Timeseries: UL Throughput", "Mbps", out_dir, "ts_ul_mbps")
        make_timeseries(df, "dl_mbps", "Timeseries: DL Throughput", "Mbps", out_dir, "ts_dl_mbps")
        make_timeseries(df, "ping_rtt_avg_ms", "Timeseries: Ping RTT (avg)", "ms", out_dir, "ts_ping_rtt_avg_ms")

    print(f"Done.\nInput:  {csv_path}\nOutput: {out_dir}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())