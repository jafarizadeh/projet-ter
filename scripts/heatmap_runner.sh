#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# heatmap_runner.sh — Spatial coverage campaign (T6)
#
# Goal
#   Run a repeatable “spatial sweep” for one fixed (scenario, AP, band, point).
#   You provide a grid/list of positions; at each position the script triggers
#   N raw runs via your collector and records an audit-grade mapping table.
#
# Reads (inputs)
#   - positions.csv with headers:
#       position_id,x,y
#     Optional:
#       label,notes
#   - Runtime parameters from CLI flags and/or an env file (--env-file).
#
# Writes (outputs)
#   Heatmap campaign folder (group_id = one campaign instance):
#     $PROJ_ROOT/result/heatmap/$SCENARIO/$AP_NAME/$BAND/$POINT/<group_id>/
#       manifest.json        (provenance + parameters)
#       positions.csv        (copy of input positions file)
#       runs_map.tsv         (row-per-run mapping: position -> tag -> exit code)
#       runner_log.txt       (operator log)
#
#   Raw run outputs (written by the collector, not modified here):
#     $PROJ_ROOT/data/raw/$SCENARIO/$AP_NAME/$BAND/$POINT/<run_id>/
#
# How it works
#   - Normalizes/validates positions.csv (skips incomplete rows).
#   - Optionally prompts you before each position (move the client, then ENTER).
#   - For each position it triggers RUNS_PER_POSITION collector calls, each with
#     a unique tag that encodes (group_id, position_id, run_index).
#   - Never edits raw data; it only orchestrates collection and writes mapping.
#
# Run (CLI)
#   ./heatmap_runner.sh --positions <positions.csv> \
#     --scenario <name> --ap <ap_name> --band <band> --point <point> \
#     --ssid <ssid> --iface <iface> --ap-ip <ap_mgmt_ip> --server-ip <server_ip> \
#     [--bssid <bssid>] [--iperf-port <port>] \
#     [--runs-per-position <N>] [--sleep-between-runs <sec>] \
#     [--no-prompt] [--skip-existing 1] [collector + test knobs...]
#
#   Example:
#     ./heatmap_runner.sh --positions ./positions_lab.csv \
#       --scenario single-ap --ap ap1 --band 5g --point near \
#       --ssid MyWiFi --iface wlp0s20f3 --ap-ip 192.168.1.1 --server-ip 192.168.1.10 \
#       --runs-per-position 3 --sleep-between-runs 2
#
# Run (env-file)
#   Env keys typically used:
#     PROJ_ROOT=...
#     SCENARIO_DEFAULT=single-ap
#     AP_NAME_DEFAULT=ap1
#     BAND=5g
#     POINT=near
#     SSID_DEFAULT=MyWiFi
#     IFACE_DEFAULT=wlp0s20f3
#     BSSID_DEFAULT=...        (optional)
#     AP_IP_DEFAULT=...
#     SERVER_IP_DEFAULT=...
#     IPERF_PORT_DEFAULT=5201
#
#   Command:
#     ./heatmap_runner.sh --env-file ./env/ap1_5g.env --positions ./positions_lab.csv \
#       [--runs-per-position 3] [--no-prompt] [collector + test knobs...]
#
# Parameter precedence
#   CLI flags > env-file variables > script defaults
#
# Collector interface
#   This script expects the collector to accept at least:
#     --scenario --ap --band --point --ssid --iface [--bssid] --ap-ip --server-ip --iperf-port
#     --tag --runs --dur-tcp --parallel --sleep --err-mode
#     (plus optional knobs passed through as configured in the script)
#
# Notes
#   - Use --skip-existing 1 to resume an interrupted campaign safely.
#   - Raw run discovery is tag-based later (the runs_map.tsv stores tag + hint).
# ============================================================


die(){ echo "ERROR: $*" >&2; exit 2; }
need_cmd(){ command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }
iso_utc(){ date -u --iso-8601=seconds 2>/dev/null || date -u +"%Y-%m-%dT%H:%M:%SZ"; }
ts_utc(){ date -u +"%Y%m%dT%H%M%SZ"; }

# -----------------------------
# Defaults (env + CLI)
# -----------------------------
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT_DEFAULT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
PROJ_ROOT="${PROJ_ROOT:-$PROJ_ROOT_DEFAULT}"

