#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
============================================================
Stability-Only Plot Generator (Single-AP) + Baseline RTT Compare
============================================================

Generate publication-ready stability analysis artifacts (figures + tables)
from preprocessed stability CSV files for one AP.

Default stability input directory:
  /home/lord/projet-ter/results/single-ap/<ap>/stability

Default baseline input directory:
  /home/lord/projet-ter/results/single-ap/<ap>/baseline

Default output directory:
  /home/lord/projet-ter/results/single-ap/<ap>/stability/artifacts

Expected stability input files:
  - stability_chunks.csv
  - stability_run_summary.csv
  - stability_rtt_timeseries.csv
Optional:
  - warnings.csv

Expected baseline input files (optional for S6):
  - baseline_ping_samples.csv
Optional:
  - baseline_runs.csv
  - baseline_udp_long.csv

Generated outputs:
  <output_dir>/figures/
    - S1_tp_timeseries__bands_overlay__distance_<near|mid|far>.png
    - S2_rtt_p95_timeseries__bands_overlay__distance_<near|mid|far>.png
    - S3_run_throughput_bar__bands_by_distance.png
    - S3_run_latency_bar__bands_by_distance.png
    - S4_rtt_cdf__bands_overlay__distance_<near|mid|far>.png
    - S5_validity_stability__bands_by_distance.png
    - S6_rtt_distribution_baseline_vs_load__distance_<near|mid|far>.png

  <output_dir>/tables/
    - table_stability_chunks_summary__by_band_distance.csv
    - table_stability_runs_summary__by_band_distance.csv
    - table_stability_rtt_summary__by_band_distance.csv

  <output_dir>/report_manifest.json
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

# Optional seaborn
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
    """
    Robust normalization to nullable boolean.
    Keeps missing-like tokens as <NA>, not False.
    """
    if df.empty or col not in df.columns:
        return df
    df = df.copy()
    s = df[col]

    if pd.api.types.is_bool_dtype(s) or str(s.dtype) == "boolean":
        df[col] = s.astype("boolean")
        return df

    s_str = s.astype(str).str.strip().str.lower()
    na_tokens = {"", "nan", "none", "null", "na", "<na>"}
    s_str = s_str.mask(s_str.isin(na_tokens), pd.NA)

    mapping = {
        "true": True, "1": True, "yes": True, "y": True, "ok": True, "pass": True, "passed": True, "success": True,
        "false": False, "0": False, "no": False, "n": False, "fail": False, "failed": False, "invalid": False, "error": False,
    }
    df[col] = s_str.map(mapping).astype("boolean")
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


def ecdf(vals: np.ndarray) -> Tuple[np.ndarray, np.ndarray]:
    v = np.asarray(vals, dtype=float)
    v = v[np.isfinite(v)]
    if v.size == 0:
        return np.array([]), np.array([])
    v.sort()
    y = np.arange(1, v.size + 1) / v.size
    return v, y


# -----------------------------
# Normalization / derivation
# -----------------------------
def normalize_chunks(df: pd.DataFrame) -> pd.DataFrame:
    if df.empty:
        return df
    d = df.copy()

    d["band_norm"] = d["band"].apply(normalize_band) if "band" in d.columns else None
    d["point_norm"] = d["point"].apply(normalize_point) if "point" in d.columns else None
    d["scenario_key"] = scenario_key(d)

    # chunk index
    if "chunk_idx" in d.columns:
        d["chunk_idx"] = to_num(d["chunk_idx"])
    elif "chunk_id" in d.columns:
        d["chunk_idx"] = to_num(d["chunk_id"].astype(str).str.extract(r"(\d+)")[0])
    elif "idx_chunk_id" in d.columns:
        d["chunk_idx"] = to_num(d["idx_chunk_id"].astype(str).str.extract(r"(\d+)")[0])
    else:
        d["chunk_idx"] = np.nan

    # throughput per chunk
    tp_col = choose_col(d, ["chunk_tp_mbps", "iperf_recv_bps", "iperf_sent_bps"])
    if tp_col == "chunk_tp_mbps":
        d["chunk_tp_mbps"] = to_num(d["chunk_tp_mbps"])
    elif tp_col in {"iperf_recv_bps", "iperf_sent_bps"}:
        d["chunk_tp_mbps"] = to_num(d[tp_col]) / 1e6
    else:
        d["chunk_tp_mbps"] = np.nan

    # RTT p95 per chunk: support correct + legacy names
    p95_col = choose_col(
        d,
        [
            "chunk_ping_p95_ms",
            "ping_srv_p95_ms",
            "ping_srv_p99_ms",
            "ping_srv_ping_p95_ms",  # compatibility
            "ping_srv_ping_p99_ms",  # compatibility
        ],
    )
    d["chunk_ping_p95_ms"] = to_num(d[p95_col]) if p95_col else np.nan

    # validity
    if "valid_bool" not in d.columns:
        ok_col = choose_col(d, ["ok", "iperf_ok"])
        if ok_col:
            d["valid_bool"] = d[ok_col]

    d = normalize_valid_col(d, "valid_bool")

    # fallback validity from iperf_ok/ok
    if "valid_bool" in d.columns:
        ok_col = choose_col(d, ["iperf_ok", "ok"])
        if ok_col:
            ok_bool = normalize_valid_col(d[[ok_col]].rename(columns={ok_col: "tmp"}), "tmp")["tmp"]
            d["valid_bool"] = d["valid_bool"].where(d["valid_bool"].notna(), ok_bool)

    return d


