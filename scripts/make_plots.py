#!/usr/bin/env python3
# -*- coding: utf-8 -*-

"""
make_plots.py (parameterized)

Purpose:
  Create thesis-ready plots (PNG 300dpi + PDF vector) from:
    - summary_runs.csv
    - summary_runs_master.csv

Inputs:
  <proj>/results/<scenario>/<ap>/<band>/<distance>/excels/summary_runs.csv
  <proj>/results/<scenario>/<ap>/<band>/<distance>/excels/summary_runs_master.csv

Outputs:
  <proj>/results/<scenario>/<ap>/<band>/<distance>/plots/*.png
  <proj>/results/<scenario>/<ap>/<band>/<distance>/plots/*.pdf

Common parameters:
  --scenario  single-ap | multi-ap        (default: single-ap)
  --ap        u7-pro | raspberry-pi | cisco-c9115 | ...
  --band      2p4g | 5g | 6g | all        (default: 2p4g)
  --distance  near | mid | far | all      (default: near)


Examples:
  # default (near + 2p4g)
  python3 make_plots.py --ap u7-pro

  # mid + 5g
  python3 make_plots.py --ap u7-pro --band 5g --distance mid

  # far + 6g
  python3 make_plots.py --ap cisco-c9115 --band 6g --distance far

  # generate plots for all bands/distances (loops internally)
  python3 make_plots.py --ap u7-pro --band all --distance all

Notes:
  - If compact CSV is missing but master CSV exists, master will be used as compact.
  - If neither CSV exists for a target combination, that combination is skipped.
"""

import argparse
import sys
from pathlib import Path
from typing import Optional, List, Tuple

import pandas as pd
import matplotlib.pyplot as plt


# ---------- Plot styling (thesis friendly) ----------
plt.rcParams.update({
    "figure.figsize": (7.0, 4.2),
    "figure.dpi": 120,
    "savefig.dpi": 300,
    "font.size": 11,
    "axes.titlesize": 12,
    "axes.labelsize": 11,
    "xtick.labelsize": 10,
    "ytick.labelsize": 10,
    "legend.fontsize": 10,
    "axes.grid": True,
    "grid.alpha": 0.25,
    "axes.spines.top": False,
    "axes.spines.right": False,
})


# ---------------- helpers ----------------
def die(msg: str, code: int = 2) -> None:
    print(f"ERROR: {msg}", file=sys.stderr)
    raise SystemExit(code)


def ensure_dir(p: Path) -> None:
    p.mkdir(parents=True, exist_ok=True)


def read_csv_optional(p: Path) -> Optional[pd.DataFrame]:
    if not p.exists():
        return None
    return pd.read_csv(p)


def to_num(df: pd.DataFrame, cols: List[str]) -> pd.DataFrame:
    for c in cols:
        if c in df.columns:
            df[c] = pd.to_numeric(df[c], errors="coerce")
    return df


def safe_col(df: Optional[pd.DataFrame], col: str) -> bool:
    return df is not None and col in df.columns


def fmt_idx(i: int, total: int) -> str:
    w = len(str(total))
    return f"[{i:>{w}}/{total}]"


def short_reason(reason: str) -> str:
    return reason.replace("\n", " ").strip()[:120]


def sort_runs(df: pd.DataFrame) -> pd.DataFrame:
    # Prefer ts_utc; fallback to run_dir
    if "ts_utc" in df.columns:
        df["ts_utc_dt"] = pd.to_datetime(df["ts_utc"], errors="coerce", utc=True)
        df = df.sort_values(["ts_utc_dt", "run_dir"], na_position="last")
    elif "run_dir" in df.columns:
        df = df.sort_values(["run_dir"])
    df = df.reset_index(drop=True)

    # Create x-axis label/index
    df["run_idx"] = range(1, len(df) + 1)
    df["run_label"] = df["run_idx"].astype(str)
    return df