ENV_FILE=""
SCENARIO="${SCENARIO:-${SCENARIO_DEFAULT:-single-ap}}"
AP_NAME="${AP_NAME:-${AP_NAME_DEFAULT:-ap}}"
BAND="${BAND:-5g}"
POINT="${POINT:-near}"

# Collector defaults (override via env or CLI)
COLLECTOR="${COLLECTOR:-$SCRIPT_DIR/run_single_ap.sh}"

SSID="${SSID:-${SSID_DEFAULT:-}}"
IFACE="${IFACE:-${IFACE_DEFAULT:-wlan0}}"
BSSID="${BSSID:-${BSSID_DEFAULT:-}}"

# Prefer AP_IP fallbacks that match your collector style
AP_IP="${AP_IP:-${AP_GW_IP:-${AP_MGMT_IP:-${AP_IP_DEFAULT:-}}}}"
SERVER_IP="${SERVER_IP:-${IPERF_SERVER_IP:-${SERVER_HOST_IP:-${SERVER_IP_DEFAULT:-}}}}"
IPERF_PORT="${IPERF_PORT:-${IPERF_PORT_DEFAULT:-5201}}"

# Heatmap inputs
POSITIONS_CSV=""     # required
GROUP_ID=""          # auto if empty
RUNS_PER_POSITION="${RUNS_PER_POSITION:-3}"
SLEEP_BETWEEN_RUNS="${SLEEP_BETWEEN_RUNS:-2}"

# Interactive behavior
PROMPT_BEFORE_EACH="1"
SKIP_EXISTING="0"    # if 1, skip position if already collected in this group

# Collector phase controls (T1-T5 knobs) - pass-through to run_single_ap.sh
DUR_TCP="${DUR_TCP:-60}"
PARALLEL="${PARALLEL:-4}"
PING_BASELINE_COUNT="${PING_BASELINE_COUNT:-30}"
PING_LOAD_SECONDS="${PING_LOAD_SECONDS:-20}"
PING_LOAD_TO_SERVER="${PING_LOAD_TO_SERVER:-1}"
ENABLE_UDP_SWEEP="${ENABLE_UDP_SWEEP:-1}"
UDP_RATES_CSV="${UDP_RATES_CSV:-50M,100M,200M,300M,400M}"
UDP_SWEEP_SECONDS="${UDP_SWEEP_SECONDS:-30}"
LOAD_MODE="${LOAD_MODE:-tcp}"          # tcp|udp
LOAD_UDP_RATE="${LOAD_UDP_RATE:-200M}" # used if LOAD_MODE=udp (collector will ignore if tcp)
ERR_MODE="${ERR_MODE:-WARN}"           # WARN|FAIL

usage(){
  cat <<EOF
Usage:
  $0 --positions <positions.csv> [--env-file <file>] [options]

Required:
  --positions <csv>           CSV with headers: position_id,x,y (optional: label,notes)

Core:
  --env-file <file>           Load env vars (optional)
  --scenario <name>           default: $SCENARIO
  --ap <ap_name>              default: $AP_NAME
  --band <band>               default: $BAND
  --point <point>             default: $POINT
  --proj-root <path>          default: $PROJ_ROOT

Connectivity:
  --ssid <ssid>               (can come from env)
  --iface <iface>             default: $IFACE
  --bssid <bssid>             optional
  --ap-ip <ip>                (can come from env)
  --server-ip <ip>            (can come from env)
  --iperf-port <port>         default: $IPERF_PORT

Heatmap:
  --group-id <id>             default: auto
  --runs-per-position <N>     default: $RUNS_PER_POSITION
  --sleep-between-runs <sec>  default: $SLEEP_BETWEEN_RUNS
  --no-prompt                 Disable interactive prompt
  --skip-existing <0|1>       Skip positions already in runs_map.tsv

Collector:
  --collector <path>          default: $COLLECTOR

T1-T5 knobs (passed to collector):
  --dur-tcp <sec>             default: $DUR_TCP
  --parallel <N>              default: $PARALLEL
  --ping-baseline-count <N>   default: $PING_BASELINE_COUNT
  --ping-load-seconds <sec>   default: $PING_LOAD_SECONDS
  --ping-load-to-server <0|1> default: $PING_LOAD_TO_SERVER
  --enable-udp-sweep <0|1>    default: $ENABLE_UDP_SWEEP
  --udp-rates-csv "<csv>"     default: $UDP_RATES_CSV
  --udp-sweep-seconds <sec>   default: $UDP_SWEEP_SECONDS
  --load-mode <tcp|udp>       default: $LOAD_MODE
  --load-udp-rate <rate>      default: $LOAD_UDP_RATE
  --err-mode <WARN|FAIL>      default: $ERR_MODE

EOF
}

