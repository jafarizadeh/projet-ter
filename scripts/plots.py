#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
plots.py — Thesis-ready figures & tables (FINAL)

Purpose
  Generates the final, thesis-ready figures and tables for each test section
  (single-run performance, QC overview, UDP sweep, stability) using the
  analysis-ready outputs produced by make_run_summary.py.

Role in pipeline
  1) Raw acquisition → $PROJ_ROOT/data/raw/...
  2) Final QC gate (check_runs.sh) → result/qc/.../qc_runs.tsv
  3) Extraction (make_run_summary.py) → result/derived/... (analysis-ready tables)
  4) THIS SCRIPT (plots.py) → result/thesis/... (publication-ready figures/tables)

Inputs (reads)
  Default derived directory:
    <PROJECT_ROOT>/result/derived/[<TESTBED_ID>/]<SCENARIO>/<AP>/

  Required:
    runs_master.csv
    runs_kpi.csv
    scenario_summary.csv
    qc_report.csv

  Optional (used if present):
    manifest.json
    plot_inputs/kpi_long.csv
    udp/udp_sweep_samples.csv
    stability/run_level_summary.csv
    stability/chunks_master.csv
    stability/chunks_qc_report.csv

Outputs (writes)
  Default thesis output directory:
    <PROJECT_ROOT>/result/thesis/[<TESTBED_ID>/]<SCENARIO>/<AP>/

  Figures (each saved as PNG + PDF):
    figures/
      single/                 # single-run (T1–T5) thesis figures
        tcp/                  # DL/UL throughput distributions by point/band
        rtt/                  # baseline + under-load RTT (median/p95/p99) by point/band
        udp/                  # UDP sweep/capacity figures (if available)
        link/                 # signal/bitrate snapshots (if available)
        tradeoff/             # throughput vs latency trade-offs
        crossband/            # comparisons across bands (where applicable)
      qc/                     # QC summaries (WARN/FAIL rates, missingness)
      stability/              # stability (T8) figures (if available)
        per_run/              # per-run time-series figures (chunk metrics)
        overview/             # aggregate/summary stability figures

  Tables (CSV always; Markdown/LaTeX if supported by environment):
    tables/
      single/                 # scenario_summary + compact KPI tables
      qc/                     # qc_report + QC summaries
      udp/                    # udp sweep tables (if available)
      stability/              # stability summary tables (if available)

  Provenance:
    manifest.json             # inputs used, outputs generated, config flags
    README_outputs.md         # what was created and where, for thesis reproducibility

Selection / filtering policy (important)
  - Default behavior: “thesis-safe” filtering
      Uses QC-aware fields from derived tables when available.
      Excludes runs marked warn=1 unless --include-warn is set.
  - Figures/tables intended for final thesis chapters SHOULD be generated from
      QC-approved runs by default (OK only), with QC figures showing exclusions.

Parameter precedence
  CLI flags > env-file values > environment > defaults

How to run (CLI)
  python3 plots.py --scenario <scenario> --ap <ap_name> \
    [--project-root <path>] \
    [--derived-dir <path>] \
    [--out-dir <path>] \
    [--include-warn]

Example (default paths, thesis-safe filtering)
  python3 plots.py --scenario single-ap --ap ap1

How to run (env-file)
  Example env keys:
    PROJECT_ROOT=...
    TESTBED_ID=labA            # optional
    DERIVED_DIR=...            # optional override
    THESIS_DIR=...             # optional override

  Command:
    python3 plots.py --env ./env/ap1.env --scenario single-ap --ap ap1

Notes
  - Robust to missing files/columns: produces what it can and records what was skipped.
  - Matplotlib only (no seaborn) for portability; outputs are publication-ready PNG+PDF.
  - Folder structure is stable: makes it easy to reference paths in the thesis and appendices.
