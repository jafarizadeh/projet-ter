#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
plot_compare_distances.py

A thesis-grade plotting + analysis harness for WLAN experiments across distances (near/mid/far).

Design goals
------------
- Reproducible: deterministic figure naming, PNG+PDF outputs, explicit data-quality report.
- Defensible: avoids scientifically-invalid cross-target differences; reports nonparametric tests.
- Portable: works with either:
    (A) project layout: results/<scenario>/<ap>/<band>/<distance>/excels/summary_runs_master.csv
    (B) direct CSV inputs for near/mid/far (e.g., summary_runs_near.csv, ...)

Outputs (default)
-----------------
<out_dir>/
  00_data_quality_report.txt
  00_summary_stats_by_distance.csv
  00_summary_stats_by_distance.tex
  00_tests_kruskal_wallis.csv
  00_tests_pairwise_mannwhitney_holm.csv
  00_correlations_spearman.csv
  figures/
    01_box_dl_throughput.(png|pdf)
    02_box_ul_throughput.(png|pdf)
    ...
    99_* 

Notes on scientific validity
----------------------------
- Baseline RTT is typically measured to *server* while under-load RTT is measured to *AP*.
  Therefore, ΔRTT = RTT_underload(to AP) - RTT_baseline(to server) is NOT a valid queueing
  indicator. This script will NOT compute that difference by default.
- If you have baseline-to-AP RTT (idle) as a dedicated metric/column, you can enable a valid
  queueing indicator: ΔRTT_AP = RTT_underload(to AP) - RTT_baseline(to AP).

Dependencies
------------
- pandas, numpy, matplotlib
- scipy is optional (used for p-values); the script falls back gracefully if missing.

Usage examples
--------------
- Project layout:
    python3 plot_compare_distances.py --scenario single-ap --ap u7-pro --band 2p4g

