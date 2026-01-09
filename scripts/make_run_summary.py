#!/usr/bin/env python3
# -*- coding: utf-8 -*-

"""
make_run_summary.py (parameterized)

Purpose:
  Build TWO CSV outputs from raw run folders:
    1) summary_runs.csv        (compact)
    2) summary_runs_master.csv (rich / master)

Inputs:
  <proj>/data/raw/<scenario>/<ap>/<band>/<distance>/<RUN_DIR>/

Outputs:
  <proj>/results/<scenario>/<ap>/<band>/<distance>/excels/summary_runs.csv
  <proj>/results/<scenario>/<ap>/<band>/<distance>/excels/summary_runs_master.csv

Common parameters:
  --scenario  single-ap | multi-ap        (default: single-ap)
  --ap        u7-pro | raspberry-pi | cisco-c9115 | ...
  --band      2p4g | 5g | 6g | all        (default: 2p4g)
  --distance  near | mid | far | all      (default: near)
  --proj-root ~/projet-ter                (optional; auto-detect if omitted)

Examples:
  python3 make_run_summary.py --ap u7-pro
  python3 make_run_summary.py --ap u7-pro --distance mid --band 5g
  python3 make_run_summary.py --ap u7-pro --distance all --band all
"""

import argparse
import csv
import json
import re
import sys
from pathlib import Path
from typing import Dict, Any, Optional, List, Tuple


# -------- iw link / station dump --------
RE_SSID = re.compile(r"SSID:\s*(.+)")
RE_FREQ = re.compile(r"freq:\s*([\d.]+)")
RE_SIG = re.compile(r"signal:\s*(-?\d+)\s*dBm")
RE_RX = re.compile(r"rx bitrate:\s*([\d.]+)\s*MBit/s")
RE_TX = re.compile(r"tx bitrate:\s*([\d.]+)\s*MBit/s")
RE_BSSID = re.compile(r"Connected to\s+([0-9a-fA-F:]{17})")

# Station dump (best-effort, depends on driver/kernel)
RE_ST_TX_RETRIES = re.compile(r"tx retries:\s*(\d+)")
RE_ST_TX_FAILED = re.compile(r"tx failed:\s*(\d+)")
RE_ST_RX_BYTES = re.compile(r"rx bytes:\s*(\d+)")
RE_ST_TX_BYTES = re.compile(r"tx bytes:\s*(\d+)")
RE_ST_RX_PKTS = re.compile(r"rx packets:\s*(\d+)")
RE_ST_TX_PKTS = re.compile(r"tx packets:\s*(\d+)")
RE_ST_SIG_AVG = re.compile(r"signal avg:\s*(-?\d+)\s*dBm")
RE_ST_SIG_CURR = re.compile(r"signal:\s*(-?\d+)\s*dBm")

# -------- ping summaries --------
RE_PING_LOSS = re.compile(r"(\d+(?:\.\d+)?)%\s+packet loss")
RE_PING_TXRX = re.compile(r"(\d+)\s+packets transmitted,\s+(\d+)\s+received")
RE_RTT = re.compile(r"rtt min/avg/max/mdev = ([\d.]+)/([\d.]+)/([\d.]+)/([\d.]+)\s*ms")

# -------- run folder pattern --------
RE_RUN_DIR = re.compile(r".*_(?:r\d+|redo_r\d+)_\d{8}T\d{6}Z$")

# -------- filenames (from your bash collector) --------
F_META = "00_meta.txt"
F_LINK_BEFORE = "03_link_before.txt"
F_STA_BEFORE = "04_station_before.txt"
F_PING_BASE = "05_ping_baseline.txt"
F_IPERF_DL_J = "06_iperf3_tcp_DL.json"
F_IPERF_UL_J = "07_iperf3_tcp_UL.json"
F_IPERF_UN_J = "08_iperf3_under_load.json"
F_PING_LOAD = "09_ping_under_load_to_AP.txt"
F_LINK_AFTER = "10_link_after.txt"
F_STA_AFTER = "11_station_after.txt"

