#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# collector_single_ap.sh  (thesis-grade raw collector) — FINAL
# ============================================================
# Collect raw artifacts for ONE AP + ONE client + ONE (band, point)
#
# Key upgrades in this FINAL version:
#   - Reads fixed testbed constants from env file (default: ../env/testbed_autb.env)
#   - Auto-selects SSID/BSSID by BAND (2p4g/5g/6g) if not provided via CLI
#   - Under-load pings (to AP and optional to server) run concurrently (true simultaneity)
#   - iperf3 guarded with timeout and RC files (repro + debugging)
#   - Thesis-aligned output root under result/
#
# Output directory (thesis-aligned):
#   <proj>/data/raw/<scenario>/<ap>/<band>/<point>/<RUN_ID>/
#
# Artifacts (stable naming):
#   00_meta.txt
#   01_versions.txt
#   02_iw_reg_get.txt
#   02b_iw_survey_dump.txt             (optional)
#   03_link_before.txt
#   04_station_before.txt
#   04b_route_before.txt
#   05_ping_baseline_to_server.txt
#   06_iperf3_tcp_DL.json + 06_iperf3_tcp_DL_err.txt + 06_iperf3_tcp_DL_rc.txt
#   07_iperf3_tcp_UL.json + 07_iperf3_tcp_UL_err.txt + 07_iperf3_tcp_UL_rc.txt
#   08_iperf3_under_load_<MODE>.json + 08_iperf3_under_load_<MODE>_err.txt + 08_iperf3_under_load_<MODE>_rc.txt
#   09_ping_under_load_to_AP.txt
#   09b_ping_under_load_to_server.txt  (optional)
#   10_udp_sweep_manifest.txt          (optional)
#   10_udp_<label>.json + 10_udp_<label>_err.txt + 10_udp_<label>_rc.txt (optional)
#   11_link_after.txt
#   12_station_after.txt
#   13_validity_flags.txt              (run_valid=0|1 + warn flags)
# ============================================================

export LC_ALL=C

# ---------------- defaults ----------------
SCENARIO="single-ap"
AP_NAME="U7-Pro"
BAND="5g"             # 2p4g|5g|6g
POINT="near"          # near|mid|far|grid_id

# Prefer env-driven config; CLI can override
ENV_FILE=""           # optional; default resolved later

AP_SSID=""            # can be auto-chosen from env via BAND
AP_BSSID=""           # optional lock; can be auto-chosen from env via BAND
IFACE=""              # if empty -> from env WIFI_IFACE (else fallback)

AP_IP=""              # AP management IP (for T5 ping)  (env: AP_MGMT_IP)
SERVER_IP=""          # wired server IP (env: SERVER_IP)
IPERF_PORT=""         # env: IPERF_PORT (default 5201)

TAG="RUN"
RUNS=10

DUR_TCP=60
PARALLEL=4

PING_BASELINE_COUNT=100

PING_LOAD_SECONDS=60
PING_LOAD_INTERVAL="0.05"
PING_LOAD_TO_SERVER="0"
PING_ECHO_TIMEOUT="1"          # ping -W <sec>

LOAD_MODE="tcp"                # tcp|udp
LOAD_UDP_RATE="0"              # e.g. "300M" if LOAD_MODE=udp

ENABLE_UDP_SWEEP="0"
UDP_RATES=("50M" "100M" "200M" "300M" "400M")
UDP_SWEEP_SECONDS=30

SLEEP_BETWEEN_RUNS=15

ERR_MODE="WARN"                # WARN|FAIL

# QC policy knobs
INVALIDATE_ON_SSID_MISMATCH="1"
INVALIDATE_ON_BSSID_MISMATCH="1"
INVALIDATE_ON_FREQ_DRIFT="0"
MIN_PING_SAMPLES="5"

CAPTURE_SURVEY_DUMP="1"
# -----------------------------------------

