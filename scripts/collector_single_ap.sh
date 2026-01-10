#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# collector_single_ap.sh  (thesis-grade raw collector)
# ============================================================
# Collect raw artifacts for ONE AP + ONE client + ONE (band, point)
# Covers (default):
#   T1: PHY/MAC snapshot (before/after): iw link/info + station dump + regdomain
#   T2: TCP throughput DL/UL (iperf3 JSON)
#   T3: UDP sweep (optional): throughput/loss/jitter sweep (iperf3 JSON)
#   T4: baseline latency to server (ping)
#   T5: latency under load (ping to AP + optional ping to server) + background load
#
# Output directory (thesis-aligned):
#   <proj>/data/raw/<scenario>/<ap>/<point>/<band>/<RUN_ID>/
#
# Artifacts (thesis-aligned naming, stable):
#   00_meta.txt
#   01_versions.txt
#   02_iw_reg_get.txt
#   03_link_before.txt
#   04_station_before.txt
#   05_ping_baseline_to_server.txt
#   06_iperf3_tcp_DL.json + 06_iperf3_tcp_DL_err.txt
#   07_iperf3_tcp_UL.json + 07_iperf3_tcp_UL_err.txt
#   08_iperf3_under_load_<MODE>.json + 08_iperf3_under_load_<MODE>_err.txt
#   09_ping_under_load_to_AP.txt
#   09b_ping_under_load_to_server.txt                  (optional)
#   10_udp_sweep_manifest.txt                          (optional)
#   10_udp_<label>.json + 10_udp_<label>_err.txt       (optional)
#   11_link_after.txt
#   12_station_after.txt
#   13_validity_flags.txt                              (includes run_valid=0|1)
#
# Notes:
# - This script is strictly for *raw capture*; summaries/plots belong in Python tools.
# - Redo policy (without overwrite) is implemented by the campaign runner; this script
#   always writes to a new RUN_ID directory.
# ============================================================

# ---------------- defaults ----------------
SCENARIO="single-ap"
AP_NAME="ap"
BAND="5g"
POINT="near"

AP_SSID=""
AP_BSSID=""                  # optional lock
IFACE="wlp0s20f3"

AP_IP=""                      # AP management IP (for T5 ping)
SERVER_IP=""                  # wired server IP (iperf3 endpoint)
IPERF_PORT="5201"

TAG="RUN"
RUNS=10

DUR_TCP=60
PARALLEL=4

PING_BASELINE_COUNT=100

PING_LOAD_SECONDS=60
PING_LOAD_INTERVAL="0.05"
PING_LOAD_TO_SERVER="0"       # 1 => also ping server during load

# Make per-echo timeout explicit (improves robustness under loss)
PING_ECHO_TIMEOUT="1"          # seconds, used as ping -W

LOAD_MODE="tcp"                # tcp|udp
LOAD_UDP_RATE="0"              # e.g. "300M" if LOAD_MODE=udp

ENABLE_UDP_SWEEP="0"
UDP_RATES=("50M" "100M" "200M" "300M" "400M")
UDP_SWEEP_SECONDS=30

SLEEP_BETWEEN_RUNS=15

# Behavior on non-critical errors (e.g., ICMP blocked)
ERR_MODE="WARN"                # WARN|FAIL
# -----------------------------------------

usage() {
  cat <<EOF
Usage:
  $0 [options]

Required (typical):
  --ssid <SSID> --iface <wlan_iface> --ap-ip <AP_mgmt_ip> --server-ip <server_ip>

Scenario tags:
  --scenario <name> --ap <ap_name> --band <2p4g|5g|6g> --point <near|mid|far|grid_id>
  --tag <TAG> --runs <N>

TCP:
  --dur-tcp <sec> --parallel <P>

Pings:
  --ping-base-count <N>
  --ping-load-seconds <sec> --ping-load-interval <sec>
  --ping-echo-timeout <sec>     (ping -W)
  --ping-load-to-server <0|1>

Under-load traffic:
  --load-mode <tcp|udp>
  --load-udp-rate <e.g. 300M>

UDP Sweep (T3):
  --enable-udp-sweep <0|1>
  --udp-sweep-seconds <sec>
  --udp-rates "50M,100M,200M"   (comma separated)

Other:
  --bssid <BSSID>
  --sleep <sec>
  --err-mode <WARN|FAIL>

EOF
}

