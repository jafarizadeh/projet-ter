#!/usr/bin/env python3
# -*- coding: utf-8 -*-

import math
from pathlib import Path

import numpy as np
import pandas as pd
import matplotlib.pyplot as plt

BANDS_3 = ["2.4", "5", "6"]
DISTS_3 = ["near", "mid", "far"]


# -----------------------------
# Paths (auto-detect)
# -----------------------------
def project_root_from_this_file() -> Path:
    return Path(__file__).resolve().parents[1]


def ensure_dir(p: Path):
    p.mkdir(parents=True, exist_ok=True)


def savefig(out_path: Path, dpi=160):
    plt.tight_layout()
    plt.savefig(out_path, dpi=dpi)
    plt.close()


def read_csv_safe(path: Path) -> pd.DataFrame:
    if not path.exists():
        raise FileNotFoundError(f"Missing file: {path}")
    return pd.read_csv(path)


def coerce_numeric(df: pd.DataFrame, cols):
    for c in cols:
        if c in df.columns:
            df[c] = pd.to_numeric(df[c], errors="coerce")
    return df


def normalize_band_str(x) -> str:
    # Make band keys stable: "2.4", "5", "6"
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
        # fallback
        return str(x)
    except Exception:
        return str(x)


def scenario_order_key(x):
    order = {"tcp_dl": 0, "tcp_ul": 1, "udp": 2}
    return order.get(str(x), 99)


def dist_order_key(x):
    order = {"near": 0, "mid": 1, "far": 2}
    return order.get(str(x), 99)


# -----------------------------
# Aggregation
# -----------------------------
def aggregate_steady_over_seeds(steady: pd.DataFrame) -> pd.DataFrame:
    """
    Collapse repeats (seed) into mean reference:
      scenario × band_ghz × distance × offered_load_mbps  -> mean of metrics

    Returns a dataframe with one row per (scenario, band, distance, load)
    """
    df = steady.copy()

    for c in ["scenario", "band_ghz", "distance"]:
        if c not in df.columns:
            raise ValueError(f"steady_state_summary.csv missing required column: {c}")

    # normalize types
    df["band_ghz"] = df["band_ghz"].map(normalize_band_str)
    if "offered_load_mbps" not in df.columns:
        df["offered_load_mbps"] = np.nan

    df = coerce_numeric(
        df,
        [
            "offered_load_mbps",
            "throughput_mean_mbps",
            "loss_mean_pct",
            "rtt_p50_ms",
            "rtt_p95_ms",
            "rtt_p99_ms",
            "jitter_p50_ms",
            "jitter_p95_ms",
            "jitter_p99_ms",
            "probe_rtt_p50_ms_last",
            "probe_rtt_p95_ms_last",
            "probe_rtt_p99_ms_last",
        ],
    )

    group_keys = ["scenario", "band_ghz", "distance", "offered_load_mbps"]

    metric_cols = [c for c in df.columns if c not in set(group_keys + ["run_id", "seed", "t_first", "t_last", "n_rows", "n_rows_window", "distance_m"])]

    # Only keep numeric metrics for mean
    numeric_metrics = []
    for c in metric_cols:
        if pd.api.types.is_numeric_dtype(df[c]):
            numeric_metrics.append(c)

    agg = df.groupby(group_keys, dropna=False)[numeric_metrics].mean().reset_index()

    return agg


def aggregate_timeseries_over_seeds(tidy_wide: pd.DataFrame) -> pd.DataFrame:
    """
    tidy_timeseries.csv is wide; we melt it then average over seeds at each time_s.
    Output is long with columns:
      time_s, scenario, band_ghz, distance, offered_load_mbps, metric, value
    """
    df = tidy_wide.copy()

    if "time_s" not in df.columns:
        raise ValueError("tidy_timeseries.csv must contain time_s")
    for c in ["scenario", "band_ghz", "distance"]:
        if c not in df.columns:
            raise ValueError("tidy_timeseries.csv must contain scenario, band_ghz, distance")

    df["band_ghz"] = df["band_ghz"].map(normalize_band_str)
    if "offered_load_mbps" not in df.columns:
        df["offered_load_mbps"] = np.nan

    # wide -> long
    id_cols = [c for c in ["time_s", "scenario", "band_ghz", "distance", "seed", "offered_load_mbps", "run_id"] if c in df.columns]
    val_cols = [c for c in df.columns if c not in id_cols]
    long_df = df.melt(id_vars=id_cols, value_vars=val_cols, var_name="metric", value_name="value")

    long_df = coerce_numeric(long_df, ["time_s", "offered_load_mbps", "value"])

    # mean over seeds (seed dimension removed)
    group_keys = ["time_s", "scenario", "band_ghz", "distance", "offered_load_mbps", "metric"]
    out = long_df.groupby(group_keys, dropna=False)["value"].mean().reset_index()

    return out