"""


from __future__ import annotations

import argparse
import json
import math
import re
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Dict, List, Optional, Tuple

import numpy as np
import pandas as pd
import matplotlib.pyplot as plt


# ----------------------------- constants -----------------------------

POINT_ORDER = {"near": 0, "mid": 1, "far": 2}
CHUNK_NUM_RE = re.compile(r"(\d+)")


# ----------------------------- small helpers -----------------------------

def ensure_dir(p: Path) -> Path:
    p.mkdir(parents=True, exist_ok=True)
    return p


def safe_read_csv(path: Path) -> Optional[pd.DataFrame]:
    try:
        if path.exists():
            return pd.read_csv(path)
    except Exception:
        return None
    return None


def safe_write_text(path: Path, text: str) -> None:
    try:
        path.write_text(text, encoding="utf-8")
    except Exception:
        pass


def to_num(s: pd.Series) -> pd.Series:
    return pd.to_numeric(s, errors="coerce").replace([np.inf, -np.inf], np.nan)


def sort_points(points: List[str]) -> List[str]:
    return sorted(points, key=lambda x: POINT_ORDER.get(str(x).lower(), 99))


def uniq_sorted_str(series: pd.Series) -> List[str]:
    vals = [str(x) for x in series.dropna().unique().tolist()]
    return sorted(vals)


def save_figure(fig: plt.Figure, out_base: Path, dpi: int = 300) -> None:
    out_base.parent.mkdir(parents=True, exist_ok=True)
    fig.tight_layout()
    fig.savefig(str(out_base.with_suffix(".png")), dpi=dpi)
    fig.savefig(str(out_base.with_suffix(".pdf")))
    plt.close(fig)


def ecdf(values: np.ndarray) -> Tuple[np.ndarray, np.ndarray]:
    v = np.array(values, dtype=float)
    v = v[~np.isnan(v)]
    if v.size == 0:
        return np.array([]), np.array([])
    v = np.sort(v)
    y = np.arange(1, v.size + 1) / float(v.size)
    return v, y


def jitter_x(n: int, scale: float = 0.06) -> np.ndarray:
    if n <= 0:
        return np.array([])
    return (np.random.rand(n) - 0.5) * 2.0 * scale


def chunk_index_from_id(chunk_id: str) -> Optional[int]:
    if not isinstance(chunk_id, str) or not chunk_id:
        return None
    m = CHUNK_NUM_RE.search(chunk_id)
    if not m:
        return None
    try:
        return int(m.group(1))
    except Exception:
        return None


def df_to_table_bundle(df: pd.DataFrame, out_base: Path, float_format: str = "%.3f") -> None:
    """
    Writes CSV + Markdown + LaTeX (best-effort).
    """
    out_base.parent.mkdir(parents=True, exist_ok=True)
    df.to_csv(out_base.with_suffix(".csv"), index=False)

    # Markdown
    try:
        safe_write_text(out_base.with_suffix(".md"), df.to_markdown(index=False))
    except Exception:
        pass

    # LaTeX
    try:
        safe_write_text(out_base.with_suffix(".tex"), df.to_latex(index=False, float_format=float_format))
    except Exception:
        pass


# ----------------------------- plot primitives -----------------------------

def box_scatter_by_point(
    df: pd.DataFrame,
    metric: str,
    title: str,
    ylabel: str,
    out_path: Path,
    dpi: int,
    point_col: str = "point",
) -> bool:
    if metric not in df.columns or point_col not in df.columns:
        return False

    d = df.copy()
    d[metric] = to_num(d[metric])
    d = d.dropna(subset=[metric])
    if d.empty:
        return False

    points = sort_points([str(x) for x in d[point_col].dropna().unique().tolist()])
    if not points:
        return False

    data = [d.loc[d[point_col].astype(str) == p, metric].values for p in points]
    x = np.arange(1, len(points) + 1)

    fig = plt.figure(figsize=(9, 5))
    ax = fig.add_subplot(111)

    ax.boxplot(data, positions=x, widths=0.55, showfliers=True)

    for i, p in enumerate(points, start=1):
        vals = d.loc[d[point_col].astype(str) == p, metric].values
        if vals.size == 0:
            continue
        xs = np.full(vals.size, i, dtype=float) + jitter_x(vals.size)
        ax.scatter(xs, vals, s=12, alpha=0.65)

    ax.set_title(title)
    ax.set_xlabel("Distance point")
    ax.set_ylabel(ylabel)
    ax.set_xticks(x)
    ax.set_xticklabels(points)

    save_figure(fig, out_path, dpi=dpi)
    return True


def ecdf_by_point(
    df: pd.DataFrame,
    metric: str,
    title: str,
    xlabel: str,
    out_path: Path,
    dpi: int,
    point_col: str = "point",
) -> bool:
    if metric not in df.columns or point_col not in df.columns:
        return False

    d = df.copy()
    d[metric] = to_num(d[metric])
    d = d.dropna(subset=[metric])
    if d.empty:
        return False

    points = sort_points([str(x) for x in d[point_col].dropna().unique().tolist()])
    if not points:
        return False

    fig = plt.figure(figsize=(9, 5))
    ax = fig.add_subplot(111)

    for p in points:
        vals = d.loc[d[point_col].astype(str) == p, metric].values
        x, y = ecdf(vals)
        if x.size == 0:
            continue
        ax.plot(x, y, label=p)

    ax.set_title(title)
    ax.set_xlabel(xlabel)
    ax.set_ylabel("ECDF")
    ax.grid(True, alpha=0.25)
    ax.legend(title="Point", loc="lower right")

    save_figure(fig, out_path, dpi=dpi)
    return True


def scatter_tradeoff(
    df: pd.DataFrame,
    x_metric: str,
    y_metric: str,
    title: str,
    xlabel: str,
    ylabel: str,
    out_path: Path,
    dpi: int,
    point_col: str = "point",
) -> bool:
    if x_metric not in df.columns or y_metric not in df.columns:
        return False

    d = df.copy()
    d[x_metric] = to_num(d[x_metric])
    d[y_metric] = to_num(d[y_metric])
    if point_col in d.columns:
        d[point_col] = d[point_col].astype(str)
    d = d.dropna(subset=[x_metric, y_metric])
    if d.empty:
        return False

    fig = plt.figure(figsize=(9, 5))
    ax = fig.add_subplot(111)

    if point_col in d.columns:
        points = sort_points([str(x) for x in d[point_col].dropna().unique().tolist()])
        markers = ["o", "s", "^", "D", "v", "P", "X"]
        for i, p in enumerate(points):
            sub = d.loc[d[point_col].astype(str) == p]
            if sub.empty:
                continue
            ax.scatter(sub[x_metric].values, sub[y_metric].values, s=22, alpha=0.75, marker=markers[i % len(markers)], label=p)
        if points:
            ax.legend(title="Point", loc="best")
    else:
        ax.scatter(d[x_metric].values, d[y_metric].values, s=22, alpha=0.75)

    ax.set_title(title)
    ax.set_xlabel(xlabel)
    ax.set_ylabel(ylabel)
    ax.grid(True, alpha=0.25)

    save_figure(fig, out_path, dpi=dpi)
    return True


def line_median_iqr_crossband(
    scen_df: pd.DataFrame,
    value_median_col: str,
    value_q1_col: str,
    value_q3_col: str,
    title: str,
    ylabel: str,
    out_path: Path,
    dpi: int,
) -> bool:
    """
    Cross-band comparison using scenario_summary.csv:
      For each point: plot median across bands, with IQR as vertical error bars.
    """
    req = {"band", "point", value_median_col, value_q1_col, value_q3_col}
    if scen_df is None or scen_df.empty or not req.issubset(set(scen_df.columns)):
        return False

    d = scen_df.copy()
    d["band"] = d["band"].astype(str)
    d["point"] = d["point"].astype(str)

    d[value_median_col] = to_num(d[value_median_col])
    d[value_q1_col] = to_num(d[value_q1_col])
    d[value_q3_col] = to_num(d[value_q3_col])
    d = d.dropna(subset=[value_median_col, value_q1_col, value_q3_col])
    if d.empty:
        return False

    points = sort_points(uniq_sorted_str(d["point"]))
    bands = uniq_sorted_str(d["band"])
    if not points or not bands:
        return False

    fig = plt.figure(figsize=(10, 5))
    ax = fig.add_subplot(111)

    x = np.arange(len(bands))
    for p in points:
        sub = d.loc[d["point"] == p].copy()
        sub = sub.set_index("band").reindex(bands)
        med = sub[value_median_col].values.astype(float)
        q1 = sub[value_q1_col].values.astype(float)
        q3 = sub[value_q3_col].values.astype(float)
        yerr_low = med - q1
        yerr_high = q3 - med
        ax.errorbar(x, med, yerr=[yerr_low, yerr_high], marker="o", capsize=3, linewidth=1.2, label=p)

    ax.set_title(title)
    ax.set_xlabel("Band")
    ax.set_ylabel(ylabel)
    ax.set_xticks(x)
    ax.set_xticklabels(bands)
    ax.grid(True, alpha=0.25)
    ax.legend(title="Point", loc="best")

    save_figure(fig, out_path, dpi=dpi)
    return True


# ----------------------------- stability helpers -----------------------------

def stability_time_series_per_run(
    chunks_df: pd.DataFrame,
    run_id: str,
    metric: str,
    title: str,
    ylabel: str,
    out_path: Path,
    dpi: int,
) -> bool:
    if chunks_df is None or chunks_df.empty:
        return False
    if "run_id" not in chunks_df.columns or metric not in chunks_df.columns:
        return False

    d = chunks_df.loc[chunks_df["run_id"].astype(str) == str(run_id)].copy()
    if d.empty:
        return False

    d[metric] = to_num(d[metric])

    # x-axis
    if "index_chunk_index" in d.columns:
        d["x"] = to_num(d["index_chunk_index"])
    elif "index_idx" in d.columns:
        d["x"] = to_num(d["index_idx"])
    elif "index_chunk" in d.columns:
        d["x"] = to_num(d["index_chunk"])
    else:
        if "chunk_id" in d.columns:
            d["x"] = d["chunk_id"].astype(str).map(chunk_index_from_id)
        else:
            d["x"] = np.arange(len(d), dtype=float)

    d["x"] = to_num(d["x"])
    d = d.dropna(subset=["x"])
    if d.empty:
        return False

    valid_mask = None
    if "chunk_valid" in d.columns:
        valid_mask = d["chunk_valid"].astype(str) == "1"

    fig = plt.figure(figsize=(10, 5))
    ax = fig.add_subplot(111)

    if valid_mask is None:
        ax.plot(d["x"].values, d[metric].values, marker="o", linewidth=1.2)
    else:
        dv = d.loc[valid_mask].copy()
        di = d.loc[~valid_mask].copy()
        if not dv.empty:
            ax.plot(dv["x"].values, dv[metric].values, marker="o", linewidth=1.2, label="valid")
        if not di.empty:
            ax.scatter(di["x"].values, di[metric].values, marker="x", s=40, label="invalid/unknown")
        ax.legend(loc="best")

    ax.set_title(title)
    ax.set_xlabel("Chunk index")
    ax.set_ylabel(ylabel)
    ax.grid(True, alpha=0.25)

    save_figure(fig, out_path, dpi=dpi)
    return True


def stability_variability_table(chunks_df: pd.DataFrame) -> pd.DataFrame:
    """
    Per-run variability stats for stability using valid chunks only (if chunk_valid exists).
    """
    if chunks_df is None or chunks_df.empty or "run_id" not in chunks_df.columns:
        return pd.DataFrame([])

    d = chunks_df.copy()
    if "chunk_valid" in d.columns:
        d = d.loc[d["chunk_valid"].astype(str) == "1"].copy()

    metrics = [m for m in [
        "chunk_tcp_mbps",
        "chunk_rtt_ap_median_ms",
        "chunk_rtt_srv_median_ms",
    ] if m in d.columns]

    if not metrics:
        return pd.DataFrame([])

    group_cols = [c for c in ["scenario", "ap", "band", "point", "run_id"] if c in d.columns]
    if "run_id" not in group_cols:
        group_cols.append("run_id")

    rows: List[Dict[str, object]] = []
    for keys, g in d.groupby(group_cols, dropna=False):
        row: Dict[str, object] = {}
        if isinstance(keys, tuple):
            for k, v in zip(group_cols, keys):
                row[k] = v
        else:
            row[group_cols[0]] = keys

        row["chunks_used"] = int(len(g))

        for m in metrics:
            s = to_num(g[m]).dropna()
            if s.empty:
                row[f"{m}_mean"] = math.nan
                row[f"{m}_std"] = math.nan
                row[f"{m}_cv"] = math.nan
                row[f"{m}_p05"] = math.nan
                row[f"{m}_p95"] = math.nan
                continue
            mean = float(s.mean())
            std = float(s.std(ddof=1)) if len(s) >= 2 else 0.0
            cv = (std / mean) if mean not in (0.0, -0.0) else math.nan
            row[f"{m}_mean"] = mean
            row[f"{m}_std"] = std
            row[f"{m}_cv"] = cv
            row[f"{m}_p05"] = float(np.percentile(s.values, 5))
            row[f"{m}_p95"] = float(np.percentile(s.values, 95))

        rows.append(row)

    out = pd.DataFrame(rows)
    if "point" in out.columns:
        out["point_sort"] = out["point"].astype(str).str.lower().map(lambda x: POINT_ORDER.get(x, 99))
        sort_cols = [c for c in ["band", "point_sort", "point", "run_id"] if c in out.columns]
        out = out.sort_values(sort_cols).drop(columns=["point_sort"])
    return out


# ----------------------------- config -----------------------------

@dataclass
class RunConfig:
    project_root: str
    derived_dir: str
    out_dir: str
    scenario: str
    ap: str
    include_warn: bool
    use_all_runs_ignore_qc: bool
    dpi: int


# ----------------------------- main -----------------------------

def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--project-root", type=str, default=None, help="Project root (default: script/..).")
    ap.add_argument("--scenario", type=str, default="single-ap", help="Scenario name.")
    ap.add_argument("--ap", type=str, required=True, help="AP name/id.")
    ap.add_argument("--derived-dir", type=str, default=None, help="Override derived dir path.")
    ap.add_argument("--out-dir", type=str, default=None, help="Override thesis output dir path.")
    ap.add_argument("--include-warn", action="store_true", help="Include warn runs in plots/tables.")
    ap.add_argument("--use-all-runs-ignore-qc", action="store_true",
                    help="Ignore qc_approved and use all runs (still can exclude warn unless --include-warn).")
    ap.add_argument("--dpi", type=int, default=300, help="Figure DPI for PNG outputs (default=300).")
    args = ap.parse_args()

    script_dir = Path(__file__).resolve().parent
    project_root = Path(args.project_root).resolve() if args.project_root else (script_dir / "..").resolve()

    scenario = args.scenario
    ap_name = args.ap

    derived_dir = Path(args.derived_dir).expanduser().resolve() if args.derived_dir else (
        project_root / "result" / "derived" / scenario / ap_name
    )
    out_dir = Path(args.out_dir).expanduser().resolve() if args.out_dir else (
        project_root / "result" / "thesis" / scenario / ap_name
    )

    # If derived_dir doesn't exist, try common alternative:
    # result/derived/<testbed_id>/<scenario>/<ap>/
    if not derived_dir.exists():
        alt_base = project_root / "result" / "derived"
        if alt_base.exists():
            cands = list(alt_base.glob(f"*/{scenario}/{ap_name}"))
            if cands:
                derived_dir = cands[0].resolve()

    if not derived_dir.exists():
        raise SystemExit(f"ERROR: derived_dir not found: {derived_dir}")

    # ---------------- output folders ----------------
    fig_dir = ensure_dir(out_dir / "figures")
    tab_dir = ensure_dir(out_dir / "tables")

    # Single test figures
    fig_single = ensure_dir(fig_dir / "single")
    fig_tcp = ensure_dir(fig_single / "tcp")
    fig_rtt = ensure_dir(fig_single / "rtt")
    fig_udp = ensure_dir(fig_single / "udp")
    fig_link = ensure_dir(fig_single / "link")
    fig_trade = ensure_dir(fig_single / "tradeoff")
    fig_xband = ensure_dir(fig_single / "crossband")

    # QC + Stability
    fig_qc = ensure_dir(fig_dir / "qc")
    fig_stab = ensure_dir(fig_dir / "stability")
    fig_stab_per_run = ensure_dir(fig_stab / "per_run")
    fig_stab_overview = ensure_dir(fig_stab / "overview")

    # Tables
    tab_single = ensure_dir(tab_dir / "single")
    tab_qc = ensure_dir(tab_dir / "qc")
    tab_udp = ensure_dir(tab_dir / "udp")
    tab_stab = ensure_dir(tab_dir / "stability")

    # ---------------- inputs ----------------
    runs_kpi_path = derived_dir / "runs_kpi.csv"
    runs_master_path = derived_dir / "runs_master.csv"
    scen_path = derived_dir / "scenario_summary.csv"
    qc_path = derived_dir / "qc_report.csv"

    runs_df = safe_read_csv(runs_kpi_path) or safe_read_csv(runs_master_path)
    scen_df = safe_read_csv(scen_path)
    qc_df = safe_read_csv(qc_path)

    if runs_df is None:
        raise SystemExit(f"ERROR: Missing runs_kpi.csv or runs_master.csv under: {derived_dir}")

    d_runs = runs_df.copy()

    # Determine selection policy:
    # default: use qc_approved==1 if present, and warn==0 unless include_warn
    if (not args.use_all_runs_ignore_qc) and ("qc_approved" in d_runs.columns):
        d_runs["qc_approved"] = to_num(d_runs["qc_approved"]).fillna(0).astype(int)
        d_runs = d_runs.loc[d_runs["qc_approved"] == 1].copy()

    if (not args.include_warn) and ("warn" in d_runs.columns):
        d_runs["warn"] = to_num(d_runs["warn"]).fillna(0).astype(int)
        d_runs = d_runs.loc[d_runs["warn"] == 0].copy()

    # Require band/point for most plots
    if "band" not in d_runs.columns or "point" not in d_runs.columns:
        raise SystemExit("ERROR: runs table must contain 'band' and 'point' columns.")

    d_runs["band"] = d_runs["band"].astype(str)
    d_runs["point"] = d_runs["point"].astype(str)

    bands = uniq_sorted_str(d_runs["band"])
    points = sort_points(uniq_sorted_str(d_runs["point"]))

    # ---------------- tables: core thesis tables ----------------

    # 1) scenario_summary as-is (already aggregated med/q1/q3)
    if scen_df is not None and not scen_df.empty:
        df_to_table_bundle(scen_df, tab_single / "scenario_summary")

    # 2) compact run list used (appendix / audit)
    compact_cols = [c for c in [
        "testbed_id", "scenario", "ap", "band", "point", "run_id", "run_type",
        "qc_status", "qc_approved", "warn", "run_valid", "run_valid_source",
        "tcp_dl_mbps", "tcp_ul_mbps",
        "rtt_base_median_ms", "rtt_load_ap_median_ms", "rtt_load_ap_p99_ms",
        "udp_capacity_mbps_at_loss_thr",
        "link_before_signal_dbm", "link_after_signal_dbm",
        "stab_invalid_ratio",
    ] if c in d_runs.columns]
    if compact_cols:
        df_to_table_bundle(d_runs[compact_cols].copy(), tab_single / "runs_used_compact", float_format="%.4f")

    # 3) qc_report as-is
    if qc_df is not None and not qc_df.empty:
        df_to_table_bundle(qc_df, tab_qc / "qc_report", float_format="%.4f")

    # ---------------- figures: per-band single tests ----------------

    single_metrics = [
        ("tcp_dl_mbps", "TCP download throughput (per run)", "Throughput (Mbps)", fig_tcp),
        ("tcp_ul_mbps", "TCP upload throughput (per run)", "Throughput (Mbps)", fig_tcp),

        ("rtt_base_median_ms", "Baseline RTT median (per run)", "RTT (ms)", fig_rtt),
        ("rtt_load_ap_median_ms", "RTT to AP under load (median, per run)", "RTT (ms)", fig_rtt),
        ("rtt_load_ap_p99_ms", "RTT to AP under load (p99, per run)", "RTT (ms)", fig_rtt),
        ("rtt_load_srv_median_ms", "RTT to server under load (median, per run)", "RTT (ms)", fig_rtt),

        ("udp_capacity_mbps_at_loss_thr", "UDP capacity at loss threshold (per run)", "Capacity (Mbps)", fig_udp),

        ("link_before_signal_dbm", "Signal before test (per run)", "Signal (dBm)", fig_link),
        ("link_after_signal_dbm", "Signal after test (per run)", "Signal (dBm)", fig_link),
    ]

    for band in bands:
        db = d_runs.loc[d_runs["band"] == band].copy()
        if db.empty:
            continue

        # Box+scatter per metric
        for metric, title, ylabel, folder in single_metrics:
            if metric not in db.columns:
                continue
            out_base = folder / f"{band}__{metric}__box"
            box_scatter_by_point(
                db, metric=metric,
                title=f"{title} | band={band}",
                ylabel=ylabel,
                out_path=out_base,
                dpi=args.dpi,
                point_col="point",
            )

        # ECDF from run-level aggregates (useful for thesis narrative)
        for metric, title, xlabel in [
            ("tcp_dl_mbps", "ECDF of TCP DL throughput (run values)", "Throughput (Mbps)"),
            ("rtt_load_ap_median_ms", "ECDF of RTT-to-AP under load (run medians)", "RTT (ms)"),
            ("rtt_load_ap_p99_ms", "ECDF of RTT-to-AP under load (run p99)", "RTT (ms)"),
        ]:
            if metric not in db.columns:
                continue
            out_base = fig_single / f"{band}__{metric}__ecdf"
            ecdf_by_point(
                db, metric=metric,
                title=f"{title} | band={band}",
                xlabel=xlabel,
                out_path=out_base,
                dpi=args.dpi,
                point_col="point",
            )

        # Tradeoff: throughput vs latency
        if "tcp_dl_mbps" in db.columns and "rtt_load_ap_median_ms" in db.columns:
            scatter_tradeoff(
                db,
                x_metric="tcp_dl_mbps",
                y_metric="rtt_load_ap_median_ms",
                title=f"Trade-off: TCP DL vs RTT-to-AP under load (run medians) | band={band}",
                xlabel="TCP DL (Mbps)",
                ylabel="RTT-to-AP under load (ms)",
                out_path=fig_trade / f"{band}__tradeoff__dl_vs_rtt",
                dpi=args.dpi,
                point_col="point",
            )

        if "tcp_ul_mbps" in db.columns and "rtt_load_ap_median_ms" in db.columns:
            scatter_tradeoff(
                db,
                x_metric="tcp_ul_mbps",
                y_metric="rtt_load_ap_median_ms",
                title=f"Trade-off: TCP UL vs RTT-to-AP under load (run medians) | band={band}",
                xlabel="TCP UL (Mbps)",
                ylabel="RTT-to-AP under load (ms)",
                out_path=fig_trade / f"{band}__tradeoff__ul_vs_rtt",
                dpi=args.dpi,
                point_col="point",
            )

    # ---------------- cross-band figures from scenario_summary ----------------
    # These are "final thesis" friendly: medians with IQR for each point.

    if scen_df is not None and not scen_df.empty:
        # Typical column names from make_run_summary.py's scenario_summary.csv
        pairs = [
            ("tcp_dl_mbps_median", "tcp_dl_mbps_q1", "tcp_dl_mbps_q3", "Cross-band: TCP DL median (IQR)", "Throughput (Mbps)", fig_xband / "xband__tcp_dl_mbps"),
            ("tcp_ul_mbps_median", "tcp_ul_mbps_q1", "tcp_ul_mbps_q3", "Cross-band: TCP UL median (IQR)", "Throughput (Mbps)", fig_xband / "xband__tcp_ul_mbps"),
            ("rtt_base_median_ms_median", "rtt_base_median_ms_q1", "rtt_base_median_ms_q3", "Cross-band: baseline RTT median (IQR)", "RTT (ms)", fig_xband / "xband__rtt_base"),
            ("rtt_load_ap_median_ms_median", "rtt_load_ap_median_ms_q1", "rtt_load_ap_median_ms_q3", "Cross-band: RTT-to-AP under load median (IQR)", "RTT (ms)", fig_xband / "xband__rtt_load_ap_median"),
            ("rtt_load_ap_p99_ms_median", "rtt_load_ap_p99_ms_q1", "rtt_load_ap_p99_ms_q3", "Cross-band: RTT-to-AP under load p99 (IQR)", "RTT (ms)", fig_xband / "xband__rtt_load_ap_p99"),
            ("udp_cap_mbps_at_loss_thr_median", "udp_cap_mbps_at_loss_thr_q1", "udp_cap_mbps_at_loss_thr_q3", "Cross-band: UDP capacity @ loss-thr (IQR)", "Capacity (Mbps)", fig_xband / "xband__udp_cap"),
        ]
        for medc, q1c, q3c, title, ylabel, out_base in pairs:
            line_median_iqr_crossband(
                scen_df, medc, q1c, q3c,
                title=title,
                ylabel=ylabel,
                out_path=out_base,
                dpi=args.dpi,
            )

    # ---------------- QC figures ----------------
    if qc_df is not None and not qc_df.empty:
        q = qc_df.copy()
        # Try to make a bar chart from warn_ratio if present
        if {"band", "point", "warn_ratio"}.issubset(set(q.columns)):
            q["warn_ratio"] = to_num(q["warn_ratio"])
            q["band"] = q["band"].astype(str)
            q["point"] = q["point"].astype(str)
            q = q.dropna(subset=["warn_ratio"])
            if not q.empty:
                q["point_sort"] = q["point"].astype(str).str.lower().map(lambda x: POINT_ORDER.get(x, 99))
                q = q.sort_values(["band", "point_sort", "point"]).drop(columns=["point_sort"])
                labels = [f"{b}/{p}" for b, p in zip(q["band"].astype(str), q["point"].astype(str))]

                fig = plt.figure(figsize=(10, 5))
                ax = fig.add_subplot(111)
                ax.bar(np.arange(len(q)), q["warn_ratio"].values)
                ax.set_title("QC: WARN ratio by band/point (qc_report.csv)")
                ax.set_ylabel("WARN ratio")
                ax.set_xlabel("band/point")
                ax.set_xticks(np.arange(len(q)))
                ax.set_xticklabels(labels, rotation=45, ha="right")
                ax.grid(True, axis="y", alpha=0.25)
                save_figure(fig, fig_qc / "warn_ratio__bar", dpi=args.dpi)

    # ---------------- UDP tables/figures (optional) ----------------
    udp_samples_path = derived_dir / "udp" / "udp_sweep_samples.csv"
    udp_df = safe_read_csv(udp_samples_path)

    if udp_df is not None and not udp_df.empty:
        df_to_table_bundle(udp_df, tab_udp / "udp_sweep_samples", float_format="%.4f")

        # Thesis plot: achieved vs offered, per band (scatter), and loss vs offered.
        req_cols = {"band", "point", "offered_mbps", "achieved_mbps", "loss_frac"}
        if req_cols.issubset(set(udp_df.columns)):
            u = udp_df.copy()
            u["band"] = u["band"].astype(str)
            u["point"] = u["point"].astype(str)
            u["offered_mbps"] = to_num(u["offered_mbps"])
            u["achieved_mbps"] = to_num(u["achieved_mbps"])
            u["loss_frac"] = to_num(u["loss_frac"])
            u = u.dropna(subset=["offered_mbps", "achieved_mbps"])
            for band in uniq_sorted_str(u["band"]):
                ub = u.loc[u["band"] == band].copy()
                if ub.empty:
                    continue
                fig = plt.figure(figsize=(9, 5))
                ax = fig.add_subplot(111)
                for p in sort_points(uniq_sorted_str(ub["point"])):
                    sub = ub.loc[ub["point"] == p]
                    if sub.empty:
                        continue
                    ax.scatter(sub["offered_mbps"].values, sub["achieved_mbps"].values, s=22, alpha=0.75, label=p)
                ax.set_title(f"UDP sweep: achieved vs offered | band={band}")
                ax.set_xlabel("Offered rate (Mbps)")
                ax.set_ylabel("Achieved throughput (Mbps)")
                ax.grid(True, alpha=0.25)
                ax.legend(title="Point", loc="best")
                save_figure(fig, fig_udp / f"{band}__udp_sweep__achieved_vs_offered", dpi=args.dpi)

                if "loss_frac" in ub.columns and ub["loss_frac"].notna().any():
                    fig = plt.figure(figsize=(9, 5))
                    ax = fig.add_subplot(111)
                    for p in sort_points(uniq_sorted_str(ub["point"])):
                        sub = ub.loc[ub["point"] == p].dropna(subset=["loss_frac", "offered_mbps"])
                        if sub.empty:
                            continue
                        ax.scatter(sub["offered_mbps"].values, sub["loss_frac"].values, s=22, alpha=0.75, label=p)
                    ax.set_title(f"UDP sweep: loss vs offered | band={band}")
                    ax.set_xlabel("Offered rate (Mbps)")
                    ax.set_ylabel("Loss fraction")
                    ax.grid(True, alpha=0.25)
                    ax.legend(title="Point", loc="best")
                    save_figure(fig, fig_udp / f"{band}__udp_sweep__loss_vs_offered", dpi=args.dpi)

    # ---------------- Stability outputs (optional) ----------------
    stab_dir = derived_dir / "stability"
    stab_run_path = stab_dir / "run_level_summary.csv"
    stab_chunks_path = stab_dir / "chunks_master.csv"
    stab_cqc_path = stab_dir / "chunks_qc_report.csv"

    stab_run_df = safe_read_csv(stab_run_path)
    stab_chunks_df = safe_read_csv(stab_chunks_path)
    stab_cqc_df = safe_read_csv(stab_cqc_path)

    if stab_run_df is not None and not stab_run_df.empty:
        df_to_table_bundle(stab_run_df, tab_stab / "run_level_summary", float_format="%.4f")

        # Overview plot: invalid ratio per stability run
        if {"run_id", "stab_invalid_ratio"}.issubset(set(stab_run_df.columns)):
            s = stab_run_df.copy()
            s["stab_invalid_ratio"] = to_num(s["stab_invalid_ratio"])
            s = s.dropna(subset=["stab_invalid_ratio"])
            if not s.empty:
                s = s.sort_values("stab_invalid_ratio", ascending=False)
                fig = plt.figure(figsize=(10, 5))
                ax = fig.add_subplot(111)
                ax.bar(np.arange(len(s)), s["stab_invalid_ratio"].values)
                ax.set_title("Stability: invalid chunk ratio per run")
                ax.set_ylabel("Invalid ratio")
                ax.set_xlabel("run_id")
                ax.set_xticks(np.arange(len(s)))
                ax.set_xticklabels(s["run_id"].astype(str).tolist(), rotation=45, ha="right")
                ax.grid(True, axis="y", alpha=0.25)
                save_figure(fig, fig_stab_overview / "stab_invalid_ratio__bar", dpi=args.dpi)

    if stab_cqc_df is not None and not stab_cqc_df.empty:
        df_to_table_bundle(stab_cqc_df, tab_stab / "chunks_qc_report", float_format="%.4f")

    if stab_chunks_df is not None and not stab_chunks_df.empty:
        # Variability table
        var_df = stability_variability_table(stab_chunks_df)
        if not var_df.empty:
            df_to_table_bundle(var_df, tab_stab / "stability_variability", float_format="%.4f")

        # Per-run time series figures (thesis appendix quality)
        run_ids = sorted(stab_chunks_df["run_id"].astype(str).dropna().unique().tolist())
        for rid in run_ids:
            if "chunk_tcp_mbps" in stab_chunks_df.columns:
                stability_time_series_per_run(
                    stab_chunks_df,
                    run_id=rid,
                    metric="chunk_tcp_mbps",
                    title=f"Stability: chunk TCP throughput | run_id={rid}",
                    ylabel="Throughput (Mbps)",
                    out_path=fig_stab_per_run / f"{rid}__chunk_tcp_mbps__ts",
                    dpi=args.dpi,
                )
            if "chunk_rtt_ap_median_ms" in stab_chunks_df.columns:
                stability_time_series_per_run(
                    stab_chunks_df,
                    run_id=rid,
                    metric="chunk_rtt_ap_median_ms",
                    title=f"Stability: chunk RTT-to-AP median | run_id={rid}",
                    ylabel="RTT (ms)",
                    out_path=fig_stab_per_run / f"{rid}__chunk_rtt_ap_median_ms__ts",
                    dpi=args.dpi,
                )
            if "chunk_rtt_srv_median_ms" in stab_chunks_df.columns:
                stability_time_series_per_run(
                    stab_chunks_df,
                    run_id=rid,
                    metric="chunk_rtt_srv_median_ms",
                    title=f"Stability: chunk RTT-to-server median | run_id={rid}",
                    ylabel="RTT (ms)",
                    out_path=fig_stab_per_run / f"{rid}__chunk_rtt_srv_median_ms__ts",
                    dpi=args.dpi,
                )

        # Overview: distribution across points (boxplot by point)
        if {"point", "chunk_tcp_mbps"}.issubset(set(stab_chunks_df.columns)):
            dd = stab_chunks_df.copy()
            dd["point"] = dd["point"].astype(str)
            dd["chunk_tcp_mbps"] = to_num(dd["chunk_tcp_mbps"])
            dd = dd.dropna(subset=["chunk_tcp_mbps"])
            if "chunk_valid" in dd.columns:
                dd = dd.loc[dd["chunk_valid"].astype(str) == "1"].copy()
            if not dd.empty:
                points2 = sort_points(uniq_sorted_str(dd["point"]))
                data = [dd.loc[dd["point"] == p, "chunk_tcp_mbps"].values for p in points2]
                x = np.arange(1, len(points2) + 1)

                fig = plt.figure(figsize=(9, 5))
                ax = fig.add_subplot(111)
                ax.boxplot(data, positions=x, widths=0.55, showfliers=True)
                ax.set_title("Stability: chunk TCP throughput distribution (valid chunks)")
                ax.set_xlabel("Point")
                ax.set_ylabel("Throughput (Mbps)")
                ax.set_xticks(x)
                ax.set_xticklabels(points2)
                ax.grid(True, axis="y", alpha=0.25)
                save_figure(fig, fig_stab_overview / "chunk_tcp_mbps__box_by_point", dpi=args.dpi)

    # ---------------- README + manifest ----------------
    readme = f"""# Thesis outputs

