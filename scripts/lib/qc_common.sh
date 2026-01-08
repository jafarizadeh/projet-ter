#!/usr/bin/env bash
set -euo pipefail

# ==========================
# qc_common.sh (read-only)
# Shared QC logic for:
#   - run_single_ap.sh  (writes 12_validity_flags.txt)
#   - check_runs.sh     (prints PASS/FAIL)
#
# Output format (lines):
#   QC_REQUIRED_<file>=OK|EMPTY_OR_MISSING
#   QC_JSON_<file>=OK|JSON_INVALID|JSON_MISSING_KEYS|EMPTY_OR_MISSING
#   QC_PING_<BASE|LOAD>_SUMMARY=OK|MISSING
#   QC_PING_<BASE|LOAD>_RTT=OK|MISSING
#   QC_ERR_<file>=OK|NONEMPTY
#   QC_SSID=OK|MISMATCH
#   QC_BSSID=OK|MISMATCH|SKIP
#   QC_STATUS=OK|WARN|FAIL
# ==========================

qc__has_cmd() { command -v "$1" >/dev/null 2>&1; }

qc__file_ok() { [[ -s "$1" ]]; } # exists + non-empty

qc__ping_summary_present() {
  local f="$1"
  grep -q "packets transmitted" "$f" 2>/dev/null && grep -q "packet loss" "$f" 2>/dev/null
}

qc__ping_rtt_present() {
  local f="$1"
  grep -q "rtt min/avg/max/mdev" "$f" 2>/dev/null
}

qc__iw_link_ssid() {
  local f="$1"
  awk -F': ' '/SSID:/{print $2; exit}' "$f" 2>/dev/null || true
}

qc__iw_link_bssid() {
  local f="$1"
  awk '/Connected to/{print $3; exit}' "$f" 2>/dev/null | tr 'A-Z' 'a-z' || true
}

qc__json_check_iperf() {
  # prints one token:
  # OK | JSON_INVALID | JSON_MISSING_KEYS
  # Criteria:
  #   must parse JSON, must have .end,
  #   must have at least one of:
  #     end.sum_sent.bits_per_second OR end.sum_received.bits_per_second
  local f="$1"
  python3 - <<'PY' "$f"
import json,sys
p=sys.argv[1]
try:
    with open(p,'r',encoding='utf-8',errors='replace') as fh:
        j=json.load(fh)
except Exception:
    print("JSON_INVALID"); sys.exit(0)

end=j.get("end")
if not isinstance(end, dict):
    print("JSON_MISSING_KEYS"); sys.exit(0)

def ok_sum(d):
    return isinstance(d, dict) and ("bits_per_second" in d)

if ok_sum(end.get("sum_sent")) or ok_sum(end.get("sum_received")):
    print("OK"); sys.exit(0)

print("JSON_MISSING_KEYS")
PY
}

