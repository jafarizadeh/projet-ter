#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
============================================================
Baseline-Only Plot Generator
============================================================

This script is dedicated to Baseline data only and does NOT process
any Stability files.

------------------------------------------------------------
1) How to run the script
------------------------------------------------------------

Default mode (auto-detect latest summary_* folder):
    python3 plots_baseline_singleap.py --ap <ap_name>

Example:
    python3 plots_baseline_singleap.py --ap AUT

With an explicit input directory:
    python3 plots_baseline_singleap.py \
        --ap <ap_name> \
        --input-dir <summary_dir_path>

Example:
    python3 plots_baseline_singleap.py \
        --ap AUT \
        --input-dir /home/lord/projet-ter/results/single-ap/AUT/

Tables only (no figures):
    python3 plots_baseline_singleap.py --ap <ap_name> --no-plots

Important arguments:
    --ap / --ap-name   Access point name (required)
    --scenario         Scenario name (default: single-ap)
    --proj-root        Project root (default: /home/lord/projet-ter)
    --input-dir        Explicit summary directory (optional)
    --out              Output folder name (optional; auto-generated if omitted)

------------------------------------------------------------
2) Expected input files (inside the summary folder)
------------------------------------------------------------

Required:
    - baseline_runs.csv
    - baseline_ping_samples.csv
    - baseline_udp_long.csv

Optional:
    - warnings.csv
    - schema.json
    - manifest.json

------------------------------------------------------------
3) Generated output files
------------------------------------------------------------

The script creates the following structure:

<output_dir>/
├── figures/
│   ├── B1_signal_violin__bands_by_distance.png
│   ├── B1_phy_rate_box__bands_by_distance.png
│   ├── B2_tcp_DL_bar__bands_by_distance.png
│   ├── B2_tcp_UL_bar__bands_by_distance.png
│   ├── B2_tcp_DL_efficiency_box__bands_by_distance.png
│   ├── B2_tcp_UL_efficiency_box__bands_by_distance.png
│   ├── B3_udp_throughput__bands_overlay__distance_<near|mid|far>.png
│   ├── B3_udp_loss__bands_overlay__distance_<near|mid|far>.png
│   ├── B3_udp_jitter__bands_overlay__distance_<near|mid|far>.png
│   ├── B4_rtt_cdf__bands_overlay__distance_<near|mid|far>.png
│   ├── B5_rtt_vs_throughput__bands_and_distance.png
│   └── B6_validity_baseline__bands_by_distance.png
├── tables/
│   ├── table_baseline_summary__by_band_distance.csv
│   ├── table_udp_median__by_band_distance_offered.csv
│   └── table_ping_percentiles__by_band_distance_phase.csv
└── report_manifest.json

Note:
- Some figures may be skipped if required columns are missing or data is not finite.

------------------------------------------------------------
4) Default read/write paths
------------------------------------------------------------

Default read path (when --input-dir is not provided):
    /home/lord/projet-ter/results/<scenario>/<ap_name>/<latest_summary_*>

Default write path:
    /home/lord/projet-ter/results/<scenario>/<ap_name>/<out_name>/

If --out is omitted, out_name is auto-generated as:
    artifacts

Full example:
    Read:
        /home/lord/projet-ter/results/single-ap/AUT/baseline
    Write:
        /home/lord/projet-ter/results/single-ap/AUT/artifacts

------------------------------------------------------------
5) Scope
------------------------------------------------------------

