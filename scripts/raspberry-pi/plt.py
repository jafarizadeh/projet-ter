#!/usr/bin/env python3
"""
plt.py — Extract metrics from your `runs/` folders and generate thesis-ready plots/tables.

Run (no arguments needed):
  python3 plt.py

What it does:
- Scans the CURRENT DIRECTORY for run folders (e.g., RPI_AP_24_24G_mid_r01_...).
- Writes all outputs into ./plot/ (created if missing).
- Produces:
  - metrics_per_run.csv
  - audit_missing_files.csv
  - selected_runs_per_metric.csv
  - summary_stats_by_position.csv
  - 6 main Chapter-4 figures (as before)
  - + 2 Appendix figures:
      (A) fig_audit_valid_runs_by_metric.*   (data completeness / redo transparency)
      (B) fig_violin_tcp_throughput.*       (distribution shape beyond boxplots)

Dependencies:
  pip install numpy pandas matplotlib
"""

import argparse
import os
import re
from pathlib import Path

import numpy as np
import pandas as pd
import matplotlib.pyplot as plt


EXPECTED_FILES = [
    "00_meta.txt",
    "01_versions.txt",
    "02_iw_reg_get.txt",
    "03_link_before.txt",
    "04_station_before.txt",
    "05_ping_baseline.txt",
    "06_iperf3_tcp_DL.txt",
    "06_iperf3_tcp_DL_err.txt",
    "07_iperf3_tcp_UL.txt",
    "07_iperf3_tcp_UL_err.txt",
    "08_iperf3_under_load.txt",
    "08_iperf3_under_load_err.txt",
    "09_ping_under_load_to_AP.txt",
    "10_link_after.txt",
    "11_station_after.txt",
]


def read_text(p: str) -> str | None:
    try:
        return Path(p).read_text(errors="replace")
    except FileNotFoundError:
        return None


def file_size(p: str) -> int | None:
    try:
        return os.path.getsize(p)
    except FileNotFoundError:
        return None


def parse_run_name(name: str):
    """Return (pos, is_redo, ts) from run folder name."""
    parts = name.split("_")
    pos = None
    for p in parts:
        if p in ("near", "mid", "far"):
            pos = p
    is_redo = "redo" in parts
    ts = None
    m = re.search(r"(\d{8}T\d{6}Z)$", name)
    if m:
        ts = m.group(1)
    return pos, is_redo, ts


def parse_iperf_mbps(txt: str | None) -> float | None:
    """Extract throughput (Mbits/sec) from iperf3 output; prefers [SUM] receiver line."""
    if not txt:
        return None
    lines = [l.strip() for l in txt.splitlines() if "[SUM]" in l and "receiver" in l]
    if lines:
        m = re.search(r"(\d+(?:\.\d+)?)\s*Mbits/sec", lines[-1])
        return float(m.group(1)) if m else None
    lines = [l.strip() for l in txt.splitlines() if "receiver" in l and "Mbits/sec" in l]
    if not lines:
        return None
    m = re.search(r"(\d+(?:\.\d+)?)\s*Mbits/sec", lines[-1])
    return float(m.group(1)) if m else None


def parse_ping_times_ms(txt: str | None) -> list[float]:
    """Extract RTT samples (ms) from ping output lines containing time=... ms"""
    if not txt:
        return []
    out: list[float] = []
    for l in txt.splitlines():
        m = re.search(r"time[=<]([0-9.]+)\s*ms", l)
        if m:
            out.append(float(m.group(1)))
    return out


def parse_ping_seq_and_time_ms(txt: str | None):
    """Extract (icmp_seq list, rtt list) from ping output for time-series plots."""
    if not txt:
        return [], []
    seq: list[int] = []
    tm: list[float] = []
    for l in txt.splitlines():
        m = re.search(r"icmp_seq=(\d+).*?time[=<]([0-9.]+)\s*ms", l)
        if m:
            seq.append(int(m.group(1)))
            tm.append(float(m.group(2)))
    return seq, tm