# -------------- parse args --------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --scenario) SCENARIO="$2"; shift 2;;
    --ap) AP_NAME="$2"; shift 2;;
    --band) BAND="$2"; shift 2;;
    --point) POINT="$2"; shift 2;;

    --ssid) AP_SSID="$2"; shift 2;;
    --bssid) AP_BSSID="$2"; shift 2;;
    --iface) IFACE="$2"; shift 2;;

    --ap-ip) AP_IP="$2"; shift 2;;
    --server-ip) SERVER_IP="$2"; shift 2;;
    --iperf-port) IPERF_PORT="$2"; shift 2;;

    --tag) TAG="$2"; shift 2;;
    --runs) RUNS="$2"; shift 2;;

    --dur-tcp) DUR_TCP="$2"; shift 2;;
    --parallel) PARALLEL="$2"; shift 2;;

    --ping-base-count) PING_BASELINE_COUNT="$2"; shift 2;;
    --ping-load-seconds) PING_LOAD_SECONDS="$2"; shift 2;;
    --ping-load-interval) PING_LOAD_INTERVAL="$2"; shift 2;;
    --ping-echo-timeout) PING_ECHO_TIMEOUT="$2"; shift 2;;
    --ping-load-to-server) PING_LOAD_TO_SERVER="$2"; shift 2;;

    --load-mode) LOAD_MODE="$2"; shift 2;;
    --load-udp-rate) LOAD_UDP_RATE="$2"; shift 2;;

    --enable-udp-sweep) ENABLE_UDP_SWEEP="$2"; shift 2;;
    --udp-sweep-seconds) UDP_SWEEP_SECONDS="$2"; shift 2;;
    --udp-rates)
      IFS=',' read -r -a UDP_RATES <<<"$2"
      shift 2
      ;;

    --sleep) SLEEP_BETWEEN_RUNS="$2"; shift 2;;
    --err-mode) ERR_MODE="$2"; shift 2;;

    -h|--help) usage; exit 0;;
    *) echo "Unknown arg: $1" >&2; usage; exit 2;;
  esac
done

# -------------- helpers --------------
need_cmd(){ command -v "$1" >/dev/null 2>&1 || { echo "Missing: $1" >&2; exit 1; }; }
need_cmd iw; need_cmd ip; need_cmd ping; need_cmd iperf3; need_cmd date; need_cmd git; need_cmd awk; need_cmd sed; need_cmd id; need_cmd grep; need_cmd sort; need_cmd find

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"

# Thesis-aligned folder ordering: <ap>/<point>/<band>/<run_id>
OUT_ROOT="$PROJ_ROOT/data/raw/$SCENARIO/$AP_NAME/$POINT/$BAND"

ts_utc(){ date -u +"%Y%m%dT%H%M%SZ"; }
git_rev(){ git -C "$PROJ_ROOT" rev-parse --short HEAD 2>/dev/null || echo "unknown"; }

fail_or_warn(){
  local msg="$1"
  if [[ "${ERR_MODE^^}" == "FAIL" ]]; then
    echo "ERROR: $msg" >&2
    exit 2
  else
    echo "WARN : $msg" >&2
  fi
}

require_nonempty(){
  local name="$1"; local val="${2:-}"
  [[ -n "$val" ]] || { echo "ERROR: Missing required --$name" >&2; exit 2; }
}

# Parse key fields from iw link output
iw_link_field(){
  local f="$1" key="$2"
  awk -v k="$key" '
    $0 ~ k":" {sub("^[^:]+: *",""); print; exit}
  ' "$f" 2>/dev/null || true
}

json_valid(){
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
  grep -q '"end"' "$f" 2>/dev/null
}

