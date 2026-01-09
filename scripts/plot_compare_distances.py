#!/usr/bin/env python3
# -*- coding: utf-8 -*-

"""
plot_compare_distances.py

Goal
-----
Generate *thesis-grade* comparative plots for near/mid/far from:
  results/<scenario>/<ap>/<band>/<dist>/excels/summary_runs_master.csv

Outputs
--------
Writes BOTH PNG and PDF for each figure into:
  results/<scenario>/<ap>/<band>/plots/

Also writes:
  00_summary_stats_by_distance.csv

Key thesis plots (high-signal)
------------------------------
1) Throughput vs distance: DL / UL / Under-load UL (boxplots)
2) Latency & jitter vs distance: baseline (to server) / under-load (to AP) (boxplots)
3) Loss vs distance (boxplots)
4) RSSI & PHY vs distance (boxplots)
5) Wi-Fi reliability vs distance: retry_rate & fail_rate (boxplots)
6) Queueing indicator: ΔRTT = RTT_underload(AP) - RTT_baseline(server) (boxplot)
7) Tail-latency view: CDF of under-load RTT (near/mid/far on one plot)
8) Causal scatters:
   - UL throughput vs TCP retransmits
   - UL throughput vs retry_rate
   - Under-load RTT vs retry_rate
   - DL throughput vs RX PHY
   - UL throughput vs TX PHY

Notes
-----
- Uses only matplotlib (no seaborn).
- If station counters are cumulative (typical), it computes deltas from before/after if needed.
- Filters runs by run_quality (default keep: OK,WARN).

Exemple:
  - python3 plot_compare_distances.py --scenario single-ap --ap u7-pro --band 2p4g

"""

import argparse
from pathlib import Path
import pandas as pd
import numpy as np
import matplotlib.pyplot as plt

DIST_ORDER = ["near", "mid", "far"]


# -------------------- helpers --------------------
def detect_project_root(start: Path) -> Path:
    cur = start.resolve()
    for _ in range(12):
        if (cur / "data").is_dir() and (cur / "results").is_dir():
            return cur
        cur = cur.parent
    return start.resolve().parent


def _pick_col(df: pd.DataFrame, candidates):
    for c in candidates:
        if c in df.columns:
            return c
    return None


def _to_num(series: pd.Series) -> pd.Series:
    return pd.to_numeric(series, errors="coerce")


def _ensure_numeric(df: pd.DataFrame, cols):
    for c in cols:
        if c in df.columns:
            df[c] = _to_num(df[c])


def save_fig_both_formats(basepath: Path, dpi_png: int = 220) -> None:
    """
    Save current figure as <basepath>.png and <basepath>.pdf (vector).
    basepath must NOT have suffix.
    """
    basepath.parent.mkdir(parents=True, exist_ok=True)
    plt.savefig(str(basepath.with_suffix(".png")), dpi=dpi_png)
    plt.savefig(str(basepath.with_suffix(".pdf")))


def _boxplot_by_distance(df: pd.DataFrame, ycol: str):
    data, labels = [], []
    for dist in DIST_ORDER:
        s = df.loc[df["distance"] == dist, ycol].dropna()
        if len(s) == 0:
            continue
        data.append(s.values)
        labels.append(dist)
    return data, labels


def save_boxplot(df: pd.DataFrame, ycol: str, title: str, ylabel: str, out_base: Path, logy: bool = False):
    data, labels = _boxplot_by_distance(df, ycol)
    if not data:
        return
    plt.figure(figsize=(8.4, 4.9))
    plt.boxplot(data, labels=labels, showfliers=True)
    plt.title(title)
    plt.ylabel(ylabel)
    plt.grid(True, axis="y", linestyle="--", alpha=0.35)
    if logy:
        plt.yscale("log")
    plt.tight_layout()
    save_fig_both_formats(out_base)
    plt.close()


def save_scatter(df: pd.DataFrame, xcol: str, ycol: str, title: str, xlabel: str, ylabel: str, out_base: Path):
    plt.figure(figsize=(7.4, 5.3))
    any_pts = False
    for dist in DIST_ORDER:
        sub = df[df["distance"] == dist]
        x = sub.get(xcol)
        y = sub.get(ycol)
        if x is None or y is None:
            continue
        m = x.notna() & y.notna()
        if m.sum() == 0:
            continue
        any_pts = True
        plt.scatter(x[m], y[m], label=dist, alpha=0.85)
    if not any_pts:
        plt.close()
        return
    plt.title(title)
    plt.xlabel(xlabel)
    plt.ylabel(ylabel)
    plt.grid(True, linestyle="--", alpha=0.35)
    plt.legend()
    plt.tight_layout()
    save_fig_both_formats(out_base)
    plt.close()


