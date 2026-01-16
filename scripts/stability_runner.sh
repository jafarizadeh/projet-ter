#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# stability_runner.sh — Long-run stability experiment (T8)
#
# Goal
#   Run a long-duration stability test (hours) for a fixed AP/band/point and
#   produce thesis-ready, time-resolved artifacts:
#     - chunked throughput (iperf3 JSON per chunk)
#     - continuous RTT baseline to server (ping -D for entire run)
#     - optional RTT-under-load during each chunk (to AP and/or server)
#     - periodic PHY/MAC snapshots (iw link + station dump)
#     - event log + per-chunk QC flags (chunk_valid + reasons)
#
# Reads (inputs)
#   - Active Wi-Fi connection on IFACE to the target SSID (and optional BSSID lock).
#   - Network endpoints:
#       AP_IP      : AP management IP (used for optional ping-under-load-to-AP)
#       SERVER_IP  : iperf3 server + baseline RTT destination
#       IPERF_PORT : iperf3 port (default 5201)
#   - Optional env-file via --env-file for per-AP/per-band defaults.
#
# Writes (outputs)
#   Raw run directory (never modifies other runs):
#     $PROJ_ROOT/data/raw/$SCENARIO/$AP_NAME/$BAND/$POINT/<RUN_ID>/
#       00_meta.txt              (parameters + provenance)
#       01_versions.txt          (tool versions)
#       02_iw_reg_get.txt        (regulatory domain snapshot)
#       03_link_start.txt        (iw link + iface info at start)
#       04_station_start.txt     (iw station dump at start)
#       timeseries/
#         rtt_server_ping.txt    (baseline RTT time series for the whole run)
#         chunk_index.tsv        (one row per chunk: times, file paths, qc)
#         chunks/chunk_0001/
#           meta.txt
#           iperf.json (+ iperf_err.txt)
#           ping_under_load_to_AP.txt        (optional)
#           ping_under_load_to_server.txt    (optional)
#           link_before.txt / station_before.txt (optional snapshots)
#           link_after.txt  / station_after.txt  (optional snapshots)
#           qc_flags.txt     (chunk_valid=0|1 + reasons)
#       90_event_log.txt         (disconnect / SSID/BSSID mismatch / chunk_invalid)
#       99_summary.txt           (run-level totals and key pointers)
#
# How it works
#   1) Verifies the client is connected to the expected SSID (and BSSID if set).
#   2) Starts a background ping (-D) to SERVER_IP for TOTAL_SECONDS (baseline RTT).
#   3) Repeats chunk loop until TOTAL_SECONDS elapses:
#        - optional SSID/BSSID re-check
#        - optional PHY/MAC snapshots (iw link + station dump)
#        - runs iperf3 for CHUNK_SECONDS (tcp or udp)
#        - concurrently runs optional ping-under-load during the chunk
#        - writes per-chunk QC flags and appends to chunk_index.tsv
#        - sleeps GAP_SECONDS between chunks
#   4) Stops background ping, writes final summary.
#
# Run (CLI)
#   ./stability_runner.sh --ssid <SSID> --iface <iface> --ap-ip <AP_IP> --server-ip <SERVER_IP> \
#     [--scenario <name>] [--ap <ap_name>] [--band <band>] [--point <point>] \
#     [--bssid <BSSID>] [--iperf-port 5201] \
#     [--total-seconds 7200] [--chunk-seconds 120] [--gap-seconds 5] \
#     [--mode tcp|udp] [--parallel 4] [--udp-rate 300M] \
#     [--ping-bg-interval 1] [--ping-load-interval 0.2] \
#     [--ping-load-to-server 0|1] [--ping-to-ap 0|1] \
#     [--err-mode WARN|FAIL]
#
#   Example (2 hours, TCP, RTT-under-load enabled):
#     ./stability_runner.sh --ssid MyWiFi --iface wlp0s20f3 --ap-ip 192.168.1.1 --server-ip 192.168.1.10 \
#       --scenario single-ap --ap ap1 --band 5g --point near \
#       --total-seconds 7200 --chunk-seconds 120 --parallel 4 \
#       --ping-to-ap 1 --ping-load-to-server 1 --err-mode WARN
#
# Run (env-file)
#   Typical env keys (example):
#     PROJ_ROOT=...
#     SCENARIO_DEFAULT=single-ap
#     AP_NAME_DEFAULT=ap1
#     BAND=5g
#     POINT=near
#     SSID_DEFAULT=MyWiFi
#     IFACE_DEFAULT=wlp0s20f3
#     AP_IP_DEFAULT=192.168.1.1
#     SERVER_IP_DEFAULT=192.168.1.10
#     IPERF_PORT_DEFAULT=5201
#
#   Command:
#     ./stability_runner.sh --env-file ./env/ap1_5g.env \
#       --total-seconds 10800 --chunk-seconds 180 --parallel 4
#
# Parameter precedence
#   CLI flags > env-file values > existing environment > script defaults
#
# Notes / safety
#   - Read-only with respect to other raw runs (creates a new <RUN_ID> folder only).
#   - ping intervals < 0.2s usually require root; script may clamp intervals otherwise.
#   - In ERR_MODE=WARN the run continues and records invalid chunks; ERR_MODE=FAIL stops early.
# ============================================================


