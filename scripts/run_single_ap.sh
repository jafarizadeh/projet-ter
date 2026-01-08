#!/usr/bin/env bash
set -euo pipefail

# =========================
# run_single_ap.sh (generic, parameterized)
# =========================
#
# Purpose:
#   Collect raw measurement outputs for ONE AP and save each run into a timestamped folder.
#   Output structure is compatible with make_run_summary.py (parameterized).
#
# Outputs:
#   <proj>/data/raw/<scenario>/<ap>/<distance>/<band>/<RUN_ID>/
#     00_meta.txt
#     01_versions.txt
#     02_iw_reg_get.txt
#     03_link_before.txt
#     04_station_before.txt
#     05_ping_baseline.txt
#     06_iperf3_tcp_DL.json + 06_iperf3_tcp_DL_err.txt
#     07_iperf3_tcp_UL.json + 07_iperf3_tcp_UL_err.txt
#     08_iperf3_under_load.json + 08_iperf3_under_load_err.txt
#     09_ping_under_load_to_AP.txt
#     10_link_after.txt
#     11_station_after.txt
#     12_validity_flags.txt
#
# Example:
#   ./run_single_ap.sh --distance near --band 2p4g --ssid "U7Pro-2.4GHZ" \
#     --iface wlp0s20f3 --ap-ip 192.168.1.56 --server-ip 192.168.1.46 \
#     --tag U7PRO_24G_near --runs 10
#
# Notes:
# - Client must already be connected to the target SSID.
# - iperf3 server must be running on SERVER_IP:5201
# - If not root, ping interval < 0.2s may be clamped to 0.2s.

# ---------- defaults ----------
SCENARIO="single-ap"
AP_NAME="u7-pro"
DIST="near"            # near|mid|far
BAND="2p4g"            # 2p4g|5g|6g

AP_SSID="U7Pro-2.4GHZ"
AP_BSSID=""            # optional: lock to specific BSSID
IFACE="wlp0s20f3"
AP_IP="192.168.1.56"
SERVER_IP="192.168.1.46"

TAG="U7PRO"
RUNS=10

PING_BASELINE_COUNT=100
DUR_TCP=60
PARALLEL=4

PING_LOAD_SECONDS=60
PING_LOAD_INTERVAL="0.05"
SLEEP_BETWEEN_RUNS=15

ERR_MODE="WARN"        # WARN | FAIL
# ----------------------------

usage(){
  cat <<EOF
Usage:
  $0 [options]

Core:
  --scenario <name>           (default: $SCENARIO)
  --ap <name>                 (default: $AP_NAME)
  --distance <near|mid|far>   (default: $DIST)
  --band <2p4g|5g|6g>         (default: $BAND)

Wi-Fi / Network:
  --ssid <ssid>               (default: $AP_SSID)
  --bssid <xx:xx:..>          (optional: verify connected BSSID)
  --iface <iface>             (default: $IFACE)
  --ap-ip <ip>                (default: $AP_IP)
  --server-ip <ip>            (default: $SERVER_IP)

Run control:
  --tag <tag>                 (default: $TAG)
  --runs <n>                  (default: $RUNS)
  --dur-tcp <sec>             (default: $DUR_TCP)
  --parallel <n>              (default: $PARALLEL)
  --ping-base-count <n>       (default: $PING_BASELINE_COUNT)
  --ping-load-seconds <sec>   (default: $PING_LOAD_SECONDS)
  --ping-load-interval <sec>  (default: $PING_LOAD_INTERVAL)
  --sleep <sec>               (default: $SLEEP_BETWEEN_RUNS)
  --err-mode <WARN|FAIL>      (default: $ERR_MODE)

Examples:
  $0 --distance near --band 2p4g --ssid "U7Pro-2.4GHZ" --tag U7PRO_24G_near --runs 10
  $0 --distance mid  --band 5g   --ssid "U7Pro-5GHZ"   --tag U7PRO_5G_mid  --runs 10
  $0 --distance far  --band 6g   --ssid "U7Pro-6GHZ"   --tag U7PRO_6G_far  --runs 10
EOF
}

