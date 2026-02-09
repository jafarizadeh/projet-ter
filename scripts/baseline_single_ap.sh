#!/usr/bin/env bash
set -euo pipefail
# ============================================================
# baseline_single_ap.sh — Single-AP raw acquisition (T1–T5) — minimal CLI
#
# Purpose
#   Run one complete “single AP” raw experiment bundle (T1–T5) for a given
#   distance/point, using a pre-generated env file from:
#     <project_root>/env/generated/
#
# Minimal run (recommended)
#   ./scripts/baseline_single_ap.sh --env-file <ap>_<band>.env --point <near|mid|far>
#
# Example
#   ./scripts/baseline_single_ap.sh --env-file AUT.env --point near
#
# Inputs (read)
#   - Env files (loaded in order):
#       1) <project_root>/env/common.env          (if present)
#       2) <project_root>/env/generated/<env-file>
#   - Live system tools/state on the client:
#       iw, ping, iperf3, ip, uname, (optional: git, nmcli)
#
# Required env keys (must exist via env/generated or common.env)
#   SCENARIO_DEFAULT, AP_NAME_DEFAULT, BAND
#   IFACE_DEFAULT, SSID_DEFAULT
#   AP_IP_DEFAULT, SERVER_IP_DEFAULT
#   IPERF_PORT_DEFAULT
#
# Outputs (write)
#   Raw run directory (immutable; one folder per run_id):
#     <project_root>/data/raw/<scenario>/baseline/<ap>/<band>/<point>/<run_id>/
#
# Produced artifacts (core)
#   00_meta.txt                   provenance + parameters (+ env_file path)
#   01_versions.txt               tool/system versions
#   02_iw_reg_get.txt             regulatory domain snapshot
#   03_link_before.txt            iw link (pre)
#   04_station_before.txt         iw station dump (pre)
#   04_link_identity.txt          ssid_actual / bssid_actual
#   05_ping_baseline_to_server.txt latency baseline (T4)
#   06_iperf3_tcp_DL.json         TCP downlink (T2) (+ *_err.txt)
#   07_iperf3_tcp_UL.json         TCP uplink   (T2) (+ *_err.txt)
#   08_iperf3_under_load.json     load phase   (T5) (+ *_err.txt)
#   09_ping_under_load_to_AP.txt  ping-to-AP under load (T5)
#   09b_ping_under_load_to_server.txt optional ping-to-server under load (T5)
#   10_link_after.txt             iw link (post)
#   11_station_after.txt          iw station dump (post)
#   13_validity_flags.txt         run_valid=0|1 + reasons (local sanity)
#
# Notes
#   - Designed to work with only: --env-file and --point.
#   - CLI overrides (if used) take precedence over env-file values.
#   - Never rewrites old runs; each run_id is timestamped (UTC).
# ============================================================

# -----------------------------
# Utilities
# -----------------------------
die(){ echo "ERROR: $*" >&2; exit 2; }
need_cmd(){ command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }
ts_utc(){ date -u +"%Y%m%dT%H%M%SZ"; }
iso_utc(){ date -u --iso-8601=seconds 2>/dev/null || date -u +"%Y-%m-%dT%H:%M:%SZ"; }

cli_info(){ echo "== $* =="; }
cli_kv(){ printf "  %-12s %s\n" "$1:" "$2"; }

log(){
  local msg="[$(iso_utc)] $*"
  if [[ -n "${RUN_LOG:-}" ]]; then
    echo "$msg" | tee -a "$RUN_LOG" >/dev/null
  else
    echo "$msg" >&2
  fi
}

warn_or_fail(){
  local msg="$1"
  if [[ "${ERR_MODE^^}" == "FAIL" ]]; then
    die "$msg"
  else
    if [[ -n "${RUN_LOG:-}" ]]; then
      echo "WARN : $msg" | tee -a "$RUN_LOG" >/dev/null
    else
      echo "WARN : $msg" >&2
    fi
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
  if [[ ! -s "$jout" ]]; then
    echo "{}" >"$jout" || true
  fi

  # IMPORTANT: prevent set -e from aborting the whole script in WARN mode
  if [[ "${ERR_MODE^^}" == "FAIL" ]]; then
    return $rc
  else
    return 0
  fi
}


json_valid(){
  local f="$1"
  if [[ ! -s "$f" ]]; then return 1; fi
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$f" <<'PY' >/dev/null 2>&1
import json,sys
p=sys.argv[1]
with open(p,'r',encoding='utf-8',errors='replace') as fp:
    json.load(fp)
PY
    return $?
  fi
  grep -q '"end"' "$f" 2>/dev/null
}

derive_ssid(){ iw dev "$IFACE" link 2>/dev/null | awk -F': ' '/SSID:/{print $2; exit}' || true; }
derive_bssid(){ iw dev "$IFACE" link 2>/dev/null | awk '/Connected to/{print $3; exit}' || true; }
derive_freq_mhz(){ iw dev "$IFACE" link 2>/dev/null | awk '/freq:/{print $2; exit}' || true; }