This folder contains thesis-ready figures and tables.

## Input (derived)
- {derived_dir}

Key files expected (best-effort):
- runs_kpi.csv (preferred) or runs_master.csv
- scenario_summary.csv
- qc_report.csv
Optional:
- udp/udp_sweep_samples.csv
- stability/run_level_summary.csv
- stability/chunks_master.csv
- stability/chunks_qc_report.csv

## Output structure
Figures:
- figures/single/tcp/: TCP throughput plots per band
- figures/single/rtt/: RTT plots per band
- figures/single/udp/: UDP sweep figures (if present)
- figures/single/link/: link signal before/after (if present)
- figures/single/tradeoff/: throughput vs latency
- figures/single/crossband/: cross-band median+IQR plots (from scenario_summary.csv)
- figures/qc/: QC overview (WARN ratio)
- figures/stability/: stability run and per-run chunk time-series (if present)

Tables:
- tables/single/: scenario summary + compact run listing
- tables/qc/: qc_report
- tables/udp/: udp sweep samples (if present)
- tables/stability/: stability summaries (if present)

## Filtering policy
Default selection:
- If qc_approved exists, only qc_approved==1 is used.
- WARN runs are excluded unless --include-warn is set.
Override:
- --use-all-runs-ignore-qc ignores qc_approved gate.