def normalize_run_summary(df: pd.DataFrame) -> pd.DataFrame:
    if df.empty:
        return df
    d = df.copy()

    d["band_norm"] = d["band"].apply(normalize_band) if "band" in d.columns else None
    d["point_norm"] = d["point"].apply(normalize_point) if "point" in d.columns else None
    d["scenario_key"] = scenario_key(d)

    for c in [
        "chunks_total", "chunks_valid_for_stats",
        "throughput_mean_mbps", "throughput_p50_mbps", "throughput_p95_mbps",
        "ping_srv_p95_mean_ms", "ping_srv_p95_p95_ms",
        "rtt_ts_rtt_samples_n", "rtt_ts_rtt_p50_ms", "rtt_ts_rtt_p95_ms", "rtt_ts_rtt_p99_ms",
    ]:
        if c in d.columns:
            d[c] = to_num(d[c])

    return d


def normalize_rtt_timeseries(df: pd.DataFrame) -> pd.DataFrame:
    if df.empty:
        return df
    d = df.copy()

    d["band_norm"] = d["band"].apply(normalize_band) if "band" in d.columns else None
    d["point_norm"] = d["point"].apply(normalize_point) if "point" in d.columns else None
    d["scenario_key"] = scenario_key(d)

    if "seq" in d.columns:
        d["seq"] = to_num(d["seq"])
    if "rtt_ms" in d.columns:
        d["rtt_ms"] = to_num(d["rtt_ms"])

    return d


def normalize_baseline_ping_samples(df: pd.DataFrame) -> pd.DataFrame:
    if df.empty:
        return df
    d = df.copy()

    d["band_norm"] = d["band"].apply(normalize_band) if "band" in d.columns else None
    d["point_norm"] = d["point"].apply(normalize_point) if "point" in d.columns else None
    d["scenario_key"] = scenario_key(d)

    if "rtt_ms" in d.columns:
        d["rtt_ms"] = to_num(d["rtt_ms"])
    else:
        d["rtt_ms"] = np.nan

    if "phase" not in d.columns:
        d["phase"] = None

    return d


# -----------------------------
# Stability plots
# -----------------------------
def plot_S1_chunk_throughput_timeseries(df_chunks: pd.DataFrame, out: Path) -> List[str]:
    outs: List[str] = []
    if df_chunks.empty:
        return outs

    d = df_chunks.copy()
    d = d[d["band_norm"].isin(BAND_ORDER) & d["point_norm"].isin(POINT_ORDER)]
    d = d[np.isfinite(d["chunk_idx"]) & np.isfinite(d["chunk_tp_mbps"])]

    if "valid_bool" in d.columns:
        d = d[d["valid_bool"] == True]  # noqa: E712

    if d.empty:
        warn("S1 throughput timeseries: no valid finite data")
        return outs

    agg = (
        d.groupby(["point_norm", "band_norm", "chunk_idx"], observed=False)["chunk_tp_mbps"]
        .agg(
            p50=lambda x: np.nanmedian(x),
            p25=lambda x: np.nanpercentile(x, 25),
            p75=lambda x: np.nanpercentile(x, 75),
        )
        .reset_index()
        .sort_values(["point_norm", "band_norm", "chunk_idx"])
    )

    for dist in POINT_ORDER:
        gdist = agg[agg["point_norm"] == dist]
        if gdist.empty:
            continue

        set_theme()
        fig, ax = plt.subplots(figsize=(10.5, 5.6))
        for b in BAND_ORDER:
            gb = gdist[gdist["band_norm"] == b]
            if gb.empty:
                continue
            ax.plot(gb["chunk_idx"], gb["p50"], label=b)
            ax.fill_between(gb["chunk_idx"].values, gb["p25"].values, gb["p75"].values, alpha=0.2)

        ax.set_title(f"S1: Stability throughput vs time — bands overlay (distance={dist})")
        ax.set_xlabel("Chunk index")
        ax.set_ylabel("Throughput (Mbps) [median + IQR]")
        ax.legend(title="Band", loc="best")
        fn = f"S1_tp_timeseries__bands_overlay__distance_{dist}.png"
        safe_save(fig, out / fn)
        outs.append(fn)

    return outs