iperf_err_class(){
  local f="$1"
  [[ ! -s "$f" ]] && { echo "none"; return; }
  if grep -qiE "Bad file descriptor|unable to receive cookie|pthread_mutex_|iperf_json_finish|pthread_mutex_lock|pthread_mutex_unlock" "$f"; then
    echo "teardown"
  else
    echo "fatal"
  fi
}

ping_summary_present(){
  local f="$1"
  grep -q "packets transmitted" "$f" 2>/dev/null && grep -q "packet loss" "$f" 2>/dev/null
}
ping_rtt_present(){
  local f="$1"
  grep -q "rtt min/avg/max/mdev" "$f" 2>/dev/null || grep -q "round-trip" "$f" 2>/dev/null
}

# QC / validity writer: produces run_valid=0|1 + machine-readable flags
qc_write_flags(){
  local run_dir="$1"
  local valid="1"

  # Mandatory artifacts for a valid run (thesis-grade)
  local required=(
    "00_meta.txt"
    "01_versions.txt"
    "02_iw_reg_get.txt"
    "03_link_before.txt"
    "04_station_before.txt"
    "05_ping_baseline_to_server.txt"
    "06_iperf3_tcp_DL.json"
    "07_iperf3_tcp_UL.json"
    "08_iperf3_under_load_${LOAD_MODE}.json"
    "09_ping_under_load_to_AP.txt"
    "11_link_after.txt"
    "12_station_after.txt"
  )

  for f in "${required[@]}"; do
    if [[ -s "$run_dir/$f" ]]; then
      echo "$f=OK"
    else
      echo "$f=EMPTY_OR_MISSING"
      valid="0"
    fi
  done

  # JSON sanity
  for j in "06_iperf3_tcp_DL.json" "07_iperf3_tcp_UL.json" "08_iperf3_under_load_${LOAD_MODE}.json"; do
    if [[ -s "$run_dir/$j" ]]; then
      if json_valid "$run_dir/$j"; then
        echo "$j=JSON_VALID"
      else
        echo "$j=JSON_SUSPECT"
        valid="0"
      fi
    fi
  done

  # Ping completeness
  if ping_summary_present "$run_dir/05_ping_baseline_to_server.txt"; then
    echo "05_ping_baseline_summary=OK"
  else
    echo "05_ping_baseline_summary=MISSING"
    valid="0"
  fi
  if ping_rtt_present "$run_dir/05_ping_baseline_to_server.txt"; then
    echo "05_ping_baseline_rtt=OK"
  else
    echo "05_ping_baseline_rtt=MISSING"
    valid="0"
  fi

  if ping_summary_present "$run_dir/09_ping_under_load_to_AP.txt"; then
    echo "09_ping_under_load_to_AP_summary=OK"
  else
    echo "09_ping_under_load_to_AP_summary=MISSING"
    valid="0"
  fi
  if ping_rtt_present "$run_dir/09_ping_under_load_to_AP.txt"; then
    echo "09_ping_under_load_to_AP_rtt=OK"
  else
    echo "09_ping_under_load_to_AP_rtt=MISSING"
    valid="0"
  fi

  if [[ "$PING_LOAD_TO_SERVER" == "1" ]]; then
    if [[ -s "$run_dir/09b_ping_under_load_to_server.txt" ]]; then
      echo "09b_ping_under_load_to_server=OK"
      ping_summary_present "$run_dir/09b_ping_under_load_to_server.txt" && echo "09b_ping_under_load_to_server_summary=OK" || { echo "09b_ping_under_load_to_server_summary=MISSING"; valid="0"; }
      ping_rtt_present "$run_dir/09b_ping_under_load_to_server.txt"     && echo "09b_ping_under_load_to_server_rtt=OK"     || { echo "09b_ping_under_load_to_server_rtt=MISSING"; valid="0"; }
    else
      echo "09b_ping_under_load_to_server=EMPTY_OR_MISSING"
      valid="0"
    fi
  fi

  # SSID/BSSID lock verification (hard requirement if user provided them)
  if [[ -n "$AP_SSID" ]]; then
    grep -q "SSID: $AP_SSID" "$run_dir/03_link_before.txt" 2>/dev/null && echo "ssid_before=OK" || { echo "ssid_before=MISMATCH"; valid="0"; }
    grep -q "SSID: $AP_SSID" "$run_dir/11_link_after.txt"  2>/dev/null && echo "ssid_after=OK"  || { echo "ssid_after=MISMATCH"; valid="0"; }
  fi
  if [[ -n "$AP_BSSID" ]]; then
    local b="${AP_BSSID,,}"
    grep -qi "Connected to $b" "$run_dir/03_link_before.txt" 2>/dev/null && echo "bssid_before=OK" || { echo "bssid_before=MISMATCH"; valid="0"; }
    grep -qi "Connected to $b" "$run_dir/11_link_after.txt"  2>/dev/null && echo "bssid_after=OK"  || { echo "bssid_after=MISMATCH"; valid="0"; }
  fi

  # Frequency drift check (informative; can be promoted to invalid if you prefer)
  local freq_b freq_a
  freq_b="$(iw_link_field "$run_dir/03_link_before.txt" "freq")"
  freq_a="$(iw_link_field "$run_dir/11_link_after.txt" "freq")"
  [[ -n "$freq_b" ]] && echo "freq_before=$freq_b" || echo "freq_before=UNKNOWN"
  [[ -n "$freq_a" ]] && echo "freq_after=$freq_a"  || echo "freq_after=UNKNOWN"
  if [[ -n "$freq_b" && -n "$freq_a" && "$freq_b" != "$freq_a" ]]; then
    echo "freq_drift=YES"
    # If you want this to be a hard invalidation, uncomment:
    valid="0"
  else
    echo "freq_drift=NO"
  fi

  # iperf stderr classification
  for e in "06_iperf3_tcp_DL_err.txt" "07_iperf3_tcp_UL_err.txt" "08_iperf3_under_load_${LOAD_MODE}_err.txt"; do
    echo "${e}_class=$(iperf_err_class "$run_dir/$e")"
    [[ "$(iperf_err_class "$run_dir/$e")" == "fatal" ]] && valid="0"
  done

  echo "run_valid=$valid"
}