# -----------------------------
# Parse args (CLI overrides env)
# -----------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env-file) ENV_FILE="$2"; shift 2;;
    --positions) POSITIONS_CSV="$2"; shift 2;;

    --proj-root) PROJ_ROOT="$2"; shift 2;;
    --scenario) SCENARIO="$2"; shift 2;;
    --ap) AP_NAME="$2"; shift 2;;
    --band) BAND="$2"; shift 2;;
    --point) POINT="$2"; shift 2;;

    --ssid) SSID="$2"; shift 2;;
    --iface) IFACE="$2"; shift 2;;
    --bssid) BSSID="$2"; shift 2;;
    --ap-ip) AP_IP="$2"; shift 2;;
    --server-ip) SERVER_IP="$2"; shift 2;;
    --iperf-port) IPERF_PORT="$2"; shift 2;;

    --collector) COLLECTOR="$2"; shift 2;;

    --group-id) GROUP_ID="$2"; shift 2;;
    --runs-per-position) RUNS_PER_POSITION="$2"; shift 2;;
    --sleep-between-runs) SLEEP_BETWEEN_RUNS="$2"; shift 2;;
    --no-prompt) PROMPT_BEFORE_EACH="0"; shift 1;;
    --skip-existing) SKIP_EXISTING="$2"; shift 2;;

    --dur-tcp) DUR_TCP="$2"; shift 2;;
    --parallel) PARALLEL="$2"; shift 2;;
    --ping-baseline-count) PING_BASELINE_COUNT="$2"; shift 2;;
    --ping-load-seconds) PING_LOAD_SECONDS="$2"; shift 2;;
    --ping-load-to-server) PING_LOAD_TO_SERVER="$2"; shift 2;;
    --enable-udp-sweep) ENABLE_UDP_SWEEP="$2"; shift 2;;
    --udp-rates-csv) UDP_RATES_CSV="$2"; shift 2;;
    --udp-sweep-seconds) UDP_SWEEP_SECONDS="$2"; shift 2;;
    --load-mode) LOAD_MODE="$2"; shift 2;;
    --load-udp-rate) LOAD_UDP_RATE="$2"; shift 2;;
    --err-mode) ERR_MODE="$2"; shift 2;;

    -h|--help) usage; exit 0;;
    *) die "Unknown arg: $1";;
  esac
done