def plot_S2_chunk_rtt_p95_timeseries(df_chunks: pd.DataFrame, out: Path) -> List[str]:
    outs: List[str] = []
    if df_chunks.empty or "chunk_ping_p95_ms" not in df_chunks.columns:
        return outs

    d = df_chunks.copy()
    d = d[d["band_norm"].isin(BAND_ORDER) & d["point_norm"].isin(POINT_ORDER)]
    d = d[np.isfinite(d["chunk_idx"]) & np.isfinite(d["chunk_ping_p95_ms"])]

    if "valid_bool" in d.columns:
        d = d[d["valid_bool"] == True]  # noqa: E712

    if d.empty:
        warn("S2 RTT p95 timeseries: no valid finite data")
        return outs

    agg = (
        d.groupby(["point_norm", "band_norm", "chunk_idx"], observed=False)["chunk_ping_p95_ms"]
        .agg(
            p50=lambda x: np.nanmedian(x),
            p25=lambda x: np.nanpercentile(x, 25),
            p75=lambda x: np.nanpercentile(x, 75),
        )
        .reset_index()
        .sort_values(["point_norm", "band_norm", "chunk_idx"])
    )

    for dist in POINT_ORDER:
        gdist = agg[agg["point_norm"] == dist]
        if gdist.empty:
            continue

        set_theme()
        fig, ax = plt.subplots(figsize=(10.5, 5.6))
        for b in BAND_ORDER:
            gb = gdist[gdist["band_norm"] == b]
            if gb.empty:
                continue
            ax.plot(gb["chunk_idx"], gb["p50"], label=b)
            ax.fill_between(gb["chunk_idx"].values, gb["p25"].values, gb["p75"].values, alpha=0.2)

        ax.set_title(f"S2: Stability RTT(p95) vs time — bands overlay (distance={dist})")
        ax.set_xlabel("Chunk index")
        ax.set_ylabel("RTT p95 (ms) [median + IQR]")
        ax.legend(title="Band", loc="best")
        fn = f"S2_rtt_p95_timeseries__bands_overlay__distance_{dist}.png"
        safe_save(fig, out / fn)
        outs.append(fn)

    return outs