qc_status(){
  local flags_file="$1"
  grep -q "^run_valid=1" "$flags_file" 2>/dev/null && echo "OK" || echo "INVALID"
}

# -------------- validate config --------------
require_nonempty "ssid" "$AP_SSID"
require_nonempty "ap-ip" "$AP_IP"
require_nonempty "server-ip" "$SERVER_IP"

LOAD_MODE="${LOAD_MODE,,}"
[[ "$LOAD_MODE" == "tcp" || "$LOAD_MODE" == "udp" ]] || { echo "ERROR: --load-mode must be tcp or udp" >&2; exit 2; }
if [[ "$LOAD_MODE" == "udp" ]]; then
  require_nonempty "load-udp-rate" "$LOAD_UDP_RATE"
fi

# Clamp ping interval if not root and requested interval < 0.2s
PING_LOAD_INTERVAL_EFFECTIVE="$PING_LOAD_INTERVAL"
PING_INTERVAL_CLAMPED="0"
if [[ "$(id -u)" -ne 0 ]]; then
  if awk "BEGIN{exit !($PING_LOAD_INTERVAL < 0.2)}"; then
    PING_LOAD_INTERVAL_EFFECTIVE="0.2"
    PING_INTERVAL_CLAMPED="1"
    fail_or_warn "ping interval $PING_LOAD_INTERVAL requires privileges; clamped to $PING_LOAD_INTERVAL_EFFECTIVE"
  fi
fi

mkdir -p "$OUT_ROOT"

# -------------- sanity checks --------------
echo "== COLLECTOR =="
echo "Project : $PROJ_ROOT"
echo "Output  : $OUT_ROOT"
echo "Config  : scenario=$SCENARIO ap=$AP_NAME band=$BAND point=$POINT runs=$RUNS"
echo "SSID    : $AP_SSID  iface=$IFACE"
[[ -n "$AP_BSSID" ]] && echo "BSSID   : $AP_BSSID (locked)"
echo "AP IP   : $AP_IP"
echo "Server  : $SERVER_IP:$IPERF_PORT"
echo "Load    : mode=$LOAD_MODE ${LOAD_MODE/udp/udp_rate=$LOAD_UDP_RATE}"
echo "UDPswp  : enable=$ENABLE_UDP_SWEEP rates=$(IFS=,; echo "${UDP_RATES[*]}") dur=$UDP_SWEEP_SECONDS"
echo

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