# -----------------------------
# Load env-file (if provided)
# NOTE: env-file is loaded AFTER parsing to allow CLI > env > defaults:
# - We load env, then re-apply CLI values by reusing existing vars (already set).
# Implementation: load env first only if vars are empty; we keep current CLI.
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

  # Snapshot CLI-provided values (if any)
  _cli_PROJ_ROOT="${PROJ_ROOT:-}"
  _cli_SCENARIO="${SCENARIO:-}"
  _cli_AP_NAME="${AP_NAME:-}"
  _cli_BAND="${BAND:-}"
  _cli_POINT="${POINT:-}"

  _cli_SSID="${SSID:-}"
  _cli_IFACE="${IFACE:-}"
  _cli_BSSID="${BSSID:-}"
  _cli_AP_IP="${AP_IP:-}"
  _cli_SERVER_IP="${SERVER_IP:-}"
  _cli_IPERF_PORT="${IPERF_PORT:-}"

  _cli_COLLECTOR="${COLLECTOR:-}"

  _cli_GROUP_ID="${GROUP_ID:-}"
  _cli_RUNS_PER_POSITION="${RUNS_PER_POSITION:-}"
  _cli_SLEEP_BETWEEN_RUNS="${SLEEP_BETWEEN_RUNS:-}"
  _cli_PROMPT_BEFORE_EACH="${PROMPT_BEFORE_EACH:-}"
  _cli_SKIP_EXISTING="${SKIP_EXISTING:-}"

  _cli_DUR_TCP="${DUR_TCP:-}"
  _cli_PARALLEL="${PARALLEL:-}"
  _cli_PING_BASELINE_COUNT="${PING_BASELINE_COUNT:-}"
  _cli_PING_LOAD_SECONDS="${PING_LOAD_SECONDS:-}"
  _cli_PING_LOAD_TO_SERVER="${PING_LOAD_TO_SERVER:-}"
  _cli_ENABLE_UDP_SWEEP="${ENABLE_UDP_SWEEP:-}"
  _cli_UDP_RATES_CSV="${UDP_RATES_CSV:-}"
  _cli_UDP_SWEEP_SECONDS="${UDP_SWEEP_SECONDS:-}"
  _cli_LOAD_MODE="${LOAD_MODE:-}"
  _cli_LOAD_UDP_RATE="${LOAD_UDP_RATE:-}"
  _cli_ERR_MODE="${ERR_MODE:-}"

  # shellcheck disable=SC1090
  set -a; source "$ENV_FILE"; set +a

  # Re-apply precedence: CLI snapshot wins if non-empty
  PROJ_ROOT="${_cli_PROJ_ROOT:-${PROJ_ROOT:-$PROJ_ROOT_DEFAULT}}"
  SCENARIO="${_cli_SCENARIO:-${SCENARIO:-${SCENARIO_DEFAULT:-single-ap}}}"
  AP_NAME="${_cli_AP_NAME:-${AP_NAME:-${AP_NAME_DEFAULT:-ap}}}"
  BAND="${_cli_BAND:-${BAND:-5g}}"
  POINT="${_cli_POINT:-${POINT:-near}}"

  SSID="${_cli_SSID:-${SSID:-${SSID_DEFAULT:-}}}"
  IFACE="${_cli_IFACE:-${IFACE:-${IFACE_DEFAULT:-wlan0}}}"
  BSSID="${_cli_BSSID:-${BSSID:-${BSSID_DEFAULT:-}}}"

  AP_IP="${_cli_AP_IP:-${AP_IP:-${AP_GW_IP:-${AP_MGMT_IP:-${AP_IP_DEFAULT:-}}}}}"
  SERVER_IP="${_cli_SERVER_IP:-${SERVER_IP:-${IPERF_SERVER_IP:-${SERVER_HOST_IP:-${SERVER_IP_DEFAULT:-}}}}}"
  IPERF_PORT="${_cli_IPERF_PORT:-${IPERF_PORT:-${IPERF_PORT_DEFAULT:-5201}}}"

  COLLECTOR="${_cli_COLLECTOR:-${COLLECTOR:-$SCRIPT_DIR/run_single_ap.sh}}"

  GROUP_ID="${_cli_GROUP_ID:-${GROUP_ID:-}}"
  RUNS_PER_POSITION="${_cli_RUNS_PER_POSITION:-${RUNS_PER_POSITION:-3}}"
  SLEEP_BETWEEN_RUNS="${_cli_SLEEP_BETWEEN_RUNS:-${SLEEP_BETWEEN_RUNS:-2}}"
  PROMPT_BEFORE_EACH="${_cli_PROMPT_BEFORE_EACH:-${PROMPT_BEFORE_EACH:-1}}"
  SKIP_EXISTING="${_cli_SKIP_EXISTING:-${SKIP_EXISTING:-0}}"

  DUR_TCP="${_cli_DUR_TCP:-${DUR_TCP:-60}}"
  PARALLEL="${_cli_PARALLEL:-${PARALLEL:-4}}"
  PING_BASELINE_COUNT="${_cli_PING_BASELINE_COUNT:-${PING_BASELINE_COUNT:-30}}"
  PING_LOAD_SECONDS="${_cli_PING_LOAD_SECONDS:-${PING_LOAD_SECONDS:-20}}"
  PING_LOAD_TO_SERVER="${_cli_PING_LOAD_TO_SERVER:-${PING_LOAD_TO_SERVER:-1}}"
  ENABLE_UDP_SWEEP="${_cli_ENABLE_UDP_SWEEP:-${ENABLE_UDP_SWEEP:-1}}"
  UDP_RATES_CSV="${_cli_UDP_RATES_CSV:-${UDP_RATES_CSV:-50M,100M,200M,300M,400M}}"
  UDP_SWEEP_SECONDS="${_cli_UDP_SWEEP_SECONDS:-${UDP_SWEEP_SECONDS:-30}}"
  LOAD_MODE="${_cli_LOAD_MODE:-${LOAD_MODE:-tcp}}"
  LOAD_UDP_RATE="${_cli_LOAD_UDP_RATE:-${LOAD_UDP_RATE:-200M}}"
  ERR_MODE="${_cli_ERR_MODE:-${ERR_MODE:-WARN}}"
