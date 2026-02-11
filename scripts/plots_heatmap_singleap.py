#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
plots_heatmap_singleap.py

Thesis-oriented plotting for Chapter 4 / T6 (Coverage / Spatial Performance),
using matplotlib (and optional seaborn) with PNG-only outputs.

Read path (default):
  /home/lord/projet-ter/results/single-ap/<ap>/heatmap/heatmap_runs.csv

Write path:
  /home/lord/projet-ter/results/single-ap/<ap>/heatmap/artifacts

Run:
  python3 scripts/plots_heatmap_singleap.py --ap u7pro
  python3 scripts/plots_heatmap_singleap.py --ap u7pro --profile full
  python3 scripts/plots_heatmap_singleap.py --ap u7pro --no-seaborn
"""

from __future__ import annotations

import argparse
import json
import math
from datetime import datetime, timezone
from pathlib import Path
from typing import Optional, Tuple, List, Dict, Callable, Any

import numpy as np
import pandas as pd
import matplotlib.pyplot as plt

# Optional seaborn
try:
    import seaborn as sns  # type: ignore
    HAVE_SEABORN = True
except Exception:
    HAVE_SEABORN = False


# ----------------------------
# Project paths / defaults
# ----------------------------
SCRIPT_PATH = Path(__file__).resolve()
PROJECT_ROOT = SCRIPT_PATH.parents[1]  # /home/lord/projet-ter
BASE_DIR = PROJECT_ROOT / "results" / "single-ap"


# ----------------------------
# Constants / style
# ----------------------------
BAND_ORDER = ["2.4g", "5g", "6g"]
PLACEMENT_ORDER = ["near", "mid", "far"]


# ----------------------------
# Small utilities
# ----------------------------
def utc_now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


def safe_mkdir(p: Path) -> None:
    p.mkdir(parents=True, exist_ok=True)


def warn(msg: str) -> None:
    print(f"[WARN] {msg}", flush=True)


def set_theme(use_seaborn: bool = True) -> None:
    if use_seaborn and HAVE_SEABORN:
        sns.set_theme(style="whitegrid", context="talk")
    else:
        plt.style.use("default")


def save_plot(fig: plt.Figure, out_dir: Path, name: str, dpi: int = 220) -> Optional[Path]:
    """
    Save PNG only. Returns saved path on success, None on failure.
    """
    safe_mkdir(out_dir)
    out = out_dir / f"{name}.png"
    try:
        fig.tight_layout()
        fig.savefig(out, dpi=dpi)
        return out
    except Exception as e:
        warn(f"failed saving plot {name}: {type(e).__name__}: {e}")
        return None
    finally:
        plt.close(fig)


def metric_exists(df: pd.DataFrame, col: str) -> bool:
    return col in df.columns and df[col].notna().any()


def to_num_series(s: pd.Series) -> pd.Series:
    return pd.to_numeric(s, errors="coerce")


def choose_col(df: pd.DataFrame, candidates: List[str]) -> Optional[str]:
    for c in candidates:
        if c in df.columns:
            return c
    return None


# ----------------------------
# Domain normalization
# ----------------------------
def normalize_band(x: Optional[str]) -> Optional[str]:
    if x is None or (isinstance(x, float) and math.isnan(x)):
        return None
    s = str(x).strip().lower().replace(" ", "")
    if s in {"2.4", "2g", "2.4g", "24g", "2p4g", "24ghz"}:
        return "2.4g"
    if s in {"5", "5g", "5ghz"}:
        return "5g"
    if s in {"6", "6g", "6ghz"}:
        return "6g"
    return s


def normalize_percent_column(df: pd.DataFrame, col: str) -> pd.DataFrame:
    """
    Ensure percent column is in 0..100. If looks like 0..1, multiply by 100.
    """
    if col not in df.columns:
        return df
    s = to_num_series(df[col])
    if s.notna().any() and s.max() <= 1.0:
        df[col] = s * 100.0
    else:
        df[col] = s
    return df


def add_placement_bins(
    df: pd.DataFrame,
    bins: Tuple[float, float] = (3.0, 10.0),
    labels: Tuple[str, str, str] = ("near", "mid", "far"),
) -> pd.DataFrame:
    """
    near: distance <= bins[0]
    mid : bins[0] < distance < bins[1]
    far : distance >= bins[1]
    """
    out = df.copy()
    if "distance_m" not in out.columns:
        out["placement"] = None
        return out

    x = to_num_series(out["distance_m"])
    near_max, far_min = bins
    l_near, l_mid, l_far = labels

    placement = pd.Series(index=out.index, dtype="object")
    placement[x <= near_max] = l_near
    placement[(x > near_max) & (x < far_min)] = l_mid
    placement[x >= far_min] = l_far
    out["placement"] = placement
    return out


def add_frequency_labels(df: pd.DataFrame) -> pd.DataFrame:
    out = df.copy()

    out["band_norm"] = out["band"].apply(normalize_band) if "band" in out.columns else None
    if "freq_ghz" in out.columns:
        out["freq_ghz_num"] = to_num_series(out["freq_ghz"])
    else:
        out["freq_ghz_num"] = np.nan

    def _freq_label(row: pd.Series) -> Optional[str]:
        f = row.get("freq_ghz_num", np.nan)
        b = row.get("band_norm", None)
        if pd.notna(f):
            return f"{float(f):.3f} GHz"
        if pd.notna(b):
            return str(b)
        return None

    out["freq_label"] = out.apply(_freq_label, axis=1)
    return out


def prepare_df(csv_path: Path) -> pd.DataFrame:
    df = pd.read_csv(csv_path)

    # Core parsing
    df["distance_m"] = to_num_series(df["distance_m"]) if "distance_m" in df.columns else np.nan
    if "created_utc" in df.columns:
        df["created_utc_dt"] = pd.to_datetime(df["created_utc"], errors="coerce", utc=True)
    else:
        df["created_utc_dt"] = pd.NaT

    # Percent normalization
    df = normalize_percent_column(df, "dl_lost_percent")
    df = normalize_percent_column(df, "ul_lost_percent")
    df = normalize_percent_column(df, "ping_loss_percent")

    # Labels / bins
    df = add_frequency_labels(df)
    df = add_placement_bins(df, bins=(3.0, 10.0), labels=("near", "mid", "far"))

    return df


# ----------------------------
# Stats helpers
# ----------------------------
def ecdf(vals: np.ndarray) -> Tuple[np.ndarray, np.ndarray]:
    v = np.asarray(vals, dtype=float)
    v = v[np.isfinite(v)]
    if v.size == 0:
        return np.array([]), np.array([])
    v.sort()
    y = np.arange(1, v.size + 1) / v.size
    return v, y


def mean_ci_frame(df: pd.DataFrame, value_col: str, group_cols: List[str]) -> pd.DataFrame:
    """
    mean ± 1.96 * SEM
    """
    tmp = df.copy()
    if value_col not in tmp.columns:
        return pd.DataFrame()

    tmp[value_col] = to_num_series(tmp[value_col])
    tmp = tmp.dropna(subset=group_cols + [value_col])
    if tmp.empty:
        return pd.DataFrame()

    g = tmp.groupby(group_cols, observed=False)[value_col].agg(["mean", "count", "std"]).reset_index()
    g["sem"] = g["std"] / np.sqrt(g["count"].clip(lower=1))
    g["ci_low"] = g["mean"] - 1.96 * g["sem"]
    g["ci_high"] = g["mean"] + 1.96 * g["sem"]
    return g


def pivot_mean_distance_band(df: pd.DataFrame, value_col: str) -> pd.DataFrame:
    need = ["distance_m", "band_norm", value_col]
    if not all(c in df.columns for c in need):
        return pd.DataFrame()

    tmp = df.copy()
    tmp[value_col] = to_num_series(tmp[value_col])
    tmp = tmp[pd.notna(tmp["distance_m"]) & pd.notna(tmp["band_norm"]) & pd.notna(tmp[value_col])]
    if tmp.empty:
        return pd.DataFrame()

    p = tmp.pivot_table(
        index="distance_m",
        columns="band_norm",
        values=value_col,
        aggfunc="mean"
    ).sort_index()

    cols = [c for c in BAND_ORDER if c in p.columns] + [c for c in p.columns if c not in BAND_ORDER]
    p = p.reindex(cols, axis=1)

    # String labels on y-axis
    p.index = p.index.round(2).astype(str)
    return p


# ----------------------------
# Plot primitives (matplotlib)
# ----------------------------
def make_heatmap_distance_band(
    df: pd.DataFrame,
    value_col: str,
    title: str,
    unit: str,
    out_dir: Path,
    name: str,
    use_seaborn: bool = True,
) -> Optional[str]:
    p = pivot_mean_distance_band(df, value_col)
    if p.empty:
        warn(f"skip {name}: no data")
        return None

    vals = p.to_numpy(dtype=float)
    x_labels = list(p.columns)
    y_labels = list(p.index)

    set_theme(use_seaborn=use_seaborn)
    fig, ax = plt.subplots(figsize=(8.8, 5.4))

    if use_seaborn and HAVE_SEABORN:
        sns.heatmap(
            p.astype(float),
            ax=ax,
            cmap="viridis",
            cbar=True,
            cbar_kws={"label": f"{value_col} ({unit})"},
            annot=False
        )
        ax.invert_yaxis()  # نزدیک‌ترین فاصله پایین نمودار قرار گیرد (مشابه origin='lower')
    else:
        im = ax.imshow(vals, aspect="auto", origin="lower")
        ax.set_xticks(np.arange(len(x_labels)))
        ax.set_xticklabels(x_labels)
        ax.set_yticks(np.arange(len(y_labels)))
        ax.set_yticklabels(y_labels)
        cbar = fig.colorbar(im, ax=ax)
        cbar.set_label(f"{value_col} ({unit})")

    ax.set_title(title)
    ax.set_xlabel("Band")
    ax.set_ylabel("Distance (m)")

    out = save_plot(fig, out_dir, name)
    return out.name if out else None


def make_heatmap_relative_drop(
    df: pd.DataFrame,
    value_col: str,
    title: str,
    out_dir: Path,
    name: str,
    use_seaborn: bool = True,
) -> Optional[str]:
    p = pivot_mean_distance_band(df, value_col)
    if p.empty:
        warn(f"skip {name}: no data")
        return None

    p_num = p.apply(pd.to_numeric, errors="coerce")
    best = p_num.max(axis=0)
    rel = (best - p_num).divide(best) * 100.0

    set_theme(use_seaborn=use_seaborn)
    fig, ax = plt.subplots(figsize=(8.8, 5.4))

    if use_seaborn and HAVE_SEABORN:
        sns.heatmap(
            rel,
            ax=ax,
            cmap="viridis",
            cbar=True,
            cbar_kws={"label": "Drop (%)"},
            annot=False
        )
        ax.invert_yaxis()
    else:
        vals = rel.to_numpy(dtype=float)
        x_labels = list(rel.columns)
        y_labels = list(rel.index)
        im = ax.imshow(vals, aspect="auto", origin="lower")
        ax.set_xticks(np.arange(len(x_labels)))
        ax.set_xticklabels(x_labels)
        ax.set_yticks(np.arange(len(y_labels)))
        ax.set_yticklabels(y_labels)
        cbar = fig.colorbar(im, ax=ax)
        cbar.set_label("Drop (%)")

    ax.set_title(title)
    ax.set_xlabel("Band")
    ax.set_ylabel("Distance (m)")

    out = save_plot(fig, out_dir, name)
    return out.name if out else None


def make_line_vs_distance_by_band(
    df: pd.DataFrame,
    value_col: str,
    title: str,
    unit: str,
    out_dir: Path,
    name: str,
    y_from_zero: bool = True,
    use_seaborn: bool = True,
) -> Optional[str]:
    need = ["distance_m", "band_norm", value_col]
    if not all(c in df.columns for c in need):
        warn(f"skip {name}: missing required cols")
        return None

    g = mean_ci_frame(df, value_col, group_cols=["band_norm", "distance_m"])
    if g.empty:
        warn(f"skip {name}: no grouped data")
        return None

    set_theme(use_seaborn=use_seaborn)
    fig, ax = plt.subplots(figsize=(9.2, 5.4))

    for band in BAND_ORDER:
        gb = g[g["band_norm"] == band].sort_values("distance_m")
        if gb.empty:
            continue

        x = gb["distance_m"].to_numpy(float)
        y = gb["mean"].to_numpy(float)
        lo = gb["ci_low"].to_numpy(float)
        hi = gb["ci_high"].to_numpy(float)

        ax.plot(x, y, marker="o", label=band)
        ax.fill_between(x, lo, hi, alpha=0.2)

    ax.set_title(title)
    ax.set_xlabel("Distance (m)")
    ax.set_ylabel(f"{value_col} ({unit})")
    ax.legend(title="Band", loc="best")
    ax.grid(True, alpha=0.3)

    if y_from_zero:
        ymin, ymax = ax.get_ylim()
        ax.set_ylim(bottom=min(0.0, ymin), top=ymax)

    out = save_plot(fig, out_dir, name)
    return out.name if out else None


def make_bar_band_by_placement(
    df: pd.DataFrame,
    value_col: str,
    title: str,
    unit: str,
    out_dir: Path,
    name: str,
    use_seaborn: bool = True,
) -> Optional[str]:
    need = ["placement", "band_norm", value_col]
    if not all(c in df.columns for c in need):
        warn(f"skip {name}: missing required cols")
        return None

    g = mean_ci_frame(df, value_col, group_cols=["placement", "band_norm"])
    if g.empty:
        warn(f"skip {name}: no grouped data")
        return None

    # Ensure order
    g["placement"] = pd.Categorical(g["placement"], categories=PLACEMENT_ORDER, ordered=True)

    set_theme(use_seaborn=use_seaborn)
    fig, ax = plt.subplots(figsize=(9.2, 5.4))

    width = 0.22
    xi = np.arange(len(PLACEMENT_ORDER))

    for i, band in enumerate(BAND_ORDER):
        gb = g[g["band_norm"] == band].set_index("placement").reindex(PLACEMENT_ORDER)
        y = gb["mean"].to_numpy(float)
        yerr_low = (gb["mean"] - gb["ci_low"]).to_numpy(float)
        yerr_hi = (gb["ci_high"] - gb["mean"]).to_numpy(float)

        ax.bar(xi + (i - 1) * width, y, width=width, label=band)
        ax.errorbar(
            xi + (i - 1) * width,
            y,
            yerr=np.vstack([yerr_low, yerr_hi]),
            fmt="none",
            capsize=3,
            linewidth=1
        )

    ax.set_xticks(xi, PLACEMENT_ORDER)
    ax.set_title(title)
    ax.set_xlabel("Placement")
    ax.set_ylabel(f"{value_col} ({unit})")
    ax.legend(title="Band", loc="best")
    ax.grid(True, axis="y", alpha=0.3)

    out = save_plot(fig, out_dir, name)
    return out.name if out else None


def make_cdf_by_placement_with_band_overlays(
    df: pd.DataFrame,
    value_col: str,
    title_prefix: str,
    unit: str,
    out_dir: Path,
    name_prefix: str,
    use_seaborn: bool = True,
) -> List[str]:
    outs: List[str] = []
    if not metric_exists(df, value_col):
        warn(f"skip {name_prefix}: metric missing/empty")
        return outs
    if "placement" not in df.columns or "band_norm" not in df.columns:
        warn(f"skip {name_prefix}: placement/band missing")
        return outs

    tmp = df.copy()
    tmp[value_col] = to_num_series(tmp[value_col])
    tmp = tmp.dropna(subset=["placement", "band_norm", value_col])
    if tmp.empty:
        warn(f"skip {name_prefix}: no rows after cleaning")
        return outs

    for placement in PLACEMENT_ORDER:
        dp = tmp[tmp["placement"] == placement]
        if dp.empty:
            continue

        set_theme(use_seaborn=use_seaborn)
        fig, ax = plt.subplots(figsize=(8.8, 5.2))

        plotted = 0
        for band in BAND_ORDER:
            vals = dp.loc[dp["band_norm"] == band, value_col].to_numpy()
            x, y = ecdf(vals)
            if x.size < 2:
                continue
            ax.plot(x, y, label=band)
            plotted += 1

        if plotted == 0:
            plt.close(fig)
            continue

        ax.set_title(f"{title_prefix} — {placement}")
        ax.set_xlabel(f"{value_col} ({unit})")
        ax.set_ylabel("CDF")
        ax.set_ylim(0, 1)
        ax.legend(title="Band", loc="lower right")
        ax.grid(True, alpha=0.3)

        out = save_plot(fig, out_dir, f"{name_prefix}_{placement}")
        if out:
            outs.append(out.name)

    return outs


def make_scatter_throughput_vs_rssi(
    df: pd.DataFrame,
    thr_col: str,
    out_dir: Path,
    name: str,
    title: str,
    use_seaborn: bool = True,
) -> Optional[str]:
    if not (metric_exists(df, thr_col) and metric_exists(df, "signal_dbm")):
        warn(f"skip {name}: throughput/signal missing")
        return None
    if "band_norm" not in df.columns:
        warn(f"skip {name}: band_norm missing")
        return None

    tmp = df.copy()
    tmp[thr_col] = to_num_series(tmp[thr_col])
    tmp["signal_dbm"] = to_num_series(tmp["signal_dbm"])
    tmp = tmp.dropna(subset=[thr_col, "signal_dbm", "band_norm"])
    if tmp.empty:
        warn(f"skip {name}: no clean rows")
        return None

    set_theme(use_seaborn=use_seaborn)
    fig, ax = plt.subplots(figsize=(9.0, 5.4))

    if use_seaborn and HAVE_SEABORN:
        sns.scatterplot(
            data=tmp,
            x="signal_dbm",
            y=thr_col,
            hue="band_norm",
            hue_order=BAND_ORDER,
            alpha=0.85,
            ax=ax
        )
    else:
        for band in BAND_ORDER:
            g = tmp[tmp["band_norm"] == band]
            if g.empty:
                continue
            ax.scatter(g["signal_dbm"], g[thr_col], label=band, alpha=0.85)

    # Optional simple linear fit per band (numpy polyfit)
    for band in BAND_ORDER:
        g = tmp[tmp["band_norm"] == band]
        if len(g) < 8:
            continue
        x = g["signal_dbm"].to_numpy(float)
        y = g[thr_col].to_numpy(float)
        if np.std(x) == 0:
            continue
        m, b = np.polyfit(x, y, 1)
        x_line = np.linspace(np.nanmin(x), np.nanmax(x), 80)
        y_line = m * x_line + b
        ax.plot(x_line, y_line, linewidth=1.5, alpha=0.8)

    ax.set_title(title)
    ax.set_xlabel("signal_dbm (dBm)")
    ax.set_ylabel(thr_col)
    ax.legend(title="Band", loc="best")
    ax.grid(True, alpha=0.3)

    out = save_plot(fig, out_dir, name)
    return out.name if out else None


def make_timeseries(
    df: pd.DataFrame,
    value_col: str,
    title: str,
    unit: str,
    out_dir: Path,
    name: str,
    use_seaborn: bool = True,
) -> Optional[str]:
    if not metric_exists(df, value_col):
        warn(f"skip {name}: metric missing/empty")
        return None
    if "created_utc_dt" not in df.columns or df["created_utc_dt"].isna().all():
        warn(f"skip {name}: created_utc_dt missing/invalid")
        return None

    tmp = df.copy()
    tmp[value_col] = to_num_series(tmp[value_col])
    tmp = tmp.dropna(subset=["created_utc_dt", value_col])
    if tmp.empty:
        warn(f"skip {name}: no clean rows")
        return None

    tmp = tmp.sort_values("created_utc_dt")

    set_theme(use_seaborn=use_seaborn)
    fig, ax = plt.subplots(figsize=(9.5, 5.4))

    if "band_norm" in tmp.columns and tmp["band_norm"].notna().any():
        for band in BAND_ORDER:
            g = tmp[tmp["band_norm"] == band]
            if g.empty:
                continue
            ax.scatter(g["created_utc_dt"], g[value_col], label=band, alpha=0.8, s=18)
    else:
        ax.scatter(tmp["created_utc_dt"], tmp[value_col], alpha=0.8, s=18)

    ax.set_title(title)
    ax.set_xlabel("Time (UTC)")
    ax.set_ylabel(f"{value_col} ({unit})")
    if "band_norm" in tmp.columns and tmp["band_norm"].notna().any():
        ax.legend(title="Band", loc="best")
    ax.grid(True, alpha=0.3)

    out = save_plot(fig, out_dir, name)
    return out.name if out else None


# ----------------------------
# Runner / manifest
# ----------------------------
class Progress:
    def __init__(self, total: int):
        self.total = max(1, total)
        self.done = 0

    def step(self, label: str, status: str = "OK") -> None:
        self.done += 1
        pct = int(round((self.done / self.total) * 100))
        print(f"({self.done}/{self.total}) {pct:3d}% -> {status:<4} | {label}", flush=True)


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate thesis artifacts from heatmap_runs.csv (PNG only).")
    parser.add_argument("--ap", required=True, help="AP name (e.g., u7pro)")
    parser.add_argument("--csv", default="", help="Optional custom path to heatmap_runs.csv")
    parser.add_argument(
        "--profile",
        choices=["thesis", "full"],
        default="thesis",
        help="thesis: core set, full: also timeseries plots",
    )
    parser.add_argument(
        "--no-seaborn",
        action="store_true",
        help="Disable seaborn even if installed (use pure matplotlib).",
    )
    args = parser.parse_args()

    ap = args.ap.strip()
    use_seaborn = not args.no_seaborn

    # Input CSV
    if args.csv.strip():
        csv_path = Path(args.csv).expanduser().resolve()
    else:
        csv_path = (BASE_DIR / ap / "heatmap" / "heatmap_runs.csv").resolve()

    if not csv_path.exists():
        raise SystemExit(f"CSV not found: {csv_path}")

    # Output directory
    out_dir = (BASE_DIR / ap / "heatmap" / "artifacts").resolve()
    safe_mkdir(out_dir)

    # Read and prepare
    df = prepare_df(csv_path)

    # Traceability info
    info_txt = (
        "Thesis artifacts generated from:\n"
        f"  {csv_path}\n\n"
        f"Generated at (UTC): {utc_now_iso()}\n"
        f"Rows: {len(df)}\n"
        f"Columns: {', '.join(df.columns)}\n\n"
        "Placement bins used:\n"
        "  near: distance <= 3m\n"
        "  mid : 3m < distance < 10m\n"
        "  far : distance >= 10m\n\n"
        f"Seaborn enabled: {use_seaborn and HAVE_SEABORN}\n"
    )
    (out_dir / "INFO.txt").write_text(info_txt, encoding="utf-8")

    tasks: List[Tuple[str, Callable[[], Any]]] = []

    # Throughput
    tasks.append((
        "bar_ul_by_placement",
        lambda: make_bar_band_by_placement(
            df, "ul_mbps",
            "UL Throughput by Placement (Band overlays)",
            "Mbps", out_dir, "H_bar_ul_by_placement", use_seaborn=use_seaborn
        )
    ))
    tasks.append((
        "line_ul_vs_distance",
        lambda: make_line_vs_distance_by_band(
            df, "ul_mbps",
            "UL Throughput vs Distance (by Band)",
            "Mbps", out_dir, "H_line_ul_vs_distance", y_from_zero=True, use_seaborn=use_seaborn
        )
    ))
    tasks.append((
        "heatmap_ul_mbps",
        lambda: make_heatmap_distance_band(
            df, "ul_mbps",
            "Heatmap: UL Throughput (mean) — distance × band",
            "Mbps", out_dir, "H_heatmap_ul_mbps", use_seaborn=use_seaborn
        )
    ))
    tasks.append((
        "heatmap_dl_drop_percent",
        lambda: make_heatmap_relative_drop(
            df, "dl_mbps",
            "Heatmap: DL Throughput Drop (%) — distance × band",
            out_dir, "H_heatmap_dl_drop_percent", use_seaborn=use_seaborn
        )
    ))
    tasks.append((
        "scatter_ul_vs_rssi",
        lambda: make_scatter_throughput_vs_rssi(
            df, "ul_mbps", out_dir, "H_scatter_ul_vs_rssi",
            "UL Throughput vs RSSI (colored by band)", use_seaborn=use_seaborn
        )
    ))

    # RSSI + Latency
    tasks.append((
        "heatmap_signal_dbm",
        lambda: make_heatmap_distance_band(
            df, "signal_dbm",
            "Heatmap: RSSI (Signal dBm) — distance × band",
            "dBm", out_dir, "H_heatmap_signal_dbm", use_seaborn=use_seaborn
        )
    ))
    tasks.append((
        "line_rssi_vs_distance",
        lambda: make_line_vs_distance_by_band(
            df, "signal_dbm",
            "RSSI vs Distance (by Band)",
            "dBm", out_dir, "H_line_rssi_vs_distance", y_from_zero=False, use_seaborn=use_seaborn
        )
    ))
    tasks.append((
        "cdf_ping_rtt_avg_ms",
        lambda: make_cdf_by_placement_with_band_overlays(
            df, "ping_rtt_avg_ms",
            "CDF: Ping RTT (avg samples)",
            "ms", out_dir, "H_cdf_ping_rtt_avg_ms", use_seaborn=use_seaborn
        )
    ))
    tasks.append((
        "heatmap_ping_rtt_avg_ms",
        lambda: make_heatmap_distance_band(
            df, "ping_rtt_avg_ms",
            "Heatmap: Ping RTT (mean) — distance × band",
            "ms", out_dir, "H_heatmap_ping_rtt_avg_ms", use_seaborn=use_seaborn
        )
    ))

    # UDP behavior
    tasks.append((
        "heatmap_dl_udp_loss_percent",
        lambda: make_heatmap_distance_band(
            df, "dl_lost_percent",
            "Heatmap: DL UDP Loss — distance × band",
            "%", out_dir, "H_heatmap_dl_udp_loss_percent", use_seaborn=use_seaborn
        )
    ))
    tasks.append((
        "heatmap_ul_udp_loss_percent",
        lambda: make_heatmap_distance_band(
            df, "ul_lost_percent",
            "Heatmap: UL UDP Loss — distance × band",
            "%", out_dir, "H_heatmap_ul_udp_loss_percent", use_seaborn=use_seaborn
        )
    ))
    tasks.append((
        "heatmap_dl_udp_jitter_ms",
        lambda: make_heatmap_distance_band(
            df, "dl_jitter_ms",
            "Heatmap: DL UDP Jitter — distance × band",
            "ms", out_dir, "H_heatmap_dl_udp_jitter_ms", use_seaborn=use_seaborn
        )
    ))
    tasks.append((
        "heatmap_ul_udp_jitter_ms",
        lambda: make_heatmap_distance_band(
            df, "ul_jitter_ms",
            "Heatmap: UL UDP Jitter — distance × band",
            "ms", out_dir, "H_heatmap_ul_udp_jitter_ms", use_seaborn=use_seaborn
        )
    ))
    tasks.append((
        "line_dl_udp_loss_vs_distance",
        lambda: make_line_vs_distance_by_band(
            df, "dl_lost_percent",
            "DL UDP Loss vs Distance (by Band)",
            "%", out_dir, "H_line_dl_udp_loss_vs_distance", y_from_zero=True, use_seaborn=use_seaborn
        )
    ))
    tasks.append((
        "line_ul_udp_loss_vs_distance",
        lambda: make_line_vs_distance_by_band(
            df, "ul_lost_percent",
            "UL UDP Loss vs Distance (by Band)",
            "%", out_dir, "H_line_ul_udp_loss_vs_distance", y_from_zero=True, use_seaborn=use_seaborn
        )
    ))
    tasks.append((
        "line_dl_udp_jitter_vs_distance",
        lambda: make_line_vs_distance_by_band(
            df, "dl_jitter_ms",
            "DL UDP Jitter vs Distance (by Band)",
            "ms", out_dir, "H_line_dl_udp_jitter_vs_distance", y_from_zero=True, use_seaborn=use_seaborn
        )
    ))
    tasks.append((
        "line_ul_udp_jitter_vs_distance",
        lambda: make_line_vs_distance_by_band(
            df, "ul_jitter_ms",
            "UL UDP Jitter vs Distance (by Band)",
            "ms", out_dir, "H_line_ul_udp_jitter_vs_distance", y_from_zero=True, use_seaborn=use_seaborn
        )
    ))

    # Optional full profile timeseries
    if args.profile == "full":
        tasks.append((
            "ts_ul_mbps",
            lambda: make_timeseries(
                df, "ul_mbps", "Timeseries: UL Throughput", "Mbps",
                out_dir, "H_ts_ul_mbps", use_seaborn=use_seaborn
            )
        ))
        tasks.append((
            "ts_dl_mbps",
            lambda: make_timeseries(
                df, "dl_mbps", "Timeseries: DL Throughput", "Mbps",
                out_dir, "H_ts_dl_mbps", use_seaborn=use_seaborn
            )
        ))
        tasks.append((
            "ts_ping_rtt_avg_ms",
            lambda: make_timeseries(
                df, "ping_rtt_avg_ms", "Timeseries: Ping RTT (avg)", "ms",
                out_dir, "H_ts_ping_rtt_avg_ms", use_seaborn=use_seaborn
            )
        ))

    progress = Progress(total=len(tasks))
    produced_plots: List[str] = []
    errors: List[str] = []

    for label, fn in tasks:
        try:
            res = fn()
            # res can be None | str | list[str]
            if res is None:
                progress.step(label, "SKIP")
            elif isinstance(res, str):
                produced_plots.append(res)
                progress.step(label, "OK")
            elif isinstance(res, list):
                if len(res) == 0:
                    progress.step(label, "SKIP")
                else:
                    produced_plots.extend([x for x in res if x])
                    progress.step(label, "OK")
            else:
                progress.step(label, "OK")
        except Exception as e:
            errors.append(f"{label}: {type(e).__name__}: {e}")
            progress.step(label, "FAIL")

    # Manifest
    manifest = {
        "script": "plots_heatmap_singleap.py",
        "profile": args.profile,
        "generated_at_utc": utc_now_iso(),
        "input_csv": str(csv_path),
        "output_dir": str(out_dir),
        "png_only": True,
        "seaborn_enabled": bool(use_seaborn and HAVE_SEABORN),
        "row_count": int(len(df)),
        "plots": produced_plots,
        "errors": errors,
        "notes": [
            "If a plot is missing, required columns were absent or had no finite values.",
            "Read path: /home/lord/projet-ter/results/single-ap/<ap>/heatmap/heatmap_runs.csv",
            "Write path: /home/lord/projet-ter/results/single-ap/<ap>/heatmap/artifacts",
        ],
    }
    (out_dir / "report_manifest.json").write_text(
        json.dumps(manifest, indent=2, ensure_ascii=False),
        encoding="utf-8",
    )

    print(f"Done.\nInput:  {csv_path}\nOutput: {out_dir}")
    print(f"Seaborn enabled: {use_seaborn and HAVE_SEABORN}")
    print(f"Plots produced: {len(produced_plots)}")
    if errors:
        print(f"Errors: {len(errors)}")
        for e in errors:
            print(" -", e)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
