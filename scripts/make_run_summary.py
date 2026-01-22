#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
make_run_summary.py — Audit-grade extractor 

Fixes vs previous version (high impact)
  1) Correct run_type detection:
       - No longer relies on run_id prefix (STAB_)
       - Uses artifacts: timeseries/chunk_index.tsv OR timeseries/chunks/
       - Also treats run_id containing 'STABILITY' as a weak signal (fallback)

  2) Correct UDP sweep filenames:
       - run_single_ap.sh produces 12_udp_<rate>.json
       - This script now reads 12_udp_*.json (not 10_udp_*.json)

  3) Stability chunks support TCP *and* UDP iperf.json:
       - If iperf TCP paths fail, falls back to UDP parsing
       - Exposes chunk_throughput_mbps, chunk_loss_frac, chunk_jitter_ms, chunk_mode

  4) Adds "under load" throughput KPI from 08_iperf3_under_load.json:
       - load_mbps (+ optional load_loss_frac, load_jitter_ms, load_mode_detected)

Everything else remains read-only and audit-oriented.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import re
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Tuple

import numpy as np
import pandas as pd


# -----------------------------
# Regex and JSON paths
# -----------------------------

PING_TIME_RE = re.compile(r"time[=<]\s*([0-9.]+)\s*ms", re.IGNORECASE)
RATE_RE = re.compile(r"(?P<num>\d+(?:\.\d+)?)(?P<unit>[KMG]?)", re.IGNORECASE)

