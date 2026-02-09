#!/usr/bin/env bash
set -euo pipefail
# ============================================================
# heatmap.sh — Heatmap / Spatial point acquisition (T6)
#
# Standard final version:
#  - Uses env files for config:
#      1) <proj_root>/env/common.env (optional)
#      2) <proj_root>/env/generated/<env-file> (required)
#  - Output tree (as requested):
#      OUT_BASE="$PROJ_ROOT/data/raw/$SCENARIO/heatmap/$AP_NAME/$BAND/$DIST_PATH"
#      per-run:
#        <OUT_BASE>/<run_id>/
#  - Repeatable: --runs N, sleep between runs
#  - Shows progress in CLI (step-by-step) + logs to 00_console.log
#  - Captures per run:
#      versions + regulatory domain
#      iw link/station dump BEFORE & AFTER
#      ping baseline to server (RTT)
#      iperf3 UDP DL & UL JSON (throughput/loss/jitter)
#      optional short TCP spot-check (disabled by default)
#
# Example:
#   ./scripts/heatmap.sh --env-file u7pro_6g.env --distance 10 --runs 10
# ============================================================

# -----------------------------
# Utilities
# -----------------------------
die(){ echo "ERROR: $*" >&2; exit 2; }
need_cmd(){ command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }
ts_utc(){ date -u +"%Y%m%dT%H%M%SZ"; }
iso_utc(){ date -u --iso-8601=seconds 2>/dev/null || date -u +"%Y-%m-%dT%H:%M:%SZ"; }

cli_info(){ echo "== $* =="; }
cli_kv(){ printf "  %-16s %s\n" "$1:" "$2"; }

# log writes to file; RUN_LOG is set per-run
log(){ echo "[$(iso_utc)] $*" | tee -a "$RUN_LOG" >/dev/null; }

warn_or_fail(){
  local msg="$1"
  if [[ "${ERR_MODE^^}" == "FAIL" ]]; then
    die "$msg"
  else
    echo "WARN : $msg" | tee -a "$RUN_LOG" >/dev/null
  fi
}

clamp_ping_interval(){
  local requested="$1"
  local effective="$requested"
  if [[ "$(id -u)" -ne 0 ]]; then
    if awk "BEGIN{exit !($requested < 0.2)}"; then
      effective="0.2"
    fi
  fi
  echo "$effective"
}

run_best_effort(){
  local out="$1"; shift
  {
    echo "### UTC: $(iso_utc)"
    echo "### CMD: $*"
    "$@" || echo "### NOTE: command_failed rc=$?"
    echo "### END"
  } >"$out" 2>&1 || true
}

run_json_cmd(){
  local jout="$1"; local eout="$2"; shift 2
  local rc=0
  if "$@" >"$jout" 2>"$eout"; then
    rc=0
  else
    rc=$?
    warn_or_fail "Command failed (rc=$rc): $*"
  fi
  [[ -s "$jout" ]] || echo "{}" >"$jout" || true
  if [[ "${ERR_MODE^^}" == "FAIL" ]]; then
    return $rc
  else
    return 0
  fi
}

derive_ssid(){ iw dev "$IFACE" link 2>/dev/null | awk -F': ' '/SSID:/{print $2; exit}' || true; }
derive_bssid(){ iw dev "$IFACE" link 2>/dev/null | awk '/Connected to/{print $3; exit}' || true; }

sanitize_path_component(){
  # turn spaces/slashes into underscores for safe folder names
  echo "$1" | tr ' /' '__' | tr -cd '[:alnum:]_.-'
}

# Quiet percent progress (single-line, only percent)
STEP_NO=0
TOTAL_STEPS=0

progress_pct(){
  local cur="$1"
  local tot="$2"
  local pct=0
  if [[ "$tot" -gt 0 ]]; then
    pct=$(( cur * 100 / tot ))
  fi
  printf "\r  %3d%%" "$pct"
  log "PROGRESS: step=$cur/$tot pct=$pct"
}

tick(){
  STEP_NO=$((STEP_NO+1))
  progress_pct "$STEP_NO" "$TOTAL_STEPS"
}

