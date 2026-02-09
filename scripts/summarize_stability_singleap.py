#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
============================================================
Stability-Only Wi-Fi Dataset Collector (Single-AP)
============================================================

This script collects and normalizes Stability-only Wi-Fi measurements
for a single AP and exports analysis-ready artifacts for reporting,
plotting, and quality checks.

------------------------------------------------------------
Purpose
------------------------------------------------------------
- Extract chunk-level metrics from Stability runs
- Build run-level summaries for key KPIs (Throughput / RTT / Quality)
- Export RTT time-series for temporal stability analysis
- Log warnings for missing, malformed, or unreadable inputs
- Generate schema + manifest for reproducibility and traceability

------------------------------------------------------------
Default Paths
------------------------------------------------------------
Input:
  /home/lord/projet-ter/data/raw/single-ap/stability/<ap-name>

Output:
  /home/lord/projet-ter/results/single-ap/<ap-name>/stability

------------------------------------------------------------
Generated Files
------------------------------------------------------------
- stability_chunks.csv
    One row per chunk (iperf / ping / iw / qc details)

- stability_run_summary.csv
    One row per run (chunk counts, throughput/latency summaries, validity)

- stability_rtt_timeseries.csv
    Run-level RTT time-series samples

- warnings.csv
    Data-quality and parsing warnings (missing files, parse issues, etc.)

- schema.json
    Column definitions and units for produced CSV files

- manifest.json
    Execution metadata (paths, row counts, timestamps, notes)

------------------------------------------------------------
Usage
------------------------------------------------------------
Default mode:
  python3 summarize_stability_singleap.py --ap <ap_name>

Example:
  python3 summarize_stability_singleap.py --ap AUT_B

With custom input/output roots:
  python3 summarize_stability_singleap.py \
      --ap AUT_B \
      --stability-root /home/lord/projet-ter/data/raw/single-ap/stability \
      --results-root /home/lord/projet-ter/results/single-ap

Strict mode (exit code 2 if any warning is produced):
  python3 summarize_stability_singleap.py --ap AUT_B --strict