band_from_freq(){
  local f="${1:-}"
  [[ -n "$f" ]] || { echo ""; return; }
  awk -v mhz="$f" 'BEGIN{
    mhz += 0
    if      (mhz>=2400 && mhz<=2500) print "2p4g";
    else if (mhz>=4900 && mhz<=5900) print "5g";
    else if (mhz>=5925 && mhz<=7125) print "6g";
    else print "";
  }'
}

normalize_band(){
  local b="${1:-}"
  b="$(echo "$b" | tr '[:upper:]' '[:lower:]' | tr -d ' _-')"
  case "$b" in
    2.4g|24g|2p4g|2ghz4|2.4ghz) echo "2p4g" ;;
    5g|5ghz)                     echo "5g"   ;;
    6g|6ghz)                     echo "6g"   ;;
    *)                           echo "$b"   ;;
  esac
}

# -----------------------------
# Resolve project root
# -----------------------------
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT_DEFAULT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
PROJ_ROOT="${PROJ_ROOT:-$PROJ_ROOT_DEFAULT}"

# -----------------------------
# CLI (only --env-file and --point required; others optional)
# -----------------------------
ENV_FILE=""
POINT_CLI=""

# Optional overrides (remain empty unless user supplies)
SCENARIO_CLI=""
AP_NAME_CLI=""
BAND_CLI=""
TAG_CLI=""
RUNS_CLI=""
ERR_MODE_CLI=""
DRY_RUN_CLI=""
STRICT_LINK_GUARD="${STRICT_LINK_GUARD:-1}"  

SSID_CLI=""
IFACE_CLI=""
BSSID_CLI=""

AP_IP_CLI=""
SERVER_IP_CLI=""
IPERF_PORT_CLI=""

DUR_TCP_CLI=""
PARALLEL_CLI=""

PING_BASELINE_COUNT_CLI=""
PING_BASELINE_INTERVAL_CLI=""
PING_ECHO_TIMEOUT_CLI=""

PING_LOAD_SECONDS_CLI=""
PING_LOAD_INTERVAL_CLI=""
PING_LOAD_TO_SERVER_CLI=""
LOAD_MODE_CLI=""
LOAD_UDP_RATE_CLI=""

ENABLE_UDP_SWEEP_CLI=""
UDP_RATES_CSV_CLI=""
UDP_SWEEP_SECONDS_CLI=""
UDP_DIR_CLI=""

SLEEP_BETWEEN_RUNS_CLI=""

usage(){
  cat <<EOF
Usage (minimal):
  $0 --env-file <file.env> --point <near|mid|far>

Example:
  $0 --env-file AUT.env --point near
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env-file) ENV_FILE="$2"; shift 2;;
    --point) POINT_CLI="$2"; shift 2;;

    # Optional overrides (kept for flexibility)
    --scenario) SCENARIO_CLI="$2"; shift 2;;
    --ap) AP_NAME_CLI="$2"; shift 2;;
    --band) BAND_CLI="$2"; shift 2;;
    --tag) TAG_CLI="$2"; shift 2;;
    --runs) RUNS_CLI="$2"; shift 2;;
    --err-mode) ERR_MODE_CLI="$2"; shift 2;;
    --dry-run) DRY_RUN_CLI="$2"; shift 2;;

    --ssid) SSID_CLI="$2"; shift 2;;
    --iface) IFACE_CLI="$2"; shift 2;;
    --bssid) BSSID_CLI="$2"; shift 2;;

    --ap-ip) AP_IP_CLI="$2"; shift 2;;
    --server-ip) SERVER_IP_CLI="$2"; shift 2;;
    --iperf-port) IPERF_PORT_CLI="$2"; shift 2;;

    --dur-tcp) DUR_TCP_CLI="$2"; shift 2;;
    --parallel) PARALLEL_CLI="$2"; shift 2;;

    --ping-baseline-count) PING_BASELINE_COUNT_CLI="$2"; shift 2;;
    --ping-baseline-interval) PING_BASELINE_INTERVAL_CLI="$2"; shift 2;;
    --ping-echo-timeout) PING_ECHO_TIMEOUT_CLI="$2"; shift 2;;

    --ping-load-seconds) PING_LOAD_SECONDS_CLI="$2"; shift 2;;
    --ping-load-interval) PING_LOAD_INTERVAL_CLI="$2"; shift 2;;
    --ping-load-to-server) PING_LOAD_TO_SERVER_CLI="$2"; shift 2;;
    --load-mode) LOAD_MODE_CLI="$2"; shift 2;;
    --load-udp-rate) LOAD_UDP_RATE_CLI="$2"; shift 2;;

    --enable-udp-sweep) ENABLE_UDP_SWEEP_CLI="$2"; shift 2;;
    --udp-rates-csv) UDP_RATES_CSV_CLI="$2"; shift 2;;
    --udp-sweep-seconds) UDP_SWEEP_SECONDS_CLI="$2"; shift 2;;
    --udp-dir) UDP_DIR_CLI="$2"; shift 2;;

    --sleep-between-runs) SLEEP_BETWEEN_RUNS_CLI="$2"; shift 2;;

    -h|--help) usage; exit 0;;
    *) die "Unknown arg: $1";;
  esac
