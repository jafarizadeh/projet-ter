#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# baseline_dual_ap.sh — Dual-AP Baseline (T1–T5-equivalent) — raw acquisition
# AUT-B / Dual-AP testbed (2× Cisco C9115AXI-E) — Chapter 9
#
# Purpose (Thesis)
#   Short-run baseline campaign for each (band × position × preset × profile) condition.
#   The script performs a compact, repeatable measurement sequence to characterize:
#     - TCP downlink/uplink throughput (iperf3)
#     - Baseline RTT to the server (ping)
#     - RTT under sustained load (ping under-load) while a load stream is active
#     - Optional UDP capacity sweep across multiple offered rates (iperf3 -u)
#     - Association identity and continuity (SSID/BSSID, AP1/AP2 mapping)
#
# Measurement sequence (per RUN)
#   Preflight / identity:
#     - Verify association on IFACE (SSID, optional BSSID lock)
#     - Capture iw link + station dump before and after the run
#     - Start a BSSID/PHY timeline sampler (CSV) during the run
#   Core tests:
#     [T4] ping baseline to SERVER_IP (RTT without throughput load)
#     [T2] iperf3 TCP DL (reverse, server->client) then TCP UL (client->server)
#     [T5] under-load phase:
#          - Start a load stream to SERVER_IP (TCP or UDP, configurable)
#          - Concurrently ping AP_IP (and optionally SERVER_IP) during the load window
#     [UDP sweep] optional:
#          - iperf3 UDP at multiple offered rates (default: 50M,100M,200M,300M,400M)
#          - Direction selectable (UL default; DL via -R)
#
# Inputs / parameters (precedence)
#   - Recommended: provide --env-file (or --env) for stable lab defaults.
#   - Resolution / precedence: CLI flags > values in env-file > script defaults.
#
# Key CLI inputs
#   Labels / test matrix:
#     --scenario <id>   --campaign <id>   --band <2p4g|5g|6g>
#     --position <ap1_near|overlap|ap2_near>   --preset <C0|C1|C2>   --profile <R0|R1|R2>
#   Wi-Fi / endpoints:
#     --ssid <SSID>   --bssid-lock <BSSID>   --iface <iface>
#     --ap-ip <ip>    --server-ip <ip>       --iperf-port <port>
#   Repetition:
#     --runs <N>
#   TCP tests:
#     --dur-tcp <sec>  --parallel <N>
#   Under-load phase:
#     --load-mode <tcp|udp>   --load-udp-rate <rate>
#     --ping-load-seconds <sec>   --ping-load-interval <sec>   --ping-load-to-server <0|1>
#   Ping baseline:
#     --ping-baseline-count <N>   --ping-baseline-interval <sec>   --ping-echo-timeout <sec>
#   UDP sweep:
#     --enable-udp-sweep <0|1>   --udp-rates-csv <csv>   --udp-sweep-seconds <sec>   --udp-dir <ul|dl>
#   Controls:
#     --err-mode <WARN|FAIL>   --dry-run <0|1>
#   AP mapping:
#     --ap1-bssids-csv <csv>   --ap2-bssids-csv <csv>
#
# Outputs (artifact layout)
#   Base directory:
#     $PROJ_ROOT/data/raw/<scenario>/baseline/<campaign>/<band>/<position>/<RUN_ID>/
#   Each RUN directory includes, among others:
#     00_console.log              (captured stdout/stderr of the run)
#     00_meta.txt                 (resolved parameters)
#     01_versions.txt             (tool versions)
#     02_iw_reg_get.txt           (regulatory info)
#     03_link_before.txt / 10_link_after.txt
#     04_station_before.txt / 11_station_after.txt
#     04b_bssid_timeline.csv      (association/timeline sampler)
#     04c_ap_mapping.txt          (AP1/AP2 mapping based on BSSID lists)
#     05_ping_baseline_to_server.txt
#     06_iperf3_tcp_DL.json (+ err)
#     07_iperf3_tcp_UL.json (+ err)
#     08_iperf3_under_load.json (+ err)
#     09_ping_under_load_to_AP.txt
#     09b_ping_under_load_to_server.txt (optional)
#     12_udp_<rate>.json (+ err)  (optional sweep artifacts)
#     13_validity_flags.txt       (run validity + missing/empty checks)
#     14_connected_ap_post.txt
#
# Notes
#   - This script does NOT configure APs; SSIDs/presets/profiles must already be applied.
#   - Ping intervals <0.2s may be clamped to 0.2s when not running as root (Linux ping).
#
# ============================================================

die(){ echo "ERROR: $*" >&2; exit 2; }
warn(){ echo "WARN:  $*" >&2; }
need_cmd(){ command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }

iso_utc(){ date -u --iso-8601=seconds 2>/dev/null || date -u +"%Y-%m-%dT%H:%M:%SZ"; }
ts_utc(){ date +"%Y%m%dT%H%M%S"; }

cli_info(){ echo "== $* =="; }
cli_kv(){ printf "%-22s : %s\n" "$1" "$2"; }

# -------- helpers to parse iw --------
extract_ssid_from_iwlink(){ awk -F': ' '/SSID:/{print $2; exit}'; }
extract_bssid_from_iwlink(){ awk '/Connected to/{print $3; exit}'; }
extract_freq_from_iwlink(){ awk '/freq:/{print $2; exit}'; }

derive_iwlink(){ iw dev "$IFACE" link 2>/dev/null || true; }
derive_ssid(){ local l; l="$(derive_iwlink)"; [[ -n "$l" ]] || return 0; echo "$l" | extract_ssid_from_iwlink || true; }
derive_bssid(){ local l; l="$(derive_iwlink)"; [[ -n "$l" ]] || return 0; echo "$l" | extract_bssid_from_iwlink || true; }
derive_freq_mhz(){ local l; l="$(derive_iwlink)"; [[ -n "$l" ]] || return 0; echo "$l" | extract_freq_from_iwlink || true; }