die(){ echo "ERROR: $*" >&2; exit 2; }
need_cmd(){ command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }

iso_utc(){ date -u --iso-8601=seconds 2>/dev/null || date -u +"%Y-%m-%dT%H:%M:%SZ"; }
ts_utc(){ date -u +"%Y%m%dT%H%M%SZ"; }

# -----------------------------
# Defaults (may be overridden by env/CLI)
# -----------------------------
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT_DEFAULT="$(cd -- "$SCRIPT_DIR/.." && pwd)"

PROJ_ROOT="${PROJ_ROOT:-$PROJ_ROOT_DEFAULT}"

ENV_FILE=""

SCENARIO="${SCENARIO:-${SCENARIO_DEFAULT:-single-ap}}"
AP_NAME="${AP_NAME:-${AP_NAME_DEFAULT:-ap}}"
BAND="${BAND:-5g}"
POINT="${POINT:-near}"

SSID="${SSID:-${SSID_DEFAULT:-}}"
BSSID="${BSSID:-${BSSID_DEFAULT:-}}"          # optional lock
IFACE="${IFACE:-${IFACE_DEFAULT:-wlan0}}"

AP_IP="${AP_IP:-${AP_GW_IP:-${AP_MGMT_IP:-${AP_IP_DEFAULT:-}}}}"
SERVER_IP="${SERVER_IP:-${IPERF_SERVER_IP:-${SERVER_HOST_IP:-${SERVER_IP_DEFAULT:-}}}}"
IPERF_PORT="${IPERF_PORT:-${IPERF_PORT_DEFAULT:-5201}}"

TAG="${TAG:-STABILITY}"

TOTAL_SECONDS="${TOTAL_SECONDS:-7200}"         # 2h default
CHUNK_SECONDS="${CHUNK_SECONDS:-120}"          # 60–300 typical
GAP_SECONDS="${GAP_SECONDS:-5}"

MODE="${MODE:-tcp}"                            # tcp|udp
PARALLEL="${PARALLEL:-4}"                      # tcp streams per chunk
UDP_RATE="${UDP_RATE:-300M}"                   # udp only

# Continuous RTT stream (baseline E2E)
PING_BG_INTERVAL="${PING_BG_INTERVAL:-1}"      # seconds
PING_ECHO_TIMEOUT="${PING_ECHO_TIMEOUT:-1}"    # per-echo timeout (-W)

# Under-load RTT during each chunk
PING_LOAD_INTERVAL="${PING_LOAD_INTERVAL:-0.2}" # seconds
PING_LOAD_TO_SERVER="${PING_LOAD_TO_SERVER:-1}"
PING_TO_AP_DURING_CHUNK="${PING_TO_AP_DURING_CHUNK:-1}"

# Snapshots/checks
SNAPSHOT_EVERY_CHUNKS="${SNAPSHOT_EVERY_CHUNKS:-1}"
CHECK_SSID_EVERY_CHUNKS="${CHECK_SSID_EVERY_CHUNKS:-1}"

# Behavior
ERR_MODE="${ERR_MODE:-WARN}"                   # WARN|FAIL
DRY_RUN="${DRY_RUN:-0}"

