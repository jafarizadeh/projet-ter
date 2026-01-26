#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Thesis dataset extractor for Wi-Fi baseline + stability runs.

Outputs (under results/<scenario>/<ap>/<out_name>/):
- baseline_runs.csv
- baseline_ping_samples.csv
- baseline_udp_long.csv
- heatmap_runs.csv
- heatmap_udp_long.csv
- stability_chunks.csv
- stability_run_summary.csv
- stability_rtt_timeseries.csv
- warnings.csv
- schema.json
- manifest.json
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import re
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

import pandas as pd

import sys
import time
from dataclasses import dataclass


@dataclass
class Progress:
    total: int
    label: str = ""
    done: int = 0
    _last_pct: int = -1
    _last_len: int = 0
    _t0: float = 0.0

    def step(self, item: str = "", status: str = "OK") -> None:
        if self._t0 == 0.0:
            self._t0 = time.time()

        self.done += 1

        denom = self.total if self.total > 0 else 1
        pct = int((self.done / denom) * 100)
        if self.total > 0 and self.done >= self.total:
            pct = 100

        if pct == self._last_pct and (self.total <= 0 or self.done < self.total):
            return
        self._last_pct = pct

        elapsed = max(time.time() - self._t0, 1e-9)
        rate = self.done / elapsed
        remaining = max(self.total - self.done, 0)
        eta_s = int(remaining / rate) if rate > 0 else 0

        msg = f"{pct}% ({self.done}/{self.total}) ETA~{eta_s:3d}s -> {status}"
        pad = max(self._last_len - len(msg), 0)
        self._last_len = len(msg)

        sys.stdout.write("\r" + msg + (" " * pad))
        sys.stdout.flush()

        if self.total > 0 and self.done >= self.total:
            sys.stdout.write("\n")
            sys.stdout.flush()


# -----------------------------
# Defaults (as requested)
# -----------------------------
SCRIPT_DIR = Path(__file__).resolve().parent
DEFAULT_PROJ_ROOT_PATH = SCRIPT_DIR.parent  # => /home/lord/projet-ter
DEFAULT_PROJ_ROOT = str(DEFAULT_PROJ_ROOT_PATH)
DEFAULT_SCENARIO = "single-ap"