done

[[ -n "${ENV_FILE:-}" ]] || { usage; die "--env-file is required"; }
[[ -n "${POINT_CLI:-}" ]] || { usage; die "--point is required"; }

# -----------------------------
# Apply env files (common.env + env/generated/<env-file>)
# -----------------------------
ENV_DIR="$PROJ_ROOT/env"
COMMON_ENV="$ENV_DIR/common.env"
GENERATED_ENV_DIR="$ENV_DIR/generated"

# Load common.env first (if present)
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

# Load generated env
# shellcheck disable=SC1090
set -a; source "$ENV_FILE"; set +a

# -----------------------------
# Final config resolution (env defaults first, then CLI overrides)
# -----------------------------
PROJ_ROOT="${PROJ_ROOT:-$PROJ_ROOT_DEFAULT}"

SCENARIO="${SCENARIO_DEFAULT:-single-ap}"
AP_NAME="${AP_NAME_DEFAULT:-ap}"
BAND="${BAND:-${BAND_DEFAULT:-5g}}"
POINT="${POINT_DEFAULT:-near}"

SSID="${SSID_DEFAULT:-}"
IFACE="${IFACE_DEFAULT:-wlan0}"
BSSID="${BSSID_DEFAULT:-}"

AP_IP="${AP_IP:-${AP_IP_DEFAULT:-${AP_GW_IP:-${AP_MGMT_IP:-}}}}"
SERVER_IP="${SERVER_IP:-${SERVER_IP_DEFAULT:-${IPERF_SERVER_IP:-${SERVER_HOST_IP:-}}}}"
IPERF_PORT="${IPERF_PORT_DEFAULT:-5201}"

TAG="${TAG:-}"
RUNS="${RUNS:-10}"

DUR_TCP="${DUR_TCP:-60}"
PARALLEL="${PARALLEL:-4}"

PING_BASELINE_COUNT="${PING_BASELINE_COUNT:-${PING_BASELINE_COUNT_DEFAULT:-60}}"
PING_BASELINE_INTERVAL="${PING_BASELINE_INTERVAL:-${PING_BASELINE_INTERVAL_DEFAULT:-0.2}}"
PING_ECHO_TIMEOUT="${PING_ECHO_TIMEOUT:-${PING_ECHO_TIMEOUT_DEFAULT:-1}}"

PING_LOAD_SECONDS="${PING_LOAD_SECONDS:-${PING_LOAD_SECONDS_DEFAULT:-60}}"
PING_LOAD_INTERVAL="${PING_LOAD_INTERVAL:-${PING_LOAD_INTERVAL_DEFAULT:-0.2}}"
PING_LOAD_TO_SERVER="${PING_LOAD_TO_SERVER:-${PING_LOAD_TO_SERVER_DEFAULT:-1}}"

LOAD_MODE="${LOAD_MODE:-${LOAD_MODE_DEFAULT:-tcp}}"
LOAD_UDP_RATE="${LOAD_UDP_RATE:-${LOAD_UDP_RATE_DEFAULT:-200M}}"

ENABLE_UDP_SWEEP="${ENABLE_UDP_SWEEP:-${ENABLE_UDP_SWEEP_DEFAULT:-0}}"
UDP_RATES_CSV="${UDP_RATES_CSV:-${UDP_RATES_CSV_DEFAULT:-50M,100M,200M,300M,400M}}"
UDP_SWEEP_SECONDS="${UDP_SWEEP_SECONDS:-${UDP_SWEEP_SECONDS_DEFAULT:-30}}"
UDP_DIR="${UDP_DIR:-${UDP_DIR_DEFAULT:-ul}}"

SLEEP_BETWEEN_RUNS="${SLEEP_BETWEEN_RUNS:-${SLEEP_BETWEEN_RUNS_DEFAULT:-5}}"
ERR_MODE="${ERR_MODE:-${ERR_MODE_DEFAULT:-WARN}}"
DRY_RUN="${DRY_RUN:-0}"

# Apply CLI overrides (only if provided)
[[ -n "$SCENARIO_CLI" ]] && SCENARIO="$SCENARIO_CLI"
[[ -n "$AP_NAME_CLI" ]] && AP_NAME="$AP_NAME_CLI"
[[ -n "$BAND_CLI" ]] && BAND="$BAND_CLI"
POINT="$POINT_CLI"  # required and should override env always