usage(){
  cat <<EOF
Usage:
  $0 --env-file <file> [options]
  or
  $0 --ssid <SSID> --iface <iface> --ap-ip <AP_ip> --server-ip <server_ip> [options]

Core:
  --env-file <file>
  --proj-root <path>        default: $PROJ_ROOT
  --scenario <name>         default: $SCENARIO
  --ap <ap_name>            default: $AP_NAME
  --band <band>             default: $BAND
  --point <point>           default: $POINT

Wi-Fi / endpoints:
  --ssid <SSID>             required unless in env
  --bssid <BSSID>           optional lock
  --iface <iface>           default: $IFACE
  --ap-ip <ip>              required unless in env
  --server-ip <ip>          required unless in env
  --iperf-port <port>       default: $IPERF_PORT

Duration:
  --total-seconds <sec>     default: $TOTAL_SECONDS
  --chunk-seconds <sec>     default: $CHUNK_SECONDS
  --gap-seconds <sec>       default: $GAP_SECONDS

Mode:
  --mode <tcp|udp>          default: $MODE
  --parallel <P>            default: $PARALLEL   (tcp)
  --udp-rate <rate>         default: $UDP_RATE   (udp)

Pings:
  --ping-bg-interval <sec>  default: $PING_BG_INTERVAL
  --ping-echo-timeout <sec> default: $PING_ECHO_TIMEOUT
  --ping-load-interval <sec>default: $PING_LOAD_INTERVAL
  --ping-load-to-server <0|1> default: $PING_LOAD_TO_SERVER
  --ping-to-ap <0|1>        default: $PING_TO_AP_DURING_CHUNK

Other:
  --tag <TAG>               default: $TAG
  --snapshot-every-chunks <N> default: $SNAPSHOT_EVERY_CHUNKS (0 disables)
  --check-ssid-every-chunks <N> default: $CHECK_SSID_EVERY_CHUNKS (0 disables)
  --err-mode <WARN|FAIL>    default: $ERR_MODE
  --dry-run <0|1>           default: $DRY_RUN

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
  # ping typically requires root for very small intervals; clamp to 0.2 if not root
  if [[ "$(id -u)" -ne 0 ]]; then
    if awk "BEGIN{exit !($requested+0 < 0.2)}"; then
      effective="0.2"
    fi
  fi
  echo "$effective"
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
  raise SystemExit(0)
except Exception:
  raise SystemExit(1)
PY
    return $?
  fi
  # fallback heuristic
  grep -q '"end"' "$f" 2>/dev/null
}

ping_summary_present(){
  local f="$1"
  grep -q "packets transmitted" "$f" 2>/dev/null && grep -q "packet loss" "$f" 2>/dev/null
}
ping_rtt_present(){
  local f="$1"
  grep -q "rtt min/avg/max" "$f" 2>/dev/null || grep -q "round-trip" "$f" 2>/dev/null
}

extract_ssid_from_iwlink(){
  awk -F': ' '/SSID:/{print $2; exit}'
}
extract_bssid_from_iwlink(){
  awk '/Connected to/{print $3; exit}'
}

log_event(){
  local event="$1" msg="$2"
  echo -e "$(iso_utc)\t$event\t$msg" >> "$EVENT_LOG"
}

maybe_run(){
  # Usage: maybe_run <outfile> <command...>
  local out="$1"; shift
  {
    echo "### CMD: $*"
    "$@"
    echo "### RC=$?"
  } >"$out" 2>&1 || true
}

# -----------------------------
# Parse CLI
# -----------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env-file) ENV_FILE="$2"; shift 2;;
    --proj-root) PROJ_ROOT="$2"; shift 2;;

    --scenario) SCENARIO="$2"; shift 2;;
    --ap) AP_NAME="$2"; shift 2;;
    --band) BAND="$2"; shift 2;;
    --point) POINT="$2"; shift 2;;

    --ssid) SSID="$2"; shift 2;;
    --bssid) BSSID="$2"; shift 2;;
    --iface) IFACE="$2"; shift 2;;

    --ap-ip) AP_IP="$2"; shift 2;;
    --server-ip) SERVER_IP="$2"; shift 2;;
    --iperf-port) IPERF_PORT="$2"; shift 2;;

    --tag) TAG="$2"; shift 2;;

    --total-seconds) TOTAL_SECONDS="$2"; shift 2;;
    --chunk-seconds) CHUNK_SECONDS="$2"; shift 2;;
    --gap-seconds) GAP_SECONDS="$2"; shift 2;;

    --mode) MODE="$2"; shift 2;;
    --parallel) PARALLEL="$2"; shift 2;;
    --udp-rate) UDP_RATE="$2"; shift 2;;

    --ping-bg-interval) PING_BG_INTERVAL="$2"; shift 2;;
    --ping-echo-timeout) PING_ECHO_TIMEOUT="$2"; shift 2;;
    --ping-load-interval) PING_LOAD_INTERVAL="$2"; shift 2;;
    --ping-load-to-server) PING_LOAD_TO_SERVER="$2"; shift 2;;
    --ping-to-ap) PING_TO_AP_DURING_CHUNK="$2"; shift 2;;

    --snapshot-every-chunks) SNAPSHOT_EVERY_CHUNKS="$2"; shift 2;;
    --check-ssid-every-chunks) CHECK_SSID_EVERY_CHUNKS="$2"; shift 2;;

    --err-mode) ERR_MODE="$2"; shift 2;;
    --dry-run) DRY_RUN="$2"; shift 2;;

    -h|--help) usage; exit 0;;
    *) die "Unknown arg: $1";;
  esac
