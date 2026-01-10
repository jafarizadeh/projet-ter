#!/usr/bin/env python3
"""
make_run_summary.py (thesis-grade, robust)

Scans RAW measurement folders and produces reproducible KPI tables under result/derived/.

Defaults:
  raw root:   <project_root>/result/raw/...
  derived:    <project_root>/result/derived/...

Supports:
- T1–T6 single-ap runs from collector_single_ap.sh
- T8 stability runs from stability_runner.sh (chunked) if run_id starts with STAB_

Key upgrades vs old version:
- Robust discovery: identifies runs by 00_meta.txt (no hard-coded path parsing)
- Robust labeling: reads scenario/ap/band/point/run_id from 00_meta.txt when possible
- QC: uses run_valid=1 (if present) + fallbacks; warn logic becomes deterministic
- Optional stability aggregation for chunk_index.tsv and chunk qc_flags
"""

from __future__ import annotations

import argparse
import json
import math
import re
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Tuple

import numpy as np
import pandas as pd

PING_TIME_RE = re.compile(r"time[=<]\s*([0-9.]+)\s*ms", re.IGNORECASE)
RATE_RE = re.compile(r"(?P<num>\d+(?:\.\d+)?)(?P<unit>[KMG]?)", re.IGNORECASE)

_IPERF_TCP_BPS_PATHS = [
    ("end", "sum_received", "bits_per_second"),
    ("end", "sum", "bits_per_second"),
    ("end", "sum_sent", "bits_per_second"),
]
_IPERF_UDP_SUM_PATHS = [
    ("end", "sum", "bits_per_second"),
    ("end", "sum_received", "bits_per_second"),
]
_IPERF_UDP_LOST_PATHS = [
    ("end", "sum", "lost_packets"),
    ("end", "sum_received", "lost_packets"),
]
_IPERF_UDP_PKTS_PATHS = [
    ("end", "sum", "packets"),
    ("end", "sum_received", "packets"),
]
_IPERF_UDP_JITTER_PATHS = [
    ("end", "sum", "jitter_ms"),
    ("end", "sum_received", "jitter_ms"),
]


# ----------------------------- IO helpers -----------------------------