def summary_stats_text(series: pd.Series) -> str:
    s = series.dropna()
    if len(s) == 0:
        return "n=0"
    if len(s) == 1:
        return f"n=1, value={s.iloc[0]:.2f}"
    return f"n={len(s)}, mean={s.mean():.2f}, std={s.std(ddof=1):.2f}"


def find_project_root(start: Path) -> Optional[Path]:
    """
    Walk up from `start` to find a directory that looks like the project root.
    Criteria: contains `results/` and `data/` (and ideally `.git/`).
    """
    cur = start.resolve()
    for _ in range(12):
        if (cur / "results").is_dir() and (cur / "data").is_dir():
            return cur
        cur = cur.parent
    return None


# ---------------- plotting primitives ----------------
def save_fig(out_dir: Path, prefix: str, name: str) -> Tuple[Path, Path]:
    png = out_dir / f"{prefix}__{name}.png"
    pdf = out_dir / f"{prefix}__{name}.pdf"
    plt.tight_layout()
    plt.savefig(png, bbox_inches="tight")
    plt.savefig(pdf, bbox_inches="tight")
    plt.close()
    return png, pdf


def plot_box(out_dir: Path, prefix: str, df: pd.DataFrame, col: str, title: str, ylabel: str, name: str):
    if not safe_col(df, col):
        return None
    s = pd.to_numeric(df[col], errors="coerce")
    if s.dropna().empty:
        return None

    plt.figure()
    plt.boxplot(s.dropna(), vert=True, showmeans=True)
    plt.title(title)
    plt.ylabel(ylabel)
    plt.gcf().text(0.01, 0.01, summary_stats_text(s), fontsize=9)

    return save_fig(out_dir, prefix, name)


def plot_series(out_dir: Path, prefix: str, df: pd.DataFrame, cols: List[str], title: str, ylabel: str, name: str):
    ok_cols = [c for c in cols if safe_col(df, c) and pd.to_numeric(df[c], errors="coerce").dropna().size > 0]
    if not ok_cols:
        return None

    plt.figure()
    x = df["run_idx"] if "run_idx" in df.columns else range(1, len(df) + 1)
    for c in ok_cols:
        y = pd.to_numeric(df[c], errors="coerce")
        plt.plot(x, y, marker="o", linewidth=1.2, label=c)

    plt.title(title)
    plt.xlabel("Run index")
    plt.ylabel(ylabel)
    plt.legend(loc="best")
    return save_fig(out_dir, prefix, name)


def plot_scatter(out_dir: Path, prefix: str, df: pd.DataFrame, xcol: str, ycol: str,
                 title: str, xlabel: str, ylabel: str, name: str):
    if not (safe_col(df, xcol) and safe_col(df, ycol)):
        return None
    x = pd.to_numeric(df[xcol], errors="coerce")
    y = pd.to_numeric(df[ycol], errors="coerce")
    mask = x.notna() & y.notna()
    if mask.sum() == 0:
        return None

    plt.figure()
    plt.scatter(x[mask], y[mask])
    plt.title(title)
    plt.xlabel(xlabel)
    plt.ylabel(ylabel)

    if mask.sum() >= 2:
        r = x[mask].corr(y[mask])
        plt.gcf().text(0.01, 0.01, f"Pearson r = {r:.3f}", fontsize=9)

    return save_fig(out_dir, prefix, name)


def plot_hist(out_dir: Path, prefix: str, df: pd.DataFrame, col: str, title: str, xlabel: str, name: str, bins: int = 10):
    if not safe_col(df, col):
        return None
    s = pd.to_numeric(df[col], errors="coerce").dropna()
    if s.empty:
        return None

    plt.figure()
    plt.hist(s, bins=bins)
    plt.title(title)
    plt.xlabel(xlabel)
    plt.ylabel("Count")
    plt.gcf().text(0.01, 0.01, summary_stats_text(s), fontsize=9)
    return save_fig(out_dir, prefix, name)