done

# -----------------------------
# Load env-file with proper precedence (CLI > env)
# -----------------------------
if [[ -z "${ENV_FILE:-}" ]]; then
  if [[ -n "${AP_NAME:-}" && -n "${BAND:-}" ]]; then
    ENV_FILE="$PROJ_ROOT/env/generated/${AP_NAME}_${BAND}.env"
  fi
fi

# If still empty, require explicit env-file (when ap/band not known from CLI)
[[ -n "${ENV_FILE:-}" ]] || die "No --env-file provided and auto-pick not possible. Provide --env-file or pass --ap and --band."

if [[ -n "${ENV_FILE:-}" ]]; then
  [[ -f "$ENV_FILE" ]] || die "env-file not found: $ENV_FILE"

  # Snapshot CLI values
  _cli_PROJ_ROOT="${PROJ_ROOT:-}"
  _cli_SCENARIO="${SCENARIO:-}"
  _cli_AP_NAME="${AP_NAME:-}"
  _cli_BAND="${BAND:-}"
  _cli_POINT="${POINT:-}"

  _cli_SSID="${SSID:-}"
  _cli_BSSID="${BSSID:-}"
  _cli_IFACE="${IFACE:-}"
  _cli_AP_IP="${AP_IP:-}"
  _cli_SERVER_IP="${SERVER_IP:-}"
  _cli_IPERF_PORT="${IPERF_PORT:-}"

  _cli_TAG="${TAG:-}"
  _cli_TOTAL_SECONDS="${TOTAL_SECONDS:-}"
  _cli_CHUNK_SECONDS="${CHUNK_SECONDS:-}"
  _cli_GAP_SECONDS="${GAP_SECONDS:-}"
  _cli_MODE="${MODE:-}"
  _cli_PARALLEL="${PARALLEL:-}"
  _cli_UDP_RATE="${UDP_RATE:-}"

  _cli_PING_BG_INTERVAL="${PING_BG_INTERVAL:-}"
  _cli_PING_ECHO_TIMEOUT="${PING_ECHO_TIMEOUT:-}"
  _cli_PING_LOAD_INTERVAL="${PING_LOAD_INTERVAL:-}"
  _cli_PING_LOAD_TO_SERVER="${PING_LOAD_TO_SERVER:-}"
  _cli_PING_TO_AP="${PING_TO_AP_DURING_CHUNK:-}"

  _cli_SNAPSHOT_EVERY="${SNAPSHOT_EVERY_CHUNKS:-}"
  _cli_CHECK_SSID_EVERY="${CHECK_SSID_EVERY_CHUNKS:-}"
  _cli_ERR_MODE="${ERR_MODE:-}"
  _cli_DRY_RUN="${DRY_RUN:-}"

  # shellcheck disable=SC1090
  set -a; source "$ENV_FILE"; set +a

  PROJ_ROOT="${_cli_PROJ_ROOT:-${PROJ_ROOT:-$PROJ_ROOT_DEFAULT}}"

  SCENARIO="${_cli_SCENARIO:-${SCENARIO:-${SCENARIO_DEFAULT:-single-ap}}}"
  AP_NAME="${_cli_AP_NAME:-${AP_NAME:-${AP_NAME_DEFAULT:-ap}}}"
  BAND="${_cli_BAND:-${BAND:-5g}}"
  POINT="${_cli_POINT:-${POINT:-near}}"

  SSID="${_cli_SSID:-${SSID:-${SSID_DEFAULT:-}}}"
  BSSID="${_cli_BSSID:-${BSSID:-${BSSID_DEFAULT:-}}}"
  IFACE="${_cli_IFACE:-${IFACE:-${IFACE_DEFAULT:-wlan0}}}"

  AP_IP="${_cli_AP_IP:-${AP_IP:-${AP_GW_IP:-${AP_MGMT_IP:-${AP_IP_DEFAULT:-}}}}}"
  SERVER_IP="${_cli_SERVER_IP:-${SERVER_IP:-${IPERF_SERVER_IP:-${SERVER_HOST_IP:-${SERVER_IP_DEFAULT:-}}}}}"
  IPERF_PORT="${_cli_IPERF_PORT:-${IPERF_PORT:-${IPERF_PORT_DEFAULT:-5201}}}"

  TAG="${_cli_TAG:-${TAG:-STABILITY}}"
  TOTAL_SECONDS="${_cli_TOTAL_SECONDS:-${TOTAL_SECONDS:-7200}}"
  CHUNK_SECONDS="${_cli_CHUNK_SECONDS:-${CHUNK_SECONDS:-120}}"
  GAP_SECONDS="${_cli_GAP_SECONDS:-${GAP_SECONDS:-5}}"
  MODE="${_cli_MODE:-${MODE:-tcp}}"
  PARALLEL="${_cli_PARALLEL:-${PARALLEL:-4}}"
  UDP_RATE="${_cli_UDP_RATE:-${UDP_RATE:-300M}}"

  PING_BG_INTERVAL="${_cli_PING_BG_INTERVAL:-${PING_BG_INTERVAL:-1}}"
  PING_ECHO_TIMEOUT="${_cli_PING_ECHO_TIMEOUT:-${PING_ECHO_TIMEOUT:-1}}"
  PING_LOAD_INTERVAL="${_cli_PING_LOAD_INTERVAL:-${PING_LOAD_INTERVAL:-0.2}}"
  PING_LOAD_TO_SERVER="${_cli_PING_LOAD_TO_SERVER:-${PING_LOAD_TO_SERVER:-1}}"
  PING_TO_AP_DURING_CHUNK="${_cli_PING_TO_AP:-${PING_TO_AP_DURING_CHUNK:-1}}"

  SNAPSHOT_EVERY_CHUNKS="${_cli_SNAPSHOT_EVERY:-${SNAPSHOT_EVERY_CHUNKS:-1}}"
  CHECK_SSID_EVERY_CHUNKS="${_cli_CHECK_SSID_EVERY:-${CHECK_SSID_EVERY_CHUNKS:-1}}"
  ERR_MODE="${_cli_ERR_MODE:-${ERR_MODE:-WARN}}"
  DRY_RUN="${_cli_DRY_RUN:-${DRY_RUN:-0}}"