def read_text(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except Exception:
        return ""


def read_json(path: Path) -> Optional[dict]:
    try:
        return json.loads(read_text(path))
    except Exception:
        return None


def safe_get(d: dict, path: Tuple[str, ...]) -> Optional[float]:
    cur = d
    try:
        for k in path:
            cur = cur[k]
        if isinstance(cur, (int, float)):
            return float(cur)
    except Exception:
        return None
    return None


# ----------------------------- parsers -----------------------------

def parse_kv_meta(meta_txt: str) -> Dict[str, str]:
    """
    Parse 00_meta.txt written by bash collectors: key=value per line (best-effort).
    """
    out: Dict[str, str] = {}
    for ln in meta_txt.splitlines():
        ln = ln.strip()
        if not ln or "=" not in ln:
            continue
        k, v = ln.split("=", 1)
        k = k.strip()
        v = v.strip()
        if k:
            out[k] = v
    return out


def parse_iperf_tcp_bps(path: Path) -> Optional[float]:
    j = read_json(path)
    if not isinstance(j, dict):
        return None
    for p in _IPERF_TCP_BPS_PATHS:
        v = safe_get(j, p)
        if v is not None:
            return v
    return None


def parse_iperf_udp_stats(path: Path) -> Dict[str, Optional[float]]:
    j = read_json(path)
    if not isinstance(j, dict):
        return {"bps": None, "loss_frac": None, "jitter_ms": None, "lost": None, "pkts": None}

    bps = next((safe_get(j, p) for p in _IPERF_UDP_SUM_PATHS if safe_get(j, p) is not None), None)
    lost = next((safe_get(j, p) for p in _IPERF_UDP_LOST_PATHS if safe_get(j, p) is not None), None)
    pkts = next((safe_get(j, p) for p in _IPERF_UDP_PKTS_PATHS if safe_get(j, p) is not None), None)
    jitter = next((safe_get(j, p) for p in _IPERF_UDP_JITTER_PATHS if safe_get(j, p) is not None), None)

    loss_frac = None
    if lost is not None and pkts is not None and pkts > 0:
        loss_frac = float(lost) / float(pkts)

    return {"bps": bps, "loss_frac": loss_frac, "jitter_ms": jitter, "lost": lost, "pkts": pkts}


def parse_ping_times_ms(path: Path) -> List[float]:
    if not path.exists():
        return []
    times: List[float] = []
    for line in read_text(path).splitlines():
        m = PING_TIME_RE.search(line)
        if m:
            try:
                times.append(float(m.group(1)))
            except Exception:
                pass
    return times


def percentile(x: Iterable[float], p: float) -> float:
    arr = np.array(list(x), dtype=float)
    if arr.size == 0:
        return math.nan
    return float(np.percentile(arr, p))


def rate_to_bps(rate_str: str) -> Optional[float]:
    s = rate_str.strip()
    m = RATE_RE.fullmatch(s)
    if not m:
        return None
    num = float(m.group("num"))
    unit = m.group("unit").upper()
    mult = {"": 1.0, "K": 1e3, "M": 1e6, "G": 1e9}.get(unit)
    return None if mult is None else num * mult


def mbps_from_bps(x_bps: Optional[float]) -> float:
    return math.nan if x_bps is None else float(x_bps) / 1e6


# ----------------------------- QC helpers -----------------------------

def parse_run_valid(flags_text: str) -> Optional[int]:
    """
    Returns 1/0 if run_valid= is present; otherwise None.
    """
    if not flags_text:
        return None
    m = re.search(r"^run_valid\s*=\s*([01])\s*$", flags_text, flags=re.MULTILINE)
    if not m:
        return None
    return int(m.group(1))


def is_warn_from_flags(flags_text: str) -> bool:
    """
    Deterministic warn:
      - If run_valid exists: warn = (run_valid==0)
      - Else: marker-based fallback
    """
    rv = parse_run_valid(flags_text)
    if rv is not None:
        return rv == 0

    if not flags_text:
        return False
    markers = ["EMPTY_OR_MISSING", "JSON_SUSPECT", "MISMATCH", "_class=fatal", "_summary=MISSING", "_rtt=MISSING"]
    return any(m in flags_text for m in markers)


# ----------------------------- data model -----------------------------

@dataclass
class RunRow:
    scenario: str
    ap: str
    band: str
    point: str
    run_id: str
    run_type: str          # "single" or "stability"
    warn: int
    run_valid: int         # 1/0 if known, else -1
    flags_excerpt: str

    tcp_dl_mbps: float
    tcp_ul_mbps: float

    rtt_base_median_ms: float
    rtt_base_p95_ms: float
    rtt_base_p99_ms: float
    rtt_base_n: int

    rtt_load_ap_median_ms: float
    rtt_load_ap_p95_ms: float
    rtt_load_ap_p99_ms: float
    rtt_load_ap_n: int

    rtt_load_srv_median_ms: float
    rtt_load_srv_p95_ms: float
    rtt_load_srv_p99_ms: float
    rtt_load_srv_n: int

    udp_has_sweep: int
    udp_capacity_mbps_at_loss_thr: float

    # Stability (T8) extras (NaN/0 if not a stability run)
    stab_chunks_total: int
    stab_chunks_valid: int
    stab_chunks_invalid: int
    stab_invalid_ratio: float


# ----------------------------- discovery -----------------------------

def discover_run_dirs(raw_root: Path, scenario: str, ap: str) -> List[Path]:
    """
    Find directories that contain 00_meta.txt under:
      raw_root/raw/<scenario>/<ap>/**
    Compatible with different folder orderings (band/point swapped).
    """
    base = raw_root / "raw" / scenario / ap
    if not base.exists():
        return []
    return [p for p in base.rglob("*") if p.is_dir() and (p / "00_meta.txt").exists()]


# ----------------------------- UDP capacity -----------------------------

def _guess_offered_rate_from_udp_filename(stem: str) -> Optional[str]:
    """
    Given stem like "10_udp_50M" or "10_udp_100M" or "10_udp_400M",
    attempt to recover offered rate string.
    """
    label = stem.replace("10_udp_", "")
    # collector often replaces non-alnum with underscore; accept a few patterns:
    # 50M, 0_5G, 500K, 100 (no unit), etc.
    m = re.match(r"^(\d+(?:_\d+)?)([KMG])?$", label, re.IGNORECASE)
    if not m:
        return None
    num = m.group(1).replace("_", ".")
    unit = m.group(2) or ""
    return f"{num}{unit}"


def compute_udp_capacity_for_run(run_dir: Path, loss_threshold: float) -> float:
    candidates_bps: List[float] = []
    for f in run_dir.glob("10_udp_*.json"):
        offered = _guess_offered_rate_from_udp_filename(f.stem)
        if not offered:
            continue
        offered_bps = rate_to_bps(offered)
        if offered_bps is None:
            continue
        st = parse_iperf_udp_stats(f)
        lf = st.get("loss_frac")
        if lf is None:
            continue
        if lf <= loss_threshold:
            candidates_bps.append(offered_bps)
    if not candidates_bps:
        return math.nan
    return float(max(candidates_bps)) / 1e6


# ----------------------------- Stability (T8) parsing -----------------------------

def parse_stability_chunk_stats(run_dir: Path) -> Tuple[int, int, int, float]:
    """
    Reads timeseries/chunk_index.tsv if present (preferred) or scans chunk qc_flags.txt.
    Returns: total, valid, invalid, invalid_ratio
    """
    chunk_index = run_dir / "timeseries" / "chunk_index.tsv"
    if chunk_index.exists():
        try:
            df = pd.read_csv(chunk_index, sep="\t")
            if "chunk_valid" in df.columns:
                total = int(len(df))
                valid = int((df["chunk_valid"].astype(str) == "1").sum())
                invalid = total - valid
                ratio = float(invalid) / float(total) if total else math.nan
                return total, valid, invalid, ratio
        except Exception:
            pass

    # fallback: scan chunks/*/qc_flags.txt
    chunks_dir = run_dir / "timeseries" / "chunks"
    if not chunks_dir.exists():
        return 0, 0, 0, math.nan

    total = valid = invalid = 0
    for qc in chunks_dir.rglob("qc_flags.txt"):
        total += 1
        txt = read_text(qc)
        m = re.search(r"^chunk_valid\s*=\s*([01])\s*$", txt, flags=re.MULTILINE)
        if m and m.group(1) == "1":
            valid += 1
        else:
            invalid += 1
    ratio = float(invalid) / float(total) if total else math.nan
    return total, valid, invalid, ratio


# ----------------------------- per-run parsing -----------------------------

def parse_one_run(run_dir: Path, default_scenario: str, default_ap: str, loss_threshold: float) -> RunRow:
    meta = parse_kv_meta(read_text(run_dir / "00_meta.txt"))

    scenario = meta.get("scenario", default_scenario)
    ap = meta.get("ap", default_ap)
    band = meta.get("band", "")
    point = meta.get("point", "")
    run_id = meta.get("run_id", run_dir.name)

    # If band/point missing in meta, fallback to best-effort from path
    if not band or not point:
        # try to infer from path: .../<ap>/<something>/<something>/<run_id>
        parts = list(run_dir.parts)
        try:
            # find ".../raw/<scenario>/<ap>/"
            idx = parts.index("raw")
            # after raw/scenario/ap => remaining segments may contain band/point in some order
            tail = parts[idx + 3 : -1]
            # keep last two as candidates
            if len(tail) >= 2:
                band = band or tail[-1]
                point = point or tail[-2]
        except Exception:
            pass

    flags_path = run_dir / "13_validity_flags.txt"
    flags_text = read_text(flags_path) if flags_path.exists() else ""
    rv = parse_run_valid(flags_text)
    run_valid = rv if rv is not None else -1
    warn = 1 if is_warn_from_flags(flags_text) else 0

    flags_excerpt = ""
    if flags_text:
        lines = [ln.strip() for ln in flags_text.splitlines() if ln.strip()]
        flags_excerpt = " | ".join(lines[:8])[:500]

    # Determine run type
    run_type = "stability" if str(run_id).startswith("STAB_") else "single"

    # iperf
    tcp_dl_bps = parse_iperf_tcp_bps(run_dir / "06_iperf3_tcp_DL.json")
    tcp_ul_bps = parse_iperf_tcp_bps(run_dir / "07_iperf3_tcp_UL.json")

    # ping series (single-ap conventions)
    rtt_base = parse_ping_times_ms(run_dir / "05_ping_baseline_to_server.txt")
    rtt_ap = parse_ping_times_ms(run_dir / "09_ping_under_load_to_AP.txt")
    rtt_srv = parse_ping_times_ms(run_dir / "09b_ping_under_load_to_server.txt")

    # Stability run: baseline RTT is timeseries/rtt_server_ping.txt
    if run_type == "stability":
        ts_ping = run_dir / "timeseries" / "rtt_server_ping.txt"
        if ts_ping.exists():
            rtt_base = parse_ping_times_ms(ts_ping)
        # under-load RTT lives inside chunks; we do not merge it here (leave NaN),
        # analysis/plots should use chunk_index + per-chunk ping files.

    # warn if core items missing for single-ap runs (unless include_warn requested later)
    if run_type == "single":
        if tcp_dl_bps is None or tcp_ul_bps is None or len(rtt_base) < 5 or len(rtt_ap) < 5:
            warn = 1

    udp_files = list(run_dir.glob("10_udp_*.json"))
    udp_has = 1 if len(udp_files) > 0 else 0
    udp_cap = compute_udp_capacity_for_run(run_dir, loss_threshold=loss_threshold) if udp_has else math.nan

    def med_p95_p99(arr: List[float]) -> Tuple[float, float, float, int]:
        if not arr:
            return math.nan, math.nan, math.nan, 0
        return float(np.median(arr)), percentile(arr, 95), percentile(arr, 99), len(arr)

    rb_med, rb_p95, rb_p99, rb_n = med_p95_p99(rtt_base)
    ap_med, ap_p95, ap_p99, ap_n = med_p95_p99(rtt_ap)
    sv_med, sv_p95, sv_p99, sv_n = med_p95_p99(rtt_srv)

    # Stability extras
    stab_total = stab_valid = stab_invalid = 0
    stab_ratio = math.nan
    if run_type == "stability":
        stab_total, stab_valid, stab_invalid, stab_ratio = parse_stability_chunk_stats(run_dir)

    return RunRow(
        scenario=scenario, ap=ap, band=band, point=point, run_id=run_id,
        run_type=run_type,
        warn=warn,
        run_valid=run_valid,
        flags_excerpt=flags_excerpt,

        tcp_dl_mbps=mbps_from_bps(tcp_dl_bps),
        tcp_ul_mbps=mbps_from_bps(tcp_ul_bps),

        rtt_base_median_ms=rb_med, rtt_base_p95_ms=rb_p95, rtt_base_p99_ms=rb_p99, rtt_base_n=rb_n,
        rtt_load_ap_median_ms=ap_med, rtt_load_ap_p95_ms=ap_p95, rtt_load_ap_p99_ms=ap_p99, rtt_load_ap_n=ap_n,
        rtt_load_srv_median_ms=sv_med, rtt_load_srv_p95_ms=sv_p95, rtt_load_srv_p99_ms=sv_p99, rtt_load_srv_n=sv_n,

        udp_has_sweep=udp_has,
        udp_capacity_mbps_at_loss_thr=udp_cap,

        stab_chunks_total=int(stab_total),
        stab_chunks_valid=int(stab_valid),
        stab_chunks_invalid=int(stab_invalid),
        stab_invalid_ratio=float(stab_ratio) if not math.isnan(stab_ratio) else math.nan,
    )


# ----------------------------- aggregation -----------------------------

def median_iqr(values: List[float]) -> Tuple[float, float, float]:
    arr = np.array([v for v in values if not math.isnan(v)], dtype=float)
    if arr.size == 0:
        return math.nan, math.nan, math.nan
    med = float(np.median(arr))
    q1 = float(np.percentile(arr, 25))
    q3 = float(np.percentile(arr, 75))
    return med, q1, q3


def agg_scenario(df: pd.DataFrame) -> pd.DataFrame:
    rows = []
    for (band, point), g in df.groupby(["band", "point"], dropna=False):
        def agg_col(col: str) -> Dict[str, float]:
            vals = g[col].astype(float).replace([np.inf, -np.inf], np.nan).dropna().tolist()
            med, q1, q3 = median_iqr(vals)
            return {"n": len(vals), "median": med, "q1": q1, "q3": q3}

        dl = agg_col("tcp_dl_mbps")
        ul = agg_col("tcp_ul_mbps")
        rb = agg_col("rtt_base_median_ms")
        la = agg_col("rtt_load_ap_median_ms")
        la99 = agg_col("rtt_load_ap_p99_ms")
        ucap = agg_col("udp_capacity_mbps_at_loss_thr")

        warn_count = int(g["warn"].sum())
        total = int(len(g))

        rows.append({
            "band": band, "point": point,
            "runs_total": total,
            "runs_warn": warn_count,
            "runs_used": total - warn_count,

            "tcp_dl_mbps_median": dl["median"], "tcp_dl_mbps_q1": dl["q1"], "tcp_dl_mbps_q3": dl["q3"], "tcp_dl_n": dl["n"],
            "tcp_ul_mbps_median": ul["median"], "tcp_ul_mbps_q1": ul["q1"], "tcp_ul_mbps_q3": ul["q3"], "tcp_ul_n": ul["n"],

            "rtt_base_median_ms_median": rb["median"], "rtt_base_median_ms_q1": rb["q1"], "rtt_base_median_ms_q3": rb["q3"], "rtt_base_n": rb["n"],
            "rtt_load_ap_median_ms_median": la["median"], "rtt_load_ap_median_ms_q1": la["q1"], "rtt_load_ap_median_ms_q3": la["q3"], "rtt_load_ap_n": la["n"],
            "rtt_load_ap_p99_ms_median": la99["median"], "rtt_load_ap_p99_ms_q1": la99["q1"], "rtt_load_ap_p99_ms_q3": la99["q3"], "rtt_load_ap_p99_n": la99["n"],

            "udp_cap_mbps_at_loss_thr_median": ucap["median"], "udp_cap_mbps_at_loss_thr_q1": ucap["q1"], "udp_cap_mbps_at_loss_thr_q3": ucap["q3"], "udp_cap_n": ucap["n"],
        })

    out = pd.DataFrame(rows)
    order = {"near": 0, "mid": 1, "far": 2}
    out["point_sort"] = out["point"].astype(str).str.lower().map(lambda x: order.get(x, 99))
    out = out.sort_values(["band", "point_sort", "point"]).drop(columns=["point_sort"])
    return out


def qc_report(df: pd.DataFrame) -> pd.DataFrame:
    rows = []
    for (band, point), g in df.groupby(["band", "point"], dropna=False):
        rows.append({
            "band": band,
            "point": point,
            "runs_total": int(len(g)),
            "runs_warn": int(g["warn"].sum()),
            "warn_ratio": float(g["warn"].sum()) / float(len(g)) if len(g) else math.nan,
            "missing_tcp_dl": int(g["tcp_dl_mbps"].isna().sum()),
            "missing_tcp_ul": int(g["tcp_ul_mbps"].isna().sum()),
            "missing_rtt_base": int(g["rtt_base_n"].eq(0).sum()),
            "missing_rtt_load_ap": int(g["rtt_load_ap_n"].eq(0).sum()),
            "stability_runs": int((g.get("run_type", "") == "stability").sum()) if "run_type" in g else 0,
        })
    return pd.DataFrame(rows).sort_values(["band", "point"])


# ----------------------------- main -----------------------------

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--project-root", type=str, default=None,
                    help="Project root. Default: auto-detect (script/..).")
    ap.add_argument("--raw-root", type=str, default=None,
                    help="Root that contains raw/. Default: <project_root>/result")
    ap.add_argument("--scenario", type=str, default="single-ap")
    ap.add_argument("--ap", type=str, required=True)
    ap.add_argument("--include-warn", action="store_true", help="Keep WARN runs in aggregation (still flagged).")
    ap.add_argument("--loss-threshold", type=float, default=0.01, help="UDP capacity: max rate with loss<=threshold.")
    args = ap.parse_args()

    script_dir = Path(__file__).resolve().parent
    project_root = Path(args.project_root).resolve() if args.project_root else (script_dir / "..").resolve()
    raw_root = Path(args.raw_root).resolve() if args.raw_root else (project_root / "result")

    raw_base = raw_root / "raw" / args.scenario / args.ap
    if not raw_base.exists():
        print(f"No raw base found: {raw_base}")
        print("Tip: pass --raw-root if your raw directory is elsewhere.")
        return

    out_dir = project_root / "result" / "derived" / args.scenario / args.ap
    out_dir.mkdir(parents=True, exist_ok=True)

    run_dirs = discover_run_dirs(raw_root, args.scenario, args.ap)
    if not run_dirs:
        print(f"No run directories found under: {raw_base}")
        return

    rows: List[RunRow] = []
    for rd in sorted(run_dirs):
        rows.append(parse_one_run(rd, default_scenario=args.scenario, default_ap=args.ap, loss_threshold=args.loss_threshold))

    df = pd.DataFrame([r.__dict__ for r in rows])

    # Default aggregation: exclude warn (unless include_warn)
    df_used = df if args.include_warn else df[df["warn"] == 0].copy()

    df.to_csv(out_dir / "runs_summary.csv", index=False)
    scen = agg_scenario(df_used[df_used["run_type"] == "single"].copy())
    scen.to_csv(out_dir / "scenario_summary.csv", index=False)

    md_cols = [
        "band", "point", "runs_total", "runs_warn", "runs_used",
        "tcp_dl_mbps_median", "tcp_dl_mbps_q1", "tcp_dl_mbps_q3",
        "tcp_ul_mbps_median", "tcp_ul_mbps_q1", "tcp_ul_mbps_q3",
        "rtt_base_median_ms_median",
        "rtt_load_ap_median_ms_median",
        "rtt_load_ap_p99_ms_median",
        "udp_cap_mbps_at_loss_thr_median",
    ]
    md_cols = [c for c in md_cols if c in scen.columns]
    (out_dir / "scenario_summary.md").write_text(scen[md_cols].to_markdown(index=False), encoding="utf-8")

    qc = qc_report(df)
    qc.to_csv(out_dir / "qc_report.csv", index=False)

    # Stability summary (T8) if any
    stab = df[df["run_type"] == "stability"].copy()
    if not stab.empty:
        stab_cols = [
            "band", "point", "run_id", "warn", "run_valid",
            "rtt_base_median_ms", "rtt_base_p95_ms", "rtt_base_p99_ms", "rtt_base_n",
            "stab_chunks_total", "stab_chunks_valid", "stab_chunks_invalid", "stab_invalid_ratio",
        ]
        stab[stab_cols].to_csv(out_dir / "stability_runs_summary.csv", index=False)

    manifest = {
        "created_utc": pd.Timestamp.utcnow().isoformat(),
        "project_root": str(project_root),
        "raw_root": str(raw_root),
        "scenario": args.scenario,
        "ap": args.ap,
        "loss_threshold": args.loss_threshold,
        "runs_found": int(len(df)),
        "runs_used_in_aggregation": int(len(df_used)),
        "include_warn": bool(args.include_warn),
        "outputs": {
            "runs_summary_csv": str(out_dir / "runs_summary.csv"),
            "scenario_summary_csv": str(out_dir / "scenario_summary.csv"),
            "scenario_summary_md": str(out_dir / "scenario_summary.md"),
            "qc_report_csv": str(out_dir / "qc_report.csv"),
            "stability_runs_summary_csv": str(out_dir / "stability_runs_summary.csv") if not stab.empty else None,
        },
    }
    (out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2), encoding="utf-8")

    print("DONE")
    print(f"Derived dir: {out_dir}")
    print(f"Runs       : {out_dir / 'runs_summary.csv'}")
    print(f"Scenario   : {out_dir / 'scenario_summary.csv'}")
    print(f"QC         : {out_dir / 'qc_report.csv'}")
    if not stab.empty:
        print(f"Stability  : {out_dir / 'stability_runs_summary.csv'}")


if __name__ == "__main__":
    main()