ping -c 2 -W "$PING_ECHO_TIMEOUT" "$AP_IP" >/dev/null 2>&1 || fail_or_warn "AP ping failed (ICMP blocked?)"
ping -c 2 -W "$PING_ECHO_TIMEOUT" "$SERVER_IP" >/dev/null 2>&1 || fail_or_warn "Server ping failed (ICMP blocked?)"

# best-effort: reduce client-side variability
iw dev "$IFACE" set power_save off 2>/dev/null || true

# -------------- run loop --------------
ok_runs=0
invalid_runs=0
total="$RUNS"
w="${#total}"

for i in $(seq -w 1 "$RUNS"); do
  RUN_ID="${TAG}_r${i}_$(ts_utc)"
  RUN_DIR="$OUT_ROOT/$RUN_ID"
  mkdir -p "$RUN_DIR"

  # ---- meta ----
  {
    echo "run_id=$RUN_ID"
    echo "ts_utc=$(date -u --iso-8601=seconds)"
    echo "git_commit=$(git_rev)"
    echo "scenario=$SCENARIO"
    echo "ap=$AP_NAME"
    echo "band=$BAND"
    echo "point=$POINT"
    echo "ap_ssid=$AP_SSID"
    echo "ap_bssid_expected=$AP_BSSID"
    echo "iface=$IFACE"
    echo "ap_ip=$AP_IP"
    echo "server_ip=$SERVER_IP"
    echo "iperf_port=$IPERF_PORT"

    echo "dur_tcp=$DUR_TCP"
    echo "parallel=$PARALLEL"

    echo "ping_baseline_count=$PING_BASELINE_COUNT"
    echo "ping_load_seconds=$PING_LOAD_SECONDS"
    echo "ping_load_interval_requested=$PING_LOAD_INTERVAL"
    echo "ping_load_interval_effective=$PING_LOAD_INTERVAL_EFFECTIVE"
    echo "ping_interval_clamped=$PING_INTERVAL_CLAMPED"
    echo "ping_echo_timeout=$PING_ECHO_TIMEOUT"
    echo "ping_load_to_server=$PING_LOAD_TO_SERVER"

    echo "load_mode=$LOAD_MODE"
    echo "load_udp_rate=$LOAD_UDP_RATE"

    echo "enable_udp_sweep=$ENABLE_UDP_SWEEP"
    echo "udp_rates=$(IFS=,; echo "${UDP_RATES[*]}")"
    echo "udp_sweep_seconds=$UDP_SWEEP_SECONDS"

    uname -a
  } > "$RUN_DIR/00_meta.txt" 2>&1

  # ---- versions ----
  {
    echo "iperf3_version:"; iperf3 --version | head -n 3
    echo; echo "iw_version:"; iw --version 2>/dev/null || true
    echo; echo "kernel:"; uname -a
  } > "$RUN_DIR/01_versions.txt" 2>&1 || true

  # ---- regdomain ----
  iw reg get > "$RUN_DIR/02_iw_reg_get.txt" 2>&1 || true

  # ---- link before ----
  {
    echo "ip -4 addr show $IFACE"; ip -4 addr show "$IFACE"
    echo; echo "iw dev $IFACE info"; iw dev "$IFACE" info
    echo; echo "iw dev $IFACE link"; iw dev "$IFACE" link
  } > "$RUN_DIR/03_link_before.txt" 2>&1 || true
  iw dev "$IFACE" station dump > "$RUN_DIR/04_station_before.txt" 2>&1 || true

  # ---- baseline ping (T4) ----
  ping -D -c "$PING_BASELINE_COUNT" -W "$PING_ECHO_TIMEOUT" "$SERVER_IP" \
    > "$RUN_DIR/05_ping_baseline_to_server.txt" 2>&1 || true

  # ---- TCP DL (T2) ----
  iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -R -t "$DUR_TCP" -P "$PARALLEL" -J \
    > "$RUN_DIR/06_iperf3_tcp_DL.json" 2> "$RUN_DIR/06_iperf3_tcp_DL_err.txt" || true
  sleep 1

  # ---- TCP UL (T2) ----
  iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$DUR_TCP" -P "$PARALLEL" -J \
    > "$RUN_DIR/07_iperf3_tcp_UL.json" 2> "$RUN_DIR/07_iperf3_tcp_UL_err.txt" || true
  sleep 1

  # ---- under-load phase (T5) ----
  if [[ "$LOAD_MODE" == "tcp" ]]; then
    (
      iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$PING_LOAD_SECONDS" -P "$PARALLEL" -J \
        > "$RUN_DIR/08_iperf3_under_load_tcp.json" 2> "$RUN_DIR/08_iperf3_under_load_tcp_err.txt" || true
    ) &
  else
    (
      iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$LOAD_UDP_RATE" -t "$PING_LOAD_SECONDS" -J \
        > "$RUN_DIR/08_iperf3_under_load_udp.json" 2> "$RUN_DIR/08_iperf3_under_load_udp_err.txt" || true
    ) &
  fi
  BG_LOAD=$!

  # ping to AP during load (T5)
  ping -D -i "$PING_LOAD_INTERVAL_EFFECTIVE" -w "$PING_LOAD_SECONDS" -W "$PING_ECHO_TIMEOUT" "$AP_IP" \
    > "$RUN_DIR/09_ping_under_load_to_AP.txt" 2>&1 || true

  # optional ping to server during load (E2E)
  if [[ "$PING_LOAD_TO_SERVER" == "1" ]]; then
    ping -D -i "$PING_LOAD_INTERVAL_EFFECTIVE" -w "$PING_LOAD_SECONDS" -W "$PING_ECHO_TIMEOUT" "$SERVER_IP" \
      > "$RUN_DIR/09b_ping_under_load_to_server.txt" 2>&1 || true
  fi

  wait "$BG_LOAD" || true
  sleep 1

  # ---- UDP sweep (T3 optional) ----
  if [[ "$ENABLE_UDP_SWEEP" == "1" ]]; then
    {
      echo "udp_sweep_seconds=$UDP_SWEEP_SECONDS"
      echo "udp_rates=$(IFS=,; echo "${UDP_RATES[*]}")"
    } > "$RUN_DIR/10_udp_sweep_manifest.txt" 2>&1

    for rate in "${UDP_RATES[@]}"; do
      label="${rate//[^0-9A-Za-z]/_}"
      iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$rate" -t "$UDP_SWEEP_SECONDS" -J \
        > "$RUN_DIR/10_udp_${label}.json" 2> "$RUN_DIR/10_udp_${label}_err.txt" || true
      sleep 1
    done
  fi

  # ---- link after ----
  {
    echo "iw dev $IFACE info"; iw dev "$IFACE" info
    echo; echo "iw dev $IFACE link"; iw dev "$IFACE" link
  } > "$RUN_DIR/11_link_after.txt" 2>&1 || true
  iw dev "$IFACE" station dump > "$RUN_DIR/12_station_after.txt" 2>&1 || true

  # ---- QC flags (includes run_valid=0|1) ----
  qc_write_flags "$RUN_DIR" > "$RUN_DIR/13_validity_flags.txt" 2>&1 || true
  status="$(qc_status "$RUN_DIR/13_validity_flags.txt")"

  if [[ "$status" == "OK" ]]; then
    ok_runs=$((ok_runs+1))
  else
    invalid_runs=$((invalid_runs+1))
  fi

  printf "[%*s/%s] %s  ->  %s\n" "$w" "$i" "$RUNS" "$RUN_ID" "$status"
  sleep "$SLEEP_BETWEEN_RUNS"
done

echo
echo "== DONE =="
echo "Output      : $OUT_ROOT"
echo "OK runs     : $ok_runs"
echo "INVALID runs: $invalid_runs"