usage() {
  cat <<EOF
Usage:
  $0 [options]

Testbed env:
  --env-file <path>            Default: <proj>/env/testbed_autb.env

Scenario:
  --scenario <name> --ap <ap_name> --band <2p4g|5g|6g> --point <near|mid|far|grid_id>
  --tag <TAG> --runs <N>

Overrides (optional; otherwise read from env):
  --ssid <SSID> --bssid <BSSID> --iface <wlan_iface>
  --ap-ip <AP_mgmt_ip> --server-ip <server_ip> --iperf-port <port>

TCP:
  --dur-tcp <sec> --parallel <P>

Pings:
  --ping-base-count <N>
  --ping-load-seconds <sec> --ping-load-interval <sec>
  --ping-echo-timeout <sec>
  --ping-load-to-server <0|1>

Under-load traffic:
  --load-mode <tcp|udp>
  --load-udp-rate <e.g. 300M>

UDP Sweep:
  --enable-udp-sweep <0|1>
  --udp-sweep-seconds <sec>
  --udp-rates "50M,100M,200M"

QC policy:
  --invalidate-on-freq-drift <0|1>
  --min-ping-samples <N>
  --err-mode <WARN|FAIL>

Other:
  --sleep <sec>
  --capture-survey-dump <0|1>

Example (env-driven, only variables via CLI):
  ./collector_single_ap.sh --band 2p4g --point near --tag AUTB --runs 10

EOF
}

# -------------- parse args --------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env-file) ENV_FILE="$2"; shift 2;;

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

    --invalidate-on-freq-drift) INVALIDATE_ON_FREQ_DRIFT="$2"; shift 2;;
    --min-ping-samples) MIN_PING_SAMPLES="$2"; shift 2;;
    --capture-survey-dump) CAPTURE_SURVEY_DUMP="$2"; shift 2;;

    -h|--help) usage; exit 0;;
    *) echo "Unknown arg: $1" >&2; usage; exit 2;;
  esac
done

# -------------- helpers --------------
need_cmd(){ command -v "$1" >/dev/null 2>&1 || { echo "Missing: $1" >&2; exit 1; }; }
need_cmd iw; need_cmd ip; need_cmd ping; need_cmd iperf3; need_cmd date; need_cmd awk; need_cmd sed; need_cmd id; need_cmd grep; need_cmd sort
command -v timeout >/dev/null 2>&1 || { echo "Missing: timeout" >&2; exit 1; }

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"

ts_utc(){ date -u +"%Y%m%dT%H%M%SZ"; }
iso_utc(){ date -u --iso-8601=seconds; }

git_rev(){
  if command -v git >/dev/null 2>&1; then
    git -C "$PROJ_ROOT" rev-parse --short HEAD 2>/dev/null || echo "unknown"
  else
    echo "unknown"
  fi
}

die(){ echo "ERROR: $*" >&2; exit 2; }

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
  [[ -n "$val" ]] || die "Missing required --$name"
}

# Source env file (KEY=VALUE lines), ignore comments/blank lines.
load_env(){
  local f="$1"
  [[ -f "$f" ]] || die "env file not found: $f"
  # shellcheck disable=SC1090
  set -a
  source "$f"
  set +a
}

# Normalize MAC to lowercase
mac_lc(){ echo "${1,,}"; }

# Extract BSSID/SSID from iw link output (stdin)
extract_ssid_from_iw_link(){
  awk -F': ' '/SSID:/{print $2; exit}'
}
extract_bssid_from_iw_link(){
  awk '/Connected to/{print $3; exit}'
}

# Parse key fields from "iw dev ... link" output file
iw_link_field_file(){
  local f="$1" key="$2"
  awk -v k="$key" '
    $0 ~ ("^"k":") {sub("^[^:]+: *",""); print; exit}
    $0 ~ (" "k":") {sub(".*"k": *",""); print; exit}
  ' "$f" 2>/dev/null || true
}