normalize_band(){
  local b="${1,,}"; b="${b// /}"
  case "$b" in
    2p4|2p4g|2.4|2.4g|24g|2g4|2_4g) echo "2p4g" ;;
    5|5g|5ghz) echo "5g" ;;
    6|6g|6ghz) echo "6g" ;;
    *) echo "" ;;
  esac
}

band_from_freq(){
  local f="${1:-}"; [[ -n "$f" ]] || { echo ""; return 0; }
  if awk "BEGIN{exit !($f>=2400 && $f<=2500)}"; then echo "2p4g"; return 0; fi
  if awk "BEGIN{exit !($f>=4900 && $f<=5900)}"; then echo "5g"; return 0; fi
  if awk "BEGIN{exit !($f>=5925 && $f<=7125)}"; then echo "6g"; return 0; fi
  echo ""
}

clamp_ping_interval(){
  local req="${1:-1}"
  if awk "BEGIN{exit !($req<0.2)}"; then
    if [[ "$(id -u)" != "0" ]]; then echo "0.2"; return 0; fi
  fi
  echo "$req"
}

run_best_effort(){
  local out="$1"; shift
  { "$@" ; } >"$out" 2>&1 || true
}

step_json(){
  local label="$1" json="$2" err="$3"; shift 3
  echo "-- $label"
  ( "$@" ) >"$json" 2>"$err" || true
  [[ -s "$json" ]] || echo "{}" >"$json"
}

csv_escape(){
  local s="${1:-}"
  s="${s//\"/\"\"}"
  printf "\"%s\"" "$s"
}

# -------- AP mapping --------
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

# -------- BSSID timeline sampler --------
bssid_timeline_start(){
  local out="$1" interval="${2:-1}"
  echo "utc_ts,ssid,bssid,freq_mhz,band,signal_dbm,tx_bitrate,rx_bitrate" >"$out"
  (
    while true; do
      local l ssid bssid freq band sig tx rx
      l="$(iw dev "$IFACE" link 2>/dev/null || true)"
      if echo "$l" | grep -q "Not connected"; then
        ssid=""; bssid=""; freq=""; band=""; sig=""; tx=""; rx=""
      else
        ssid="$(echo "$l" | extract_ssid_from_iwlink || true)"
        bssid="$(echo "$l" | extract_bssid_from_iwlink || true)"
        freq="$(echo "$l" | extract_freq_from_iwlink || true)"
        band="$(band_from_freq "$freq" || true)"
        sig="$(awk '/signal:/{print $2; exit}' <<<"$l" 2>/dev/null || true)"
        tx="$(awk -F': ' '/tx bitrate:/{print $2; exit}' <<<"$l" 2>/dev/null || true)"
        rx="$(awk -F': ' '/rx bitrate:/{print $2; exit}' <<<"$l" 2>/dev/null || true)"
      fi
      printf "%s,%s,%s,%s,%s,%s,%s,%s\n" \
        "$(iso_utc)" \
        "$(csv_escape "$ssid")" \
        "$(csv_escape "$bssid")" \
        "$(csv_escape "$freq")" \
        "$(csv_escape "$band")" \
        "$(csv_escape "$sig")" \
        "$(csv_escape "$tx")" \
        "$(csv_escape "$rx")" >>"$out"
      sleep "$interval" || true
    done
  ) >/dev/null 2>&1 </dev/null &
  echo $!
}

# ============================================================
# Paths / defaults
# ============================================================
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT_GUESS="$(cd -- "$SCRIPT_DIR/../.." && pwd)"   # project root is 2 levels up from scripts/dual_ap
PROJ_ROOT="${PROJ_ROOT:-$PROJ_ROOT_GUESS}"

ENV_FILE=""
ENV_NAME=""
ENV_DIR="${ENV_DIR:-$PROJ_ROOT/env/generated}"

usage(){
  cat <<EOF
baseline_dual_ap.sh — Dual-AP Baseline raw acquisition (AUT-B)

USAGE:
  $(basename "$0") --env-file <ENV> [options]
  $(basename "$0") --env <NAME> [options]

ENV:
  --env <name>              Shorthand: load from \$ENV_DIR/<name>.env
  --env-file <path|name>    Source env file.
                            - If <name> has no '/', it is resolved as: \$ENV_DIR/<name>
                            - Default ENV_DIR: \$PROJ_ROOT/env/generated

CORE OPTIONS:
  --preset <C0|C1|C2>
  --position <ap1_near|overlap|ap2_near>
  --profile <R0|R1|R2>
  --band <2p4g|5g|6g>        Optional; derived from iw link if omitted
  --ssid <ssid>              Optional override (normally from env)
  --bssid-lock <bssid>       Optional lock to a specific BSSID
  --iface <iface>            Default from env or wlan0
  --ap-ip <ip>               Ping target during under-load (prefer AP mgmt IP, not router)
  --server-ip <ip>           iperf3 server
  --iperf-port <port>        Default 5201
  --runs <N>                 Default 10

TRAFFIC:
  --dur-tcp <sec>            TCP test duration (default 60)
  --parallel <N>             iperf3 parallel streams (default 4)
  --load-mode <tcp|udp>      Under-load mode (default tcp)
  --load-udp-rate <rate>     Under-load UDP rate (default 200M)

PING:
  --ping-baseline-count <N>
  --ping-baseline-interval <sec>
  --ping-echo-timeout <sec>
  --ping-load-seconds <sec>
  --ping-load-interval <sec>
  --ping-load-to-server <0|1>

UDP SWEEP:
  --enable-udp-sweep <0|1>
  --udp-rates-csv <csv>
  --udp-sweep-seconds <sec>
  --udp-dir <dl|ul>

AP MAPPING:
  --ap1-bssids-csv <csv>
  --ap2-bssids-csv <csv>

CONTROL:
  --err-mode <WARN|FAIL>     Default WARN
  --dry-run <0|1>            Default 0

EXAMPLES:
  # Recommended: pass only env filename (resolved under env/generated)
  $(basename "$0") --env-file AUT_B_5G_R0.env --preset C0 --position ap2_near --profile R0 --ap-ip 192.168.1.227

  # Pass full path explicitly
  $(basename "$0") --env-file ../../env/generated/AUT_B_5G_R0.env --preset C0 --position ap1_near --profile R0

EOF
}