def plot_S3_run_summary_bars(df_runs: pd.DataFrame, out: Path) -> List[str]:
    outs: List[str] = []
    if df_runs.empty:
        return outs

    d = df_runs.copy()
    d = d[d["band_norm"].isin(BAND_ORDER) & d["point_norm"].isin(POINT_ORDER)]
    if d.empty:
        return outs

    # Throughput bar
    tp_col = choose_col(d, ["throughput_p50_mbps", "throughput_mean_mbps", "throughput_p95_mbps"])
    if tp_col and d[tp_col].notna().any():
        set_theme()
        fig, ax = plt.subplots(figsize=(10.5, 5.5))
        if HAVE_SEABORN:
            sns.barplot(
                data=d, x="point_norm", y=tp_col, hue="band_norm",
                estimator=np.median, errorbar=None, ax=ax,
                order=POINT_ORDER, hue_order=BAND_ORDER,
            )
        else:
            agg = d.groupby(["point_norm", "band_norm"], observed=False)[tp_col].median().reset_index()
            xi = np.arange(len(POINT_ORDER))
            w = 0.22
            for i, b in enumerate(BAND_ORDER):
                y = agg[agg["band_norm"] == b].set_index("point_norm")[tp_col].reindex(POINT_ORDER)
                ax.bar(xi + (i - 1) * w, y.values, width=w, label=b)
            ax.set_xticks(xi, POINT_ORDER)

        ax.set_title("S3: Stability throughput summary — comparative")
        ax.set_xlabel("Distance")
        ax.set_ylabel(f"{tp_col} (Mbps)")
        ax.legend(title="Band", loc="best")
        fn = "S3_run_throughput_bar__bands_by_distance.png"
        safe_save(fig, out / fn)
        outs.append(fn)

    # RTT bar
    rtt_col = choose_col(d, ["ping_srv_p95_mean_ms", "ping_srv_p95_p95_ms", "rtt_ts_rtt_p95_ms", "rtt_ts_rtt_p99_ms"])
    if rtt_col and d[rtt_col].notna().any():
        set_theme()
        fig, ax = plt.subplots(figsize=(10.5, 5.5))
        if HAVE_SEABORN:
            sns.barplot(
                data=d, x="point_norm", y=rtt_col, hue="band_norm",
                estimator=np.median, errorbar=None, ax=ax,
                order=POINT_ORDER, hue_order=BAND_ORDER,
            )
        else:
            agg = d.groupby(["point_norm", "band_norm"], observed=False)[rtt_col].median().reset_index()
            xi = np.arange(len(POINT_ORDER))
            w = 0.22
            for i, b in enumerate(BAND_ORDER):
                y = agg[agg["band_norm"] == b].set_index("point_norm")[rtt_col].reindex(POINT_ORDER)
                ax.bar(xi + (i - 1) * w, y.values, width=w, label=b)
            ax.set_xticks(xi, POINT_ORDER)

        ax.set_title("S3: Stability latency summary — comparative")
        ax.set_xlabel("Distance")
        ax.set_ylabel(f"{rtt_col} (ms)")
        ax.legend(title="Band", loc="best")
        fn = "S3_run_latency_bar__bands_by_distance.png"
        safe_save(fig, out / fn)
        outs.append(fn)

    return outs


def plot_S4_rtt_cdf_from_timeseries(df_rtt: pd.DataFrame, out: Path) -> List[str]:
    outs: List[str] = []
    if df_rtt.empty or "rtt_ms" not in df_rtt.columns:
        return outs

    d = df_rtt.copy()
    d = d[d["band_norm"].isin(BAND_ORDER) & d["point_norm"].isin(POINT_ORDER)]
    d = d[np.isfinite(d["rtt_ms"])]
    if d.empty:
        warn("S4 RTT CDF: no finite samples")
        return outs

    for dist in POINT_ORDER:
        gdist = d[d["point_norm"] == dist]
        if gdist.empty:
            continue

        set_theme()
        fig, ax = plt.subplots(figsize=(9.5, 5.8))
        for b in BAND_ORDER:
            vals = gdist[gdist["band_norm"] == b]["rtt_ms"].values
            xs, ys = ecdf(vals)
            if xs.size == 0:
                continue
            ax.plot(xs, ys, label=b)

        ax.set_title(f"S4: Stability RTT CDF — bands overlay (distance={dist})")
        ax.set_xlabel("RTT (ms)")
        ax.set_ylabel("CDF")
        ax.legend(loc="lower right", fontsize=9)
        fn = f"S4_rtt_cdf__bands_overlay__distance_{dist}.png"
        safe_save(fig, out / fn)
        outs.append(fn)

    return outs


def plot_S5_validity_ratio(df_chunks: pd.DataFrame, out: Path) -> Optional[str]:
    if df_chunks.empty or "valid_bool" not in df_chunks.columns:
        return None

    d = df_chunks.copy()
    d = d[d["band_norm"].isin(BAND_ORDER) & d["point_norm"].isin(POINT_ORDER)]
    d = normalize_valid_col(d, "valid_bool")
    if d.empty:
        return None

    agg = d.groupby(["point_norm", "band_norm"], observed=False)["valid_bool"].agg(
        valid=lambda s: int((s == True).sum()),  # noqa: E712
        total="count",
    ).reset_index()

    if agg.empty:
        return None

    agg["valid_ratio"] = agg["valid"] / agg["total"].replace(0, np.nan)

    set_theme()
    fig, ax = plt.subplots(figsize=(10.5, 5.5))
    if HAVE_SEABORN:
        sns.barplot(
            data=agg, x="point_norm", y="valid_ratio", hue="band_norm",
            ax=ax, order=POINT_ORDER, hue_order=BAND_ORDER,
        )
    else:
        xi = np.arange(len(POINT_ORDER))
        w = 0.22
        for i, b in enumerate(BAND_ORDER):
            y = agg[agg["band_norm"] == b].set_index("point_norm")["valid_ratio"].reindex(POINT_ORDER)
            ax.bar(xi + (i - 1) * w, y.values, width=w, label=b)
        ax.set_xticks(xi, POINT_ORDER)

    ax.set_title("S5: Validity ratio — Stability chunks")
    ax.set_xlabel("Distance")
    ax.set_ylabel("Valid / Total")
    ax.legend(title="Band", loc="best")
    fn = "S5_validity_stability__bands_by_distance.png"
    safe_save(fig, out / fn)
    return fn