F_ERR_DL = "06_iperf3_tcp_DL_err.txt"
F_ERR_UL = "07_iperf3_tcp_UL_err.txt"
F_ERR_UN = "08_iperf3_under_load_err.txt"


def eprint(msg: str) -> None:
    print(msg, file=sys.stderr)


def die(msg: str, code: int = 1) -> None:
    eprint(msg)
    raise SystemExit(code)


def read_text(p: Path) -> str:
    try:
        return p.read_text(encoding="utf-8", errors="replace")
    except FileNotFoundError:
        return ""


def read_json(p: Path) -> Optional[Dict[str, Any]]:
    try:
        return json.loads(p.read_text(encoding="utf-8", errors="replace"))
    except (FileNotFoundError, json.JSONDecodeError):
        return None


def classify_iperf_err(err_text: str) -> str:
    """
    Classify iperf3 stderr content into:
      - none:     empty stderr
      - teardown: common benign "end-of-test / JSON finish" / fd/cookie/mutex issues
      - fatal:    anything else (conservative)
    """
    s = (err_text or "").strip()
    if not s:
        return "none"

    sl = s.lower()
    teardown_markers = (
        "bad file descriptor",
        "unable to receive cookie",
        "pthread_mutex",
        "iperf_json_finish",
        "pthread_mutex_lock",
        "pthread_mutex_unlock",
    )
    if any(m in sl for m in teardown_markers):
        return "teardown"
    return "fatal"


def last_match(regex: re.Pattern, text: str, default: str = "") -> str:
    m = regex.findall(text)
    return m[-1].strip() if m else default


def parse_link(text: str) -> Dict[str, str]:
    return {
        "ssid": last_match(RE_SSID, text, ""),
        "bssid": last_match(RE_BSSID, text, ""),
        "freq": last_match(RE_FREQ, text, ""),
        "signal_dbm": last_match(RE_SIG, text, ""),
        "rx_mbps": last_match(RE_RX, text, ""),
        "tx_mbps": last_match(RE_TX, text, ""),
    }


def parse_station_dump(text: str) -> Dict[str, str]:
    return {
        "tx_retries": last_match(RE_ST_TX_RETRIES, text, ""),
        "tx_failed": last_match(RE_ST_TX_FAILED, text, ""),
        "rx_bytes": last_match(RE_ST_RX_BYTES, text, ""),
        "tx_bytes": last_match(RE_ST_TX_BYTES, text, ""),
        "rx_pkts": last_match(RE_ST_RX_PKTS, text, ""),
        "tx_pkts": last_match(RE_ST_TX_PKTS, text, ""),
        "signal_avg_dbm": last_match(RE_ST_SIG_AVG, text, ""),
        "signal_dbm": last_match(RE_ST_SIG_CURR, text, ""),
    }


def parse_ping(text: str) -> Dict[str, str]:
    out = {
        "tx": "",
        "rx": "",
        "loss_pct": "",
        "rtt_min_ms": "",
        "rtt_avg_ms": "",
        "rtt_max_ms": "",
        "rtt_mdev_ms": "",
    }

    m_txrx = RE_PING_TXRX.search(text)
    if m_txrx:
        out["tx"] = m_txrx.group(1)
        out["rx"] = m_txrx.group(2)

    m_loss = RE_PING_LOSS.search(text)
    if m_loss:
        try:
            out["loss_pct"] = f"{float(m_loss.group(1)):.3f}"
        except Exception:
            out["loss_pct"] = m_loss.group(1)

    m_rtt = RE_RTT.search(text)
    if m_rtt:
        out["rtt_min_ms"] = m_rtt.group(1)
        out["rtt_avg_ms"] = m_rtt.group(2)
        out["rtt_max_ms"] = m_rtt.group(3)
        out["rtt_mdev_ms"] = m_rtt.group(4)

    return out


def parse_meta(text: str) -> Dict[str, str]:
    out: Dict[str, str] = {}
    for line in text.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out


def bps_to_mbps(bps: float) -> float:
    return bps / 1_000_000.0