fi

# Normalize PROJ_ROOT
PROJ_ROOT="$(cd -- "$PROJ_ROOT" && pwd)"

# -----------------------------
# Validate prereqs
# -----------------------------
need_cmd iw; need_cmd ping; need_cmd iperf3; need_cmd ip; need_cmd date; need_cmd awk; need_cmd sed; need_cmd grep; need_cmd mkdir; need_cmd find; need_cmd sort; need_cmd id
command -v timeout >/dev/null 2>&1 || true
command -v nmcli  >/dev/null 2>&1 || true
command -v git    >/dev/null 2>&1 || true
command -v python3 >/dev/null 2>&1 || true

MODE="${MODE,,}"
[[ "$MODE" == "tcp" || "$MODE" == "udp" ]] || die "--mode must be tcp|udp"
[[ "$ERR_MODE" == "WARN" || "$ERR_MODE" == "FAIL" ]] || die "--err-mode must be WARN or FAIL"

[[ -n "${SSID:-}" ]] || die "SSID is required (use --ssid or env-file)"
[[ -n "${AP_IP:-}" ]] || die "AP_IP is required (use --ap-ip or env-file)"
[[ -n "${SERVER_IP:-}" ]] || die "SERVER_IP is required (use --server-ip or env-file)"
[[ -n "${IFACE:-}" ]] || die "IFACE is required"

if [[ "$MODE" == "udp" ]]; then
  [[ -n "${UDP_RATE:-}" && "$UDP_RATE" != "0" ]] || die "--udp-rate is required when --mode udp"
fi

PING_LOAD_INTERVAL_EFFECTIVE="$(clamp_ping_interval "$PING_LOAD_INTERVAL")"
PING_BG_INTERVAL_EFFECTIVE="$(clamp_ping_interval "$PING_BG_INTERVAL")"

if [[ "$PING_LOAD_INTERVAL_EFFECTIVE" != "$PING_LOAD_INTERVAL" ]]; then
  fail_or_warn "ping-load-interval $PING_LOAD_INTERVAL clamped to $PING_LOAD_INTERVAL_EFFECTIVE (need root for <0.2s)"