# -----------------------------
# Utils
# -----------------------------
def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def safe_read_text(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except FileNotFoundError:
        return ""


def parse_kv_text(text: str) -> Dict[str, str]:
    out: Dict[str, str] = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        m = re.match(r"^\s*([^:=]+?)\s*[:=]\s*(.*?)\s*$", line)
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


def prefix_keys(d: Dict[str, Any], prefix: str) -> Dict[str, Any]:
    return {f"{prefix}{k}": v for k, v in d.items()}


def first_existing(base: Path, names: List[str]) -> Path:
    """Return the first existing file among names under base; otherwise the first candidate."""
    for n in names:
        p = base / n
        if p.exists():
            return p
    return base / names[0]


# -----------------------------
# iperf3 parser
# -----------------------------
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
        out["iperf_protocol"] = proto.upper()

    seconds = data.get("end", {}).get("sum_sent", {}).get("seconds")
    if seconds is None:
        seconds = data.get("end", {}).get("sum", {}).get("seconds")
    out["seconds"] = to_float(seconds)

    sum_sent = data.get("end", {}).get("sum_sent", {}) or data.get("end", {}).get("sum", {}) or {}
    sum_recv = data.get("end", {}).get("sum_received", {}) or {}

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
            # some iperf3 builds report in usec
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

    # UDP totals can also appear in end.sum / end.sum_received / end.sum_sent
    if out.get("iperf_protocol") == "UDP":
        for cand in [
            data.get("end", {}).get("sum", {}),
            data.get("end", {}).get("sum_received", {}),
            data.get("end", {}).get("sum_sent", {}),
        ]:
            if isinstance(cand, dict):
                out.setdefault("udp_jitter_ms", to_float(cand.get("jitter_ms") or cand.get("jitter")))
                out.setdefault("udp_lost_packets", to_int(cand.get("lost_packets")))
                out.setdefault("udp_packets", to_int(cand.get("packets")))
                out.setdefault("udp_lost_percent", to_float(cand.get("lost_percent")))

    return out


# -----------------------------
# ping parsers
# -----------------------------
PING_TIME_RE = re.compile(r"time[=<]([0-9.]+)\s*ms")
PING_SUMMARY_RE = re.compile(
    r"(?P<tx>\d+)\s+packets transmitted,\s+(?P<rx>\d+)\s+(?:packets )?received,"
    r"\s+(?P<loss>[0-9.]+)%\s+packet loss"
)
PING_RTT_RE = re.compile(r"rtt min/avg/max/(?:mdev|stddev) = ([0-9.]+)/([0-9.]+)/([0-9.]+)/([0-9.]+)\s*ms")


def extract_ping_samples(path: Path) -> List[float]:
    if not path.exists():
        return []
    text = safe_read_text(path)
    vals = [to_float(m.group(1)) for m in PING_TIME_RE.finditer(text)]
    return [v for v in vals if v is not None]


def parse_ping_file(path: Path) -> Dict[str, Any]:
    if not path.exists():
        return {}
    text = safe_read_text(path)
    samples = [to_float(m.group(1)) for m in PING_TIME_RE.finditer(text)]
    samples = [x for x in samples if x is not None]

    out: Dict[str, Any] = {}
    out["ping_samples_n"] = len(samples)
    out["ping_rtt_ms_min_sample"] = min(samples) if samples else None
    out["ping_rtt_ms_max_sample"] = max(samples) if samples else None

    p = percentiles(samples, [50, 90, 95, 99])
    out["ping_p50_ms"] = p["p50"]
    out["ping_p90_ms"] = p["p90"]
    out["ping_p95_ms"] = p["p95"]
    out["ping_p99_ms"] = p["p99"]

    sm = PING_SUMMARY_RE.search(text)
    if sm:
        out["ping_tx"] = to_int(sm.group("tx"))
        out["ping_rx"] = to_int(sm.group("rx"))
        out["ping_loss_percent"] = to_float(sm.group("loss"))

    rttm = PING_RTT_RE.search(text)
    if rttm:
        out["ping_rtt_min_ms"] = to_float(rttm.group(1))
        out["ping_rtt_avg_ms"] = to_float(rttm.group(2))
        out["ping_rtt_max_ms"] = to_float(rttm.group(3))
        out["ping_rtt_mdev_ms"] = to_float(rttm.group(4))

    return out


def parse_rtt_timeseries(path: Path) -> Tuple[pd.DataFrame, Dict[str, Any]]:
    """
    Best-effort parser for stability/timeseries/rtt_server_ping.txt.
    Supports:
      - ping output (time=.. ms)
      - whitespace/tab CSV like: <t> <rtt_ms> [<...>]
    Returns (df, stats_dict).
    """
    if not path.exists():
        return pd.DataFrame(), {}

    text = safe_read_text(path)
    rows: List[Dict[str, Any]] = []

    # First try ping-like lines (time=.. ms)
    ping_vals = [to_float(m.group(1)) for m in PING_TIME_RE.finditer(text)]
    ping_vals = [v for v in ping_vals if v is not None]
    if ping_vals:
        for i, rtt in enumerate(ping_vals):
            rows.append({"seq": i, "t": None, "rtt_ms": rtt, "source": "ping"})
    else:
        # Try generic columns
        for i, line in enumerate(text.splitlines()):
            s = line.strip()
            if not s or s.startswith("#"):
                continue
            parts = re.split(r"[\t ,]+", s)
            if len(parts) >= 2:
                t0 = parts[0]
                r0 = parts[1]
                rtt = to_float(r0)
                if rtt is None:
                    continue
                t = None
                # accept float seconds or ISO-ish timestamps
                t = t0
                rows.append({"seq": i, "t": t, "rtt_ms": rtt, "source": "cols"})

    df = pd.DataFrame(rows)
    stats: Dict[str, Any] = {}
    if not df.empty and "rtt_ms" in df.columns:
        vals = df["rtt_ms"].dropna().astype(float).tolist()
        stats["rtt_samples_n"] = int(len(vals))
        if vals:
            stats["rtt_p50_ms"] = percentiles(vals, [50])["p50"]
            stats["rtt_p95_ms"] = percentiles(vals, [95])["p95"]
            stats["rtt_p99_ms"] = percentiles(vals, [99])["p99"]
            stats["rtt_min_ms"] = float(min(vals))
            stats["rtt_max_ms"] = float(max(vals))
    return df, stats


# -----------------------------
# iw parsers (best-effort, improved for MCS/NSS/BW/GI)
# -----------------------------
def _parse_bitrate_line(prefix: str, text: str) -> Dict[str, Any]:
    """
    Parse a tx/rx bitrate line from iw output.
    Extracts:
      - <prefix>_mbps
      - <prefix>_mcs, <prefix>_nss
      - <prefix>_bw_mhz
      - <prefix>_gi_ns (best-effort)
      - <prefix>_mode (HE/VHT/EHT/legacy best-effort)
    """
    out: Dict[str, Any] = {}

    # Find the line
    m = re.search(rf"{re.escape(prefix)} bitrate:\s*(.+)$", text, re.MULTILINE)
    if not m:
        return out

    line = m.group(1).strip()

    # Mbps
    mm = re.search(r"([0-9.]+)\s*MBit/s", line)
    if mm:
        out[f"{prefix}_mbps"] = to_float(mm.group(1))

    # Mode hints (not perfect)
    mode = None
    if re.search(r"\bEHT\b", line, re.IGNORECASE) or re.search(r"\bEHT-MCS\b", line, re.IGNORECASE):
        mode = "EHT"
    elif re.search(r"\bHE\b", line, re.IGNORECASE) or re.search(r"\bHE-MCS\b", line, re.IGNORECASE):
        mode = "HE"
    elif re.search(r"\bVHT\b", line, re.IGNORECASE) or re.search(r"\bVHT-MCS\b", line, re.IGNORECASE):
        mode = "VHT"
    out[f"{prefix}_mode"] = mode

    # MCS variants
    mcs = None
    mmcs = re.search(r"\b(?:MCS|HE-MCS|VHT-MCS|EHT-MCS)\s+(\d+)\b", line, re.IGNORECASE)
    if mmcs:
        mcs = to_int(mmcs.group(1))
    out[f"{prefix}_mcs"] = mcs

    # NSS
    nss = None
    mnss = re.search(r"\bNSS\s+(\d+)\b", line, re.IGNORECASE)
    if mnss:
        nss = to_int(mnss.group(1))
    out[f"{prefix}_nss"] = nss

    # Bandwidth
    bw = None
    mbw = re.search(r"\b(\d+)\s*MHz\b", line)
    if mbw:
        bw = to_int(mbw.group(1))
    out[f"{prefix}_bw_mhz"] = bw

    # Guard interval (varies by driver/kernel)
    gi = None
    mgi = re.search(r"\bGI\s+([0-9.]+)\b", line, re.IGNORECASE)
    if mgi:
        gi = to_float(mgi.group(1))
    elif re.search(r"\bshort GI\b", line, re.IGNORECASE):
        gi = 0.4  # heuristic label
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

    # bitrate lines (iw dev link sometimes includes tx/rx bitrate)
    out.update(_parse_bitrate_line("tx", text))
    out.update(_parse_bitrate_line("rx", text))

    return out


def parse_iw_station(path: Path) -> Dict[str, Any]:
    if not path.exists():
        return {}
    text = safe_read_text(path)
    out: Dict[str, Any] = {}

    for key, pattern, cast in [
        ("tx_retries", r"tx retries:\s*(\d+)", to_int),
        ("tx_failed", r"tx failed:\s*(\d+)", to_int),
        ("rx_bytes", r"rx bytes:\s*(\d+)", to_int),
        ("tx_bytes", r"tx bytes:\s*(\d+)", to_int),
        ("inactive_ms", r"inactive time:\s*(\d+)\s*ms", to_int),
        ("signal_avg_dbm", r"signal avg:\s*(-?\d+)\s*dBm", to_int),
        ("expected_throughput_mbps", r"expected throughput:\s*(\d+)\s*Mbps", to_int),
    ]:
        m = re.search(pattern, text)
        if m:
            out[key] = cast(m.group(1))

    # bitrate details (includes MCS/NSS/BW/GI in many kernels)
    out.update(_parse_bitrate_line("tx", text))
    out.update(_parse_bitrate_line("rx", text))

    return out


# -----------------------------
# QC flags parser
# -----------------------------
def parse_flags_file(path: Path) -> Dict[str, Any]:
    if not path.exists():
        return {"valid_bool": None, "valid_reason": None, "flags_raw": None}

    text = safe_read_text(path).strip()
    if not text:
        return {"valid_bool": None, "valid_reason": None, "flags_raw": ""}

    lower = text.lower()

    kv: Dict[str, str] = {}
    for line in text.splitlines():
        line_s = line.strip()
        if not line_s or line_s.startswith("#"):
            continue
        m = re.match(r"^\s*([^:=\s]+)\s*[:=]\s*(.*?)\s*$", line_s)
        if m:
            k = m.group(1).strip().lower()
            v = m.group(2).strip().lower()
            kv[k] = v

    key_candidates = ["valid", "run_valid", "chunk_valid", "qc_valid", "is_valid", "success", "ok", "passed", "pass"]

    def parse_bool_token(v: str) -> Optional[bool]:
        if v is None:
            return None
        v = v.strip().lower()
        if v in {"1", "true", "yes", "y", "ok", "pass", "passed", "success"}:
            return True
        if v in {"0", "false", "no", "n", "fail", "failed", "invalid", "error"}:
            return False
        return None

    valid = None
    valid_key = None
    for k in key_candidates:
        if k in kv:
            b = parse_bool_token(kv[k])
            if b is not None:
                valid = b
                valid_key = k
                break

    if valid is None:
        if re.search(r"\b(invalid|failed|fail|error)\b", lower):
            valid = False
        elif re.search(r"\b(valid|passed|pass|success|ok)\b", lower):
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
        "flags_raw": text[:800],
    }