def iperf_extract(j: Optional[Dict[str, Any]]) -> Dict[str, str]:
    out = {
        "mbps_sender": "",
        "bytes_sender": "",
        "seconds_sender": "",
        "retransmits_sender": "",
        "mbps_receiver": "",
        "bytes_receiver": "",
        "seconds_receiver": "",
        "cpu_host_total_pct": "",
        "cpu_remote_total_pct": "",
    }
    if not isinstance(j, dict):
        return out

    end = j.get("end", {})
    if not isinstance(end, dict):
        return out

    cpu = end.get("cpu_utilization_percent", {})
    if isinstance(cpu, dict):
        ht = cpu.get("host_total")
        rt = cpu.get("remote_total")
        if ht is not None:
            out["cpu_host_total_pct"] = str(ht)
        if rt is not None:
            out["cpu_remote_total_pct"] = str(rt)

    sum_sent = end.get("sum_sent", {})
    sum_recv = end.get("sum_received", {})

    if isinstance(sum_sent, dict) and "bits_per_second" in sum_sent:
        try:
            out["mbps_sender"] = f"{bps_to_mbps(float(sum_sent['bits_per_second'])):.3f}"
        except Exception:
            pass
        if "bytes" in sum_sent:
            out["bytes_sender"] = str(sum_sent.get("bytes", ""))
        if "seconds" in sum_sent:
            out["seconds_sender"] = str(sum_sent.get("seconds", ""))
        if "retransmits" in sum_sent:
            out["retransmits_sender"] = str(sum_sent.get("retransmits", ""))

    if isinstance(sum_recv, dict) and "bits_per_second" in sum_recv:
        try:
            out["mbps_receiver"] = f"{bps_to_mbps(float(sum_recv['bits_per_second'])):.3f}"
        except Exception:
            pass
        if "bytes" in sum_recv:
            out["bytes_receiver"] = str(sum_recv.get("bytes", ""))
        if "seconds" in sum_recv:
            out["seconds_receiver"] = str(sum_recv.get("seconds", ""))

    return out


def missing_flag(j: Optional[Dict[str, Any]], metric_str: str) -> str:
    if j is None:
        return "1"
    return "1" if metric_str == "" else "0"


def run_quality(
    dl_missing: str,
    ul_missing: str,
    under_missing: str,
    dl_err_class: str,
    ul_err_class: str,
    under_err_class: str,
) -> str:
    """
    Conservative roll-up:
      BAD  : any missing metric OR any fatal iperf error
      WARN : any teardown iperf error (benign-ish) and not BAD
      OK   : clean
    """
    if dl_missing == "1" or ul_missing == "1" or under_missing == "1":
        return "BAD"
    if "fatal" in (dl_err_class, ul_err_class, under_err_class):
        return "BAD"
    if "teardown" in (dl_err_class, ul_err_class, under_err_class):
        return "WARN"
    return "OK"