fi
if [[ "$PING_BG_INTERVAL_EFFECTIVE" != "$PING_BG_INTERVAL" ]]; then
  fail_or_warn "ping-bg-interval $PING_BG_INTERVAL clamped to $PING_BG_INTERVAL_EFFECTIVE (need root for <0.2s)"
fi

# -----------------------------
# Output dirs (canonical)
# -----------------------------
BASE_OUT="$PROJ_ROOT/data/raw/$SCENARIO/$AP_NAME/$BAND/$POINT"
RUN_ID="stability_${TAG}_$(ts_utc)"
RUN_DIR="$BASE_OUT/$RUN_ID"
TS_DIR="$RUN_DIR/timeseries"
CH_DIR="$TS_DIR/chunks"

mkdir -p "$CH_DIR"

EVENT_LOG="$RUN_DIR/90_event_log.txt"
SUMMARY="$RUN_DIR/99_summary.txt"
CHUNK_INDEX="$TS_DIR/chunk_index.tsv"

# -----------------------------
# Sanity check connection
# -----------------------------
CUR_INFO="$(iw dev "$IFACE" link 2>/dev/null || true)"
CUR_SSID="$(extract_ssid_from_iwlink <<<"$CUR_INFO" || true)"
CUR_BSSID="$(extract_bssid_from_iwlink <<<"$CUR_INFO" || true)"

if [[ "${CUR_SSID:-}" != "$SSID" ]]; then
  die "Not connected to SSID=$SSID (current: ${CUR_SSID:-none})"
fi
if [[ -n "${BSSID:-}" && "${CUR_BSSID,,}" != "${BSSID,,}" ]]; then
  die "Connected BSSID mismatch (current: ${CUR_BSSID:-none}, expected: $BSSID)"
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
  echo "scenario=$SCENARIO ap=$AP_NAME band=$BAND point=$POINT"
  echo "ssid=$SSID bssid_expected=$BSSID iface=$IFACE"
  echo "ap_ip=$AP_IP server_ip=$SERVER_IP iperf_port=$IPERF_PORT"
  echo "tag=$TAG"
  echo "total_seconds=$TOTAL_SECONDS chunk_seconds=$CHUNK_SECONDS gap_seconds=$GAP_SECONDS"
  echo "mode=$MODE parallel=$PARALLEL udp_rate=$UDP_RATE"
  echo "ping_bg_interval_requested=$PING_BG_INTERVAL ping_bg_interval_effective=$PING_BG_INTERVAL_EFFECTIVE"
  echo "ping_load_interval_requested=$PING_LOAD_INTERVAL ping_load_interval_effective=$PING_LOAD_INTERVAL_EFFECTIVE"
  echo "ping_echo_timeout=$PING_ECHO_TIMEOUT"
  echo "ping_load_to_server=$PING_LOAD_TO_SERVER ping_to_ap=$PING_TO_AP_DURING_CHUNK"
  echo "snapshot_every_chunks=$SNAPSHOT_EVERY_CHUNKS check_ssid_every_chunks=$CHECK_SSID_EVERY_CHUNKS"
  echo "err_mode=$ERR_MODE dry_run=$DRY_RUN"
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
  echo -e "created_utc\t$(iso_utc)"
  echo -e "note\tevents include disconnect/ssid_mismatch/bssid_mismatch/chunk_invalid"
} > "$EVENT_LOG"

echo -e "chunk\tchunk_start_utc\tchunk_end_utc\tiperf_json\tping_ap\tping_server\tchunk_valid\tvalid_reasons" > "$CHUNK_INDEX"

# -----------------------------
# Background ping to server (entire run)
# -----------------------------
BG_PING_FILE="$TS_DIR/rtt_server_ping.txt"
BG_PING_PID=""

mkdir -p "$TS_DIR"

if [[ "$DRY_RUN" == "1" ]]; then
  echo "DRY_RUN: would start background ping to $SERVER_IP" > "$BG_PING_FILE"
else
  ( ping -D -i "$PING_BG_INTERVAL_EFFECTIVE" -W "$PING_ECHO_TIMEOUT" -w "$TOTAL_SECONDS" "$SERVER_IP" \
      > "$BG_PING_FILE" 2>&1 || true ) &
  BG_PING_PID=$!
fi