fi

# Normalize project root to absolute
PROJ_ROOT="$(cd -- "$PROJ_ROOT" && pwd)"

# -----------------------------
# Validate prereqs
# -----------------------------
need_cmd awk; need_cmd sed; need_cmd grep; need_cmd cut; need_cmd mkdir; need_cmd date; need_cmd cp
need_cmd python3

[[ -n "${POSITIONS_CSV:-}" ]] || die "--positions is required"
[[ -f "$POSITIONS_CSV" ]] || die "positions csv not found: $POSITIONS_CSV"

[[ -x "$COLLECTOR" ]] || die "collector not executable: $COLLECTOR"

[[ -n "${SCENARIO:-}" && -n "${AP_NAME:-}" && -n "${BAND:-}" && -n "${POINT:-}" ]] || die "scenario/ap/band/point must be set"
[[ -n "${SSID:-}" ]] || die "SSID is required (use --ssid or env-file)"
[[ -n "${IFACE:-}" ]] || die "IFACE is required (use --iface or env-file)"
[[ -n "${SERVER_IP:-}" ]] || die "SERVER_IP is required (use --server-ip or env-file)"
# AP_IP can be empty in some labs; but your collector uses it for T5 ping-to-AP.
# We keep it required to avoid silent missing artifacts.
[[ -n "${AP_IP:-}" ]] || die "AP_IP is required (use --ap-ip or env-file)"

[[ "$ERR_MODE" == "WARN" || "$ERR_MODE" == "FAIL" ]] || die "--err-mode must be WARN or FAIL"
[[ "$LOAD_MODE" == "tcp" || "$LOAD_MODE" == "udp" ]] || die "--load-mode must be tcp or udp"
[[ "$PROMPT_BEFORE_EACH" == "0" || "$PROMPT_BEFORE_EACH" == "1" ]] || die "--no-prompt only sets prompt to 0/1"
[[ "$SKIP_EXISTING" == "0" || "$SKIP_EXISTING" == "1" ]] || die "--skip-existing must be 0 or 1"

# -----------------------------
# Group output directory
# -----------------------------
if [[ -z "${GROUP_ID:-}" ]]; then
  GROUP_ID="hm_${AP_NAME}_${BAND}_${POINT}_$(ts_utc)"
fi

OUT_DIR="$PROJ_ROOT/result/heatmap/$SCENARIO/$AP_NAME/$BAND/$POINT/$GROUP_ID"
mkdir -p "$OUT_DIR"
LOG="$OUT_DIR/runner_log.txt"
RUNS_MAP="$OUT_DIR/runs_map.tsv"
POSITIONS_OUT="$OUT_DIR/positions.csv"
MANIFEST="$OUT_DIR/manifest.json"

cp -f "$POSITIONS_CSV" "$POSITIONS_OUT"

if [[ ! -f "$RUNS_MAP" ]]; then
  echo -e "group_id\tposition_id\tx\ty\tlabel\trun_index\ttag\tcollector_exit\trun_dir_glob\tcreated_utc" > "$RUNS_MAP"
fi

# -----------------------------
# Logging header
# -----------------------------
{
  echo "group_id=$GROUP_ID"
  echo "created_utc=$(iso_utc)"
  echo "proj_root=$PROJ_ROOT"
  echo "scenario=$SCENARIO ap=$AP_NAME band=$BAND point=$POINT"
  echo "positions_csv=$POSITIONS_CSV"
  echo "ssid=$SSID iface=$IFACE bssid=${BSSID:-}"
  echo "ap_ip=$AP_IP server_ip=$SERVER_IP iperf_port=$IPERF_PORT"
  echo "runs_per_position=$RUNS_PER_POSITION sleep_between_runs=$SLEEP_BETWEEN_RUNS"
  echo "prompt_before_each=$PROMPT_BEFORE_EACH skip_existing=$SKIP_EXISTING"
  echo "collector=$COLLECTOR"
  echo "dur_tcp=$DUR_TCP parallel=$PARALLEL"
  echo "ping_baseline_count=$PING_BASELINE_COUNT ping_load_seconds=$PING_LOAD_SECONDS ping_load_to_server=$PING_LOAD_TO_SERVER"
  echo "enable_udp_sweep=$ENABLE_UDP_SWEEP udp_rates_csv=$UDP_RATES_CSV udp_sweep_seconds=$UDP_SWEEP_SECONDS"
  echo "load_mode=$LOAD_MODE load_udp_rate=$LOAD_UDP_RATE"
  echo "err_mode=$ERR_MODE"
  echo ""
} | tee "$LOG" >/dev/null