"""
    safe_write_text(out_dir / "README_outputs.md", readme)

    cfg = RunConfig(
        project_root=str(project_root),
        derived_dir=str(derived_dir),
        out_dir=str(out_dir),
        scenario=scenario,
        ap=ap_name,
        include_warn=bool(args.include_warn),
        use_all_runs_ignore_qc=bool(args.use_all_runs_ignore_qc),
        dpi=int(args.dpi),
    )

    manifest = {
        "config": asdict(cfg),
        "created_utc": pd.Timestamp.utcnow().isoformat(),
        "inputs": {
            "runs_kpi_csv": str(runs_kpi_path) if runs_kpi_path.exists() else None,
            "runs_master_csv": str(runs_master_path) if runs_master_path.exists() else None,
            "scenario_summary_csv": str(scen_path) if scen_path.exists() else None,
            "qc_report_csv": str(qc_path) if qc_path.exists() else None,
            "udp_sweep_samples_csv": str(udp_samples_path) if udp_samples_path.exists() else None,
            "stability_run_level_summary_csv": str(stab_run_path) if stab_run_path.exists() else None,
            "stability_chunks_master_csv": str(stab_chunks_path) if stab_chunks_path.exists() else None,
            "stability_chunks_qc_report_csv": str(stab_cqc_path) if stab_cqc_path.exists() else None,
        },
        "bands_used": bands,
        "points_used": points,
    }
    (out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2), encoding="utf-8")

    print("DONE")
    print(f"Derived input : {derived_dir}")
    print(f"Thesis output : {out_dir}")
    print(f"Bands         : {bands}")
    print(f"Points        : {points}")
    print(f"include_warn  : {bool(args.include_warn)}")
    print(f"ignore_qc     : {bool(args.use_all_runs_ignore_qc)}")


if __name__ == "__main__":
    main()
