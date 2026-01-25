#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Comparative thesis plots (multi-band overlays) from extracted CSV outputs.

Default run:
  python3 generate_plots.py --ap u7pro

Auto-detects latest summary_* folder under:
  <PROJ_ROOT>/results/<SCENARIO>/<AP_NAME>/

Writes to:
  <PROJ_ROOT>/results/<SCENARIO>/<AP_NAME>/<OUT_NAME>/
    ├── figures/
    ├── tables/
    └── report_manifest.json
"""

from __future__ import annotations

import argparse
import json
import math
import re
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Dict, List, Optional, Tuple

import numpy as np
import pandas as pd
import matplotlib.pyplot as plt

# Optional seaborn (prettier). Script works without it.
try:
    import seaborn as sns  # type: ignore
    HAVE_SEABORN = True
except Exception:
    HAVE_SEABORN = False


@dataclass
class Progress:
    total: int
    done: int = 0

    def step(self, label: str, status: str = "OK") -> None:
        self.done += 1
        pct = int(round((self.done / self.total) * 100)) if self.total else 100
        print(f"({self.done}/{self.total}) -> {status} | {label}", flush=True)

# -----------------------------
# Defaults (match your project layout)
# -----------------------------
SCRIPT_DIR = Path(__file__).resolve().parent
DEFAULT_PROJ_ROOT = SCRIPT_DIR.parent  # adjust if scripts/ is different
DEFAULT_SCENARIO = "single-ap"


# -----------------------------
# Helpers
# -----------------------------
def utc_stamp() -> str:
    return datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def ensure_dir(p: Path) -> None:
    p.mkdir(parents=True, exist_ok=True)


def read_csv(path: Path) -> pd.DataFrame:
    if not path.exists():
        return pd.DataFrame()
    for enc in (None, "utf-8-sig"):
        try:
            return pd.read_csv(path) if enc is None else pd.read_csv(path, encoding=enc)
        except Exception:
            pass
    return pd.DataFrame()


def choose_col(df: pd.DataFrame, candidates: List[str]) -> Optional[str]:
    for c in candidates:
        if c in df.columns:
            return c
    return None


def to_num(s: pd.Series) -> pd.Series:
    return pd.to_numeric(s, errors="coerce")


def normalize_band(x: object) -> Optional[str]:
    if x is None or (isinstance(x, float) and math.isnan(x)):
        return None
    s = str(x).strip().lower().replace(" ", "")
    s = s.replace(".", "")
    if s in {"2p4g", "24g", "24ghz", "24"} or "2p4" in s or s.startswith("24"):
        return "2.4G"
    if s.startswith("5"):
        return "5G"
    if s.startswith("6"):
        return "6G"
    return str(x)


def normalize_point(x: object) -> Optional[str]:
    if x is None or (isinstance(x, float) and math.isnan(x)):
        return None
    s = str(x).strip().lower()
    if s in {"near", "mid", "far"}:
        return s
    return s


def scenario_key(df: pd.DataFrame) -> pd.Series:
    return df["band_norm"].astype(str) + "-" + df["point_norm"].astype(str)


def safe_save(fig: plt.Figure, out: Path) -> None:
    fig.tight_layout()
    fig.savefig(out, dpi=220)
    plt.close(fig)


def set_theme() -> None:
    if HAVE_SEABORN:
        sns.set_theme(style="whitegrid", context="talk")
    else:
        plt.style.use("default")


def warn(msg: str) -> None:
    print(f"[WARN] {msg}")


# -----------------------------
# Auto-detect latest summary folder
# -----------------------------
def find_latest_summary_dir(proj_root: Path, scenario: str, ap: str) -> Optional[Path]:
    base = proj_root / "results" / scenario / ap
    if not base.exists():
        return None
    cands = sorted([p for p in base.iterdir() if p.is_dir() and p.name.startswith("summary_")])
    if not cands:
        return None
    # sort by name; timestamps are in name so lexicographic works
    return cands[-1]


# -----------------------------
# Derivations / normalization
# -----------------------------
def add_common(df: pd.DataFrame) -> pd.DataFrame:
    if df.empty:
        return df
    df = df.copy()
    if "band" in df.columns:
        df["band_norm"] = df["band"].apply(normalize_band)
    else:
        df["band_norm"] = None
    if "point" in df.columns:
        df["point_norm"] = df["point"].apply(normalize_point)
    else:
        df["point_norm"] = None
    df["scenario_key"] = scenario_key(df)
    return df


def add_tcp_goodput(df: pd.DataFrame) -> pd.DataFrame:
    if df.empty:
        return df
    df = df.copy()

    def mk(prefix: str) -> None:
        # preferred: already computed *_goodput_mbps in your pipeline
        mp = f"{prefix}_goodput_mbps"
        if mp in df.columns:
            df[mp] = to_num(df[mp])
            return

        recv = f"{prefix}_recv_bps"
        sent = f"{prefix}_sent_bps"
        if recv in df.columns or sent in df.columns:
            r = to_num(df[recv]) if recv in df.columns else pd.Series([np.nan] * len(df))
            s = to_num(df[sent]) if sent in df.columns else pd.Series([np.nan] * len(df))
            bps = r.fillna(s)
            df[f"{prefix}_goodput_mbps"] = bps / 1e6

    mk("tcp_dl")
    mk("tcp_ul")
    mk("under_load")
    return df


def add_phy_and_signal(df: pd.DataFrame) -> pd.DataFrame:
    if df.empty:
        return df
    df = df.copy()

    # PHY candidates based on your real CSV columns
    tx_cands = [
        "sta_before_tx_mbps", "sta_after_tx_mbps",
        "sta_tx_mbps", "link_tx_mbps",
        "after_sta_tx_mbps", "after_link_tx_mbps",
    ]
    rx_cands = [
        "sta_before_rx_mbps", "sta_after_rx_mbps",
        "sta_rx_mbps", "link_rx_mbps",
        "after_sta_rx_mbps", "after_link_rx_mbps",
    ]
    tx = choose_col(df, tx_cands)
    rx = choose_col(df, rx_cands)

    df["phy_tx_mbps"] = to_num(df[tx]) if tx else np.nan
    df["phy_rx_mbps"] = to_num(df[rx]) if rx else np.nan
    df["phy_rate_mbps"] = df[["phy_tx_mbps", "phy_rx_mbps"]].max(axis=1, skipna=True)

    # Signal candidates based on your extractor output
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

    # prefer measured_mbps (your file has it)
    mm = choose_col(df, ["measured_mbps", "throughput_mbps"])
    if mm:
        df["measured_mbps"] = to_num(df[mm])
    else:
        # fallback from bps if someone exports that
        recv = choose_col(df, ["recv_bps", "udp_recv_bps"])
        sent = choose_col(df, ["sent_bps", "udp_sent_bps"])
        r = to_num(df[recv]) if recv else pd.Series([np.nan] * len(df))
        s = to_num(df[sent]) if sent else pd.Series([np.nan] * len(df))
        df["measured_mbps"] = r.fillna(s) / 1e6

    lp = choose_col(df, ["lost_percent", "udp_lost_percent", "loss_percent"])
    jt = choose_col(df, ["jitter_ms", "udp_jitter_ms", "jitter"])
    df["loss_percent"] = to_num(df[lp]) if lp else np.nan
    df["jitter_ms"] = to_num(df[jt]) if jt else np.nan

    # validity handling (if present)
    if "valid_bool" in df.columns:
        df["valid_bool"] = df["valid_bool"].astype("boolean")
    elif "ok" in df.columns:
        df["valid_bool"] = df["ok"].astype("boolean")

    return df


def normalize_ping_samples(df: pd.DataFrame) -> pd.DataFrame:
    if df.empty:
        return df
    df = df.copy()
    if "band" in df.columns:
        df["band_norm"] = df["band"].apply(normalize_band)
    else:
        df["band_norm"] = None
    if "point" in df.columns:
        df["point_norm"] = df["point"].apply(normalize_point)
    else:
        df["point_norm"] = None
    df["scenario_key"] = scenario_key(df)
    if "rtt_ms" in df.columns:
        df["rtt_ms"] = to_num(df["rtt_ms"])
    return df


def normalize_stability_chunks(df: pd.DataFrame) -> pd.DataFrame:
    if df.empty:
        return df
    df = df.copy()
    if "band" in df.columns:
        df["band_norm"] = df["band"].apply(normalize_band)
    else:
        df["band_norm"] = None
    if "point" in df.columns:
        df["point_norm"] = df["point"].apply(normalize_point)
    else:
        df["point_norm"] = None
    df["scenario_key"] = scenario_key(df)

    if "chunk_id" in df.columns:
        df["chunk_idx"] = df["chunk_id"].astype(str).str.extract(r"(\d+)").astype(float)

    # throughput per chunk
    rc = choose_col(df, ["chunk_tp_mbps", "iperf_recv_bps", "iperf_sent_bps"])
    if rc == "chunk_tp_mbps":
        df["chunk_tp_mbps"] = to_num(df["chunk_tp_mbps"])
    elif rc in {"iperf_recv_bps", "iperf_sent_bps"}:
        bps = to_num(df[rc])
        df["chunk_tp_mbps"] = bps / 1e6
    else:
        df["chunk_tp_mbps"] = np.nan

    # p95 ping per chunk (server)
    pc = choose_col(df, ["chunk_ping_p95_ms", "ping_srv_ping_p95_ms", "ping_srv_ping_p99_ms"])
    df["chunk_ping_p95_ms"] = to_num(df[pc]) if pc else np.nan

    if "valid_bool" in df.columns:
        df["valid_bool"] = df["valid_bool"].astype("boolean")
    return df


# -----------------------------
# ECDF
# -----------------------------
def ecdf(vals: np.ndarray) -> Tuple[np.ndarray, np.ndarray]:
    v = np.asarray(vals, dtype=float)
    v = v[np.isfinite(v)]
    if v.size == 0:
        return np.array([]), np.array([])
    v.sort()
    y = np.arange(1, v.size + 1) / v.size
    return v, y


# -----------------------------
# Plotting (Comparative focus)
# -----------------------------
def plot_T1_signal_comparative(df: pd.DataFrame, out: Path) -> Optional[str]:
    d = df.copy()
    d = d[np.isfinite(d["signal_dbm"])]
    if d.empty:
        warn("T1 signal: no finite data")
        return None

    # optional validity filter
    if "valid_bool" in d.columns:
        d = d[d["valid_bool"] == True]
        if d.empty:
            warn("T1 signal: no valid runs")
            return None

    set_theme()
    fig, ax = plt.subplots(figsize=(10.5, 5.5))
    if HAVE_SEABORN:
        sns.violinplot(data=d, x="point_norm", y="signal_dbm", hue="band_norm", cut=0, inner="quartile", ax=ax)
    else:
        # fallback: boxplot grouped (distance-band)
        d["xk"] = d["point_norm"].astype(str) + " | " + d["band_norm"].astype(str)
        groups, labels = [], []
        for k, g in d.groupby("xk"):
            vals = g["signal_dbm"].dropna().values
            if vals.size:
                groups.append(vals)
                labels.append(k)
        if not groups:
            warn("T1 signal: no groups")
            return None
        ax.boxplot(groups, labels=labels, showfliers=True)
        ax.tick_params(axis="x", rotation=30)

    ax.set_title("T1: Signal (RSSI) — Comparative across bands (per distance)")
    ax.set_xlabel("Distance")
    ax.set_ylabel("Signal (dBm)")
    if HAVE_SEABORN:
        ax.legend(title="Band", loc="best")
    safe_save(fig, out / "T1_signal_violin__bands_by_distance.png")
    return "T1_signal_violin__bands_by_distance.png"


def plot_T1_phy_rate_comparative(df: pd.DataFrame, out: Path) -> Optional[str]:
    d = df.copy()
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
        sns.boxplot(data=d, x="point_norm", y="phy_rate_mbps", hue="band_norm", ax=ax)
    else:
        d["xk"] = d["point_norm"].astype(str) + " | " + d["band_norm"].astype(str)
        groups, labels = [], []
        for k, g in d.groupby("xk"):
            vals = g["phy_rate_mbps"].dropna().values
            if vals.size:
                groups.append(vals)
                labels.append(k)
        if not groups:
            warn("T1 phy: no groups")
            return None
        ax.boxplot(groups, labels=labels, showfliers=True)
        ax.tick_params(axis="x", rotation=30)

    ax.set_title("T1: PHY rate proxy — Comparative across bands (per distance)")
    ax.set_xlabel("Distance")
    ax.set_ylabel("PHY rate (Mbps)")
    if HAVE_SEABORN:
        ax.legend(title="Band", loc="best")
    safe_save(fig, out / "T1_phy_rate_box__bands_by_distance.png")
    return "T1_phy_rate_box__bands_by_distance.png"


def plot_T2_tcp_comparative(df: pd.DataFrame, out: Path) -> List[str]:
    outs: List[str] = []
    d = df.copy()
    if "valid_bool" in d.columns:
        d = d[d["valid_bool"] == True]
    if d.empty:
        warn("T2 tcp: no valid data")
        return outs

    # DL / UL separate comparative bar/box
    for direction in ("tcp_dl_goodput_mbps", "tcp_ul_goodput_mbps"):
        if direction not in d.columns:
            continue
        dd = d[np.isfinite(d[direction])]
        if dd.empty:
            continue

        set_theme()
        fig, ax = plt.subplots(figsize=(10.5, 5.5))
        if HAVE_SEABORN:
            sns.barplot(data=dd, x="point_norm", y=direction, hue="band_norm", estimator=np.median, errorbar=("ci", 95), ax=ax)
        else:
            # median per (distance, band)
            agg = dd.groupby(["point_norm", "band_norm"])[direction].median().reset_index()
            x = agg["point_norm"].unique().tolist()
            bands = ["2.4G", "5G", "6G"]
            width = 0.22
            xi = np.arange(len(x))
            for i, b in enumerate(bands):
                gg = agg[agg["band_norm"] == b].set_index("point_norm")[direction].reindex(x)
                ax.bar(xi + (i-1)*width, gg.values, width=width, label=b)
            ax.set_xticks(xi, x)

        ttl = "DL" if "dl" in direction else "UL"
        ax.set_title(f"T2: TCP {ttl} Goodput — Comparative across bands (per distance)")
        ax.set_xlabel("Distance")
        ax.set_ylabel("Goodput (Mbps)")
        ax.legend(title="Band", loc="best")
        fn = f"T2_tcp_{ttl}_bar__bands_by_distance.png"
        safe_save(fig, out / fn)
        outs.append(fn)

    # Efficiency: TCP / PHY
    if "phy_rate_mbps" in d.columns:
        for direction in ("tcp_dl_goodput_mbps", "tcp_ul_goodput_mbps"):
            if direction not in d.columns:
                continue
            dd = d[np.isfinite(d[direction]) & np.isfinite(d["phy_rate_mbps"]) & (d["phy_rate_mbps"] > 0)]
            if dd.empty:
                continue
            dd = dd.copy()
            dd["efficiency"] = dd[direction] / dd["phy_rate_mbps"]

            set_theme()
            fig, ax = plt.subplots(figsize=(10.5, 5.5))
            if HAVE_SEABORN:
                sns.boxplot(data=dd, x="point_norm", y="efficiency", hue="band_norm", ax=ax)
            else:
                dd["xk"] = dd["point_norm"].astype(str) + " | " + dd["band_norm"].astype(str)
                groups, labels = [], []
                for k, g in dd.groupby("xk"):
                    vals = g["efficiency"].dropna().values
                    if vals.size:
                        groups.append(vals); labels.append(k)
                ax.boxplot(groups, labels=labels)
                ax.tick_params(axis="x", rotation=30)

            ttl = "DL" if "dl" in direction else "UL"
            ax.set_title(f"T2: TCP {ttl} Efficiency (Goodput/PHY) — Comparative")
            ax.set_xlabel("Distance")
            ax.set_ylabel("Efficiency (ratio)")
            if HAVE_SEABORN:
                ax.legend(title="Band", loc="best")
            fn = f"T2_tcp_{ttl}_efficiency_box__bands_by_distance.png"
            safe_save(fig, out / fn)
            outs.append(fn)

    return outs


def plot_T3_udp_comparative(df_udp: pd.DataFrame, out: Path) -> List[str]:
    outs: List[str] = []
    if df_udp.empty:
        return outs

    d = df_udp.copy()
    if "valid_bool" in d.columns:
        d = d[d["valid_bool"] == True]

    d = d[np.isfinite(d["offered_mbps"]) & np.isfinite(d["measured_mbps"])]
    if d.empty:
        warn("T3 udp: no finite data")
        return outs

    # Comparative curves per distance: one figure per metric, facet by distance (or separate files)
    metrics = [
        ("measured_mbps", "Measured throughput (Mbps)", "T3_udp_throughput__bands_overlay"),
        ("loss_percent", "Loss (%)", "T3_udp_loss__bands_overlay"),
        ("jitter_ms", "Jitter (ms)", "T3_udp_jitter__bands_overlay"),
    ]

    for col, ylabel, basefn in metrics:
        if col not in d.columns or not d[col].notna().any():
            continue

        # aggregate median at each offered_mbps per band and distance
        agg = (
            d.groupby(["point_norm", "band_norm", "offered_mbps"])[col]
            .median()
            .reset_index()
            .sort_values(["point_norm", "band_norm", "offered_mbps"])
        )
        if agg.empty:
            continue

        for dist, gdist in agg.groupby("point_norm"):
            set_theme()
            fig, ax = plt.subplots(figsize=(9.5, 5.5))
            if HAVE_SEABORN:
                sns.lineplot(data=gdist, x="offered_mbps", y=col, hue="band_norm", marker="o", ax=ax)
            else:
                for b, gb in gdist.groupby("band_norm"):
                    ax.plot(gb["offered_mbps"], gb[col], marker="o", label=str(b))

            ax.set_title(f"T3: {ylabel} vs Offered load — {dist} (bands overlay)")
            ax.set_xlabel("Offered UDP rate (Mbps)")
            ax.set_ylabel(ylabel)
            ax.legend(title="Band", loc="best")
            fn = f"{basefn}__distance_{dist}.png"
            safe_save(fig, out / fn)
            outs.append(fn)

    return outs


def plot_T4_latency_cdf_comparative(df_ping: pd.DataFrame, out: Path) -> List[str]:
    outs: List[str] = []
    if df_ping.empty:
        return outs
    if "phase" not in df_ping.columns or "rtt_ms" not in df_ping.columns:
        return outs

    d = df_ping.copy()
    d = d[np.isfinite(d["rtt_ms"])]
    if d.empty:
        warn("T4 ping: no finite samples")
        return outs

    # We want comparative: bands overlay, per distance; linestyle = phase
    phases = [p for p in ["baseline_to_server", "under_load_to_server"] if (d["phase"] == p).any()]
    if not phases:
        warn("T4 ping: phases not found")
        return outs

    for dist, gdist in d.groupby("point_norm"):
        set_theme()
        fig, ax = plt.subplots(figsize=(9.5, 5.8))

        for band, gband in gdist.groupby("band_norm"):
            for ph in phases:
                vals = gband.loc[gband["phase"] == ph, "rtt_ms"].values
                xs, ys = ecdf(vals)
                if xs.size == 0:
                    continue
                # linestyle encodes phase
                ls = "-" if ph == "baseline_to_server" else "--"
                ax.plot(xs, ys, linestyle=ls, label=f"{band} | {ph}")

        ax.set_title(f"T4: RTT CDF — bands overlay, baseline vs under-load (distance={dist})")
        ax.set_xlabel("RTT (ms)")
        ax.set_ylabel("CDF")
        ax.legend(loc="lower right", fontsize=10)
        fn = f"T4_rtt_cdf__bands_overlay__distance_{dist}.png"
        safe_save(fig, out / fn)
        outs.append(fn)

    return outs


def plot_T5_bufferbloat_comparative(df: pd.DataFrame, out: Path) -> Optional[str]:
    d = df.copy()
    if "valid_bool" in d.columns:
        d = d[d["valid_bool"] == True]

    # throughput under load
    tp = "under_load_goodput_mbps" if "under_load_goodput_mbps" in d.columns else None
    rtt = choose_col(d, ["ping_ul_srv_ping_p95_ms", "ping_ul_srv_ping_p99_ms", "ping_ul_srv_ping_p90_ms"])
    if not tp or not rtt:
        warn("T5 bufferbloat: missing tp/rtt columns")
        return None

    d[tp] = to_num(d[tp])
    d[rtt] = to_num(d[rtt])
    d = d[np.isfinite(d[tp]) & np.isfinite(d[rtt])]
    if d.empty:
        warn("T5 bufferbloat: no finite points")
        return None

    set_theme()
    fig, ax = plt.subplots(figsize=(9.2, 5.8))
    if HAVE_SEABORN:
        sns.scatterplot(data=d, x=tp, y=rtt, hue="band_norm", style="point_norm", ax=ax)
    else:
        for (b, dist), g in d.groupby(["band_norm", "point_norm"]):
            ax.scatter(g[tp], g[rtt], label=f"{b}-{dist}", alpha=0.9)

    ax.set_title("T5: Bufferbloat indicator — RTT(p95) vs Throughput under load (comparative)")
    ax.set_xlabel("Throughput under load (Mbps)")
    ax.set_ylabel(f"RTT under load (ms) [{rtt}]")
    ax.legend(loc="best", fontsize=10)
    fn = "T5_rtt_vs_throughput__bands_and_distance.png"
    safe_save(fig, out / fn)
    return fn


def plot_T8_stability_aggregate(df_chunks: pd.DataFrame, out: Path) -> List[str]:
    outs: List[str] = []
    if df_chunks.empty:
        return outs

    d = df_chunks.copy()
    # Keep invalid too for visibility, but stats use valid
    if "chunk_idx" not in d.columns or "chunk_tp_mbps" not in d.columns:
        warn("T8 stability: missing chunk_idx or chunk_tp_mbps")
        return outs

    d["chunk_idx"] = to_num(d["chunk_idx"])
    d["chunk_tp_mbps"] = to_num(d["chunk_tp_mbps"])
    d = d[np.isfinite(d["chunk_idx"])]

    # 1) Aggregate across runs: per (band, distance) median and IQR vs chunk index
    if d["chunk_tp_mbps"].notna().any():
        valid = d[d["valid_bool"] == True] if "valid_bool" in d.columns else d.copy()
        valid = valid[np.isfinite(valid["chunk_tp_mbps"])]
        if not valid.empty:
            agg = (
                valid.groupby(["band_norm", "point_norm", "chunk_idx"])["chunk_tp_mbps"]
                .agg(p50=lambda x: np.nanmedian(x), p25=lambda x: np.nanpercentile(x, 25), p75=lambda x: np.nanpercentile(x, 75))
                .reset_index()
                .sort_values(["point_norm", "band_norm", "chunk_idx"])
            )

            for dist, gdist in agg.groupby("point_norm"):
                set_theme()
                fig, ax = plt.subplots(figsize=(10.5, 5.5))
                for band, gb in gdist.groupby("band_norm"):
                    ax.plot(gb["chunk_idx"], gb["p50"], label=str(band))
                    # shaded IQR
                    ax.fill_between(gb["chunk_idx"].values, gb["p25"].values, gb["p75"].values, alpha=0.2)
                ax.set_title(f"T8: Stability throughput vs time — bands overlay (distance={dist})")
                ax.set_xlabel("Chunk index")
                ax.set_ylabel("Throughput (Mbps) [median + IQR]")
                ax.legend(title="Band", loc="best")
                fn = f"T8_tp_timeseries__bands_overlay__distance_{dist}.png"
                safe_save(fig, out / fn)
                outs.append(fn)

    # 2) Aggregate RTT(p95) similarly if available
    if "chunk_ping_p95_ms" in d.columns and d["chunk_ping_p95_ms"].notna().any():
        valid = d[d["valid_bool"] == True] if "valid_bool" in d.columns else d.copy()
        valid["chunk_ping_p95_ms"] = to_num(valid["chunk_ping_p95_ms"])
        valid = valid[np.isfinite(valid["chunk_ping_p95_ms"]) & np.isfinite(valid["chunk_idx"])]
        if not valid.empty:
            agg = (
                valid.groupby(["band_norm", "point_norm", "chunk_idx"])["chunk_ping_p95_ms"]
                .agg(p50=lambda x: np.nanmedian(x), p25=lambda x: np.nanpercentile(x, 25), p75=lambda x: np.nanpercentile(x, 75))
                .reset_index()
                .sort_values(["point_norm", "band_norm", "chunk_idx"])
            )

            for dist, gdist in agg.groupby("point_norm"):
                set_theme()
                fig, ax = plt.subplots(figsize=(10.5, 5.5))
                for band, gb in gdist.groupby("band_norm"):
                    ax.plot(gb["chunk_idx"], gb["p50"], label=str(band))
                    ax.fill_between(gb["chunk_idx"].values, gb["p25"].values, gb["p75"].values, alpha=0.2)
                ax.set_title(f"T8: Stability RTT(p95) vs time — bands overlay (distance={dist})")
                ax.set_xlabel("Chunk index")
                ax.set_ylabel("RTT p95 (ms) [median + IQR]")
                ax.legend(title="Band", loc="best")
                fn = f"T8_rtt_p95_timeseries__bands_overlay__distance_{dist}.png"
                safe_save(fig, out / fn)
                outs.append(fn)

    return outs


def plot_validity_comparative(df_base: pd.DataFrame, df_chunks: pd.DataFrame, out: Path) -> List[str]:
    outs: List[str] = []

    # Baseline validity ratio per (distance, band)
    if not df_base.empty and "valid_bool" in df_base.columns:
        d = df_base.copy()
        d["valid_bool"] = d["valid_bool"].astype("boolean")
        agg = d.groupby(["point_norm", "band_norm"])["valid_bool"].agg(
            valid=lambda s: int((s == True).sum()), total="count"
        ).reset_index()
        agg["valid_ratio"] = agg["valid"] / agg["total"]

        set_theme()
        fig, ax = plt.subplots(figsize=(10.5, 5.5))
        if HAVE_SEABORN:
            sns.barplot(data=agg, x="point_norm", y="valid_ratio", hue="band_norm", ax=ax)
        else:
            pts = agg["point_norm"].unique().tolist()
            bands = ["2.4G", "5G", "6G"]
            width = 0.22
            xi = np.arange(len(pts))
            for i, b in enumerate(bands):
                gg = agg[agg["band_norm"] == b].set_index("point_norm")["valid_ratio"].reindex(pts)
                ax.bar(xi + (i-1)*width, gg.values, width=width, label=b)
            ax.set_xticks(xi, pts)
        ax.set_title("Validity ratio — Baseline runs (comparative)")
        ax.set_xlabel("Distance")
        ax.set_ylabel("Valid / Total")
        ax.legend(title="Band", loc="best")
        fn = "Validity_baseline__bands_by_distance.png"
        safe_save(fig, out / fn)
        outs.append(fn)

    # Stability validity ratio per (distance, band)
    if not df_chunks.empty and "valid_bool" in df_chunks.columns:
        d = df_chunks.copy()
        d["valid_bool"] = d["valid_bool"].astype("boolean")
        agg = d.groupby(["point_norm", "band_norm"])["valid_bool"].agg(
            valid=lambda s: int((s == True).sum()), total="count"
        ).reset_index()
        agg["valid_ratio"] = agg["valid"] / agg["total"]

        set_theme()
        fig, ax = plt.subplots(figsize=(10.5, 5.5))
        if HAVE_SEABORN:
            sns.barplot(data=agg, x="point_norm", y="valid_ratio", hue="band_norm", ax=ax)
        else:
            pts = agg["point_norm"].unique().tolist()
            bands = ["2.4G", "5G", "6G"]
            width = 0.22
            xi = np.arange(len(pts))
            for i, b in enumerate(bands):
                gg = agg[agg["band_norm"] == b].set_index("point_norm")["valid_ratio"].reindex(pts)
                ax.bar(xi + (i-1)*width, gg.values, width=width, label=b)
            ax.set_xticks(xi, pts)
        ax.set_title("Validity ratio — Stability chunks (comparative)")
        ax.set_xlabel("Distance")
        ax.set_ylabel("Valid / Total")
        ax.legend(title="Band", loc="best")
        fn = "Validity_stability__bands_by_distance.png"
        safe_save(fig, out / fn)
        outs.append(fn)

    return outs


# -----------------------------
# Tables (thesis-friendly)
# -----------------------------
def write_tables(df_base: pd.DataFrame, df_udp: pd.DataFrame, df_chunks: pd.DataFrame, out: Path) -> Dict[str, str]:
    outputs: Dict[str, str] = {}

    # Baseline summary per (band, distance)
    if not df_base.empty:
        d = df_base.copy()
        if "valid_bool" in d.columns:
            d = d[d["valid_bool"] == True]
        cols = []
        for c in ["signal_dbm", "phy_rate_mbps", "tcp_dl_goodput_mbps", "tcp_ul_goodput_mbps", "under_load_goodput_mbps"]:
            if c in d.columns:
                cols.append(c)
        # baseline RTT percentiles if present
        for c in ["ping_base_ping_p50_ms", "ping_base_ping_p95_ms", "ping_base_ping_p99_ms",
                  "ping_ul_srv_ping_p50_ms", "ping_ul_srv_ping_p95_ms", "ping_ul_srv_ping_p99_ms"]:
            if c in d.columns:
                d[c] = to_num(d[c])
                cols.append(c)
        if cols:
            tbl = d.groupby(["band_norm", "point_norm"])[cols].agg(["mean", "std", "count"]).reset_index()
            p = out / "table_baseline_summary__by_band_distance.csv"
            tbl.to_csv(p, index=False)
            outputs["baseline_summary_by_band_distance"] = str(p)

    # UDP median curves table
    if not df_udp.empty:
        d = df_udp.copy()
        if "valid_bool" in d.columns:
            d = d[d["valid_bool"] == True]
        d = d[np.isfinite(d["offered_mbps"])]
        fields = [c for c in ["measured_mbps", "loss_percent", "jitter_ms"] if c in d.columns]
        if fields:
            tbl = d.groupby(["band_norm", "point_norm", "offered_mbps"])[fields].median().reset_index()
            p = out / "table_udp_median__by_band_distance_offered.csv"
            tbl.to_csv(p, index=False)
            outputs["udp_median_by_band_distance_offered"] = str(p)

    # Stability chunk aggregates
    if not df_chunks.empty:
        d = df_chunks.copy()
        if "valid_bool" in d.columns:
            d = d[d["valid_bool"] == True]
        fields = [c for c in ["chunk_tp_mbps", "chunk_ping_p95_ms"] if c in d.columns]
        if fields:
            tbl = d.groupby(["band_norm", "point_norm"])[fields].agg(["mean", "std", "count"]).reset_index()
            p = out / "table_stability_summary__by_band_distance.csv"
            tbl.to_csv(p, index=False)
            outputs["stability_summary_by_band_distance"] = str(p)

    return outputs


# -----------------------------
# Main
# -----------------------------
def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--ap", "--ap-name", dest="ap", required=True, help="AP name (e.g., u7pro)")
    parser.add_argument("--scenario", default=DEFAULT_SCENARIO, help=f"Scenario (default: {DEFAULT_SCENARIO})")
    parser.add_argument("--proj-root", default=str(DEFAULT_PROJ_ROOT), help=f"Project root (default: {DEFAULT_PROJ_ROOT})")
    parser.add_argument("--input-dir", default="", help="Optional: summary_... folder path. If empty, auto-detect latest.")
    parser.add_argument("--out", default="", help="Output folder name under results/<scenario>/<ap>/ (default auto)")
    parser.add_argument("--no-plots", action="store_true", help="Only tables")
    args = parser.parse_args()

    proj_root = Path(args.proj_root).expanduser().resolve()
    scenario = args.scenario
    ap_name = args.ap

    # input dir
    if args.input_dir:
        in_dir = Path(args.input_dir).expanduser().resolve()
    else:
        in_dir = find_latest_summary_dir(proj_root, scenario, ap_name)
        if in_dir is None:
            raise SystemExit(f"Could not find any summary_* under {proj_root / 'results' / scenario / ap_name}")

    # output dir
    out_name = args.out.strip() if args.out.strip() else f"thesis_artifacts_{utc_stamp()}"
    out_dir = proj_root / "results" / scenario / ap_name / out_name
    fig_dir = out_dir / "figures"
    tbl_dir = out_dir / "tables"
    ensure_dir(fig_dir)
    ensure_dir(tbl_dir)

    # read inputs
    df_base = read_csv(in_dir / "baseline_runs.csv")
    df_ping = read_csv(in_dir / "baseline_ping_samples.csv")
    df_udp = read_csv(in_dir / "baseline_udp_long.csv")
    df_chunks = read_csv(in_dir / "stability_chunks.csv")
    df_warn = read_csv(in_dir / "warnings.csv")

    # normalize/derive
    df_base = add_common(df_base)
    df_base = add_tcp_goodput(df_base)
    df_base = add_phy_and_signal(df_base)

    df_udp = normalize_udp_long(df_udp)
    df_ping = normalize_ping_samples(df_ping)
    df_chunks = normalize_stability_chunks(df_chunks)

        # -----------------------------
    # Progress-aware execution
    # -----------------------------
    tasks = []

    # 1) Tables
    tasks.append(("Write tables", lambda: write_tables(df_base, df_udp, df_chunks, tbl_dir)))

    # 2) Plots
    if not args.no_plots:
        tasks.append(("T1 signal", lambda: plot_T1_signal_comparative(df_base, fig_dir)))
        tasks.append(("T1 PHY rate", lambda: plot_T1_phy_rate_comparative(df_base, fig_dir)))

        tasks.append(("T2 TCP comparative", lambda: plot_T2_tcp_comparative(df_base, fig_dir)))
        tasks.append(("T3 UDP comparative", lambda: plot_T3_udp_comparative(df_udp, fig_dir)))
        tasks.append(("T4 RTT CDF comparative", lambda: plot_T4_latency_cdf_comparative(df_ping, fig_dir)))

        tasks.append(("T5 bufferbloat", lambda: plot_T5_bufferbloat_comparative(df_base, fig_dir)))
        tasks.append(("T8 stability aggregate", lambda: plot_T8_stability_aggregate(df_chunks, fig_dir)))
        tasks.append(("Validity comparative", lambda: plot_validity_comparative(df_base, df_chunks, fig_dir)))

    prog = Progress(total=len(tasks))

    table_outputs: Dict[str, str] = {}
    plots: List[str] = []
    errors: List[str] = []

    for label, fn in tasks:
        try:
            res = fn()

            # --- normalize outputs & decide OK/SKIP ---
            if isinstance(res, dict):
                # tables
                table_outputs.update(res)
                prog.step(label, "OK")

            elif isinstance(res, list):
                # plot suites returning list of filenames
                if len(res) == 0:
                    prog.step(label, "SKIP")
                else:
                    plots.extend([str(x) for x in res])
                    prog.step(label, "OK")

            elif isinstance(res, str):
                # single plot filename or None-like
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
        "input_dir": str(in_dir),
        "output_dir": str(out_dir),
        "seaborn_enabled": HAVE_SEABORN,
        "tables": table_outputs,
        "plots": plots,
        "row_counts": {
            "baseline_runs": int(len(df_base)) if not df_base.empty else 0,
            "baseline_ping_samples": int(len(df_ping)) if not df_ping.empty else 0,
            "baseline_udp_long": int(len(df_udp)) if not df_udp.empty else 0,
            "stability_chunks": int(len(df_chunks)) if not df_chunks.empty else 0,
            "warnings": int(len(df_warn)) if not df_warn.empty else 0,
        },
        "notes": [
            "This generator focuses on comparative multi-band plots (bands overlay).",
            "If a plot is missing, it usually means required columns were absent or had no finite values."
        ],
    }
    (out_dir / "report_manifest.json").write_text(json.dumps(manifest, indent=2, ensure_ascii=False), encoding="utf-8")

    print(f"OK: written to {out_dir}")
    print(f"Input summary dir: {in_dir}")
    print(f"Seaborn: {HAVE_SEABORN}")
    print("Figures:", len(plots))
    print("Tables :", len(table_outputs))


if __name__ == "__main__":
    main()