# -----------------------------
# Helpers
# -----------------------------
already_collected(){
  local pos_id="$1"
  [[ "$SKIP_EXISTING" == "1" ]] || return 1
  grep -q -E "^${GROUP_ID}\t${pos_id}\t" "$RUNS_MAP" 2>/dev/null
}

prompt_operator(){
  local pos_id="$1" x="$2" y="$3" label="$4"
  [[ "$PROMPT_BEFORE_EACH" == "1" ]] || return 0
  echo ""
  echo "== Move client to position =="
  echo "position_id=$pos_id x=$x y=$y label=$label"
  echo "Press ENTER to start runs for this position (Ctrl+C to abort)."
  read -r _
}

# -----------------------------
# Collector invocation (run_single_ap.sh)
# IMPORTANT: flag names match your fixed run_single_ap.sh.
# -----------------------------
run_collector(){
  local tag="$1"

  local args=(
    --scenario "$SCENARIO"
    --ap "$AP_NAME"
    --band "$BAND"
    --point "$POINT"
    --ssid "$SSID"
    --iface "$IFACE"
    --ap-ip "$AP_IP"
    --server-ip "$SERVER_IP"
    --iperf-port "$IPERF_PORT"
    --tag "$tag"
    --runs "1"
    --dur-tcp "$DUR_TCP"
    --parallel "$PARALLEL"
    --sleep-between-runs "0"
    --err-mode "$ERR_MODE"

    --ping-baseline-count "$PING_BASELINE_COUNT"
    --ping-load-seconds "$PING_LOAD_SECONDS"
    --ping-load-to-server "$PING_LOAD_TO_SERVER"

    --enable-udp-sweep "$ENABLE_UDP_SWEEP"
    --udp-rates-csv "$UDP_RATES_CSV"
    --udp-sweep-seconds "$UDP_SWEEP_SECONDS"

    --load-mode "$LOAD_MODE"
    --load-udp-rate "$LOAD_UDP_RATE"
  )

  [[ -n "${BSSID:-}" ]] && args+=( --bssid "$BSSID" )

  "$COLLECTOR" "${args[@]}"
}

# -----------------------------
# Normalize positions CSV -> TSV
# -----------------------------
python3 - "$POSITIONS_CSV" <<'PY' > "$OUT_DIR/_positions_norm.tsv"
import csv,sys
p=sys.argv[1]
with open(p,newline='',encoding='utf-8',errors='replace') as f:
  r=csv.DictReader(f)
  hdr=[(c or "").strip() for c in (r.fieldnames or [])]
  need={"position_id","x","y"}
  if not need.issubset(set(hdr)):
    raise SystemExit("positions.csv must contain headers: position_id,x,y (optional: label,notes)")
  for row in r:
    pid=str(row.get("position_id","")).strip()
    x=str(row.get("x","")).strip()
    y=str(row.get("y","")).strip()
    label=str(row.get("label","")).strip()
    notes=str(row.get("notes","")).strip()
    if not pid or x=="" or y=="":
      continue
    print("\t".join([pid,x,y,label,notes]))
PY

mapfile -t POS_LINES < "$OUT_DIR/_positions_norm.tsv"
[[ "${#POS_LINES[@]}" -gt 0 ]] || die "No valid positions found in $POSITIONS_CSV"

# -----------------------------
# Main execution
# -----------------------------
overall_fail="0"