_IPERF_TCP_BPS_PATHS = [
    ("end", "sum_received", "bits_per_second"),
    ("end", "sum", "bits_per_second"),
    ("end", "sum_sent", "bits_per_second"),
]
_IPERF_TCP_RETRANS_PATHS = [
    ("end", "sum_sent", "retransmits"),
    ("end", "sum", "retransmits"),
]
_IPERF_TCP_SECONDS_PATHS = [
    ("end", "sum_received", "seconds"),
    ("end", "sum", "seconds"),
    ("end", "sum_sent", "seconds"),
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


# -----------------------------
# Env helpers
# -----------------------------

def load_env_file(path: Path) -> Dict[str, str]:
    """
    Loads a .env-like file supporting:
      export KEY="VALUE"
      KEY=VALUE
    Ignores comments and blank lines.
    """
    out: Dict[str, str] = {}
    if not path.exists():
        return out
    txt = path.read_text(encoding="utf-8", errors="replace")
    for raw in txt.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[len("export "):].strip()
        if "=" not in line:
            continue
        k, v = line.split("=", 1)
        k = k.strip()
        v = v.strip()
        if (v.startswith('"') and v.endswith('"')) or (v.startswith("'") and v.endswith("'")):
            v = v[1:-1]
        if k:
            out[k] = v
    return out


def apply_env(env_map: Dict[str, str], overwrite: bool = False) -> None:
    for k, v in env_map.items():
        if overwrite:
            os.environ[k] = v
        else:
            os.environ.setdefault(k, v)


def env_get(*keys: str, default: Optional[str] = None) -> Optional[str]:
    for k in keys:
        v = os.environ.get(k)
        if v is not None and str(v).strip() != "":
            return v
    return default


# -----------------------------
# IO helpers
# -----------------------------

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


def sha256_file(path: Path, max_bytes: Optional[int] = None) -> str:
    """
    Hash helper for provenance. If max_bytes is set, hashes only the first max_bytes bytes.
    """
    h = hashlib.sha256()
    try:
        with path.open("rb") as f:
            if max_bytes is None:
                for chunk in iter(lambda: f.read(1024 * 1024), b""):
                    h.update(chunk)
            else:
                h.update(f.read(max_bytes))
        return h.hexdigest()
    except Exception:
        return ""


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


def safe_get_first(d: dict, paths: List[Tuple[str, ...]]) -> Optional[float]:
    for p in paths:
        v = safe_get(d, p)
        if v is not None:
            return v
    return None


# -----------------------------
# Parsers: meta / ping / iperf
# -----------------------------

def parse_kv_meta(meta_txt: str) -> Dict[str, str]:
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


def med_p95_p99(arr: List[float]) -> Tuple[float, float, float, int]:
    if not arr:
        return math.nan, math.nan, math.nan, 0
    return float(np.median(arr)), percentile(arr, 95), percentile(arr, 99), len(arr)


def parse_iperf_tcp(path: Path) -> Dict[str, Optional[float]]:
    """
    Returns:
      bps, retransmits, seconds
    """
    j = read_json(path)
    if not isinstance(j, dict):
        return {"bps": None, "retransmits": None, "seconds": None}
    bps = safe_get_first(j, _IPERF_TCP_BPS_PATHS)
    retr = safe_get_first(j, _IPERF_TCP_RETRANS_PATHS)
    secs = safe_get_first(j, _IPERF_TCP_SECONDS_PATHS)
    return {"bps": bps, "retransmits": retr, "seconds": secs}


def parse_iperf_udp(path: Path) -> Dict[str, Optional[float]]:
    j = read_json(path)
    if not isinstance(j, dict):
        return {"bps": None, "loss_frac": None, "jitter_ms": None, "lost": None, "pkts": None}
    bps = safe_get_first(j, _IPERF_UDP_SUM_PATHS)
    lost = safe_get_first(j, _IPERF_UDP_LOST_PATHS)
    pkts = safe_get_first(j, _IPERF_UDP_PKTS_PATHS)
    jitter = safe_get_first(j, _IPERF_UDP_JITTER_PATHS)
    loss_frac = None
    if lost is not None and pkts is not None and pkts > 0:
        loss_frac = float(lost) / float(pkts)
    return {"bps": bps, "loss_frac": loss_frac, "jitter_ms": jitter, "lost": lost, "pkts": pkts}


def parse_iperf_any(path: Path) -> Dict[str, Optional[float]]:
    """
    Detects TCP/UDP by availability of fields; returns a unified dict.

    Output keys:
      mode: "tcp"|"udp"|None
      bps: float|None
      retransmits: float|None (tcp only)
      seconds: float|None (tcp only)
      loss_frac: float|None (udp only)
      jitter_ms: float|None (udp only)
    """
    tcp = parse_iperf_tcp(path)
    if tcp.get("bps") is not None:
        return {
            "mode": "tcp",
            "bps": tcp.get("bps"),
            "retransmits": tcp.get("retransmits"),
            "seconds": tcp.get("seconds"),
            "loss_frac": None,
            "jitter_ms": None,
        }
    udp = parse_iperf_udp(path)
    if udp.get("bps") is not None:
        return {
            "mode": "udp",
            "bps": udp.get("bps"),
            "retransmits": None,
            "seconds": None,
            "loss_frac": udp.get("loss_frac"),
            "jitter_ms": udp.get("jitter_ms"),
        }
    return {
        "mode": None,
        "bps": None,
        "retransmits": None,
        "seconds": None,
        "loss_frac": None,
        "jitter_ms": None,
    }


def mbps_from_bps(x_bps: Optional[float]) -> float:
    return math.nan if x_bps is None else float(x_bps) / 1e6


def rate_to_bps(rate_str: str) -> Optional[float]:
    s = rate_str.strip()
    m = RATE_RE.fullmatch(s)
    if not m:
        return None
    num = float(m.group("num"))
    unit = m.group("unit").upper()
    mult = {"": 1.0, "K": 1e3, "M": 1e6, "G": 1e9}.get(unit)
    return None if mult is None else num * mult


# -----------------------------
# Validity helpers (flags)
# -----------------------------

def parse_run_valid(flags_text: str) -> Optional[int]:
    if not flags_text:
        return None
    m = re.search(r"^run_valid\s*=\s*([01])\s*$", flags=re.MULTILINE, string=flags_text)
    return int(m.group(1)) if m else None


def flags_markers_present(flags_text: str) -> bool:
    """
    Conservative marker scan used when run_valid is missing.
    """
    if not flags_text:
        return False
    markers = [
        "EMPTY_OR_MISSING",
        "JSON_SUSPECT",
        "MISMATCH",
        "_class=fatal",
        "_summary=MISSING",
        "_rtt=MISSING",
    ]
    return any(m in flags_text for m in markers)


def conservative_valid_from_flags(flags_text: str) -> Optional[int]:
    """
    Returns:
      1 if looks valid
      0 if looks invalid
      None if unknown (no flags)
    """
    if not flags_text:
        return None
    rv = parse_run_valid(flags_text)
    if rv is not None:
        return rv
    return 0 if flags_markers_present(flags_text) else 1


def parse_chunk_valid(flags_text: str) -> Optional[int]:
    if not flags_text:
        return None
    m = re.search(r"^chunk_valid\s*=\s*([01])\s*$", flags=re.MULTILINE, string=flags_text)
    return int(m.group(1)) if m else None


# -----------------------------
# Discovery and path inference
# -----------------------------

def _raw_top(raw_root: Path) -> Path:
    """Normalize raw_root so both of these work:

    - raw_root = <PROJ_ROOT>/data      -> raw_top = <PROJ_ROOT>/data/raw
    - raw_root = <PROJ_ROOT>/data/raw  -> raw_top = <PROJ_ROOT>/data/raw
    """
    if (raw_root / "raw").exists():
        return raw_root / "raw"
    if raw_root.name == "raw" and raw_root.exists():
        return raw_root
    return raw_root / "raw"


def discover_run_dirs(raw_root: Path, scenario: str) -> List[Path]:
    """Discovers run directories in your *actual* layout.

    Baseline (run_single_ap.sh):
      <raw_top>/<scenario>/baseline/<ap>/<band>/<point>/<run_id>/00_meta.txt

    Stability (stability_runner):
      <raw_top>/<scenario>/stability/<run_id>/00_meta.txt
    """
    raw_top = _raw_top(raw_root)
    base = raw_top / scenario
    if not base.exists():
        return []

    out: List[Path] = []

    # Baseline runs
    base_baseline = base / "baseline"
    if base_baseline.exists():
        out.extend([p for p in base_baseline.rglob("*") if p.is_dir() and (p / "00_meta.txt").exists()])

    # Stability runs (one directory per run)
    base_stab = base / "stability"
    if base_stab.exists():
        out.extend([p for p in base_stab.iterdir() if p.is_dir() and (p / "00_meta.txt").exists()])

    return sorted(set(out))


def infer_band_point_from_path(run_dir: Path) -> Tuple[str, str]:
    """
    Robust best-effort inference.

    Baseline runs layout (run_single_ap.sh):
      .../raw/<scenario>/baseline/<ap>/<band>/<point>/<run_id>

    Stability runs layout (stability_runner):
      .../raw/<scenario>/stability/<run_id>

    Returns: (band, point)
    """
    parts = list(run_dir.parts)
    try:
        idx = parts.index("raw")
        # Expect: raw/<scenario>/(baseline|stability)/...
        if len(parts) <= idx + 2:
            return "", ""
        mode = parts[idx + 2].lower() if len(parts) > idx + 2 else ""

        if mode == "baseline":
            # raw/scenario/baseline/ap/band/point/run_id
            if len(parts) >= idx + 7:
                band = parts[idx + 4]
                point = parts[idx + 5]
                return band, point
        elif mode == "stability":
            # no band/point in path typically; infer from run_id if possible
            b, p = infer_band_point_from_run_id(run_dir.name)
            return b, p
    except Exception:
        pass
    return "", ""


def infer_band_point_from_run_id(run_id: str) -> Tuple[str, str]:
    """Best-effort parse for names like: u7pro_2p4g_far_STABILITY_2026..."""
    s = str(run_id).lower()
    band = ""
    point = ""

    # band tokens commonly used in your project
    for b in ("2p4g", "5g", "6g"):
        if f"_{b}_" in s or s.endswith(f"_{b}") or s.startswith(f"{b}_"):
            band = b
            break
    # point tokens
    for p in ("near", "mid", "far"):
        if f"_{p}_" in s or s.endswith(f"_{p}") or s.startswith(f"{p}_"):
            point = p
            break
    return band, point


def infer_run_type_from_artifacts(run_dir: Path, run_id: str) -> str:
    """
    Primary: detect stability via artifacts.
    Secondary: detect via run_id containing 'STABILITY'.
    """
    if (run_dir / "timeseries" / "chunk_index.tsv").exists():
        return "stability"
    if (run_dir / "timeseries" / "chunks").exists():
        return "stability"
    if "STABILITY" in str(run_id).upper():
        return "stability"
    return "single"


# -----------------------------
# QC ingestion (check_runs.sh outputs)
# -----------------------------

_QC_SEVERITY = {"OK": 0, "WARN": 1, "FAIL": 2}

def load_qc_reports(qc_root: Path) -> pd.DataFrame:
    """
    Loads all qc_runs.tsv under qc_root recursively and returns one table.
    Expected columns include: run_id, status, run_dir
    """
    files = sorted(qc_root.rglob("qc_runs.tsv"))
    if not files:
        return pd.DataFrame([])
    dfs = []
    for f in files:
        try:
            df = pd.read_csv(f, sep="\t", dtype=str)
            df["qc_file"] = str(f)
            dfs.append(df)
        except Exception:
            continue
    if not dfs:
        return pd.DataFrame([])
    out = pd.concat(dfs, ignore_index=True)
    out["status"] = out.get("status", "").astype(str).str.upper()
    out["run_id"] = out.get("run_id", "").astype(str)
    return out


def qc_map_best_status(df_qc: pd.DataFrame) -> Dict[str, str]:
    """
    If multiple qc entries exist for the same run_id, take the *worst* status:
      FAIL > WARN > OK
    """
    if df_qc.empty:
        return {}
    m: Dict[str, str] = {}
    for _, r in df_qc.iterrows():
        rid = str(r.get("run_id", "")).strip()
        st = str(r.get("status", "")).strip().upper()
        if not rid or st not in _QC_SEVERITY:
            continue
        if rid not in m:
            m[rid] = st
        else:
            if _QC_SEVERITY[st] > _QC_SEVERITY[m[rid]]:
                m[rid] = st
    return m


# -----------------------------
# UDP sweep samples (FIX: 12_udp_*.json)
# -----------------------------

def _guess_offered_rate_from_udp_filename(stem: str) -> Optional[str]:
    # stems are like: 12_udp_200M or 12_udp_100_5M (dot replaced with _)
    label = stem.replace("12_udp_", "")
    m = re.match(r"^(\d+(?:_\d+)?)([KMG])?$", label, re.IGNORECASE)
    if not m:
        return None
    num = m.group(1).replace("_", ".")
    unit = m.group(2) or ""
    return f"{num}{unit}"


def compute_udp_capacity_for_run(run_dir: Path, loss_threshold: float) -> float:
    candidates_bps: List[float] = []
    for f in run_dir.glob("12_udp_*.json"):
        offered = _guess_offered_rate_from_udp_filename(f.stem)
        if not offered:
            continue
        offered_bps = rate_to_bps(offered)
        if offered_bps is None:
            continue
        st = parse_iperf_udp(f)
        lf = st.get("loss_frac")
        if lf is None:
            continue
        if lf <= loss_threshold:
            candidates_bps.append(offered_bps)
    if not candidates_bps:
        return math.nan
    return float(max(candidates_bps)) / 1e6


def build_udp_sweep_samples(run_dir: Path, meta: Dict[str, str], testbed_id: str) -> pd.DataFrame:
    rows: List[Dict[str, object]] = []
    for f in sorted(run_dir.glob("12_udp_*.json")):
        offered = _guess_offered_rate_from_udp_filename(f.stem)
        offered_bps = rate_to_bps(offered) if offered else None
        st = parse_iperf_udp(f)
        rows.append({
            "testbed_id": testbed_id,
            "scenario": meta.get("scenario", ""),
            "ap": meta.get("ap", ""),
            "band": meta.get("band", ""),
            "point": meta.get("point", ""),
            "run_id": meta.get("run_id", run_dir.name),
            "file": f.name,
            "offered_rate_str": offered,
            "offered_mbps": mbps_from_bps(offered_bps) if offered_bps is not None else math.nan,
            "achieved_mbps": mbps_from_bps(st.get("bps")),
            "loss_frac": st.get("loss_frac"),
            "jitter_ms": st.get("jitter_ms"),
            "lost_packets": st.get("lost"),
            "packets": st.get("pkts"),
        })
    return pd.DataFrame(rows)


# -----------------------------
# Stability chunk parsing (TCP+UDP)
# -----------------------------

def parse_stability_chunk_index(run_dir: Path) -> Optional[pd.DataFrame]:
    p = run_dir / "timeseries" / "chunk_index.tsv"
    if not p.exists():
        return None
    try:
        return pd.read_csv(p, sep="\t")
    except Exception:
        return None


def parse_stability_chunk_stats(run_dir: Path) -> Tuple[int, int, int, float]:
    df = parse_stability_chunk_index(run_dir)
    if df is not None and "chunk_valid" in df.columns:
        total = int(len(df))
        valid = int((df["chunk_valid"].astype(str) == "1").sum())
        invalid = total - valid
        ratio = float(invalid) / float(total) if total else math.nan
        return total, valid, invalid, ratio

    chunks_dir = run_dir / "timeseries" / "chunks"
    if not chunks_dir.exists():
        return 0, 0, 0, math.nan

    total = valid = invalid = 0
    for qc in chunks_dir.rglob("qc_flags.txt"):
        total += 1
        v = parse_chunk_valid(read_text(qc))
        if v == 1:
            valid += 1
        else:
            invalid += 1
    ratio = float(invalid) / float(total) if total else math.nan
    return total, valid, invalid, ratio


def parse_chunk_metrics(chunk_dir: Path) -> Dict[str, object]:
    qc_txt = read_text(chunk_dir / "qc_flags.txt")
    cv = parse_chunk_valid(qc_txt)
    chunk_valid = int(cv) if cv in (0, 1) else -1

    # iperf per chunk can be TCP or UDP (stability_runner supports both)
    ip_any = parse_iperf_any(chunk_dir / "iperf.json")
    thr_mbps = mbps_from_bps(ip_any.get("bps"))
    retr = ip_any.get("retransmits")
    loss = ip_any.get("loss_frac")
    jit = ip_any.get("jitter_ms")
    mode = ip_any.get("mode")

    rtt_ap = parse_ping_times_ms(chunk_dir / "ping_under_load_to_AP.txt")
    rtt_srv = parse_ping_times_ms(chunk_dir / "ping_under_load_to_server.txt")

    ap_med, ap_p95, ap_p99, ap_n = med_p95_p99(rtt_ap)
    sv_med, sv_p95, sv_p99, sv_n = med_p95_p99(rtt_srv)

    flags_excerpt = ""
    if qc_txt:
        lines = [ln.strip() for ln in qc_txt.splitlines() if ln.strip()]
        flags_excerpt = " | ".join(lines[:8])[:500]

    return {
        "chunk_valid": chunk_valid,
        "chunk_flags_excerpt": flags_excerpt,
        "chunk_mode": mode or "",
        "chunk_throughput_mbps": float(thr_mbps),
        "chunk_retransmits": float(retr) if retr is not None else math.nan,
        "chunk_loss_frac": float(loss) if loss is not None else math.nan,
        "chunk_jitter_ms": float(jit) if jit is not None else math.nan,
        "chunk_rtt_ap_median_ms": float(ap_med),
        "chunk_rtt_ap_p95_ms": float(ap_p95),
        "chunk_rtt_ap_p99_ms": float(ap_p99),
        "chunk_rtt_ap_n": int(ap_n),
        "chunk_rtt_srv_median_ms": float(sv_med),
        "chunk_rtt_srv_p95_ms": float(sv_p95),
        "chunk_rtt_srv_p99_ms": float(sv_p99),
        "chunk_rtt_srv_n": int(sv_n),
    }


def build_stability_chunks_master(run_dir: Path, meta: Dict[str, str], testbed_id: str) -> pd.DataFrame:
    chunks_root = run_dir / "timeseries" / "chunks"
    if not chunks_root.exists():
        return pd.DataFrame([])

    idx_df = parse_stability_chunk_index(run_dir)
    idx_map: Dict[str, Dict[str, object]] = {}
    if idx_df is not None and len(idx_df) > 0:
        cand = [c for c in idx_df.columns if c.lower() in ("chunk_id", "chunk", "chunk_name", "name", "chunkdir", "chunk_dir")]
        key_col = cand[0] if cand else None
        if key_col:
            for _, r in idx_df.iterrows():
                idx_map[str(r[key_col])] = r.to_dict()

    rows: List[Dict[str, object]] = []
    for chunk_dir in sorted([p for p in chunks_root.iterdir() if p.is_dir()]):
        chunk_id = chunk_dir.name
        row: Dict[str, object] = {
            "testbed_id": testbed_id,
            "scenario": meta.get("scenario", ""),
            "ap": meta.get("ap", ""),
            "band": meta.get("band", ""),
            "point": meta.get("point", ""),
            "run_id": meta.get("run_id", run_dir.name),
            "chunk_id": chunk_id,
        }
        idx_info = idx_map.get(chunk_id) or idx_map.get(chunk_id.replace("chunk_", ""))
        if isinstance(idx_info, dict):
            for k, v in idx_info.items():
                row[f"index_{k}"] = v
        row.update(parse_chunk_metrics(chunk_dir))
        rows.append(row)

    return pd.DataFrame(rows)


def chunks_qc_report(df_chunks: pd.DataFrame) -> pd.DataFrame:
    if df_chunks.empty:
        return pd.DataFrame([])
    rows = []
    for (band, point, run_id), g in df_chunks.groupby(["band", "point", "run_id"], dropna=False):
        total = int(len(g))
        valid = int((g["chunk_valid"] == 1).sum())
        invalid = int((g["chunk_valid"] == 0).sum())
        unknown = int((g["chunk_valid"] == -1).sum())
        rows.append({
            "band": band,
            "point": point,
            "run_id": run_id,
            "chunks_total": total,
            "chunks_valid": valid,
            "chunks_invalid": invalid,
            "chunks_unknown": unknown,
            "invalid_ratio": (invalid / total) if total else math.nan,
            "missing_throughput": int(pd.to_numeric(g["chunk_throughput_mbps"], errors="coerce").isna().sum()),
            "missing_rtt_ap": int(g["chunk_rtt_ap_n"].eq(0).sum()),
            "missing_rtt_srv": int(g["chunk_rtt_srv_n"].eq(0).sum()),
        })
    return pd.DataFrame(rows).sort_values(["band", "point", "run_id"])


# -----------------------------
# Station/link snapshot extraction (best-effort)
# -----------------------------

def parse_iw_link_snapshot(path: Path) -> Dict[str, object]:
    """
    Best-effort parser for 'iw dev <iface> link' outputs.
    """
    txt = read_text(path)
    out: Dict[str, object] = {}
    if not txt:
        return out

    m = re.search(r"Connected to\s+([0-9a-f:]{17})", txt, re.IGNORECASE)
    if m:
        out["bssid"] = m.group(1).lower()
    m = re.search(r"SSID:\s*(.+)$", txt, re.MULTILINE)
    if m:
        out["ssid"] = m.group(1).strip()
    m = re.search(r"freq:\s*(\d+)", txt)
    if m:
        out["freq_mhz"] = int(m.group(1))
    m = re.search(r"signal:\s*([-0-9.]+)\s*dBm", txt)
    if m:
        out["signal_dbm"] = float(m.group(1))
    m = re.search(r"tx bitrate:\s*([0-9.]+)\s*MBit/s", txt)
    if m:
        out["tx_bitrate_mbps"] = float(m.group(1))
    m = re.search(r"rx bitrate:\s*([0-9.]+)\s*MBit/s", txt)
    if m:
        out["rx_bitrate_mbps"] = float(m.group(1))
    return out


# -----------------------------
# Data model (stable)
# -----------------------------

@dataclass
class RunRow:
    # Identity
    testbed_id: str
    scenario: str
    ap: str
    band: str
    point: str
    run_id: str
    run_type: str  # single | stability

    # Validity (two sources)
    run_valid: int           # from flags/heuristics: 1/0/-1
    run_valid_source: str    # flags|heuristic|missing
    qc_status: str           # OK|WARN|FAIL|MISSING
    qc_approved: int         # 1 if allowed for analysis (based on qc policy), else 0

    # Soft issues indicator (even if qc_approved==1)
    warn: int
    flags_excerpt: str

    # TCP KPIs (T2)
    tcp_dl_mbps: float
    tcp_ul_mbps: float
    tcp_dl_retransmits: float
    tcp_ul_retransmits: float
    tcp_dl_seconds: float
    tcp_ul_seconds: float

    # Under-load KPI (T5)
    load_mode_detected: str   # tcp|udp|""
    load_mbps: float
    load_loss_frac: float
    load_jitter_ms: float

    # RTT KPIs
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

    # UDP sweep (T3)
    udp_has_sweep: int
    udp_capacity_mbps_at_loss_thr: float

    # Link snapshots (best-effort)
    link_before_signal_dbm: float
    link_after_signal_dbm: float
    link_before_tx_mbps: float
    link_after_tx_mbps: float
    link_before_rx_mbps: float
    link_after_rx_mbps: float

    # Stability summary
    stab_chunks_total: int
    stab_chunks_valid: int
    stab_chunks_invalid: int
    stab_invalid_ratio: float


# -----------------------------
# Aggregation outputs
# -----------------------------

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
            vals = pd.to_numeric(g[col], errors="coerce").replace([np.inf, -np.inf], np.nan).dropna().tolist()
            med, q1, q3 = median_iqr([float(v) for v in vals])
            return {"n": len(vals), "median": med, "q1": q1, "q3": q3}

        dl = agg_col("tcp_dl_mbps")
        ul = agg_col("tcp_ul_mbps")
        rb = agg_col("rtt_base_median_ms")
        la = agg_col("rtt_load_ap_median_ms")
        la99 = agg_col("rtt_load_ap_p99_ms")
        ucap = agg_col("udp_capacity_mbps_at_loss_thr")
        lmb = agg_col("load_mbps")

        warn_count = int(pd.to_numeric(g["warn"], errors="coerce").fillna(0).sum())
        total = int(len(g))

        rows.append({
            "band": band, "point": point,
            "runs_total": total,
            "runs_warn": warn_count,

            "tcp_dl_mbps_median": dl["median"], "tcp_dl_mbps_q1": dl["q1"], "tcp_dl_mbps_q3": dl["q3"], "tcp_dl_n": dl["n"],
            "tcp_ul_mbps_median": ul["median"], "tcp_ul_mbps_q1": ul["q1"], "tcp_ul_mbps_q3": ul["q3"], "tcp_ul_n": ul["n"],

            "load_mbps_median": lmb["median"], "load_mbps_q1": lmb["q1"], "load_mbps_q3": lmb["q3"], "load_n": lmb["n"],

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
            "runs_qc_approved": int((g["qc_approved"] == 1).sum()),
            "runs_warn": int((g["warn"] == 1).sum()),
            "warn_ratio": float((g["warn"] == 1).sum()) / float(len(g)) if len(g) else math.nan,
            "missing_tcp_dl": int(pd.to_numeric(g["tcp_dl_mbps"], errors="coerce").isna().sum()),
            "missing_tcp_ul": int(pd.to_numeric(g["tcp_ul_mbps"], errors="coerce").isna().sum()),
            "missing_load": int(pd.to_numeric(g["load_mbps"], errors="coerce").isna().sum()),
            "missing_rtt_base": int(g["rtt_base_n"].eq(0).sum()),
            "missing_rtt_load_ap": int(g["rtt_load_ap_n"].eq(0).sum()),
            "missing_udp_cap": int(pd.to_numeric(g["udp_capacity_mbps_at_loss_thr"], errors="coerce").isna().sum()),
            "stability_runs": int((g["run_type"] == "stability").sum()),
        })
    return pd.DataFrame(rows).sort_values(["band", "point"])


# -----------------------------
# Plot-ready long tables
# -----------------------------

def make_kpi_long(df_runs: pd.DataFrame) -> pd.DataFrame:
    metrics = [
        ("tcp_dl_mbps", "Mbps"),
        ("tcp_ul_mbps", "Mbps"),
        ("tcp_dl_retransmits", "count"),
        ("tcp_ul_retransmits", "count"),
        ("load_mbps", "Mbps"),
        ("load_loss_frac", "ratio"),
        ("load_jitter_ms", "ms"),
        ("rtt_base_median_ms", "ms"),
        ("rtt_load_ap_median_ms", "ms"),
        ("rtt_load_ap_p99_ms", "ms"),
        ("udp_capacity_mbps_at_loss_thr", "Mbps"),
        ("link_before_signal_dbm", "dBm"),
        ("link_after_signal_dbm", "dBm"),
        ("stab_invalid_ratio", "ratio"),
    ]
    base_cols = ["testbed_id", "scenario", "ap", "band", "point", "run_id", "run_type", "warn", "run_valid", "qc_status", "qc_approved"]
    rows: List[pd.DataFrame] = []
    for col, unit in metrics:
        if col not in df_runs.columns:
            continue
        tmp = df_runs[base_cols + [col]].copy()
        tmp = tmp.rename(columns={col: "value"})
        tmp["metric"] = col
        tmp["unit"] = unit
        rows.append(tmp)
    if not rows:
        return pd.DataFrame([])
    out = pd.concat(rows, ignore_index=True)
    out["value"] = pd.to_numeric(out["value"], errors="coerce")
    return out


def make_scenario_long(df_scenario: pd.DataFrame) -> pd.DataFrame:
    value_cols = [c for c in df_scenario.columns if c.endswith(("_median", "_q1", "_q3"))]
    rows: List[pd.DataFrame] = []
    for c in value_cols:
        m = re.match(r"^(.*)_(median|q1|q3)$", c)
        if not m:
            continue
        metric = m.group(1)
        stat = m.group(2)
        tmp = df_scenario[["band", "point", c]].copy()
        tmp = tmp.rename(columns={c: "value"})
        tmp["metric"] = metric
        tmp["stat"] = stat
        rows.append(tmp)
    return pd.concat(rows, ignore_index=True) if rows else pd.DataFrame([])


def make_chunks_long(df_chunks: pd.DataFrame) -> pd.DataFrame:
    if df_chunks.empty:
        return pd.DataFrame([])
    base_cols = ["testbed_id", "scenario", "ap", "band", "point", "run_id", "chunk_id", "chunk_valid", "chunk_mode"]
    metrics = [
        ("chunk_throughput_mbps", "Mbps"),
        ("chunk_retransmits", "count"),
        ("chunk_loss_frac", "ratio"),
        ("chunk_jitter_ms", "ms"),
        ("chunk_rtt_ap_median_ms", "ms"),
        ("chunk_rtt_srv_median_ms", "ms"),
    ]
    rows: List[pd.DataFrame] = []
    for col, unit in metrics:
        if col not in df_chunks.columns:
            continue
        tmp = df_chunks[base_cols + [col]].copy()
        tmp = tmp.rename(columns={col: "value"})
        tmp["metric"] = col
        tmp["unit"] = unit
        rows.append(tmp)
    return pd.concat(rows, ignore_index=True) if rows else pd.DataFrame([])


# -----------------------------
# Asset index (optional)
# -----------------------------

def build_assets_index(run_dir: Path, meta: Dict[str, str], testbed_id: str) -> Dict[str, object]:
    """
    Records which artifacts exist and their relative paths.
    """
    def rel(p: Path) -> str:
        try:
            return str(p.relative_to(run_dir))
        except Exception:
            return str(p)

    files = {
        "meta": run_dir / "00_meta.txt",
        "validity": run_dir / "13_validity_flags.txt",
        "tcp_dl": run_dir / "06_iperf3_tcp_DL.json",
        "tcp_ul": run_dir / "07_iperf3_tcp_UL.json",
        "load": run_dir / "08_iperf3_under_load.json",
        "ping_base": run_dir / "05_ping_baseline_to_server.txt",
        "ping_load_ap": run_dir / "09_ping_under_load_to_AP.txt",
        "ping_load_srv": run_dir / "09b_ping_under_load_to_server.txt",
        "link_before": run_dir / "03_link_before.txt",
        "link_after": run_dir / "10_link_after.txt",
        "stability_chunk_index": run_dir / "timeseries" / "chunk_index.tsv",
        "stability_rtt_server_ping": run_dir / "timeseries" / "rtt_server_ping.txt",
    }

    out: Dict[str, object] = {
        "testbed_id": testbed_id,
        "scenario": meta.get("scenario", ""),
        "ap": meta.get("ap", ""),
        "band": meta.get("band", ""),
        "point": meta.get("point", ""),
        "run_id": meta.get("run_id", run_dir.name),
        "run_dir": str(run_dir),
    }

    for k, p in files.items():
        out[f"has_{k}"] = int(p.exists() and p.is_file())
        out[f"path_{k}"] = rel(p) if p.exists() else ""

    udp_files = sorted(run_dir.glob("12_udp_*.json"))
    out["udp_files_n"] = int(len(udp_files))
    out["udp_files_list"] = ";".join([rel(f) for f in udp_files]) if udp_files else ""
    return out


# -----------------------------
# README
# -----------------------------

def write_readme(out_dir: Path) -> None:
    text = """# Derived outputs (extractor stage)

This folder contains analysis-ready tables extracted from raw run directories.

## Core
- runs_master.csv
  - One row per run (wide, rich). Includes qc_status and qc_approved.
- runs_kpi.csv
  - Compact run-level KPI subset.
- scenario_summary.csv
  - Aggregated median/q1/q3 per band/point (single runs).
- qc_report.csv
  - Missingness + WARN ratios per band/point.
- manifest.json
  - Provenance, parameters, and output paths.

## Plot inputs (tidy/long)
Folder: plot_inputs/
- kpi_long.csv
- scenario_long.csv

## UDP sweep
Folder: udp/
- udp_sweep_samples.csv

## Stability
Folder: stability/
- run_level_summary.csv
- chunks_master.csv
- chunks_long.csv
- chunks_qc_report.csv

## Asset index (optional)
- assets_index.csv
"""
    (out_dir / "README_outputs.md").write_text(text, encoding="utf-8")


# -----------------------------
# Per-run extraction
# -----------------------------

def parse_one_run(
    run_dir: Path,
    default_scenario: str,
    default_ap: str,
    loss_threshold: float,
    testbed_id: str,
    qc_status_map: Dict[str, str],
    qc_allow_warn: bool,
    require_qc: bool,
) -> Tuple[RunRow, Dict[str, str], pd.DataFrame, Optional[pd.DataFrame], Dict[str, object]]:
    meta = parse_kv_meta(read_text(run_dir / "00_meta.txt"))

    scenario = meta.get("scenario", default_scenario)
    ap = meta.get("ap", default_ap)
    band = meta.get("band", "")
    point = meta.get("point", "")
    run_id = meta.get("run_id", run_dir.name)

    if not band or not point:
        b2, p2 = infer_band_point_from_path(run_dir)
        band = band or b2
        point = point or p2

    meta.setdefault("scenario", scenario)
    meta.setdefault("ap", ap)
    meta.setdefault("band", band)
    meta.setdefault("point", point)
    meta.setdefault("run_id", run_id)

    flags_text = read_text(run_dir / "13_validity_flags.txt")
    rv = parse_run_valid(flags_text)
    if rv is not None:
        run_valid = int(rv)
        run_valid_source = "flags"
    else:
        hv = conservative_valid_from_flags(flags_text)
        if hv is None:
            run_valid = -1
            run_valid_source = "missing"
        else:
            run_valid = int(hv)
            run_valid_source = "heuristic"

    flags_excerpt = ""
    if flags_text:
        lines = [ln.strip() for ln in flags_text.splitlines() if ln.strip()]
        flags_excerpt = " | ".join(lines[:8])[:500]

    run_type = infer_run_type_from_artifacts(run_dir, run_id=run_id)

    # QC status from check_runs.sh output (if provided)
    qc_status = qc_status_map.get(run_id, "MISSING")
    qc_status = qc_status.upper() if qc_status else "MISSING"
    if qc_status not in _QC_SEVERITY and qc_status != "MISSING":
        qc_status = "MISSING"

    if require_qc and qc_status == "MISSING":
        qc_approved = 0
    else:
        if qc_status == "OK":
            qc_approved = 1
        elif qc_status == "WARN":
            qc_approved = 1 if qc_allow_warn else 0
        elif qc_status == "FAIL":
            qc_approved = 0
        else:
            qc_approved = 1 if run_valid == 1 else 0

    # Soft warn signal:
    warn = 0
    if qc_status == "WARN":
        warn = 1
    if run_valid == 1 and flags_markers_present(flags_text):
        warn = 1

    # T2: TCP DL/UL
    tcp_dl = parse_iperf_tcp(run_dir / "06_iperf3_tcp_DL.json")
    tcp_ul = parse_iperf_tcp(run_dir / "07_iperf3_tcp_UL.json")

    # T5: Under-load iperf (could be TCP or UDP depending on load_mode)
    load_any = parse_iperf_any(run_dir / "08_iperf3_under_load.json")
    load_mode = load_any.get("mode") or ""
    load_mbps = mbps_from_bps(load_any.get("bps"))
    load_loss = load_any.get("loss_frac")
    load_jit = load_any.get("jitter_ms")

    # RTT parsing
    rtt_base = parse_ping_times_ms(run_dir / "05_ping_baseline_to_server.txt")
    rtt_ap = parse_ping_times_ms(run_dir / "09_ping_under_load_to_AP.txt")
    rtt_srv = parse_ping_times_ms(run_dir / "09b_ping_under_load_to_server.txt")

    # For stability runs, prefer the long baseline ping time series if present
    if run_type == "stability":
        ts_ping = run_dir / "timeseries" / "rtt_server_ping.txt"
        if ts_ping.exists():
            rtt_base = parse_ping_times_ms(ts_ping)

    rb_med, rb_p95, rb_p99, rb_n = med_p95_p99(rtt_base)
    ap_med, ap_p95, ap_p99, ap_n = med_p95_p99(rtt_ap)
    sv_med, sv_p95, sv_p99, sv_n = med_p95_p99(rtt_srv)

    # UDP sweep (T3) — FIX: 12_udp_*.json
    udp_files = list(run_dir.glob("12_udp_*.json"))
    udp_has = 1 if len(udp_files) > 0 else 0
    udp_cap = compute_udp_capacity_for_run(run_dir, loss_threshold=loss_threshold) if udp_has else math.nan
    udp_samples_df = build_udp_sweep_samples(run_dir, meta, testbed_id=testbed_id) if udp_has else pd.DataFrame([])

    # Link snapshots (best-effort)
    link_before = parse_iw_link_snapshot(run_dir / "03_link_before.txt")
    link_after = parse_iw_link_snapshot(run_dir / "10_link_after.txt")

    lb_sig = float(link_before.get("signal_dbm")) if "signal_dbm" in link_before else math.nan
    la_sig = float(link_after.get("signal_dbm")) if "signal_dbm" in link_after else math.nan
    lb_tx = float(link_before.get("tx_bitrate_mbps")) if "tx_bitrate_mbps" in link_before else math.nan
    la_tx = float(link_after.get("tx_bitrate_mbps")) if "tx_bitrate_mbps" in link_after else math.nan
    lb_rx = float(link_before.get("rx_bitrate_mbps")) if "rx_bitrate_mbps" in link_before else math.nan
    la_rx = float(link_after.get("rx_bitrate_mbps")) if "rx_bitrate_mbps" in link_after else math.nan

    # Stability chunk exports
    stab_total = stab_valid = stab_invalid = 0
    stab_ratio = math.nan
    chunks_df: Optional[pd.DataFrame] = None
    if run_type == "stability":
        stab_total, stab_valid, stab_invalid, stab_ratio = parse_stability_chunk_stats(run_dir)
        chunks_df = build_stability_chunks_master(run_dir, meta, testbed_id=testbed_id)

    assets_idx = build_assets_index(run_dir, meta, testbed_id=testbed_id)

    row = RunRow(
        testbed_id=testbed_id,
        scenario=scenario,
        ap=ap,
        band=band,
        point=point,
        run_id=run_id,
        run_type=run_type,

        run_valid=int(run_valid),
        run_valid_source=run_valid_source,
        qc_status=qc_status,
        qc_approved=int(qc_approved),

        warn=int(warn),
        flags_excerpt=flags_excerpt,

        tcp_dl_mbps=mbps_from_bps(tcp_dl.get("bps")),
        tcp_ul_mbps=mbps_from_bps(tcp_ul.get("bps")),
        tcp_dl_retransmits=float(tcp_dl.get("retransmits")) if tcp_dl.get("retransmits") is not None else math.nan,
        tcp_ul_retransmits=float(tcp_ul.get("retransmits")) if tcp_ul.get("retransmits") is not None else math.nan,
        tcp_dl_seconds=float(tcp_dl.get("seconds")) if tcp_dl.get("seconds") is not None else math.nan,
        tcp_ul_seconds=float(tcp_ul.get("seconds")) if tcp_ul.get("seconds") is not None else math.nan,

        load_mode_detected=load_mode,
        load_mbps=float(load_mbps),
        load_loss_frac=float(load_loss) if load_loss is not None else math.nan,
        load_jitter_ms=float(load_jit) if load_jit is not None else math.nan,

        rtt_base_median_ms=rb_med,
        rtt_base_p95_ms=rb_p95,
        rtt_base_p99_ms=rb_p99,
        rtt_base_n=rb_n,

        rtt_load_ap_median_ms=ap_med,
        rtt_load_ap_p95_ms=ap_p95,
        rtt_load_ap_p99_ms=ap_p99,
        rtt_load_ap_n=ap_n,

        rtt_load_srv_median_ms=sv_med,
        rtt_load_srv_p95_ms=sv_p95,
        rtt_load_srv_p99_ms=sv_p99,
        rtt_load_srv_n=sv_n,

        udp_has_sweep=int(udp_has),
        udp_capacity_mbps_at_loss_thr=float(udp_cap) if not math.isnan(udp_cap) else math.nan,

        link_before_signal_dbm=lb_sig,
        link_after_signal_dbm=la_sig,
        link_before_tx_mbps=lb_tx,
        link_after_tx_mbps=la_tx,
        link_before_rx_mbps=lb_rx,
        link_after_rx_mbps=la_rx,

        stab_chunks_total=int(stab_total),
        stab_chunks_valid=int(stab_valid),
        stab_chunks_invalid=int(stab_invalid),
        stab_invalid_ratio=float(stab_ratio) if not math.isnan(stab_ratio) else math.nan,
    )
    return row, meta, udp_samples_df, chunks_df, assets_idx


# -----------------------------
# Main
# -----------------------------

def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--project-root", type=str, default=None,
                    help="Project root. Default: script/..")
    ap.add_argument("--raw-root", type=str, default=None,
                    help="Root that contains raw/. Default: env RAW_ROOT/DATA_ROOT/PROJECT_DATA_DIR or <project_root>/data")
    ap.add_argument("--env-file", action="append", default=[],
                    help="Path to .env file (can be repeated). Supports export KEY=VALUE.")
    ap.add_argument("--env-overwrite", action="store_true",
                    help="If set, env-file values overwrite existing shell env.")

    ap.add_argument("--scenario", type=str, default=None,
                    help="Scenario name. Default: env SCENARIO_DEFAULT or 'single-ap'")
    ap.add_argument("--ap", type=str, default=None,
                    help="AP name. Default: env AP_NAME_DEFAULT or AP")

    # QC integration
    ap.add_argument("--qc-root", type=str, default=None,
                    help="QC root dir that contains qc_runs.tsv files. Default: <project_root>/result/qc/")
    ap.add_argument("--require-qc", action="store_true",
                    help="If set, runs without QC status are NOT approved for aggregation.")
    ap.add_argument("--qc-allow-warn", action="store_true",
                    help="If set, QC status WARN is allowed (approved=1). Default: only OK is approved.")
    ap.add_argument("--include-warn", action="store_true",
                    help="Include warn runs in scenario aggregation (still flagged).")

    ap.add_argument("--loss-threshold", type=float, default=0.01,
                    help="UDP capacity: max offered rate with loss<=threshold.")
    ap.add_argument("--out-base", type=str, default=None,
                    help="Override base output dir. Default: <project_root>/result/derived/")
    ap.add_argument("--write-assets-index", action="store_true",
                    help="Write assets_index.csv (artifact inventory).")

    args = ap.parse_args()

    # Resolve project_root first
    script_dir = Path(__file__).resolve().parent
    project_root = Path(args.project_root).resolve() if args.project_root else (script_dir / "..").resolve()

    env_dir_default = project_root / "env"
    env_gen_dir_default = env_dir_default / "generated"

    def resolve_env_file(p: str) -> Path:
        x = Path(p).expanduser()
        if x.is_absolute():
            return x
        if x.exists():
            return x
        cand = env_dir_default / x
        if cand.exists():
            return cand
        cand = env_gen_dir_default / x
        if cand.exists():
            return cand
        return x

    # Load env files
    for ef in args.env_file:
        ef_path = resolve_env_file(ef)
        if not ef_path.exists():
            raise SystemExit(
                f"ERROR: env-file not found: {ef}\n"
                f"  tried: {Path(ef).expanduser()}\n"
                f"         {env_dir_default / ef}\n"
                f"         {env_gen_dir_default / ef}"
            )
        env_map = load_env_file(ef_path)
        apply_env(env_map, overwrite=bool(args.env_overwrite))

    # Raw root
    if args.raw_root:
        raw_root = Path(args.raw_root).resolve()
    else:
        rr = env_get("RAW_ROOT", "DATA_ROOT", "PROJECT_DATA_DIR")
        raw_root = Path(rr).resolve() if rr else (project_root / "data")

    # Scenario/AP
    scenario = args.scenario or env_get("SCENARIO_DEFAULT", default="single-ap") or "single-ap"
    ap_name = args.ap or env_get("AP_NAME_DEFAULT", "AP")
    if not ap_name:
        raise SystemExit("ERROR: AP is not provided. Use --ap or set AP_NAME_DEFAULT/AP in env.")

    testbed_id = env_get("TESTBED_ID", default="") or ""

    # QC load (optional but recommended)
    qc_root = Path(args.qc_root).resolve() if args.qc_root else (project_root / "result" / "qc")
    df_qc = load_qc_reports(qc_root) if qc_root.exists() else pd.DataFrame([])
    qc_status_map = qc_map_best_status(df_qc) if not df_qc.empty else {}

    # Output dirs
    out_base = Path(args.out_base).resolve() if args.out_base else (project_root / "result" / "derived")
    out_dir = (out_base / testbed_id / scenario / ap_name) if testbed_id else (out_base / scenario / ap_name)
    out_dir.mkdir(parents=True, exist_ok=True)

    plot_dir = out_dir / "plot_inputs"
    udp_dir = out_dir / "udp"
    stab_dir = out_dir / "stability"
    for d in (plot_dir, udp_dir, stab_dir):
        d.mkdir(parents=True, exist_ok=True)

    raw_top = _raw_top(raw_root)
    baseline_base = raw_top / scenario / "baseline" / ap_name
    stability_base = raw_top / scenario / "stability"

    if not baseline_base.exists() and not stability_base.exists():
        raise SystemExit(
            "ERROR: No raw data found for this scenario.\n"
            f"  expected baseline under : {baseline_base}\n"
            f"  expected stability under : {stability_base}\n"
            "Tip: pass --raw-root (either <PROJ_ROOT>/data OR <PROJ_ROOT>/data/raw) "
            "or set RAW_ROOT/DATA_ROOT/PROJECT_DATA_DIR in env."
        )

    run_dirs = discover_run_dirs(raw_root, scenario)
    if not run_dirs:
        raise SystemExit(
            "ERROR: No run directories found.\n"
            f"  baseline scanned : {baseline_base}\n"
            f"  stability scanned: {stability_base}"
        )

    rows: List[RunRow] = []
    udp_samples_all: List[pd.DataFrame] = []
    chunks_all: List[pd.DataFrame] = []
    stab_rows: List[Dict[str, object]] = []
    assets_rows: List[Dict[str, object]] = []

    for rd in sorted(run_dirs):
        row, meta, udp_df, chunks_df, assets_idx = parse_one_run(
            rd,
            default_scenario=scenario,
            default_ap=ap_name,
            loss_threshold=args.loss_threshold,
            testbed_id=testbed_id,
            qc_status_map=qc_status_map,
            qc_allow_warn=bool(args.qc_allow_warn),
            require_qc=bool(args.require_qc),
        )

        # Keep only the requested AP/scenario (stability dirs are shared under scenario/stability/)
        if row.ap != ap_name or row.scenario != scenario:
            continue

        rows.append(row)
        assets_rows.append(assets_idx)

        if not udp_df.empty:
            udp_samples_all.append(udp_df)
        if chunks_df is not None and not chunks_df.empty:
            chunks_all.append(chunks_df)

        if row.run_type == "stability":
            stab_rows.append({
                "testbed_id": testbed_id,
                "scenario": row.scenario,
                "ap": row.ap,
                "band": row.band,
                "point": row.point,
                "run_id": row.run_id,
                "qc_status": row.qc_status,
                "qc_approved": row.qc_approved,
                "warn": row.warn,
                "run_valid": row.run_valid,
                "run_valid_source": row.run_valid_source,
                "rtt_base_median_ms": row.rtt_base_median_ms,
                "rtt_base_p95_ms": row.rtt_base_p95_ms,
                "rtt_base_p99_ms": row.rtt_base_p99_ms,
                "rtt_base_n": row.rtt_base_n,
                "stab_chunks_total": row.stab_chunks_total,
                "stab_chunks_valid": row.stab_chunks_valid,
                "stab_chunks_invalid": row.stab_chunks_invalid,
                "stab_invalid_ratio": row.stab_invalid_ratio,
            })

    if not rows:
        raise SystemExit(
            f"ERROR: No runs found for scenario='{scenario}' ap='{ap_name}' under: {raw_top / scenario}\n"
            f"Check your --scenario/--ap values or pass the correct --raw-root."
        )

    df_master = pd.DataFrame([asdict(r) for r in rows])

    # Always write master outputs
    df_master.to_csv(out_dir / "runs_master.csv", index=False)

    # Compact KPI view
    kpi_cols = [
        "testbed_id", "scenario", "ap", "band", "point", "run_id", "run_type",
        "qc_status", "qc_approved", "warn", "run_valid", "run_valid_source",
        "tcp_dl_mbps", "tcp_ul_mbps",
        "load_mode_detected", "load_mbps", "load_loss_frac", "load_jitter_ms",
        "rtt_base_median_ms", "rtt_load_ap_median_ms", "rtt_load_ap_p99_ms",
        "udp_capacity_mbps_at_loss_thr",
        "link_before_signal_dbm", "link_after_signal_dbm",
        "stab_invalid_ratio",
    ]
    kpi_cols = [c for c in kpi_cols if c in df_master.columns]
    df_kpi = df_master[kpi_cols].copy()
    df_kpi.to_csv(out_dir / "runs_kpi.csv", index=False)

    # Aggregation policy:
    # - Only QC-approved runs (qc_approved==1)
    # - Exclude warn runs unless --include-warn
    df_used = df_master[df_master["qc_approved"] == 1].copy()
    if not args.include_warn:
        df_used = df_used[df_used["warn"] == 0].copy()

    scen = agg_scenario(df_used[df_used["run_type"] == "single"].copy())
    scen.to_csv(out_dir / "scenario_summary.csv", index=False)

    qc_tbl = qc_report(df_master)
    qc_tbl.to_csv(out_dir / "qc_report.csv", index=False)

    # Plot-ready long tables
    kpi_long = make_kpi_long(df_master)
    if not kpi_long.empty:
        kpi_long.to_csv(plot_dir / "kpi_long.csv", index=False)

    scen_long = make_scenario_long(scen)
    if not scen_long.empty:
        scen_long.to_csv(plot_dir / "scenario_long.csv", index=False)

    # UDP sweep samples
    udp_samples = pd.concat(udp_samples_all, ignore_index=True) if udp_samples_all else pd.DataFrame([])
    if not udp_samples.empty:
        udp_samples.to_csv(udp_dir / "udp_sweep_samples.csv", index=False)

    # Stability outputs
    if stab_rows:
        pd.DataFrame(stab_rows).to_csv(stab_dir / "run_level_summary.csv", index=False)

    df_chunks = pd.concat(chunks_all, ignore_index=True) if chunks_all else pd.DataFrame([])
    if not df_chunks.empty:
        df_chunks.to_csv(stab_dir / "chunks_master.csv", index=False)
        chunks_long = make_chunks_long(df_chunks)
        if not chunks_long.empty:
            chunks_long.to_csv(stab_dir / "chunks_long.csv", index=False)
        cqc = chunks_qc_report(df_chunks)
        if not cqc.empty:
            cqc.to_csv(stab_dir / "chunks_qc_report.csv", index=False)

    # Optional assets index
    if args.write_assets_index:
        pd.DataFrame(assets_rows).to_csv(out_dir / "assets_index.csv", index=False)

    # README
    write_readme(out_dir)

    # Manifest (with provenance)
    manifest = {
        "created_utc": pd.Timestamp.utcnow().isoformat(),
        "script_path": str(Path(__file__).resolve()),
        "script_sha256_first_1mb": sha256_file(Path(__file__).resolve(), max_bytes=1024 * 1024),
        "project_root": str(project_root),
        "raw_root": str(raw_root),
        "scenario": scenario,
        "ap": ap_name,
        "testbed_id": testbed_id,
        "loss_threshold": float(args.loss_threshold),

        "qc": {
            "qc_root": str(qc_root),
            "qc_reports_found": int(0 if df_qc.empty else len(df_qc)),
            "require_qc": bool(args.require_qc),
            "qc_allow_warn": bool(args.qc_allow_warn),
        },

        "counts": {
            "runs_found": int(len(df_master)),
            "runs_qc_approved": int((df_master["qc_approved"] == 1).sum()) if "qc_approved" in df_master else 0,
            "runs_used_in_aggregation": int(len(df_used)),
            "include_warn_in_aggregation": bool(args.include_warn),
            "stability_runs_found": int((df_master["run_type"] == "stability").sum()) if "run_type" in df_master else 0,
        },

        "outputs": {
            "out_dir": str(out_dir),
            "runs_master_csv": str(out_dir / "runs_master.csv"),
            "runs_kpi_csv": str(out_dir / "runs_kpi.csv"),
            "scenario_summary_csv": str(out_dir / "scenario_summary.csv"),
            "qc_report_csv": str(out_dir / "qc_report.csv"),
            "readme": str(out_dir / "README_outputs.md"),
            "plot_inputs": {
                "kpi_long_csv": str(plot_dir / "kpi_long.csv") if not kpi_long.empty else None,
                "scenario_long_csv": str(plot_dir / "scenario_long.csv") if not scen_long.empty else None,
            },
            "udp": {
                "udp_sweep_samples_csv": str(udp_dir / "udp_sweep_samples.csv") if not udp_samples.empty else None,
            },
            "stability": {
                "run_level_summary_csv": str(stab_dir / "run_level_summary.csv") if stab_rows else None,
                "chunks_master_csv": str(stab_dir / "chunks_master.csv") if not df_chunks.empty else None,
                "chunks_long_csv": str(stab_dir / "chunks_long.csv") if not df_chunks.empty else None,
                "chunks_qc_report_csv": str(stab_dir / "chunks_qc_report.csv") if not df_chunks.empty else None,
            },
            "assets_index_csv": str(out_dir / "assets_index.csv") if args.write_assets_index else None,
        },
    }
    (out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2), encoding="utf-8")

    print("DONE")
    print(f"Out dir        : {out_dir}")
    print(f"Runs master    : {out_dir / 'runs_master.csv'}")
    print(f"Runs KPI       : {out_dir / 'runs_kpi.csv'}")
    print(f"Scenario       : {out_dir / 'scenario_summary.csv'}")
    print(f"QC report      : {out_dir / 'qc_report.csv'}")
    print(f"QC-approved    : {(df_master['qc_approved'] == 1).sum()} / {len(df_master)}")
    print(f"Used in agg    : {len(df_used)} (include_warn={bool(args.include_warn)})")
    if args.require_qc and (df_master["qc_status"] == "MISSING").any():
        print("NOTE: require-qc is ON and some runs had qc_status=MISSING => excluded from aggregation.")


if __name__ == "__main__":
    main()