iw_link_freq(){
  local f="$1"
  local v
  v="$(iw_link_field_file "$f" "freq")"
  [[ -n "$v" ]] && { echo "$v"; return; }
  awk '/freq/ {for(i=1;i<=NF;i++) if($i ~ /^[0-9]+$/){print $i; exit}}' "$f" 2>/dev/null || true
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

ping_time_samples(){
  local f="$1"
  grep -Eci 'time[=<][[:space:]]*[0-9.]+' "$f" 2>/dev/null || echo "0"
}

ping_summary_present(){
  local f="$1"
  grep -q "packets transmitted" "$f" 2>/dev/null && grep -q "packet loss" "$f" 2>/dev/null
}
ping_rtt_present(){
  local f="$1"
  grep -q "rtt min/avg/max/mdev" "$f" 2>/dev/null || grep -q "round-trip" "$f" 2>/dev/null
}

run_iperf(){
  # run_iperf <name_prefix> <timeout_sec> <iperf_args...>
  local name="$1"; shift
  local tmo="$1"; shift

  local out_json="$RUN_DIR/${name}.json"
  local out_err="$RUN_DIR/${name}_err.txt"
  local out_rc="$RUN_DIR/${name}_rc.txt"

  set +e
  timeout "$tmo" iperf3 "$@" -J >"$out_json" 2>"$out_err"
  local rc=$?
  set -e
  echo "$rc" >"$out_rc"
  return 0
}

# QC / validity writer
qc_write_flags(){
  local run_dir="$1"
  local valid="1"

  local required_core=(
    "00_meta.txt"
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

  local optional_info=(
    "01_versions.txt"
    "02_iw_reg_get.txt"
    "02b_iw_survey_dump.txt"
    "04b_route_before.txt"
  )

  for f in "${required_core[@]}"; do
    if [[ -s "$run_dir/$f" ]]; then
      echo "$f=OK"
    else
      echo "$f=EMPTY_OR_MISSING"
      valid="0"
    fi
  done

  for f in "${optional_info[@]}"; do
    [[ -s "$run_dir/$f" ]] && echo "$f=OK" || echo "$f=WARN_MISSING"
  done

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

  local n_base n_ap
  n_base="$(ping_time_samples "$run_dir/05_ping_baseline_to_server.txt")"
  n_ap="$(ping_time_samples "$run_dir/09_ping_under_load_to_AP.txt")"

  ping_summary_present "$run_dir/05_ping_baseline_to_server.txt" && echo "05_ping_baseline_summary=OK" || { echo "05_ping_baseline_summary=MISSING"; valid="0"; }
  ping_rtt_present     "$run_dir/05_ping_baseline_to_server.txt" && echo "05_ping_baseline_rtt=OK"     || { echo "05_ping_baseline_rtt=MISSING"; valid="0"; }
  echo "05_ping_baseline_samples=$n_base"
  [[ "$n_base" -ge "$MIN_PING_SAMPLES" ]] && echo "05_ping_baseline_samples_ok=YES" || { echo "05_ping_baseline_samples_ok=NO"; valid="0"; }

  ping_summary_present "$run_dir/09_ping_under_load_to_AP.txt" && echo "09_ping_under_load_to_AP_summary=OK" || { echo "09_ping_under_load_to_AP_summary=MISSING"; valid="0"; }
  ping_rtt_present     "$run_dir/09_ping_under_load_to_AP.txt" && echo "09_ping_under_load_to_AP_rtt=OK"     || { echo "09_ping_under_load_to_AP_rtt=MISSING"; valid="0"; }
  echo "09_ping_under_load_to_AP_samples=$n_ap"
  [[ "$n_ap" -ge "$MIN_PING_SAMPLES" ]] && echo "09_ping_under_load_to_AP_samples_ok=YES" || { echo "09_ping_under_load_to_AP_samples_ok=NO"; valid="0"; }

  if [[ "$PING_LOAD_TO_SERVER" == "1" ]]; then
    if [[ -s "$run_dir/09b_ping_under_load_to_server.txt" ]]; then
      echo "09b_ping_under_load_to_server=OK"
      ping_summary_present "$run_dir/09b_ping_under_load_to_server.txt" && echo "09b_ping_under_load_to_server_summary=OK" || { echo "09b_ping_under_load_to_server_summary=MISSING"; valid="0"; }
      ping_rtt_present     "$run_dir/09b_ping_under_load_to_server.txt" && echo "09b_ping_under_load_to_server_rtt=OK"     || { echo "09b_ping_under_load_to_server_rtt=MISSING"; valid="0"; }
      echo "09b_ping_under_load_to_server_samples=$(ping_time_samples "$run_dir/09b_ping_under_load_to_server.txt")"
    else
      echo "09b_ping_under_load_to_server=EMPTY_OR_MISSING"
      valid="0"
    fi
  fi

  # SSID check
  if [[ -n "$AP_SSID" ]]; then
    if grep -q "SSID: $AP_SSID" "$run_dir/03_link_before.txt" 2>/dev/null; then
      echo "ssid_before=OK"
    else
      echo "ssid_before=MISMATCH"
      [[ "$INVALIDATE_ON_SSID_MISMATCH" == "1" ]] && valid="0"
    fi
    if grep -q "SSID: $AP_SSID" "$run_dir/11_link_after.txt" 2>/dev/null; then
      echo "ssid_after=OK"
    else
      echo "ssid_after=MISMATCH"
      [[ "$INVALIDATE_ON_SSID_MISMATCH" == "1" ]] && valid="0"
    fi
  fi

  # BSSID check (exact compare, normalized)
  if [[ -n "$AP_BSSID" ]]; then
    local exp cur_b cur_a
    exp="$(mac_lc "$AP_BSSID")"
    cur_b="$(grep -i "Connected to" "$run_dir/03_link_before.txt" 2>/dev/null | awk '{print $3; exit}' || true)"
    cur_a="$(grep -i "Connected to" "$run_dir/11_link_after.txt"  2>/dev/null | awk '{print $3; exit}' || true)"
    cur_b="$(mac_lc "${cur_b:-}")"
    cur_a="$(mac_lc "${cur_a:-}")"

    if [[ -n "$cur_b" && "$cur_b" == "$exp" ]]; then
      echo "bssid_before=OK"
    else
      echo "bssid_before=MISMATCH expected=$exp got=${cur_b:-none}"
      [[ "$INVALIDATE_ON_BSSID_MISMATCH" == "1" ]] && valid="0"
    fi

    if [[ -n "$cur_a" && "$cur_a" == "$exp" ]]; then
      echo "bssid_after=OK"
    else
      echo "bssid_after=MISMATCH expected=$exp got=${cur_a:-none}"
      [[ "$INVALIDATE_ON_BSSID_MISMATCH" == "1" ]] && valid="0"
    fi
  fi

  # Frequency drift (roam/channel switch)
  local freq_b freq_a
  freq_b="$(iw_link_freq "$run_dir/03_link_before.txt")"
  freq_a="$(iw_link_freq "$run_dir/11_link_after.txt")"
  [[ -n "$freq_b" ]] && echo "freq_before=$freq_b" || echo "freq_before=UNKNOWN"
  [[ -n "$freq_a" ]] && echo "freq_after=$freq_a"  || echo "freq_after=UNKNOWN"

  if [[ -n "$freq_b" && -n "$freq_a" && "$freq_b" != "$freq_a" ]]; then
    echo "freq_drift=YES"
    [[ "$INVALIDATE_ON_FREQ_DRIFT" == "1" ]] && valid="0"
  else
    echo "freq_drift=NO"
  fi

  for e in "06_iperf3_tcp_DL_err.txt" "07_iperf3_tcp_UL_err.txt" "08_iperf3_under_load_${LOAD_MODE}_err.txt"; do
    local cls
    cls="$(iperf_err_class "$run_dir/$e")"
    echo "${e}_class=$cls"
    [[ "$cls" == "fatal" ]] && valid="0"
  done

  echo "run_valid=$valid"
}

qc_status(){
  local flags_file="$1"
  grep -q "^run_valid=1" "$flags_file" 2>/dev/null && echo "OK" || echo "INVALID"
}

# ---------------- resolve env file + load ----------------
if [[ -z "$ENV_FILE" ]]; then
  # scripts/collector_single_ap.sh  -> project root is scripts/..
  # env/testbed_autb.env is at <proj>/env/testbed_autb.env
  ENV_FILE="$PROJ_ROOT/env/testbed_autb.env"
fi

if [[ -f "$ENV_FILE" ]]; then
  load_env "$ENV_FILE"
else
  fail_or_warn "env file not found ($ENV_FILE); continuing with CLI/defaults only"
fi

# ---------------- merge env -> runtime (only if CLI empty) ----------------
# Expected env keys (recommended):
#   WIFI_IFACE, AP_MGMT_IP, SERVER_IP, IPERF_PORT
#   SSID_2P4G, BSSID_2P4G
#   SSID_5G,   BSSID_5G
#   SSID_6G,   BSSID_6G
#   (optional) DEFAULT_PARALLEL, DEFAULT_DUR_TCP, DEFAULT_RUNS ...

[[ -z "$IFACE"      && -n "${WIFI_IFACE:-}" ]] && IFACE="$WIFI_IFACE"
[[ -z "$AP_IP"      && -n "${AP_MGMT_IP:-}" ]] && AP_IP="$AP_MGMT_IP"
[[ -z "$SERVER_IP"  && -n "${SERVER_IP:-}"  ]] && SERVER_IP="$SERVER_IP"
[[ -z "$IPERF_PORT" && -n "${IPERF_PORT:-}" ]] && IPERF_PORT="$IPERF_PORT"
[[ -z "$IPERF_PORT" ]] && IPERF_PORT="5201"

# Auto pick SSID/BSSID by band if not provided in CLI
BAND="${BAND,,}"
case "$BAND" in
  2p4g|2.4g|24g) BAND="2p4g";;
  5g) ;;
  6g) ;;
  *) die "--band must be 2p4g|5g|6g";;
