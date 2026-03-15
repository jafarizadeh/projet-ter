#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# stability_dual_ap.sh — T8 Stability (Dual-AP) — raw acquisition (Chapter 9)
#
# Purpose
#   Long-duration stability campaign for the AUT-B Dual-AP testbed (2× Cisco C9115AXI-E).
#   The script measures time-resolved throughput and latency while the STA remains
#   associated to a fixed SSID (optionally locked to a BSSID), to quantify:
#     - Throughput stability over hours (chunked iperf3)
#     - Latency/jitter under sustained load (ping under-load)
#     - Connectivity/association continuity and roam events (BSSID changes)
#
# Measurement model
#   A run is split into consecutive CHUNKS. For each chunk:
#     - Generate traffic to the iperf3 server (MODE=tcp or MODE=udp)
#     - Optionally send ICMP echo requests concurrently (under-load) to:
#         * AP management IP (AP_IP)  and/or  server IP (SERVER_IP)
#     - Optionally capture PHY/MAC snapshots (iw link + station dump)
#   In parallel, a background ping time-series to SERVER_IP is recorded for the whole run.
#
# Traffic direction
#   - TCP mode: uplink from STA (client) -> SERVER_IP (iperf3 server)
#   - UDP mode: uplink from STA (client) -> SERVER_IP (rate = UDP_RATE)
#
# Inputs / parameters (precedence)
#   - Required: --env-file <name|path>  (resolved under $ENV_DIR if no '/')
#   - Resolution / precedence: CLI flags > values in env-file > script defaults
#
# Key CLI inputs
#   Labels / test matrix:
#     --campaign <id>   --band <2p4g|5g>   --position <ap1_near|overlap|ap2_near>
#     --preset <C0|C1|C2>   --profile <R0|R1|R2>
#   Wi-Fi / endpoints:
#     --ssid <SSID>   --bssid-lock <BSSID>   --iface <iface>
#     --ap-ip <ip>    --server-ip <ip>       --iperf-port <port>
#   Duration / chunking:
#     --total-seconds <sec>   --chunk-seconds <sec>   --gap-seconds <sec>
#   Traffic mode:
#     --mode <tcp|udp>   --parallel <N> (tcp)   --udp-rate <rate> (udp)
#   Under-load pings:
#     --ping-to-ap <0|1>   --ping-load-to-server <0|1>
#     --ping-load-interval <sec>   --ping-bg-interval <sec>   --ping-echo-timeout <sec>
#   Collection controls:
#     --snapshot-every-chunks <N>   --check-ssid-every-chunks <N>
#     --err-mode <WARN|FAIL>        --dry-run <0|1>
#
# Outputs (artifact layout)
#   Base directory:
#     $PROJ_ROOT/data/raw/dual-ap/stability/<campaign>/<band>/<position>/<RUN_ID>/
#   Key artifacts:
#     00_meta.txt                 (all resolved parameters + provenance)
#     01_versions.txt             (tool versions)
#     03_link_start.txt           (initial iw link snapshot)
#     04_station_start.txt        (initial station dump)
#     timeseries/
#       rtt_server_ping.txt       (background ping to SERVER_IP for whole run)
#       chunk_index.tsv           (index of all chunk artifacts + QC flags)
#       chunks/chunk_XXXX/
#         iperf.json              (iperf3 JSON for the chunk)
#         ping_under_load_to_AP.txt        (optional)
#         ping_under_load_to_server.txt    (optional)
#         link_before/after.txt, station_before/after.txt (optional snapshots)
#         qc_flags.txt             (per-chunk validity + reasons)
#     90_event_log.txt            (disconnect/roam/SSID mismatch events)
#     99_summary.txt              (run summary and counts)
#
# Notes
#   - This script does NOT reconfigure APs; it assumes SSID/BSSID/channel preset/profile
#     are already applied on the infrastructure side.
#   - ICMP intervals <0.2s may be clamped to 0.2s when not running as root (Linux ping).
#
# Example
#   ./scripts/dual_ap/stability_dual_ap.sh \
#     --env-file AUT_B_5G_R0.env --band 5g --position overlap --preset C0 --profile R0 \
#     --ap-ip 192.168.1.240 --server-ip 192.168.1.50 --mode tcp --total-seconds 14400
# ============================================================

die(){ echo "ERROR: $*" >&2; exit 2; }
need_cmd(){ command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }

iso_utc(){ date --iso-8601=seconds 2>/dev/null || date +"%Y-%m-%dT%H:%M:%S%z"; }
ts_utc(){ date -u +"%Y%m%dT%H%M%SZ"; }
time_hms(){ date +"%H:%M:%S"; }

# -----------------------------
# Defaults (script-level)
# -----------------------------
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT_DEFAULT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

DEFAULT_SCENARIO="dual-ap"
DEFAULT_CAMPAIGN="autb"

DEFAULT_BAND="5g"
DEFAULT_POSITION="overlap"
DEFAULT_PRESET="C2"
DEFAULT_PROFILE="R0"

DEFAULT_SSID=""
DEFAULT_BSSID_LOCK=""
DEFAULT_IFACE="wlan0"

DEFAULT_AP_IP=""
DEFAULT_SERVER_IP=""
DEFAULT_IPERF_PORT="5201"

DEFAULT_TAG="STABILITY"

DEFAULT_TOTAL_SECONDS="14400"   # 4h
DEFAULT_CHUNK_SECONDS="180"     # 3 min
DEFAULT_GAP_SECONDS="5"         # 5 s

DEFAULT_MODE="tcp"              # tcp|udp
DEFAULT_PARALLEL="4"            # tcp streams per chunk
DEFAULT_UDP_RATE="300M"         # udp only

DEFAULT_PING_BG_INTERVAL="1"
DEFAULT_PING_ECHO_TIMEOUT="1"

DEFAULT_PING_LOAD_INTERVAL="0.2"
DEFAULT_PING_LOAD_TO_SERVER="1"
DEFAULT_PING_TO_AP_DURING_CHUNK="1"

DEFAULT_SNAPSHOT_EVERY_CHUNKS="1"
DEFAULT_CHECK_SSID_EVERY_CHUNKS="1"

DEFAULT_ERR_MODE="WARN"         # WARN|FAIL
DEFAULT_DRY_RUN="0"
DEFAULT_RUNS="1"

# Env locations
PROJ_ROOT="${PROJ_ROOT:-$PROJ_ROOT_DEFAULT}"
ENV_DIR="${ENV_DIR:-$PROJ_ROOT/env/generated}"
ENV_FILE=""

# -----------------------------
# Runtime vars (resolved later)
# -----------------------------
SCENARIO="${SCENARIO:-$DEFAULT_SCENARIO}"
CAMPAIGN="${CAMPAIGN:-$DEFAULT_CAMPAIGN}"

BAND="${BAND:-$DEFAULT_BAND}"
POSITION="${POSITION:-$DEFAULT_POSITION}"
PRESET="${PRESET:-$DEFAULT_PRESET}"
PROFILE="${PROFILE:-$DEFAULT_PROFILE}"

SSID="${SSID:-$DEFAULT_SSID}"
BSSID_LOCK="${BSSID_LOCK:-$DEFAULT_BSSID_LOCK}"
IFACE="${IFACE:-$DEFAULT_IFACE}"

AP_IP="${AP_IP:-$DEFAULT_AP_IP}"
SERVER_IP="${SERVER_IP:-$DEFAULT_SERVER_IP}"
IPERF_PORT="${IPERF_PORT:-$DEFAULT_IPERF_PORT}"

TAG="${TAG:-$DEFAULT_TAG}"