def write_csv(path: Path, fieldnames: List[str], rows: List[Dict[str, Any]]) -> None:
    with path.open("w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=fieldnames, extrasaction="ignore")
        w.writeheader()
        w.writerows(rows)


def detect_project_root(start: Path) -> Optional[Path]:
    """
    Try to detect <proj> by walking up:
      - has data/ and results/ (and ideally .git/)
    """
    cur = start.resolve()
    for _ in range(12):
        if (cur / "data").is_dir() and (cur / "results").is_dir():
            return cur
        cur = cur.parent
    return None


def build_rows_for_one_target(
    proj_root: Path, scenario: str, ap: str, band: str, dist: str
) -> Tuple[Path, Path, Path, List[Dict[str, Any]], List[Dict[str, Any]]]:
    runs_root = proj_root / "data" / "raw" / scenario / ap / band / dist
    out_dir = proj_root / "results" / scenario / ap / band / dist / "excels"
    out_csv_compact = out_dir / "summary_runs.csv"
    out_csv_master = out_dir / "summary_runs_master.csv"

    run_dirs = sorted([p for p in runs_root.iterdir() if p.is_dir() and RE_RUN_DIR.match(p.name)])

    compact_rows: List[Dict[str, Any]] = []
    master_rows: List[Dict[str, Any]] = []

    for run in run_dirs:
        meta = parse_meta(read_text(run / F_META))

        link_b = parse_link(read_text(run / F_LINK_BEFORE))
        link_a = parse_link(read_text(run / F_LINK_AFTER))

        sta_b = parse_station_dump(read_text(run / F_STA_BEFORE))
        sta_a = parse_station_dump(read_text(run / F_STA_AFTER))

        ping_base = parse_ping(read_text(run / F_PING_BASE))
        ping_load = parse_ping(read_text(run / F_PING_LOAD))

        dl_j = read_json(run / F_IPERF_DL_J)
        ul_j = read_json(run / F_IPERF_UL_J)
        un_j = read_json(run / F_IPERF_UN_J)

        dl_ex = iperf_extract(dl_j)
        ul_ex = iperf_extract(ul_j)
        un_ex = iperf_extract(un_j)

        dl_err = read_text(run / F_ERR_DL).strip()
        ul_err = read_text(run / F_ERR_UL).strip()
        un_err = read_text(run / F_ERR_UN).strip()

        dl_err_class = classify_iperf_err(dl_err)
        ul_err_class = classify_iperf_err(ul_err)
        un_err_class = classify_iperf_err(un_err)

        dl_missing = missing_flag(dl_j, dl_ex["mbps_sender"])
        ul_missing = missing_flag(ul_j, ul_ex["mbps_sender"])
        under_missing = missing_flag(un_j, un_ex["mbps_sender"])

        compact = {
            "scenario": scenario,
            "ap": ap,
            "band": band,
            "distance": dist,

            "run_dir": run.name,
            "run_id": meta.get("run_id", run.name),
            "ts_utc": meta.get("ts_utc", ""),

            "ap_ssid_meta": meta.get("ap_ssid", ""),
            "iface_meta": meta.get("iface", ""),
            "ap_ip_meta": meta.get("ap_ip", ""),
            "server_ip_meta": meta.get("server_ip", ""),
            "dur_tcp_meta": meta.get("dur_tcp", ""),
            "parallel_meta": meta.get("parallel", ""),

            "ssid_before": link_b["ssid"],
            "freq_before": link_b["freq"],
            "signal_dbm_before": link_b["signal_dbm"],
            "rx_mbps_before": link_b["rx_mbps"],
            "tx_mbps_before": link_b["tx_mbps"],

            "ssid_after": link_a["ssid"],
            "freq_after": link_a["freq"],
            "signal_dbm_after": link_a["signal_dbm"],
            "rx_mbps_after": link_a["rx_mbps"],
            "tx_mbps_after": link_a["tx_mbps"],

            # NOTE: names kept for backward compatibility with your current pipeline
            "tcp_dl_mbps_sum_sender": dl_ex["mbps_sender"],
            "tcp_ul_mbps_sum_sender": ul_ex["mbps_sender"],
            "underload_ul_mbps_sum_sender": un_ex["mbps_sender"],

            "ping_base_loss_pct": ping_base["loss_pct"],
            "ping_base_rtt_avg_ms": ping_base["rtt_avg_ms"],
            "ping_base_rtt_mdev_ms": ping_base["rtt_mdev_ms"],

            "ping_load_loss_pct": ping_load["loss_pct"],
            "ping_load_rtt_avg_ms": ping_load["rtt_avg_ms"],
            "ping_load_rtt_mdev_ms": ping_load["rtt_mdev_ms"],

            "dl_missing": dl_missing,
            "ul_missing": ul_missing,
            "under_missing": under_missing,

            "iperf_dl_err_nonempty": "1" if dl_err else "0",
            "iperf_ul_err_nonempty": "1" if ul_err else "0",
            "iperf_under_err_nonempty": "1" if un_err else "0",

            "iperf_dl_err_class": dl_err_class,
            "iperf_ul_err_class": ul_err_class,
            "iperf_under_err_class": un_err_class,

            "iperf_dl_err_head": (dl_err[:160].replace("\n", " | ") if dl_err else ""),
            "iperf_ul_err_head": (ul_err[:160].replace("\n", " | ") if ul_err else ""),
            "iperf_under_err_head": (un_err[:160].replace("\n", " | ") if un_err else ""),

            "run_quality": run_quality(dl_missing, ul_missing, under_missing,
                                       dl_err_class, ul_err_class, un_err_class),
        }
        compact_rows.append(compact)

        master = dict(compact)
        master.update({
            "bssid_before": link_b["bssid"],
            "bssid_after": link_a["bssid"],

            "ping_base_tx": ping_base["tx"],
            "ping_base_rx": ping_base["rx"],
            "ping_base_rtt_min_ms": ping_base["rtt_min_ms"],
            "ping_base_rtt_max_ms": ping_base["rtt_max_ms"],

            "ping_load_tx": ping_load["tx"],
            "ping_load_rx": ping_load["rx"],
            "ping_load_rtt_min_ms": ping_load["rtt_min_ms"],
            "ping_load_rtt_max_ms": ping_load["rtt_max_ms"],

            # DL
            "dl_mbps_sender": dl_ex["mbps_sender"],
            "dl_bytes_sender": dl_ex["bytes_sender"],
            "dl_seconds_sender": dl_ex["seconds_sender"],
            "dl_retrans_sender": dl_ex["retransmits_sender"],
            "dl_mbps_receiver": dl_ex["mbps_receiver"],
            "dl_bytes_receiver": dl_ex["bytes_receiver"],
            "dl_seconds_receiver": dl_ex["seconds_receiver"],
            "dl_cpu_host_total_pct": dl_ex["cpu_host_total_pct"],
            "dl_cpu_remote_total_pct": dl_ex["cpu_remote_total_pct"],

            # UL
            "ul_mbps_sender": ul_ex["mbps_sender"],
            "ul_bytes_sender": ul_ex["bytes_sender"],
            "ul_seconds_sender": ul_ex["seconds_sender"],
            "ul_retrans_sender": ul_ex["retransmits_sender"],
            "ul_mbps_receiver": ul_ex["mbps_receiver"],
            "ul_bytes_receiver": ul_ex["bytes_receiver"],
            "ul_seconds_receiver": ul_ex["seconds_receiver"],
            "ul_cpu_host_total_pct": ul_ex["cpu_host_total_pct"],
            "ul_cpu_remote_total_pct": ul_ex["cpu_remote_total_pct"],

            # Under-load
            "under_mbps_sender": un_ex["mbps_sender"],
            "under_bytes_sender": un_ex["bytes_sender"],
            "under_seconds_sender": un_ex["seconds_sender"],
            "under_retrans_sender": un_ex["retransmits_sender"],
            "under_mbps_receiver": un_ex["mbps_receiver"],
            "under_bytes_receiver": un_ex["bytes_receiver"],
            "under_seconds_receiver": un_ex["seconds_receiver"],
            "under_cpu_host_total_pct": un_ex["cpu_host_total_pct"],
            "under_cpu_remote_total_pct": un_ex["cpu_remote_total_pct"],

            # station
            "sta_before_tx_retries": sta_b["tx_retries"],
            "sta_before_tx_failed": sta_b["tx_failed"],
            "sta_before_rx_bytes": sta_b["rx_bytes"],
            "sta_before_tx_bytes": sta_b["tx_bytes"],
            "sta_before_rx_pkts": sta_b["rx_pkts"],
            "sta_before_tx_pkts": sta_b["tx_pkts"],
            "sta_before_signal_avg_dbm": sta_b["signal_avg_dbm"],
            "sta_before_signal_dbm": sta_b["signal_dbm"],

            "sta_after_tx_retries": sta_a["tx_retries"],
            "sta_after_tx_failed": sta_a["tx_failed"],
            "sta_after_rx_bytes": sta_a["rx_bytes"],
            "sta_after_tx_bytes": sta_a["tx_bytes"],
            "sta_after_rx_pkts": sta_a["rx_pkts"],
            "sta_after_tx_pkts": sta_a["tx_pkts"],
            "sta_after_signal_avg_dbm": sta_a["signal_avg_dbm"],
            "sta_after_signal_dbm": sta_a["signal_dbm"],
        })
        master_rows.append(master)

    return runs_root, out_dir, out_csv_compact, compact_rows, master_rows


def union_fieldnames(rows: List[Dict[str, Any]], prefer_first_row_order: bool = True) -> List[str]:
    """
    Build stable CSV columns:
      - keep first row key order (if enabled)
      - then append any extra keys (sorted)
    """
    if not rows:
        return []
    first = list(rows[0].keys()) if prefer_first_row_order else []
    seen = set(first)
    extras = []
    for r in rows:
        for k in r.keys():
            if k not in seen:
                seen.add(k)
                extras.append(k)
    # make extras reproducible
    extras_sorted = sorted(extras)
    return first + extras_sorted


def run_one(
    proj_root: Path,
    scenario: str,
    ap: str,
    band: str,
    dist: str,
    quiet: bool,
    strict: bool,
) -> int:
    runs_root = proj_root / "data" / "raw" / scenario / ap / band / dist
    if not runs_root.exists():
        if strict:
            die(f"Missing raw folder: {runs_root}", 2)
        if not quiet:
            print(f"SKIP: missing raw folder: {runs_root}")
        return 0

    run_dirs = sorted([p for p in runs_root.iterdir() if p.is_dir() and RE_RUN_DIR.match(p.name)])
    if not run_dirs:
        if strict:
            die(f"No runs found under: {runs_root}", 3)
        if not quiet:
            print(f"SKIP: no runs found under: {runs_root}")
        return 0

    runs_root, out_dir, out_csv_compact, compact_rows, master_rows = build_rows_for_one_target(
        proj_root, scenario, ap, band, dist
    )
    out_csv_master = out_dir / "summary_runs_master.csv"
    out_dir.mkdir(parents=True, exist_ok=True)

    compact_fields = union_fieldnames(compact_rows, prefer_first_row_order=True)
    master_fields = union_fieldnames(master_rows, prefer_first_row_order=True)

    write_csv(out_csv_compact, compact_fields, compact_rows)
    write_csv(out_csv_master, master_fields, master_rows)

    if not quiet:
        print(f"[OK] {scenario}/{ap}/{band}/{dist}: {len(compact_rows)} runs")
        print(f"     Input : {runs_root}")
        print(f"     Output: {out_csv_compact}")
        print(f"     Output: {out_csv_master}")

    return 0


def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser()
    p.add_argument(
        "--proj-root",
        default=None,
        help="Path to project root (default: auto-detect; fallback: ~/projet-ter)",
    )
    p.add_argument("--scenario", default="single-ap", help="single-ap / multi-ap")
    p.add_argument("--ap", required=True, help="AP folder name (e.g., u7-pro)")
    p.add_argument("--band", default="2p4g", help="2p4g/5g/6g or all")
    p.add_argument("--distance", default="near", help="near/mid/far or all")
    p.add_argument("--quiet", action="store_true", help="Less console output")
    p.add_argument("--strict", action="store_true", help="Fail if folders/runs are missing instead of SKIP")
    return p.parse_args()


def main() -> int:
    args = parse_args()

    if args.proj_root:
        proj_root = Path(args.proj_root).expanduser().resolve()
    else:
        proj_root = detect_project_root(Path(__file__).resolve().parent) or (Path.home() / "projet-ter")
        proj_root = proj_root.expanduser().resolve()

    distances = ["near", "mid", "far"] if args.distance == "all" else [args.distance]
    bands = ["2p4g", "5g", "6g"] if args.band == "all" else [args.band]

    rc = 0
    for d in bands:
        for b in distances:
            rc = max(rc, run_one(proj_root, args.scenario, args.ap, d, b, args.quiet, args.strict))
    return rc


if __name__ == "__main__":
    raise SystemExit(main())