progress_done(){
  printf "\r  100%%\n"
  log "PROGRESS_DONE: 100%"
}

step(){
  local _title="$1"; shift
  local out="$1"; shift
  tick
  run_best_effort "$out" "$@"
}

step_json(){
  local _title="$1"; shift
  local jout="$1"; local eout="$2"; shift 2
  tick
  run_json_cmd "$jout" "$eout" "$@"
}



# -----------------------------
# Resolve project root
# -----------------------------
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT_DEFAULT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
PROJ_ROOT="${PROJ_ROOT:-$PROJ_ROOT_DEFAULT}"

# -----------------------------
# CLI
# -----------------------------
ENV_FILE=""
DISTANCE_CLI=""
SSID_CLI=""

# optional overrides
RUNS_CLI=""
TAG_CLI=""
ERR_MODE_CLI=""
DRY_RUN_CLI=""
SCENARIO_CLI=""

IFACE_CLI=""
SERVER_IP_CLI=""
IPERF_PORT_CLI=""
BAND_CLI=""
AP_NAME_CLI=""

SETTLE_CLI=""
SLEEP_BETWEEN_RUNS_CLI=""

PING_COUNT_CLI=""
PING_INTERVAL_CLI=""
PING_TIMEOUT_CLI=""

UDP_RATE_CLI=""
UDP_SECONDS_CLI=""
UDP_LEN_CLI=""

ENABLE_TCP_SPOT_CLI=""     # 0/1
TCP_SECONDS_CLI=""
TCP_PARALLEL_CLI=""

usage(){
  cat <<EOF
Usage:
  $0 --env-file <file.env> --distance <label_or_meters> [options]

Required:
  --env-file <file.env>         env under env/generated/ (or full path)
  --distance <label_or_meters>  e.g. 10, 12.5, far_corner, P07

Optional:
  --ssid <ssid_label>           (optional) overrides SSID label from env
  --runs <N>                    repetitions per distance (default from env or 1)
  --sleep-between-runs <sec>    default from env or 5
  --settle <sec>               default from env or 20
  --err-mode WARN|FAIL          default from env or WARN
  --dry-run 1                   generate files without running tools

Overrides (if needed):
  --iface <wlanX>
  --server-ip <IP>
  --iperf-port <port>
  --ap <name>
  --band <2p4g|5g|6g|...>
  --udp-rate <rate>             e.g. 100M, 300M
  --udp-seconds <sec>
  --udp-len <bytes>             e.g. 1200

Optional short TCP spot-check (off by default):
  --enable-tcp-spot 1
  --tcp-seconds <sec>
  --tcp-parallel <N>

Examples:
  $0 --env-file u7pro_6g.env --distance 10 --runs 10
  $0 --env-file u7pro_6g.env --distance far_corner --enable-tcp-spot 1
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env-file) ENV_FILE="$2"; shift 2;;
    --distance) DISTANCE_CLI="$2"; shift 2;;
    --ssid) SSID_CLI="$2"; shift 2;;

    --runs) RUNS_CLI="$2"; shift 2;;
    --tag) TAG_CLI="$2"; shift 2;;
    --err-mode) ERR_MODE_CLI="$2"; shift 2;;
    --dry-run) DRY_RUN_CLI="$2"; shift 2;;
    --scenario) SCENARIO_CLI="$2"; shift 2;;

    --iface) IFACE_CLI="$2"; shift 2;;
    --server-ip) SERVER_IP_CLI="$2"; shift 2;;
    --iperf-port) IPERF_PORT_CLI="$2"; shift 2;;
    --band) BAND_CLI="$2"; shift 2;;
    --ap) AP_NAME_CLI="$2"; shift 2;;

    --settle) SETTLE_CLI="$2"; shift 2;;
    --sleep-between-runs) SLEEP_BETWEEN_RUNS_CLI="$2"; shift 2;;

    --ping-count) PING_COUNT_CLI="$2"; shift 2;;
    --ping-interval) PING_INTERVAL_CLI="$2"; shift 2;;
    --ping-timeout) PING_TIMEOUT_CLI="$2"; shift 2;;

    --udp-rate) UDP_RATE_CLI="$2"; shift 2;;
    --udp-seconds) UDP_SECONDS_CLI="$2"; shift 2;;
    --udp-len) UDP_LEN_CLI="$2"; shift 2;;

    --enable-tcp-spot) ENABLE_TCP_SPOT_CLI="$2"; shift 2;;
    --tcp-seconds) TCP_SECONDS_CLI="$2"; shift 2;;
    --tcp-parallel) TCP_PARALLEL_CLI="$2"; shift 2;;

    -h|--help) usage; exit 0;;
    *) die "Unknown arg: $1";;
  esac