# -----------------------------
# Plot helpers (fixed 3x3 grid)
# -----------------------------
def _pivot_grid_mean_3x3(df: pd.DataFrame, value_col: str) -> pd.DataFrame:
    pv = df.pivot_table(index="distance", columns="band_ghz", values=value_col, aggfunc="mean")
    pv = pv.reindex(DISTS_3)
    # enforce the three bands in order (missing -> NaN)
    pv = pv.reindex(columns=BANDS_3)
    return pv


def _plot_grid_bars_3x3(df: pd.DataFrame, value_col: str, out_path: Path, title: str, ylabel: str):
    pv = _pivot_grid_mean_3x3(df, value_col)

    fig = plt.figure()
    ax = plt.gca()

    distances = pv.index.tolist()
    bands = pv.columns.tolist()

    x = np.arange(len(distances))
    width = 0.8 / max(1, len(bands))

    for i, b in enumerate(bands):
        y = pv[b].values
        ax.bar(x + i * width - (len(bands) - 1) * width / 2, y, width, label=f"band {b}")

    ax.set_xticks(x)
    ax.set_xticklabels(distances)
    ax.set_title(title)
    ax.set_ylabel(ylabel)
    ax.legend(loc="best", fontsize=8)
    savefig(out_path)


def _plot_heatmap_3x3(df: pd.DataFrame, value_col: str, out_path: Path, title: str):
    pv = _pivot_grid_mean_3x3(df, value_col)

    fig = plt.figure()
    ax = plt.gca()
    im = ax.imshow(pv.values, aspect="auto")

    ax.set_title(title)
    ax.set_xlabel("Band (GHz)")
    ax.set_ylabel("Distance")
    ax.set_xticks(np.arange(len(pv.columns)))
    ax.set_xticklabels([str(x) for x in pv.columns])
    ax.set_yticks(np.arange(len(pv.index)))
    ax.set_yticklabels(pv.index.tolist())
    plt.colorbar(im, ax=ax, fraction=0.046, pad=0.04)

    # annotate cells
    for i in range(pv.shape[0]):
        for j in range(pv.shape[1]):
            v = pv.values[i, j]
            txt = "nan" if (v is None or (isinstance(v, float) and math.isnan(v))) else f"{v:.2f}"
            ax.text(j, i, txt, ha="center", va="center", fontsize=8)

    savefig(out_path)


def _plot_timeseries_3x3_mean(df_long: pd.DataFrame, metric: str, out_path: Path, title: str):
    """
    df_long is already averaged over seeds.
    We plot exactly up to 9 lines (3 bands × 3 distances) for readability.
    """
    fig = plt.figure()
    ax = plt.gca()

    # ensure stable order
    for dist in DISTS_3:
        for band in BANDS_3:
            s = df_long[(df_long["distance"] == dist) & (df_long["band_ghz"] == band)].copy()
            s = s.sort_values("time_s")
            if s.empty:
                continue
            ax.plot(s["time_s"].values, s["value"].values, label=f"{band}GHz/{dist}")

    ax.set_title(title)
    ax.set_xlabel("Time (s)")
    ax.set_ylabel(metric)
    ax.legend(loc="best", fontsize=7)
    savefig(out_path)