# -----------------------------
# Shared: iperf artifact adder
# -----------------------------
def add_iperf_artifacts(
    row: Dict[str, Any],
    warnings: List[Dict[str, Any]],
    scope: str,
    file_path: Path,
    prefix: str,
    ctx: Dict[str, Any],
) -> Dict[str, Any]:
    row[f"{prefix}_present"] = file_path.exists()
    data = parse_iperf3_json(file_path)

    row[f"{prefix}_parse_error"] = None
    if isinstance(data, dict) and "parse_error" in data:
        row[f"{prefix}_parse_error"] = data.get("parse_error")

    sent_bps = data.get("sent_bps") if isinstance(data, dict) else None
    recv_bps = data.get("recv_bps") if isinstance(data, dict) else None
    has_tp = (sent_bps is not None) or (recv_bps is not None)

    row[f"{prefix}_ok"] = bool(row[f"{prefix}_present"] and (row[f"{prefix}_parse_error"] is None) and has_tp)

    if not row[f"{prefix}_present"]:
        warnings.append({**ctx, "scope": scope, "warning": "missing_iperf_json", "file": str(file_path), "prefix": prefix})
    elif row[f"{prefix}_parse_error"] is not None:
        warnings.append(
            {**ctx, "scope": scope, "warning": "iperf_json_parse_error", "file": str(file_path), "prefix": prefix, "detail": row[f"{prefix}_parse_error"]}
        )
    elif not has_tp:
        warnings.append({**ctx, "scope": scope, "warning": "iperf_missing_throughput_fields", "file": str(file_path), "prefix": prefix})

    return data


# -----------------------------
# Baseline collector
# -----------------------------
BASELINE_FILES = {
    "meta": ["00_meta.txt"],
    "versions": ["01_versions.txt"],
    # allow start/before naming variants:
    "link_before": ["03_link_before.txt", "03_link_start.txt", "03_link_start.txt"],
    "station_before": ["04_station_before.txt", "04_station_start.txt", "04_station_start.txt"],
    "ping_baseline_server": ["05_ping_baseline_to_server.txt", "ping_baseline_to_server.txt", "rtt_server_ping.txt"],
    "tcp_dl_json": ["06_iperf3_tcp_DL.json", "iperf3_tcp_DL.json"],
    "tcp_ul_json": ["07_iperf3_tcp_UL.json", "iperf3_tcp_UL.json"],
    "under_load_json": ["08_iperf3_under_load.json", "iperf3_under_load.json", "iperf.json"],
    "ping_ul_ap": ["09_ping_under_load_to_AP.txt", "ping_under_load_to_AP.txt"],
    "ping_ul_server": ["09b_ping_under_load_to_server.txt", "ping_under_load_to_server.txt"],
    "link_after": ["10_link_after.txt", "link_after.txt"],
    "station_after": ["11_station_after.txt", "station_after.txt"],
    "validity": ["13_validity_flags.txt", "qc_flags.txt", "validity_flags.txt"],
}