TOTAL_SECONDS="${TOTAL_SECONDS:-$DEFAULT_TOTAL_SECONDS}"
CHUNK_SECONDS="${CHUNK_SECONDS:-$DEFAULT_CHUNK_SECONDS}"
GAP_SECONDS="${GAP_SECONDS:-$DEFAULT_GAP_SECONDS}"

MODE="${MODE:-$DEFAULT_MODE}"
PARALLEL="${PARALLEL:-$DEFAULT_PARALLEL}"
UDP_RATE="${UDP_RATE:-$DEFAULT_UDP_RATE}"

PING_BG_INTERVAL="${PING_BG_INTERVAL:-$DEFAULT_PING_BG_INTERVAL}"
PING_ECHO_TIMEOUT="${PING_ECHO_TIMEOUT:-$DEFAULT_PING_ECHO_TIMEOUT}"

PING_LOAD_INTERVAL="${PING_LOAD_INTERVAL:-$DEFAULT_PING_LOAD_INTERVAL}"
PING_LOAD_TO_SERVER="${PING_LOAD_TO_SERVER:-$DEFAULT_PING_LOAD_TO_SERVER}"
PING_TO_AP_DURING_CHUNK="${PING_TO_AP_DURING_CHUNK:-$DEFAULT_PING_TO_AP_DURING_CHUNK}"

SNAPSHOT_EVERY_CHUNKS="${SNAPSHOT_EVERY_CHUNKS:-$DEFAULT_SNAPSHOT_EVERY_CHUNKS}"
CHECK_SSID_EVERY_CHUNKS="${CHECK_SSID_EVERY_CHUNKS:-$DEFAULT_CHECK_SSID_EVERY_CHUNKS}"

AP1_BSSIDS_CSV="${AP1_BSSIDS_CSV:-${AP1_BSSIDS_CSV_DEFAULT:-}}"
AP2_BSSIDS_CSV="${AP2_BSSIDS_CSV:-${AP2_BSSIDS_CSV_DEFAULT:-}}"

ERR_MODE="${ERR_MODE:-$DEFAULT_ERR_MODE}"
DRY_RUN="${DRY_RUN:-$DEFAULT_DRY_RUN}"
RUNS="${RUNS:-$DEFAULT_RUNS}"


usage(){
  cat <<EOF
Usage:
  $0 --env-file <file|name> --band <2p4g|5g> --position <ap1_near|overlap|ap2_near> --preset <C0|C1|C2> --profile <R0|R1|R2> --ap-ip <ip> [options]

Env:
  --env-file <file|name>     If no '/', resolves under: $ENV_DIR/<name>
  --env-dir <path>           Override env dir (default: $ENV_DIR)
  --proj-root <path>         default: $PROJ_ROOT

Core labels:
  --campaign <name>          default: $DEFAULT_CAMPAIGN
  --band <band>              default: $DEFAULT_BAND
  --position <pos>           default: $DEFAULT_POSITION
  --preset <C0|C1|C2>        default: $DEFAULT_PRESET
  --profile <R0|R1|R2>       default: $DEFAULT_PROFILE

Wi-Fi / endpoints:
  --ssid <SSID>              required unless in env
  --bssid-lock <BSSID>       optional lock
  --iface <iface>            default: $DEFAULT_IFACE
  --ap-ip <ip>               required unless in env
  --server-ip <ip>           required unless in env
  --iperf-port <port>        default: $DEFAULT_IPERF_PORT

Duration:
  --total-seconds <sec>      default: $DEFAULT_TOTAL_SECONDS
  --chunk-seconds <sec>      default: $DEFAULT_CHUNK_SECONDS
  --gap-seconds <sec>        default: $DEFAULT_GAP_SECONDS
  --runs <N>                 default: $DEFAULT_RUNS

Mode:
  --mode <tcp|udp>           default: $DEFAULT_MODE
  --parallel <P>             default: $DEFAULT_PARALLEL
  --udp-rate <rate>          default: $DEFAULT_UDP_RATE

Pings:
  --ping-bg-interval <sec>     default: $DEFAULT_PING_BG_INTERVAL
  --ping-echo-timeout <sec>    default: $DEFAULT_PING_ECHO_TIMEOUT
  --ping-load-interval <sec>   default: $DEFAULT_PING_LOAD_INTERVAL
  --ping-load-to-server <0|1>  default: $DEFAULT_PING_LOAD_TO_SERVER
  --ping-to-ap <0|1>           default: $DEFAULT_PING_TO_AP_DURING_CHUNK

Other:
  --tag <TAG>                   default: $DEFAULT_TAG
  --snapshot-every-chunks <N>   default: $DEFAULT_SNAPSHOT_EVERY_CHUNKS
  --check-ssid-every-chunks <N> default: $DEFAULT_CHECK_SSID_EVERY_CHUNKS
  --err-mode <WARN|FAIL>        default: $DEFAULT_ERR_MODE
  --dry-run <0|1>               default: $DEFAULT_DRY_RUN
  -h, --help                    show this help

EOF
}

# -----------------------------
# Helpers
# -----------------------------
fail_or_warn(){
  local msg="$1"
  if [[ "${ERR_MODE^^}" == "FAIL" ]]; then
    echo "ERROR: $msg" >&2
    exit 2
  else
    echo "WARN : $msg" >&2
  fi
}

clamp_ping_interval(){
  local requested="$1"
  local effective="$requested"
  if [[ "$(id -u)" -ne 0 ]]; then
    if awk "BEGIN{exit !($requested+0 < 0.2)}"; then
      effective="0.2"
    fi
  fi
  echo "$effective"
}

json_valid(){
  local f="$1"
  python3 - "$f" <<'PY'
import json,sys
p=sys.argv[1]
try:
  with open(p,'r',encoding='utf-8',errors='replace') as fp:
    json.load(fp)
  raise SystemExit(0)
except Exception:
  raise SystemExit(1)
PY
}

ping_summary_present(){ grep -q "packets transmitted" "$1" 2>/dev/null && grep -q "packet loss" "$1" 2>/dev/null; }
ping_rtt_present(){ grep -q "rtt min/avg/max" "$1" 2>/dev/null || grep -q "round-trip" "$1" 2>/dev/null; }

extract_ssid_from_iwlink(){ awk -F': ' '/SSID:/{print $2; exit}'; }
extract_bssid_from_iwlink(){ awk '/Connected to/{print $3; exit}'; }
extract_freq_from_iwlink(){ awk '/freq:/{print $2; exit}'; }

maybe_run(){
  local out="$1"; shift
  {
    echo "### CMD: $*"
    "$@"
    rc=$?
    echo "### RC=$rc"
  } >"$out" 2>&1 || true
}

csv_to_array_lower(){
  local csv="${1:-}"
  csv="${csv// /}"
  local IFS=','; read -r -a _arr <<<"$csv"
  for i in "${!_arr[@]}"; do _arr[$i]="${_arr[$i],,}"; done
  printf "%s\n" "${_arr[@]}"
}

bssid_in_list(){
  local b="${1,,}"; shift
  local x
  for x in "$@"; do
    [[ -n "$x" ]] || continue
    [[ "$b" == "${x,,}" ]] && return 0
  done
  return 1
}

map_bssid_to_ap(){
  local b="${1,,}"
  [[ -n "$b" ]] || { echo "unknown"; return 0; }
  if bssid_in_list "$b" "${AP1_BSSID_LIST[@]}"; then echo "AP1"; return 0; fi
  if bssid_in_list "$b" "${AP2_BSSID_LIST[@]}"; then echo "AP2"; return 0; fi
  echo "unknown"
}

log_event(){
  local event="$1" msg="$2"
  echo -e "$(iso_utc)\t$event\t$msg" >> "$EVENT_LOG"
}

is_uint(){
  [[ "${1:-}" =~ ^[0-9]+$ ]]
}