# -----------------------------
# Per-chunk QC function
# -----------------------------
qc_chunk(){
  local cdir="$1"
  local reasons=()
  local valid="1"

  if [[ ! -s "$cdir/iperf.json" ]]; then
    reasons+=("iperf_missing")
    valid="0"
  else
    if ! json_valid "$cdir/iperf.json"; then
      reasons+=("iperf_json_invalid")
      valid="0"
    fi
  fi

  if [[ "$PING_TO_AP_DURING_CHUNK" == "1" ]]; then
    if [[ -s "$cdir/ping_under_load_to_AP.txt" ]]; then
      ping_summary_present "$cdir/ping_under_load_to_AP.txt" || { reasons+=("ping_ap_no_summary"); valid="0"; }
      ping_rtt_present "$cdir/ping_under_load_to_AP.txt"     || { reasons+=("ping_ap_no_rtt"); valid="0"; }
    else
      reasons+=("ping_ap_missing")
      valid="0"
    fi
  fi

  if [[ "$PING_LOAD_TO_SERVER" == "1" ]]; then
    if [[ -s "$cdir/ping_under_load_to_server.txt" ]]; then
      ping_summary_present "$cdir/ping_under_load_to_server.txt" || { reasons+=("ping_srv_no_summary"); valid="0"; }
      ping_rtt_present "$cdir/ping_under_load_to_server.txt"     || { reasons+=("ping_srv_no_rtt"); valid="0"; }
    else
      reasons+=("ping_srv_missing")
      valid="0"
    fi
  fi

  if [[ -s "$cdir/link_after.txt" ]]; then
    if grep -q "Not connected" "$cdir/link_after.txt" 2>/dev/null; then
      reasons+=("wifi_disconnected")
      valid="0"
    fi
  fi

  local reason_str="OK"
  if [[ "${#reasons[@]}" -gt 0 ]]; then
    reason_str="$(IFS=,; echo "${reasons[*]}")"
  fi
  echo "$valid|$reason_str"
}

echo
echo "== STABILITY RUN =="
echo "Run dir    : $RUN_DIR"
echo "Total (s)  : $TOTAL_SECONDS"
echo "Chunk (s)  : $CHUNK_SECONDS"
echo "Mode       : $MODE"
echo "Start UTC  : $(iso_utc)"
echo

# -----------------------------
# Chunk loop
# -----------------------------
start_epoch="$(date -u +%s)"
end_epoch=$((start_epoch + TOTAL_SECONDS))

chunk_idx=0
chunks_valid=0
chunks_invalid=0