HEATMAP_FILES = {
    "meta": ["00_meta.txt"],
    "versions": ["01_versions.txt"],
    "link_before": ["02_iw_link_before.txt", "02_link_before.txt", "iw_link_before.txt"],
    "station_before": ["03_station_before.txt", "03_iw_station_before.txt", "station_before.txt"],
    "dev_info": ["04_dev_info.txt", "dev_info.txt"],
    "reg": ["05_iw_reg_get.txt", "02_iw_reg_get.txt", "iw_reg_get.txt"],
    "link_identity": ["06_link_identity.txt", "04_link_identity.txt", "link_identity.txt"],
    "ping_baseline_server": ["07_ping_baseline_to_server.txt", "05_ping_baseline_to_server.txt", "ping_baseline_to_server.txt"],
    "udp_dl_json": ["08_iperf3_udp_DL.json", "iperf3_udp_DL.json"],
    "udp_ul_json": ["09_iperf3_udp_UL.json", "iperf3_udp_UL.json"],
    "link_after": ["12_iw_link_after.txt", "10_link_after.txt", "link_after.txt"],
    "station_after": ["13_station_after.txt", "11_station_after.txt", "station_after.txt"],
    "validity": ["14_validity_flags.txt", "13_validity_flags.txt", "qc_flags.txt", "validity_flags.txt"],
}


UDP_RATE_FILES = [
    ("udp_50M", "12_udp_50M.json", 50),
    ("udp_100M", "12_udp_100M.json", 100),
    ("udp_200M", "12_udp_200M.json", 200),
    ("udp_300M", "12_udp_300M.json", 300),
    ("udp_400M", "12_udp_400M.json", 400),
]


def collect_baseline(
    proj_root: Path, scenario: str, ap: str, warnings: List[Dict[str, Any]]
) -> Tuple[pd.DataFrame, pd.DataFrame, pd.DataFrame]:
    base_dir = proj_root / "data" / "raw" / scenario / "baseline" / ap
    rows: List[Dict[str, Any]] = []
    ping_samples_rows: List[Dict[str, Any]] = []
    udp_long_rows: List[Dict[str, Any]] = []

    if not base_dir.exists():
        warnings.append({"scope": "baseline", "path": str(base_dir), "warning": "missing_baseline_dir"})
        return pd.DataFrame(), pd.DataFrame(), pd.DataFrame()
    
    # progress (count total runs first)
    run_total = 0
    for band_dir in sorted([p for p in base_dir.iterdir() if p.is_dir()]):
        for point_dir in sorted([p for p in band_dir.iterdir() if p.is_dir()]):
            run_total += len([p for p in point_dir.iterdir() if p.is_dir()])

    prog = Progress(total=run_total, label="BASELINE")


    for band_dir in sorted([p for p in base_dir.iterdir() if p.is_dir()]):
        band = band_dir.name
        for point_dir in sorted([p for p in band_dir.iterdir() if p.is_dir()]):
            point = point_dir.name
            for run_dir in sorted([p for p in point_dir.iterdir() if p.is_dir()]):
                run_id = run_dir.name
                ctx = {"scenario": scenario, "ap_name": ap, "band": band, "point": point, "run_id": run_id}

                try:
                    row: Dict[str, Any] = {
                        "scenario": scenario,
                        "ap_name": ap,
                        "band": band,
                        "point": point,
                        "run_id": run_id,
                        "run_path": str(run_dir),
                    }


                    # choose paths with fallback
                    p_meta = first_existing(run_dir, BASELINE_FILES["meta"])
                    p_ver = first_existing(run_dir, BASELINE_FILES["versions"])
                    p_link_b = first_existing(run_dir, BASELINE_FILES["link_before"])
                    p_sta_b = first_existing(run_dir, BASELINE_FILES["station_before"])
                    p_ping_base = first_existing(run_dir, BASELINE_FILES["ping_baseline_server"])
                    p_tcp_dl = first_existing(run_dir, BASELINE_FILES["tcp_dl_json"])
                    p_tcp_ul = first_existing(run_dir, BASELINE_FILES["tcp_ul_json"])
                    p_under = first_existing(run_dir, BASELINE_FILES["under_load_json"])
                    p_ping_ul_ap = first_existing(run_dir, BASELINE_FILES["ping_ul_ap"])
                    p_ping_ul_srv = first_existing(run_dir, BASELINE_FILES["ping_ul_server"])
                    p_link_a = first_existing(run_dir, BASELINE_FILES["link_after"])
                    p_sta_a = first_existing(run_dir, BASELINE_FILES["station_after"])
                    p_valid = first_existing(run_dir, BASELINE_FILES["validity"])

                    # metadata
                    row.update(prefix_keys(parse_kv_file(p_meta), "meta_"))
                    row.update(prefix_keys(parse_kv_file(p_ver), "ver_"))

                    # unified naming convention: link_before_*, link_after_*, sta_before_*, sta_after_*
                    row.update(prefix_keys(parse_iw_link(p_link_b), "link_before_"))
                    row.update(prefix_keys(parse_iw_link(p_link_a), "link_after_"))
                    row.update(prefix_keys(parse_iw_station(p_sta_b), "sta_before_"))
                    row.update(prefix_keys(parse_iw_station(p_sta_a), "sta_after_"))

                    # validity
                    row.update(parse_flags_file(p_valid))

                    # iperf (TCP DL/UL, under-load)
                    tcp_dl = add_iperf_artifacts(row, warnings, "baseline", p_tcp_dl, "tcp_dl", ctx)
                    tcp_ul = add_iperf_artifacts(row, warnings, "baseline", p_tcp_ul, "tcp_ul", ctx)
                    under_load = add_iperf_artifacts(row, warnings, "baseline", p_under, "under_load", ctx)

                    for k, v in tcp_dl.items():
                        row[f"tcp_dl_{k}"] = v
                    for k, v in tcp_ul.items():
                        row[f"tcp_ul_{k}"] = v
                    for k, v in under_load.items():
                        row[f"under_load_{k}"] = v

                    # UDP (wide + long)
                    for udp_key, json_name, offered_mbps in UDP_RATE_FILES:
                        p_udp = run_dir / json_name
                        udp = add_iperf_artifacts(row, warnings, "baseline", p_udp, udp_key, ctx)
                        row[f"{udp_key}_offered_mbps"] = offered_mbps
                        for k, v in udp.items():
                            row[f"{udp_key}_{k}"] = v

                        measured_bps = udp.get("recv_bps") if udp.get("recv_bps") is not None else udp.get("sent_bps")
                        udp_long_rows.append(
                            {
                                **ctx,
                                "metric": "udp",
                                "udp_profile": udp_key,
                                "offered_mbps": offered_mbps,
                                "measured_mbps": (float(measured_bps) / 1e6) if measured_bps is not None else None,
                                "lost_percent": udp.get("udp_lost_percent"),
                                "jitter_ms": udp.get("udp_jitter_ms"),
                                "iperf_seconds": udp.get("seconds"),
                                "ok": bool(row.get(f"{udp_key}_ok")),
                                "parse_error": row.get(f"{udp_key}_parse_error"),
                                "file": str(p_udp),
                            }
                        )

                    # ping summaries
                    ping_base = parse_ping_file(p_ping_base)
                    ping_ul_srv = parse_ping_file(p_ping_ul_srv)
                    ping_ul_ap = parse_ping_file(p_ping_ul_ap)
                    row.update(prefix_keys(ping_base, "ping_base_"))
                    row.update(prefix_keys(ping_ul_srv, "ping_ul_srv_"))
                    row.update(prefix_keys(ping_ul_ap, "ping_ul_ap_"))

                    # ping samples
                    def add_samples(phase: str, path: Path):
                        vals = extract_ping_samples(path)
                        if not path.exists():
                            warnings.append({**ctx, "scope": "baseline", "warning": "missing_ping_file", "file": str(path), "phase": phase})
                        for i, rtt in enumerate(vals):
                            ping_samples_rows.append({**ctx, "phase": phase, "seq": i, "rtt_ms": rtt})

                    add_samples("baseline_to_server", p_ping_base)
                    add_samples("under_load_to_server", p_ping_ul_srv)
                    add_samples("under_load_to_ap", p_ping_ul_ap)

                    rows.append(row)
                    prog.step(f"{band}/{point}/{run_id}", "OK")
 
                except Exception as e:
                    warnings.append({**ctx, "scope": "baseline", "warning": "exception", "detail": f"{type(e).__name__}: {e}"})
                    prog.step(f"{band}/{point}/{run_id}", "FAIL")
                    continue


    return pd.DataFrame(rows), pd.DataFrame(ping_samples_rows), pd.DataFrame(udp_long_rows)