def parse_iw_link(txt: str | None) -> dict:
    """Parse key fields from `iw dev IFACE link` dump."""
    d: dict = {}
    if not txt:
        return d
    m = re.search(r"freq:\s*(\d+)", txt)
    if m:
        d["freq_mhz"] = int(m.group(1))
    m = re.search(r"signal:\s*(-?\d+)\s*dBm", txt)
    if m:
        d["signal_dbm"] = int(m.group(1))
    m = re.search(r"tx bitrate:\s*([0-9.]+)\s*MBit/s", txt)
    if m:
        d["tx_bitrate_mbps"] = float(m.group(1))
    m = re.search(r"rx bitrate:\s*([0-9.]+)\s*MBit/s", txt)
    if m:
        d["rx_bitrate_mbps"] = float(m.group(1))
    return d


def parse_station_dump(txt: str | None) -> dict:
    """Parse a few counters from `iw dev IFACE station dump`."""
    d: dict = {}
    if not txt:
        return d
    m = re.search(r"tx retries:\s*(\d+)", txt)
    if m:
        d["tx_retries"] = int(m.group(1))
    m = re.search(r"tx failed:\s*(\d+)", txt)
    if m:
        d["tx_failed"] = int(m.group(1))
    m = re.search(r"signal avg:\s*(-?\d+)", txt)
    if m:
        d["signal_avg_dbm"] = float(m.group(1))
    return d


def pct(vals: list[float], p: float) -> float | None:
    if len(vals) == 0:
        return None
    return float(np.percentile(np.array(vals), p))


def ecdf(vals: list[float]):
    x = np.sort(np.array(vals))
    y = (np.arange(1, len(x) + 1) / len(x)) if len(x) else np.array([])
    return x, y


def boot_ci_mean(x: list[float], n_boot=2000, alpha=0.05, seed=0):
    """Bootstrap CI for mean; returns (mean, lo, hi)."""
    x = np.array(x, dtype=float)
    if len(x) == 0:
        return None, None, None
    rng = np.random.default_rng(seed)
    means = []
    for _ in range(n_boot):
        samp = rng.choice(x, size=len(x), replace=True)
        means.append(float(np.mean(samp)))
    lo = float(np.quantile(means, alpha / 2))
    hi = float(np.quantile(means, 1 - alpha / 2))
    return float(np.mean(x)), lo, hi


def build_tables(runs_dir: str):
    rows = []
    audit = []

    run_dirs = sorted([d for d in os.listdir(runs_dir) if os.path.isdir(os.path.join(runs_dir, d))])

    for name in run_dirs:
        rp = os.path.join(runs_dir, name)
        pos, is_redo, ts = parse_run_name(name)

        files = set([f for f in os.listdir(rp) if os.path.isfile(os.path.join(rp, f))])
        missing = [f for f in EXPECTED_FILES if f not in files]
        extra = [f for f in files if f not in EXPECTED_FILES]

        ul_sz = file_size(os.path.join(rp, "07_iperf3_tcp_UL.txt"))
        dl_sz = file_size(os.path.join(rp, "06_iperf3_tcp_DL.txt"))

        audit.append(
            {
                "run": name,
                "pos": pos,
                "is_redo": is_redo,
                "ts": ts,
                "n_files": len(files),
                "missing": ";".join(missing),
                "extra": ";".join(extra),
                "ul_empty": (ul_sz == 0 if ul_sz is not None else None),
                "dl_empty": (dl_sz == 0 if dl_sz is not None else None),
                "ul_size": ul_sz,
                "dl_size": dl_sz,
            }
        )

        dl = parse_iperf_mbps(read_text(os.path.join(rp, "06_iperf3_tcp_DL.txt")))
        ul = parse_iperf_mbps(read_text(os.path.join(rp, "07_iperf3_tcp_UL.txt")))

        pb = parse_ping_times_ms(read_text(os.path.join(rp, "05_ping_baseline.txt")))
        pl = parse_ping_times_ms(read_text(os.path.join(rp, "09_ping_under_load_to_AP.txt")))

        link = parse_iw_link(read_text(os.path.join(rp, "03_link_before.txt")))
        sta = parse_station_dump(read_text(os.path.join(rp, "04_station_before.txt")))

        rows.append(
            {
                "run": name,
                "pos": pos,
                "is_redo": is_redo,
                "ts": ts,
                "tcp_dl_mbps": dl,
                "tcp_ul_mbps": ul,
                "ping_base_n": len(pb),
                "ping_load_n": len(pl),
                "ping_base_p50": pct(pb, 50),
                "ping_base_p95": pct(pb, 95),
                "ping_base_p99": pct(pb, 99),
                "ping_load_p50": pct(pl, 50),
                "ping_load_p95": pct(pl, 95),
                "ping_load_p99": pct(pl, 99),
                "freq_mhz": link.get("freq_mhz"),
                "signal_dbm": link.get("signal_dbm"),
                "tx_bitrate_mbps": link.get("tx_bitrate_mbps"),
                "rx_bitrate_mbps": link.get("rx_bitrate_mbps"),
                "tx_retries": sta.get("tx_retries"),
                "tx_failed": sta.get("tx_failed"),
                "signal_avg_dbm": sta.get("signal_avg_dbm"),
            }
        )

    df = pd.DataFrame(rows)
    aud = pd.DataFrame(audit)

    # Stable sort key even if ts is missing
    df["ts_sort"] = df["ts"].fillna(df["run"])
    aud["ts_sort"] = aud["ts"].fillna(aud["run"])

    df = df.sort_values(["pos", "is_redo", "ts_sort", "run"]).drop(columns=["ts_sort"])
    aud = aud.sort_values(["pos", "is_redo", "ts_sort", "run"]).drop(columns=["ts_sort"])
    return df, aud