sec_to_hms(){
  local s="${1:-0}"
  python3 - "$s" <<'PY'
import sys
s=int(float(sys.argv[1]))
h=s//3600; m=(s%3600)//60; ss=s%60
print(f"{h:02d}:{m:02d}:{ss:02d}")
PY
}

# Parse iperf3 JSON to a short summary line.
# Output examples:
#   TCP rx=742.3 Mbps
#   UDP rx=221.0 Mbps loss=0.4% jitter=1.23 ms
iperf_summary(){
  local mode="$1" f="$2"
  python3 - "$mode" "$f" <<'PY'
import json,sys
mode=sys.argv[1].lower()
path=sys.argv[2]
try:
  with open(path,'r',encoding='utf-8',errors='replace') as fp:
    j=json.load(fp)
except Exception:
  print("iperf=NA")
  raise SystemExit(0)

def bps_to_mbps(x):
  try:
    return float(x)/1e6
  except Exception:
    return None

if mode == "tcp":
  # try end.sum_received.bits_per_second
  bps=None
  for p in [
    ("end","sum_received","bits_per_second"),
    ("end","sum","bits_per_second"),
    ("end","sum_sent","bits_per_second"),
  ]:
    cur=j
    ok=True
    for k in p:
      if isinstance(cur,dict) and k in cur:
        cur=cur[k]
      else:
        ok=False; break
    if ok:
      bps=cur; break
  mb=bps_to_mbps(bps)
  if mb is None:
    print("tcp_rx=NA")
  else:
    print(f"tcp_rx={mb:.1f}Mbps")
else:
  # UDP: end.sum.bits_per_second, lost_percent, jitter_ms
  cur=j.get("end",{}).get("sum",{})
  bps=cur.get("bits_per_second",None)
  lost=cur.get("lost_percent",None)
  jit=cur.get("jitter_ms",None)
  mb=bps_to_mbps(bps)
  parts=[]
  parts.append("udp_rx=NA" if mb is None else f"udp_rx={mb:.1f}Mbps")
  if lost is not None:
    try: parts.append(f"loss={float(lost):.2f}%")
    except: pass
  if jit is not None:
    try: parts.append(f"jitter={float(jit):.2f}ms")
    except: pass
  print(" ".join(parts))
PY
}

# Parse ping output for avg RTT + loss.
# Output: "avg=12.34ms loss=0%"
ping_brief(){
  local f="$1"
  python3 - "$f" <<'PY'
import re,sys
p=sys.argv[1]
try:
  txt=open(p,'r',encoding='utf-8',errors='replace').read()
except Exception:
  print("avg=NA loss=NA")
  raise SystemExit(0)

loss="NA"
m=re.search(r'(\d+(?:\.\d+)?)%\s*packet loss', txt)
if m: loss=f"{m.group(1)}%"

avg="NA"
# linux ping summary line: rtt min/avg/max/mdev = 1.0/2.0/3.0/0.5 ms
m=re.search(r'rtt [^=]*=\s*([\d\.]+)/([\d\.]+)/([\d\.]+)/([\d\.]+)\s*ms', txt)
if m:
  avg=f"{m.group(2)}ms"
else:
  # some ping variants use "round-trip min/avg/max/stddev"
  m=re.search(r'round-trip [^=]*=\s*([\d\.]+)/([\d\.]+)/([\d\.]+)/([\d\.]+)\s*ms', txt)
  if m:
    avg=f"{m.group(2)}ms"

print(f"avg={avg} loss={loss}")
PY
}

print_run_banner(){
  echo
  echo "== STABILITY (DUAL-AP) RUN =="
  echo "Start UTC    : $(iso_utc)"
  echo "Run dir      : $RUN_DIR"
  echo "Env file     : $ENV_FILE"
  echo "Campaign     : $CAMPAIGN"
  echo "Labels       : band=$BAND position=$POSITION preset=$PRESET profile=$PROFILE"
  echo "Wi-Fi        : iface=$IFACE ssid=$SSID"
  echo "Endpoints    : AP_IP=$AP_IP  SERVER_IP=$SERVER_IP  IPERF_PORT=$IPERF_PORT"
  echo "Timing       : total=$(sec_to_hms "$TOTAL_SECONDS") chunk=${CHUNK_SECONDS}s gap=${GAP_SECONDS}s"
  echo "Mode         : $MODE  parallel=$PARALLEL  udp_rate=$UDP_RATE"
  echo "Pings        : bg_i=${PING_BG_INTERVAL_EFFECTIVE}s echo_to=${PING_ECHO_TIMEOUT}s load_i=${PING_LOAD_INTERVAL_EFFECTIVE}s to_ap=$PING_TO_AP_DURING_CHUNK to_srv=$PING_LOAD_TO_SERVER"
  echo "Checks       : snapshot_every=$SNAPSHOT_EVERY_CHUNKS  check_ssid_every=$CHECK_SSID_EVERY_CHUNKS"
  echo "Behavior     : err_mode=$ERR_MODE dry_run=$DRY_RUN"
  echo "Connected    : bssid_pre=$CUR_BSSID freq_mhz_pre=$CUR_FREQ"
  echo
}

chunk_start_line(){
  local chunk="$1" remaining="$2"
  echo "[$chunk] START  t=$(time_hms)  remaining=$(sec_to_hms "$remaining")"
}

chunk_result_line(){
  local chunk="$1" valid="$2" reasons="$3" roam_note="$4" iperf_s="$5" ping_ap_s="$6" ping_srv_s="$7" bssid_after="$8"
  local status="OK"
  [[ "$valid" == "1" ]] || status="BAD"

  local roam_flag="NO"
  [[ -n "${roam_note:-}" ]] && roam_flag="YES"

  echo "[$chunk] RESULT status=$status valid=$valid reasons=$reasons  $iperf_s  ap_ping=[$ping_ap_s] srv_ping=[$ping_srv_s]  bssid_after=${bssid_after:-none}  roam=$roam_flag ${roam_note:-}"
}

# -----------------------------
# CLI parse with *_SET flags
# -----------------------------
CLI_ENV_FILE_SET=0
CLI_ENV_DIR_SET=0
CLI_PROJ_ROOT_SET=0
CLI_CAMPAIGN_SET=0
CLI_BAND_SET=0
CLI_POSITION_SET=0
CLI_PRESET_SET=0
CLI_PROFILE_SET=0

CLI_SSID_SET=0
CLI_BSSID_LOCK_SET=0
CLI_IFACE_SET=0

CLI_AP_IP_SET=0
CLI_SERVER_IP_SET=0
CLI_IPERF_PORT_SET=0

CLI_TAG_SET=0
CLI_TOTAL_SECONDS_SET=0
CLI_CHUNK_SECONDS_SET=0
CLI_GAP_SECONDS_SET=0

CLI_MODE_SET=0
CLI_PARALLEL_SET=0
CLI_UDP_RATE_SET=0

CLI_PING_BG_INTERVAL_SET=0
CLI_PING_ECHO_TIMEOUT_SET=0
CLI_PING_LOAD_INTERVAL_SET=0
CLI_PING_LOAD_TO_SERVER_SET=0
CLI_PING_TO_AP_SET=0

CLI_SNAPSHOT_EVERY_SET=0
CLI_CHECK_SSID_EVERY_SET=0

CLI_AP1_BSSIDS_SET=0
CLI_AP2_BSSIDS_SET=0