# -----------------------------
# Stability collector
# -----------------------------
STAB_TOP_FILES = {
    "meta": ["00_meta.txt"],
    "versions": ["01_versions.txt"],
    "event_log": ["90_event_log.txt"],
    "summary": ["99_summary.txt"],
}


def infer_stability_runs(ap_root: Path) -> List[Path]:
    if (ap_root / "timeseries").exists():
        return [ap_root]
    runs = []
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
    """
    Map multiple possible keys to chunk_index row dict.
    Keys include:
      - exact string in index column
      - 'chunk_<zero-padded>' variants
      - integer-ish variants (e.g., 1, 0001)
    """
    if chunk_index.empty:
        return {}

    cols = list(chunk_index.columns)
    # choose a likely key column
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

        # direct key
        mp[key_s] = rd

        # if it's numeric-ish, add chunk_#### keys
        mnum = re.match(r"^\d+$", key_s)
        if mnum:
            n = int(key_s)
            mp[f"chunk_{n:04d}"] = rd
            mp[f"{n:04d}"] = rd
            mp[str(n)] = rd

        # if already chunk_####, add numeric aliases too
        mchunk = re.match(r"^chunk_(\d+)$", key_s)
        if mchunk:
            n = int(mchunk.group(1))
            mp[str(n)] = rd
            mp[f"{n:04d}"] = rd

    return mp