# ---------- parse args ----------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --scenario) SCENARIO="$2"; shift 2;;
    --ap) AP_NAME="$2"; shift 2;;
    --distance) DIST="$2"; shift 2;;
    --band) BAND="$2"; shift 2;;

    --ssid) AP_SSID="$2"; shift 2;;
    --bssid) AP_BSSID="$2"; shift 2;;
    --iface) IFACE="$2"; shift 2;;
    --ap-ip) AP_IP="$2"; shift 2;;
    --server-ip) SERVER_IP="$2"; shift 2;;

    --tag) TAG="$2"; shift 2;;
    --runs) RUNS="$2"; shift 2;;

    --dur-tcp) DUR_TCP="$2"; shift 2;;
    --parallel) PARALLEL="$2"; shift 2;;
    --ping-base-count) PING_BASELINE_COUNT="$2"; shift 2;;

    --ping-load-seconds) PING_LOAD_SECONDS="$2"; shift 2;;
    --ping-load-interval) PING_LOAD_INTERVAL="$2"; shift 2;;

    --sleep) SLEEP_BETWEEN_RUNS="$2"; shift 2;;
    --err-mode) ERR_MODE="$2"; shift 2;;

    -h|--help) usage; exit 0;;
    *) echo "Unknown arg: $1" >&2; usage; exit 2;;
  esac
done

# ---------- project-aware roots ----------
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
OUT_ROOT="$PROJ_ROOT/data/raw/$SCENARIO/$AP_NAME/$DIST/$BAND"

need_cmd(){ command -v "$1" >/dev/null 2>&1 || { echo "Missing: $1" >&2; exit 1; }; }
need_cmd iw; need_cmd nmcli; need_cmd ip; need_cmd ping; need_cmd iperf3; need_cmd uname; need_cmd date; need_cmd git; need_cmd timeout; need_cmd awk; need_cmd sed

ts_utc(){ date -u +"%Y%m%dT%H%M%SZ"; }
git_rev(){ git -C "$PROJ_ROOT" rev-parse --short HEAD 2>/dev/null || echo "unknown"; }
tcp_port_check(){ timeout 2 bash -c "</dev/tcp/$SERVER_IP/5201" >/dev/null 2>&1; }

fail_or_warn(){
  local msg="$1"
  if [[ "${ERR_MODE^^}" == "FAIL" ]]; then
    echo "ERROR: $msg" >&2
    exit 2
  else
    echo "WARN : $msg" >&2
  fi
}

ping_summary_present(){
  local f="$1"
  grep -q "packets transmitted" "$f" 2>/dev/null && grep -q "packet loss" "$f" 2>/dev/null
}
ping_rtt_present(){
  local f="$1"
  grep -q "rtt min/avg/max/mdev" "$f" 2>/dev/null
}

json_valid(){
  # usage: json_valid <file>
  local f="$1"
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$f" <<'PY'
import json,sys
p=sys.argv[1]
try:
    with open(p,'r',encoding='utf-8',errors='replace') as fp:
        json.load(fp)
    sys.exit(0)
except Exception:
    sys.exit(1)
PY
    return $?
  fi
  # fallback heuristic if python3 not available
  grep -q '"end"' "$f" 2>/dev/null && grep -q '"sum_' "$f" 2>/dev/null
}