# -----------------------------
# Plot builders (seed-mean reference)
# -----------------------------
def plot_from_steady_seedmean(steady_seedmean: pd.DataFrame, out_dir: Path):
    df = steady_seedmean.copy()

    for scen in sorted(df["scenario"].dropna().unique(), key=scenario_order_key):
        sub = df[df["scenario"] == scen].copy()

        # Throughput
        if "throughput_mean_mbps" in sub.columns and sub["throughput_mean_mbps"].notna().any():
            if scen == "udp" and sub["offered_load_mbps"].notna().any():
                for load in sorted(sub["offered_load_mbps"].dropna().unique()):
                    s2 = sub[np.isclose(sub["offered_load_mbps"], load)].copy()
                    if s2.empty:
                        continue
                    _plot_grid_bars_3x3(
                        s2, "throughput_mean_mbps",
                        out_dir / f"sim_thr_{scen}_load{int(load)}.png",
                        title=f"{scen} throughput (steady, seed-mean) @ load={load:g} Mbps",
                        ylabel="Throughput (Mbps)"
                    )
            else:
                _plot_grid_bars_3x3(
                    sub, "throughput_mean_mbps",
                    out_dir / f"sim_thr_{scen}.png",
                    title=f"{scen} throughput (steady, seed-mean)",
                    ylabel="Throughput (Mbps)"
                )

        # Delay percentiles
        for col, tag in [("rtt_p95_ms", "p95"), ("rtt_p99_ms", "p99")]:
            if col in sub.columns and sub[col].notna().any():
                if scen == "udp" and sub["offered_load_mbps"].notna().any():
                    for load in sorted(sub["offered_load_mbps"].dropna().unique()):
                        s2 = sub[np.isclose(sub["offered_load_mbps"], load)].copy()
                        if s2.empty:
                            continue
                        _plot_grid_bars_3x3(
                            s2, col,
                            out_dir / f"sim_delay_{tag}_{scen}_load{int(load)}.png",
                            title=f"{scen} delay {tag} (steady, seed-mean) @ load={load:g} Mbps",
                            ylabel="Delay (ms)"
                        )
                else:
                    _plot_grid_bars_3x3(
                        sub, col,
                        out_dir / f"sim_delay_{tag}_{scen}.png",
                        title=f"{scen} delay {tag} (steady, seed-mean)",
                        ylabel="Delay (ms)"
                    )

        # Loss
        if "loss_mean_pct" in sub.columns and sub["loss_mean_pct"].notna().any():
            if scen == "udp" and sub["offered_load_mbps"].notna().any():
                for load in sorted(sub["offered_load_mbps"].dropna().unique()):
                    s2 = sub[np.isclose(sub["offered_load_mbps"], load)].copy()
                    if s2.empty:
                        continue
                    _plot_grid_bars_3x3(
                        s2, "loss_mean_pct",
                        out_dir / f"sim_loss_{scen}_load{int(load)}.png",
                        title=f"{scen} loss (steady mean, seed-mean) @ load={load:g} Mbps",
                        ylabel="Loss (%)"
                    )
            else:
                _plot_grid_bars_3x3(
                    sub, "loss_mean_pct",
                    out_dir / f"sim_loss_{scen}.png",
                    title=f"{scen} loss (steady mean, seed-mean)",
                    ylabel="Loss (%)"
                )

        # Probe (if present)
        for col, tag in [("probe_rtt_p95_ms_last", "p95"), ("probe_rtt_p99_ms_last", "p99")]:
            if col in sub.columns and sub[col].notna().any():
                if scen == "udp" and sub["offered_load_mbps"].notna().any():
                    # probe is usually tcp_*; but keep generic
                    pass
                _plot_grid_bars_3x3(
                    sub, col,
                    out_dir / f"sim_probe_{tag}_{scen}.png",
                    title=f"{scen} probe RTT {tag} (steady-last, seed-mean)",
                    ylabel="Probe RTT (ms)"
                )