CLI_ERR_MODE_SET=0
CLI_DRY_RUN_SET=0
CLI_RUNS_SET=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env-file) ENV_FILE="$2"; CLI_ENV_FILE_SET=1; shift 2;;
    --env-dir) ENV_DIR="$2"; CLI_ENV_DIR_SET=1; shift 2;;
    --proj-root) PROJ_ROOT="$2"; CLI_PROJ_ROOT_SET=1; shift 2;;

    --campaign) CAMPAIGN="$2"; CLI_CAMPAIGN_SET=1; shift 2;;
    --band) BAND="$2"; CLI_BAND_SET=1; shift 2;;
    --position|--point) POSITION="$2"; CLI_POSITION_SET=1; shift 2;;
    --preset) PRESET="$2"; CLI_PRESET_SET=1; shift 2;;
    --profile) PROFILE="$2"; CLI_PROFILE_SET=1; shift 2;;

    --ssid) SSID="$2"; CLI_SSID_SET=1; shift 2;;
    --bssid-lock) BSSID_LOCK="$2"; CLI_BSSID_LOCK_SET=1; shift 2;;
    --iface) IFACE="$2"; CLI_IFACE_SET=1; shift 2;;

    --ap-ip) AP_IP="$2"; CLI_AP_IP_SET=1; shift 2;;
    --server-ip) SERVER_IP="$2"; CLI_SERVER_IP_SET=1; shift 2;;
    --iperf-port) IPERF_PORT="$2"; CLI_IPERF_PORT_SET=1; shift 2;;

    --tag) TAG="$2"; CLI_TAG_SET=1; shift 2;;

    --total-seconds) TOTAL_SECONDS="$2"; CLI_TOTAL_SECONDS_SET=1; shift 2;;
    --chunk-seconds) CHUNK_SECONDS="$2"; CLI_CHUNK_SECONDS_SET=1; shift 2;;
    --gap-seconds) GAP_SECONDS="$2"; CLI_GAP_SECONDS_SET=1; shift 2;;

    --mode) MODE="$2"; CLI_MODE_SET=1; shift 2;;
    --parallel) PARALLEL="$2"; CLI_PARALLEL_SET=1; shift 2;;
    --udp-rate) UDP_RATE="$2"; CLI_UDP_RATE_SET=1; shift 2;;

    --ping-bg-interval) PING_BG_INTERVAL="$2"; CLI_PING_BG_INTERVAL_SET=1; shift 2;;
    --ping-echo-timeout) PING_ECHO_TIMEOUT="$2"; CLI_PING_ECHO_TIMEOUT_SET=1; shift 2;;
    --ping-load-interval) PING_LOAD_INTERVAL="$2"; CLI_PING_LOAD_INTERVAL_SET=1; shift 2;;
    --ping-load-to-server) PING_LOAD_TO_SERVER="$2"; CLI_PING_LOAD_TO_SERVER_SET=1; shift 2;;
    --ping-to-ap) PING_TO_AP_DURING_CHUNK="$2"; CLI_PING_TO_AP_SET=1; shift 2;;

    --snapshot-every-chunks) SNAPSHOT_EVERY_CHUNKS="$2"; CLI_SNAPSHOT_EVERY_SET=1; shift 2;;
    --check-ssid-every-chunks) CHECK_SSID_EVERY_CHUNKS="$2"; CLI_CHECK_SSID_EVERY_SET=1; shift 2;;

    --ap1-bssids-csv) AP1_BSSIDS_CSV="$2"; CLI_AP1_BSSIDS_SET=1; shift 2;;
    --ap2-bssids-csv) AP2_BSSIDS_CSV="$2"; CLI_AP2_BSSIDS_SET=1; shift 2;;

    --err-mode) ERR_MODE="$2"; CLI_ERR_MODE_SET=1; shift 2;;
    --runs) RUNS="$2"; CLI_RUNS_SET=1; shift 2;;
    --dry-run) DRY_RUN="$2"; CLI_DRY_RUN_SET=1; shift 2;;

    -h|--help) usage; exit 0;;
    *) die "Unknown arg: $1";;
  esac
done

# -----------------------------
# env-file required
# -----------------------------
[[ -n "${ENV_FILE:-}" ]] || die "No --env-file provided. (For Dual-AP stability, env-file is required.)"