qc_write_flags(){
  # Print QC flags for a RUN_DIR to stdout (caller redirects to 12_validity_flags.txt)
  local run_dir="$1"

  local required=(
    "03_link_before.txt"
    "05_ping_baseline.txt"
    "06_iperf3_tcp_DL.json"
    "07_iperf3_tcp_UL.json"
    "08_iperf3_under_load.json"
    "09_ping_under_load_to_AP.txt"
    "10_link_after.txt"
  )

  for f in "${required[@]}"; do
    [[ -s "$run_dir/$f" ]] && echo "$f=OK" || echo "$f=EMPTY_OR_MISSING"
  done
  iperf_err_class(){
    local f="$1"
    [[ ! -s "$f" ]] && { echo "none"; return; }
    if grep -qiE "Bad file descriptor|unable to receive cookie|pthread_mutex_|iperf_json_finish" "$f"; then
      echo "teardown"
    else
      echo "fatal"
    fi
  }

  # JSON validity
  for j in "06_iperf3_tcp_DL.json" "07_iperf3_tcp_UL.json" "08_iperf3_under_load.json"; do
    if [[ -s "$run_dir/$j" ]]; then
      json_valid "$run_dir/$j" && echo "$j=JSON_VALID" || echo "$j=JSON_SUSPECT"
    fi
  done

  # Ping checks
  ping_summary_present "$run_dir/05_ping_baseline.txt" && echo "05_ping_baseline_summary=OK" || echo "05_ping_baseline_summary=MISSING"
  ping_rtt_present     "$run_dir/05_ping_baseline.txt" && echo "05_ping_baseline_rtt=OK"     || echo "05_ping_baseline_rtt=MISSING"

  ping_summary_present "$run_dir/09_ping_under_load_to_AP.txt" && echo "09_ping_under_load_summary=OK" || echo "09_ping_under_load_summary=MISSING"
  ping_rtt_present     "$run_dir/09_ping_under_load_to_AP.txt" && echo "09_ping_under_load_rtt=OK"     || echo "09_ping_under_load_rtt=MISSING"

  # SSID/BSSID best-effort from saved iw link text
  if [[ -n "$AP_SSID" ]]; then
    grep -q "SSID: $AP_SSID" "$run_dir/03_link_before.txt" 2>/dev/null && echo "ssid_before=OK" || echo "ssid_before=MISMATCH"
    grep -q "SSID: $AP_SSID" "$run_dir/10_link_after.txt"  2>/dev/null && echo "ssid_after=OK"  || echo "ssid_after=MISMATCH"
  fi
  if [[ -n "$AP_BSSID" ]]; then
    local b="${AP_BSSID,,}"
    grep -qi "Connected to $b" "$run_dir/03_link_before.txt" 2>/dev/null && echo "bssid_before=OK" || echo "bssid_before=MISMATCH"
    grep -qi "Connected to $b" "$run_dir/10_link_after.txt"  2>/dev/null && echo "bssid_after=OK"  || echo "bssid_after=MISMATCH"
  fi

  # error heads
  for e in "06_iperf3_tcp_DL_err.txt" "07_iperf3_tcp_UL_err.txt" "08_iperf3_under_load_err.txt"; do
    if [[ -s "$run_dir/$e" ]]; then
      echo "--- $e head ---"
      sed -n '1,2p' "$run_dir/$e" 2>/dev/null || true
    fi
  done
}

qc_status_from_flags(){
  local flags="$1"
  local st="OK"
  grep -q "EMPTY_OR_MISSING" "$flags" 2>/dev/null && st="WARN"
  grep -q "JSON_SUSPECT"     "$flags" 2>/dev/null && st="WARN"
  grep -q "_summary=MISSING" "$flags" 2>/dev/null && st="WARN"
  grep -q "_rtt=MISSING"     "$flags" 2>/dev/null && st="WARN"
  grep -q "ssid_.*=MISMATCH" "$flags" 2>/dev/null && st="WARN"
  grep -q "bssid_.*=MISMATCH" "$flags" 2>/dev/null && st="WARN"
  echo "$st"
}

# clamp ping interval if not root and interval < 0.2s
PING_LOAD_INTERVAL_EFFECTIVE="$PING_LOAD_INTERVAL"
if [[ "$(id -u)" -ne 0 ]]; then
  if ! awk "BEGIN{exit !($PING_LOAD_INTERVAL >= 0.2)}"; then
    PING_LOAD_INTERVAL_EFFECTIVE="0.2"
    fail_or_warn "ping interval $PING_LOAD_INTERVAL requires privileges; clamped to $PING_LOAD_INTERVAL_EFFECTIVE"
  fi
fi

echo "== COLLECT =="
echo "Project : $PROJ_ROOT"
echo "Output  : $OUT_ROOT"
echo "Config  : scenario=$SCENARIO ap=$AP_NAME distance=$DIST band=$BAND"
echo "SSID    : $AP_SSID  iface=$IFACE"
[[ -n "$AP_BSSID" ]] && echo "BSSID   : $AP_BSSID (locked)"
echo "AP IP   : $AP_IP"
echo "Server  : $SERVER_IP:5201"
echo