def collect_heatmap(
    proj_root: Path, scenario: str, ap: str, warnings: List[Dict[str, Any]]
) -> Tuple[pd.DataFrame, pd.DataFrame]:
    """
    Collect heatmap runs:
      <proj_root>/data/raw/<scenario>/heatmap/<ap>/<band>/<distance>/<run_id>/
    Returns:
      - heatmap_runs_df
      - heatmap_udp_long_df  (2 rows per run: dl/ul)
    """
    heat_root = proj_root / "data" / "raw" / scenario / "heatmap" / ap
    if not heat_root.exists():
        warnings.append({"scope": "heatmap", "path": str(heat_root), "warning": "missing_heatmap_dir"})
        return pd.DataFrame(), pd.DataFrame()

    rows: List[Dict[str, Any]] = []
    udp_long_rows: List[Dict[str, Any]] = []

    # traverse: <band>/<distance>/<run_id>
    band_dirs = sorted([p for p in heat_root.iterdir() if p.is_dir()])
    total_runs = 0
    for bdir in band_dirs:
        for ddir in sorted([x for x in bdir.iterdir() if x.is_dir()]):
            total_runs += len([r for r in ddir.iterdir() if r.is_dir()])

    run_prog = Progress(total=total_runs, label="HEATMAP")

    for bdir in band_dirs:
        band = normalize_band_token(bdir.name)
        for ddir in sorted([x for x in bdir.iterdir() if x.is_dir()]):
            distance = ddir.name
            for run_dir in sorted([r for r in ddir.iterdir() if r.is_dir()]):
                run_id = run_dir.name

                ctx = {"scenario": scenario, "ap_name": ap, "band": band, "distance": distance, "heatmap_run_id": run_id}
                try:
                    row: Dict[str, Any] = {**ctx, "run_path": str(run_dir)}


                    # choose paths with fallback (same style as baseline)
                    p_meta = first_existing(run_dir, HEATMAP_FILES["meta"])
                    p_ver = first_existing(run_dir, HEATMAP_FILES["versions"])
                    p_link_b = first_existing(run_dir, HEATMAP_FILES["link_before"])
                    p_sta_b = first_existing(run_dir, HEATMAP_FILES["station_before"])
                    p_dev = first_existing(run_dir, HEATMAP_FILES["dev_info"])
                    p_reg = first_existing(run_dir, HEATMAP_FILES["reg"])
                    p_ident = first_existing(run_dir, HEATMAP_FILES["link_identity"])
                    p_ping = first_existing(run_dir, HEATMAP_FILES["ping_baseline_server"])
                    p_udp_dl = first_existing(run_dir, HEATMAP_FILES["udp_dl_json"])
                    p_udp_ul = first_existing(run_dir, HEATMAP_FILES["udp_ul_json"])
                    p_link_a = first_existing(run_dir, HEATMAP_FILES["link_after"])
                    p_sta_a = first_existing(run_dir, HEATMAP_FILES["station_after"])
                    p_valid = first_existing(run_dir, HEATMAP_FILES["validity"])

                    # metadata + versions
                    row.update(prefix_keys(parse_kv_file(p_meta), "meta_"))
                    row.update(prefix_keys(parse_kv_file(p_ver), "ver_"))

                    row.update(prefix_keys(parse_iw_link(p_link_b), "link_before_"))
                    row.update(prefix_keys(parse_iw_link(p_link_a), "link_after_"))
                    row.update(prefix_keys(parse_iw_station(p_sta_b), "sta_before_"))
                    row.update(prefix_keys(parse_iw_station(p_sta_a), "sta_after_"))

                    row.update(prefix_keys(parse_kv_file(p_dev), "dev_"))
                    row.update(prefix_keys(parse_kv_file(p_reg), "reg_"))
                    row.update(prefix_keys(parse_kv_file(p_ident), "ident_"))

                    row.update(parse_flags_file(p_valid))

                    ping_stats = parse_ping_file(p_ping)
                    row.update(prefix_keys(ping_stats, "ping_base_"))

                    udp_dl = add_iperf_artifacts(row, warnings, "heatmap", p_udp_dl, "udp_dl", ctx)
                    udp_ul = add_iperf_artifacts(row, warnings, "heatmap", p_udp_ul, "udp_ul", ctx)
                    for k, v in udp_dl.items():
                        row[f"udp_dl_{k}"] = v
                    for k, v in udp_ul.items():
                        row[f"udp_ul_{k}"] = v

                    def add_udp_long(direction: str, udp: Dict[str, Any], fpath: Path):
                        measured_bps = udp.get("recv_bps") if udp.get("recv_bps") is not None else udp.get("sent_bps")
                        ok_key = "udp_dl_ok" if direction == "dl" else "udp_ul_ok"
                        err_key = "udp_dl_parse_error" if direction == "dl" else "udp_ul_parse_error"
                        udp_long_rows.append(
                            {
                                **ctx,
                                "metric": "udp",
                                "direction": direction,
                                "measured_mbps": (float(measured_bps) / 1e6) if measured_bps is not None else None,
                                "lost_percent": udp.get("udp_lost_percent"),
                                "jitter_ms": udp.get("udp_jitter_ms"),
                                "iperf_seconds": udp.get("seconds"),
                                "ok": bool(row.get(ok_key)),
                                "parse_error": row.get(err_key),
                                "file": str(fpath),
                            }
                        )

                    add_udp_long("dl", udp_dl, p_udp_dl)
                    add_udp_long("ul", udp_ul, p_udp_ul)

                    rows.append(row)
                    run_prog.step(run_id, "OK")

                except Exception as e:
                    warnings.append({**ctx, "scope": "heatmap", "warning": "exception", "detail": f"{type(e).__name__}: {e}"})
                    run_prog.step(run_id, "FAIL")
                    continue

    return pd.DataFrame(rows), pd.DataFrame(udp_long_rows)