def plot_S6_rtt_distribution_baseline_vs_load(
    df_base_ping: pd.DataFrame,
    df_rtt_stability: pd.DataFrame,
    out: Path,
) -> List[str]:
    """
    RTT CDF: baseline vs under-load, one figure per distance (near/mid/far)

    baseline source:
      baseline_ping_samples.csv (phase contains 'baseline')
    under-load source:
      stability_rtt_timeseries.csv
    """
    outs: List[str] = []

    if df_base_ping.empty or df_rtt_stability.empty:
        warn("S6 baseline-vs-load: missing baseline or stability RTT data")
        return outs

    db = df_base_ping.copy()
    ds = df_rtt_stability.copy()

    if "rtt_ms" not in db.columns or "rtt_ms" not in ds.columns:
        warn("S6 baseline-vs-load: rtt_ms column missing")
        return outs

    db = db[np.isfinite(db["rtt_ms"])]
    ds = ds[np.isfinite(ds["rtt_ms"])]

    if db.empty or ds.empty:
        warn("S6 baseline-vs-load: no finite RTT samples")
        return outs

    # Keep baseline-like phases only (if phase exists)
    if "phase" in db.columns:
        phase_s = db["phase"].astype(str).str.lower()
        db = db[phase_s.str.contains("baseline", na=False)]

    # Filter valid categories
    db = db[db["point_norm"].isin(POINT_ORDER) & db["band_norm"].isin(BAND_ORDER)]
    ds = ds[ds["point_norm"].isin(POINT_ORDER) & ds["band_norm"].isin(BAND_ORDER)]

    if db.empty or ds.empty:
        warn("S6 baseline-vs-load: no data after filtering by point/band")
        return outs

    for dist in POINT_ORDER:
        gb = db[db["point_norm"] == dist]
        gs = ds[ds["point_norm"] == dist]
        if gb.empty or gs.empty:
            continue

        set_theme()
        fig, ax = plt.subplots(figsize=(10.8, 6.2))

        # Baseline: solid
        for b in BAND_ORDER:
            vals = gb[gb["band_norm"] == b]["rtt_ms"].values
            xs, ys = ecdf(vals)
            if xs.size == 0:
                continue
            ax.plot(xs, ys, label=f"{b} baseline", linewidth=2.0)

        # Under load: dashed
        for b in BAND_ORDER:
            vals = gs[gs["band_norm"] == b]["rtt_ms"].values
            xs, ys = ecdf(vals)
            if xs.size == 0:
                continue
            ax.plot(xs, ys, linestyle="--", label=f"{b} under-load", linewidth=2.0)

        ax.set_title(f"S6: RTT distribution baseline vs under-load (distance={dist})")
        ax.set_xlabel("RTT (ms)")
        ax.set_ylabel("CDF")
        ax.legend(loc="lower right", fontsize=9, ncol=2)

        fn = f"S6_rtt_distribution_baseline_vs_load__distance_{dist}.png"
        safe_save(fig, out / fn)
        outs.append(fn)

    return outs


# -----------------------------
# Tables (stability-only)
# -----------------------------
def flatten_columns(df: pd.DataFrame) -> pd.DataFrame:
    if isinstance(df.columns, pd.MultiIndex):
        df.columns = [
            "__".join([str(x) for x in c if str(x) != ""]).rstrip("_")
            for c in df.columns.to_list()
        ]
    return df