for line in "${POS_LINES[@]}"; do
  IFS=$'\t' read -r position_id x y label notes <<<"$line"

  if already_collected "$position_id"; then
    echo "$(iso_utc) SKIP position_id=$position_id (already collected)" | tee -a "$LOG" >/dev/null
    continue
  fi

  prompt_operator "$position_id" "$x" "$y" "$label"

  for ri in $(seq 1 "$RUNS_PER_POSITION"); do
    tag="${GROUP_ID}__pos_${position_id}__r$(printf "%02d" "$ri")"
    created="$(iso_utc)"

    echo "$(iso_utc) START position_id=$position_id run=$ri tag=$tag" | tee -a "$LOG" >/dev/null

    set +e
    run_collector "$tag"
    rc=$?
    set -e

    # Hint path to locate run dirs later (tag is included in run_id by your collector)
    run_dir_glob="$PROJ_ROOT/data/raw/$SCENARIO/$AP_NAME/$BAND/$POINT/*${tag}*"

    echo -e "${GROUP_ID}\t${position_id}\t${x}\t${y}\t${label}\t${ri}\t${tag}\t${rc}\t${run_dir_glob}\t${created}" >> "$RUNS_MAP"

    if [[ "$rc" -ne 0 ]]; then
      overall_fail="1"
      echo "$(iso_utc) FAIL position_id=$position_id run=$ri rc=$rc" | tee -a "$LOG" >/dev/null
      if [[ "$ERR_MODE" == "FAIL" ]]; then
        echo "Stopping due to ERR_MODE=FAIL" | tee -a "$LOG" >/dev/null
        break
      fi
    else
      echo "$(iso_utc) OK position_id=$position_id run=$ri" | tee -a "$LOG" >/dev/null
    fi

    if [[ "$ri" -lt "$RUNS_PER_POSITION" ]]; then
      sleep "$SLEEP_BETWEEN_RUNS"
    fi
  done

  if [[ "$overall_fail" == "1" && "$ERR_MODE" == "FAIL" ]]; then
    break
  fi
done

# -----------------------------
# Manifest
# -----------------------------
python3 - "$MANIFEST" <<PY
import json,datetime
m = {
  "group_id": "${GROUP_ID}",
  "created_utc": datetime.datetime.utcnow().isoformat()+"Z",
  "proj_root": "${PROJ_ROOT}",
  "scenario": "${SCENARIO}",
  "ap": "${AP_NAME}",
  "band": "${BAND}",
  "point": "${POINT}",
  "positions_csv_input": "${POSITIONS_CSV}",
  "positions_csv_copied": "${POSITIONS_OUT}",
  "runs_map_tsv": "${RUNS_MAP}",
  "log": "${LOG}",
  "collector": "${COLLECTOR}",
  "params": {
    "ssid": "${SSID}",
    "iface": "${IFACE}",
    "bssid": "${BSSID}",
    "ap_ip": "${AP_IP}",
    "server_ip": "${SERVER_IP}",
    "iperf_port": int("${IPERF_PORT}"),
    "runs_per_position": int("${RUNS_PER_POSITION}"),
    "sleep_between_runs": float("${SLEEP_BETWEEN_RUNS}"),
    "dur_tcp": int("${DUR_TCP}"),
    "parallel": int("${PARALLEL}"),
    "ping_baseline_count": int("${PING_BASELINE_COUNT}"),
    "ping_load_seconds": int("${PING_LOAD_SECONDS}"),
    "ping_load_to_server": int("${PING_LOAD_TO_SERVER}"),
    "enable_udp_sweep": int("${ENABLE_UDP_SWEEP}"),
    "udp_rates_csv": "${UDP_RATES_CSV}",
    "udp_sweep_seconds": int("${UDP_SWEEP_SECONDS}"),
    "load_mode": "${LOAD_MODE}",
    "load_udp_rate": "${LOAD_UDP_RATE}",
    "err_mode": "${ERR_MODE}",
    "prompt_before_each": int("${PROMPT_BEFORE_EACH}"),
    "skip_existing": int("${SKIP_EXISTING}"),
  }
}
open("${MANIFEST}","w",encoding="utf-8").write(json.dumps(m, indent=2))
PY

echo ""
echo "== HEATMAP RUNNER DONE =="
echo "Group  : $GROUP_ID"
echo "Out dir: $OUT_DIR"
echo "Map    : $RUNS_MAP"
echo "Log    : $LOG"
echo "Raw    : $PROJ_ROOT/data/raw/$SCENARIO/$AP_NAME/$BAND/$POINT/"
echo ""

if [[ "$overall_fail" == "1" && "$ERR_MODE" == "FAIL" ]]; then
  exit 2
fi
exit 0