def select_runs_per_metric(df: pd.DataFrame, pos: str, metric: str, target_n: int):
    """
    Per-metric selection policy:
      - take valid non-redo runs first (time order)
      - if less than target_n, add valid redo runs (time order)
    """
    base = df[(df.pos == pos) & (~df.is_redo)].copy()
    redo = df[(df.pos == pos) & (df.is_redo)].copy()

    base["ts_sort"] = base["ts"].fillna(base["run"])
    redo["ts_sort"] = redo["ts"].fillna(redo["run"])

    base = base.sort_values("ts_sort")
    redo = redo.sort_values("ts_sort")

    sel = list(base[base[metric].notna()]["run"])
    added = []
    if len(sel) < target_n:
        need = target_n - len(sel)
        extra = list(redo[redo[metric].notna()]["run"])[:need]
        sel += extra
        added = extra
    return sel[:target_n], added


def agg_ping(runs_dir: str, runs: list[str], filename: str) -> list[float]:
    samp: list[float] = []
    for r in runs:
        txt = read_text(os.path.join(runs_dir, r, filename))
        samp += parse_ping_times_ms(txt)
    return samp


def save_fig(out_dir: str, base_name: str, formats: list[str]):
    for fmt in formats:
        fp = os.path.join(out_dir, f"{base_name}.{fmt}")
        if fmt.lower() == "png":
            plt.savefig(fp, dpi=250, bbox_inches="tight")
        else:
            plt.savefig(fp, bbox_inches="tight")


# ------------------ APPENDIX FIGURE A: completeness / validity ------------------
def plot_audit_validity(df: pd.DataFrame, out_dir: str, formats: list[str]):
    # Define validity conditions per metric
    metric_defs = [
        ("TCP-DL", "tcp_dl_mbps", lambda d: d["tcp_dl_mbps"].notna()),
        ("TCP-UL", "tcp_ul_mbps", lambda d: d["tcp_ul_mbps"].notna()),
        ("RTT-baseline", "ping_base_n", lambda d: d["ping_base_n"].fillna(0) > 0),
        ("RTT-underload", "ping_load_n", lambda d: d["ping_load_n"].fillna(0) > 0),
    ]

    xs = []
    valid_nonredo = []
    valid_redo = []
    invalid = []

    for pos in ["near", "mid"]:
        sub_all = df[df["pos"] == pos]
        total = len(sub_all)

        for pretty, col, ok_fn in metric_defs:
            sub_ok = sub_all[ok_fn(sub_all)]
            v_nonredo = int(len(sub_ok[sub_ok["is_redo"] == False]))
            v_redo = int(len(sub_ok[sub_ok["is_redo"] == True]))
            inv = int(total - (v_nonredo + v_redo))

            xs.append(f"{pos}-{pretty}")
            valid_nonredo.append(v_nonredo)
            valid_redo.append(v_redo)
            invalid.append(inv)

    x = np.arange(len(xs))
    plt.figure(figsize=(11, 4.2))
    b1 = plt.bar(x, valid_nonredo, label="valid (non-redo)")
    b2 = plt.bar(x, valid_redo, bottom=valid_nonredo, label="valid (redo)")
    bottom2 = (np.array(valid_nonredo) + np.array(valid_redo)).tolist()
    b3 = plt.bar(x, invalid, bottom=bottom2, label="invalid / missing")

    plt.xticks(x, xs, rotation=25, ha="right")
    plt.ylabel("Run count")
    plt.title("Audit: valid runs by metric and position (redo usage visible)")
    plt.legend()
    plt.tight_layout()
    save_fig(out_dir, "fig_audit_valid_runs_by_metric", formats)
    plt.close()