def write_tables_stability(df_chunks: pd.DataFrame, df_runs: pd.DataFrame, df_rtt: pd.DataFrame, out: Path) -> Dict[str, str]:
    outputs: Dict[str, str] = {}

    # 1) chunk-level summary per (band, distance)
    if not df_chunks.empty:
        d = df_chunks.copy()
        if "valid_bool" in d.columns:
            d = d[d["valid_bool"] == True]  # noqa: E712

        cols = [c for c in ["chunk_tp_mbps", "chunk_ping_p95_ms"] if c in d.columns]
        if cols:
            tbl = d.groupby(["band_norm", "point_norm"], observed=False)[cols].agg(["mean", "std", "median", "count"]).reset_index()
            tbl = flatten_columns(tbl)
            p = out / "table_stability_chunks_summary__by_band_distance.csv"
            tbl.to_csv(p, index=False)
            outputs["stability_chunks_summary_by_band_distance"] = str(p)

    # 2) run-summary table aggregated by (band, distance)
    if not df_runs.empty:
        d = df_runs.copy()
        cols = [c for c in [
            "throughput_mean_mbps", "throughput_p50_mbps", "throughput_p95_mbps",
            "ping_srv_p95_mean_ms", "ping_srv_p95_p95_ms",
            "chunks_total", "chunks_valid_for_stats",
        ] if c in d.columns]
        if cols:
            tbl = d.groupby(["band_norm", "point_norm"], observed=False)[cols].agg(["mean", "std", "median", "count"]).reset_index()
            tbl = flatten_columns(tbl)
            p = out / "table_stability_runs_summary__by_band_distance.csv"
            tbl.to_csv(p, index=False)
            outputs["stability_runs_summary_by_band_distance"] = str(p)

    # 3) RTT timeseries quantiles by (band, distance)
    if not df_rtt.empty and "rtt_ms" in df_rtt.columns:
        d = df_rtt.copy()
        d = d[np.isfinite(d["rtt_ms"])]
        if not d.empty:
            tbl = d.groupby(["band_norm", "point_norm"], observed=False)["rtt_ms"].agg(
                mean="mean",
                std="std",
                median="median",
                p95=lambda x: np.nanpercentile(x, 95),
                p99=lambda x: np.nanpercentile(x, 99),
                count="count",
            ).reset_index()
            p = out / "table_stability_rtt_summary__by_band_distance.csv"
            tbl.to_csv(p, index=False)
            outputs["stability_rtt_summary_by_band_distance"] = str(p)

    return outputs