# Resolve env-file under ENV_DIR if needed
if [[ "$ENV_FILE" != */* ]]; then
  [[ "$ENV_FILE" == *.env ]] || ENV_FILE="${ENV_FILE}.env"
  ENV_FILE="$ENV_DIR/$ENV_FILE"
fi
[[ -f "$ENV_FILE" ]] || die "env-file not found: $ENV_FILE"

# Source env-file (exports)
# shellcheck disable=SC1090

# --- preserve CLI overrides before sourcing env-file (so CLI wins) ---
CLI_SSID_VAL="${SSID:-}"
CLI_BSSID_LOCK_VAL="${BSSID_LOCK:-}"
CLI_IFACE_VAL="${IFACE:-}"
CLI_AP_IP_VAL="${AP_IP:-}"
CLI_SERVER_IP_VAL="${SERVER_IP:-}"
CLI_IPERF_PORT_VAL="${IPERF_PORT:-}"
CLI_RUNS_VAL="${RUNS:-}"

set -a; source "$ENV_FILE"; set +a

# Defaults if still empty (env-file > defaults)
: "${SCENARIO:=$DEFAULT_SCENARIO}"
: "${CAMPAIGN:=$DEFAULT_CAMPAIGN}"
: "${BAND:=$DEFAULT_BAND}"
: "${POSITION:=$DEFAULT_POSITION}"
: "${PRESET:=$DEFAULT_PRESET}"
: "${PROFILE:=$DEFAULT_PROFILE}"

: "${SSID:=$DEFAULT_SSID}"
: "${BSSID_LOCK:=$DEFAULT_BSSID_LOCK}"
: "${IFACE:=$DEFAULT_IFACE}"
: "${AP_IP:=$DEFAULT_AP_IP}"
: "${SERVER_IP:=$DEFAULT_SERVER_IP}"
: "${IPERF_PORT:=$DEFAULT_IPERF_PORT}"

: "${TAG:=$DEFAULT_TAG}"
: "${TOTAL_SECONDS:=$DEFAULT_TOTAL_SECONDS}"
: "${CHUNK_SECONDS:=$DEFAULT_CHUNK_SECONDS}"
: "${GAP_SECONDS:=$DEFAULT_GAP_SECONDS}"

: "${MODE:=$DEFAULT_MODE}"
: "${PARALLEL:=$DEFAULT_PARALLEL}"
: "${UDP_RATE:=$DEFAULT_UDP_RATE}"

: "${PING_BG_INTERVAL:=$DEFAULT_PING_BG_INTERVAL}"
: "${PING_ECHO_TIMEOUT:=$DEFAULT_PING_ECHO_TIMEOUT}"
: "${PING_LOAD_INTERVAL:=$DEFAULT_PING_LOAD_INTERVAL}"
: "${PING_LOAD_TO_SERVER:=$DEFAULT_PING_LOAD_TO_SERVER}"
: "${PING_TO_AP_DURING_CHUNK:=$DEFAULT_PING_TO_AP_DURING_CHUNK}"

: "${SNAPSHOT_EVERY_CHUNKS:=$DEFAULT_SNAPSHOT_EVERY_CHUNKS}"
: "${CHECK_SSID_EVERY_CHUNKS:=$DEFAULT_CHECK_SSID_EVERY_CHUNKS}"

: "${ERR_MODE:=$DEFAULT_ERR_MODE}"
: "${DRY_RUN:=$DEFAULT_DRY_RUN}"
: "${RUNS:=$DEFAULT_RUNS}"

# --- re-apply CLI overrides AFTER env + defaults (CLI > env-file > defaults) ---
[[ "${CLI_SSID_SET:-0}" -eq 1 ]] && SSID="$CLI_SSID_VAL"
[[ "${CLI_BSSID_LOCK_SET:-0}" -eq 1 ]] && BSSID_LOCK="$CLI_BSSID_LOCK_VAL"
[[ "${CLI_IFACE_SET:-0}" -eq 1 ]] && IFACE="$CLI_IFACE_VAL"
[[ "${CLI_AP_IP_SET:-0}" -eq 1 ]] && AP_IP="$CLI_AP_IP_VAL"
[[ "${CLI_SERVER_IP_SET:-0}" -eq 1 ]] && SERVER_IP="$CLI_SERVER_IP_VAL"
[[ "${CLI_IPERF_PORT_SET:-0}" -eq 1 ]] && IPERF_PORT="$CLI_IPERF_PORT_VAL"
[[ "${CLI_RUNS_SET:-0}" -eq 1 ]] && RUNS="$CLI_RUNS_VAL"

# Apply CLI overrides only when explicitly set
[[ "$CLI_CAMPAIGN_SET" -eq 1 ]] && : "${CAMPAIGN:?}"
[[ "$CLI_BAND_SET" -eq 1 ]] && : "${BAND:?}"
[[ "$CLI_POSITION_SET" -eq 1 ]] && : "${POSITION:?}"
[[ "$CLI_PRESET_SET" -eq 1 ]] && : "${PRESET:?}"
[[ "$CLI_PROFILE_SET" -eq 1 ]] && : "${PROFILE:?}"

[[ "$CLI_SSID_SET" -eq 1 ]] && : "${SSID:?}"
[[ "$CLI_BSSID_LOCK_SET" -eq 1 ]] && : "${BSSID_LOCK:?}"
[[ "$CLI_IFACE_SET" -eq 1 ]] && : "${IFACE:?}"

[[ "$CLI_AP_IP_SET" -eq 1 ]] && : "${AP_IP:?}"
[[ "$CLI_SERVER_IP_SET" -eq 1 ]] && : "${SERVER_IP:?}"
[[ "$CLI_IPERF_PORT_SET" -eq 1 ]] && : "${IPERF_PORT:?}"

[[ "$CLI_TAG_SET" -eq 1 ]] && : "${TAG:?}"
[[ "$CLI_TOTAL_SECONDS_SET" -eq 1 ]] && : "${TOTAL_SECONDS:?}"
[[ "$CLI_CHUNK_SECONDS_SET" -eq 1 ]] && : "${CHUNK_SECONDS:?}"
[[ "$CLI_GAP_SECONDS_SET" -eq 1 ]] && : "${GAP_SECONDS:?}"

[[ "$CLI_MODE_SET" -eq 1 ]] && : "${MODE:?}"
[[ "$CLI_PARALLEL_SET" -eq 1 ]] && : "${PARALLEL:?}"
[[ "$CLI_UDP_RATE_SET" -eq 1 ]] && : "${UDP_RATE:?}"

[[ "$CLI_PING_BG_INTERVAL_SET" -eq 1 ]] && : "${PING_BG_INTERVAL:?}"
[[ "$CLI_PING_ECHO_TIMEOUT_SET" -eq 1 ]] && : "${PING_ECHO_TIMEOUT:?}"
[[ "$CLI_PING_LOAD_INTERVAL_SET" -eq 1 ]] && : "${PING_LOAD_INTERVAL:?}"
[[ "$CLI_PING_LOAD_TO_SERVER_SET" -eq 1 ]] && : "${PING_LOAD_TO_SERVER:?}"
[[ "$CLI_PING_TO_AP_SET" -eq 1 ]] && : "${PING_TO_AP_DURING_CHUNK:?}"

[[ "$CLI_SNAPSHOT_EVERY_SET" -eq 1 ]] && : "${SNAPSHOT_EVERY_CHUNKS:?}"
[[ "$CLI_CHECK_SSID_EVERY_SET" -eq 1 ]] && : "${CHECK_SSID_EVERY_CHUNKS:?}"

[[ "$CLI_AP1_BSSIDS_SET" -eq 1 ]] && : "${AP1_BSSIDS_CSV:?}"
[[ "$CLI_AP2_BSSIDS_SET" -eq 1 ]] && : "${AP2_BSSIDS_CSV:?}"

[[ "$CLI_ERR_MODE_SET" -eq 1 ]] && : "${ERR_MODE:?}"
[[ "$CLI_DRY_RUN_SET" -eq 1 ]] && : "${DRY_RUN:?}"

# Normalize PROJ_ROOT
PROJ_ROOT="$(cd -- "$PROJ_ROOT" && pwd)"

# -----------------------------
# Validate prereqs
# -----------------------------
need_cmd iw; need_cmd ping; need_cmd iperf3; need_cmd ip; need_cmd date; need_cmd awk; need_cmd sed; need_cmd grep; need_cmd mkdir; need_cmd find; need_cmd sort; need_cmd id; need_cmd python3
command -v timeout >/dev/null 2>&1 || true
command -v nmcli  >/dev/null 2>&1 || true
command -v git    >/dev/null 2>&1 || true

MODE="${MODE,,}"
[[ "$MODE" == "tcp" || "$MODE" == "udp" ]] || die "--mode must be tcp|udp"
ERR_MODE="${ERR_MODE^^}"
[[ "$ERR_MODE" == "WARN" || "$ERR_MODE" == "FAIL" ]] || die "--err-mode must be WARN or FAIL"

[[ -n "${SSID:-}" ]] || die "SSID is required (env-file or --ssid)"
[[ -n "${AP_IP:-}" ]] || die "AP_IP is required (env-file or --ap-ip)"
[[ -n "${SERVER_IP:-}" ]] || die "SERVER_IP is required (env-file or --server-ip)"
[[ -n "${IFACE:-}" ]] || die "IFACE is required"

is_uint "$TOTAL_SECONDS" || die "--total-seconds must be an integer"
is_uint "$CHUNK_SECONDS" || die "--chunk-seconds must be an integer"
is_uint "$GAP_SECONDS" || die "--gap-seconds must be an integer"
is_uint "$IPERF_PORT" || die "--iperf-port must be an integer"
is_uint "$RUNS" || die "--runs must be an integer"
[[ "$RUNS" -ge 1 ]] || die "--runs must be >= 1"

if [[ "$MODE" == "tcp" ]]; then
  is_uint "$PARALLEL" || die "--parallel must be an integer"
fi
if [[ "$MODE" == "udp" ]]; then
  [[ -n "${UDP_RATE:-}" && "$UDP_RATE" != "0" ]] || die "--udp-rate is required when --mode udp"
fi

PING_LOAD_INTERVAL_EFFECTIVE="$(clamp_ping_interval "$PING_LOAD_INTERVAL")"
PING_BG_INTERVAL_EFFECTIVE="$(clamp_ping_interval "$PING_BG_INTERVAL")"
[[ "$PING_LOAD_INTERVAL_EFFECTIVE" == "$PING_LOAD_INTERVAL" ]] || fail_or_warn "ping-load-interval $PING_LOAD_INTERVAL clamped to $PING_LOAD_INTERVAL_EFFECTIVE"
[[ "$PING_BG_INTERVAL_EFFECTIVE" == "$PING_BG_INTERVAL" ]] || fail_or_warn "ping-bg-interval $PING_BG_INTERVAL clamped to $PING_BG_INTERVAL_EFFECTIVE"

# Build AP mapping lists
mapfile -t AP1_BSSID_LIST < <(csv_to_array_lower "$AP1_BSSIDS_CSV" || true)
mapfile -t AP2_BSSID_LIST < <(csv_to_array_lower "$AP2_BSSIDS_CSV" || true)


for RUN_NO in $(seq 1 "$RUNS"); do
# -----------------------------
# Output dirs (canonical)
# -----------------------------
BASE_OUT="$PROJ_ROOT/data/raw/dual-ap/stability/$CAMPAIGN/$BAND/$POSITION"
RUN_ID="${CAMPAIGN}_${BAND}_${POSITION}_${PRESET}_${PROFILE}_${TAG}_run${RUN_NO}_$(ts_utc)"
RUN_DIR="$BASE_OUT/$RUN_ID"
TS_DIR="$RUN_DIR/timeseries"
CH_DIR="$TS_DIR/chunks"
mkdir -p "$CH_DIR"

EVENT_LOG="$RUN_DIR/90_event_log.txt"
SUMMARY="$RUN_DIR/99_summary.txt"
CHUNK_INDEX="$TS_DIR/chunk_index.tsv"

# -----------------------------
# Cleanup / trap
# -----------------------------
BG_PING_PID=""
iperf_pid=""
ping_ap_pid=""
ping_srv_pid=""

cleanup(){
  local rc=$?
  for p in "$iperf_pid" "$ping_ap_pid" "$ping_srv_pid" "$BG_PING_PID"; do
    [[ -n "${p:-}" ]] || continue
    kill "$p" >/dev/null 2>&1 || true
  done
  wait >/dev/null 2>&1 || true
  if [[ -n "${EVENT_LOG:-}" && -f "$EVENT_LOG" && $rc -ne 0 ]]; then
    echo -e "$(iso_utc)\tabort\trc=$rc" >> "$EVENT_LOG" 2>/dev/null || true
  fi
  return $rc
}
trap 'cleanup' EXIT INT TERM

# -----------------------------
# Sanity check connection
# -----------------------------
CUR_INFO="$(iw dev "$IFACE" link 2>/dev/null || true)"
CUR_SSID="$(extract_ssid_from_iwlink <<<"$CUR_INFO" || true)"
CUR_BSSID="$(extract_bssid_from_iwlink <<<"$CUR_INFO" || true)"
CUR_AP="$(map_bssid_to_ap "$CUR_BSSID")"
CUR_FREQ="$(extract_freq_from_iwlink <<<"$CUR_INFO" || true)"

[[ "${CUR_SSID:-}" == "$SSID" ]] || die "Not connected to SSID=$SSID (current: ${CUR_SSID:-none})"
if [[ -n "${BSSID_LOCK:-}" && "${CUR_BSSID,,}" != "${BSSID_LOCK,,}" ]]; then
  die "Connected BSSID mismatch (current: ${CUR_BSSID:-none}, expected: $BSSID_LOCK)"
fi

ping -c 2 -W "$PING_ECHO_TIMEOUT" "$AP_IP" >/dev/null 2>&1 || fail_or_warn "AP ping failed (ICMP blocked?)"
ping -c 2 -W "$PING_ECHO_TIMEOUT" "$SERVER_IP" >/dev/null 2>&1 || fail_or_warn "Server ping failed (ICMP blocked?)"
iw dev "$IFACE" set power_save off 2>/dev/null || true

# -----------------------------
# Write run meta / provenance
# -----------------------------
{
  echo "run_id=$RUN_ID"
  echo "created_utc=$(iso_utc)"
  if command -v git >/dev/null 2>&1 && [[ -d "$PROJ_ROOT/.git" ]]; then
    echo "git_commit=$(git -C "$PROJ_ROOT" rev-parse HEAD 2>/dev/null || true)"
    echo "git_branch=$(git -C "$PROJ_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  fi
  echo "env_file=$ENV_FILE"
  echo "campaign=$CAMPAIGN scenario=$SCENARIO"
  echo "band=$BAND position=$POSITION preset=$PRESET profile=$PROFILE"
  echo "ssid=$SSID bssid_lock=$BSSID_LOCK iface=$IFACE"
  echo "ap_ip=$AP_IP server_ip=$SERVER_IP iperf_port=$IPERF_PORT"
  echo "connected_bssid_pre=$CUR_BSSID connected_ap_pre=$CUR_AP freq_mhz_pre=$CUR_FREQ"
  echo "tag=$TAG"
  echo "total_seconds=$TOTAL_SECONDS chunk_seconds=$CHUNK_SECONDS gap_seconds=$GAP_SECONDS"
  echo "mode=$MODE parallel=$PARALLEL udp_rate=$UDP_RATE"
  echo "ping_bg_interval_requested=$PING_BG_INTERVAL ping_bg_interval_effective=$PING_BG_INTERVAL_EFFECTIVE"
  echo "ping_load_interval_requested=$PING_LOAD_INTERVAL ping_load_interval_effective=$PING_LOAD_INTERVAL_EFFECTIVE"
  echo "ping_echo_timeout=$PING_ECHO_TIMEOUT"
  echo "ping_load_to_server=$PING_LOAD_TO_SERVER ping_to_ap=$PING_TO_AP_DURING_CHUNK"
  echo "snapshot_every_chunks=$SNAPSHOT_EVERY_CHUNKS check_ssid_every_chunks=$CHECK_SSID_EVERY_CHUNKS"
  echo "err_mode=$ERR_MODE dry_run=$DRY_RUN"
  echo "ap1_bssids_csv=$AP1_BSSIDS_CSV"
  echo "ap2_bssids_csv=$AP2_BSSIDS_CSV"
  echo "uname=$(uname -a 2>/dev/null || true)"
} > "$RUN_DIR/00_meta.txt" 2>&1

{
  echo "created_utc=$(iso_utc)"
  echo ""
  echo "iperf3:"; iperf3 --version 2>/dev/null | head -n 3 || true
  echo ""
  echo "ping:"; ping -V 2>/dev/null | head -n 1 || true
  echo ""
  echo "iw:"; iw -v 2>/dev/null | head -n 1 || true
  echo ""
  echo "ip:"; ip -V 2>/dev/null | head -n 1 || true
  if command -v nmcli >/dev/null 2>&1; then
    echo ""
    echo "nmcli:"; nmcli --version 2>/dev/null || true
  fi
} > "$RUN_DIR/01_versions.txt" 2>&1 || true

maybe_run "$RUN_DIR/02_iw_reg_get.txt" iw reg get

{
  echo "ip -4 addr show $IFACE"; ip -4 addr show "$IFACE" 2>/dev/null || true
  echo; echo "iw dev $IFACE info"; iw dev "$IFACE" info 2>/dev/null || true
  echo; echo "iw dev $IFACE link"; iw dev "$IFACE" link 2>/dev/null || true
} > "$RUN_DIR/03_link_start.txt" 2>&1 || true

maybe_run "$RUN_DIR/04_station_start.txt" iw dev "$IFACE" station dump

{
  echo "ssid_pre=$CUR_SSID"
  echo "bssid_pre=$CUR_BSSID"
  echo "ap_pre=$CUR_AP"
  echo "freq_mhz_pre=$CUR_FREQ"
} > "$RUN_DIR/04c_ap_mapping.txt" 2>&1

{
  echo -e "created_utc\t$(iso_utc)"
  echo -e "note\tevents include disconnect/ssid_mismatch/bssid_lock_mismatch/chunk_invalid/roam/abort"
} > "$EVENT_LOG"

mkdir -p "$TS_DIR"
echo -e "chunk\tchunk_start_utc\tchunk_end_utc\tiperf_json\tping_ap\tping_server\tchunk_valid\tvalid_reasons" > "$CHUNK_INDEX"

# -----------------------------
# Background ping to server (entire run)
# -----------------------------
BG_PING_FILE="$TS_DIR/rtt_server_ping.txt"
if [[ "$DRY_RUN" == "1" ]]; then
  echo "DRY_RUN: would start background ping to $SERVER_IP" > "$BG_PING_FILE"
else
  ( ping -D -i "$PING_BG_INTERVAL_EFFECTIVE" -W "$PING_ECHO_TIMEOUT" -w "$TOTAL_SECONDS" "$SERVER_IP" \
      > "$BG_PING_FILE" 2>&1 || true ) &
  BG_PING_PID=$!
fi

# -----------------------------
# Per-chunk QC
# -----------------------------
qc_chunk(){
  local cdir="$1"
  local reasons=()
  local valid="1"

  if [[ ! -s "$cdir/iperf.json" ]]; then
    reasons+=("iperf_missing"); valid="0"
  else
    if ! json_valid "$cdir/iperf.json"; then
      reasons+=("iperf_json_invalid"); valid="0"
    fi
  fi

  if [[ "$PING_TO_AP_DURING_CHUNK" == "1" ]]; then
    if [[ -s "$cdir/ping_under_load_to_AP.txt" ]]; then
      ping_summary_present "$cdir/ping_under_load_to_AP.txt" || { reasons+=("ping_ap_no_summary"); valid="0"; }
      ping_rtt_present "$cdir/ping_under_load_to_AP.txt"     || { reasons+=("ping_ap_no_rtt"); valid="0"; }
    else
      reasons+=("ping_ap_missing"); valid="0"
    fi
  fi

  if [[ "$PING_LOAD_TO_SERVER" == "1" ]]; then
    if [[ -s "$cdir/ping_under_load_to_server.txt" ]]; then
      ping_summary_present "$cdir/ping_under_load_to_server.txt" || { reasons+=("ping_srv_no_summary"); valid="0"; }
      ping_rtt_present "$cdir/ping_under_load_to_server.txt"     || { reasons+=("ping_srv_no_rtt"); valid="0"; }
    else
      reasons+=("ping_srv_missing"); valid="0"
    fi
  fi

  if [[ -s "$cdir/link_after.txt" ]]; then
    if grep -q "Not connected" "$cdir/link_after.txt" 2>/dev/null; then
      reasons+=("wifi_disconnected"); valid="0"
    fi
  fi

  local reason_str="OK"
  if [[ "${#reasons[@]}" -gt 0 ]]; then
    reason_str="$(IFS=,; echo "${reasons[*]}")"
  fi
  echo "$valid|$reason_str"
}

# -----------------------------
# CLI banner
# -----------------------------
print_run_banner
# -----------------------------
# Chunk loop
# -----------------------------
start_epoch="$(date -u +%s)"
end_epoch=$((start_epoch + TOTAL_SECONDS))

chunk_idx=0
chunks_valid=0
chunks_invalid=0
prev_bssid="$CUR_BSSID"

while true; do
  now="$(date -u +%s)"
  [[ "$now" -lt "$end_epoch" ]] || break

  chunk_idx=$((chunk_idx+1))
  chunk_name="$(printf "chunk_%04d" "$chunk_idx")"
  cdir="$CH_DIR/$chunk_name"
  mkdir -p "$cdir"

  chunk_start_utc="$(iso_utc)"
  remaining=$((end_epoch - now))
  chunk_start_line "$chunk_name" "$remaining"
  {
    echo "chunk=$chunk_name"
    echo "chunk_start_utc=$chunk_start_utc"
    echo "epoch_start=$now"
    echo "seconds_remaining=$remaining"
  } > "$cdir/meta.txt" 2>&1

  # Periodic SSID/BSSID checks
  if [[ "$CHECK_SSID_EVERY_CHUNKS" -gt 0 ]] && (( (chunk_idx - 1) % CHECK_SSID_EVERY_CHUNKS == 0 )); then
    cur="$(iw dev "$IFACE" link 2>/dev/null || true)"
    ssid_now="$(extract_ssid_from_iwlink <<<"$cur" || true)"
    bssid_now="$(extract_bssid_from_iwlink <<<"$cur" || true)"

    if [[ -z "${ssid_now:-}" ]]; then
      log_event "disconnect" "iw_link_empty"
      fail_or_warn "Wi-Fi disconnected during stability run"
    fi
    if [[ "${ssid_now:-}" != "$SSID" ]]; then
      log_event "ssid_mismatch" "expected=$SSID got=${ssid_now:-none}"
      fail_or_warn "SSID mismatch detected during stability run"
    fi
    if [[ -n "$BSSID_LOCK" && "${bssid_now,,}" != "${BSSID_LOCK,,}" ]]; then
      log_event "bssid_lock_mismatch" "expected=$BSSID_LOCK got=${bssid_now:-none}"
      fail_or_warn "BSSID lock mismatch detected during stability run"
    fi
  fi

  # Snapshots before
  if [[ "$SNAPSHOT_EVERY_CHUNKS" -gt 0 ]] && (( (chunk_idx - 1) % SNAPSHOT_EVERY_CHUNKS == 0 )); then
    maybe_run "$cdir/link_before.txt" iw dev "$IFACE" link
    maybe_run "$cdir/station_before.txt" iw dev "$IFACE" station dump
  fi

  iperf_pid=""
  ping_ap_pid=""
  ping_srv_pid=""

  # Adjust last chunk duration if remaining < CHUNK_SECONDS
  chunk_t="$CHUNK_SECONDS"
  if [[ "$remaining" -lt "$CHUNK_SECONDS" ]]; then
    chunk_t="$remaining"
    [[ "$chunk_t" -lt 1 ]] && break
  fi

  # ---- Baseline-like CLI: show what traffic runs in this chunk ----
  if [[ "$MODE" == "tcp" ]]; then
    echo "-- [CHUNK] iperf3 TCP UL (t=${chunk_t}s P=$PARALLEL)"
  else
    echo "-- [CHUNK] iperf3 UDP UL (client->server) (t=${chunk_t}s rate=$UDP_RATE)"
  fi

  if [[ "$PING_TO_AP_DURING_CHUNK" == "1" ]]; then
    echo "-- [CHUNK] ping(AP)  under-load (w=${chunk_t}s i=${PING_LOAD_INTERVAL_EFFECTIVE}s)"
  else
    echo "-- [CHUNK] ping under-load to AP     : disabled (PING_TO_AP_DURING_CHUNK=0)"
  fi

  if [[ "$PING_LOAD_TO_SERVER" == "1" ]]; then
    echo "-- [CHUNK] ping(SRV) under-load (w=${chunk_t}s i=${PING_LOAD_INTERVAL_EFFECTIVE}s)"
  else
    echo "-- [CHUNK] ping under-load to SERVER : disabled (PING_LOAD_TO_SERVER=0)"
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    printf '{"dry_run": true, "chunk": "%s", "server": "%s", "mode": "%s"}\n' \
      "$chunk_name" "$SERVER_IP" "$MODE" > "$cdir/iperf.json"
    : > "$cdir/iperf_err.txt"
    [[ "$PING_TO_AP_DURING_CHUNK" == "1" ]] && printf "packets transmitted\npacket loss\nrtt min/avg/max\n" > "$cdir/ping_under_load_to_AP.txt"
    [[ "$PING_LOAD_TO_SERVER" == "1" ]] && printf "packets transmitted\npacket loss\nrtt min/avg/max\n" > "$cdir/ping_under_load_to_server.txt"
  else
    # iperf3 chunk (JSON)
    (
      if command -v timeout >/dev/null 2>&1; then
        if [[ "$MODE" == "tcp" ]]; then
          timeout $((chunk_t + 10)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$chunk_t" -P "$PARALLEL" --json \
            > "$cdir/iperf.json" 2> "$cdir/iperf_err.txt" || true
        else
          timeout $((chunk_t + 10)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$UDP_RATE" -t "$chunk_t" --json \
            > "$cdir/iperf.json" 2> "$cdir/iperf_err.txt" || true
        fi
      else
        if [[ "$MODE" == "tcp" ]]; then
          iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$chunk_t" -P "$PARALLEL" --json \
            > "$cdir/iperf.json" 2> "$cdir/iperf_err.txt" || true
        else
          iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$UDP_RATE" -t "$chunk_t" --json \
            > "$cdir/iperf.json" 2> "$cdir/iperf_err.txt" || true
        fi
      fi
    ) &
    iperf_pid=$!

    # Ping to AP during chunk
    if [[ "$PING_TO_AP_DURING_CHUNK" == "1" ]]; then
      (
        if command -v timeout >/dev/null 2>&1; then
          timeout $((chunk_t + 10)) ping -D -i "$PING_LOAD_INTERVAL_EFFECTIVE" -W "$PING_ECHO_TIMEOUT" -w "$chunk_t" "$AP_IP" \
            > "$cdir/ping_under_load_to_AP.txt" 2>&1 || true
        else
          ping -D -i "$PING_LOAD_INTERVAL_EFFECTIVE" -W "$PING_ECHO_TIMEOUT" -w "$chunk_t" "$AP_IP" \
            > "$cdir/ping_under_load_to_AP.txt" 2>&1 || true
        fi
      ) &
      ping_ap_pid=$!
    fi

    # Ping to server during chunk
    if [[ "$PING_LOAD_TO_SERVER" == "1" ]]; then
      (
        if command -v timeout >/dev/null 2>&1; then
          timeout $((chunk_t + 10)) ping -D -i "$PING_LOAD_INTERVAL_EFFECTIVE" -W "$PING_ECHO_TIMEOUT" -w "$chunk_t" "$SERVER_IP" \
            > "$cdir/ping_under_load_to_server.txt" 2>&1 || true
        else
          ping -D -i "$PING_LOAD_INTERVAL_EFFECTIVE" -W "$PING_ECHO_TIMEOUT" -w "$chunk_t" "$SERVER_IP" \
            > "$cdir/ping_under_load_to_server.txt" 2>&1 || true
        fi
      ) &
      ping_srv_pid=$!
    fi

    wait "$iperf_pid" 2>/dev/null || true
    [[ -n "${ping_ap_pid:-}" ]] && wait "$ping_ap_pid" 2>/dev/null || true
    [[ -n "${ping_srv_pid:-}" ]] && wait "$ping_srv_pid" 2>/dev/null || true
  fi

  # Snapshots after
  if [[ "$SNAPSHOT_EVERY_CHUNKS" -gt 0 ]] && (( (chunk_idx - 1) % SNAPSHOT_EVERY_CHUNKS == 0 )); then
    maybe_run "$cdir/link_after.txt" iw dev "$IFACE" link
    maybe_run "$cdir/station_after.txt" iw dev "$IFACE" station dump
  fi

  # Record AP mapping after chunk
  cur2="$(iw dev "$IFACE" link 2>/dev/null || true)"
  b2="$(extract_bssid_from_iwlink <<<"$cur2" || true)"
  {
    echo "chunk=$chunk_name"
    echo "bssid_after=$b2"
  } > "$cdir/ap_mapping_after.txt" 2>&1

  # QC
  qc_out="$(qc_chunk "$cdir")"
  chunk_valid="${qc_out%%|*}"
  reasons="${qc_out#*|}"

  {
    echo "chunk=$chunk_name"
    echo "chunk_valid=$chunk_valid"
    echo "reasons=$reasons"
    [[ -s "$cdir/iperf_err.txt" ]] && echo "iperf_err_nonempty=1" || echo "iperf_err_nonempty=0"
  } > "$cdir/qc_flags.txt"

  chunk_end_utc="$(iso_utc)"

  echo -e "$chunk_name\t$chunk_start_utc\t$chunk_end_utc\t$cdir/iperf.json\t$cdir/ping_under_load_to_AP.txt\t$cdir/ping_under_load_to_server.txt\t$chunk_valid\t$reasons" \
    >> "$CHUNK_INDEX"

  # --- CLI summary line (enhanced) ---
  ip_s="$(iperf_summary "$MODE" "$cdir/iperf.json" 2>/dev/null || echo "iperf=NA")"
  ap_ping_s="disabled"
  srv_ping_s="disabled"
  [[ "$PING_TO_AP_DURING_CHUNK" == "1" ]] && ap_ping_s="$(ping_brief "$cdir/ping_under_load_to_AP.txt" 2>/dev/null || echo "avg=NA loss=NA")"
  [[ "$PING_LOAD_TO_SERVER" == "1" ]] && srv_ping_s="$(ping_brief "$cdir/ping_under_load_to_server.txt" 2>/dev/null || echo "avg=NA loss=NA")"

  roam_note=""
  if [[ -n "${b2:-}" && -n "${prev_bssid:-}" && "${b2,,}" != "${prev_bssid,,}" ]]; then
    roam_note="ROAM(prev=$prev_bssid -> now=$b2)"
    log_event "roam" "prev=$prev_bssid now=$b2"
  fi
  prev_bssid="$b2"

  if [[ "$chunk_valid" == "1" ]]; then
    chunks_valid=$((chunks_valid+1))
  else
    chunks_invalid=$((chunks_invalid+1))
    log_event "chunk_invalid" "$chunk_name reasons=$reasons"
  fi

  chunk_result_line "$chunk_name" "$chunk_valid" "$reasons" "$roam_note" "$ip_s" "$ap_ping_s" "$srv_ping_s" "$b2"
  echo "================================"
  echo

  sleep "$GAP_SECONDS"
done

# -----------------------------
# Teardown background ping
# -----------------------------
if [[ -n "${BG_PING_PID:-}" ]]; then
  wait "$BG_PING_PID" 2>/dev/null || true
fi

# -----------------------------
# Summary
# -----------------------------
CUR_INFO_POST="$(iw dev "$IFACE" link 2>/dev/null || true)"
CUR_SSID_POST="$(extract_ssid_from_iwlink <<<"$CUR_INFO_POST" || true)"
CUR_BSSID_POST="$(extract_bssid_from_iwlink <<<"$CUR_INFO_POST" || true)"
CUR_AP_POST="$(map_bssid_to_ap "$CUR_BSSID_POST")"

{
  echo "run_id=$RUN_ID"
  echo "finished_utc=$(iso_utc)"
  echo "campaign=$CAMPAIGN band=$BAND position=$POSITION preset=$PRESET profile=$PROFILE"
  echo "ssid_expected=$SSID ssid_post=${CUR_SSID_POST:-}"
  echo "bssid_lock=$BSSID_LOCK bssid_post=${CUR_BSSID_POST:-} ap_post=$CUR_AP_POST"
  echo "total_seconds=$TOTAL_SECONDS"
  echo "chunk_seconds=$CHUNK_SECONDS"
  echo "gap_seconds=$GAP_SECONDS"
  echo "mode=$MODE parallel=$PARALLEL udp_rate=$UDP_RATE"
  echo "chunks_total=$chunk_idx"
  echo "chunks_valid=$chunks_valid"
  echo "chunks_invalid=$chunks_invalid"
  echo "background_ping_file=$BG_PING_FILE"
  echo "chunk_index=$CHUNK_INDEX"
  echo "event_log=$EVENT_LOG"
} > "$SUMMARY"

trap - INT TERM

echo
echo "== DONE =="
echo "Finished UTC : $(iso_utc)"
echo "Run ID       : $RUN_ID"
echo "Run dir      : $RUN_DIR"
echo "Chunks       : total=$chunk_idx valid=$chunks_valid invalid=$chunks_invalid"
echo "Ping TS      : $BG_PING_FILE"
echo "Chunk index  : $CHUNK_INDEX"
echo "Events       : $EVENT_LOG"
echo "Summary      : $SUMMARY"

done