# ------------------ APPENDIX FIGURE B: violin plot for throughput distribution ------------------
def plot_violin_throughput(df: pd.DataFrame, runs_dir: str, target_n: int, out_dir: str, formats: list[str]):
    plt.figure(figsize=(9, 4.5))

    data = []
    labels = []

    # Use the same selected runs policy as Chapter-4 figures (n=target_n per metric)
    for pos in ["near", "mid"]:
        dl_runs, _ = select_runs_per_metric(df, pos, "tcp_dl_mbps", target_n)
        ul_runs, _ = select_runs_per_metric(df, pos, "tcp_ul_mbps", target_n)

        dl_vals = [df[df.run == r].tcp_dl_mbps.values[0] for r in dl_runs if pd.notna(df[df.run == r].tcp_dl_mbps.values[0])]
        ul_vals = [df[df.run == r].tcp_ul_mbps.values[0] for r in ul_runs if pd.notna(df[df.run == r].tcp_ul_mbps.values[0])]

        data.append(dl_vals)
        labels.append(f"{pos}-DL")
        data.append(ul_vals)
        labels.append(f"{pos}-UL")

    parts = plt.violinplot(data, showmeans=True, showmedians=True, showextrema=True)

    plt.xticks(np.arange(1, len(labels) + 1), labels, rotation=20)
    plt.ylabel("Throughput (Mbit/s)")
    plt.title(f"TCP throughput distributions (violin), selected runs (n={target_n} per metric)")
    plt.tight_layout()
    save_fig(out_dir, "fig_violin_tcp_throughput", formats)
    plt.close()