def save_cdf_underload_rtt(df: pd.DataFrame, col: str, title: str, xlabel: str, out_base: Path):
    """
    Plot empirical CDF for under-load RTT for each distance (one figure).
    """
    plt.figure(figsize=(7.8, 5.2))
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
        return
    plt.title(title)
    plt.xlabel(xlabel)
    plt.ylabel("Empirical CDF")
    plt.grid(True, linestyle="--", alpha=0.35)
    plt.legend()
    plt.tight_layout()
    save_fig_both_formats(out_base)
    plt.close()


def write_summary_stats(df: pd.DataFrame, out_csv: Path):
    """
    Thesis-friendly table: mean/std/median/IQR/min/max per distance for key metrics.
    """
    metrics = {
        "dl_mbps": "DL TCP throughput (Mbps)",
        "ul_mbps": "UL TCP throughput (Mbps)",
        "under_ul_mbps": "Under-load UL throughput (Mbps)",
        "ping_base_rtt_avg_ms": "Baseline RTT avg to server (ms)",
        "ping_load_rtt_avg_ms": "Under-load RTT avg to AP (ms)",
        "delta_rtt_ms": "ΔRTT (under-load AP - baseline server) (ms)",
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
        "under_retrans_sender": "Under-load TCP retransmits (iperf3)",
    }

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
                "mean": float(s.mean()),
                "std": float(s.std(ddof=1)) if len(s) > 1 else 0.0,
                "median": float(s.median()),
                "p25": float(s.quantile(0.25)),
                "p75": float(s.quantile(0.75)),
                "min": float(s.min()),
                "max": float(s.max()),
            })
    out_csv.parent.mkdir(parents=True, exist_ok=True)
    pd.DataFrame(rows).to_csv(out_csv, index=False)


# -------------------- load / derive --------------------
def load_one(proj: Path, scenario: str, ap: str, band: str, dist: str) -> pd.DataFrame:
    p = proj / "results" / scenario / ap / band / dist / "excels" / "summary_runs_master.csv"
    if not p.exists():
        raise FileNotFoundError(f"Missing: {p}")
    df = pd.read_csv(p)
    df["distance"] = dist
    return df


def add_derived_metrics(df: pd.DataFrame) -> pd.DataFrame:

    # --- throughput columns (fallbacks) ---
    dl_col = _pick_col(df, ["dl_mbps_sender", "tcp_dl_mbps_sum_sender", "dl_mbps_receiver", "tcp_dl_mbps_sum_receiver"])
    ul_col = _pick_col(df, ["ul_mbps_sender", "tcp_ul_mbps_sum_sender"])
    un_col = _pick_col(df, ["under_mbps_sender", "underload_ul_mbps_sum_sender"])

    if dl_col:
        df["dl_mbps"] = _to_num(df[dl_col])
    if ul_col:
        df["ul_mbps"] = _to_num(df[ul_col])
    if un_col:
        df["under_ul_mbps"] = _to_num(df[un_col])

    # --- ping metrics ---
    ping_cols = [
        "ping_base_rtt_avg_ms", "ping_base_rtt_mdev_ms", "ping_base_loss_pct",
        "ping_load_rtt_avg_ms", "ping_load_rtt_mdev_ms", "ping_load_loss_pct",
    ]
    _ensure_numeric(df, ping_cols)

    # --- RSSI + PHY ---
    _ensure_numeric(df, ["signal_dbm_before", "signal_dbm_after", "rx_mbps_before", "tx_mbps_before"])

    # --- TCP retrans ---
    _ensure_numeric(df, ["ul_retrans_sender", "under_retrans_sender", "dl_retrans_sender"])

    # --- station deltas + rates (two cases) ---
    # Case A: improved summary already contains delta_tx_* and retry_rate/fail_rate
    if "retry_rate" in df.columns and "fail_rate" in df.columns:
        _ensure_numeric(df, ["retry_rate", "fail_rate"])
    else:
        # Case B: only cumulative before/after exist -> compute deltas + rates
        before_retry = _pick_col(df, ["sta_before_tx_retries"])
        after_retry  = _pick_col(df, ["sta_after_tx_retries"])
        before_fail  = _pick_col(df, ["sta_before_tx_failed"])
        after_fail   = _pick_col(df, ["sta_after_tx_failed"])
        before_txp   = _pick_col(df, ["sta_before_tx_pkts"])
        after_txp    = _pick_col(df, ["sta_after_tx_pkts"])

        if before_retry and after_retry:
            df["delta_tx_retries"] = _to_num(df[after_retry]) - _to_num(df[before_retry])
        if before_fail and after_fail:
            df["delta_tx_failed"] = _to_num(df[after_fail]) - _to_num(df[before_fail])
        if before_txp and after_txp:
            df["delta_tx_pkts"] = _to_num(df[after_txp]) - _to_num(df[before_txp])

        for c in ["delta_tx_retries", "delta_tx_failed", "delta_tx_pkts"]:
            if c in df.columns:
                df.loc[df[c] < 0, c] = np.nan

        if "delta_tx_retries" in df.columns and "delta_tx_pkts" in df.columns:
            df["retry_rate"] = df["delta_tx_retries"] / df["delta_tx_pkts"].clip(lower=1)
        if "delta_tx_failed" in df.columns and "delta_tx_pkts" in df.columns:
            df["fail_rate"] = df["delta_tx_failed"] / df["delta_tx_pkts"].clip(lower=1)

    _ensure_numeric(df, ["retry_rate", "fail_rate"])

    # --- queueing metric: ΔRTT ---
    if "ping_load_rtt_avg_ms" in df.columns and "ping_base_rtt_avg_ms" in df.columns:
        df["delta_rtt_ms"] = df["ping_load_rtt_avg_ms"] - df["ping_base_rtt_avg_ms"]

    _ensure_numeric(df, ["delta_rtt_ms"])
    return df