echo "[*] Sanity checks..."
CUR_INFO="$(iw dev "$IFACE" link 2>/dev/null || true)"
CUR_SSID="$(awk -F': ' '/SSID:/{print $2; exit}' <<<"$CUR_INFO" || true)"
CUR_BSSID="$(awk '/Connected to/{print $3; exit}' <<<"$CUR_INFO" || true)"

if [[ "${CUR_SSID:-}" != "$AP_SSID" ]]; then
  echo "ERROR: Not connected to SSID=$AP_SSID (current: ${CUR_SSID:-none})" >&2
  exit 2
fi
if [[ -n "$AP_BSSID" && "${CUR_BSSID,,}" != "${AP_BSSID,,}" ]]; then
  echo "ERROR: Connected BSSID mismatch (current: ${CUR_BSSID:-none}, expected: $AP_BSSID)" >&2
  exit 2
fi

mkdir -p "$OUT_ROOT"

# warmup checks (WARN/FAIL depending on ERR_MODE)
ping -c 2 "$AP_IP" >/dev/null 2>&1 || fail_or_warn "AP ping failed (ICMP blocked?)"
ping -c 2 "$SERVER_IP" >/dev/null 2>&1 || fail_or_warn "Server ping failed (ICMP blocked?)"
tcp_port_check || fail_or_warn "TCP/5201 not reachable (iperf3 server/firewall?)"

# optional: disable Wi-Fi power save
iw dev "$IFACE" set power_save off 2>/dev/null || true

ok_runs=0
warn_runs=0
skip_runs=0

# nice [01/10] formatting
total="$RUNS"
w="${#total}"