done

[[ -n "${ENV_FILE:-}" ]] || { usage; die "--env-file is required"; }
[[ -n "${DISTANCE_CLI:-}" ]] || { usage; die "--distance is required"; }

# -----------------------------
# Apply env files (common.env + env/generated/<env-file>)
# -----------------------------
ENV_DIR="$PROJ_ROOT/env"
COMMON_ENV="$ENV_DIR/common.env"
GENERATED_ENV_DIR="$ENV_DIR/generated"

if [[ -f "$COMMON_ENV" ]]; then
  # shellcheck disable=SC1090
  set -a; source "$COMMON_ENV"; set +a
fi

# Resolve env file under env/generated if no path provided
if [[ "$ENV_FILE" != */* ]]; then
  [[ "$ENV_FILE" == *.env ]] || ENV_FILE="${ENV_FILE}.env"
  ENV_FILE="$GENERATED_ENV_DIR/$ENV_FILE"
fi
[[ -f "$ENV_FILE" ]] || die "env-file not found: $ENV_FILE"

# shellcheck disable=SC1090
set -a; source "$ENV_FILE"; set +a

# -----------------------------
# Config resolution (env first, then CLI overrides)
# -----------------------------
SCENARIO="${SCENARIO_DEFAULT:-heatmap}"
AP_NAME="${AP_NAME_DEFAULT:-ap}"
BAND="${BAND:-${BAND_DEFAULT:-5g}}"

IFACE="${IFACE_DEFAULT:-wlan0}"
SERVER_IP="${SERVER_IP:-${SERVER_IP_DEFAULT:-${IPERF_SERVER_IP:-${SERVER_HOST_IP:-}}}}"
IPERF_PORT="${IPERF_PORT_DEFAULT:-5201}"

RUNS="${RUNS:-${RUNS_DEFAULT:-1}}"
TAG="${TAG:-}"
ERR_MODE="${ERR_MODE:-${ERR_MODE_DEFAULT:-WARN}}"
DRY_RUN="${DRY_RUN:-${DRY_RUN_DEFAULT:-0}}"

SETTLE="${SETTLE_SECONDS_DEFAULT:-20}"
SLEEP_BETWEEN_RUNS="${SLEEP_BETWEEN_RUNS:-${SLEEP_BETWEEN_RUNS_DEFAULT:-5}}"

PING_COUNT="${PING_HEATMAP_COUNT_DEFAULT:-30}"
PING_INTERVAL="${PING_HEATMAP_INTERVAL_DEFAULT:-0.2}"
PING_TIMEOUT="${PING_HEATMAP_TIMEOUT_DEFAULT:-1}"

UDP_RATE="${UDP_HEATMAP_RATE_DEFAULT:-300M}"
UDP_SECONDS="${UDP_HEATMAP_SECONDS_DEFAULT:-30}"
UDP_LEN="${UDP_HEATMAP_LEN_DEFAULT:-1200}"

ENABLE_TCP_SPOT="${ENABLE_TCP_SPOT_DEFAULT:-0}"
TCP_SECONDS="${TCP_SPOT_SECONDS_DEFAULT:-20}"
TCP_PARALLEL="${TCP_SPOT_PARALLEL_DEFAULT:-4}"

DISTANCE="$DISTANCE_CLI"

# SSID label: CLI overrides env; if still empty -> use "unknown-ssid"
SSID_ENV="${SSID_DEFAULT:-${SSID:-}}"
SSID_LABEL="${SSID_CLI:-$SSID_ENV}"
if [[ -z "${SSID_LABEL:-}" ]]; then
  echo "WARN : SSID label is empty (set SSID_DEFAULT in env or pass --ssid). Using 'unknown-ssid'." >&2
  SSID_LABEL="unknown-ssid"
fi

# Apply CLI overrides
[[ -n "$SCENARIO_CLI" ]] && SCENARIO="$SCENARIO_CLI"
[[ -n "$AP_NAME_CLI" ]] && AP_NAME="$AP_NAME_CLI"
[[ -n "$BAND_CLI" ]] && BAND="$BAND_CLI"

[[ -n "$IFACE_CLI" ]] && IFACE="$IFACE_CLI"
[[ -n "$SERVER_IP_CLI" ]] && SERVER_IP="$SERVER_IP_CLI"
[[ -n "$IPERF_PORT_CLI" ]] && IPERF_PORT="$IPERF_PORT_CLI"

[[ -n "$RUNS_CLI" ]] && RUNS="$RUNS_CLI"
[[ -n "$TAG_CLI" ]] && TAG="$TAG_CLI"
[[ -n "$ERR_MODE_CLI" ]] && ERR_MODE="$ERR_MODE_CLI"
[[ -n "$DRY_RUN_CLI" ]] && DRY_RUN="$DRY_RUN_CLI"

[[ -n "$SETTLE_CLI" ]] && SETTLE="$SETTLE_CLI"
[[ -n "$SLEEP_BETWEEN_RUNS_CLI" ]] && SLEEP_BETWEEN_RUNS="$SLEEP_BETWEEN_RUNS_CLI"

[[ -n "$PING_COUNT_CLI" ]] && PING_COUNT="$PING_COUNT_CLI"
[[ -n "$PING_INTERVAL_CLI" ]] && PING_INTERVAL="$PING_INTERVAL_CLI"
[[ -n "$PING_TIMEOUT_CLI" ]] && PING_TIMEOUT="$PING_TIMEOUT_CLI"

[[ -n "$UDP_RATE_CLI" ]] && UDP_RATE="$UDP_RATE_CLI"
[[ -n "$UDP_SECONDS_CLI" ]] && UDP_SECONDS="$UDP_SECONDS_CLI"
[[ -n "$UDP_LEN_CLI" ]] && UDP_LEN="$UDP_LEN_CLI"

[[ -n "$ENABLE_TCP_SPOT_CLI" ]] && ENABLE_TCP_SPOT="$ENABLE_TCP_SPOT_CLI"
[[ -n "$TCP_SECONDS_CLI" ]] && TCP_SECONDS="$TCP_SECONDS_CLI"
[[ -n "$TCP_PARALLEL_CLI" ]] && TCP_PARALLEL="$TCP_PARALLEL_CLI"

# -----------------------------
# Validate + tools
# -----------------------------
[[ "$ERR_MODE" == "WARN" || "$ERR_MODE" == "FAIL" ]] || die "--err-mode must be WARN or FAIL"
[[ -n "$IFACE" ]] || die "IFACE is required (set IFACE_DEFAULT in env)"
[[ -n "$SERVER_IP" ]] || die "SERVER_IP is required (set SERVER_IP_DEFAULT in env)"
[[ -n "$IPERF_PORT" ]] || die "IPERF_PORT is required (set IPERF_PORT_DEFAULT in env)"

need_cmd date
need_cmd mkdir
need_cmd awk
need_cmd sed
need_cmd grep
need_cmd ip
need_cmd iw
need_cmd ping
need_cmd iperf3
need_cmd id
command -v timeout >/dev/null 2>&1 || true

PING_INTERVAL_EFF="$(clamp_ping_interval "$PING_INTERVAL")"
if [[ "$PING_INTERVAL_EFF" != "$PING_INTERVAL" ]]; then
  # no RUN_LOG yet; print stderr
  echo "WARN : ping-interval clamped to $PING_INTERVAL_EFF (need root for <0.2s)" >&2
fi

# -----------------------------
# Output base (as requested)
# -----------------------------
DIST_PATH="$(sanitize_path_component "$DISTANCE")"
OUT_BASE="$PROJ_ROOT/data/raw/$SCENARIO/heatmap/$AP_NAME/$BAND/$DIST_PATH"
mkdir -p "$OUT_BASE"

cli_info "HEATMAP starting"
cli_kv "env-file" "$ENV_FILE"
cli_kv "ssid(label)" "$SSID_LABEL"
cli_kv "distance" "$DISTANCE"
cli_kv "ap" "$AP_NAME"
cli_kv "band" "$BAND"
cli_kv "iface" "$IFACE"
cli_kv "server" "$SERVER_IP:$IPERF_PORT"
cli_kv "runs" "$RUNS"
cli_kv "settle" "${SETTLE}s"
cli_kv "udp" "rate=$UDP_RATE sec=$UDP_SECONDS len=$UDP_LEN"
cli_kv "ping" "count=$PING_COUNT int=$PING_INTERVAL_EFF timeout=$PING_TIMEOUT"
cli_kv "tcp_spot" "enable=$ENABLE_TCP_SPOT sec=$TCP_SECONDS P=$TCP_PARALLEL"
cli_kv "out_base" "$OUT_BASE"
echo

# -----------------------------
# Run loop
# -----------------------------
for ((ri=1; ri<=RUNS; ri++)); do
  STEP_NO=0

  RUN_TAG="$TAG"
  if [[ -z "${RUN_TAG// }" ]]; then
    RUN_TAG="${AP_NAME}_${BAND}_${DIST_PATH}"
  fi

  RUN_ID="${RUN_TAG}_r$(printf "%02d" "$ri")_$(ts_utc)"
  RUN_DIR="$OUT_BASE/$RUN_ID"
  mkdir -p "$RUN_DIR"

  RUN_LOG="$RUN_DIR/00_console.log"
  : >"$RUN_LOG"

  # Steps count
  # settle + (link before + station before + dev info + reg) + ping + udpDL + udpUL + (tcpDL+tcpUL optional) + link after + station after + flags
  TOTAL_STEPS=10
  if [[ "${ENABLE_TCP_SPOT}" == "1" ]]; then
    TOTAL_STEPS=$((TOTAL_STEPS+2))
  fi
  echo "== Run $ri/$RUNS =="
  printf "  %3d%%" 0


  log "Starting run: $RUN_ID"
  log "env_file=$ENV_FILE"
  log "ssid_label=$SSID_LABEL distance_label=$DISTANCE"
  log "ap=$AP_NAME band=$BAND iface=$IFACE"
  log "server=$SERVER_IP:$IPERF_PORT"
  log "udp_rate=$UDP_RATE udp_seconds=$UDP_SECONDS udp_len=$UDP_LEN"
  log "ping_count=$PING_COUNT ping_interval_req=$PING_INTERVAL ping_interval_eff=$PING_INTERVAL_EFF ping_timeout=$PING_TIMEOUT"
  log "settle=$SETTLE sleep_between_runs=$SLEEP_BETWEEN_RUNS err_mode=$ERR_MODE dry_run=$DRY_RUN enable_tcp_spot=$ENABLE_TCP_SPOT"

  # 00) Meta + provenance
  tick "write meta/versions"
  {
    echo "run_id=$RUN_ID"
    echo "created_utc=$(iso_utc)"
    echo "scenario=$SCENARIO"
    echo "ap=$AP_NAME"
    echo "band=$BAND"
    echo "ssid_label=$SSID_LABEL"
    echo "distance_label=$DISTANCE"
    echo "env_file=$ENV_FILE"
    echo "iface=$IFACE"
    echo "server_ip=$SERVER_IP"
    echo "iperf_port=$IPERF_PORT"
    echo "udp_rate=$UDP_RATE"
    echo "udp_seconds=$UDP_SECONDS"
    echo "udp_len=$UDP_LEN"
    echo "ping_count=$PING_COUNT"
    echo "ping_interval_requested=$PING_INTERVAL"
    echo "ping_interval_effective=$PING_INTERVAL_EFF"
    echo "ping_timeout=$PING_TIMEOUT"
    echo "settle_seconds=$SETTLE"
    echo "runs=$RUNS"
    echo "run_index=$ri"
    echo "tag=$RUN_TAG"
    echo "err_mode=$ERR_MODE"
    echo "dry_run=$DRY_RUN"
    echo "enable_tcp_spot=$ENABLE_TCP_SPOT"
    echo "tcp_spot_seconds=$TCP_SECONDS"
    echo "tcp_spot_parallel=$TCP_PARALLEL"
    if command -v git >/dev/null 2>&1 && [[ -d "$PROJ_ROOT/.git" ]]; then
      echo "git_commit=$(git -C "$PROJ_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
      echo "git_branch=$(git -C "$PROJ_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)"
      echo "git_dirty_files=$(git -C "$PROJ_ROOT" status --porcelain 2>/dev/null | wc -l | awk '{print $1}')"
    fi
  } >"$RUN_DIR/00_meta.txt" 2>&1

  {
    echo "created_utc=$(iso_utc)"
    echo "uname: $(uname -a 2>/dev/null || true)"
    echo ""
    echo "iperf3:"; iperf3 --version 2>/dev/null | head -n 3 || true
    echo ""
    echo "ping:"; ping -V 2>/dev/null | head -n 2 || true
    echo ""
    echo "iw:"; iw --version 2>/dev/null || iw -v 2>/dev/null || true
    echo ""
    echo "ip:"; ip -V 2>/dev/null || true
  } >"$RUN_DIR/01_versions.txt" 2>&1 || true

  # settle
  if [[ "$SETTLE" != "0" ]]; then
    tick "settle (stand still) for ${SETTLE}s"
    sleep "$SETTLE"
    
  else
    tick "settle skipped (0s)"
    
  fi

  # PHY/MAC snapshots before
  step "[T6] iw link BEFORE"      "$RUN_DIR/02_iw_link_before.txt"  iw dev "$IFACE" link
  step "[T6] iw station BEFORE"   "$RUN_DIR/03_station_before.txt"  iw dev "$IFACE" station dump
  step "[T6] iw dev info"         "$RUN_DIR/04_dev_info.txt"        iw dev "$IFACE" info
  step "[T6] iw reg get"          "$RUN_DIR/05_iw_reg_get.txt"      iw reg get

  SSID_ACTUAL="$(derive_ssid)"
  BSSID_ACTUAL="$(derive_bssid)"
  tick "[T6] record link identity"
  {
    echo "ssid_label=$SSID_LABEL"
    echo "ssid_actual=$SSID_ACTUAL"
    echo "bssid_actual=$BSSID_ACTUAL"
  } >"$RUN_DIR/06_link_identity.txt"
  

  if grep -qi "Not connected" "$RUN_DIR/02_iw_link_before.txt"; then
    warn_or_fail "Wi-Fi interface not connected at start (iw link says Not connected)"
  fi

  # ping baseline
  if [[ "$DRY_RUN" == "1" ]]; then
    tick "[T6] ping baseline to server (DRY_RUN)"
    echo "DRY_RUN" >"$RUN_DIR/07_ping_baseline_to_server.txt"
    
  else
    step "[T6] ping baseline to server" "$RUN_DIR/07_ping_baseline_to_server.txt" \
      ping -n -D -i "$PING_INTERVAL_EFF" -W "$PING_TIMEOUT" -c "$PING_COUNT" "$SERVER_IP"
  fi

  # UDP DL + UL
  if [[ "$DRY_RUN" == "1" ]]; then
    tick "[T6] iperf3 UDP DL/UL (DRY_RUN)"
    echo "{}" >"$RUN_DIR/08_iperf3_udp_DL.json"; : >"$RUN_DIR/08_iperf3_udp_DL_err.txt"
    echo "{}" >"$RUN_DIR/09_iperf3_udp_UL.json"; : >"$RUN_DIR/09_iperf3_udp_UL_err.txt"
    
  else
    if command -v timeout >/dev/null 2>&1; then
      step_json "[T6] iperf3 UDP DL" "$RUN_DIR/08_iperf3_udp_DL.json" "$RUN_DIR/08_iperf3_udp_DL_err.txt" \
        timeout $((UDP_SECONDS + 15)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$UDP_RATE" -l "$UDP_LEN" -t "$UDP_SECONDS" -R -J
      step_json "[T6] iperf3 UDP UL" "$RUN_DIR/09_iperf3_udp_UL.json" "$RUN_DIR/09_iperf3_udp_UL_err.txt" \
        timeout $((UDP_SECONDS + 15)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$UDP_RATE" -l "$UDP_LEN" -t "$UDP_SECONDS" -J
    else
      step_json "[T6] iperf3 UDP DL" "$RUN_DIR/08_iperf3_udp_DL.json" "$RUN_DIR/08_iperf3_udp_DL_err.txt" \
        iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$UDP_RATE" -l "$UDP_LEN" -t "$UDP_SECONDS" -R -J
      step_json "[T6] iperf3 UDP UL" "$RUN_DIR/09_iperf3_udp_UL.json" "$RUN_DIR/09_iperf3_udp_UL_err.txt" \
        iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$UDP_RATE" -l "$UDP_LEN" -t "$UDP_SECONDS" -J
    fi
  fi

  # Optional TCP spot-check
  if [[ "${ENABLE_TCP_SPOT}" == "1" ]]; then
    if [[ "$DRY_RUN" == "1" ]]; then
      tick "[T6] TCP spot-check DL/UL (DRY_RUN)"
      echo "{}" >"$RUN_DIR/10_iperf3_tcp_DL_spot.json"; : >"$RUN_DIR/10_iperf3_tcp_DL_spot_err.txt"
      echo "{}" >"$RUN_DIR/11_iperf3_tcp_UL_spot.json"; : >"$RUN_DIR/11_iperf3_tcp_UL_spot_err.txt"
      echo
    else
      if command -v timeout >/dev/null 2>&1; then
        step_json "[T6] TCP spot DL" "$RUN_DIR/10_iperf3_tcp_DL_spot.json" "$RUN_DIR/10_iperf3_tcp_DL_spot_err.txt" \
          timeout $((TCP_SECONDS + 15)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$TCP_SECONDS" -P "$TCP_PARALLEL" -R -J
        step_json "[T6] TCP spot UL" "$RUN_DIR/11_iperf3_tcp_UL_spot.json" "$RUN_DIR/11_iperf3_tcp_UL_spot_err.txt" \
          timeout $((TCP_SECONDS + 15)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$TCP_SECONDS" -P "$TCP_PARALLEL" -J
      else
        step_json "[T6] TCP spot DL" "$RUN_DIR/10_iperf3_tcp_DL_spot.json" "$RUN_DIR/10_iperf3_tcp_DL_spot_err.txt" \
          iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$TCP_SECONDS" -P "$TCP_PARALLEL" -R -J
        step_json "[T6] TCP spot UL" "$RUN_DIR/11_iperf3_tcp_UL_spot.json" "$RUN_DIR/11_iperf3_tcp_UL_spot_err.txt" \
          iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$TCP_SECONDS" -P "$TCP_PARALLEL" -J
      fi
    fi
  fi

  # PHY/MAC snapshots after
  step "[T6] iw link AFTER"     "$RUN_DIR/12_iw_link_after.txt"    iw dev "$IFACE" link
  step "[T6] iw station AFTER"  "$RUN_DIR/13_station_after.txt"    iw dev "$IFACE" station dump

  # validity flags (lightweight)
  tick "[T6] write validity flags"
  FLAGS="$RUN_DIR/14_validity_flags.txt"
  {
    echo "run_valid=1"
    echo "created_utc=$(iso_utc)"
    echo "ssid_label=$SSID_LABEL"
    echo "ssid_actual=$SSID_ACTUAL"
    echo "bssid_actual=$BSSID_ACTUAL"
  } >"$FLAGS"
  

  progress_done
  echo "  out: $RUN_DIR"

 
  if [[ "$ri" -lt "$RUNS" ]]; then
  sleep "$SLEEP_BETWEEN_RUNS"
  fi


done

cli_info "HEATMAP COMPLETED"
cli_kv "saved_under" "$OUT_BASE"
echo