def filter_quality(df: pd.DataFrame, keep=("OK", "WARN")) -> pd.DataFrame:
    if "run_quality" not in df.columns:
        return df
    return df[df["run_quality"].isin(keep)].copy()


# -------------------- main --------------------
def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--proj-root", default=None, help="Project root (auto-detect if omitted)")
    ap.add_argument("--scenario", default="single-ap")
    ap.add_argument("--ap", required=True, help="e.g., u7-pro")
    ap.add_argument("--band", default="2p4g", help="e.g., 2p4g")
    ap.add_argument("--keep-quality", default="OK,WARN", help="Comma list: OK,WARN,BAD")
    args = ap.parse_args()

    proj = Path(args.proj_root).expanduser().resolve() if args.proj_root else detect_project_root(Path(__file__).resolve())
    keep = tuple([x.strip() for x in args.keep_quality.split(",") if x.strip()])

    # Load and combine
    dfs = []
    for dist in DIST_ORDER:
        df = load_one(proj, args.scenario, args.ap, args.band, dist)
        df = add_derived_metrics(df)
        df = filter_quality(df, keep=keep)
        dfs.append(df)
    all_df = pd.concat(dfs, ignore_index=True)

    out_dir = proj / "results" / args.scenario / args.ap / args.band / "plots"
    out_dir.mkdir(parents=True, exist_ok=True)

    # Summary table
    write_summary_stats(all_df, out_dir / "00_summary_stats_by_distance.csv")

    # -------------------- core thesis figures --------------------
    # 1) Throughput
    if "dl_mbps" in all_df.columns:
        save_boxplot(all_df, "dl_mbps", "DL TCP Throughput vs Distance", "Mbps",
                     out_dir / "01_box_dl_throughput", logy=False)
    if "ul_mbps" in all_df.columns:
        save_boxplot(all_df, "ul_mbps", "UL TCP Throughput vs Distance", "Mbps",
                     out_dir / "02_box_ul_throughput", logy=False)
    if "under_ul_mbps" in all_df.columns:
        save_boxplot(all_df, "under_ul_mbps", "Under-load UL Throughput vs Distance", "Mbps",
                     out_dir / "03_box_under_ul_throughput", logy=False)

    # 2) RTT & jitter
    if "ping_base_rtt_avg_ms" in all_df.columns:
        save_boxplot(all_df, "ping_base_rtt_avg_ms", "Baseline RTT (to server) vs Distance", "ms",
                     out_dir / "04_box_rtt_baseline", logy=False)
    if "ping_load_rtt_avg_ms" in all_df.columns:
        save_boxplot(all_df, "ping_load_rtt_avg_ms", "Under-load RTT (to AP) vs Distance", "ms",
                     out_dir / "05_box_rtt_underload", logy=False)
    if "ping_base_rtt_mdev_ms" in all_df.columns:
        save_boxplot(all_df, "ping_base_rtt_mdev_ms", "Baseline jitter (mdev) vs Distance", "ms",
                     out_dir / "06_box_jitter_baseline_mdev", logy=False)
    if "ping_load_rtt_mdev_ms" in all_df.columns:
        save_boxplot(all_df, "ping_load_rtt_mdev_ms", "Under-load jitter (mdev) vs Distance", "ms",
                     out_dir / "07_box_jitter_underload_mdev", logy=False)

    # 3) Loss
    if "ping_base_loss_pct" in all_df.columns:
        save_boxplot(all_df, "ping_base_loss_pct", "Baseline loss (to server) vs Distance", "loss (%)",
                     out_dir / "08_box_loss_baseline", logy=False)
    if "ping_load_loss_pct" in all_df.columns:
        save_boxplot(all_df, "ping_load_loss_pct", "Under-load loss (to AP) vs Distance", "loss (%)",
                     out_dir / "09_box_loss_underload", logy=False)

    # 4) RSSI + PHY
    if "signal_dbm_before" in all_df.columns:
        save_boxplot(all_df, "signal_dbm_before", "RSSI (before) vs Distance", "dBm",
                     out_dir / "10_box_rssi_before", logy=False)
    if "rx_mbps_before" in all_df.columns:
        save_boxplot(all_df, "rx_mbps_before", "RX PHY rate (before) vs Distance", "Mbps",
                     out_dir / "11_box_rxphy_before", logy=False)
    if "tx_mbps_before" in all_df.columns:
        save_boxplot(all_df, "tx_mbps_before", "TX PHY rate (before) vs Distance", "Mbps",
                     out_dir / "12_box_txphy_before", logy=False)

    # 5) Wi-Fi reliability
    if "retry_rate" in all_df.columns:
        save_boxplot(all_df, "retry_rate", "Wi-Fi retry_rate (Δretries/Δtx_pkts) vs Distance",
                     "ratio", out_dir / "13_box_retry_rate", logy=True)
    if "fail_rate" in all_df.columns:
        save_boxplot(all_df, "fail_rate", "Wi-Fi fail_rate (Δfailed/Δtx_pkts) vs Distance",
                     "ratio", out_dir / "14_box_fail_rate", logy=True)

    # 6) Queueing indicator
    if "delta_rtt_ms" in all_df.columns:
        save_boxplot(all_df, "delta_rtt_ms", "Queueing indicator: ΔRTT = RTT_underload(AP) - RTT_baseline(server)",
                     "ms", out_dir / "15_box_delta_rtt", logy=False)

    # 7) Tail latency: CDF under-load RTT
    if "ping_load_rtt_avg_ms" in all_df.columns:
        save_cdf_underload_rtt(all_df, "ping_load_rtt_avg_ms",
                               "Empirical CDF of Under-load RTT (to AP) by Distance",
                               "Under-load RTT avg (ms)", out_dir / "16_cdf_underload_rtt")

    # -------------------- causal scatters --------------------
    if "ul_retrans_sender" in all_df.columns and "ul_mbps" in all_df.columns:
        save_scatter(all_df, "ul_retrans_sender", "ul_mbps",
                     "UL Throughput vs TCP Retransmits (by distance)",
                     "UL TCP retransmits (iperf3)", "UL throughput (Mbps)",
                     out_dir / "17_scatter_ul_vs_retrans")

    if "retry_rate" in all_df.columns and "ul_mbps" in all_df.columns:
        save_scatter(all_df, "retry_rate", "ul_mbps",
                     "UL Throughput vs Wi-Fi retry_rate (by distance)",
                     "Wi-Fi retry_rate (Δretries/Δtx_pkts)", "UL throughput (Mbps)",
                     out_dir / "18_scatter_ul_vs_retry_rate")

    if "retry_rate" in all_df.columns and "ping_load_rtt_avg_ms" in all_df.columns:
        save_scatter(all_df, "retry_rate", "ping_load_rtt_avg_ms",
                     "Under-load RTT vs Wi-Fi retry_rate (by distance)",
                     "Wi-Fi retry_rate (Δretries/Δtx_pkts)", "Under-load RTT avg (ms)",
                     out_dir / "19_scatter_rtt_underload_vs_retry_rate")

    if "rx_mbps_before" in all_df.columns and "dl_mbps" in all_df.columns:
        save_scatter(all_df, "rx_mbps_before", "dl_mbps",
                     "DL Throughput vs RX PHY (by distance)",
                     "RX PHY (Mbps)", "DL throughput (Mbps)",
                     out_dir / "20_scatter_dl_vs_rxphy")

    if "tx_mbps_before" in all_df.columns and "ul_mbps" in all_df.columns:
        save_scatter(all_df, "tx_mbps_before", "ul_mbps",
                     "UL Throughput vs TX PHY (by distance)",
                     "TX PHY (Mbps)", "UL throughput (Mbps)",
                     out_dir / "21_scatter_ul_vs_txphy")

    print(f"[OK] Output folder: {out_dir}")
    print("[OK] Saved each figure as .png + .pdf")
    print(f"[OK] Summary stats: {out_dir / '00_summary_stats_by_distance.csv'}")


if __name__ == "__main__":
    main()