esac

if [[ -z "$AP_SSID" ]]; then
  case "$BAND" in
    2p4g) AP_SSID="${SSID_2P4G:-}";;
    5g)   AP_SSID="${SSID_5G:-}";;
    6g)   AP_SSID="${SSID_6G:-}";;
  esac
fi
if [[ -z "$AP_BSSID" ]]; then
  case "$BAND" in
    2p4g) AP_BSSID="${BSSID_2P4G:-}";;
    5g)   AP_BSSID="${BSSID_5G:-}";;
    6g)   AP_BSSID="${BSSID_6G:-}";;
  esac
fi

# ---------------- validate config ----------------
require_nonempty "iface" "$IFACE"
require_nonempty "ap-ip" "$AP_IP"
require_nonempty "server-ip" "$SERVER_IP"
require_nonempty "ssid" "$AP_SSID"

LOAD_MODE="${LOAD_MODE,,}"
[[ "$LOAD_MODE" == "tcp" || "$LOAD_MODE" == "udp" ]] || die "--load-mode must be tcp or udp"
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

# Thesis-aligned output root
OUT_ROOT="$PROJ_ROOT/data/raw/$SCENARIO/$AP_NAME/$BAND/$POINT"
mkdir -p "$OUT_ROOT"

# ---------------- sanity checks (association) ----------------
echo "== COLLECTOR (FINAL) =="
echo "Project : $PROJ_ROOT"
echo "Env     : $ENV_FILE"
echo "Output  : $OUT_ROOT"
echo "Config  : scenario=$SCENARIO ap=$AP_NAME band=$BAND point=$POINT runs=$RUNS"
echo "SSID    : $AP_SSID  iface=$IFACE"
[[ -n "$AP_BSSID" ]] && echo "BSSID   : $AP_BSSID (locked via env/cli)"
echo "AP IP   : $AP_IP"
echo "Server  : $SERVER_IP:$IPERF_PORT"
echo "Load    : mode=$LOAD_MODE"
echo "UDPswp  : enable=$ENABLE_UDP_SWEEP rates=$(IFS=,; echo "${UDP_RATES[*]}") dur=$UDP_SWEEP_SECONDS"
echo "QC      : invalidate_on_freq_drift=$INVALIDATE_ON_FREQ_DRIFT min_ping_samples=$MIN_PING_SAMPLES"
echo