def collect_stability(
    proj_root: Path, scenario: str, ap: str, warnings: List[Dict[str, Any]]
) -> Tuple[pd.DataFrame, pd.DataFrame, pd.DataFrame]:
    stab_root = proj_root / "data" / "raw" / scenario / "stability" / ap
    if not stab_root.exists():
        warnings.append({"scope": "stability", "path": str(stab_root), "warning": "missing_stability_dir"})
        return pd.DataFrame(), pd.DataFrame(), pd.DataFrame()

    run_dirs = infer_stability_runs(stab_root)
    run_prog = Progress(total=len(run_dirs), label="STABILITY")

    if not run_dirs:
        warnings.append({"scope": "stability", "path": str(stab_root), "warning": "no_run_dirs_found"})
        return pd.DataFrame(), pd.DataFrame(), pd.DataFrame()

    chunk_rows: List[Dict[str, Any]] = []
    run_summary_rows: List[Dict[str, Any]] = []
    rtt_ts_rows: List[Dict[str, Any]] = []

    for run_dir in run_dirs:
        run_id = run_dir.name
        run_row: Dict[str, Any] = {
            "scenario": scenario,
            "ap_name": ap,
            "stability_run_id": run_id,
            "run_path": str(run_dir),
        }

        # Match names like: u7pro_2p4g_far_STABILITY_20260120T104500Z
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
                {"scope": "stability", "warning": "run_id_pattern_unmatched", "run_id": run_id, "path": str(run_dir), "ap_name": ap, "scenario": scenario}
            )

        # top meta / versions
        run_row.update(prefix_keys(parse_kv_file(first_existing(run_dir, STAB_TOP_FILES["meta"])), "meta_"))
        run_row.update(prefix_keys(parse_kv_file(first_existing(run_dir, STAB_TOP_FILES["versions"])), "ver_"))
        run_row["event_log_present"] = first_existing(run_dir, STAB_TOP_FILES["event_log"]).exists()
        run_row["summary_present"] = first_existing(run_dir, STAB_TOP_FILES["summary"]).exists()

        ts_dir = run_dir / "timeseries"
        chunk_index_path = ts_dir / "chunk_index.tsv"
        chunk_index = parse_chunk_index_tsv(chunk_index_path)
        if chunk_index.empty:
            warnings.append({"scope": "stability", "path": str(chunk_index_path), "warning": "missing_or_unreadable_chunk_index", "run_id": run_id})

        idx_map = build_chunk_index_map(chunk_index)

        # run-level RTT time series
        rtt_ts_path = ts_dir / "rtt_server_ping.txt"
        df_rtt, rtt_stats = parse_rtt_timeseries(rtt_ts_path)
        if rtt_ts_path.exists() and df_rtt.empty:
            warnings.append({"scope": "stability", "path": str(rtt_ts_path), "warning": "rtt_timeseries_unreadable", "run_id": run_id})

        if not df_rtt.empty:
            for _, rr in df_rtt.iterrows():
                rtt_ts_rows.append(
                    {
                        "scenario": scenario,
                        "ap_name": ap,
                        "stability_run_id": run_id,
                        "band": run_row.get("band"),
                        "point": run_row.get("point"),
                        "timestamp_utc": run_row.get("timestamp_utc"),
                        "seq": int(rr.get("seq")) if not pd.isna(rr.get("seq")) else None,
                        "t": rr.get("t"),
                        "rtt_ms": float(rr.get("rtt_ms")) if not pd.isna(rr.get("rtt_ms")) else None,
                        "source": rr.get("source"),
                        "file": str(rtt_ts_path),
                    }
                )

        run_row.update(prefix_keys(rtt_stats, "rtt_ts_"))

        chunks_dir = ts_dir / "chunks"
        if not chunks_dir.exists():
            warnings.append({"scope": "stability", "path": str(chunks_dir), "warning": "missing_chunks_dir", "run_id": run_id})
            run_prog.step(run_id, "FAIL")
            continue


        for cdir in sorted([p for p in chunks_dir.iterdir() if p.is_dir()]):
            chunk_id = cdir.name
            crow: Dict[str, Any] = {
                "scenario": scenario,
                "ap_name": ap,
                "stability_run_id": run_id,
                "chunk_id": chunk_id,
                "chunk_path": str(cdir),
                "band": run_row.get("band"),
                "point": run_row.get("point"),
                "timestamp_utc": run_row.get("timestamp_utc"),
            }

            # merge chunk_index row (if any) into idx_*
            idx = idx_map.get(chunk_id)
            if idx:
                for k, v in idx.items():
                    crow[f"idx_{k}"] = v
            else:
                # also try numeric key from chunk_#### (already handled in map, but keep warning if still missing)
                if not chunk_index.empty:
                    warnings.append(
                        {"scope": "stability", "warning": "chunk_not_in_chunk_index", "run_id": run_id, "chunk_id": chunk_id, "path": str(chunk_index_path)}
                    )

            crow.update(prefix_keys(parse_kv_file(cdir / "meta.txt"), "chunkmeta_"))
            crow.update(parse_flags_file(cdir / "qc_flags.txt"))

            ctx = {"scenario": scenario, "ap_name": ap, "stability_run_id": run_id, "chunk_id": chunk_id}

            ip = add_iperf_artifacts(crow, warnings, "stability", cdir / "iperf.json", "iperf", ctx)
            for k, v in ip.items():
                crow[f"iperf_{k}"] = v

            p_srv = parse_ping_file(cdir / "ping_under_load_to_server.txt")
            p_ap = parse_ping_file(cdir / "ping_under_load_to_AP.txt")
            crow.update(prefix_keys(p_srv, "ping_srv_"))
            crow.update(prefix_keys(p_ap, "ping_ap_"))

            # unified naming: link_before_*, link_after_*, sta_before_*, sta_after_*
            crow.update(prefix_keys(parse_iw_link(cdir / "link_before.txt"), "link_before_"))
            crow.update(prefix_keys(parse_iw_link(cdir / "link_after.txt"), "link_after_"))
            crow.update(prefix_keys(parse_iw_station(cdir / "station_before.txt"), "sta_before_"))
            crow.update(prefix_keys(parse_iw_station(cdir / "station_after.txt"), "sta_after_"))

            chunk_rows.append(crow)

        # aggregate run summary from its chunks (do not reuse global chunk_rows blindly)
        dfc = pd.DataFrame([r for r in chunk_rows if r.get("stability_run_id") == run_id])
        run_row["chunks_total"] = int(len(dfc)) if not dfc.empty else 0

        if not dfc.empty:
            valid_mask = dfc["valid_bool"] == True  # noqa: E712
            dfv = dfc[valid_mask].copy()
            run_row["chunks_valid_for_stats"] = int(len(dfv))

            # throughput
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

            # p95 ping within each chunk (server) — useful for bufferbloat summary
            if "ping_srv_ping_p95_ms" in dfv.columns:
                p95s = dfv["ping_srv_ping_p95_ms"].dropna()
                if not p95s.empty:
                    run_row["ping_srv_p95_mean_ms"] = float(p95s.mean())
                    run_row["ping_srv_p95_p95_ms"] = float(p95s.quantile(0.95))
        else:
            run_row["chunks_valid_for_stats"] = 0

        run_summary_rows.append(run_row)
        run_prog.step(run_id, "OK")


    return pd.DataFrame(chunk_rows), pd.DataFrame(run_summary_rows), pd.DataFrame(rtt_ts_rows)


# -----------------------------
# Writers
# -----------------------------
def df_to_csv(df: pd.DataFrame, path: Path) -> None:
    if df is None:
        df = pd.DataFrame()
    df.to_csv(path, index=False)


def write_json(path: Path, obj: Dict[str, Any]) -> None:
    path.write_text(json.dumps(obj, indent=2, ensure_ascii=False), encoding="utf-8")