[[ -n "$TAG_CLI" ]] && TAG="$TAG_CLI"
[[ -n "$RUNS_CLI" ]] && RUNS="$RUNS_CLI"
[[ -n "$ERR_MODE_CLI" ]] && ERR_MODE="$ERR_MODE_CLI"
ERR_MODE="${ERR_MODE^^}"
[[ -n "$DRY_RUN_CLI" ]] && DRY_RUN="$DRY_RUN_CLI"

[[ -n "$SSID_CLI" ]] && SSID="$SSID_CLI"
[[ -n "$IFACE_CLI" ]] && IFACE="$IFACE_CLI"
[[ -n "$BSSID_CLI" ]] && BSSID="$BSSID_CLI"

[[ -n "$AP_IP_CLI" ]] && AP_IP="$AP_IP_CLI"
[[ -n "$SERVER_IP_CLI" ]] && SERVER_IP="$SERVER_IP_CLI"
[[ -n "$IPERF_PORT_CLI" ]] && IPERF_PORT="$IPERF_PORT_CLI"

[[ -n "$DUR_TCP_CLI" ]] && DUR_TCP="$DUR_TCP_CLI"
[[ -n "$PARALLEL_CLI" ]] && PARALLEL="$PARALLEL_CLI"

[[ -n "$PING_BASELINE_COUNT_CLI" ]] && PING_BASELINE_COUNT="$PING_BASELINE_COUNT_CLI"
[[ -n "$PING_BASELINE_INTERVAL_CLI" ]] && PING_BASELINE_INTERVAL="$PING_BASELINE_INTERVAL_CLI"
[[ -n "$PING_ECHO_TIMEOUT_CLI" ]] && PING_ECHO_TIMEOUT="$PING_ECHO_TIMEOUT_CLI"

[[ -n "$PING_LOAD_SECONDS_CLI" ]] && PING_LOAD_SECONDS="$PING_LOAD_SECONDS_CLI"
[[ -n "$PING_LOAD_INTERVAL_CLI" ]] && PING_LOAD_INTERVAL="$PING_LOAD_INTERVAL_CLI"
[[ -n "$PING_LOAD_TO_SERVER_CLI" ]] && PING_LOAD_TO_SERVER="$PING_LOAD_TO_SERVER_CLI"
[[ -n "$LOAD_MODE_CLI" ]] && LOAD_MODE="$LOAD_MODE_CLI"
[[ -n "$LOAD_UDP_RATE_CLI" ]] && LOAD_UDP_RATE="$LOAD_UDP_RATE_CLI"

[[ -n "$ENABLE_UDP_SWEEP_CLI" ]] && ENABLE_UDP_SWEEP="$ENABLE_UDP_SWEEP_CLI"
[[ -n "$UDP_RATES_CSV_CLI" ]] && UDP_RATES_CSV="$UDP_RATES_CSV_CLI"
[[ -n "$UDP_SWEEP_SECONDS_CLI" ]] && UDP_SWEEP_SECONDS="$UDP_SWEEP_SECONDS_CLI"
[[ -n "$UDP_DIR_CLI" ]] && UDP_DIR="$UDP_DIR_CLI"

[[ -n "$SLEEP_BETWEEN_RUNS_CLI" ]] && SLEEP_BETWEEN_RUNS="$SLEEP_BETWEEN_RUNS_CLI"

# -----------------------------
# Validate
# -----------------------------
ERR_MODE="${ERR_MODE^^}"
[[ "$ERR_MODE" == "WARN" || "$ERR_MODE" == "FAIL" ]] || die "--err-mode must be WARN or FAIL"

[[ -n "$POINT" ]] || die "point is required"

if [[ -z "${BAND// }" ]]; then
  # optional: derive from FREQ_MHZ_DEFAULT if available
  if [[ -n "${FREQ_MHZ_DEFAULT:-}" ]]; then
    if awk "BEGIN{exit !(${FREQ_MHZ_DEFAULT}>=2400 && ${FREQ_MHZ_DEFAULT}<=2500)}"; then
      BAND="2p4g"
    elif awk "BEGIN{exit !(${FREQ_MHZ_DEFAULT}>=4900 && ${FREQ_MHZ_DEFAULT}<=5900)}"; then
      BAND="5g"
    elif awk "BEGIN{exit !(${FREQ_MHZ_DEFAULT}>=5925 && ${FREQ_MHZ_DEFAULT}<=7125)}"; then
      BAND="6g"
    fi
  fi
fi

if [[ -z "${BAND// }" ]]; then
  warn_or_fail "BAND is empty; output path will use 'unknown-band'"
  BAND="unknown-band"
fi

[[ -n "$IFACE" ]] || die "iface is required"
[[ -n "$SSID" ]] || warn_or_fail "SSID is empty (recommended to set SSID_DEFAULT in env/generated)"
[[ -n "$AP_IP" ]] || die "AP_IP is required (set AP_IP_DEFAULT in env/generated or AP_IP in common.env)"
[[ -n "$SERVER_IP" ]] || die "SERVER_IP is required (set SERVER_IP_DEFAULT in env/generated or SERVER_IP in common.env)"