qc_run_dir() {
  # usage:
  #   qc_run_dir <RUN_DIR> <EXPECTED_SSID> <EXPECTED_BSSID_OR_EMPTY> <ERR_MODE>
  #
  # ERR_MODE:
  #   WARN : FAIL only on hard errors, WARN on soft issues
  #   FAIL : WARN promoted to FAIL
  local run_dir="$1"
  local exp_ssid="${2:-}"
  local exp_bssid="${3:-}"
  local err_mode="${4:-WARN}"

  local hard_fail=0
  local soft_warn=0

  # ---- required files (for your pipeline) ----
  # (keep in sync with collector + summary script)
  local req_files=(
    "00_meta.txt"
    "03_link_before.txt"
    "04_station_before.txt"
    "05_ping_baseline.txt"
    "06_iperf3_tcp_DL.json"
    "07_iperf3_tcp_UL.json"
    "08_iperf3_under_load.json"
    "09_ping_under_load_to_AP.txt"
    "10_link_after.txt"
    "11_station_after.txt"
  )

  for f in "${req_files[@]}"; do
    if qc__file_ok "$run_dir/$f"; then
      echo "QC_REQUIRED_${f}=OK"
    else
      echo "QC_REQUIRED_${f}=EMPTY_OR_MISSING"
      hard_fail=1
    fi
  done

  # ---- SSID/BSSID match (uses link_before) ----
  local got_ssid got_bssid
  got_ssid="$(qc__iw_link_ssid "$run_dir/03_link_before.txt")"
  got_bssid="$(qc__iw_link_bssid "$run_dir/03_link_before.txt")"

  if [[ -n "$exp_ssid" && "$got_ssid" != "$exp_ssid" ]]; then
    echo "QC_SSID=MISMATCH"
    hard_fail=1
  else
    echo "QC_SSID=OK"
  fi

  if [[ -n "$exp_bssid" ]]; then
    local exp_bssid_lc
    exp_bssid_lc="$(echo "$exp_bssid" | tr 'A-Z' 'a-z')"
    if [[ -n "$got_bssid" && "$got_bssid" != "$exp_bssid_lc" ]]; then
      echo "QC_BSSID=MISMATCH"
      soft_warn=1
    else
      echo "QC_BSSID=OK"
    fi
  else
    echo "QC_BSSID=SKIP"
  fi

  # ---- ping checks ----
  if qc__file_ok "$run_dir/05_ping_baseline.txt" && qc__ping_summary_present "$run_dir/05_ping_baseline.txt"; then
    echo "QC_PING_BASE_SUMMARY=OK"
  else
    echo "QC_PING_BASE_SUMMARY=MISSING"
    hard_fail=1
  fi

  if qc__file_ok "$run_dir/05_ping_baseline.txt" && qc__ping_rtt_present "$run_dir/05_ping_baseline.txt"; then
    echo "QC_PING_BASE_RTT=OK"
  else
    echo "QC_PING_BASE_RTT=MISSING"
    soft_warn=1
  fi

  if qc__file_ok "$run_dir/09_ping_under_load_to_AP.txt" && qc__ping_summary_present "$run_dir/09_ping_under_load_to_AP.txt"; then
    echo "QC_PING_LOAD_SUMMARY=OK"
  else
    echo "QC_PING_LOAD_SUMMARY=MISSING"
    hard_fail=1
  fi

  if qc__file_ok "$run_dir/09_ping_under_load_to_AP.txt" && qc__ping_rtt_present "$run_dir/09_ping_under_load_to_AP.txt"; then
    echo "QC_PING_LOAD_RTT=OK"
  else
    echo "QC_PING_LOAD_RTT=MISSING"
    soft_warn=1
  fi

  # ---- iperf JSON checks ----
  for j in "06_iperf3_tcp_DL.json" "07_iperf3_tcp_UL.json" "08_iperf3_under_load.json"; do
    if qc__file_ok "$run_dir/$j"; then
      local st
      st="$(qc__json_check_iperf "$run_dir/$j")"
      echo "QC_JSON_${j}=${st}"
      if [[ "$st" == "JSON_INVALID" ]]; then
        hard_fail=1
      elif [[ "$st" == "JSON_MISSING_KEYS" ]]; then
        soft_warn=1
      fi
    else
      echo "QC_JSON_${j}=EMPTY_OR_MISSING"
      hard_fail=1
    fi
  done

  # ---- error logs (non-empty => soft warn) ----
  local err_files=("06_iperf3_tcp_DL_err.txt" "07_iperf3_tcp_UL_err.txt" "08_iperf3_under_load_err.txt")
  for e in "${err_files[@]}"; do
    if [[ -s "$run_dir/$e" ]]; then
      echo "QC_ERR_${e}=NONEMPTY"
      soft_warn=1
    else
      echo "QC_ERR_${e}=OK"
    fi
  done

  # ---- final status ----
  local status="OK"
  if [[ $hard_fail -eq 1 ]]; then
    status="FAIL"
  elif [[ $soft_warn -eq 1 ]]; then
    status="WARN"
  fi

  # Promote WARN -> FAIL if requested
  if [[ "$err_mode" == "FAIL" && "$status" == "WARN" ]]; then
    status="FAIL"
  fi

  echo "QC_STATUS=$status"
}