def build_schema(
    df_baseline: pd.DataFrame,
    df_ping_samples: pd.DataFrame,
    df_udp_long: pd.DataFrame,
    df_heatmap: pd.DataFrame,
    df_heatmap_udp_long: pd.DataFrame,
    df_stab_chunks: pd.DataFrame,
    df_stab_runs: pd.DataFrame,
    df_stab_rtt_ts: pd.DataFrame,
) -> Dict[str, Any]:

    def cols(df: pd.DataFrame) -> List[str]:
        return list(df.columns) if df is not None and not df.empty else []

    return {
        "heatmap_runs_csv": {"file": "heatmap_runs.csv", "columns": cols(df_heatmap)},
        "heatmap_udp_long_csv": {"file": "heatmap_udp_long.csv", "columns": cols(df_heatmap_udp_long)},
        "baseline_runs_csv": {"file": "baseline_runs.csv", "columns": cols(df_baseline)},
        "baseline_ping_samples_csv": {"file": "baseline_ping_samples.csv", "columns": cols(df_ping_samples)},
        "baseline_udp_long_csv": {"file": "baseline_udp_long.csv", "columns": cols(df_udp_long)},
        "stability_chunks_csv": {"file": "stability_chunks.csv", "columns": cols(df_stab_chunks)},
        "stability_run_summary_csv": {"file": "stability_run_summary.csv", "columns": cols(df_stab_runs)},
        "stability_rtt_timeseries_csv": {"file": "stability_rtt_timeseries.csv", "columns": cols(df_stab_rtt_ts)},
        "units": {
            "throughput": "bps (raw), Mbps (derived)",
            "latency": "ms",
            "signal": "dBm",
            "loss": "%",
            "bandwidth": "MHz",
        },
        "notes": [
            "Columns are best-effort; see warnings.csv for missing/unparsed artifacts.",
            "MCS/NSS/BW/GI extraction depends on kernel/driver iw output formatting.",
        ],
    }


# -----------------------------
# Main
# -----------------------------
def main():
    p = argparse.ArgumentParser()
    p.add_argument("--proj-root", default=str(DEFAULT_PROJ_ROOT_PATH), help=f"Project root path (default: {DEFAULT_PROJ_ROOT_PATH})")
    p.add_argument("--scenario", default=DEFAULT_SCENARIO, help=f"Scenario name (default: {DEFAULT_SCENARIO})")
    p.add_argument("--ap", "--ap-name", dest="ap", required=True, help="AP name")
    p.add_argument(
        "--out-name",
        default=f"summary_{dt.datetime.now(dt.timezone.utc).strftime('%Y%m%dT%H%M%SZ')}",
        help="Output folder name under results/<SCENARIO>/<AP_NAME>/ (default: summary_<timestamp>)",
    )
    p.add_argument("--no-ping-samples", action="store_true", help="Do not export baseline_ping_samples.csv")

    args = p.parse_args()

    proj_root = Path(args.proj_root).expanduser()
    if not proj_root.is_absolute():
        proj_root = (DEFAULT_PROJ_ROOT_PATH / proj_root).resolve()
    else:
        proj_root = proj_root.resolve()

    scenario = args.scenario
    ap_name = args.ap
    out_name = args.out_name

    out_dir = proj_root / "results" / scenario / ap_name / out_name
    out_dir.mkdir(parents=True, exist_ok=True)

    warnings: List[Dict[str, Any]] = []

    df_baseline, df_ping_samples, df_udp_long = collect_baseline(proj_root, scenario, ap_name, warnings)
    df_heatmap, df_heatmap_udp_long = collect_heatmap(proj_root, scenario, ap_name, warnings)
    df_stab_chunks, df_stab_runs, df_stab_rtt_ts = collect_stability(proj_root, scenario, ap_name, warnings)

    df_to_csv(df_baseline, out_dir / "baseline_runs.csv")

    if args.no_ping_samples:
        (out_dir / "baseline_ping_samples.csv").write_text("", encoding="utf-8")
        df_ping_samples = pd.DataFrame()
    else:
        df_to_csv(df_ping_samples, out_dir / "baseline_ping_samples.csv")
    df_to_csv(df_heatmap, out_dir / "heatmap_runs.csv")
    df_to_csv(df_heatmap_udp_long, out_dir / "heatmap_udp_long.csv")
    df_to_csv(df_udp_long, out_dir / "baseline_udp_long.csv")
    df_to_csv(df_stab_chunks, out_dir / "stability_chunks.csv")
    df_to_csv(df_stab_runs, out_dir / "stability_run_summary.csv")
    df_to_csv(df_stab_rtt_ts, out_dir / "stability_rtt_timeseries.csv")
    df_to_csv(pd.DataFrame(warnings), out_dir / "warnings.csv")

    write_json(out_dir / "schema.json", build_schema(df_baseline, df_ping_samples, df_udp_long, df_heatmap, df_heatmap_udp_long, df_stab_chunks, df_stab_runs, df_stab_rtt_ts))
    write_json(
        out_dir / "manifest.json",
        {
            "generated_at_utc": utc_now_iso(),
            "defaults": {"proj_root": DEFAULT_PROJ_ROOT, "scenario": DEFAULT_SCENARIO},
            "effective": {"proj_root": str(proj_root), "scenario": scenario, "ap_name": ap_name, "out_name": out_name},
            "row_counts": {
                "heatmap_runs": int(len(df_heatmap)),
                "heatmap_udp_long": int(len(df_heatmap_udp_long)),
                "baseline_runs": int(len(df_baseline)),
                "baseline_ping_samples": int(len(df_ping_samples)) if not args.no_ping_samples else 0,
                "baseline_udp_long": int(len(df_udp_long)),
                "stability_chunks": int(len(df_stab_chunks)),
                "stability_run_summary": int(len(df_stab_runs)),
                "stability_rtt_timeseries": int(len(df_stab_rtt_ts)),
                "warnings": int(len(warnings)),
            },
            "notes": [
                "Derived dataset for thesis; raw inputs remain unchanged.",
                "See warnings.csv for missing/unparsed artifacts.",
                "Stability time-axis support: chunk_index.tsv merged into idx_* columns; run-level RTT from timeseries/rtt_server_ping.txt exported.",
            ],
        },
        
    )

    print(f"OK: results written to: {out_dir}")


if __name__ == "__main__":
    main()