# ---------------- per-target run ----------------
def make_plots_for_target(proj_root: Path, scenario: str, ap: str, band: str, distance: str) -> int:
    base = proj_root / "results" / scenario / ap / band / distance
    in_dir = base / "excels"
    out_dir = base / "plots"

    csv_compact = in_dir / "summary_runs.csv"
    csv_master = in_dir / "summary_runs_master.csv"

    df_c = read_csv_optional(csv_compact)
    df_m = read_csv_optional(csv_master)

    if df_c is None and df_m is None:
        print(f"== PLOTS: SKIP  {scenario}/{ap}/{band}/{distance}  (no CSVs)")
        return 0

    # Prefer master for extras, but keep compact as baseline
    if df_c is None and df_m is not None:
        df_c = df_m.copy()

    ensure_dir(out_dir)
    prefix = f"{scenario}_{ap}_{band}_{distance}"

    # Numeric conversion (compact)
    df_c = to_num(df_c, [
        "tcp_dl_mbps_sum_sender", "tcp_ul_mbps_sum_sender", "underload_ul_mbps_sum_sender",
        "ping_base_loss_pct", "ping_base_rtt_avg_ms", "ping_base_rtt_mdev_ms",
        "ping_load_loss_pct", "ping_load_rtt_avg_ms", "ping_load_rtt_mdev_ms",
        "signal_dbm_before", "signal_dbm_after", "rx_mbps_before", "tx_mbps_before",
        "rx_mbps_after", "tx_mbps_after",
    ])
    df_c = sort_runs(df_c)

    # Numeric conversion (master)
    if df_m is not None:
        df_m = to_num(df_m, [
            "dl_retrans_sender", "ul_retrans_sender", "under_retrans_sender",
            "dl_mbps_sender", "ul_mbps_sender", "under_mbps_sender",
            "ping_base_rtt_min_ms", "ping_base_rtt_max_ms",
            "ping_load_rtt_min_ms", "ping_load_rtt_max_ms",
            "sta_before_tx_retries", "sta_after_tx_retries",
            "sta_before_tx_failed", "sta_after_tx_failed",
        ])
        df_m = sort_runs(df_m)

    # Plan: same plot set everywhere; each plot can SKIP if missing columns/data.
    results: List[Tuple[str, str, str]] = []  # (name, status, reason)

    def add(res, name: str, reason_if_skip: str = "missing column or empty data"):
        if res is None:
            results.append((name, "SKIP", reason_if_skip))
        else:
            results.append((name, "OK", ""))

    # ----------------- Throughput -----------------
    add(plot_box(out_dir, prefix, df_c, "tcp_dl_mbps_sum_sender",
                 "TCP Downlink Throughput (DL) - Distribution across runs",
                 "Throughput (Mbit/s)", "01_tcp_dl_box"),
        "01_tcp_dl_box")

    add(plot_box(out_dir, prefix, df_c, "tcp_ul_mbps_sum_sender",
                 "TCP Uplink Throughput (UL) - Distribution across runs",
                 "Throughput (Mbit/s)", "02_tcp_ul_box"),
        "02_tcp_ul_box")

    add(plot_box(out_dir, prefix, df_c, "underload_ul_mbps_sum_sender",
                 "Uplink Throughput Under Load - Distribution across runs",
                 "Throughput (Mbit/s)", "03_underload_ul_box"),
        "03_underload_ul_box")

    add(plot_series(out_dir, prefix, df_c,
                    ["tcp_dl_mbps_sum_sender", "tcp_ul_mbps_sum_sender", "underload_ul_mbps_sum_sender"],
                    "Throughput per run (DL / UL / Under-load UL)",
                    "Throughput (Mbit/s)", "04_throughput_per_run"),
        "04_throughput_per_run")

    # ----------------- Latency / Jitter / Loss -----------------
    add(plot_box(out_dir, prefix, df_c, "ping_base_rtt_avg_ms",
                 "Ping Baseline RTT (Avg) - Distribution across runs",
                 "RTT avg (ms)", "05_ping_base_rtt_avg_box"),
        "05_ping_base_rtt_avg_box")

    add(plot_box(out_dir, prefix, df_c, "ping_load_rtt_avg_ms",
                 "Ping Under-load RTT (Avg to AP) - Distribution across runs",
                 "RTT avg (ms)", "06_ping_load_rtt_avg_box"),
        "06_ping_load_rtt_avg_box")

    add(plot_box(out_dir, prefix, df_c, "ping_load_rtt_mdev_ms",
                 "Ping Under-load Jitter (mdev to AP) - Distribution across runs",
                 "RTT mdev (ms)", "07_ping_load_jitter_mdev_box"),
        "07_ping_load_jitter_mdev_box")

    add(plot_series(out_dir, prefix, df_c,
                    ["ping_base_rtt_avg_ms", "ping_load_rtt_avg_ms"],
                    "RTT avg per run (Baseline vs Under-load to AP)",
                    "RTT avg (ms)", "08_rtt_avg_per_run"),
        "08_rtt_avg_per_run")

    add(plot_series(out_dir, prefix, df_c,
                    ["ping_base_rtt_mdev_ms", "ping_load_rtt_mdev_ms"],
                    "RTT mdev per run (Baseline vs Under-load to AP)",
                    "RTT mdev (ms)", "09_rtt_mdev_per_run"),
        "09_rtt_mdev_per_run")

    add(plot_box(out_dir, prefix, df_c, "ping_load_loss_pct",
                 "Ping Under-load Packet Loss (to AP) - Distribution across runs",
                 "Packet loss (%)", "10_ping_load_loss_box"),
        "10_ping_load_loss_box")

    add(plot_hist(out_dir, prefix, df_c, "ping_load_rtt_avg_ms",
                  "Ping Under-load RTT (Avg to AP) - Histogram",
                  "RTT avg (ms)", "11_ping_load_rtt_avg_hist", bins=10),
        "11_ping_load_rtt_avg_hist")

    # ----------------- Link quality (RSSI / PHY) -----------------
    add(plot_box(out_dir, prefix, df_c, "signal_dbm_before",
                 "RSSI (signal dBm) BEFORE tests - Distribution across runs",
                 "Signal (dBm)", "12_rssi_before_box"),
        "12_rssi_before_box")

    add(plot_box(out_dir, prefix, df_c, "signal_dbm_after",
                 "RSSI (signal dBm) AFTER tests - Distribution across runs",
                 "Signal (dBm)", "13_rssi_after_box"),
        "13_rssi_after_box")

    add(plot_series(out_dir, prefix, df_c,
                    ["signal_dbm_before", "signal_dbm_after"],
                    "RSSI per run (Before vs After)",
                    "Signal (dBm)", "14_rssi_per_run"),
        "14_rssi_per_run")

    add(plot_scatter(out_dir, prefix, df_c, "rx_mbps_before", "tcp_dl_mbps_sum_sender",
                     "DL Throughput vs RX PHY Rate (Before)",
                     "RX bitrate before (Mbit/s)", "DL throughput (Mbit/s)",
                     "15_scatter_dl_vs_rxphy"),
        "15_scatter_dl_vs_rxphy")

    add(plot_scatter(out_dir, prefix, df_c, "tx_mbps_before", "tcp_ul_mbps_sum_sender",
                     "UL Throughput vs TX PHY Rate (Before)",
                     "TX bitrate before (Mbit/s)", "UL throughput (Mbit/s)",
                     "16_scatter_ul_vs_txphy"),
        "16_scatter_ul_vs_txphy")

    # ----------------- Master-only extras -----------------
    if df_m is not None:
        if safe_col(df_m, "ul_retrans_sender") and safe_col(df_m, "ul_mbps_sender"):
            add(plot_scatter(out_dir, prefix, df_m, "ul_retrans_sender", "ul_mbps_sender",
                             "UL Throughput vs Retransmits (iperf3 JSON)",
                             "UL retransmits (count)", "UL throughput (Mbit/s)",
                             "17_ul_throughput_vs_retrans"),
                "17_ul_throughput_vs_retrans")
        else:
            add(None, "17_ul_throughput_vs_retrans", "missing columns (ul_retrans_sender or ul_mbps_sender)")

        if safe_col(df_m, "under_retrans_sender") and safe_col(df_m, "under_mbps_sender"):
            add(plot_scatter(out_dir, prefix, df_m, "under_retrans_sender", "under_mbps_sender",
                             "Under-load Throughput vs Retransmits (iperf3 JSON)",
                             "Under-load retransmits (count)", "Under-load throughput (Mbit/s)",
                             "18_under_throughput_vs_retrans"),
                "18_under_throughput_vs_retrans")
        else:
            add(None, "18_under_throughput_vs_retrans", "missing columns (under_retrans_sender or under_mbps_sender)")

        if safe_col(df_m, "sta_before_tx_retries") and safe_col(df_m, "sta_after_tx_retries"):
            add(plot_series(out_dir, prefix, df_m,
                            ["sta_before_tx_retries", "sta_after_tx_retries"],
                            "Wi-Fi TX Retries (station dump) per run",
                            "TX retries (count)", "19_station_tx_retries_per_run"),
                "19_station_tx_retries_per_run")
        else:
            add(None, "19_station_tx_retries_per_run", "missing columns (sta_before_tx_retries or sta_after_tx_retries)")

        if safe_col(df_m, "sta_before_tx_failed") and safe_col(df_m, "sta_after_tx_failed"):
            add(plot_series(out_dir, prefix, df_m,
                            ["sta_before_tx_failed", "sta_after_tx_failed"],
                            "Wi-Fi TX Failed (station dump) per run",
                            "TX failed (count)", "20_station_tx_failed_per_run"),
                "20_station_tx_failed_per_run")
        else:
            add(None, "20_station_tx_failed_per_run", "missing columns (sta_before_tx_failed or sta_after_tx_failed)")

    # ----------------- CLI report (clean) -----------------
    total = len(results)
    ok_n = sum(1 for _, st, _ in results if st == "OK")

    print(f"== PLOTS: {scenario}/{ap}/{band}/{distance} ==")
    print(f"Input : {in_dir}")
    print(f"Output: {out_dir}")
    print(f"CSV   : {'summary_runs.csv' if csv_compact.exists() else ''} {'summary_runs_master.csv' if csv_master.exists() else ''}".strip())

    for i, (name, st, reason) in enumerate(results, start=1):
        if st == "OK":
            print(f"{fmt_idx(i, total)} OK   {name}")
        else:
            print(f"{fmt_idx(i, total)} SKIP {name} ({short_reason(reason)})")

    print(f"Done: OK={ok_n}, SKIP={total - ok_n}, TOTAL={total}")
    print()
    return 0