UDP_DIR="${UDP_DIR,,}"
LOAD_MODE="${LOAD_MODE,,}"
[[ "$UDP_DIR" == "ul" || "$UDP_DIR" == "dl" ]] || die "--udp-dir must be ul or dl"
[[ "$LOAD_MODE" == "tcp" || "$LOAD_MODE" == "udp" ]] || die "--load-mode must be tcp or udp"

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

PING_BASELINE_INTERVAL_EFFECTIVE="$(clamp_ping_interval "$PING_BASELINE_INTERVAL")"
PING_LOAD_INTERVAL_EFFECTIVE="$(clamp_ping_interval "$PING_LOAD_INTERVAL")"
if [[ "$PING_BASELINE_INTERVAL_EFFECTIVE" != "$PING_BASELINE_INTERVAL" ]]; then
  warn_or_fail "ping-baseline-interval clamped to $PING_BASELINE_INTERVAL_EFFECTIVE (need root for <0.2s)"
fi
if [[ "$PING_LOAD_INTERVAL_EFFECTIVE" != "$PING_LOAD_INTERVAL" ]]; then
  warn_or_fail "ping-load-interval clamped to $PING_LOAD_INTERVAL_EFFECTIVE (need root for <0.2s)"
fi

# -----------------------------
# Output base (as requested)
# -----------------------------
OUT_BASE="$PROJ_ROOT/data/raw/$SCENARIO/baseline/$AP_NAME/$BAND/$POINT"
mkdir -p "$OUT_BASE"
cli_info "baseline_single_ap (T1–T5) starting"
cli_kv "env-file" "$ENV_FILE"
cli_kv "scenario" "$SCENARIO"
cli_kv "ap" "$AP_NAME"
cli_kv "band" "$BAND"
cli_kv "point" "$POINT"
cli_kv "iface" "$IFACE"
cli_kv "ssid" "${SSID:-<empty>}"
cli_kv "server" "$SERVER_IP:$IPERF_PORT"
cli_kv "ap_ip" "$AP_IP"
cli_kv "runs" "$RUNS"
cli_kv "out_base" "$OUT_BASE"
echo