def plot_heatmaps_from_steady_seedmean(steady_seedmean: pd.DataFrame, out_dir: Path):
    df = steady_seedmean.copy()

    metrics = [
        ("throughput_mean_mbps", "Throughput (steady, seed-mean)"),
        ("loss_mean_pct", "Loss (steady mean %, seed-mean)"),
        ("rtt_p95_ms", "Delay p95 (steady, seed-mean)"),
        ("rtt_p99_ms", "Delay p99 (steady, seed-mean)"),
        ("probe_rtt_p95_ms_last", "Probe RTT p95 (steady-last, seed-mean)"),
        ("probe_rtt_p99_ms_last", "Probe RTT p99 (steady-last, seed-mean)"),
    ]

    for scen in sorted(df["scenario"].dropna().unique(), key=scenario_order_key):
        sub = df[df["scenario"] == scen].copy()

        if scen == "udp" and sub["offered_load_mbps"].notna().any():
            for load in sorted(sub["offered_load_mbps"].dropna().unique()):
                s2 = sub[np.isclose(sub["offered_load_mbps"], load)].copy()
                if s2.empty:
                    continue
                for col, label in metrics:
                    if col in s2.columns and s2[col].notna().any():
                        _plot_heatmap_3x3(
                            s2, col,
                            out_dir / f"sim_heat_{scen}_load{int(load)}_{col}.png",
                            title=f"{scen} heatmap: {label} @ load={load:g} Mbps"
                        )
        else:
            for col, label in metrics:
                if col in sub.columns and sub[col].notna().any():
                    _plot_heatmap_3x3(
                        sub, col,
                        out_dir / f"sim_heat_{scen}_{col}.png",
                        title=f"{scen} heatmap: {label}"
                    )


def plot_timeseries_from_tidy_seedmean(tidy_seedmean_long: pd.DataFrame, out_dir: Path):
    df = tidy_seedmean_long.copy()

    wanted = []
    for m in [
        "throughput_mbps", "throughput_mbps_avg",
        "rtt_ms", "jitter_ms", "loss_pct", "loss_counter_pct",
        "probe_rtt_p95_ms", "probe_rtt_p99_ms", "probe_rtt_samples",
        "rssi_dbm_sta_avg", "rssi_dbm_ap_avg",
    ]:
        if m in set(df["metric"].unique()):
            wanted.append(m)

    if not wanted:
        wanted = sorted(df["metric"].unique())[:6]

    for metric in wanted:
        mdf = df[df["metric"] == metric].copy()
        if mdf.empty:
            continue

        for scen in sorted(mdf["scenario"].dropna().unique(), key=scenario_order_key):
            sdf = mdf[mdf["scenario"] == scen].copy()
            if sdf.empty:
                continue

            if scen == "udp" and sdf["offered_load_mbps"].notna().any():
                for load in sorted(sdf["offered_load_mbps"].dropna().unique()):
                    s2 = sdf[np.isclose(sdf["offered_load_mbps"], load)].copy()
                    if s2.empty:
                        continue
                    _plot_timeseries_3x3_mean(
                        s2, metric,
                        out_dir / f"sim_ts_{metric}_{scen}_load{int(load)}.png",
                        title=f"{scen} timeseries {metric} (seed-mean) @ load={load:g} Mbps"
                    )
            else:
                _plot_timeseries_3x3_mean(
                    sdf, metric,
                    out_dir / f"sim_ts_{metric}_{scen}.png",
                    title=f"{scen} timeseries {metric} (seed-mean)"
                )


# -----------------------------
# Main (no args)
# -----------------------------
def main():
    proj = project_root_from_this_file()

    candidates = [
        proj / "results" / "collected",
        proj / "results",
    ]
    base_in = None
    for c in candidates:
        if (c / "tidy_timeseries.csv").exists() and (c / "steady_state_summary.csv").exists():
            base_in = c
            break

    if base_in is None:
        raise SystemExit(
            "Could not find inputs.\n"
            f"Expected at least:\n"
            f" - {proj}/results/collected/tidy_timeseries.csv\n"
            f" - {proj}/results/collected/steady_state_summary.csv\n"
            "Run your summary.py first (or adjust paths)."
        )

    tidy_path = base_in / "tidy_timeseries.csv"
    steady_path = base_in / "steady_state_summary.csv"

    out_dir = proj / "results" / "plots"
    ensure_dir(out_dir)

    tidy_wide = read_csv_safe(tidy_path)
    steady = read_csv_safe(steady_path)

    # seed-mean references
    steady_seedmean = aggregate_steady_over_seeds(steady)
    tidy_seedmean_long = aggregate_timeseries_over_seeds(tidy_wide)

    plot_from_steady_seedmean(steady_seedmean, out_dir)
    plot_heatmaps_from_steady_seedmean(steady_seedmean, out_dir)
    plot_timeseries_from_tidy_seedmean(tidy_seedmean_long, out_dir)

    print(f"[OK] Inputs read from: {base_in}")
    print(f"[OK] Plots written to: {out_dir}")


if __name__ == "__main__":
    main()