# ---------------- CLI / main ----------------
def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(add_help=True)
    p.add_argument("--scenario", default="single-ap", help="single-ap | multi-ap")
    p.add_argument("--ap", required=True, help="AP name folder (e.g., u7-pro, raspberry-pi, cisco-c9115, ...)")
    p.add_argument("--band", default="2p4g", help="2p4g | 5g | 6g | all")
    p.add_argument("--distance", default="near", help="near | mid | far | all")
    p.add_argument("--proj-root", default=None, help="Project root path (optional). If omitted, auto-detected.")
    return p.parse_args()


def main() -> int:
    args = parse_args()

    # project root
    if args.proj_root:
        proj_root = Path(args.proj_root).expanduser().resolve()
    else:
        # auto-detect from script location
        proj_root = find_project_root(Path(__file__).resolve().parent)
        if proj_root is None:
            die("Could not auto-detect project root. Use --proj-root ~/projet-ter")

    # expand loops
    distances = ["near", "mid", "far"] if args.distance == "all" else [args.distance]
    bands = ["2p4g", "5g", "6g"] if args.band == "all" else [args.band]

    rc = 0
    for d in bands:
        for b in distances:
            rc |= make_plots_for_target(proj_root, args.scenario, args.ap, d, b)
    return rc


if __name__ == "__main__":
    raise SystemExit(main())