------------------------------------------------------------
Notes
------------------------------------------------------------
- Stability-only scope (does not process baseline/heatmap datasets).
- Raw input files are never modified.
- Parsing is best-effort; always review warnings.csv for data issues.
"""


from __future__ import annotations

import argparse
import datetime as dt
import json
import re
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Tuple

import pandas as pd


# =============================
# Defaults
# =============================
DEFAULT_PROJECT_ROOT = Path("/home/lord/projet-ter")
DEFAULT_SCENARIO = "single-ap"
DEFAULT_STABILITY_ROOT = DEFAULT_PROJECT_ROOT / "data" / "raw" / DEFAULT_SCENARIO / "stability"
DEFAULT_RESULTS_ROOT = DEFAULT_PROJECT_ROOT / "results" / DEFAULT_SCENARIO


# =============================
# Progress helper
# =============================
@dataclass
class Progress:
    total: int
    label: str = ""
    done: int = 0
    _last_pct: int = -1
    _last_len: int = 0
    _t0: float = 0.0

    def step(self, status: str = "OK") -> None:
        if self.total <= 0:
            return

        if self._t0 == 0.0:
            self._t0 = time.time()

        self.done += 1
        pct = int((self.done / self.total) * 100)
        if self.done >= self.total:
            pct = 100

        if pct == self._last_pct and self.done < self.total:
            return
        self._last_pct = pct

        elapsed = max(time.time() - self._t0, 1e-9)
        rate = self.done / elapsed
        remain = max(self.total - self.done, 0)
        eta_s = int(remain / rate) if rate > 0 else 0

        msg = f"[{self.label}] {pct:3d}% ({self.done}/{self.total}) ETA~{eta_s:4d}s -> {status}"
        pad = max(self._last_len - len(msg), 0)
        self._last_len = len(msg)

        sys.stdout.write("\r" + msg + (" " * pad))
        sys.stdout.flush()

        if self.done >= self.total:
            sys.stdout.write("\n")
            sys.stdout.flush()


# =============================
# Generic utils
# =============================
def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def safe_read_text(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except Exception:
        return ""


def parse_kv_text(text: str) -> Dict[str, str]:
    out: Dict[str, str] = {}
    for line in text.splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        m = re.match(r"^\s*([^:=]+?)\s*[:=]\s*(.*?)\s*$", s)
        if m:
            k = re.sub(r"\s+", "_", m.group(1).strip())
            v = m.group(2).strip()
            out[k] = v
    return out


def parse_kv_file(path: Path) -> Dict[str, str]:
    return parse_kv_text(safe_read_text(path))


def to_float(x: Any) -> Optional[float]:
    try:
        if x is None:
            return None
        return float(x)
    except Exception:
        return None


def to_int(x: Any) -> Optional[int]:
    try:
        if x is None:
            return None
        return int(x)
    except Exception:
        return None


def prefix_keys(d: Dict[str, Any], prefix: str) -> Dict[str, Any]:
    return {f"{prefix}{k}": v for k, v in d.items()}


def percentiles(values: List[float], ps: List[float]) -> Dict[str, Optional[float]]:
    if not values:
        return {f"p{int(p)}": None for p in ps}
    s = sorted(values)
    n = len(s)
    out: Dict[str, Optional[float]] = {}
    for p in ps:
        if n == 1:
            out[f"p{int(p)}"] = s[0]
            continue
        k = (p / 100.0) * (n - 1)
        f = int(k)
        c = min(f + 1, n - 1)
        if f == c:
            out[f"p{int(p)}"] = s[f]
        else:
            out[f"p{int(p)}"] = s[f] + (s[c] - s[f]) * (k - f)
    return out


def first_existing(base: Path, names: Iterable[str]) -> Path:
    names_list = list(names)
    for n in names_list:
        p = base / n
        if p.exists():
            return p
    return base / names_list[0]


# =============================
# ping parsers
# =============================
PING_TIME_RE = re.compile(r"time[=<]([0-9.]+)\s*ms")
PING_SUMMARY_RE = re.compile(
    r"(?P<tx>\d+)\s+packets transmitted,\s+(?P<rx>\d+)\s+(?:packets )?received,\s+(?P<loss>[0-9.]+)%\s+packet loss"
)
PING_RTT_RE = re.compile(r"rtt min/avg/max/(?:mdev|stddev)\s*=\s*([0-9.]+)/([0-9.]+)/([0-9.]+)/([0-9.]+)\s*ms")


def parse_ping_file(path: Path) -> Dict[str, Any]:
    if not path.exists():
        return {}
    text = safe_read_text(path)

    samples = [to_float(m.group(1)) for m in PING_TIME_RE.finditer(text)]
    samples = [x for x in samples if x is not None]

    out: Dict[str, Any] = {
        "samples_n": len(samples),
        "rtt_ms_min_sample": min(samples) if samples else None,
        "rtt_ms_max_sample": max(samples) if samples else None,
    }

    pp = percentiles(samples, [50, 90, 95, 99])
    out["p50_ms"] = pp["p50"]
    out["p90_ms"] = pp["p90"]
    out["p95_ms"] = pp["p95"]
    out["p99_ms"] = pp["p99"]

    msum = PING_SUMMARY_RE.search(text)
    if msum:
        out["tx"] = to_int(msum.group("tx"))
        out["rx"] = to_int(msum.group("rx"))
        out["loss_percent"] = to_float(msum.group("loss"))

    mrtt = PING_RTT_RE.search(text)
    if mrtt:
        out["rtt_min_ms"] = to_float(mrtt.group(1))
        out["rtt_avg_ms"] = to_float(mrtt.group(2))
        out["rtt_max_ms"] = to_float(mrtt.group(3))
        out["rtt_mdev_ms"] = to_float(mrtt.group(4))

    return out


def parse_rtt_timeseries(path: Path) -> Tuple[pd.DataFrame, Dict[str, Any]]:
    """
    Best-effort parser for timeseries/rtt_server_ping.txt
    Supports:
      - ping lines (time=.. ms)
      - generic rows: <t> <rtt_ms> [...]
    """
    if not path.exists():
        return pd.DataFrame(), {}

    text = safe_read_text(path)
    rows: List[Dict[str, Any]] = []

    ping_vals = [to_float(m.group(1)) for m in PING_TIME_RE.finditer(text)]
    ping_vals = [v for v in ping_vals if v is not None]

    if ping_vals:
        for i, rtt in enumerate(ping_vals):
            rows.append({"seq": i, "t": None, "rtt_ms": rtt, "source": "ping"})
    else:
        for i, line in enumerate(text.splitlines()):
            s = line.strip()
            if not s or s.startswith("#"):
                continue
            parts = re.split(r"[\t ,]+", s)
            if len(parts) < 2:
                continue
            t0 = parts[0]
            rtt = to_float(parts[1])
            if rtt is None:
                continue
            rows.append({"seq": i, "t": t0, "rtt_ms": rtt, "source": "cols"})

    df = pd.DataFrame(rows)
    stats: Dict[str, Any] = {}

    if not df.empty and "rtt_ms" in df.columns:
        vals = df["rtt_ms"].dropna().astype(float).tolist()
        stats["samples_n"] = int(len(vals))
        if vals:
            stats["p50_ms"] = percentiles(vals, [50])["p50"]
            stats["p95_ms"] = percentiles(vals, [95])["p95"]
            stats["p99_ms"] = percentiles(vals, [99])["p99"]
            stats["min_ms"] = float(min(vals))
            stats["max_ms"] = float(max(vals))

    return df, stats


# =============================
# iperf parser
# =============================
def parse_iperf3_json(path: Path) -> Dict[str, Any]:
    if not path.exists():
        return {}

    try:
        data = json.loads(safe_read_text(path))
    except Exception:
        return {"parse_error": "invalid_json"}

    out: Dict[str, Any] = {}
    proto = data.get("start", {}).get("test_start", {}).get("protocol")
    if isinstance(proto, str):
        out["protocol"] = proto.upper()

    sum_sent = data.get("end", {}).get("sum_sent", {}) or data.get("end", {}).get("sum", {}) or {}
    sum_recv = data.get("end", {}).get("sum_received", {}) or {}

    seconds = sum_sent.get("seconds")
    if seconds is None:
        seconds = data.get("end", {}).get("sum", {}).get("seconds")
    out["seconds"] = to_float(seconds)

    out["sent_bps"] = to_float(sum_sent.get("bits_per_second"))
    out["recv_bps"] = to_float(sum_recv.get("bits_per_second"))
    out["retransmits"] = to_int(sum_sent.get("retransmits"))

    rtt_ms_mean = None
    rtt_ms_min = None
    rtt_ms_max = None

    streams = data.get("end", {}).get("streams", [])
    if isinstance(streams, list) and streams:
        s0 = streams[0] if isinstance(streams[0], dict) else {}
        sender = s0.get("sender", {}) if isinstance(s0.get("sender", {}), dict) else {}

        if "mean_rtt" in sender:
            rtt_ms_mean = to_float(sender.get("mean_rtt"))
            rtt_ms_min = to_float(sender.get("min_rtt"))
            rtt_ms_max = to_float(sender.get("max_rtt"))
            if rtt_ms_mean and rtt_ms_mean > 1000:
                rtt_ms_mean /= 1000.0
            if rtt_ms_min and rtt_ms_min > 1000:
                rtt_ms_min /= 1000.0
            if rtt_ms_max and rtt_ms_max > 1000:
                rtt_ms_max /= 1000.0

        udp = s0.get("udp", {}) if isinstance(s0.get("udp", {}), dict) else {}
        if udp:
            out["udp_jitter_ms"] = to_float(udp.get("jitter_ms") or udp.get("jitter"))
            out["udp_lost_packets"] = to_int(udp.get("lost_packets"))
            out["udp_packets"] = to_int(udp.get("packets"))
            out["udp_lost_percent"] = to_float(udp.get("lost_percent"))

    out["rtt_ms_mean"] = rtt_ms_mean
    out["rtt_ms_min"] = rtt_ms_min
    out["rtt_ms_max"] = rtt_ms_max

    if out.get("protocol") == "UDP":
        for cand in [
            data.get("end", {}).get("sum", {}),
            data.get("end", {}).get("sum_received", {}),
            data.get("end", {}).get("sum_sent", {}),
        ]:
            if isinstance(cand, dict):
                if out.get("udp_jitter_ms") is None:
                    out["udp_jitter_ms"] = to_float(cand.get("jitter_ms") or cand.get("jitter"))
                if out.get("udp_lost_packets") is None:
                    out["udp_lost_packets"] = to_int(cand.get("lost_packets"))
                if out.get("udp_packets") is None:
                    out["udp_packets"] = to_int(cand.get("packets"))
                if out.get("udp_lost_percent") is None:
                    out["udp_lost_percent"] = to_float(cand.get("lost_percent"))

    return out


# =============================
# iw parsers
# =============================
def _parse_bitrate_line(prefix: str, text: str) -> Dict[str, Any]:
    out: Dict[str, Any] = {}
    m = re.search(rf"{re.escape(prefix)} bitrate:\s*(.+)$", text, re.MULTILINE)
    if not m:
        return out
    line = m.group(1).strip()

    mm = re.search(r"([0-9.]+)\s*MBit/s", line)
    if mm:
        out[f"{prefix}_mbps"] = to_float(mm.group(1))

    mode = None
    if re.search(r"\bEHT\b|\bEHT-MCS\b", line, re.IGNORECASE):
        mode = "EHT"
    elif re.search(r"\bHE\b|\bHE-MCS\b", line, re.IGNORECASE):
        mode = "HE"
    elif re.search(r"\bVHT\b|\bVHT-MCS\b", line, re.IGNORECASE):
        mode = "VHT"
    out[f"{prefix}_mode"] = mode

    mmcs = re.search(r"\b(?:MCS|HE-MCS|VHT-MCS|EHT-MCS)\s+(\d+)\b", line, re.IGNORECASE)
    out[f"{prefix}_mcs"] = to_int(mmcs.group(1)) if mmcs else None

    mnss = re.search(r"\bNSS\s+(\d+)\b", line, re.IGNORECASE)
    out[f"{prefix}_nss"] = to_int(mnss.group(1)) if mnss else None

    mbw = re.search(r"\b(\d+)\s*MHz\b", line)
    out[f"{prefix}_bw_mhz"] = to_int(mbw.group(1)) if mbw else None

    gi = None
    mgi = re.search(r"\bGI\s+([0-9.]+)\b", line, re.IGNORECASE)
    if mgi:
        gi = to_float(mgi.group(1))
    elif re.search(r"\bshort GI\b", line, re.IGNORECASE):
        gi = 0.4
    out[f"{prefix}_gi_ns"] = gi

    return out


def parse_iw_link(path: Path) -> Dict[str, Any]:
    if not path.exists():
        return {}
    text = safe_read_text(path)
    out: Dict[str, Any] = {}

    ms = re.search(r"signal:\s*(-?\d+)\s*dBm", text)
    if ms:
        out["signal_dbm"] = to_int(ms.group(1))

    mf = re.search(r"freq:\s*(\d+)", text)
    if mf:
        out["freq_mhz"] = to_int(mf.group(1))

    mb = re.search(r"Connected to\s+([0-9a-f:]{17})", text, re.IGNORECASE)
    if mb:
        out["bssid"] = mb.group(1).lower()

    msid = re.search(r"SSID:\s*(.+)$", text, re.MULTILINE)
    if msid:
        out["ssid"] = msid.group(1).strip()

    out.update(_parse_bitrate_line("tx", text))
    out.update(_parse_bitrate_line("rx", text))
    return out


def parse_iw_station(path: Path) -> Dict[str, Any]:
    if not path.exists():
        return {}
    text = safe_read_text(path)
    out: Dict[str, Any] = {}

    patterns = [
        ("tx_retries", r"tx retries:\s*(\d+)", to_int),
        ("tx_failed", r"tx failed:\s*(\d+)", to_int),
        ("rx_bytes", r"rx bytes:\s*(\d+)", to_int),
        ("tx_bytes", r"tx bytes:\s*(\d+)", to_int),
        ("inactive_ms", r"inactive time:\s*(\d+)\s*ms", to_int),
        ("signal_avg_dbm", r"signal avg:\s*(-?\d+)\s*dBm", to_int),
        ("expected_throughput_mbps", r"expected throughput:\s*(\d+)\s*Mbps", to_int),
    ]
    for key, pat, caster in patterns:
        m = re.search(pat, text)
        if m:
            out[key] = caster(m.group(1))

    out.update(_parse_bitrate_line("tx", text))
    out.update(_parse_bitrate_line("rx", text))
    return out


# =============================
# validity parser
# =============================
def parse_flags_file(path: Path) -> Dict[str, Any]:
    if not path.exists():
        return {"valid_bool": None, "valid_key": None, "valid_reason": None, "flags_raw": None}

    text = safe_read_text(path).strip()
    if not text:
        return {"valid_bool": None, "valid_key": None, "valid_reason": None, "flags_raw": ""}

    kv: Dict[str, str] = {}
    for line in text.splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        m = re.match(r"^\s*([^:=\s]+)\s*[:=]\s*(.*?)\s*$", s)
        if m:
            kv[m.group(1).strip().lower()] = m.group(2).strip().lower()

    def parse_bool(v: str) -> Optional[bool]:
        if v in {"1", "true", "yes", "y", "ok", "pass", "passed", "success"}:
            return True
        if v in {"0", "false", "no", "n", "fail", "failed", "invalid", "error"}:
            return False
        return None

    key_candidates = ["valid", "run_valid", "chunk_valid", "qc_valid", "is_valid", "success", "ok", "passed", "pass"]
    valid = None
    valid_key = None
    for k in key_candidates:
        if k in kv:
            b = parse_bool(kv[k])
            if b is not None:
                valid = b
                valid_key = k
                break

    if valid is None:
        tl = text.lower()
        if re.search(r"\b(invalid|failed|fail|error)\b", tl):
            valid = False
        elif re.search(r"\b(valid|passed|pass|success|ok)\b", tl):
            valid = True

    reason = None
    for line in text.splitlines():
        ll = line.lower()
        if any(w in ll for w in ["reason", "error", "invalid", "fail", "drop", "timeout"]):
            reason = line.strip()
            break

    return {
        "valid_bool": valid,
        "valid_key": valid_key,
        "valid_reason": reason,
        "flags_raw": text[:1000],
    }


# =============================
# Stability collector helpers
# =============================
STAB_TOP_FILES = {
    "meta": ["00_meta.txt"],
    "versions": ["01_versions.txt"],
    "event_log": ["90_event_log.txt"],
    "summary": ["99_summary.txt"],
}


def infer_stability_runs(ap_root: Path) -> List[Path]:
    """
    Supports both layouts:
      A) .../stability/<ap>/timeseries/...   (single run at ap_root)
      B) .../stability/<ap>/<run-id>/timeseries/... (multiple run dirs)
    """
    if (ap_root / "timeseries").exists():
        return [ap_root]

    runs: List[Path] = []
    for p in sorted([x for x in ap_root.iterdir() if x.is_dir()]):
        if (p / "timeseries").exists():
            runs.append(p)
    return runs


def parse_chunk_index_tsv(path: Path) -> pd.DataFrame:
    if not path.exists():
        return pd.DataFrame()
    try:
        return pd.read_csv(path, sep="\t")
    except Exception:
        try:
            return pd.read_csv(path)
        except Exception:
            return pd.DataFrame()


def normalize_band_token(b: Optional[str]) -> Optional[str]:
    if b is None:
        return None
    bl = b.lower().replace(".", "").replace(" ", "")
    if bl in {"2p4g", "24g", "24"}:
        return "2.4G"
    if bl in {"5g", "5"}:
        return "5G"
    if bl in {"6g", "6"}:
        return "6G"
    return b


def build_chunk_index_map(chunk_index: pd.DataFrame) -> Dict[str, Dict[str, Any]]:
    if chunk_index.empty:
        return {}

    cols = list(chunk_index.columns)
    key_col = None
    for cand in ["chunk_id", "chunk", "id", "chunk_index"]:
        if cand in cols:
            key_col = cand
            break
    if key_col is None:
        key_col = cols[0]

    mp: Dict[str, Dict[str, Any]] = {}
    for _, r in chunk_index.iterrows():
        key_raw = r.get(key_col)
        if pd.isna(key_raw):
            continue
        key_s = str(key_raw).strip()
        rd = r.to_dict()

        mp[key_s] = rd

        mnum = re.match(r"^\d+$", key_s)
        if mnum:
            n = int(key_s)
            mp[str(n)] = rd
            mp[f"{n:04d}"] = rd
            mp[f"chunk_{n:04d}"] = rd

        mchunk = re.match(r"^chunk_(\d+)$", key_s)
        if mchunk:
            n = int(mchunk.group(1))
            mp[str(n)] = rd
            mp[f"{n:04d}"] = rd

    return mp


def add_iperf_artifacts(
    row: Dict[str, Any],
    warnings: List[Dict[str, Any]],
    file_path: Path,
    prefix: str,
    ctx: Dict[str, Any],
) -> Dict[str, Any]:
    row[f"{prefix}_present"] = file_path.exists()

    data = parse_iperf3_json(file_path)
    parse_error = data.get("parse_error") if isinstance(data, dict) else None
    row[f"{prefix}_parse_error"] = parse_error

    sent_bps = data.get("sent_bps") if isinstance(data, dict) else None
    recv_bps = data.get("recv_bps") if isinstance(data, dict) else None
    has_throughput = (sent_bps is not None) or (recv_bps is not None)

    row[f"{prefix}_ok"] = bool(row[f"{prefix}_present"] and (parse_error is None) and has_throughput)

    if not row[f"{prefix}_present"]:
        warnings.append({**ctx, "scope": "stability", "warning": "missing_iperf_json", "file": str(file_path), "prefix": prefix})
    elif parse_error is not None:
        warnings.append({**ctx, "scope": "stability", "warning": "iperf_json_parse_error", "file": str(file_path), "prefix": prefix, "detail": parse_error})
    elif not has_throughput:
        warnings.append({**ctx, "scope": "stability", "warning": "iperf_missing_throughput_fields", "file": str(file_path), "prefix": prefix})

    return data if isinstance(data, dict) else {}


# =============================
# Main stability collector
# =============================
def collect_stability(
    stability_root: Path,
    ap_name: str,
    warnings: List[Dict[str, Any]],
) -> Tuple[pd.DataFrame, pd.DataFrame, pd.DataFrame]:
    """
    stability_root points to:
      /.../data/raw/single-ap/stability
    """
    ap_stab_dir = stability_root / ap_name
    if not ap_stab_dir.exists():
        warnings.append({"scope": "stability", "warning": "missing_ap_stability_dir", "path": str(ap_stab_dir), "ap_name": ap_name})
        return pd.DataFrame(), pd.DataFrame(), pd.DataFrame()

    run_dirs = infer_stability_runs(ap_stab_dir)
    if not run_dirs:
        warnings.append({"scope": "stability", "warning": "no_run_dirs_found", "path": str(ap_stab_dir), "ap_name": ap_name})
        return pd.DataFrame(), pd.DataFrame(), pd.DataFrame()

    prog = Progress(total=len(run_dirs), label="STABILITY")

    chunk_rows: List[Dict[str, Any]] = []
    run_summary_rows: List[Dict[str, Any]] = []
    rtt_ts_rows: List[Dict[str, Any]] = []

    for run_dir in run_dirs:
        run_id = run_dir.name
        run_row: Dict[str, Any] = {
            "scenario": DEFAULT_SCENARIO,
            "ap_name": ap_name,
            "stability_run_id": run_id,
            "run_path": str(run_dir),
        }

        # e.g. u7pro_2p4g_far_STABILITY_20260120T104500Z
        m = re.search(r"_(2p4g|2\.4g|24g|5g|6g)_(near|mid|far)_stability_(\d{8}T\d{6}Z)$", run_id, re.IGNORECASE)
        if m:
            run_row["band"] = normalize_band_token(m.group(1))
            run_row["point"] = m.group(2).lower()
            run_row["timestamp_utc"] = m.group(3)
        else:
            run_row["band"] = None
            run_row["point"] = None
            run_row["timestamp_utc"] = None
            warnings.append(
                {
                    "scope": "stability",
                    "warning": "run_id_pattern_unmatched",
                    "run_id": run_id,
                    "path": str(run_dir),
                    "ap_name": ap_name,
                }
            )

        try:
            # top-level files
            run_row.update(prefix_keys(parse_kv_file(first_existing(run_dir, STAB_TOP_FILES["meta"])), "meta_"))
            run_row.update(prefix_keys(parse_kv_file(first_existing(run_dir, STAB_TOP_FILES["versions"])), "ver_"))
            run_row["event_log_present"] = first_existing(run_dir, STAB_TOP_FILES["event_log"]).exists()
            run_row["summary_present"] = first_existing(run_dir, STAB_TOP_FILES["summary"]).exists()

            ts_dir = run_dir / "timeseries"
            chunk_index_path = ts_dir / "chunk_index.tsv"
            chunk_index = parse_chunk_index_tsv(chunk_index_path)
            if chunk_index.empty:
                warnings.append({"scope": "stability", "warning": "missing_or_unreadable_chunk_index", "run_id": run_id, "file": str(chunk_index_path)})

            idx_map = build_chunk_index_map(chunk_index)

            # run-level RTT series
            rtt_path = ts_dir / "rtt_server_ping.txt"
            df_rtt, rtt_stats = parse_rtt_timeseries(rtt_path)

            if rtt_path.exists() and df_rtt.empty:
                warnings.append({"scope": "stability", "warning": "rtt_timeseries_unreadable", "run_id": run_id, "file": str(rtt_path)})

            if not df_rtt.empty:
                for _, rr in df_rtt.iterrows():
                    rtt_ts_rows.append(
                        {
                            "scenario": DEFAULT_SCENARIO,
                            "ap_name": ap_name,
                            "stability_run_id": run_id,
                            "band": run_row.get("band"),
                            "point": run_row.get("point"),
                            "timestamp_utc": run_row.get("timestamp_utc"),
                            "seq": int(rr.get("seq")) if not pd.isna(rr.get("seq")) else None,
                            "t": rr.get("t"),
                            "rtt_ms": float(rr.get("rtt_ms")) if not pd.isna(rr.get("rtt_ms")) else None,
                            "source": rr.get("source"),
                            "file": str(rtt_path),
                        }
                    )

            run_row.update(prefix_keys(rtt_stats, "rtt_ts_"))

            chunks_dir = ts_dir / "chunks"
            if not chunks_dir.exists():
                warnings.append({"scope": "stability", "warning": "missing_chunks_dir", "run_id": run_id, "path": str(chunks_dir)})
                run_row["chunks_total"] = 0
                run_row["chunks_valid_for_stats"] = 0
                run_summary_rows.append(run_row)
                prog.step(status="FAIL")
                continue

            run_chunk_rows: List[Dict[str, Any]] = []

            for cdir in sorted([p for p in chunks_dir.iterdir() if p.is_dir()]):
                chunk_id = cdir.name
                crow: Dict[str, Any] = {
                    "scenario": DEFAULT_SCENARIO,
                    "ap_name": ap_name,
                    "stability_run_id": run_id,
                    "chunk_id": chunk_id,
                    "chunk_path": str(cdir),
                    "band": run_row.get("band"),
                    "point": run_row.get("point"),
                    "timestamp_utc": run_row.get("timestamp_utc"),
                }

                idx = idx_map.get(chunk_id)
                if idx:
                    for k, v in idx.items():
                        crow[f"idx_{k}"] = v
                else:
                    if not chunk_index.empty:
                        warnings.append(
                            {
                                "scope": "stability",
                                "warning": "chunk_not_in_chunk_index",
                                "run_id": run_id,
                                "chunk_id": chunk_id,
                                "file": str(chunk_index_path),
                            }
                        )

                # chunk files
                crow.update(prefix_keys(parse_kv_file(cdir / "meta.txt"), "chunkmeta_"))
                crow.update(parse_flags_file(cdir / "qc_flags.txt"))

                ctx = {"scenario": DEFAULT_SCENARIO, "ap_name": ap_name, "stability_run_id": run_id, "chunk_id": chunk_id}
                ip = add_iperf_artifacts(crow, warnings, cdir / "iperf.json", "iperf", ctx)
                for k, v in ip.items():
                    crow[f"iperf_{k}"] = v

                p_srv = parse_ping_file(cdir / "ping_under_load_to_server.txt")
                p_ap = parse_ping_file(cdir / "ping_under_load_to_AP.txt")
                crow.update(prefix_keys(p_srv, "ping_srv_"))
                crow.update(prefix_keys(p_ap, "ping_ap_"))

                crow.update(prefix_keys(parse_iw_link(cdir / "link_before.txt"), "link_before_"))
                crow.update(prefix_keys(parse_iw_link(cdir / "link_after.txt"), "link_after_"))
                crow.update(prefix_keys(parse_iw_station(cdir / "station_before.txt"), "sta_before_"))
                crow.update(prefix_keys(parse_iw_station(cdir / "station_after.txt"), "sta_after_"))

                run_chunk_rows.append(crow)
                chunk_rows.append(crow)

            # run summary from run_chunk_rows
            dfc = pd.DataFrame(run_chunk_rows)
            run_row["chunks_total"] = int(len(dfc))

            if not dfc.empty:
                valid_mask = dfc["valid_bool"] == True  # noqa: E712
                dfv = dfc[valid_mask].copy()
                run_row["chunks_valid_for_stats"] = int(len(dfv))

                # throughput stats
                if "iperf_recv_bps" in dfv.columns or "iperf_sent_bps" in dfv.columns:
                    if "iperf_recv_bps" in dfv.columns:
                        bps = dfv["iperf_recv_bps"].fillna(dfv.get("iperf_sent_bps"))
                    else:
                        bps = dfv.get("iperf_sent_bps")

                    bps = bps.dropna() if bps is not None else pd.Series([], dtype=float)
                    if not bps.empty:
                        run_row["throughput_mean_mbps"] = float(bps.mean() / 1e6)
                        run_row["throughput_p50_mbps"] = float(bps.quantile(0.50) / 1e6)
                        run_row["throughput_p95_mbps"] = float(bps.quantile(0.95) / 1e6)

                # per-chunk p95 ping (server)
                if "ping_srv_p95_ms" in dfv.columns:
                    p95s = dfv["ping_srv_p95_ms"].dropna()
                    if not p95s.empty:
                        run_row["ping_srv_p95_mean_ms"] = float(p95s.mean())
                        run_row["ping_srv_p95_p95_ms"] = float(p95s.quantile(0.95))
            else:
                run_row["chunks_valid_for_stats"] = 0

            run_summary_rows.append(run_row)
            prog.step(status="OK")

        except Exception as e:
            warnings.append(
                {
                    "scope": "stability",
                    "warning": "run_exception",
                    "run_id": run_id,
                    "detail": f"{type(e).__name__}: {e}",
                    "path": str(run_dir),
                }
            )
            # still push minimal summary row
            run_row["chunks_total"] = run_row.get("chunks_total", 0)
            run_row["chunks_valid_for_stats"] = run_row.get("chunks_valid_for_stats", 0)
            run_summary_rows.append(run_row)
            prog.step(status="FAIL")
            continue

    return pd.DataFrame(chunk_rows), pd.DataFrame(run_summary_rows), pd.DataFrame(rtt_ts_rows)


# =============================
# Writers / schema
# =============================
def df_to_csv(df: pd.DataFrame, path: Path) -> None:
    if df is None:
        df = pd.DataFrame()
    df.to_csv(path, index=False)


def write_json(path: Path, obj: Dict[str, Any]) -> None:
    path.write_text(json.dumps(obj, indent=2, ensure_ascii=False), encoding="utf-8")


def build_schema(
    df_chunks: pd.DataFrame,
    df_runs: pd.DataFrame,
    df_rtt_ts: pd.DataFrame,
) -> Dict[str, Any]:
    def cols(df: pd.DataFrame) -> List[str]:
        return list(df.columns) if df is not None and not df.empty else []

    return {
        "stability_chunks_csv": {"file": "stability_chunks.csv", "columns": cols(df_chunks)},
        "stability_run_summary_csv": {"file": "stability_run_summary.csv", "columns": cols(df_runs)},
        "stability_rtt_timeseries_csv": {"file": "stability_rtt_timeseries.csv", "columns": cols(df_rtt_ts)},
        "units": {
            "throughput": "bps (raw), Mbps (derived)",
            "latency": "ms",
            "signal": "dBm",
            "loss": "%",
            "bandwidth": "MHz",
        },
        "notes": [
            "Stability-only extractor.",
            "chunk_index.tsv is merged into idx_* columns (when readable).",
            "Best-effort parsing; inspect warnings.csv for missing/unparsed artifacts.",
            "MCS/NSS/BW/GI extraction depends on iw output format (kernel/driver dependent).",
        ],
    }


# =============================
# Main
# =============================
def main() -> None:
    parser = argparse.ArgumentParser(description="Collect stability Wi-Fi data into normalized CSV files.")
    parser.add_argument("--ap", "--ap-name", dest="ap_name", required=True, help="AP name (folder under stability)")
    parser.add_argument(
        "--stability-root",
        default=str(DEFAULT_STABILITY_ROOT),
        help=f"Stability root (default: {DEFAULT_STABILITY_ROOT})",
    )
    parser.add_argument(
        "--results-root",
        default=str(DEFAULT_RESULTS_ROOT),
        help=f"Results root (default: {DEFAULT_RESULTS_ROOT})",
    )
    parser.add_argument("--strict", action="store_true", help="Exit with code 2 if any warning exists.")
    args = parser.parse_args()

    ap_name = args.ap_name.strip()
    stability_root = Path(args.stability_root).expanduser().resolve()
    results_root = Path(args.results_root).expanduser().resolve()

    out_dir = results_root / ap_name / "stability"
    out_dir.mkdir(parents=True, exist_ok=True)

    warnings: List[Dict[str, Any]] = []

    df_chunks, df_runs, df_rtt_ts = collect_stability(
        stability_root=stability_root,
        ap_name=ap_name,
        warnings=warnings,
    )

    df_to_csv(df_chunks, out_dir / "stability_chunks.csv")
    df_to_csv(df_runs, out_dir / "stability_run_summary.csv")
    df_to_csv(df_rtt_ts, out_dir / "stability_rtt_timeseries.csv")
    df_to_csv(pd.DataFrame(warnings), out_dir / "warnings.csv")

    write_json(out_dir / "schema.json", build_schema(df_chunks, df_runs, df_rtt_ts))
    write_json(
        out_dir / "manifest.json",
        {
            "generated_at_utc": utc_now_iso(),
            "defaults": {
                "project_root": str(DEFAULT_PROJECT_ROOT),
                "scenario": DEFAULT_SCENARIO,
                "stability_root": str(DEFAULT_STABILITY_ROOT),
                "results_root": str(DEFAULT_RESULTS_ROOT),
            },
            "effective": {
                "ap_name": ap_name,
                "stability_root": str(stability_root),
                "results_root": str(results_root),
                "output_dir": str(out_dir),
            },
            "row_counts": {
                "stability_chunks": int(len(df_chunks)),
                "stability_run_summary": int(len(df_runs)),
                "stability_rtt_timeseries": int(len(df_rtt_ts)),
                "warnings": int(len(warnings)),
            },
            "notes": [
                "Raw files are never modified.",
                "Stability-only normalized export.",
                "Use warnings.csv for missing/invalid artifacts.",
            ],
        },
    )

    print(f"OK: stability data collected for AP='{ap_name}'")
    print(f"Output directory: {out_dir}")
    print(f"Warnings: {len(warnings)}")

    if args.strict and len(warnings) > 0:
        sys.exit(2)


if __name__ == "__main__":
    main()