# -----------------------------
# Run loop
# -----------------------------
for ((ri=1; ri<=RUNS; ri++)); do
  RUN_TAG="$TAG"
  if [[ -z "${RUN_TAG// }" ]]; then
    RUN_TAG="${AP_NAME}_${BAND}_${POINT}"
  fi

  RUN_ID="${RUN_TAG}_r$(printf "%02d" "$ri")_$(ts_utc)"
  RUN_DIR="$OUT_BASE/$RUN_ID"
  mkdir -p "$RUN_DIR"
  cli_info "Run $ri/$RUNS"
  cli_kv "run_id" "$RUN_ID"
  cli_kv "dir" "$RUN_DIR"

  RUN_LOG="$RUN_DIR/00_console.log"
  : >"$RUN_LOG"

  log "Starting run: $RUN_ID"
  log "Output dir: $RUN_DIR"
  log "err_mode=$ERR_MODE dry_run=$DRY_RUN"
  log "env_file=$ENV_FILE"

  # 00) Meta + provenance
  {
    echo "run_id=$RUN_ID"
    echo "created_utc=$(iso_utc)"
    echo "scenario=$SCENARIO"
    echo "ap=$AP_NAME"
    echo "band=$BAND"
    echo "point=$POINT"
    echo "tag=$RUN_TAG"
    echo "env_file=$ENV_FILE"

    echo "iface=$IFACE"
    echo "ssid_expected=$SSID"
    echo "bssid_expected=$BSSID"

    echo "ap_ip=$AP_IP"
    echo "server_ip=$SERVER_IP"
    echo "iperf_port=$IPERF_PORT"

    echo "dur_tcp=$DUR_TCP"
    echo "parallel=$PARALLEL"

    echo "ping_baseline_count=$PING_BASELINE_COUNT"
    echo "ping_baseline_interval_requested=$PING_BASELINE_INTERVAL"
    echo "ping_baseline_interval_effective=$PING_BASELINE_INTERVAL_EFFECTIVE"
    echo "ping_echo_timeout=$PING_ECHO_TIMEOUT"

    echo "ping_load_seconds=$PING_LOAD_SECONDS"
    echo "ping_load_interval_requested=$PING_LOAD_INTERVAL"
    echo "ping_load_interval_effective=$PING_LOAD_INTERVAL_EFFECTIVE"
    echo "ping_load_to_server=$PING_LOAD_TO_SERVER"
    echo "load_mode=$LOAD_MODE"
    echo "load_udp_rate=$LOAD_UDP_RATE"

    echo "enable_udp_sweep=$ENABLE_UDP_SWEEP"
    echo "udp_rates_csv=$UDP_RATES_CSV"
    echo "udp_sweep_seconds=$UDP_SWEEP_SECONDS"
    echo "udp_dir=$UDP_DIR"

    echo "sleep_between_runs=$SLEEP_BETWEEN_RUNS"
    echo "err_mode=$ERR_MODE"
    echo "dry_run=$DRY_RUN"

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
    if command -v nmcli >/dev/null 2>&1; then
      echo ""; echo "nmcli:"; nmcli --version 2>/dev/null || true
    fi
  } >"$RUN_DIR/01_versions.txt" 2>&1 || true

  run_best_effort "$RUN_DIR/02_iw_reg_get.txt" iw reg get

  # ---- PRE-FLIGHT LINK GUARD ----
  if [[ "${STRICT_LINK_GUARD}" == "1" ]]; then
    SSID_ACTUAL_PRE="$(derive_ssid)"
    BSSID_ACTUAL_PRE="$(derive_bssid)"
    FREQ_ACTUAL_PRE="$(derive_freq_mhz)"
    BAND_ACTUAL_PRE="$(band_from_freq "$FREQ_ACTUAL_PRE")"

    BAND_EXPECTED_NORM="$(normalize_band "$BAND")"
    BAND_ACTUAL_NORM="$(normalize_band "$BAND_ACTUAL_PRE")"

    [[ -n "$SSID_ACTUAL_PRE" ]] || die "Preflight: interface $IFACE not connected (SSID empty)."
    [[ -n "$BAND_ACTUAL_NORM" ]] || warn_or_fail "Preflight: could not infer live band from freq=$FREQ_ACTUAL_PRE"

    # mismatch band -> fail/warn
    if [[ -n "$BAND_EXPECTED_NORM" && -n "$BAND_ACTUAL_NORM" && "$BAND_EXPECTED_NORM" != "$BAND_ACTUAL_NORM" ]]; then
      warn_or_fail "Preflight mismatch: expected BAND=$BAND_EXPECTED_NORM but live BAND=$BAND_ACTUAL_NORM (freq=${FREQ_ACTUAL_PRE:-?}, ssid=${SSID_ACTUAL_PRE:-?})"
      if [[ "${ERR_MODE^^}" == "WARN" ]]; then
        # echo "SKIPPED: band mismatch" >"$RUN_DIR/13_validity_flags.txt"
        # continue
        :
      fi
    fi

    # mismatch ssid (if expected is set)
    if [[ -n "${SSID:-}" && -n "$SSID_ACTUAL_PRE" && "$SSID_ACTUAL_PRE" != "$SSID" ]]; then
      warn_or_fail "Preflight mismatch: expected SSID='$SSID' but live SSID='$SSID_ACTUAL_PRE'"
    fi

    # mismatch bssid (if expected is set)
    if [[ -n "${BSSID:-}" && -n "$BSSID_ACTUAL_PRE" && "${BSSID_ACTUAL_PRE,,}" != "${BSSID,,}" ]]; then
      warn_or_fail "Preflight mismatch: expected BSSID='$BSSID' but live BSSID='$BSSID_ACTUAL_PRE'"
    fi