while true; do
  now="$(date -u +%s)"
  [[ "$now" -lt "$end_epoch" ]] || break

  chunk_idx=$((chunk_idx+1))
  chunk_name="$(printf "chunk_%04d" "$chunk_idx")"
  cdir="$CH_DIR/$chunk_name"
  mkdir -p "$cdir"

  chunk_start_utc="$(iso_utc)"

  {
    echo "chunk=$chunk_name"
    echo "chunk_start_utc=$chunk_start_utc"
    echo "epoch_start=$now"
    echo "seconds_remaining=$((end_epoch - now))"
  } > "$cdir/meta.txt" 2>&1

  # Periodic SSID/BSSID checks (every N chunks if N>0)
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
    if [[ -n "$BSSID" && "${bssid_now,,}" != "${BSSID,,}" ]]; then
      log_event "bssid_mismatch" "expected=$BSSID got=${bssid_now:-none}"
      fail_or_warn "BSSID mismatch detected during stability run"
    fi
  fi

  # Snapshots before (every N chunks if N>0)
  if [[ "$SNAPSHOT_EVERY_CHUNKS" -gt 0 ]] && (( (chunk_idx - 1) % SNAPSHOT_EVERY_CHUNKS == 0 )); then
    maybe_run "$cdir/link_before.txt" iw dev "$IFACE" link
    maybe_run "$cdir/station_before.txt" iw dev "$IFACE" station dump
  fi

  iperf_pid=""
  ping_ap_pid=""
  ping_srv_pid=""

  if [[ "$DRY_RUN" == "1" ]]; then
    echo "DRY_RUN: would run chunk $chunk_name" > "$cdir/iperf.json"
    : > "$cdir/iperf_err.txt"
    [[ "$PING_TO_AP_DURING_CHUNK" == "1" ]] && echo "DRY_RUN" > "$cdir/ping_under_load_to_AP.txt"
    [[ "$PING_LOAD_TO_SERVER" == "1" ]] && echo "DRY_RUN" > "$cdir/ping_under_load_to_server.txt"
  else
    # iperf3 chunk
    (
      if command -v timeout >/dev/null 2>&1; then
        if [[ "$MODE" == "tcp" ]]; then
          timeout $((CHUNK_SECONDS + 10)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$CHUNK_SECONDS" -P "$PARALLEL" --json \
            > "$cdir/iperf.json" 2> "$cdir/iperf_err.txt" || true
        else
          timeout $((CHUNK_SECONDS + 10)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$UDP_RATE" -t "$CHUNK_SECONDS" --json \
            > "$cdir/iperf.json" 2> "$cdir/iperf_err.txt" || true
        fi
      else
        if [[ "$MODE" == "tcp" ]]; then
          iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$CHUNK_SECONDS" -P "$PARALLEL" --json \
            > "$cdir/iperf.json" 2> "$cdir/iperf_err.txt" || true
        else
          iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$UDP_RATE" -t "$CHUNK_SECONDS" --json \
            > "$cdir/iperf.json" 2> "$cdir/iperf_err.txt" || true
        fi
      fi
    ) &
    iperf_pid=$!

    # Ping to AP during chunk
    if [[ "$PING_TO_AP_DURING_CHUNK" == "1" ]]; then
      (
        if command -v timeout >/dev/null 2>&1; then
          timeout $((CHUNK_SECONDS + 10)) ping -D -i "$PING_LOAD_INTERVAL_EFFECTIVE" -W "$PING_ECHO_TIMEOUT" -w "$CHUNK_SECONDS" "$AP_IP" \
            > "$cdir/ping_under_load_to_AP.txt" 2>&1 || true
        else
          ping -D -i "$PING_LOAD_INTERVAL_EFFECTIVE" -W "$PING_ECHO_TIMEOUT" -w "$CHUNK_SECONDS" "$AP_IP" \
            > "$cdir/ping_under_load_to_AP.txt" 2>&1 || true
        fi
      ) &
      ping_ap_pid=$!
    fi

    # Ping to server during chunk
    if [[ "$PING_LOAD_TO_SERVER" == "1" ]]; then
      (
        if command -v timeout >/dev/null 2>&1; then
          timeout $((CHUNK_SECONDS + 10)) ping -D -i "$PING_LOAD_INTERVAL_EFFECTIVE" -W "$PING_ECHO_TIMEOUT" -w "$CHUNK_SECONDS" "$SERVER_IP" \
            > "$cdir/ping_under_load_to_server.txt" 2>&1 || true
        else
          ping -D -i "$PING_LOAD_INTERVAL_EFFECTIVE" -W "$PING_ECHO_TIMEOUT" -w "$CHUNK_SECONDS" "$SERVER_IP" \
            > "$cdir/ping_under_load_to_server.txt" 2>&1 || true
        fi
      ) &
      ping_srv_pid=$!
    fi

    # wait all
    wait "$iperf_pid" 2>/dev/null || true
    [[ -n "${ping_ap_pid:-}" ]] && wait "$ping_ap_pid" 2>/dev/null || true
    [[ -n "${ping_srv_pid:-}" ]] && wait "$ping_srv_pid" 2>/dev/null || true
  fi

  # Snapshots after (every N chunks if N>0)
  if [[ "$SNAPSHOT_EVERY_CHUNKS" -gt 0 ]] && (( (chunk_idx - 1) % SNAPSHOT_EVERY_CHUNKS == 0 )); then
    maybe_run "$cdir/link_after.txt" iw dev "$IFACE" link
    maybe_run "$cdir/station_after.txt" iw dev "$IFACE" station dump
  fi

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

  if [[ "$chunk_valid" == "1" ]]; then
    chunks_valid=$((chunks_valid+1))
    echo "[$chunk_name] valid=1"
  else
    chunks_invalid=$((chunks_invalid+1))
    log_event "chunk_invalid" "$chunk_name reasons=$reasons"
    echo "[$chunk_name] valid=0 reasons=$reasons"
  fi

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
{
  echo "run_id=$RUN_ID"
  echo "finished_utc=$(iso_utc)"
  echo "scenario=$SCENARIO ap=$AP_NAME band=$BAND point=$POINT"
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

echo
echo "== DONE =="
echo "Run ID       : $RUN_ID"
echo "Run dir      : $RUN_DIR"
echo "Chunks       : total=$chunk_idx valid=$chunks_valid invalid=$chunks_invalid"
echo "Ping TS      : $BG_PING_FILE"
echo "Chunk index  : $CHUNK_INDEX"
echo "Events       : $EVENT_LOG"
echo "Summary      : $SUMMARY"
