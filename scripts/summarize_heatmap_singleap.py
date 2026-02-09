#!/usr/bin/env python3
# -*- coding: utf-8 -*-

"""
summarize_heatmap_singleap.py

Summarize Wi-Fi heatmap run folders for a single AP and export analysis-ready CSV files.

Purpose
-------
This script extracts core radio/link, throughput, latency, and validity metrics from
raw run folders and produces:
  1) a long-form per-run CSV (heatmap_runs.csv),
  2) optional pivot (matrix) CSVs for heatmap/table reporting.

It is designed for the single-AP workflow in this project and supports both:
  - AP-name driven execution (recommended), and
  - explicit path inputs.

Input model
-----------
Each run folder is expected to include files such as:
  - 00_meta.txt
  - 02_iw_link_before.txt
  - 03_station_before.txt
  - 07_ping_baseline_to_server.txt
  - 08_iperf3_udp_DL.json
  - 09_iperf3_udp_UL.json
  - 12_iw_link_after.txt
  - 13_station_after.txt
  - 14_validity_flags.txt

Run discovery rules:
  - If input is a run directory, it is used directly.
  - If input is a root directory, run folders are discovered recursively.
  - If input/AP token does not exist as a path and matches an AP name pattern,
    it is mapped to:
      /home/lord/projet-ter/data/raw/single-ap/heatmap/<ap>

CLI usage
---------
Recommended:
  python3 summarize_heatmap_singleap.py --ap <ap>

Also supported:
  python3 summarize_heatmap_singleap.py <ap>
  python3 summarize_heatmap_singleap.py /path/to/runs
  python3 summarize_heatmap_singleap.py --ap <ap> --pivot --metric ping_rtt_avg_ms

Outputs
-------
Long-form output:
  --out (default: heatmap_runs.csv)

Pivot outputs (when --pivot is enabled):
  --pivot-dl-out      (default: heatmap_dl_matrix.csv)
  --pivot-ul-out      (default: heatmap_ul_matrix.csv)
  --pivot-metric-out  (optional; defaults to heatmap_<metric>_matrix.csv
                       when --metric is not dl_mbps/ul_mbps)

Project default output placement
--------------------------------
When default output names are used, outputs are written under:
  /home/lord/projet-ter/results/single-ap/<ap>/heatmap/

Notes
-----
- By default, invalid runs (run_valid != 1) are filtered out.
  Use --include-invalid to keep them.
- Pivot tables are distance × frequency (GHz) matrices with mean aggregation.
"""


from __future__ import annotations

import argparse
import csv
import json
import re
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

# -----------------------------
# Helpers
# -----------------------------