for i in $(seq -w 1 "$RUNS"); do
  RUN_ID="${TAG}_r${i}_$(ts_utc)"
  RUN_DIR="$OUT_ROOT/$RUN_ID"
  mkdir -p "$RUN_DIR"

  # if port down right before run -> SKIP (unless FAIL)
  if ! tcp_port_check; then
    if [[ "${ERR_MODE^^}" == "FAIL" ]]; then
      echo "ERROR: Run $RUN_ID: TCP/5201 not reachable right before iperf" >&2
      exit 2
    fi
    printf "[%*s/%s] %s  ->  SKIP (TCP/5201 down)\n" "$w" "$i" "$RUNS" "$RUN_ID"
    skip_runs=$((skip_runs+1))
    sleep "$SLEEP_BETWEEN_RUNS"
    continue
  fi

  # 00 meta
  {
    echo "run_id=$RUN_ID"
    echo "ts_utc=$(date -u --iso-8601=seconds)"
    echo "git_commit=$(git_rev)"
    echo "scenario=$SCENARIO"
    echo "ap=$AP_NAME"
    echo "distance=$DIST"
    echo "band=$BAND"
    echo "ap_ssid=$AP_SSID"
    echo "ap_bssid_expected=$AP_BSSID"
    echo "iface=$IFACE"
    echo "ap_ip=$AP_IP"
    echo "server_ip=$SERVER_IP"
    echo "dur_tcp=$DUR_TCP"
    echo "parallel=$PARALLEL"
    echo "ping_baseline_count=$PING_BASELINE_COUNT"
    echo "ping_load_seconds=$PING_LOAD_SECONDS"
    echo "ping_load_interval_requested=$PING_LOAD_INTERVAL"
    echo "ping_load_interval_effective=$PING_LOAD_INTERVAL_EFFECTIVE"
    uname -a
    echo "--- timedatectl ---"
    timedatectl status 2>/dev/null || true
    echo "--- nmcli active ---"
    nmcli -f NAME,UUID,TYPE,DEVICE con show --active 2>/dev/null || true
    echo "--- iw power_save ---"
    iw dev "$IFACE" get power_save 2>/dev/null || true
  } > "$RUN_DIR/00_meta.txt" 2>&1

  # 01 versions
  {
    echo "iperf3_version:"; iperf3 --version | head -n 3
    echo; echo "nmcli_version:"; nmcli --version || true
    echo; echo "iw_version:"; iw --version 2>/dev/null || true
  } > "$RUN_DIR/01_versions.txt" 2>&1 || true

  # 02 regdomain
  iw reg get > "$RUN_DIR/02_iw_reg_get.txt" 2>&1 || true

  # 03 link before + 04 station before
  {
    echo "ip -4 addr show $IFACE"; ip -4 addr show "$IFACE"
    echo; echo "iw dev $IFACE info"; iw dev "$IFACE" info
    echo; echo "iw dev $IFACE link"; iw dev "$IFACE" link
  } > "$RUN_DIR/03_link_before.txt" 2>&1 || true
  iw dev "$IFACE" station dump > "$RUN_DIR/04_station_before.txt" 2>&1 || true

  # 05 ping baseline to server
  ping -D -c "$PING_BASELINE_COUNT" "$SERVER_IP" > "$RUN_DIR/05_ping_baseline.txt" 2>&1 || true

  # 06 TCP DL JSON
  iperf3 -c "$SERVER_IP" -R -t "$DUR_TCP" -P "$PARALLEL" -J \
    > "$RUN_DIR/06_iperf3_tcp_DL.json" 2> "$RUN_DIR/06_iperf3_tcp_DL_err.txt" || true

  # 07 TCP UL JSON
  iperf3 -c "$SERVER_IP" -t "$DUR_TCP" -P "$PARALLEL" -J \
    > "$RUN_DIR/07_iperf3_tcp_UL.json" 2> "$RUN_DIR/07_iperf3_tcp_UL_err.txt" || true

  # 08 under-load iperf (JSON) in bg + 09 ping under load to AP
  (
    iperf3 -c "$SERVER_IP" -t "$PING_LOAD_SECONDS" -P "$PARALLEL" -J \
      > "$RUN_DIR/08_iperf3_under_load.json" 2> "$RUN_DIR/08_iperf3_under_load_err.txt" || true
  ) &
  BG=$!

  ping -D -i "$PING_LOAD_INTERVAL_EFFECTIVE" -w "$PING_LOAD_SECONDS" "$AP_IP" \
    > "$RUN_DIR/09_ping_under_load_to_AP.txt" 2>&1 || true

  wait "$BG" || true

  # 06 TCP DL JSON
  iperf3 ... > 06.json 2>06_err.txt || true
  sleep 1

  # 07 TCP UL JSON
  iperf3 ... > 07.json 2>07_err.txt || true
  sleep 1

# 08/09 under-load
( iperf3 ... > 08.json 2>08_err.txt || true ) & BG=$!
ping ...
wait "$BG" || true
sleep 1


  # 10 link after + 11 station after
  {
    echo "iw dev $IFACE info"; iw dev "$IFACE" info
    echo; echo "iw dev $IFACE link"; iw dev "$IFACE" link
  } > "$RUN_DIR/10_link_after.txt" 2>&1 || true
  iw dev "$IFACE" station dump > "$RUN_DIR/11_station_after.txt" 2>&1 || true

  # 12 QC flags (content-aware)
  qc_write_flags "$RUN_DIR" > "$RUN_DIR/12_validity_flags.txt" 2>&1 || true
  for e in "06_iperf3_tcp_DL_err.txt" "07_iperf3_tcp_UL_err.txt" "08_iperf3_under_load_err.txt"; do
    echo "${e}_class=$(iperf_err_class "$run_dir/$e")"
  done

  status="$(qc_status_from_flags "$RUN_DIR/12_validity_flags.txt")"

  if [[ "$status" == "OK" ]]; then
    ok_runs=$((ok_runs+1))
  else
    warn_runs=$((warn_runs+1))
  fi

  printf "[%*s/%s] %s  ->  %s\n" "$w" "$i" "$RUNS" "$RUN_ID" "$status"
  sleep "$SLEEP_BETWEEN_RUNS"
done

echo
echo "== DONE =="
echo "Output   : $OUT_ROOT"
echo "OK runs  : $ok_runs"
echo "WARN runs: $warn_runs"
echo "SKIP runs: $skip_runs"