# ============================================================
# CLI parsing (store CLI overrides separately)
# ============================================================
CLI_SCENARIO=""; CLI_CAMPAIGN=""; CLI_BAND=""; CLI_POSITION=""; CLI_PRESET=""; CLI_PROFILE=""
CLI_SSID=""; CLI_BSSID_LOCK=""; CLI_IFACE=""; CLI_AP_IP=""; CLI_SERVER_IP=""; CLI_IPERF_PORT=""
CLI_RUNS=""; CLI_DUR_TCP=""; CLI_PARALLEL=""
CLI_PING_BASELINE_COUNT=""; CLI_PING_BASELINE_INTERVAL=""; CLI_PING_ECHO_TIMEOUT=""
CLI_PING_LOAD_SECONDS=""; CLI_PING_LOAD_INTERVAL=""; CLI_PING_LOAD_TO_SERVER=""
CLI_LOAD_MODE=""; CLI_LOAD_UDP_RATE=""
CLI_ENABLE_UDP_SWEEP=""; CLI_UDP_RATES_CSV=""; CLI_UDP_SWEEP_SECONDS=""; CLI_UDP_DIR=""
CLI_AP1_BSSIDS_CSV=""; CLI_AP2_BSSIDS_CSV=""
CLI_SLEEP_BETWEEN_RUNS=""; CLI_ERR_MODE=""; CLI_DRY_RUN=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) ENV_NAME="${2:-}"; shift 2 ;;
    --env-file) ENV_FILE="${2:-}"; shift 2 ;;

    --scenario) CLI_SCENARIO="${2:-}"; shift 2 ;;
    --campaign) CLI_CAMPAIGN="${2:-}"; shift 2 ;;
    --band) CLI_BAND="${2:-}"; shift 2 ;;
    --position|--point) CLI_POSITION="${2:-}"; shift 2 ;;
    --preset) CLI_PRESET="${2:-}"; shift 2 ;;
    --profile) CLI_PROFILE="${2:-}"; shift 2 ;;
    --ssid) CLI_SSID="${2:-}"; shift 2 ;;
    --bssid-lock) CLI_BSSID_LOCK="${2:-}"; shift 2 ;;
    --iface) CLI_IFACE="${2:-}"; shift 2 ;;
    --ap-ip) CLI_AP_IP="${2:-}"; shift 2 ;;
    --server-ip) CLI_SERVER_IP="${2:-}"; shift 2 ;;
    --iperf-port) CLI_IPERF_PORT="${2:-}"; shift 2 ;;
    --runs) CLI_RUNS="${2:-}"; shift 2 ;;

    --dur-tcp) CLI_DUR_TCP="${2:-}"; shift 2 ;;
    --parallel) CLI_PARALLEL="${2:-}"; shift 2 ;;

    --ping-baseline-count) CLI_PING_BASELINE_COUNT="${2:-}"; shift 2 ;;
    --ping-baseline-interval) CLI_PING_BASELINE_INTERVAL="${2:-}"; shift 2 ;;
    --ping-echo-timeout) CLI_PING_ECHO_TIMEOUT="${2:-}"; shift 2 ;;

    --ping-load-seconds) CLI_PING_LOAD_SECONDS="${2:-}"; shift 2 ;;
    --ping-load-interval) CLI_PING_LOAD_INTERVAL="${2:-}"; shift 2 ;;
    --ping-load-to-server) CLI_PING_LOAD_TO_SERVER="${2:-}"; shift 2 ;;

    --load-mode) CLI_LOAD_MODE="${2:-}"; shift 2 ;;
    --load-udp-rate) CLI_LOAD_UDP_RATE="${2:-}"; shift 2 ;;

    --enable-udp-sweep) CLI_ENABLE_UDP_SWEEP="${2:-}"; shift 2 ;;
    --udp-rates-csv) CLI_UDP_RATES_CSV="${2:-}"; shift 2 ;;
    --udp-sweep-seconds) CLI_UDP_SWEEP_SECONDS="${2:-}"; shift 2 ;;
    --udp-dir) CLI_UDP_DIR="${2:-}"; shift 2 ;;

    --ap1-bssids-csv) CLI_AP1_BSSIDS_CSV="${2:-}"; shift 2 ;;
    --ap2-bssids-csv) CLI_AP2_BSSIDS_CSV="${2:-}"; shift 2 ;;

    --sleep-between-runs) CLI_SLEEP_BETWEEN_RUNS="${2:-}"; shift 2 ;;
    --err-mode) CLI_ERR_MODE="${2:-}"; shift 2 ;;
    --dry-run) CLI_DRY_RUN="${2:-}"; shift 2 ;;

    -h|--help) usage; exit 0 ;;
    *) die "Unknown arg: $1 (use --help)" ;;
  esac
done

# ============================================================
# Resolve env file from --env or --env-file
# ============================================================
if [[ -n "${ENV_NAME:-}" && -z "${ENV_FILE:-}" ]]; then
  cand1="$ENV_DIR/${ENV_NAME}.env"
  base="$ENV_NAME"; base="${base/_R/R}"     # fallback: AUT_B_5G_R0 -> AUT_B_5GR0
  cand2="$ENV_DIR/${base}.env"
  if [[ -f "$cand1" ]]; then
    ENV_FILE="$cand1"
  elif [[ -f "$cand2" ]]; then
    ENV_FILE="$cand2"
  else
    die "Env name '$ENV_NAME' not found. Tried: $cand1 and $cand2"
  fi