- Baseline-only analysis.
- Comparative outputs across band (2.4G / 5G / 6G) and distance (near / mid / far).
- Most statistical summaries rely on valid_bool=True for data quality control.
"""


from __future__ import annotations

import argparse
import json
import math
from datetime import datetime, timezone
from pathlib import Path
from typing import Dict, List, Optional, Tuple

import numpy as np
import pandas as pd
import matplotlib.pyplot as plt

# Optional seaborn (script works without it)
try:
    import seaborn as sns  # type: ignore
    HAVE_SEABORN = True
except Exception:
    HAVE_SEABORN = False


# -----------------------------
# Progress
# -----------------------------
class Progress:
    def __init__(self, total: int):
        self.total = max(total, 1)
        self.done = 0

    def step(self, label: str, status: str = "OK") -> None:
        self.done += 1
        pct = int(round((self.done / self.total) * 100))
        print(f"({self.done}/{self.total}) {pct:3d}% -> {status:<4} | {label}", flush=True)


# -----------------------------
# Defaults
# -----------------------------
DEFAULT_PROJ_ROOT = Path("/home/lord/projet-ter")
DEFAULT_SCENARIO = "single-ap"
POINT_ORDER = ["near", "mid", "far"]
BAND_ORDER = ["2.4G", "5G", "6G"]


# -----------------------------
# Helpers
# -----------------------------
def utc_stamp() -> str:
    return datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def ensure_dir(p: Path) -> None:
    p.mkdir(parents=True, exist_ok=True)


def warn(msg: str) -> None:
    print(f"[WARN] {msg}", flush=True)


def set_theme() -> None:
    if HAVE_SEABORN:
        sns.set_theme(style="whitegrid", context="talk")
    else:
        plt.style.use("default")


def safe_save(fig: plt.Figure, out: Path) -> None:
    fig.tight_layout()
    fig.savefig(out, dpi=220)
    plt.close(fig)


def read_csv(path: Path) -> pd.DataFrame:
    if not path.exists():
        warn(f"missing csv: {path}")
        return pd.DataFrame()
    last_err = None
    for enc in (None, "utf-8-sig", "latin-1"):
        try:
            return pd.read_csv(path) if enc is None else pd.read_csv(path, encoding=enc)
        except Exception as e:
            last_err = e
    warn(f"failed reading csv: {path} | {type(last_err).__name__}: {last_err}")
    return pd.DataFrame()


def to_num(s: pd.Series) -> pd.Series:
    return pd.to_numeric(s, errors="coerce")


def choose_col(df: pd.DataFrame, candidates: List[str]) -> Optional[str]:
    for c in candidates:
        if c in df.columns:
            return c
    return None


def normalize_band(x: object) -> Optional[str]:
    if x is None or (isinstance(x, float) and math.isnan(x)):
        return None
    s = str(x).strip().lower().replace(" ", "").replace(".", "")
    if s in {"2p4g", "24g", "24ghz", "24"} or "2p4" in s or s.startswith("24"):
        return "2.4G"
    if s.startswith("5"):
        return "5G"
    if s.startswith("6"):
        return "6G"
    return None


def normalize_point(x: object) -> Optional[str]:
    if x is None or (isinstance(x, float) and math.isnan(x)):
        return None
    s = str(x).strip().lower()
    if s in {"near", "mid", "far"}:
        return s
    return None


def scenario_key(df: pd.DataFrame) -> pd.Series:
    return df["band_norm"].astype(str) + "-" + df["point_norm"].astype(str)


def normalize_valid_col(df: pd.DataFrame, col: str = "valid_bool") -> pd.DataFrame:
    if df.empty or col not in df.columns:
        return df
    df = df.copy()
    s = df[col]
    if pd.api.types.is_bool_dtype(s) or str(s.dtype) == "boolean":
        df[col] = s.astype("boolean")
        return df

    mapping = {
        "true": True, "1": True, "yes": True, "y": True, "ok": True, "pass": True, "passed": True, "success": True,
        "false": False, "0": False, "no": False, "n": False, "fail": False, "failed": False, "invalid": False, "error": False
    }
    df[col] = s.astype(str).str.strip().str.lower().map(mapping).astype("boolean")
    return df


def apply_category_orders(df: pd.DataFrame) -> pd.DataFrame:
    if df.empty:
        return df
    df = df.copy()
    if "point_norm" in df.columns:
        df["point_norm"] = pd.Categorical(df["point_norm"], categories=POINT_ORDER, ordered=True)
    if "band_norm" in df.columns:
        df["band_norm"] = pd.Categorical(df["band_norm"], categories=BAND_ORDER, ordered=True)
    return df



# -----------------------------
# Derivations / normalization
# -----------------------------
def add_common(df: pd.DataFrame) -> pd.DataFrame:
    if df.empty:
        return df
    df = df.copy()
    df["band_norm"] = df["band"].apply(normalize_band) if "band" in df.columns else None
    df["point_norm"] = df["point"].apply(normalize_point) if "point" in df.columns else None
    df["scenario_key"] = scenario_key(df)
    return df


def add_tcp_goodput(df: pd.DataFrame) -> pd.DataFrame:
    if df.empty:
        return df
    df = df.copy()

    def mk(prefix: str) -> None:
        mp = f"{prefix}_goodput_mbps"
        if mp in df.columns:
            df[mp] = to_num(df[mp])
            return
        recv = f"{prefix}_recv_bps"
        sent = f"{prefix}_sent_bps"
        if recv in df.columns or sent in df.columns:
            r = to_num(df[recv]) if recv in df.columns else pd.Series(np.nan, index=df.index)
            s = to_num(df[sent]) if sent in df.columns else pd.Series(np.nan, index=df.index)
            df[mp] = r.fillna(s) / 1e6

    mk("tcp_dl")
    mk("tcp_ul")
    mk("under_load")
    return df


def add_phy_and_signal(df: pd.DataFrame) -> pd.DataFrame:
    if df.empty:
        return df
    df = df.copy()

    tx_cands = [
        "sta_before_tx_mbps", "sta_after_tx_mbps",
        "sta_tx_mbps", "link_tx_mbps",
        "after_sta_tx_mbps", "after_link_tx_mbps",
        "link_before_tx_mbps", "link_after_tx_mbps",
    ]
    rx_cands = [
        "sta_before_rx_mbps", "sta_after_rx_mbps",
        "sta_rx_mbps", "link_rx_mbps",
        "after_sta_rx_mbps", "after_link_rx_mbps",
        "link_before_rx_mbps", "link_after_rx_mbps",
    ]
    tx = choose_col(df, tx_cands)
    rx = choose_col(df, rx_cands)

    df["phy_tx_mbps"] = to_num(df[tx]) if tx else np.nan
    df["phy_rx_mbps"] = to_num(df[rx]) if rx else np.nan
    df["phy_rate_mbps"] = df[["phy_tx_mbps", "phy_rx_mbps"]].max(axis=1, skipna=True)

    sig_cands = [
        "link_before_signal_dbm", "sta_before_signal_avg_dbm",
        "link_after_signal_dbm", "sta_after_signal_avg_dbm",
        "link_signal_dbm", "sta_signal_avg_dbm",
        "after_link_signal_dbm", "after_sta_signal_avg_dbm",
    ]
    sc = choose_col(df, sig_cands)
    df["signal_dbm"] = to_num(df[sc]) if sc else np.nan

    return df


def normalize_udp_long(df: pd.DataFrame) -> pd.DataFrame:
    if df.empty:
        return df
    df = add_common(df.copy())

    off = choose_col(df, ["offered_mbps", "udp_offered_mbps", "offered_rate_mbps"])
    df["offered_mbps"] = to_num(df[off]) if off else np.nan

    mm = choose_col(df, ["measured_mbps", "throughput_mbps"])
    if mm:
        df["measured_mbps"] = to_num(df[mm])
    else:
        recv = choose_col(df, ["recv_bps", "udp_recv_bps"])
        sent = choose_col(df, ["sent_bps", "udp_sent_bps"])
        r = to_num(df[recv]) if recv else pd.Series(np.nan, index=df.index)
        s = to_num(df[sent]) if sent else pd.Series(np.nan, index=df.index)
        df["measured_mbps"] = r.fillna(s) / 1e6

    lp = choose_col(df, ["lost_percent", "udp_lost_percent", "loss_percent"])
    jt = choose_col(df, ["jitter_ms", "udp_jitter_ms", "jitter"])
    df["loss_percent"] = to_num(df[lp]) if lp else np.nan
    df["jitter_ms"] = to_num(df[jt]) if jt else np.nan

    if "valid_bool" not in df.columns and "ok" in df.columns:
        df["valid_bool"] = df["ok"]
    df = normalize_valid_col(df, "valid_bool")
    return df


def normalize_ping_samples(df: pd.DataFrame) -> pd.DataFrame:
    if df.empty:
        return df
    df = df.copy()
    df["band_norm"] = df["band"].apply(normalize_band) if "band" in df.columns else None
    df["point_norm"] = df["point"].apply(normalize_point) if "point" in df.columns else None
    df["scenario_key"] = scenario_key(df)
    if "rtt_ms" in df.columns:
        df["rtt_ms"] = to_num(df["rtt_ms"])
    return df


def ecdf(vals: np.ndarray) -> Tuple[np.ndarray, np.ndarray]:
    v = np.asarray(vals, dtype=float)
    v = v[np.isfinite(v)]
    if v.size == 0:
        return np.array([]), np.array([])
    v.sort()
    y = np.arange(1, v.size + 1) / v.size
    return v, y


# -----------------------------
# Baseline plots
# -----------------------------
def plot_T1_signal_comparative(df: pd.DataFrame, out: Path) -> Optional[str]:
    d = df.copy()
    d = d[d["band_norm"].isin(BAND_ORDER) & d["point_norm"].isin(POINT_ORDER)]
    d = d[np.isfinite(d["signal_dbm"])]
    if d.empty:
        warn("T1 signal: no finite data")
        return None
    if "valid_bool" in d.columns:
        d = d[d["valid_bool"] == True]
        if d.empty:
            warn("T1 signal: no valid runs")
            return None

    set_theme()
    fig, ax = plt.subplots(figsize=(10.5, 5.5))
    if HAVE_SEABORN:
        sns.violinplot(data=d, x="point_norm", y="signal_dbm", hue="band_norm", cut=0, inner="quartile", ax=ax, order=POINT_ORDER, hue_order=BAND_ORDER)
    else:
        d["xk"] = d["point_norm"].astype(str) + " | " + d["band_norm"].astype(str)
        groups, labels = [], []
        for p in POINT_ORDER:
            for b in BAND_ORDER:
                g = d[(d["point_norm"] == p) & (d["band_norm"] == b)]["signal_dbm"].dropna().values
                if g.size:
                    groups.append(g)
                    labels.append(f"{p} | {b}")
        if not groups:
            return None
        ax.boxplot(groups, labels=labels, showfliers=True)
        ax.tick_params(axis="x", rotation=30)

    ax.set_title("T1: Signal (RSSI) — Comparative across bands")
    ax.set_xlabel("Distance")
    ax.set_ylabel("Signal (dBm)")
    if HAVE_SEABORN:
        ax.legend(title="Band", loc="best")
    fn = "B1_signal_violin__bands_by_distance.png"
    safe_save(fig, out / fn)
    return fn


def plot_T1_phy_rate_comparative(df: pd.DataFrame, out: Path) -> Optional[str]:
    d = df.copy()
    d = d[d["band_norm"].isin(BAND_ORDER) & d["point_norm"].isin(POINT_ORDER)]
    d = d[np.isfinite(d["phy_rate_mbps"])]
    if d.empty:
        warn("T1 phy: no finite data")
        return None
    if "valid_bool" in d.columns:
        d = d[d["valid_bool"] == True]
        if d.empty:
            warn("T1 phy: no valid runs")
            return None

    set_theme()
    fig, ax = plt.subplots(figsize=(10.5, 5.5))
    if HAVE_SEABORN:
        sns.boxplot(data=d, x="point_norm", y="phy_rate_mbps", hue="band_norm", ax=ax, order=POINT_ORDER, hue_order=BAND_ORDER)
    else:
        d["xk"] = d["point_norm"].astype(str) + " | " + d["band_norm"].astype(str)
        groups, labels = [], []
        for p in POINT_ORDER:
            for b in BAND_ORDER:
                g = d[(d["point_norm"] == p) & (d["band_norm"] == b)]["phy_rate_mbps"].dropna().values
                if g.size:
                    groups.append(g)
                    labels.append(f"{p} | {b}")
        if not groups:
            return None
        ax.boxplot(groups, labels=labels, showfliers=True)
        ax.tick_params(axis="x", rotation=30)

    ax.set_title("T1: PHY rate proxy — Comparative across bands")
    ax.set_xlabel("Distance")
    ax.set_ylabel("PHY rate (Mbps)")
    if HAVE_SEABORN:
        ax.legend(title="Band", loc="best")
    fn = "B1_phy_rate_box__bands_by_distance.png"
    safe_save(fig, out / fn)
    return fn


def plot_T2_tcp_comparative(df: pd.DataFrame, out: Path) -> List[str]:
    outs: List[str] = []
    d = df.copy()
    d = d[d["band_norm"].isin(BAND_ORDER) & d["point_norm"].isin(POINT_ORDER)]
    if "valid_bool" in d.columns:
        d = d[d["valid_bool"] == True]
    if d.empty:
        warn("T2 tcp: no valid data")
        return outs

    for direction in ("tcp_dl_goodput_mbps", "tcp_ul_goodput_mbps"):
        if direction not in d.columns:
            continue
        dd = d[np.isfinite(d[direction])]
        if dd.empty:
            continue

        set_theme()
        fig, ax = plt.subplots(figsize=(10.5, 5.5))
        if HAVE_SEABORN:
            sns.barplot(
                data=dd, x="point_norm", y=direction, hue="band_norm",
                estimator=np.median, errorbar=None, ax=ax,
                order=POINT_ORDER, hue_order=BAND_ORDER
            )
        else:
            agg = dd.groupby(["point_norm", "band_norm"], observed=False)[direction].median().reset_index()
            pts = POINT_ORDER
            width = 0.22
            xi = np.arange(len(pts))
            for i, b in enumerate(BAND_ORDER):
                gg = agg[agg["band_norm"] == b].set_index("point_norm")[direction].reindex(pts)
                ax.bar(xi + (i - 1) * width, gg.values, width=width, label=b)
            ax.set_xticks(xi, pts)

        ttl = "DL" if "dl" in direction else "UL"
        ax.set_title(f"T2: TCP {ttl} Goodput — Comparative across bands")
        ax.set_xlabel("Distance")
        ax.set_ylabel("Goodput (Mbps)")
        ax.legend(title="Band", loc="best")
        fn = f"B2_tcp_{ttl}_bar__bands_by_distance.png"
        safe_save(fig, out / fn)
        outs.append(fn)

    # Efficiency = TCP / PHY
    if "phy_rate_mbps" in d.columns:
        for direction in ("tcp_dl_goodput_mbps", "tcp_ul_goodput_mbps"):
            if direction not in d.columns:
                continue
            dd = d[np.isfinite(d[direction]) & np.isfinite(d["phy_rate_mbps"]) & (d["phy_rate_mbps"] > 0)].copy()
            if dd.empty:
                continue
            dd["efficiency"] = dd[direction] / dd["phy_rate_mbps"]

            set_theme()
            fig, ax = plt.subplots(figsize=(10.5, 5.5))
            if HAVE_SEABORN:
                sns.boxplot(data=dd, x="point_norm", y="efficiency", hue="band_norm", ax=ax, order=POINT_ORDER, hue_order=BAND_ORDER)
            else:
                groups, labels = [], []
                for p in POINT_ORDER:
                    for b in BAND_ORDER:
                        g = dd[(dd["point_norm"] == p) & (dd["band_norm"] == b)]["efficiency"].dropna().values
                        if g.size:
                            groups.append(g)
                            labels.append(f"{p} | {b}")
                if groups:
                    ax.boxplot(groups, labels=labels)
                    ax.tick_params(axis="x", rotation=30)

            ttl = "DL" if "dl" in direction else "UL"
            ax.set_title(f"T2: TCP {ttl} Efficiency (Goodput/PHY)")
            ax.set_xlabel("Distance")
            ax.set_ylabel("Efficiency (ratio)")
            if HAVE_SEABORN:
                ax.legend(title="Band", loc="best")
            fn = f"B2_tcp_{ttl}_efficiency_box__bands_by_distance.png"
            safe_save(fig, out / fn)
            outs.append(fn)

    return outs


def plot_T3_udp_comparative(df_udp: pd.DataFrame, out: Path) -> List[str]:
    outs: List[str] = []
    if df_udp.empty:
        return outs

    d = df_udp.copy()
    d = d[d["band_norm"].isin(BAND_ORDER) & d["point_norm"].isin(POINT_ORDER)]
    if "valid_bool" in d.columns:
        d = d[d["valid_bool"] == True]

    d = d[np.isfinite(d["offered_mbps"]) & np.isfinite(d["measured_mbps"])]
    if d.empty:
        warn("T3 udp: no finite data")
        return outs

    metrics = [
        ("measured_mbps", "Measured throughput (Mbps)", "B3_udp_throughput__bands_overlay"),
        ("loss_percent", "Loss (%)", "B3_udp_loss__bands_overlay"),
        ("jitter_ms", "Jitter (ms)", "B3_udp_jitter__bands_overlay"),
    ]

    for col, ylabel, basefn in metrics:
        if col not in d.columns or not d[col].notna().any():
            continue

        agg = (
            d.groupby(["point_norm", "band_norm", "offered_mbps"], observed=False)[col]
            .median()
            .reset_index()
            .sort_values(["point_norm", "band_norm", "offered_mbps"])
        )
        if agg.empty:
            continue

        for dist in POINT_ORDER:
            gdist = agg[agg["point_norm"] == dist]
            if gdist.empty:
                continue

            set_theme()
            fig, ax = plt.subplots(figsize=(9.5, 5.5))
            if HAVE_SEABORN:
                sns.lineplot(data=gdist, x="offered_mbps", y=col, hue="band_norm", marker="o", ax=ax, hue_order=BAND_ORDER)
            else:
                for b in BAND_ORDER:
                    gb = gdist[gdist["band_norm"] == b]
                    if not gb.empty:
                        ax.plot(gb["offered_mbps"], gb[col], marker="o", label=b)

            ax.set_title(f"T3: {ylabel} vs Offered load — {dist}")
            ax.set_xlabel("Offered UDP rate (Mbps)")
            ax.set_ylabel(ylabel)
            ax.legend(title="Band", loc="best")
            fn = f"{basefn}__distance_{dist}.png"
            safe_save(fig, out / fn)
            outs.append(fn)

    return outs


def plot_T4_latency_cdf_comparative(df_ping: pd.DataFrame, out: Path) -> List[str]:
    outs: List[str] = []
    if df_ping.empty or "phase" not in df_ping.columns or "rtt_ms" not in df_ping.columns:
        return outs

    d = df_ping.copy()
    d = d[d["band_norm"].isin(BAND_ORDER) & d["point_norm"].isin(POINT_ORDER)]
    d = d[np.isfinite(d["rtt_ms"])]
    if d.empty:
        warn("T4 ping: no finite samples")
        return outs

    phases = [p for p in ["baseline_to_server", "under_load_to_server"] if (d["phase"] == p).any()]
    if not phases:
        warn("T4 ping: phases not found")
        return outs

    for dist in POINT_ORDER:
        gdist = d[d["point_norm"] == dist]
        if gdist.empty:
            continue

        set_theme()
        fig, ax = plt.subplots(figsize=(9.5, 5.8))

        for band in BAND_ORDER:
            gband = gdist[gdist["band_norm"] == band]
            if gband.empty:
                continue
            for ph in phases:
                vals = gband.loc[gband["phase"] == ph, "rtt_ms"].values
                xs, ys = ecdf(vals)
                if xs.size == 0:
                    continue
                ls = "-" if ph == "baseline_to_server" else "--"
                ax.plot(xs, ys, linestyle=ls, label=f"{band} | {ph}")

        ax.set_title(f"T4: RTT CDF — baseline vs under-load (distance={dist})")
        ax.set_xlabel("RTT (ms)")
        ax.set_ylabel("CDF")
        ax.legend(loc="lower right", fontsize=9)
        fn = f"B4_rtt_cdf__bands_overlay__distance_{dist}.png"
        safe_save(fig, out / fn)
        outs.append(fn)

    return outs


def plot_T5_bufferbloat_comparative(df: pd.DataFrame, out: Path) -> Optional[str]:
    d = df.copy()
    d = d[d["band_norm"].isin(BAND_ORDER) & d["point_norm"].isin(POINT_ORDER)]
    if "valid_bool" in d.columns:
        d = d[d["valid_bool"] == True]

    # throughput under load with fallback aliases
    tp_col = choose_col(d, ["under_load_goodput_mbps", "under_load_recv_bps", "under_load_sent_bps"])
    if tp_col is None:
        warn("T5 bufferbloat: throughput column missing")
        return None
    if tp_col in {"under_load_recv_bps", "under_load_sent_bps"}:
        d["under_load_goodput_mbps"] = to_num(d[tp_col]) / 1e6
        tp_col = "under_load_goodput_mbps"

    # RTT under load (server) aliases
    rtt_col = choose_col(d, [
        "ping_ul_srv_ping_p95_ms", "ping_ul_srv_ping_p99_ms", "ping_ul_srv_ping_p90_ms",
        "ping_ul_server_ping_p95_ms", "ping_ul_server_ping_p99_ms"
    ])
    if rtt_col is None:
        warn("T5 bufferbloat: RTT column missing")
        return None

    d[tp_col] = to_num(d[tp_col])
    d[rtt_col] = to_num(d[rtt_col])
    d = d[np.isfinite(d[tp_col]) & np.isfinite(d[rtt_col])]
    if d.empty:
        warn("T5 bufferbloat: no finite points")
        return None

    set_theme()
    fig, ax = plt.subplots(figsize=(9.2, 5.8))
    if HAVE_SEABORN:
        sns.scatterplot(data=d, x=tp_col, y=rtt_col, hue="band_norm", style="point_norm", ax=ax, hue_order=BAND_ORDER)
    else:
        for (b, p), g in d.groupby(["band_norm", "point_norm"], observed=False):
            ax.scatter(g[tp_col], g[rtt_col], label=f"{b}-{p}", alpha=0.9)

    ax.set_title("T5: Bufferbloat — RTT(p95) vs Throughput under load")
    ax.set_xlabel("Throughput under load (Mbps)")
    ax.set_ylabel(f"RTT under load (ms) [{rtt_col}]")
    ax.legend(loc="best", fontsize=9)
    fn = "B5_rtt_vs_throughput__bands_and_distance.png"
    safe_save(fig, out / fn)
    return fn


def plot_validity_baseline(df_base: pd.DataFrame, out: Path) -> Optional[str]:
    if df_base.empty or "valid_bool" not in df_base.columns:
        return None

    d = df_base.copy()
    d = d[d["band_norm"].isin(BAND_ORDER) & d["point_norm"].isin(POINT_ORDER)]
    d = normalize_valid_col(d, "valid_bool")

    agg = d.groupby(["point_norm", "band_norm"], observed=False)["valid_bool"].agg(
        valid=lambda s: int((s == True).sum()),
        total="count"
    ).reset_index()
    if agg.empty:
        return None
    agg["valid_ratio"] = agg["valid"] / agg["total"].replace(0, np.nan)

    set_theme()
    fig, ax = plt.subplots(figsize=(10.5, 5.5))
    if HAVE_SEABORN:
        sns.barplot(data=agg, x="point_norm", y="valid_ratio", hue="band_norm", ax=ax, order=POINT_ORDER, hue_order=BAND_ORDER)
    else:
        pts = POINT_ORDER
        width = 0.22
        xi = np.arange(len(pts))
        for i, b in enumerate(BAND_ORDER):
            gg = agg[agg["band_norm"] == b].set_index("point_norm")["valid_ratio"].reindex(pts)
            ax.bar(xi + (i - 1) * width, gg.values, width=width, label=b)
        ax.set_xticks(xi, pts)

    ax.set_title("Validity ratio — Baseline runs")
    ax.set_xlabel("Distance")
    ax.set_ylabel("Valid / Total")
    ax.legend(title="Band", loc="best")
    fn = "B6_validity_baseline__bands_by_distance.png"
    safe_save(fig, out / fn)
    return fn


# -----------------------------
# Tables (baseline-only)
# -----------------------------
def flatten_columns(df: pd.DataFrame) -> pd.DataFrame:
    if isinstance(df.columns, pd.MultiIndex):
        df.columns = [
            "__".join([str(x) for x in c if str(x) != ""]).rstrip("_")
            for c in df.columns.to_list()
        ]
    return df


def write_tables_baseline(df_base: pd.DataFrame, df_udp: pd.DataFrame, out: Path) -> Dict[str, str]:
    outputs: Dict[str, str] = {}

    # 1) Baseline summary per (band, distance)
    if not df_base.empty:
        d = df_base.copy()
        if "valid_bool" in d.columns:
            d = d[d["valid_bool"] == True]

        cols = []
        for c in ["signal_dbm", "phy_rate_mbps", "tcp_dl_goodput_mbps", "tcp_ul_goodput_mbps", "under_load_goodput_mbps"]:
            if c in d.columns:
                d[c] = to_num(d[c])
                cols.append(c)
        for c in [
            "ping_base_ping_p50_ms", "ping_base_ping_p95_ms", "ping_base_ping_p99_ms",
            "ping_ul_srv_ping_p50_ms", "ping_ul_srv_ping_p95_ms", "ping_ul_srv_ping_p99_ms"
        ]:
            if c in d.columns:
                d[c] = to_num(d[c])
                cols.append(c)

        if cols:
            tbl = d.groupby(["band_norm", "point_norm"], observed=False)[cols].agg(["mean", "std", "count"]).reset_index()
            tbl = flatten_columns(tbl)
            p = out / "table_baseline_summary__by_band_distance.csv"
            tbl.to_csv(p, index=False)
            outputs["baseline_summary_by_band_distance"] = str(p)

    # 2) UDP median curves table
    if not df_udp.empty:
        d = df_udp.copy()
        if "valid_bool" in d.columns:
            d = d[d["valid_bool"] == True]
        d = d[np.isfinite(d["offered_mbps"])]
        fields = [c for c in ["measured_mbps", "loss_percent", "jitter_ms"] if c in d.columns]
        if fields:
            tbl = d.groupby(["band_norm", "point_norm", "offered_mbps"], observed=False)[fields].median().reset_index()
            p = out / "table_udp_median__by_band_distance_offered.csv"
            tbl.to_csv(p, index=False)
            outputs["udp_median_by_band_distance_offered"] = str(p)

    return outputs


# -----------------------------
# Main
# -----------------------------
def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--ap", "--ap-name", dest="ap", required=True, help="AP name (e.g., AUT)")
    parser.add_argument("--scenario", default=DEFAULT_SCENARIO, help=f"Scenario (default: {DEFAULT_SCENARIO})")
    parser.add_argument("--proj-root", default=str(DEFAULT_PROJ_ROOT), help=f"Project root (default: {DEFAULT_PROJ_ROOT})")
    parser.add_argument("--input-dir", default="", help="Optional: input folder path. Default: results/<scenario>/<ap>/baseline")
    parser.add_argument("--out-dir", default="", help="Optional: output folder path. Default: results/<scenario>/<ap>/artifacts")
    parser.add_argument("--no-plots", action="store_true", help="Only tables")
    args = parser.parse_args()

    proj_root = Path(args.proj_root).expanduser().resolve()
    scenario = args.scenario
    ap_name = args.ap

    # input dir (baseline)
    if args.input_dir:
        in_dir = Path(args.input_dir).expanduser().resolve()
    else:
        in_dir = (proj_root / "results" / scenario / ap_name / "baseline").resolve()

    if not in_dir.exists():
        raise SystemExit(f"Could not find baseline input dir: {in_dir}")

    # output dir (plots)
    if args.out_dir:
        out_dir = Path(args.out_dir).expanduser().resolve()
    else:
        out_dir = (proj_root / "results" / scenario / ap_name / "baseline" / "artifacts").resolve()


    fig_dir = out_dir / "figures"
    tbl_dir = out_dir / "tables"
    ensure_dir(fig_dir)
    ensure_dir(tbl_dir)


    # Read baseline-only inputs
    df_base = read_csv(in_dir / "baseline_runs.csv")
    df_ping = read_csv(in_dir / "baseline_ping_samples.csv")
    df_udp = read_csv(in_dir / "baseline_udp_long.csv")
    df_warn = read_csv(in_dir / "warnings.csv")  # optional

    # Normalize / derive
    df_base = add_common(df_base)
    df_base = add_tcp_goodput(df_base)
    df_base = add_phy_and_signal(df_base)
    df_base = normalize_valid_col(df_base, "valid_bool")
    df_base = apply_category_orders(df_base)

    df_udp = normalize_udp_long(df_udp)
    df_udp = apply_category_orders(df_udp)

    df_ping = normalize_ping_samples(df_ping)
    df_ping = apply_category_orders(df_ping)

    # Tasks (baseline-only)
    tasks = []
    tasks.append(("Write baseline tables", lambda: write_tables_baseline(df_base, df_udp, tbl_dir)))

    if not args.no_plots:
        tasks.append(("T1 signal", lambda: plot_T1_signal_comparative(df_base, fig_dir)))
        tasks.append(("T1 PHY rate", lambda: plot_T1_phy_rate_comparative(df_base, fig_dir)))
        tasks.append(("T2 TCP comparative", lambda: plot_T2_tcp_comparative(df_base, fig_dir)))
        tasks.append(("T3 UDP comparative", lambda: plot_T3_udp_comparative(df_udp, fig_dir)))
        tasks.append(("T4 RTT CDF comparative", lambda: plot_T4_latency_cdf_comparative(df_ping, fig_dir)))
        tasks.append(("T5 bufferbloat", lambda: plot_T5_bufferbloat_comparative(df_base, fig_dir)))
        tasks.append(("Validity baseline", lambda: plot_validity_baseline(df_base, fig_dir)))

    prog = Progress(total=len(tasks))
    table_outputs: Dict[str, str] = {}
    plots: List[str] = []
    errors: List[str] = []

    for label, fn in tasks:
        try:
            res = fn()
            if isinstance(res, dict):
                table_outputs.update(res)
                prog.step(label, "OK")
            elif isinstance(res, list):
                if len(res) == 0:
                    prog.step(label, "SKIP")
                else:
                    plots.extend([str(x) for x in res])
                    prog.step(label, "OK")
            elif isinstance(res, str):
                if res:
                    plots.append(res)
                    prog.step(label, "OK")
                else:
                    prog.step(label, "SKIP")
            elif res is None:
                prog.step(label, "SKIP")
            else:
                prog.step(label, "OK")
        except Exception as e:
            errors.append(f"{label}: {type(e).__name__}: {e}")
            prog.step(label, "FAIL")

    manifest = {
        "mode": "baseline-only",
        "input_dir": str(in_dir),
        "output_dir": str(out_dir),
        "seaborn_enabled": HAVE_SEABORN,
        "tables": table_outputs,
        "plots": plots,
        "row_counts": {
            "baseline_runs": int(len(df_base)) if not df_base.empty else 0,
            "baseline_ping_samples": int(len(df_ping)) if not df_ping.empty else 0,
            "baseline_udp_long": int(len(df_udp)) if not df_udp.empty else 0,
            "warnings": int(len(df_warn)) if not df_warn.empty else 0,
        },
        "errors": errors,
        "notes": [
            "This generator is baseline-only. Stability files are intentionally ignored.",
            "If a plot is missing, required columns were absent or had no finite values."
        ],
    }
    (out_dir / "report_manifest.json").write_text(
        json.dumps(manifest, indent=2, ensure_ascii=False), encoding="utf-8"
    )

    print(f"OK: written to {out_dir}")
    print(f"Input summary dir: {in_dir}")
    print(f"Seaborn: {HAVE_SEABORN}")
    print("Figures:", len(plots))
    print("Tables :", len(table_outputs))
    if errors:
        print("Errors :", len(errors))
        for e in errors:
            print(" -", e)


if __name__ == "__main__":
    main()