# -----------------------------
# Main
# -----------------------------
def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--ap", "--ap-name", dest="ap", required=True, help="AP name (e.g., AUT)")
    parser.add_argument("--scenario", default=DEFAULT_SCENARIO, help=f"Scenario (default: {DEFAULT_SCENARIO})")
    parser.add_argument("--proj-root", default=str(DEFAULT_PROJ_ROOT), help=f"Project root (default: {DEFAULT_PROJ_ROOT})")
    parser.add_argument(
        "--input-dir",
        default="",
        help="Optional: stability input folder. Default: results/<scenario>/<ap>/stability",
    )
    parser.add_argument(
        "--baseline-dir",
        default="",
        help="Optional: baseline input folder. Default: results/<scenario>/<ap>/baseline",
    )
    parser.add_argument(
        "--out-dir",
        default="",
        help="Optional: output folder. Default: results/<scenario>/<ap>/stability/artifacts",
    )
    parser.add_argument("--no-plots", action="store_true", help="Only tables")
    args = parser.parse_args()

    proj_root = Path(args.proj_root).expanduser().resolve()
    scenario = args.scenario
    ap_name = args.ap

    # stability input dir
    if args.input_dir:
        in_dir = Path(args.input_dir).expanduser().resolve()
    else:
        in_dir = (proj_root / "results" / scenario / ap_name / "stability").resolve()

    if not in_dir.exists():
        raise SystemExit(f"Could not find stability input dir: {in_dir}")

    # baseline input dir
    if args.baseline_dir:
        baseline_dir = Path(args.baseline_dir).expanduser().resolve()
    else:
        baseline_dir = (proj_root / "results" / scenario / ap_name / "baseline").resolve()

    # output dir
    if args.out_dir:
        out_dir = Path(args.out_dir).expanduser().resolve()
    else:
        out_dir = (proj_root / "results" / scenario / ap_name / "stability" / "artifacts").resolve()

    fig_dir = out_dir / "figures"
    tbl_dir = out_dir / "tables"
    ensure_dir(fig_dir)
    ensure_dir(tbl_dir)

    # Read inputs (stability)
    df_chunks = read_csv(in_dir / "stability_chunks.csv")
    df_runs = read_csv(in_dir / "stability_run_summary.csv")
    df_rtt = read_csv(in_dir / "stability_rtt_timeseries.csv")
    df_warn = read_csv(in_dir / "warnings.csv")  # optional

    # Read baseline (optional for S6)
    df_base_ping = read_csv(baseline_dir / "baseline_ping_samples.csv")

    # Normalize
    df_chunks = normalize_chunks(df_chunks)
    df_runs = normalize_run_summary(df_runs)
    df_rtt = normalize_rtt_timeseries(df_rtt)
    df_base_ping = normalize_baseline_ping_samples(df_base_ping)

    # Drop rows with missing normalized keys
    if not df_chunks.empty:
        df_chunks = df_chunks[df_chunks["band_norm"].notna() & df_chunks["point_norm"].notna()]
    if not df_runs.empty:
        df_runs = df_runs[df_runs["band_norm"].notna() & df_runs["point_norm"].notna()]
    if not df_rtt.empty:
        df_rtt = df_rtt[df_rtt["band_norm"].notna() & df_rtt["point_norm"].notna()]
    if not df_base_ping.empty:
        df_base_ping = df_base_ping[df_base_ping["band_norm"].notna() & df_base_ping["point_norm"].notna()]

    df_chunks = apply_category_orders(df_chunks)
    df_runs = apply_category_orders(df_runs)
    df_rtt = apply_category_orders(df_rtt)
    df_base_ping = apply_category_orders(df_base_ping)

    tasks = [("Write stability tables", lambda: write_tables_stability(df_chunks, df_runs, df_rtt, tbl_dir))]
    if not args.no_plots:
        tasks.extend([
            ("S1 throughput timeseries", lambda: plot_S1_chunk_throughput_timeseries(df_chunks, fig_dir)),
            ("S2 RTT p95 timeseries", lambda: plot_S2_chunk_rtt_p95_timeseries(df_chunks, fig_dir)),
            ("S3 run summary bars", lambda: plot_S3_run_summary_bars(df_runs, fig_dir)),
            ("S4 RTT CDF", lambda: plot_S4_rtt_cdf_from_timeseries(df_rtt, fig_dir)),
            ("S5 validity ratio", lambda: plot_S5_validity_ratio(df_chunks, fig_dir)),
            ("S6 baseline vs under-load RTT CDF", lambda: plot_S6_rtt_distribution_baseline_vs_load(df_base_ping, df_rtt, fig_dir)),
        ])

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
        "mode": "stability-only + baseline-compare(S6)",
        "stability_input_dir": str(in_dir),
        "baseline_input_dir": str(baseline_dir),
        "output_dir": str(out_dir),
        "seaborn_enabled": HAVE_SEABORN,
        "tables": table_outputs,
        "plots": plots,
        "row_counts": {
            "stability_chunks": int(len(df_chunks)) if not df_chunks.empty else 0,
            "stability_run_summary": int(len(df_runs)) if not df_runs.empty else 0,
            "stability_rtt_timeseries": int(len(df_rtt)) if not df_rtt.empty else 0,
            "baseline_ping_samples": int(len(df_base_ping)) if not df_base_ping.empty else 0,
            "warnings": int(len(df_warn)) if not df_warn.empty else 0,
        },
        "errors": errors,
        "notes": [
            "S1..S5 are stability-only.",
            "S6 compares baseline RTT distribution vs stability under-load RTT distribution.",
            "S6 uses baseline_ping_samples.csv (phase contains 'baseline') and stability_rtt_timeseries.csv.",
            "Compatibility added for RTT chunk p95 column names.",
        ],
        "generated_at_utc": utc_stamp(),
    }

    (out_dir / "report_manifest.json").write_text(
        json.dumps(manifest, indent=2, ensure_ascii=False),
        encoding="utf-8",
    )

    print(f"OK: written to {out_dir}")
    print(f"Input stability dir: {in_dir}")
    print(f"Input baseline dir : {baseline_dir}")
    print(f"Seaborn: {HAVE_SEABORN}")
    print("Figures:", len(plots))
    print("Tables :", len(table_outputs))
    if errors:
        print("Errors :", len(errors))
        for e in errors:
            print(" -", e)


if __name__ == "__main__":
    main()