def main():
    # Keep argparse but make it OPTIONAL so `python3 plt.py` works.
    ap = argparse.ArgumentParser(add_help=False)
    ap.add_argument("--runs_dir", default=".", help="Path to runs/ directory (default: current dir)")
    ap.add_argument("--out_dir", default="plot", help="Where to write plots and tables (default: ./plot)")
    ap.add_argument("--target_n", type=int, default=10, help="Target number of valid runs per metric (default: 10)")
    ap.add_argument("--formats", default="png,pdf", help="Comma-separated formats (default: png,pdf)")
    ap.add_argument("--ping_interval_s", type=float, default=0.05, help="Ping interval used in under-load probe (seconds)")
    ap.add_argument("-h", "--help", action="help", help="Show this help message and exit")
    args = ap.parse_args()

    runs_dir = os.path.abspath(args.runs_dir)
    out_dir = os.path.abspath(args.out_dir)
    os.makedirs(out_dir, exist_ok=True)
    formats = [f.strip() for f in args.formats.split(",") if f.strip()]

    df, aud = build_tables(runs_dir)

    # Save base tables
    df.to_csv(os.path.join(out_dir, "metrics_per_run.csv"), index=False)
    aud.to_csv(os.path.join(out_dir, "audit_missing_files.csv"), index=False)

    # Selection listing (useful for thesis appendix / auditability)
    selection_rows = []
    tracked_metrics = [
        "tcp_dl_mbps",
        "tcp_ul_mbps",
        "ping_base_p50",
        "ping_load_p50",
        "ping_load_p99",
        "signal_dbm",
    ]
    for pos in ["near", "mid"]:
        for metric in tracked_metrics:
            sel, _ = select_runs_per_metric(df, pos, metric, args.target_n)
            for rank, r in enumerate(sel, start=1):
                is_redo = bool(df[df.run == r].is_redo.values[0])
                selection_rows.append({"pos": pos, "metric": metric, "rank": rank, "run": r, "is_redo": is_redo})
    pd.DataFrame(selection_rows).to_csv(os.path.join(out_dir, "selected_runs_per_metric.csv"), index=False)

    # Summary stats by position (throughput mean+CI, latency percentiles)
    summary = []
    for pos in ["near", "mid"]:
        dl_runs, _ = select_runs_per_metric(df, pos, "tcp_dl_mbps", args.target_n)
        ul_runs, _ = select_runs_per_metric(df, pos, "tcp_ul_mbps", args.target_n)

        base_runs, _ = select_runs_per_metric(df, pos, "ping_base_p50", args.target_n)
        load_runs, _ = select_runs_per_metric(df, pos, "ping_load_p50", args.target_n)

        dl_vals = [df[df.run == r].tcp_dl_mbps.values[0] for r in dl_runs]
        ul_vals = [df[df.run == r].tcp_ul_mbps.values[0] for r in ul_runs]

        base_p50 = [df[df.run == r].ping_base_p50.values[0] for r in base_runs]
        base_p95 = [df[df.run == r].ping_base_p95.values[0] for r in base_runs]
        base_p99 = [df[df.run == r].ping_base_p99.values[0] for r in base_runs]

        load_p50 = [df[df.run == r].ping_load_p50.values[0] for r in load_runs]
        load_p95 = [df[df.run == r].ping_load_p95.values[0] for r in load_runs]
        load_p99 = [df[df.run == r].ping_load_p99.values[0] for r in load_runs]

        dl_mean, dl_lo, dl_hi = boot_ci_mean(dl_vals, seed=1)
        ul_mean, ul_lo, ul_hi = boot_ci_mean(ul_vals, seed=2)

        summary.append(
            {
                "pos": pos,
                "n_tcp_dl": len(dl_vals),
                "tcp_dl_mean_mbps": dl_mean,
                "tcp_dl_ci95_lo": dl_lo,
                "tcp_dl_ci95_hi": dl_hi,
                "tcp_dl_median_mbps": float(np.median(dl_vals)),
                "n_tcp_ul": len(ul_vals),
                "tcp_ul_mean_mbps": ul_mean,
                "tcp_ul_ci95_lo": ul_lo,
                "tcp_ul_ci95_hi": ul_hi,
                "tcp_ul_median_mbps": float(np.median(ul_vals)),
                "baseline_rtt_p50_median_ms": float(np.median(base_p50)),
                "baseline_rtt_p95_median_ms": float(np.median(base_p95)),
                "baseline_rtt_p99_median_ms": float(np.median(base_p99)),
                "underload_rtt_p50_median_ms": float(np.median(load_p50)),
                "underload_rtt_p95_median_ms": float(np.median(load_p95)),
                "underload_rtt_p99_median_ms": float(np.median(load_p99)),
            }
        )
    pd.DataFrame(summary).to_csv(os.path.join(out_dir, "summary_stats_by_position.csv"), index=False)

    # ------------------ FIGURE 1: TCP throughput boxplots ------------------
    plt.figure(figsize=(8, 4))
    data, labels = [], []
    for pos in ["near", "mid"]:
        dl_runs, _ = select_runs_per_metric(df, pos, "tcp_dl_mbps", args.target_n)
        data.append([df[df.run == r].tcp_dl_mbps.values[0] for r in dl_runs])
        labels.append(f"{pos}-DL")

        ul_runs, _ = select_runs_per_metric(df, pos, "tcp_ul_mbps", args.target_n)
        data.append([df[df.run == r].tcp_ul_mbps.values[0] for r in ul_runs])
        labels.append(f"{pos}-UL")

    plt.boxplot(data, labels=labels, showmeans=True)
    plt.ylabel("Throughput (Mbit/s)")
    plt.title(f"TCP throughput (n={args.target_n} per metric using redo if needed)")
    plt.xticks(rotation=20)
    plt.tight_layout()
    save_fig(out_dir, "fig_tcp_box_dl_ul", formats)
    plt.close()

    # ------------------ FIGURE 2: ECDF baseline RTT ------------------
    plt.figure(figsize=(6, 4))
    for pos in ["near", "mid"]:
        runs, _ = select_runs_per_metric(df, pos, "ping_base_p50", args.target_n)
        samp = agg_ping(runs_dir, runs, "05_ping_baseline.txt")
        x, y = ecdf(samp)
        plt.plot(x, y, label=pos)
    plt.xlabel("RTT (ms)")
    plt.ylabel("ECDF")
    plt.title("Baseline RTT ECDF (ping to server, aggregated)")
    plt.legend()
    plt.tight_layout()
    save_fig(out_dir, "fig_ecdf_rtt_baseline", formats)
    plt.close()

    # ------------------ FIGURE 3: ECDF under-load RTT ------------------
    plt.figure(figsize=(6, 4))
    for pos in ["near", "mid"]:
        runs, _ = select_runs_per_metric(df, pos, "ping_load_p50", args.target_n)
        samp = agg_ping(runs_dir, runs, "09_ping_under_load_to_AP.txt")
        x, y = ecdf(samp)
        plt.plot(x, y, label=pos)
    plt.xlabel("RTT (ms)")
    plt.ylabel("ECDF")
    plt.title("Under-load RTT ECDF (ping to AP gateway, aggregated)")
    plt.legend()
    plt.tight_layout()
    save_fig(out_dir, "fig_ecdf_rtt_underload", formats)
    plt.close()

    # ------------------ FIGURE 4: p99 baseline vs under-load boxplot ------------------
    plt.figure(figsize=(8, 4))
    data, labels = [], []
    for pos in ["near", "mid"]:
        runs, _ = select_runs_per_metric(df, pos, "ping_base_p99", args.target_n)
        data.append([df[df.run == r].ping_base_p99.values[0] for r in runs])
        labels.append(f"{pos}-baseline-p99")

        runs, _ = select_runs_per_metric(df, pos, "ping_load_p99", args.target_n)
        data.append([df[df.run == r].ping_load_p99.values[0] for r in runs])
        labels.append(f"{pos}-underload-p99")

    plt.boxplot(data, labels=labels, showmeans=True)
    plt.ylabel("RTT (ms)")
    plt.title("Tail latency (p99) per run: baseline vs under load")
    plt.xticks(rotation=20)
    plt.tight_layout()
    save_fig(out_dir, "fig_p99_box_baseline_vs_underload", formats)
    plt.close()

    # ------------------ FIGURE 5: RSSI vs throughput scatter ------------------
    plt.figure(figsize=(6, 4))
    for pos in ["near", "mid"]:
        dl_runs, _ = select_runs_per_metric(df, pos, "tcp_dl_mbps", args.target_n)
        xs = [df[df.run == r].signal_dbm.values[0] for r in dl_runs]
        ys = [df[df.run == r].tcp_dl_mbps.values[0] for r in dl_runs]
        plt.scatter(xs, ys, label=f"{pos}-DL")

        ul_runs, _ = select_runs_per_metric(df, pos, "tcp_ul_mbps", args.target_n)
        xs = [df[df.run == r].signal_dbm.values[0] for r in ul_runs]
        ys = [df[df.run == r].tcp_ul_mbps.values[0] for r in ul_runs]
        plt.scatter(xs, ys, label=f"{pos}-UL", marker="x")

    plt.xlabel("RSSI (dBm)")
    plt.ylabel("Throughput (Mbit/s)")
    plt.title("RSSI vs TCP throughput (selected runs)")
    plt.legend()
    plt.tight_layout()
    save_fig(out_dir, "fig_scatter_rssi_vs_tcp", formats)
    plt.close()

    # ------------------ FIGURE 6: Worst under-load RTT time-series ------------------
    plt.figure(figsize=(7, 4))
    for pos in ["near", "mid"]:
        runs, _ = select_runs_per_metric(df, pos, "ping_load_p99", args.target_n)
        sub = df[df.run.isin(runs)].dropna(subset=["ping_load_p99"]).sort_values("ping_load_p99", ascending=False)
        if len(sub) == 0:
            continue
        worst = sub.iloc[0].run
        txt = read_text(os.path.join(runs_dir, worst, "09_ping_under_load_to_AP.txt"))
        seq, tms = parse_ping_seq_and_time_ms(txt)
        if not seq:
            continue
        tsec = [(s - seq[0]) * args.ping_interval_s for s in seq]
        plt.plot(tsec, tms, label=f"{pos} worst: {worst[-16:]}")

    plt.xlabel("Time (s, approx.)")
    plt.ylabel("RTT (ms)")
    plt.title("Under-load RTT time series (worst run by p99)")
    plt.legend(fontsize=7)
    plt.tight_layout()
    save_fig(out_dir, "fig_timeseries_worst_underload", formats)
    plt.close()

    # ================== APPENDIX FIGURES (2) ==================
    plot_audit_validity(df, out_dir, formats)
    plot_violin_throughput(df, runs_dir, args.target_n, out_dir, formats)

    print(f"[OK] Wrote tables + plots to: {out_dir}")


if __name__ == "__main__":
    main()