Authoring tips
--------------
- Prefer reporting median [Q1,Q3] and p95/p99 (when available) for RTT-related metrics.
- Put the post-hoc table (Holm-corrected Mann–Whitney) in appendix if the chapter is dense.
"""
from __future__ import annotations

import argparse
import math
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Sequence, Tuple

import numpy as np
import pandas as pd
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

DIST_ORDER = ["near", "mid", "far"]

# -------------------- optional stats (scipy) --------------------
try:
    from scipy import stats as _scipy_stats  # type: ignore
except Exception:  # pragma: no cover
    _scipy_stats = None

# -------------------- utilities --------------------
def detect_project_root(start: Path) -> Path:
    cur = start.resolve()
    for _ in range(14):
        if (cur / "results").is_dir():
            return cur
        cur = cur.parent
    return start.resolve().parent

def _to_num(s: pd.Series) -> pd.Series:
    return pd.to_numeric(s, errors="coerce")

def _ensure_numeric(df: pd.DataFrame, cols: Iterable[str]) -> None:
    for c in cols:
        if c in df.columns:
            df[c] = _to_num(df[c])

def _pick_col(df: pd.DataFrame, candidates: Sequence[str]) -> Optional[str]:
    for c in candidates:
        if c in df.columns:
            return c
    return None

def _mkdir(p: Path) -> None:
    p.mkdir(parents=True, exist_ok=True)

def save_fig_both_formats(basepath: Path, dpi_png: int = 220) -> None:
    basepath.parent.mkdir(parents=True, exist_ok=True)
    plt.savefig(str(basepath.with_suffix(".png")), dpi=dpi_png)
    plt.savefig(str(basepath.with_suffix(".pdf")))

def _boxplot_data(df: pd.DataFrame, ycol: str) -> Tuple[List[np.ndarray], List[str]]:
    data: List[np.ndarray] = []
    labels: List[str] = []
    for dist in DIST_ORDER:
        s = df.loc[df["distance"] == dist, ycol].dropna()
        if len(s) == 0:
            continue
        data.append(s.values)
        labels.append(dist)
    return data, labels

# -------------------- plotting --------------------
def save_boxplot(df: pd.DataFrame, ycol: str, title: str, ylabel: str,
                 out_base: Path, logy: bool = False, show_n: bool = True) -> bool:
    data, labels = _boxplot_data(df, ycol)
    if not data:
        return False
    plt.figure(figsize=(8.4, 4.9))
    plt.boxplot(data, labels=labels, showfliers=True)
    if show_n:
        # show n per group in x tick labels
        new_labels = []
        for lab in labels:
            n = int(df.loc[df["distance"] == lab, ycol].dropna().shape[0])
            new_labels.append(f"{lab}\n(n={n})")
        plt.gca().set_xticklabels(new_labels)
    plt.title(title)
    plt.ylabel(ylabel)
    plt.grid(True, axis="y", linestyle="--", alpha=0.35)
    if logy:
        plt.yscale("log")
    plt.tight_layout()
    save_fig_both_formats(out_base)
    plt.close()
    return True

def save_scatter(df: pd.DataFrame, xcol: str, ycol: str, title: str,
                 xlabel: str, ylabel: str, out_base: Path) -> bool:
    plt.figure(figsize=(7.6, 5.4))
    any_pts = False
    for dist in DIST_ORDER:
        sub = df[df["distance"] == dist]
        if xcol not in sub.columns or ycol not in sub.columns:
            continue
        x = sub[xcol]
        y = sub[ycol]
        m = x.notna() & y.notna()
        if int(m.sum()) == 0:
            continue
        any_pts = True
        plt.scatter(x[m], y[m], label=dist, alpha=0.85)
    if not any_pts:
        plt.close()
        return False
    plt.title(title)
    plt.xlabel(xlabel)
    plt.ylabel(ylabel)
    plt.grid(True, linestyle="--", alpha=0.35)
    plt.legend()
    plt.tight_layout()
    save_fig_both_formats(out_base)
    plt.close()
    return True

def save_empirical_cdf(df: pd.DataFrame, col: str, title: str, xlabel: str,
                       out_base: Path, per_run_note: str = "") -> bool:
    """
    Empirical CDF over the *per-run* values of `col` (not per-packet time series).
    """
    plt.figure(figsize=(7.9, 5.2))
    any_curve = False
    for dist in DIST_ORDER:
        s = df.loc[df["distance"] == dist, col].dropna().sort_values()
        if len(s) == 0:
            continue
        y = np.arange(1, len(s) + 1) / len(s)
        plt.plot(s.values, y, label=f"{dist} (n={len(s)})")
        any_curve = True
    if not any_curve:
        plt.close()
        return False
    plt.title(title + (f"\n{per_run_note}" if per_run_note else ""))
    plt.xlabel(xlabel)
    plt.ylabel("Empirical CDF")
    plt.grid(True, linestyle="--", alpha=0.35)
    plt.legend()
    plt.tight_layout()
    save_fig_both_formats(out_base)
    plt.close()
    return True

# -------------------- statistics --------------------
def _kruskal_wallis(groups: List[np.ndarray]) -> Tuple[float, float]:
    if _scipy_stats is not None:
        h, p = _scipy_stats.kruskal(*groups)
        return float(h), float(p)
    # fallback: no p-value without scipy; return NaN p
    return float("nan"), float("nan")

def _mannwhitney_u(a: np.ndarray, b: np.ndarray) -> Tuple[float, float]:
    if _scipy_stats is not None:
        u, p = _scipy_stats.mannwhitneyu(a, b, alternative="two-sided")
        return float(u), float(p)
    return float("nan"), float("nan")

def holm_correction(pvals: Sequence[float]) -> List[float]:
    """
    Holm–Bonferroni correction.
    Returns adjusted p-values in the original order.
    """
    m = len(pvals)
    order = np.argsort(pvals)
    adj = [0.0] * m
    prev = 0.0
    for k, idx in enumerate(order):
        p = pvals[idx]
        factor = m - k
        ap = min(1.0, p * factor)
        ap = max(ap, prev)  # monotone
        adj[idx] = ap
        prev = ap
    return adj

def spearman_corr(x: np.ndarray, y: np.ndarray) -> Tuple[float, float]:
    if _scipy_stats is not None:
        rho, p = _scipy_stats.spearmanr(x, y)
        return float(rho), float(p)
    # fallback: rho only; p NaN
    rx = pd.Series(x).rank().to_numpy()
    ry = pd.Series(y).rank().to_numpy()
    rho = np.corrcoef(rx, ry)[0, 1]
    return float(rho), float("nan")

# -------------------- derived metrics & harmonization --------------------
@dataclass
class ColumnMap:
    dl_mbps: Optional[str]
    ul_mbps: Optional[str]
    under_ul_mbps: Optional[str]
    dl_bytes: Optional[str]
    ul_bytes: Optional[str]
    under_bytes: Optional[str]

def infer_columns(df: pd.DataFrame) -> ColumnMap:
    # Prefer receiver-side goodput where available (thesis consistency).
    dl_mbps = _pick_col(df, ["tcp_dl_mbps_sum_receiver", "dl_mbps_receiver", "tcp_dl_mbps_sum_sender", "dl_mbps_sender"])
    ul_mbps = _pick_col(df, ["tcp_ul_mbps_sum_receiver", "ul_mbps_receiver", "tcp_ul_mbps_sum_sender", "ul_mbps_sender"])
    under_ul_mbps = _pick_col(df, ["underload_ul_mbps_sum_receiver", "under_mbps_receiver",
                                   "underload_ul_mbps_sum_sender", "under_mbps_sender"])
    dl_bytes = _pick_col(df, ["dl_bytes_receiver", "dl_bytes_sender"])
    ul_bytes = _pick_col(df, ["ul_bytes_receiver", "ul_bytes_sender"])
    under_bytes = _pick_col(df, ["under_bytes_receiver", "under_bytes_sender"])
    return ColumnMap(dl_mbps, ul_mbps, under_ul_mbps, dl_bytes, ul_bytes, under_bytes)

def add_derived_metrics(df: pd.DataFrame) -> pd.DataFrame:
    cm = infer_columns(df)
    # Harmonize base columns
    if cm.dl_mbps: df["dl_mbps"] = _to_num(df[cm.dl_mbps])
    if cm.ul_mbps: df["ul_mbps"] = _to_num(df[cm.ul_mbps])
    if cm.under_ul_mbps: df["under_ul_mbps"] = _to_num(df[cm.under_ul_mbps])

    if cm.dl_bytes: df["dl_bytes"] = _to_num(df[cm.dl_bytes])
    if cm.ul_bytes: df["ul_bytes"] = _to_num(df[cm.ul_bytes])
    if cm.under_bytes: df["under_bytes"] = _to_num(df[cm.under_bytes])

    # core numeric columns
    _ensure_numeric(df, [
        "signal_dbm_before", "signal_dbm_after",
        "rx_mbps_before", "tx_mbps_before",
        "rx_mbps_after", "tx_mbps_after",
        "retry_rate", "fail_rate",
        "ul_retrans_sender", "dl_retrans_sender", "under_retrans_sender",
        "ping_base_rtt_avg_ms", "ping_base_rtt_mdev_ms", "ping_base_loss_pct",
        "ping_load_rtt_avg_ms", "ping_load_rtt_mdev_ms", "ping_load_loss_pct",
        "ping_load_rtt_min_ms", "ping_load_rtt_max_ms",
        "ping_base_rtt_min_ms", "ping_base_rtt_max_ms",
    ])

    # UL/DL ratio (per-run)
    if "ul_mbps" in df.columns and "dl_mbps" in df.columns:
        df["ul_dl_ratio"] = df["ul_mbps"] / df["dl_mbps"].replace(0, np.nan)

    # Efficiency proxies (goodput / negotiated PHY)
    if "ul_mbps" in df.columns and "tx_mbps_before" in df.columns:
        df["ul_eff"] = df["ul_mbps"] / df["tx_mbps_before"].replace(0, np.nan)
    if "dl_mbps" in df.columns and "rx_mbps_before" in df.columns:
        df["dl_eff"] = df["dl_mbps"] / df["rx_mbps_before"].replace(0, np.nan)

    # TCP retransmits per MB delivered (decimal MB)
    if "ul_retrans_sender" in df.columns and "ul_bytes" in df.columns:
        df["ul_retrans_per_mb"] = df["ul_retrans_sender"] / (df["ul_bytes"] / 1_000_000).replace(0, np.nan)
    if "under_retrans_sender" in df.columns and "under_bytes" in df.columns:
        df["under_retrans_per_mb"] = df["under_retrans_sender"] / (df["under_bytes"] / 1_000_000).replace(0, np.nan)

    # Valid queueing indicator only if baseline-to-AP exists (idle to AP)
    # If you add such a metric later, name it ping_base_to_ap_rtt_avg_ms (recommended).
    if "ping_base_to_ap_rtt_avg_ms" in df.columns and "ping_load_rtt_avg_ms" in df.columns:
        _ensure_numeric(df, ["ping_base_to_ap_rtt_avg_ms"])
        df["delta_rtt_ap_ms"] = df["ping_load_rtt_avg_ms"] - df["ping_base_to_ap_rtt_avg_ms"]

    return df

def filter_quality(df: pd.DataFrame, keep: Sequence[str]) -> pd.DataFrame:
    if "run_quality" not in df.columns:
        return df.copy()
    return df[df["run_quality"].isin(keep)].copy()

# -------------------- IO: load --------------------
def load_from_project(proj: Path, scenario: str, ap: str, band: str, dist: str) -> pd.DataFrame:
    p = proj / "results" / scenario / ap / band / dist / "excels" / "summary_runs_master.csv"
    if not p.exists():
        raise FileNotFoundError(f"Missing: {p}")
    df = pd.read_csv(p)
    df["distance"] = dist
    return df

def load_from_csv(path: Path, dist: str) -> pd.DataFrame:
    df = pd.read_csv(path)
    # If distance column is absent or inconsistent, override with provided dist
    df["distance"] = dist
    return df

# -------------------- reporting --------------------
def summarize_by_distance(df: pd.DataFrame, metrics: Dict[str, str]) -> pd.DataFrame:
    rows = []
    for dist in DIST_ORDER:
        sub = df[df["distance"] == dist]
        for col, desc in metrics.items():
            if col not in sub.columns:
                continue
            s = sub[col].dropna()
            if len(s) == 0:
                continue
            rows.append({
                "distance": dist,
                "metric": col,
                "description": desc,
                "n": int(len(s)),
                "median": float(s.median()),
                "p25": float(s.quantile(0.25)),
                "p75": float(s.quantile(0.75)),
                "mean": float(s.mean()),
                "std": float(s.std(ddof=1)) if len(s) > 1 else 0.0,
                "min": float(s.min()),
                "max": float(s.max()),
            })
    return pd.DataFrame(rows)

def df_to_latex_booktabs(df: pd.DataFrame, caption: str, label: str,
                         col_order: Sequence[str]) -> str:
    """
    Produce a compact LaTeX table (booktabs) for median [Q1,Q3] per distance.
    Expects df with columns: distance, metric, description, median, p25, p75.
    """
    # pivot to one row per metric
    def fmt(med, p25, p75):
        if pd.isna(med): return "--"
        return f"{med:.3g} [{p25:.3g}, {p75:.3g}]"

    metrics = df["metric"].unique().tolist()
    lines = []
    lines.append(r"\begin{table}[t]")
    lines.append(r"  \centering")
    lines.append(f"  \\caption{{{caption}}}")
    lines.append(f"  \\label{{{label}}}")
    lines.append(r"  \begin{tabular}{lccc}")
    lines.append(r"    \toprule")
    lines.append(r"    \textbf{Metric} & \textbf{Near} & \textbf{Mid} & \textbf{Far} \\")
    lines.append(r"    \midrule")
    for m in metrics:
        sub = df[df["metric"] == m]
        desc = sub["description"].iloc[0] if len(sub) else m
        row = [desc]
        for dist in DIST_ORDER:
            d = sub[sub["distance"] == dist]
            if len(d) == 0:
                row.append("--")
            else:
                row.append(fmt(d["median"].iloc[0], d["p25"].iloc[0], d["p75"].iloc[0]))
        lines.append("    " + " & ".join(row) + r" \\")
    lines.append(r"    \bottomrule")
    lines.append(r"  \end{tabular}")
    lines.append(r"\end{table}")
    return "\n".join(lines)

def write_text(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")

def data_quality_report(df: pd.DataFrame, out_txt: Path, expected_n: int = 10) -> None:
    lines = []
    lines.append("Data quality report")
    lines.append("===================")
    lines.append(f"Total rows: {len(df)}")
    lines.append("")
    for dist in DIST_ORDER:
        sub = df[df["distance"] == dist]
        lines.append(f"[{dist}] rows={len(sub)} (expected ~{expected_n})")
        if "run_quality" in sub.columns:
            vc = sub["run_quality"].value_counts(dropna=False).to_dict()
            lines.append(f"  run_quality counts: {vc}")
        # missingness snapshot
        key_cols = ["dl_mbps", "ul_mbps", "ping_base_rtt_avg_ms", "ping_load_rtt_avg_ms",
                    "signal_dbm_before", "rx_mbps_before", "tx_mbps_before", "retry_rate"]
        miss = {c: int(sub[c].isna().sum()) for c in key_cols if c in sub.columns}
        lines.append(f"  missing key fields: {miss}")
    write_text(out_txt, "\n".join(lines))

# -------------------- hypothesis tests --------------------
def run_kruskal_wallis(df: pd.DataFrame, metrics: Dict[str, str]) -> pd.DataFrame:
    rows = []
    for col, desc in metrics.items():
        if col not in df.columns:
            continue
        groups = []
        for dist in DIST_ORDER:
            s = df.loc[df["distance"] == dist, col].dropna()
            if len(s) == 0:
                groups = []
                break
            groups.append(s.to_numpy())
        if not groups:
            continue
        h, p = _kruskal_wallis(groups)
        rows.append({"metric": col, "description": desc, "H": h, "p_value": p})
    return pd.DataFrame(rows)

def run_pairwise_mw_holm(df: pd.DataFrame, col: str, desc: str) -> pd.DataFrame:
    pairs = [("near", "mid"), ("near", "far"), ("mid", "far")]
    pvals = []
    uvals = []
    for a, b in pairs:
        sa = df.loc[df["distance"] == a, col].dropna().to_numpy()
        sb = df.loc[df["distance"] == b, col].dropna().to_numpy()
        if len(sa) == 0 or len(sb) == 0:
            u, p = float("nan"), float("nan")
        else:
            u, p = _mannwhitney_u(sa, sb)
        uvals.append(u)
        pvals.append(p)
    adj = holm_correction([p if not math.isnan(p) else 1.0 for p in pvals])
    rows = []
    for (a, b), u, p, ap in zip(pairs, uvals, pvals, adj):
        rows.append({
            "metric": col, "description": desc,
            "pair": f"{a} vs {b}", "U": u, "p_value": p, "p_holm": ap
        })
    return pd.DataFrame(rows)

def run_spearman_by_distance(df: pd.DataFrame, xcol: str, ycol: str, desc: str) -> pd.DataFrame:
    rows = []
    for dist in DIST_ORDER:
        sub = df[df["distance"] == dist]
        if xcol not in sub.columns or ycol not in sub.columns:
            continue
        x = sub[xcol]
        y = sub[ycol]
        m = x.notna() & y.notna()
        if int(m.sum()) < 3:
            continue
        rho, p = spearman_corr(x[m].to_numpy(), y[m].to_numpy())
        rows.append({"distance": dist, "x": xcol, "y": ycol, "description": desc,
                     "n": int(m.sum()), "rho": rho, "p_value": p})
    return pd.DataFrame(rows)

# -------------------- main --------------------
def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--proj-root", default=None, help="Project root (auto-detect if omitted)")
    ap.add_argument("--scenario", default="single-ap", help="e.g., single-ap")
    ap.add_argument("--ap", default=None, help="e.g., u7-pro (required for project mode)")
    ap.add_argument("--band", default="2p4g", help="e.g., 2p4g")
    ap.add_argument("--distances", default="near,mid,far", help="Comma list, default near,mid,far")

    ap.add_argument("--near-csv", default=None, help="Direct CSV for near")
    ap.add_argument("--mid-csv", default=None, help="Direct CSV for mid")
    ap.add_argument("--far-csv", default=None, help="Direct CSV for far")

    ap.add_argument("--out-dir", default=None, help="Output directory (defaults to project plots dir)")
    ap.add_argument("--keep-quality", default="OK,WARN", help="Comma list: OK,WARN,BAD")
    ap.add_argument("--expected-n", default=10, type=int, help="Expected runs per distance (for reporting)")

    ap.add_argument("--enable-cross-target-delta-rtt", action="store_true",
                    help="Compute ΔRTT(toAP - toServer). Not recommended; off by default.")

    args = ap.parse_args()
    distances = [d.strip() for d in args.distances.split(",") if d.strip()]
    # ensure ordering consistency
    global DIST_ORDER
    DIST_ORDER = distances

    keep = tuple([x.strip() for x in args.keep_quality.split(",") if x.strip()])

    # Load
    dfs = []
    direct_mode = args.near_csv or args.mid_csv or args.far_csv
    if direct_mode:
        mapping = {"near": args.near_csv, "mid": args.mid_csv, "far": args.far_csv}
        for dist in DIST_ORDER:
            p = mapping.get(dist)
            if not p:
                print(f"[ERR] missing --{dist}-csv", file=sys.stderr)
                return 2
            df = load_from_csv(Path(p), dist)
            df = add_derived_metrics(df)
            df = filter_quality(df, keep)
            dfs.append(df)
        proj = Path.cwd()
        out_dir = Path(args.out_dir) if args.out_dir else (proj / "plots_distance_suite")
    else:
        if not args.ap:
            print("[ERR] --ap is required for project mode.", file=sys.stderr)
            return 2
        proj = Path(args.proj_root).expanduser().resolve() if args.proj_root else detect_project_root(Path(__file__).resolve())
        for dist in DIST_ORDER:
            df = load_from_project(proj, args.scenario, args.ap, args.band, dist)
            df = add_derived_metrics(df)
            df = filter_quality(df, keep)
            dfs.append(df)
        out_dir = Path(args.out_dir) if args.out_dir else (proj / "results" / args.scenario / args.ap / args.band / "plots")

    all_df = pd.concat(dfs, ignore_index=True)

    fig_dir = out_dir / "figures"
    _mkdir(out_dir)
    _mkdir(fig_dir)

    # Data-quality report
    data_quality_report(all_df, out_dir / "00_data_quality_report.txt", expected_n=args.expected_n)

    # Metrics to summarize + test
    metrics: Dict[str, str] = {
        "dl_mbps": "TCP DL goodput (Mbps)",
        "ul_mbps": "TCP UL goodput (Mbps)",
        "under_ul_mbps": "Under-load UL goodput (Mbps)",
        "ul_dl_ratio": "UL/DL ratio (per-run UL_i / DL_i)",
        "ul_eff": "UL efficiency = UL goodput / TX PHY",
        "dl_eff": "DL efficiency = DL goodput / RX PHY",
        "ping_base_rtt_avg_ms": "Baseline RTT avg (to server) (ms)",
        "ping_load_rtt_avg_ms": "Under-load RTT avg (to AP) (ms)",
        "ping_base_rtt_mdev_ms": "Baseline jitter mdev (ms)",
        "ping_load_rtt_mdev_ms": "Under-load jitter mdev (ms)",
        "ping_base_loss_pct": "Baseline loss (%)",
        "ping_load_loss_pct": "Under-load loss (%)",
        "signal_dbm_before": "RSSI before (dBm)",
        "rx_mbps_before": "RX PHY before (Mbps)",
        "tx_mbps_before": "TX PHY before (Mbps)",
        "retry_rate": "Wi-Fi retry_rate (Δretries/Δtx_pkts)",
        "fail_rate": "Wi-Fi fail_rate (Δfailed/Δtx_pkts)",
        "ul_retrans_sender": "UL TCP retransmits (iperf3)",
        "ul_retrans_per_mb": "UL TCP retrans/MB",
    }
    # optional valid delta RTT (to AP vs to AP)
    if "delta_rtt_ap_ms" in all_df.columns:
        metrics["delta_rtt_ap_ms"] = "Queueing indicator: ΔRTT_AP = under-load(to AP) - idle(to AP) (ms)"
    elif args.enable_cross_target_delta_rtt and "ping_load_rtt_avg_ms" in all_df.columns and "ping_base_rtt_avg_ms" in all_df.columns:
        all_df["delta_rtt_cross_target_ms"] = all_df["ping_load_rtt_avg_ms"] - all_df["ping_base_rtt_avg_ms"]
        metrics["delta_rtt_cross_target_ms"] = "NOT RECOMMENDED: ΔRTT = under-load(to AP) - baseline(to server) (ms)"

    # Summary stats
    summ = summarize_by_distance(all_df, metrics)
    summ.to_csv(out_dir / "00_summary_stats_by_distance.csv", index=False)
    # LaTeX table (median [Q1,Q3]) for a curated subset
    curated = summ[summ["metric"].isin([
        "signal_dbm_before", "rx_mbps_before", "tx_mbps_before",
        "dl_mbps", "ul_mbps", "ul_dl_ratio",
        "retry_rate", "ul_retrans_per_mb",
        "ping_base_rtt_avg_ms", "ping_load_rtt_avg_ms", "ping_load_loss_pct",
        "ul_eff", "dl_eff",
    ])].copy()
    if len(curated):
        tex = df_to_latex_booktabs(curated, caption="Summary by distance (median [Q1,Q3], N per point).",
                                   label="tab:summary-by-distance", col_order=[])
        write_text(out_dir / "00_summary_stats_by_distance.tex", tex)

    # Hypothesis tests (omnibus)
    kw = run_kruskal_wallis(all_df, {k: v for k, v in metrics.items() if k in all_df.columns})
    kw.to_csv(out_dir / "00_tests_kruskal_wallis.csv", index=False)

    # Pairwise tests for key KPIs (post-hoc)
    posthoc_metrics = ["ul_mbps", "dl_mbps", "ping_load_loss_pct", "ul_eff", "ul_retrans_per_mb"]
    pw_rows = []
    for m in posthoc_metrics:
        if m in all_df.columns:
            pw_rows.append(run_pairwise_mw_holm(all_df, m, metrics.get(m, m)))
    if pw_rows:
        pw = pd.concat(pw_rows, ignore_index=True)
        pw.to_csv(out_dir / "00_tests_pairwise_mannwhitney_holm.csv", index=False)

    # Correlations (within each distance)
    corr_rows = []
    corr_specs = [
        ("rx_mbps_before", "dl_mbps", "DL goodput vs RX PHY (within distance)"),
        ("tx_mbps_before", "ul_mbps", "UL goodput vs TX PHY (within distance)"),
        ("retry_rate", "ul_mbps", "UL goodput vs retry_rate (within distance)"),
        ("retry_rate", "ping_load_rtt_avg_ms", "Under-load RTT vs retry_rate (within distance)"),
    ]
    for x, y, desc in corr_specs:
        if x in all_df.columns and y in all_df.columns:
            corr_rows.append(run_spearman_by_distance(all_df, x, y, desc))
    if corr_rows:
        corr = pd.concat(corr_rows, ignore_index=True)
        corr.to_csv(out_dir / "00_correlations_spearman.csv", index=False)

    # -------------------- FIGURES --------------------
    # Throughput boxplots
    save_boxplot(all_df, "dl_mbps", "DL TCP Goodput vs Distance", "Mbps", fig_dir / "01_box_dl_throughput")
    save_boxplot(all_df, "ul_mbps", "UL TCP Goodput vs Distance", "Mbps", fig_dir / "02_box_ul_throughput")
    if "under_ul_mbps" in all_df.columns:
        save_boxplot(all_df, "under_ul_mbps", "Under-load UL Goodput vs Distance", "Mbps", fig_dir / "03_box_under_ul_throughput")

    # Latency & jitter
    if "ping_base_rtt_avg_ms" in all_df.columns:
        save_boxplot(all_df, "ping_base_rtt_avg_ms", "Baseline RTT avg (to server) vs Distance", "ms", fig_dir / "04_box_rtt_baseline")
    if "ping_load_rtt_avg_ms" in all_df.columns:
        save_boxplot(all_df, "ping_load_rtt_avg_ms", "Under-load RTT avg (to AP) vs Distance", "ms", fig_dir / "05_box_rtt_underload")
    if "ping_base_rtt_mdev_ms" in all_df.columns:
        save_boxplot(all_df, "ping_base_rtt_mdev_ms", "Baseline jitter mdev vs Distance", "ms", fig_dir / "06_box_jitter_baseline_mdev")
    if "ping_load_rtt_mdev_ms" in all_df.columns:
        save_boxplot(all_df, "ping_load_rtt_mdev_ms", "Under-load jitter mdev vs Distance", "ms", fig_dir / "07_box_jitter_underload_mdev")

    # Loss
    if "ping_base_loss_pct" in all_df.columns:
        save_boxplot(all_df, "ping_base_loss_pct", "Baseline loss (to server) vs Distance", "loss (%)", fig_dir / "08_box_loss_baseline")
    if "ping_load_loss_pct" in all_df.columns:
        save_boxplot(all_df, "ping_load_loss_pct", "Under-load loss (to AP) vs Distance", "loss (%)", fig_dir / "09_box_loss_underload")

    # RSSI + PHY
    if "signal_dbm_before" in all_df.columns:
        save_boxplot(all_df, "signal_dbm_before", "RSSI (before) vs Distance", "dBm", fig_dir / "10_box_rssi_before")
    if "rx_mbps_before" in all_df.columns:
        save_boxplot(all_df, "rx_mbps_before", "RX PHY (before) vs Distance", "Mbps", fig_dir / "11_box_rxphy_before")
    if "tx_mbps_before" in all_df.columns:
        save_boxplot(all_df, "tx_mbps_before", "TX PHY (before) vs Distance", "Mbps", fig_dir / "12_box_txphy_before")

    # Reliability
    if "retry_rate" in all_df.columns:
        save_boxplot(all_df, "retry_rate", "Wi-Fi retry_rate vs Distance", "ratio", fig_dir / "13_box_retry_rate", logy=False)
    if "fail_rate" in all_df.columns:
        save_boxplot(all_df, "fail_rate", "Wi-Fi fail_rate vs Distance", "ratio", fig_dir / "14_box_fail_rate", logy=False)

    # Efficiency
    if "ul_eff" in all_df.columns:
        save_boxplot(all_df, "ul_eff", "UL efficiency (UL goodput / TX PHY) vs Distance", "ratio", fig_dir / "15_box_ul_efficiency")
    if "dl_eff" in all_df.columns:
        save_boxplot(all_df, "dl_eff", "DL efficiency (DL goodput / RX PHY) vs Distance", "ratio", fig_dir / "16_box_dl_efficiency")

    # UL/DL ratio
    if "ul_dl_ratio" in all_df.columns:
        save_boxplot(all_df, "ul_dl_ratio", "UL/DL ratio (per-run) vs Distance", "ratio", fig_dir / "17_box_ul_dl_ratio")

    # Valid delta RTT (optional)
    if "delta_rtt_ap_ms" in all_df.columns:
        save_boxplot(all_df, "delta_rtt_ap_ms", "Queueing indicator: ΔRTT_AP vs Distance", "ms", fig_dir / "18_box_delta_rtt_ap")
    elif "delta_rtt_cross_target_ms" in all_df.columns:
        save_boxplot(all_df, "delta_rtt_cross_target_ms", "NOT RECOMMENDED: cross-target ΔRTT vs Distance", "ms", fig_dir / "18_box_delta_rtt_cross_target")

    # CDF (per-run distribution)
    if "ping_load_rtt_avg_ms" in all_df.columns:
        save_empirical_cdf(all_df, "ping_load_rtt_avg_ms",
                           "Empirical CDF of Under-load RTT avg (to AP) by Distance",
                           "Under-load RTT avg (ms)",
                           fig_dir / "19_cdf_underload_rtt_avg",
                           per_run_note="(CDF over per-run averages, not per-packet samples)")

    # Causal scatters
    if "ul_retrans_sender" in all_df.columns and "ul_mbps" in all_df.columns:
        save_scatter(all_df, "ul_retrans_sender", "ul_mbps",
                     "UL goodput vs TCP retransmits (by distance)",
                     "UL TCP retransmits (iperf3)", "UL goodput (Mbps)",
                     fig_dir / "20_scatter_ul_vs_retrans")
    if "ul_retrans_per_mb" in all_df.columns and "ul_mbps" in all_df.columns:
        save_scatter(all_df, "ul_retrans_per_mb", "ul_mbps",
                     "UL goodput vs retrans/MB (by distance)",
                     "UL retransmits per MB", "UL goodput (Mbps)",
                     fig_dir / "21_scatter_ul_vs_retrans_per_mb")
    if "retry_rate" in all_df.columns and "ul_mbps" in all_df.columns:
        save_scatter(all_df, "retry_rate", "ul_mbps",
                     "UL goodput vs Wi-Fi retry_rate (by distance)",
                     "Wi-Fi retry_rate (Δretries/Δtx_pkts)", "UL goodput (Mbps)",
                     fig_dir / "22_scatter_ul_vs_retry_rate")
    if "retry_rate" in all_df.columns and "ping_load_rtt_avg_ms" in all_df.columns:
        save_scatter(all_df, "retry_rate", "ping_load_rtt_avg_ms",
                     "Under-load RTT avg (to AP) vs Wi-Fi retry_rate (by distance)",
                     "Wi-Fi retry_rate (Δretries/Δtx_pkts)", "Under-load RTT avg (ms)",
                     fig_dir / "23_scatter_rtt_underload_vs_retry_rate")
    if "rx_mbps_before" in all_df.columns and "dl_mbps" in all_df.columns:
        save_scatter(all_df, "rx_mbps_before", "dl_mbps",
                     "DL goodput vs RX PHY (by distance)",
                     "RX PHY (Mbps)", "DL goodput (Mbps)",
                     fig_dir / "24_scatter_dl_vs_rxphy")
    if "tx_mbps_before" in all_df.columns and "ul_mbps" in all_df.columns:
        save_scatter(all_df, "tx_mbps_before", "ul_mbps",
                     "UL goodput vs TX PHY (by distance)",
                     "TX PHY (Mbps)", "UL goodput (Mbps)",
                     fig_dir / "25_scatter_ul_vs_txphy")

    print(f"[OK] Output: {out_dir}")
    print("[OK] Figures: PNG + PDF in figures/")
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