fi

# NEW: allow --env-file to be passed as a bare filename (no slash)
if [[ -n "${ENV_FILE:-}" && "$ENV_FILE" != */* ]]; then
  ENV_FILE="$ENV_DIR/$ENV_FILE"
fi

# Source env-file once (if provided)
if [[ -n "${ENV_FILE:-}" ]]; then
  [[ -f "$ENV_FILE" ]] || die "Env file not found: $ENV_FILE"
  # shellcheck disable=SC1090
  source "$ENV_FILE"
else
  warn "No --env/--env-file provided. Proceeding with only environment/defaults. (Recommended: use --env-file <name>.env)"
fi

# ============================================================
# Apply defaults (env > defaults), then apply CLI overrides (CLI wins)
# ============================================================
SCENARIO="${SCENARIO:-${SCENARIO_DEFAULT:-dual-ap}}"
CAMPAIGN="${CAMPAIGN:-${CAMPAIGN_DEFAULT:-autb}}"

BAND="${BAND:-${BAND_DEFAULT:-}}"
POSITION="${POSITION:-${POINT:-${POINT_DEFAULT:-ap1_near}}}"
PRESET="${PRESET:-${PRESET_DEFAULT:-C2}}"
PROFILE="${PROFILE:-${PROFILE_DEFAULT:-R0}}"

SSID="${SSID:-${SSID_DEFAULT:-}}"
BSSID_LOCK="${BSSID_LOCK:-${BSSID_LOCK_DEFAULT:-}}"
IFACE="${IFACE:-${IFACE_DEFAULT:-wlan0}}"

AP_IP="${AP_IP:-${AP_IP_DEFAULT:-}}"
SERVER_IP="${SERVER_IP:-${SERVER_IP_DEFAULT:-}}"
IPERF_PORT="${IPERF_PORT:-${IPERF_PORT_DEFAULT:-5201}}"

RUNS="${RUNS:-${RUNS_DEFAULT:-10}}"
DUR_TCP="${DUR_TCP:-${DUR_TCP_DEFAULT:-60}}"
PARALLEL="${PARALLEL:-${PARALLEL_DEFAULT:-4}}"

PING_BASELINE_COUNT="${PING_BASELINE_COUNT:-${PING_BASELINE_COUNT_DEFAULT:-60}}"
PING_BASELINE_INTERVAL="${PING_BASELINE_INTERVAL:-${PING_BASELINE_INTERVAL_DEFAULT:-0.2}}"
PING_ECHO_TIMEOUT="${PING_ECHO_TIMEOUT:-${PING_ECHO_TIMEOUT_DEFAULT:-1}}"

PING_LOAD_SECONDS="${PING_LOAD_SECONDS:-${PING_LOAD_SECONDS_DEFAULT:-60}}"
PING_LOAD_INTERVAL="${PING_LOAD_INTERVAL:-${PING_LOAD_INTERVAL_DEFAULT:-0.2}}"
PING_LOAD_TO_SERVER="${PING_LOAD_TO_SERVER:-${PING_LOAD_TO_SERVER_DEFAULT:-1}}"

LOAD_MODE="${LOAD_MODE:-${LOAD_MODE_DEFAULT:-tcp}}"
LOAD_UDP_RATE="${LOAD_UDP_RATE:-${LOAD_UDP_RATE_DEFAULT:-200M}}"

ENABLE_UDP_SWEEP="${ENABLE_UDP_SWEEP:-${ENABLE_UDP_SWEEP_DEFAULT:-1}}"
UDP_RATES_CSV="${UDP_RATES_CSV:-${UDP_RATES_CSV_DEFAULT:-50M,100M,200M,300M,400M}}"
UDP_SWEEP_SECONDS="${UDP_SWEEP_SECONDS:-${UDP_SWEEP_SECONDS_DEFAULT:-30}}"
UDP_DIR="${UDP_DIR:-${UDP_DIR_DEFAULT:-ul}}"

SLEEP_BETWEEN_RUNS="${SLEEP_BETWEEN_RUNS:-${SLEEP_BETWEEN_RUNS_DEFAULT:-5}}"
ERR_MODE="${ERR_MODE:-${ERR_MODE_DEFAULT:-WARN}}"
DRY_RUN="${DRY_RUN:-${DRY_RUN_DEFAULT:-0}}"

AP1_BSSIDS_CSV="${AP1_BSSIDS_CSV:-${AP1_BSSIDS_CSV_DEFAULT:-}}"
AP2_BSSIDS_CSV="${AP2_BSSIDS_CSV:-${AP2_BSSIDS_CSV_DEFAULT:-}}"

STRICT_LINK_GUARD="${STRICT_LINK_GUARD:-${STRICT_LINK_GUARD_DEFAULT:-1}}"
ALLOW_EITHER_AP_IN_BASELINE="${ALLOW_EITHER_AP_IN_BASELINE:-${ALLOW_EITHER_AP_IN_BASELINE_DEFAULT:-1}}"
EXPECT_AP_FROM_POSITION="${EXPECT_AP_FROM_POSITION:-${EXPECT_AP_FROM_POSITION_DEFAULT:-1}}"
BSSID_TIMELINE_INTERVAL="${BSSID_TIMELINE_INTERVAL:-${BSSID_TIMELINE_INTERVAL_DEFAULT:-1}}"

# Apply CLI overrides (if provided)
[[ -n "$CLI_SCENARIO" ]] && SCENARIO="$CLI_SCENARIO"
[[ -n "$CLI_CAMPAIGN" ]] && CAMPAIGN="$CLI_CAMPAIGN"
[[ -n "$CLI_BAND" ]] && BAND="$CLI_BAND"
[[ -n "$CLI_POSITION" ]] && POSITION="$CLI_POSITION"
[[ -n "$CLI_PRESET" ]] && PRESET="$CLI_PRESET"
[[ -n "$CLI_PROFILE" ]] && PROFILE="$CLI_PROFILE"
[[ -n "$CLI_SSID" ]] && SSID="$CLI_SSID"
[[ -n "$CLI_BSSID_LOCK" ]] && BSSID_LOCK="$CLI_BSSID_LOCK"
[[ -n "$CLI_IFACE" ]] && IFACE="$CLI_IFACE"
[[ -n "$CLI_AP_IP" ]] && AP_IP="$CLI_AP_IP"
[[ -n "$CLI_SERVER_IP" ]] && SERVER_IP="$CLI_SERVER_IP"
[[ -n "$CLI_IPERF_PORT" ]] && IPERF_PORT="$CLI_IPERF_PORT"
[[ -n "$CLI_RUNS" ]] && RUNS="$CLI_RUNS"
[[ -n "$CLI_DUR_TCP" ]] && DUR_TCP="$CLI_DUR_TCP"
[[ -n "$CLI_PARALLEL" ]] && PARALLEL="$CLI_PARALLEL"
[[ -n "$CLI_PING_BASELINE_COUNT" ]] && PING_BASELINE_COUNT="$CLI_PING_BASELINE_COUNT"
[[ -n "$CLI_PING_BASELINE_INTERVAL" ]] && PING_BASELINE_INTERVAL="$CLI_PING_BASELINE_INTERVAL"
[[ -n "$CLI_PING_ECHO_TIMEOUT" ]] && PING_ECHO_TIMEOUT="$CLI_PING_ECHO_TIMEOUT"
[[ -n "$CLI_PING_LOAD_SECONDS" ]] && PING_LOAD_SECONDS="$CLI_PING_LOAD_SECONDS"
[[ -n "$CLI_PING_LOAD_INTERVAL" ]] && PING_LOAD_INTERVAL="$CLI_PING_LOAD_INTERVAL"
[[ -n "$CLI_PING_LOAD_TO_SERVER" ]] && PING_LOAD_TO_SERVER="$CLI_PING_LOAD_TO_SERVER"
[[ -n "$CLI_LOAD_MODE" ]] && LOAD_MODE="$CLI_LOAD_MODE"
[[ -n "$CLI_LOAD_UDP_RATE" ]] && LOAD_UDP_RATE="$CLI_LOAD_UDP_RATE"
[[ -n "$CLI_ENABLE_UDP_SWEEP" ]] && ENABLE_UDP_SWEEP="$CLI_ENABLE_UDP_SWEEP"
[[ -n "$CLI_UDP_RATES_CSV" ]] && UDP_RATES_CSV="$CLI_UDP_RATES_CSV"
[[ -n "$CLI_UDP_SWEEP_SECONDS" ]] && UDP_SWEEP_SECONDS="$CLI_UDP_SWEEP_SECONDS"
[[ -n "$CLI_UDP_DIR" ]] && UDP_DIR="$CLI_UDP_DIR"
[[ -n "$CLI_AP1_BSSIDS_CSV" ]] && AP1_BSSIDS_CSV="$CLI_AP1_BSSIDS_CSV"
[[ -n "$CLI_AP2_BSSIDS_CSV" ]] && AP2_BSSIDS_CSV="$CLI_AP2_BSSIDS_CSV"
[[ -n "$CLI_SLEEP_BETWEEN_RUNS" ]] && SLEEP_BETWEEN_RUNS="$CLI_SLEEP_BETWEEN_RUNS"
[[ -n "$CLI_ERR_MODE" ]] && ERR_MODE="$CLI_ERR_MODE"
[[ -n "$CLI_DRY_RUN" ]] && DRY_RUN="$CLI_DRY_RUN"

# Normalize PROJ_ROOT (absolute)
PROJ_ROOT="$(cd -- "$PROJ_ROOT" && pwd)"

fail_or_warn(){ if [[ "${ERR_MODE^^}" == "FAIL" ]]; then die "$*"; else warn "$*"; fi; }

# NEW: Sanity check — env filename should match SSID (project convention)
if [[ -n "${ENV_FILE:-}" && -n "${SSID:-}" ]]; then
  env_base="$(basename "$ENV_FILE")"
  env_base="${env_base%.env}"
  if [[ "$env_base" != "$SSID" ]]; then
    fail_or_warn "Env/SSID mismatch: env_file='$env_base' but SSID='$SSID' (naming convention expects identical)"
  fi
fi

# ============================================================
# Validate prereqs + normalize parameters
# ============================================================
need_cmd date; need_cmd mkdir; need_cmd awk; need_cmd sed; need_cmd grep; need_cmd ip; need_cmd iw; need_cmd ping; need_cmd iperf3; need_cmd id
command -v timeout >/dev/null 2>&1 || true
command -v nmcli  >/dev/null 2>&1 || true
command -v git    >/dev/null 2>&1 || true

ERR_MODE="${ERR_MODE^^}"
[[ "$ERR_MODE" == "WARN" || "$ERR_MODE" == "FAIL" ]] || die "--err-mode must be WARN|FAIL"

LOAD_MODE="${LOAD_MODE,,}"
[[ "$LOAD_MODE" == "tcp" || "$LOAD_MODE" == "udp" ]] || die "--load-mode must be tcp|udp"

UDP_DIR="${UDP_DIR,,}"
[[ "$UDP_DIR" == "dl" || "$UDP_DIR" == "ul" ]] || die "--udp-dir must be dl|ul"

# Derive BAND if empty from live freq/env probe
if [[ -z "${BAND// }" ]]; then
  if [[ -n "${FREQ_MHZ_DEFAULT:-}" ]]; then
    BAND="$(band_from_freq "$FREQ_MHZ_DEFAULT")"
  else
    BAND="$(band_from_freq "$(derive_freq_mhz)")"
  fi
fi
BAND="$(normalize_band "$BAND")"
[[ -n "${BAND// }" ]] || BAND="unknown-band"

[[ -n "${IFACE:-}" ]] || die "IFACE is required"
[[ -n "${AP_IP:-}" ]] || die "AP_IP is required (set AP_IP_DEFAULT in env/common.env or env file, or pass --ap-ip)"
[[ -n "${SERVER_IP:-}" ]] || die "SERVER_IP is required (set SERVER_IP_DEFAULT in env/common.env or env file, or pass --server-ip)"

PING_BASELINE_INTERVAL_EFFECTIVE="$(clamp_ping_interval "$PING_BASELINE_INTERVAL")"
PING_LOAD_INTERVAL_EFFECTIVE="$(clamp_ping_interval "$PING_LOAD_INTERVAL")"

# Build mapping lists
mapfile -t AP1_BSSID_LIST < <(csv_to_array_lower "$AP1_BSSIDS_CSV" || true)
mapfile -t AP2_BSSID_LIST < <(csv_to_array_lower "$AP2_BSSIDS_CSV" || true)

# Output base
OUT_BASE="$PROJ_ROOT/data/raw/$SCENARIO/baseline/$CAMPAIGN/$BAND/$POSITION/$PRESET"
mkdir -p "$OUT_BASE"

cli_info "baseline_dual_ap starting"
cli_kv "env-file" "${ENV_FILE:-<none>}"
cli_kv "scenario" "$SCENARIO"
cli_kv "campaign" "$CAMPAIGN"
cli_kv "band" "$BAND"
cli_kv "position" "$POSITION"
cli_kv "preset" "$PRESET"
cli_kv "profile" "$PROFILE"
cli_kv "iface" "$IFACE"
cli_kv "ssid" "${SSID:-<empty>}"
cli_kv "bssid_lock" "${BSSID_LOCK:-<none>}"
cli_kv "server" "$SERVER_IP:$IPERF_PORT"
cli_kv "ap_ip" "$AP_IP"
cli_kv "runs" "$RUNS"
cli_kv "out_base" "$OUT_BASE"
echo

expected_ap_from_position(){
  local p="${POSITION,,}"
  [[ "$EXPECT_AP_FROM_POSITION" == "1" ]] || { echo ""; return 0; }
  if echo "$p" | grep -q "ap1"; then echo "AP1"; return 0; fi
  if echo "$p" | grep -q "ap2"; then echo "AP2"; return 0; fi
  echo ""
}
EXPECTED_AP_POS="$(expected_ap_from_position || true)"

# ============================================================
# Main loop
# ============================================================
for r in $(seq 1 "$RUNS"); do
  rpad="$(printf "r%02d" "$r")"
  RUN_ID="${CAMPAIGN}_${BAND}_${POSITION}_${PRESET}_${PROFILE}_${rpad}_$(ts_utc)"
  RUN_DIR="$OUT_BASE/$RUN_ID"
  mkdir -p "$RUN_DIR"

  # Capture everything for this run into 00_console.log (still echoes to terminal via tee)
  exec > >(tee -a "$RUN_DIR/00_console.log") 2>&1

  echo
  cli_info "RUN $r/$RUNS: $RUN_ID"
  echo

  TIMELINE_CSV="$RUN_DIR/04b_bssid_timeline.csv"
  TIMELINE_PID=""
  if [[ "$DRY_RUN" == "0" ]]; then
    TIMELINE_PID="$(bssid_timeline_start "$TIMELINE_CSV" "$BSSID_TIMELINE_INTERVAL")"
  else
    echo "utc_ts,ssid,bssid,freq_mhz,band,signal_dbm,tx_bitrate,rx_bitrate" >"$TIMELINE_CSV"
    echo "$(iso_utc),\"DRY_RUN\",,,,,," >>"$TIMELINE_CSV"
  fi

  {
    echo "run_id=$RUN_ID"
    echo "created_utc=$(iso_utc)"
    echo "scenario=$SCENARIO"
    echo "campaign=$CAMPAIGN"
    echo "band=$BAND"
    echo "position=$POSITION"
    echo "preset=$PRESET"
    echo "profile=$PROFILE"
    echo "env_file=${ENV_FILE:-}"
    echo "proj_root=$PROJ_ROOT"
    echo "iface=$IFACE"
    echo "ssid_expected=$SSID"
    echo "bssid_lock=$BSSID_LOCK"
    echo "ap_ip=$AP_IP"
    echo "server_ip=$SERVER_IP"
    echo "iperf_port=$IPERF_PORT"
  } >"$RUN_DIR/00_meta.txt" 2>&1

  run_best_effort "$RUN_DIR/01_versions.txt" bash -lc 'uname -a; echo; iperf3 --version | head -n 3; echo; ping -V | head -n 2; echo; iw --version 2>/dev/null || iw -v 2>/dev/null || true; echo; ip -V'
  run_best_effort "$RUN_DIR/02_iw_reg_get.txt" iw reg get

  CUR_LINK="$(derive_iwlink)"
  if echo "$CUR_LINK" | grep -q "Not connected"; then
    fail_or_warn "Preflight: interface $IFACE not connected (iw link says Not connected)"
  fi

  SSID_ACTUAL_PRE="$(echo "$CUR_LINK" | extract_ssid_from_iwlink 2>/dev/null || true)"
  BSSID_ACTUAL_PRE="$(echo "$CUR_LINK" | extract_bssid_from_iwlink 2>/dev/null || true)"
  FREQ_ACTUAL_PRE="$(echo "$CUR_LINK" | extract_freq_from_iwlink 2>/dev/null || true)"
  BAND_ACTUAL_PRE="$(band_from_freq "$FREQ_ACTUAL_PRE" || true)"
  BAND_ACTUAL_NORM="$(normalize_band "$BAND_ACTUAL_PRE")"

  if [[ "$STRICT_LINK_GUARD" == "1" ]]; then
    [[ -n "${SSID_ACTUAL_PRE:-}" ]] || fail_or_warn "Preflight: SSID empty (not associated?)"
    if [[ -n "${SSID:-}" && "${SSID_ACTUAL_PRE:-}" != "$SSID" ]]; then
      fail_or_warn "Preflight: SSID mismatch (expected '$SSID', current '${SSID_ACTUAL_PRE:-<none>}')"
    fi
    if [[ -n "$BAND_ACTUAL_NORM" && "$BAND" != "unknown-band" && "$BAND_ACTUAL_NORM" != "$BAND" ]]; then
      fail_or_warn "Preflight: band mismatch (expected '$BAND', current '$BAND_ACTUAL_NORM', freq='${FREQ_ACTUAL_PRE:-?}')"
    fi
    if [[ -n "${BSSID_LOCK:-}" && "${BSSID_ACTUAL_PRE,,}" != "${BSSID_LOCK,,}" ]]; then
      fail_or_warn "Preflight: BSSID lock mismatch (expected '$BSSID_LOCK', current '${BSSID_ACTUAL_PRE:-<none>}')"
    fi
  fi

  CONNECTED_AP_PRE="$(map_bssid_to_ap "$BSSID_ACTUAL_PRE")"
  {
    echo "ssid_actual_pre=$SSID_ACTUAL_PRE"
    echo "bssid_actual_pre=$BSSID_ACTUAL_PRE"
    echo "freq_mhz_pre=$FREQ_ACTUAL_PRE"
    echo "band_actual_pre=$BAND_ACTUAL_PRE"
    echo "connected_ap_pre=$CONNECTED_AP_PRE"
    echo "ap1_bssids_csv=$AP1_BSSIDS_CSV"
    echo "ap2_bssids_csv=$AP2_BSSIDS_CSV"
  } >"$RUN_DIR/04c_ap_mapping.txt"

  if [[ -n "${EXPECTED_AP_POS:-}" && "$CONNECTED_AP_PRE" != "unknown" && "$CONNECTED_AP_PRE" != "$EXPECTED_AP_POS" ]]; then
    fail_or_warn "Preflight: position '$POSITION' expects '$EXPECTED_AP_POS' but currently '$CONNECTED_AP_PRE' (bssid=$BSSID_ACTUAL_PRE)"
  fi

  run_best_effort "$RUN_DIR/03_link_before.txt" iw dev "$IFACE" link
  run_best_effort "$RUN_DIR/04_station_before.txt" iw dev "$IFACE" station dump

  {
    echo "ssid_expected=$SSID"
    echo "ssid_actual=$SSID_ACTUAL_PRE"
    echo "bssid_expected=$BSSID_LOCK"
    echo "bssid_actual=$BSSID_ACTUAL_PRE"
    echo "connected_ap=$CONNECTED_AP_PRE"
  } >"$RUN_DIR/04_link_identity.txt"

  # T4 ping baseline
  if [[ "$DRY_RUN" == "1" ]]; then
    echo "DRY_RUN" >"$RUN_DIR/05_ping_baseline_to_server.txt"
  else
    ping -n -D -i "$PING_BASELINE_INTERVAL_EFFECTIVE" -W "$PING_ECHO_TIMEOUT" -c "$PING_BASELINE_COUNT" "$SERVER_IP" \
      >"$RUN_DIR/05_ping_baseline_to_server.txt" 2>&1 || true
  fi

  # T2 TCP DL + UL
  if [[ "$DRY_RUN" == "1" ]]; then
    echo "{}" >"$RUN_DIR/06_iperf3_tcp_DL.json"; : >"$RUN_DIR/06_iperf3_tcp_DL_err.txt"
    echo "{}" >"$RUN_DIR/07_iperf3_tcp_UL.json"; : >"$RUN_DIR/07_iperf3_tcp_UL_err.txt"
  else
    if command -v timeout >/dev/null 2>&1; then
      step_json "[T2] iperf3 TCP DL (reverse)" "$RUN_DIR/06_iperf3_tcp_DL.json" "$RUN_DIR/06_iperf3_tcp_DL_err.txt" \
        timeout $((DUR_TCP + 15)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$DUR_TCP" -P "$PARALLEL" -R -J
      step_json "[T2] iperf3 TCP UL" "$RUN_DIR/07_iperf3_tcp_UL.json" "$RUN_DIR/07_iperf3_tcp_UL_err.txt" \
        timeout $((DUR_TCP + 15)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$DUR_TCP" -P "$PARALLEL" -J
    else
      step_json "[T2] iperf3 TCP DL (reverse)" "$RUN_DIR/06_iperf3_tcp_DL.json" "$RUN_DIR/06_iperf3_tcp_DL_err.txt" \
        iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$DUR_TCP" -P "$PARALLEL" -R -J
      step_json "[T2] iperf3 TCP UL" "$RUN_DIR/07_iperf3_tcp_UL.json" "$RUN_DIR/07_iperf3_tcp_UL_err.txt" \
        iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$DUR_TCP" -P "$PARALLEL" -J
    fi
  fi

  # T5 under-load + ping under load
  if [[ "$DRY_RUN" == "1" ]]; then
    echo "{}" >"$RUN_DIR/08_iperf3_under_load.json"; : >"$RUN_DIR/08_iperf3_under_load_err.txt"
    echo "DRY_RUN" >"$RUN_DIR/09_ping_under_load_to_AP.txt"
    echo "DRY_RUN" >"$RUN_DIR/09b_ping_under_load_to_server.txt"
  else
    LOAD_JSON="$RUN_DIR/08_iperf3_under_load.json"
    LOAD_ERR="$RUN_DIR/08_iperf3_under_load_err.txt"

    # --- CLI: announce all concurrent traffic in under-load phase ---
    if [[ "$LOAD_MODE" == "udp" ]]; then
      echo "-- [T5] under-load: iperf3 UDP (UL) rate=$LOAD_UDP_RATE (t=${PING_LOAD_SECONDS}s)"
    else
      echo "-- [T5] under-load: iperf3 TCP (UL) P=$PARALLEL (t=${PING_LOAD_SECONDS}s)"
    fi
    echo "-- [T5] ping under-load: AP     (w=${PING_LOAD_SECONDS}s i=${PING_LOAD_INTERVAL_EFFECTIVE}s)"
    if [[ "$PING_LOAD_TO_SERVER" == "1" ]]; then
      echo "-- [T5] ping under-load: SERVER (w=${PING_LOAD_SECONDS}s i=${PING_LOAD_INTERVAL_EFFECTIVE}s)"
    else
      echo "-- [T5] ping under-load: SERVER disabled (PING_LOAD_TO_SERVER=0)"
    fi

    (
      if [[ "$LOAD_MODE" == "udp" ]]; then
        timeout $((PING_LOAD_SECONDS + 15)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$LOAD_UDP_RATE" -t "$PING_LOAD_SECONDS" -J
      else
        timeout $((PING_LOAD_SECONDS + 15)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$PING_LOAD_SECONDS" -P "$PARALLEL" -J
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

  # Optional UDP sweep
  if [[ "$ENABLE_UDP_SWEEP" == "1" ]]; then
    IFS=',' read -r -a RATES <<<"${UDP_RATES_CSV// /}"
    for rate in "${RATES[@]}"; do
      rate="${rate// /}"; [[ -n "$rate" ]] || continue
      outj="$RUN_DIR/12_udp_${rate}.json"
      oute="$RUN_DIR/12_udp_${rate}_err.txt"
      if [[ "$DRY_RUN" == "1" ]]; then
        echo "{}" >"$outj"; : >"$oute"
      else
        if command -v timeout >/dev/null 2>&1; then
          if [[ "$UDP_DIR" == "dl" ]]; then
            step_json "[UDP] $rate DL" "$outj" "$oute" \
              timeout $((UDP_SWEEP_SECONDS + 15)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$rate" -t "$UDP_SWEEP_SECONDS" -R -J
          else
            step_json "[UDP] $rate UL" "$outj" "$oute" \
              timeout $((UDP_SWEEP_SECONDS + 15)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$rate" -t "$UDP_SWEEP_SECONDS" -J
          fi
        else
          if [[ "$UDP_DIR" == "dl" ]]; then
            step_json "[UDP] $rate DL" "$outj" "$oute" \
              iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$rate" -t "$UDP_SWEEP_SECONDS" -R -J
          else
            step_json "[UDP] $rate UL" "$outj" "$oute" \
              iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$rate" -t "$UDP_SWEEP_SECONDS" -J
          fi
        fi
      fi
    done
  fi

  run_best_effort "$RUN_DIR/10_link_after.txt" iw dev "$IFACE" link
  run_best_effort "$RUN_DIR/11_station_after.txt" iw dev "$IFACE" station dump

  if [[ -n "${TIMELINE_PID:-}" ]]; then
    kill "$TIMELINE_PID" 2>/dev/null || true
    wait "$TIMELINE_PID" 2>/dev/null || true
  fi

  BSSID_ACTUAL_POST="$(derive_bssid)"
  SSID_ACTUAL_POST="$(derive_ssid)"
  CONNECTED_AP_POST="$(map_bssid_to_ap "$BSSID_ACTUAL_POST")"
  {
    echo "ssid_actual_post=$SSID_ACTUAL_POST"
    echo "bssid_actual_post=$BSSID_ACTUAL_POST"
    echo "connected_ap_post=$CONNECTED_AP_POST"
  } >"$RUN_DIR/14_connected_ap_post.txt"

  FLAGS="$RUN_DIR/13_validity_flags.txt"
  RUN_VALID="1"
  {
    echo "run_valid=1"
    echo "created_utc=$(iso_utc)"
    echo "ssid_expected=$SSID"
    echo "ssid_actual_pre=$SSID_ACTUAL_PRE"
    echo "ssid_actual_post=$SSID_ACTUAL_POST"
    echo "bssid_lock=$BSSID_LOCK"
    echo "bssid_actual_pre=$BSSID_ACTUAL_PRE"
    echo "bssid_actual_post=$BSSID_ACTUAL_POST"
    echo "connected_ap_pre=$CONNECTED_AP_PRE"
    echo "connected_ap_post=$CONNECTED_AP_POST"
  } >"$FLAGS"

  hard_files=(
    "00_meta.txt" "01_versions.txt" "02_iw_reg_get.txt" "03_link_before.txt"
    "04_station_before.txt" "04_link_identity.txt" "04b_bssid_timeline.csv"
    "05_ping_baseline_to_server.txt" "06_iperf3_tcp_DL.json" "07_iperf3_tcp_UL.json"
    "08_iperf3_under_load.json" "09_ping_under_load_to_AP.txt"
    "10_link_after.txt" "11_station_after.txt" "13_validity_flags.txt"
  )
  for f in "${hard_files[@]}"; do
    [[ -s "$RUN_DIR/$f" ]] || { echo "EMPTY_OR_MISSING=$f" >>"$FLAGS"; RUN_VALID="0"; }
  done
  [[ "$RUN_VALID" == "1" ]] || sed -i 's/^run_valid=1/run_valid=0/' "$FLAGS" 2>/dev/null || true

  cli_kv "run_valid" "$RUN_VALID"
  sleep "$SLEEP_BETWEEN_RUNS" || true
done

cli_info "DONE"
echo "Output base: $OUT_BASE"