fi

  # [T1]
  run_best_effort "$RUN_DIR/03_link_before.txt" iw dev "$IFACE" link
  run_best_effort "$RUN_DIR/04_station_before.txt" iw dev "$IFACE" station dump

  SSID_ACTUAL="$(derive_ssid)"
  BSSID_ACTUAL_NOW="$(derive_bssid)"
  {
    echo "ssid_actual=$SSID_ACTUAL"
    echo "bssid_actual=$BSSID_ACTUAL_NOW"
  } >"$RUN_DIR/04_link_identity.txt"

  # [T4]
  if [[ "$DRY_RUN" == "1" ]]; then
    echo "DRY_RUN" >"$RUN_DIR/05_ping_baseline_to_server.txt"
  else
    run_best_effort "$RUN_DIR/05_ping_baseline_to_server.txt" \
      ping -n -D -i "$PING_BASELINE_INTERVAL_EFFECTIVE" -W "$PING_ECHO_TIMEOUT" -c "$PING_BASELINE_COUNT" "$SERVER_IP"
  fi

  # [T2]
  if [[ "$DRY_RUN" == "1" ]]; then
    echo "{}" >"$RUN_DIR/06_iperf3_tcp_DL.json"
    echo "{}" >"$RUN_DIR/07_iperf3_tcp_UL.json"
    : >"$RUN_DIR/06_iperf3_tcp_DL_err.txt"
    : >"$RUN_DIR/07_iperf3_tcp_UL_err.txt"
  else
    if command -v timeout >/dev/null 2>&1; then
      run_json_cmd "$RUN_DIR/06_iperf3_tcp_DL.json" "$RUN_DIR/06_iperf3_tcp_DL_err.txt" \
        timeout $((DUR_TCP + 15)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$DUR_TCP" -P "$PARALLEL" -R -J || true
    else
      run_json_cmd "$RUN_DIR/06_iperf3_tcp_DL.json" "$RUN_DIR/06_iperf3_tcp_DL_err.txt" \
        iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$DUR_TCP" -P "$PARALLEL" -R -J || true
    fi

    if command -v timeout >/dev/null 2>&1; then
      run_json_cmd "$RUN_DIR/07_iperf3_tcp_UL.json" "$RUN_DIR/07_iperf3_tcp_UL_err.txt" \
        timeout $((DUR_TCP + 15)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$DUR_TCP" -P "$PARALLEL" -J
    else
      run_json_cmd "$RUN_DIR/07_iperf3_tcp_UL.json" "$RUN_DIR/07_iperf3_tcp_UL_err.txt" \
        iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$DUR_TCP" -P "$PARALLEL" -J
    fi
  fi

  # [T3] (optional, controlled by ENABLE_UDP_SWEEP*)
  if [[ "$ENABLE_UDP_SWEEP" == "1" && "$DRY_RUN" != "1" ]]; then
    IFS=',' read -r -a UDP_RATES <<<"$UDP_RATES_CSV"
    for rate in "${UDP_RATES[@]}"; do
      rate_trim="$(echo "$rate" | xargs)"
      [[ -n "${rate_trim// }" ]] || continue
      safe_label="$(echo "$rate_trim" | sed 's/\./_/g')"
      out_json="$RUN_DIR/12_udp_${safe_label}.json"
      out_err="$RUN_DIR/12_udp_${safe_label}_err.txt"

      if [[ "$UDP_DIR" == "dl" ]]; then
        if command -v timeout >/dev/null 2>&1; then
          run_json_cmd "$out_json" "$out_err" \
            timeout $((UDP_SWEEP_SECONDS + 15)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$rate_trim" -t "$UDP_SWEEP_SECONDS" -R -J
        else
          run_json_cmd "$out_json" "$out_err" \
            iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$rate_trim" -t "$UDP_SWEEP_SECONDS" -R -J
        fi
      else
        if command -v timeout >/dev/null 2>&1; then
          run_json_cmd "$out_json" "$out_err" \
            timeout $((UDP_SWEEP_SECONDS + 15)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$rate_trim" -t "$UDP_SWEEP_SECONDS" -J
        else
          run_json_cmd "$out_json" "$out_err" \
            iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$rate_trim" -t "$UDP_SWEEP_SECONDS" -J
        fi
      fi
    done
  fi

  # [T5]
  if [[ "$DRY_RUN" == "1" ]]; then
    echo "{}" >"$RUN_DIR/08_iperf3_under_load.json"
    : >"$RUN_DIR/08_iperf3_under_load_err.txt"
    echo "DRY_RUN" >"$RUN_DIR/09_ping_under_load_to_AP.txt"
    echo "DRY_RUN" >"$RUN_DIR/09b_ping_under_load_to_server.txt"
  else
    LOAD_JSON="$RUN_DIR/08_iperf3_under_load.json"
    LOAD_ERR="$RUN_DIR/08_iperf3_under_load_err.txt"

    (
      if [[ "$LOAD_MODE" == "udp" ]]; then
        if [[ "$UDP_DIR" == "dl" ]]; then
          if command -v timeout >/dev/null 2>&1; then
            timeout $((PING_LOAD_SECONDS + 15)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$LOAD_UDP_RATE" -t "$PING_LOAD_SECONDS" -R -J
          else
            iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$LOAD_UDP_RATE" -t "$PING_LOAD_SECONDS" -R -J
          fi
        else
          if command -v timeout >/dev/null 2>&1; then
            timeout $((PING_LOAD_SECONDS + 15)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$LOAD_UDP_RATE" -t "$PING_LOAD_SECONDS" -J
          else
            iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$LOAD_UDP_RATE" -t "$PING_LOAD_SECONDS" -J
          fi
        fi
      else
        if command -v timeout >/dev/null 2>&1; then
          timeout $((PING_LOAD_SECONDS + 15)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$PING_LOAD_SECONDS" -P "$PARALLEL" -J
        else
          iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$PING_LOAD_SECONDS" -P "$PARALLEL" -J
        fi
      fi
    ) >"$LOAD_JSON" 2>"$LOAD_ERR" || true &
    LOAD_PID=$!

    (
      ping -n -D -i "$PING_LOAD_INTERVAL_EFFECTIVE" -W "$PING_ECHO_TIMEOUT" -w "$PING_LOAD_SECONDS" "$AP_IP" \
        >"$RUN_DIR/09_ping_under_load_to_AP.txt" 2>&1 || true
    ) &
    PING_AP_PID=$!

    if [[ "$PING_LOAD_TO_SERVER" == "1" ]]; then
      (
        ping -n -D -i "$PING_LOAD_INTERVAL_EFFECTIVE" -W "$PING_ECHO_TIMEOUT" -w "$PING_LOAD_SECONDS" "$SERVER_IP" \
          >"$RUN_DIR/09b_ping_under_load_to_server.txt" 2>&1 || true
      ) &
      PING_SRV_PID=$!
    else
      echo "PING_LOAD_TO_SERVER=0; skipped" >"$RUN_DIR/09b_ping_under_load_to_server.txt"
      PING_SRV_PID=""
    fi

    wait "$PING_AP_PID" 2>/dev/null || true
    [[ -n "${PING_SRV_PID:-}" ]] && wait "$PING_SRV_PID" 2>/dev/null || true
    wait "$LOAD_PID" 2>/dev/null || true

    [[ -s "$LOAD_JSON" ]] || echo "{}" >"$LOAD_JSON"
  fi

  run_best_effort "$RUN_DIR/10_link_after.txt" iw dev "$IFACE" link
  run_best_effort "$RUN_DIR/11_station_after.txt" iw dev "$IFACE" station dump

  RUN_VALID="1"
  FLAGS="$RUN_DIR/13_validity_flags.txt"
  {
    echo "run_valid=1"
    echo "created_utc=$(iso_utc)"
    echo "ssid_expected=$SSID"
    echo "ssid_actual=$SSID_ACTUAL"
    echo "bssid_expected=$BSSID"
    echo "bssid_actual=$BSSID_ACTUAL_NOW"
  } >"$FLAGS"

  hard_files=(
    "00_meta.txt"
    "01_versions.txt"
    "02_iw_reg_get.txt"
    "03_link_before.txt"
    "04_station_before.txt"
    "04_link_identity.txt"
    "05_ping_baseline_to_server.txt"
    "06_iperf3_tcp_DL.json"
    "07_iperf3_tcp_UL.json"
    "08_iperf3_under_load.json"
    "09_ping_under_load_to_AP.txt"
    "10_link_after.txt"
    "11_station_after.txt"
    "13_validity_flags.txt"
  )
  for f in "${hard_files[@]}"; do
    if [[ ! -s "$RUN_DIR/$f" ]]; then
      echo "EMPTY_OR_MISSING=$f" >>"$FLAGS"
      RUN_VALID="0"
    fi
  done

  if [[ -n "${SSID:-}" && -n "${SSID_ACTUAL:-}" && "$SSID_ACTUAL" != "$SSID" ]]; then
    echo "MISMATCH:ssid_expected=$SSID ssid_actual=$SSID_ACTUAL" >>"$FLAGS"
    RUN_VALID="0"
  fi
  if [[ -n "${BSSID:-}" && -n "${BSSID_ACTUAL_NOW:-}" && "${BSSID_ACTUAL_NOW,,}" != "${BSSID,,}" ]]; then
    echo "MISMATCH:bssid_expected=$BSSID bssid_actual=$BSSID_ACTUAL_NOW" >>"$FLAGS"
    RUN_VALID="0"
  fi

  if ! json_valid "$RUN_DIR/06_iperf3_tcp_DL.json"; then
    echo "JSON_SUSPECT=06_iperf3_tcp_DL.json" >>"$FLAGS"
    RUN_VALID="0"
  fi
  if ! json_valid "$RUN_DIR/07_iperf3_tcp_UL.json"; then
    echo "JSON_SUSPECT=07_iperf3_tcp_UL.json" >>"$FLAGS"
    RUN_VALID="0"
  fi
  if ! json_valid "$RUN_DIR/08_iperf3_under_load.json"; then
    echo "JSON_SUSPECT=08_iperf3_under_load.json" >>"$FLAGS"
    RUN_VALID="0"
  fi

  if [[ "$RUN_VALID" != "1" ]]; then
    tmpf="$RUN_DIR/.flags.tmp"
    awk 'BEGIN{done=0} {if($0=="run_valid=1" && !done){print "run_valid=0"; done=1} else print $0}' \
      "$FLAGS" >"$tmpf" && mv "$tmpf" "$FLAGS"
  fi

  log "Completed run: $RUN_ID (run_valid=$RUN_VALID)"
  if [[ "$RUN_VALID" == "1" ]]; then
    echo "  status      OK (run_valid=1)"
  else
    echo "  status      WARN (run_valid=0)  -> see: $FLAGS"
  fi
  echo


  if [[ "$ri" -lt "$RUNS" ]]; then
    log "Sleeping $SLEEP_BETWEEN_RUNS seconds between runs"
    sleep "$SLEEP_BETWEEN_RUNS"
  fi
done

cli_info "ALL RUNS COMPLETED"
cli_kv "runs_done" "$RUNS"
cli_kv "saved_under" "$OUT_BASE"
echo "Files are stored in per-run folders under the path above."