def read_text(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except FileNotFoundError:
        return ""
    except Exception:
        return ""

def read_json(path: Path) -> Optional[dict]:
    try:
        with path.open("r", encoding="utf-8", errors="replace") as f:
            return json.load(f)
    except FileNotFoundError:
        return None
    except Exception:
        return None

def parse_kv_lines(text: str) -> Dict[str, str]:
    out: Dict[str, str] = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if "=" in line:
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out

def safe_float(x: Any) -> Optional[float]:
    try:
        if x is None:
            return None
        if isinstance(x, (int, float)):
            return float(x)
        s = str(x).strip()
        if s == "":
            return None
        return float(s)
    except Exception:
        return None

def safe_int(x: Any) -> Optional[int]:
    try:
        if x is None:
            return None
        if isinstance(x, int):
            return x
        s = str(x).strip()
        if s == "":
            return None
        return int(float(s))
    except Exception:
        return None

def mhz_to_ghz(freq_mhz: Optional[float]) -> Optional[float]:
    if freq_mhz is None:
        return None
    return round(freq_mhz / 1000.0, 4)

def band_label_from_ghz(freq_ghz: Optional[float]) -> Optional[str]:
    """
    Derive band from GHz. 6GHz starts at 5.925 GHz.
    """
    if freq_ghz is None:
        return None
    if 2.0 <= freq_ghz < 3.0:
        return "2.4g"
    # 5 GHz band is below 5.925 GHz
    if 4.0 <= freq_ghz < 5.925:
        return "5g"
    if 5.925 <= freq_ghz < 7.5:
        return "6g"
    return None

def freq_mhz_to_channel(freq_mhz: Optional[int]) -> Optional[int]:
    """
    Convert center frequency (MHz) to Wi-Fi channel number for common 2.4/5/6 GHz ranges.
    Returns None if unknown/out-of-range.
    """
    if freq_mhz is None:
        return None
    f = int(freq_mhz)
    # 2.4 GHz
    if 2412 <= f <= 2472:
        return (f - 2407) // 5
    if f == 2484:
        return 14
    # 5 GHz (including UNII)
    if 5005 <= f <= 5895:
        return (f - 5000) // 5
    # 6 GHz (Wi-Fi 6E/7) - channel 1 at 5955 MHz
    if 5955 <= f <= 7115:
        return (f - 5950) // 5
    return None

def parse_distance_label(distance_label: str) -> Tuple[Optional[float], Optional[str]]:
    """
    Converts strings like '10m', '1.5m', 'LOS-10m', '10 meters' to a numeric meters value if possible.
    Returns (meters, raw_label)
    """
    if not distance_label:
        return None, None
    s = distance_label.strip()
    m = re.search(r"([0-9]+(?:\.[0-9]+)?)\s*(m|meter|meters)?", s, re.IGNORECASE)
    if not m:
        return None, s
    meters = safe_float(m.group(1))
    return meters, s

def _band_to_ghz(band: Any) -> Optional[float]:
    if band is None:
        return None
    s = str(band).strip().lower()
    if s in ("2g", "2.4g", "24g", "2.4"):
        return 2.4
    if s in ("5g", "5ghz", "5"):
        return 5.0
    if s in ("6g", "6ghz", "6"):
        return 6.0
    return None

# -----------------------------
# Parsers for specific files
# -----------------------------

def _parse_dbm(text: str) -> Optional[float]:
    """
    Extracts a dBm value allowing decimals (e.g. -42 or -42.00).
    """
    m = re.search(r"([-]?\d+(?:\.\d+)?)\s*dBm", text, re.IGNORECASE)
    if not m:
        return None
    return safe_float(m.group(1))

def parse_rate_details(rest: str) -> Dict[str, Any]:
    """
    Extract bandwidth, MCS, NSS, GI if present.
    """
    out: Dict[str, Any] = {}
    if not rest:
        return out
    # bandwidth like 20MHz, 80MHz, 160MHz
    m = re.search(r"(\d+)\s*MHz", rest)
    if m:
        out["bw_mhz"] = safe_int(m.group(1))
    # MCS patterns
    m = re.search(r"(?:HE|VHT|HT)-MCS\s*([0-9]+)", rest)
    if m:
        out["mcs"] = safe_int(m.group(1))
    m = re.search(r"(?:HE|VHT|HT)-NSS\s*([0-9]+)", rest)
    if m:
        out["nss"] = safe_int(m.group(1))
    # GI (guard interval) for HE: HE-GI 0
    m = re.search(r"HE-GI\s*([0-9]+)", rest)
    if m:
        out["he_gi"] = safe_int(m.group(1))
    # PHY
    m = re.search(r"\b(HE|VHT|HT)\b", rest)
    if m:
        out["phy"] = m.group(1)
    return out

def parse_iw_link(text: str) -> Dict[str, Any]:
    d: Dict[str, Any] = {}
    if not text:
        return d

    m = re.search(r"Connected to\s+([0-9a-f:]{17})", text, re.IGNORECASE)
    if m:
        d["bssid"] = m.group(1).lower()

    m = re.search(r"SSID:\s*(.+)", text)
    if m:
        d["ssid"] = m.group(1).strip()

    m = re.search(r"freq:\s*([0-9]+)", text)
    if m:
        d["freq_mhz"] = safe_int(m.group(1))

    m = re.search(r"signal:\s*([-]?\d+(?:\.\d+)?)\s*dBm", text, re.IGNORECASE)
    if m:
        d["signal_dbm"] = safe_float(m.group(1))

    # --- TX ---
    m = re.search(r"tx bitrate:\s*([0-9.]+)\s*MBit/s\s*(.*)", text)
    if m:
        d["tx_rate_mbps"] = safe_float(m.group(1))
        tx_details = parse_rate_details(m.group(2))
        d.update({f"tx_{k}": v for k, v in tx_details.items()})

    # --- RX ---
    m = re.search(r"rx bitrate:\s*([0-9.]+)\s*MBit/s\s*(.*)", text)
    if m:
        d["rx_rate_mbps"] = safe_float(m.group(1))
        rx_details = parse_rate_details(m.group(2))
        d.update({f"rx_{k}": v for k, v in rx_details.items()})

    # Optional: keep a "bw_mhz/phy/mcs/nss" shorthand for convenience
    # Prefer TX if present, else RX.
    for k in ("bw_mhz", "phy", "mcs", "nss", "he_gi"):
        if f"tx_{k}" in d:
            d[k] = d.get(f"tx_{k}")
        elif f"rx_{k}" in d:
            d[k] = d.get(f"rx_{k}")

    return d

def parse_station_dump(text: str) -> Dict[str, Any]:
    """
    Parses `iw dev <iface> station dump` output for the (first) station block.
    """
    d: Dict[str, Any] = {}
    if not text:
        return d

    m = re.search(r"Station\s+([0-9a-f:]{17})", text, re.IGNORECASE)
    if m:
        d["station_mac"] = m.group(1).lower()

    # signal avg, current (allow decimals)
    m = re.search(r"signal avg:\s*([-]?\d+(?:\.\d+)?)\s*dBm", text, re.IGNORECASE)
    if m:
        d["signal_avg_dbm"] = safe_float(m.group(1))
    m = re.search(r"\bsignal:\s*([-]?\d+(?:\.\d+)?)\s*dBm", text, re.IGNORECASE)
    if m:
        d["signal_dbm_station"] = safe_float(m.group(1))

    m = re.search(r"rx bitrate:\s*([0-9.]+)\s*MBit/s\s*(.*)", text)
    if m:
        d["rx_rate_mbps_station"] = safe_float(m.group(1))
        d.update({f"rx_{k}_station": v for k, v in parse_rate_details(m.group(2)).items()})

    m = re.search(r"tx bitrate:\s*([0-9.]+)\s*MBit/s\s*(.*)", text)
    if m:
        d["tx_rate_mbps_station"] = safe_float(m.group(1))
        d.update({f"tx_{k}_station": v for k, v in parse_rate_details(m.group(2)).items()})

    for key, pattern in [
        ("rx_bytes", r"rx bytes:\s*([0-9]+)"),
        ("rx_packets", r"rx packets:\s*([0-9]+)"),
        ("tx_bytes", r"tx bytes:\s*([0-9]+)"),
        ("tx_packets", r"tx packets:\s*([0-9]+)"),
        ("tx_retries", r"tx retries:\s*([0-9]+)"),
        ("tx_failed", r"tx failed:\s*([0-9]+)"),
    ]:
        m = re.search(pattern, text)
        if m:
            d[key] = safe_int(m.group(1))

    m = re.search(r"expected throughput:\s*([0-9]+)\s*kbps", text, re.IGNORECASE)
    if m:
        d["expected_throughput_kbps"] = safe_int(m.group(1))

    return d

def parse_ping(text: str) -> Dict[str, Any]:
    """
    Parses a typical `ping` output and extracts loss and rtt stats.
    """
    d: Dict[str, Any] = {}
    if not text:
        return d

    m = re.search(
        r"(\d+)\s+packets transmitted,\s*(\d+)\s+received.*?([0-9.]+)%\s+packet loss",
        text
    )
    if m:
        d["ping_tx"] = safe_int(m.group(1))
        d["ping_rx"] = safe_int(m.group(2))
        d["ping_loss_percent"] = safe_float(m.group(3))

    m = re.search(r"rtt .*?=\s*([0-9.]+)/([0-9.]+)/([0-9.]+)/([0-9.]+)\s*ms", text)
    if m:
        d["ping_rtt_min_ms"] = safe_float(m.group(1))
        d["ping_rtt_avg_ms"] = safe_float(m.group(2))
        d["ping_rtt_max_ms"] = safe_float(m.group(3))
        d["ping_rtt_mdev_ms"] = safe_float(m.group(4))
    return d

def parse_iperf3_udp(obj: Optional[dict]) -> Dict[str, Any]:
    """
    Extracts UDP summary stats from iperf3 JSON.
    Works for both client/server outputs as long as end.sum exists.
    """
    d: Dict[str, Any] = {}
    if not obj:
        return d

    end = obj.get("end", {}) if isinstance(obj, dict) else {}
    s = end.get("sum") or {}
    if isinstance(s, dict) and s:
        bps_raw = s.get("bits_per_second")
        bps = safe_float(bps_raw)
        d["bits_per_second"] = bps
        if bps is not None:
            d["mbps"] = round(bps / 1_000_000.0, 3)
        d["jitter_ms"] = safe_float(s.get("jitter_ms"))
        d["lost_packets"] = safe_int(s.get("lost_packets"))
        d["packets"] = safe_int(s.get("packets"))
        d["lost_percent"] = safe_float(s.get("lost_percent"))

    for k in ("sum_sent", "sum_received"):
        if k in end and isinstance(end[k], dict):
            kk = end[k]
            prefix = k.replace("sum_", "")
            bps = safe_float(kk.get("bits_per_second"))
            d[f"{prefix}_mbps"] = round(bps / 1_000_000.0, 3) if bps is not None else None
            d[f"{prefix}_lost_percent"] = safe_float(kk.get("lost_percent"))
            d[f"{prefix}_jitter_ms"] = safe_float(kk.get("jitter_ms"))

    return d

# -----------------------------
# Run discovery and extraction
# -----------------------------

RUN_MARKER_FILES = (
    "00_meta.txt",
    "02_iw_link_before.txt",
    "03_station_before.txt",
)

def is_run_dir(p: Path) -> bool:
    return all((p / f).exists() for f in RUN_MARKER_FILES)

def discover_runs(root: Path) -> List[Path]:
    """
    If root is a run dir, return [root].
    Otherwise search recursively for folders that look like run dirs.
    """
    if root.is_dir() and is_run_dir(root):
        return [root]
    runs: List[Path] = []
    if not root.exists():
        return runs
    for meta in root.rglob("00_meta.txt"):
        run_dir = meta.parent
        if is_run_dir(run_dir):
            runs.append(run_dir)
    return sorted(set(runs))

def extract_run(run_dir: Path) -> Dict[str, Any]:
    """
    Extract the heatmap-relevant fields from one run folder.
    """
    meta = parse_kv_lines(read_text(run_dir / "00_meta.txt"))
    flags = parse_kv_lines(read_text(run_dir / "14_validity_flags.txt"))

    iw_before = parse_iw_link(read_text(run_dir / "02_iw_link_before.txt"))
    sta_before = parse_station_dump(read_text(run_dir / "03_station_before.txt"))

    iw_after = parse_iw_link(read_text(run_dir / "12_iw_link_after.txt"))
    sta_after = parse_station_dump(read_text(run_dir / "13_station_after.txt"))

    ping = parse_ping(read_text(run_dir / "07_ping_baseline_to_server.txt"))

    ip_dl = parse_iperf3_udp(read_json(run_dir / "08_iperf3_udp_DL.json"))
    ip_ul = parse_iperf3_udp(read_json(run_dir / "09_iperf3_udp_UL.json"))

    # frequency determination
    freq_mhz = iw_before.get("freq_mhz") or iw_after.get("freq_mhz")
    freq_ghz = mhz_to_ghz(safe_float(freq_mhz)) if freq_mhz is not None else None
    band = meta.get("band") or band_label_from_ghz(freq_ghz)

    distance_m, distance_label = parse_distance_label(meta.get("distance_label", ""))

    run_id = meta.get("run_id") or run_dir.name
    created_utc = flags.get("created_utc") or meta.get("created_utc")

    signal_dbm = iw_before.get("signal_dbm")
    signal_avg_dbm = sta_before.get("signal_avg_dbm")
    expected_tp_kbps = sta_before.get("expected_throughput_kbps")

    out: Dict[str, Any] = {
        "run_dir": str(run_dir),
        "run_id": run_id,
        "created_utc": created_utc,

        "distance_label": distance_label,
        "distance_m": distance_m,

        "band": band,
        "freq_mhz": freq_mhz,
        "freq_ghz": freq_ghz,
        "channel_num": freq_mhz_to_channel(freq_mhz),
        "channel_freq_mhz": freq_mhz,

        "ssid": iw_before.get("ssid") or meta.get("ssid_actual") or meta.get("ssid_label"),
        "bssid": iw_before.get("bssid") or flags.get("bssid_actual"),

        # radio/link metrics (before snapshot)
        "signal_dbm": signal_dbm,
        "signal_avg_dbm": signal_avg_dbm,
        "expected_throughput_kbps": expected_tp_kbps,

        "tx_rate_mbps": iw_before.get("tx_rate_mbps"),
        "rx_rate_mbps": iw_before.get("rx_rate_mbps"),
        "bw_mhz": iw_before.get("bw_mhz"),
        "phy": iw_before.get("phy"),
        "mcs": iw_before.get("mcs"),
        "nss": iw_before.get("nss"),
        "he_gi": iw_before.get("he_gi"),

        # station dump (before)
        "sta_rx_rate_mbps": sta_before.get("rx_rate_mbps_station"),
        "sta_tx_rate_mbps": sta_before.get("tx_rate_mbps_station"),
        "sta_rx_bytes": sta_before.get("rx_bytes"),
        "sta_tx_bytes": sta_before.get("tx_bytes"),
        "sta_tx_retries": sta_before.get("tx_retries"),
        "sta_tx_failed": sta_before.get("tx_failed"),

        # throughput (UDP)
        "dl_mbps": ip_dl.get("mbps"),
        "dl_jitter_ms": ip_dl.get("jitter_ms"),
        "dl_lost_percent": ip_dl.get("lost_percent"),

        "ul_mbps": ip_ul.get("mbps"),
        "ul_jitter_ms": ip_ul.get("jitter_ms"),
        "ul_lost_percent": ip_ul.get("lost_percent"),

        # ping baseline
        "ping_rtt_avg_ms": ping.get("ping_rtt_avg_ms"),
        "ping_rtt_mdev_ms": ping.get("ping_rtt_mdev_ms"),
        "ping_loss_percent": ping.get("ping_loss_percent"),

        # validity
        "run_valid": safe_int(flags.get("run_valid")) if flags else None,
    }

    # After snapshots (for stability checks)
    out.update({
        "signal_dbm_after": iw_after.get("signal_dbm"),
        "tx_rate_mbps_after": iw_after.get("tx_rate_mbps"),
        "rx_rate_mbps_after": iw_after.get("rx_rate_mbps"),
        "signal_avg_dbm_after": sta_after.get("signal_avg_dbm"),
    })

    return out

def write_csv(rows: List[Dict[str, Any]], out_path: Path) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    # union of keys in stable first-seen order
    keys: List[str] = []
    seen = set()
    for r in rows:
        for k in r.keys():
            if k not in seen:
                seen.add(k)
                keys.append(k)

    with out_path.open("w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=keys)
        w.writeheader()
        for r in rows:
            w.writerow({k: r.get(k) for k in keys})

def pivot_heatmap(rows: List[Dict[str, Any]], metric: str) -> Tuple[List[str], List[Dict[str, Any]]]:
    """
    Create a pivot table: one row per distance, one column per freq (GHz), values = mean(metric).
    Returns (columns, pivot_rows)
    """
    groups: Dict[Tuple[float, float], List[float]] = {}
    distances: set = set()
    freqs: set = set()

    for r in rows:
        dist = safe_float(r.get("distance_m"))
        freq = safe_float(r.get("freq_ghz"))
        if freq is None:
            freq = safe_float(_band_to_ghz(r.get("band")))
        val = safe_float(r.get(metric))

        if dist is None or freq is None or val is None:
            continue

        key = (dist, freq)
        groups.setdefault(key, []).append(val)
        distances.add(dist)
        freqs.add(freq)

    dist_list = sorted(distances)
    freq_list = sorted(freqs)

    col_freqs = [f"{f:.3f}GHz" for f in freq_list]
    columns = ["distance_m"] + col_freqs

    pivot_rows: List[Dict[str, Any]] = []
    for d in dist_list:
        row: Dict[str, Any] = {"distance_m": d}
        for f, col in zip(freq_list, col_freqs):
            vals = groups.get((d, f), [])
            row[col] = round(sum(vals) / len(vals), 3) if vals else ""
        pivot_rows.append(row)

    return columns, pivot_rows

def write_pivot_csv(columns: List[str], rows: List[Dict[str, Any]], out_path: Path) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    with out_path.open("w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=columns)
        w.writeheader()
        for r in rows:
            w.writerow({k: r.get(k, "") for k in columns})

# -----------------------------
# CLI
# -----------------------------

def main(argv: Optional[List[str]] = None) -> int:
    # -----------------------------
    # CLI arguments
    # -----------------------------
    parser = argparse.ArgumentParser(
        description="Extract heatmap/table metrics from Wi-Fi run folders."
    )
    parser.add_argument(
        "inputs",
        nargs="*",
        default=["."],
        help="One or more run folders, AP names, or root folders containing run folders.",
    )
    parser.add_argument(
        "--out",
        default="heatmap_runs.csv",
        help="Output CSV (long form). Default: heatmap_runs.csv",
    )
    parser.add_argument(
        "--pivot",
        action="store_true",
        help="Also write pivot heatmap CSVs (DL/UL and optionally selected --metric).",
    )
    parser.add_argument(
        "--metric",
        default="dl_mbps",
        choices=["dl_mbps", "ul_mbps", "ping_rtt_avg_ms", "signal_dbm"],
        help="Extra metric pivot to generate when --pivot (DL/UL are always generated).",
    )
    parser.add_argument(
        "--pivot-dl-out",
        default="heatmap_dl_matrix.csv",
        help="Pivot output for DL. Default: heatmap_dl_matrix.csv",
    )
    parser.add_argument(
        "--pivot-ul-out",
        default="heatmap_ul_matrix.csv",
        help="Pivot output for UL. Default: heatmap_ul_matrix.csv",
    )
    parser.add_argument(
        "--pivot-metric-out",
        default="",
        help="Pivot output for --metric (optional). Default: heatmap_<metric>_matrix.csv",
    )
    parser.add_argument(
        "--include-invalid",
        action="store_true",
        help="Include runs even if run_valid != 1",
    )
    parser.add_argument("--ap", default="", help="AP name (e.g., AUT_B)")

    args = parser.parse_args(argv)
    # Allow --ap as shorthand for positional input
    if args.ap.strip():
        args.inputs = [args.ap.strip()]


    # -----------------------------
    # Project defaults
    # -----------------------------
    RAW_BASE = Path("/home/lord/projet-ter/data/raw/single-ap/heatmap")
    OUT_BASE = Path("/home/lord/projet-ter/results/single-ap")


    # -----------------------------
    # Normalize inputs:
    # - If an input exists on disk, treat it as a path
    # - If it does not exist but looks like an AP name (e.g. u7pro),
    #   map it to RAW_BASE/<ap>
    # -----------------------------
    normalized_inputs: List[Path] = []
    ap_name_for_defaults: Optional[str] = None

    for inp in args.inputs:
        p = Path(inp).expanduser()

        if p.exists():
            # Input is a real path
            normalized_inputs.append(p.resolve())

            # If user passed ".../heatmap/<ap>" then this basename is the AP.
            # If they passed a run dir, this will not necessarily be the AP; we only
            # use it as a "best effort" default.
            if ap_name_for_defaults is None:
                ap_name_for_defaults = p.name
            continue

        # Not an existing path: treat as AP name if it is a simple token
        # (letters/digits/._-). Example: "u7pro" => RAW_BASE/u7pro
        if re.fullmatch(r"[A-Za-z0-9_.-]+", inp):
            if ap_name_for_defaults is None:
                ap_name_for_defaults = inp
            normalized_inputs.append((RAW_BASE / inp).resolve())
        else:
            # Unknown token; keep as-is (discover_runs will likely find nothing)
            normalized_inputs.append(p.resolve())

    # Replace args.inputs with normalized absolute Paths (as strings if you prefer)
    # We keep them as Paths locally; no need to mutate args.inputs further.
    inputs = normalized_inputs

    # -----------------------------
    # Default output directory:
    # If user didn't override output filenames, place outputs under:
    #   OUT_BASE/<ap>/
    # This makes "python3 summarize_heatmap_singleap.py u7pro" work out-of-the-box.
    # -----------------------------
    if ap_name_for_defaults:
        default_out_dir = OUT_BASE / ap_name_for_defaults / "heatmap"

        if args.out == "heatmap_runs.csv":
            args.out = str(default_out_dir / "heatmap_runs.csv")
        if args.pivot_dl_out == "heatmap_dl_matrix.csv":
            args.pivot_dl_out = str(default_out_dir / "heatmap_dl_matrix.csv")
        if args.pivot_ul_out == "heatmap_ul_matrix.csv":
            args.pivot_ul_out = str(default_out_dir / "heatmap_ul_matrix.csv")

    # -----------------------------
    # Discover run directories from all inputs
    # -----------------------------
    all_runs: List[Path] = []
    for p in inputs:
        all_runs.extend(discover_runs(p))

    all_runs = sorted(set(all_runs))
    if not all_runs:
        print(
            "No run folders found. A run folder must contain: " + ", ".join(RUN_MARKER_FILES),
            file=sys.stderr,
        )
        return 2

    # -----------------------------
    # Extract metrics for each run and optionally filter invalid runs
    # -----------------------------
    rows: List[Dict[str, Any]] = []
    for rd in all_runs:
        r = extract_run(rd)
        rv = safe_int(r.get("run_valid"))
        if not args.include_invalid and rv is not None and rv != 1:
            continue
        rows.append(r)

    if not rows:
        print("No valid runs found (or all filtered out). Try --include-invalid.", file=sys.stderr)
        return 3

    # -----------------------------
    # Write long-form CSV
    # -----------------------------
    out_csv = Path(args.out).expanduser()
    out_csv.parent.mkdir(parents=True, exist_ok=True)
    write_csv(rows, out_csv)
    print(f"Wrote {len(rows)} rows to: {out_csv.resolve()}")

    # -----------------------------
    # Optionally write pivot matrices (distance x frequency)
    # -----------------------------
    if args.pivot:
        # If pivot outputs are relative, write them next to the main --out file.
        base_dir = out_csv.parent if str(out_csv.parent) not in ("", ".") else Path.cwd()

        dl_path = Path(args.pivot_dl_out).expanduser()
        if not dl_path.is_absolute():
            dl_path = base_dir / dl_path

        ul_path = Path(args.pivot_ul_out).expanduser()
        if not ul_path.is_absolute():
            ul_path = base_dir / ul_path

        # Always produce DL/UL pivots (backward compatible behavior)
        cols, prow = pivot_heatmap(rows, "dl_mbps")
        write_pivot_csv(cols, prow, dl_path)

        cols2, prow2 = pivot_heatmap(rows, "ul_mbps")
        write_pivot_csv(cols2, prow2, ul_path)

        print(f"Wrote pivot DL to: {dl_path.resolve()}")
        print(f"Wrote pivot UL to: {ul_path.resolve()}")

        # Also produce selected metric pivot if different from DL/UL
        metric = args.metric
        if metric not in ("dl_mbps", "ul_mbps"):
            metric_out = args.pivot_metric_out.strip()
            if not metric_out:
                metric_out = f"heatmap_{metric}_matrix.csv"

            metric_path = Path(metric_out).expanduser()
            if not metric_path.is_absolute():
                metric_path = base_dir / metric_path

            cols3, prow3 = pivot_heatmap(rows, metric)
            write_pivot_csv(cols3, prow3, metric_path)
            print(f"Wrote pivot {metric} to: {metric_path.resolve()}")

    return 0

if __name__ == "__main__":
    raise SystemExit(main())