CUR_INFO="$(iw dev "$IFACE" link 2>/dev/null || true)"
CUR_SSID="$(extract_ssid_from_iw_link <<<"$CUR_INFO" || true)"
CUR_BSSID="$(extract_bssid_from_iw_link <<<"$CUR_INFO" || true)"

if [[ "${CUR_SSID:-}" != "$AP_SSID" ]]; then
  die "Not connected to SSID=$AP_SSID (current: ${CUR_SSID:-none})"
fi
if [[ -n "$AP_BSSID" && "$(mac_lc "${CUR_BSSID:-}")" != "$(mac_lc "$AP_BSSID")" ]]; then
  die "Connected BSSID mismatch (current: ${CUR_BSSID:-none}, expected: $AP_BSSID)"
fi

# Reachability (non-fatal by default)
ping -c 2 -W "$PING_ECHO_TIMEOUT" "$AP_IP" >/dev/null 2>&1 || fail_or_warn "AP ping failed (ICMP blocked?)"
ping -c 2 -W "$PING_ECHO_TIMEOUT" "$SERVER_IP" >/dev/null 2>&1 || fail_or_warn "Server ping failed (ICMP blocked?)"

# Best-effort: reduce client-side variability
iw dev "$IFACE" set power_save off 2>/dev/null || true

# ---------------- run loop ----------------
ok_runs=0
invalid_runs=0
total="$RUNS"
w="${#total}"

# iperf timeouts (guard rails)
TMO_TCP=$((DUR_TCP + 15))
TMO_LOAD=$((PING_LOAD_SECONDS + 15))
TMO_UDP=$((UDP_SWEEP_SECONDS + 15))

for i in $(seq -w 1 "$RUNS"); do
  RUN_ID="${TAG}_r${i}_$(ts_utc)"
  RUN_DIR="$OUT_ROOT/$RUN_ID"
  mkdir -p "$RUN_DIR"

  # ---- meta ----
  {
    echo "run_id=$RUN_ID"
    echo "ts_utc=$(iso_utc)"
    echo "git_commit=$(git_rev)"
    echo "env_file=$ENV_FILE"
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
    echo "user_is_root=$([[ "$(id -u)" -eq 0 ]] && echo 1 || echo 0)"

    echo "load_mode=$LOAD_MODE"
    echo "load_udp_rate=$LOAD_UDP_RATE"

    echo "enable_udp_sweep=$ENABLE_UDP_SWEEP"
    echo "udp_rates=$(IFS=,; echo "${UDP_RATES[*]}")"
    echo "udp_sweep_seconds=$UDP_SWEEP_SECONDS"

    echo "invalidate_on_freq_drift=$INVALIDATE_ON_FREQ_DRIFT"
    echo "min_ping_samples=$MIN_PING_SAMPLES"
    uname -a
  } > "$RUN_DIR/00_meta.txt" 2>&1

  # ---- versions (informational) ----
  {
    echo "iperf3_version:"; iperf3 --version | head -n 3
    echo; echo "iw_version:"; iw --version 2>/dev/null || true
    echo; echo "kernel:"; uname -a
    if command -v nmcli >/dev/null 2>&1; then
      echo; echo "nmcli_version:"; nmcli --version || true
    fi
  } > "$RUN_DIR/01_versions.txt" 2>&1 || true

  # ---- regdomain (informational) ----
  iw reg get > "$RUN_DIR/02_iw_reg_get.txt" 2>&1 || true

  # ---- survey dump (informational) ----
  if [[ "$CAPTURE_SURVEY_DUMP" == "1" ]]; then
    iw dev "$IFACE" survey dump > "$RUN_DIR/02b_iw_survey_dump.txt" 2>&1 || true
  fi

  # ---- link before ----
  {
    echo "ip -4 addr show $IFACE"; ip -4 addr show "$IFACE"
    echo; echo "iw dev $IFACE info"; iw dev "$IFACE" info
    echo; echo "iw dev $IFACE link"; iw dev "$IFACE" link
  } > "$RUN_DIR/03_link_before.txt" 2>&1 || true
  iw dev "$IFACE" station dump > "$RUN_DIR/04_station_before.txt" 2>&1 || true

  # ---- route snapshot (informational) ----
  {
    echo "ip route:"; ip route || true
    echo; echo "ip neigh:"; ip neigh || true
  } > "$RUN_DIR/04b_route_before.txt" 2>&1 || true

  # ---- baseline ping (T4) ----
  ping -D -c "$PING_BASELINE_COUNT" -W "$PING_ECHO_TIMEOUT" "$SERVER_IP" \
    > "$RUN_DIR/05_ping_baseline_to_server.txt" 2>&1 || true

  # ---- TCP DL (T2) ----
  run_iperf "06_iperf3_tcp_DL" "$TMO_TCP" -c "$SERVER_IP" -p "$IPERF_PORT" -R -t "$DUR_TCP" -P "$PARALLEL"
  sleep 1

  # ---- TCP UL (T2) ----
  run_iperf "07_iperf3_tcp_UL" "$TMO_TCP" -c "$SERVER_IP" -p "$IPERF_PORT" -t "$DUR_TCP" -P "$PARALLEL"
  sleep 1

  # ---- under-load phase (T5) ----
  if [[ "$LOAD_MODE" == "tcp" ]]; then
    ( run_iperf "08_iperf3_under_load_tcp" "$TMO_LOAD" -c "$SERVER_IP" -p "$IPERF_PORT" -t "$PING_LOAD_SECONDS" -P "$PARALLEL" ) &
  else
    ( run_iperf "08_iperf3_under_load_udp" "$TMO_LOAD" -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$LOAD_UDP_RATE" -t "$PING_LOAD_SECONDS" ) &
  fi
  BG_LOAD=$!

  # Under-load pings must be concurrent (AP + optional server)
  PIDS=()

  if [[ "$PING_LOAD_SECONDS" -gt 0 ]]; then
    (
      ping -D -i "$PING_LOAD_INTERVAL_EFFECTIVE" -w "$PING_LOAD_SECONDS" -W "$PING_ECHO_TIMEOUT" "$AP_IP" \
        > "$RUN_DIR/09_ping_under_load_to_AP.txt" 2>&1 || true
    ) &
    PIDS+=("$!")

    if [[ "$PING_LOAD_TO_SERVER" == "1" ]]; then
      (
        ping -D -i "$PING_LOAD_INTERVAL_EFFECTIVE" -w "$PING_LOAD_SECONDS" -W "$PING_ECHO_TIMEOUT" "$SERVER_IP" \
          > "$RUN_DIR/09b_ping_under_load_to_server.txt" 2>&1 || true
      ) &
      PIDS+=("$!")
    fi
  fi

  # wait for pings and load
  for p in "${PIDS[@]:-}"; do
    wait "$p" 2>/dev/null || true
  done
  wait "$BG_LOAD" 2>/dev/null || true
  sleep 1

  # ---- UDP sweep (optional) ----
  if [[ "$ENABLE_UDP_SWEEP" == "1" ]]; then
    {
      echo "udp_sweep_seconds=$UDP_SWEEP_SECONDS"
      echo "udp_rates=$(IFS=,; echo "${UDP_RATES[*]}")"
    } > "$RUN_DIR/10_udp_sweep_manifest.txt" 2>&1

    for rate in "${UDP_RATES[@]}"; do
      label="${rate//[^0-9A-Za-z]/_}"
      # UDP sweep uses offered rate; keep it simple (no PARALLEL)
      (
        set +e
        timeout "$TMO_UDP" iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$rate" -t "$UDP_SWEEP_SECONDS" -J \
          > "$RUN_DIR/10_udp_${label}.json" 2> "$RUN_DIR/10_udp_${label}_err.txt"
        rc=$?
        set -e
        echo "$rc" > "$RUN_DIR/10_udp_${label}_rc.txt"
      ) || true
      sleep 1
    done
  fi

  # ---- link after ----
  {
    echo "iw dev $IFACE info"; iw dev "$IFACE" info
    echo; echo "iw dev $IFACE link"; iw dev "$IFACE" link
  } > "$RUN_DIR/11_link_after.txt" 2>&1 || true
  iw dev "$IFACE" station dump > "$RUN_DIR/12_station_after.txt" 2>&1 || true

  # ---- QC flags ----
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
