#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# roaming_dual_ap.sh — Dual-AP Roaming Walk Test Runner (AUT-B / Chapter 9)
#
# PURPOSE
#   Run controlled roaming experiments in a dual-AP Cisco C9115 testbed by
#   recording *when* and *how* the STA transitions between AP1/AP2 BSSIDs under
#   different roaming profiles (R0/R1/R2) and channel presets (C0/C2, etc.).
#
#   This is a cornerstone script for Chapter 9 because it produces the primary
#   roaming dataset: BSSID timeline + movement markers + service continuity
#   signals (ping) and optional background traffic (iperf3).
#
# HIGH-LEVEL WORKFLOW (per run)
#   1) Preflight snapshots:
#      - iw link / station dump (before)
#      - meta + versions + reg domain
#   2) Start background monitors:
#      - BSSID timeline sampler (iw link) -> 04b_bssid_timeline.csv
#      - Continuous ping to AP IP and optionally to server -> 09*_ping_*.txt
#      - Optional iperf3 background flow (TCP/UDP) -> 08_iperf3_bg.json (+err)
#   3) Movement protocol:
#      - Interactive markers (default): operator presses Enter to stamp phases:
#          START, MID, ARRIVE, RETURN_START (or custom)
#        Markers are recorded and also embedded per-sample in the timeline CSV.
#      - Timed mode: fixed durations per phase (no operator prompts)
#   4) Stop monitors, capture post snapshots.
#   5) Post-processing:
#      - Extract roam events from timeline (BSSID changes) -> 15_roam_events.csv
#      - Summarize roaming KPIs (counts, first/last roam time, dwell per AP,
#        outages by ping gaps) -> 16_roam_summary.txt
#
# READ/WRITE PATHS
#   Default output:
#     $PROJ_ROOT/data/raw/dual-ap/roaming/<campaign>/<band>/<profile>/<preset>/<route>/<run_id>/
#
#   Files:
#     00_meta.txt
#     00_console.log
#     01_versions.txt
#     02_iw_reg_get.txt
#     03_link_before.txt
#     04_station_before.txt
#     04b_bssid_timeline.csv          (samples w/ markers)
#     07_marker_events.txt            (operator/timed markers)
#     08_iperf3_bg.json               (optional)
#     08_iperf3_bg_err.txt            (optional; may be empty)
#     09_ping_to_ap.txt               (optional)
#     09b_ping_to_server.txt          (optional)
#     10_link_after.txt
#     11_station_after.txt
#     13_validity_flags.txt
#     15_roam_events.csv              (derived)
#     16_roam_summary.txt             (derived)
#
# COMPATIBILITY / CONSISTENCY
#   - Uses same env-file loading style as baseline_dual_ap.sh / heatmap_dual_ap.sh
#   - Uses same BSSID->AP mapping lists (AP1_BSSIDS_CSV / AP2_BSSIDS_CSV)
#   - Produces standard meta/console/validity files
#   - Keeps *_err.txt files present (can be empty), as in your validator design
#
# EXIT CODES
#   0 Success
#   2 Hard error (args/prereqs)
#   3 Run(s) marked invalid and --strict=1
# ==============================================================================

die(){ echo "ERROR: $*" >&2; exit 2; }
warn(){ echo "WARN:  $*" >&2; }
need_cmd(){ command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }

iso_utc(){ date -u --iso-8601=seconds 2>/dev/null || date -u +"%Y-%m-%dT%H:%M:%SZ"; }
ts_utc(){ date -u +"%Y%m%dT%H%M%SZ"; }

# ---------- iw parsing ----------
extract_ssid_from_iwlink(){ awk -F': ' '/SSID:/{print $2; exit}'; }
extract_bssid_from_iwlink(){ awk '/Connected to/{print $3; exit}'; }
extract_freq_from_iwlink(){ awk '/freq:/{print $2; exit}'; }

derive_iwlink(){ iw dev "$IFACE" link 2>/dev/null || true; }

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
csv_escape(){
  local s="${1:-}"
  s="${s//\"/\"\"}"
  printf "\"%s\"" "$s"
}

# ---------- AP mapping ----------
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

# ---------- helpers ----------
run_best_effort(){ local out="$1"; shift; { "$@" ; } >"$out" 2>&1 || true; }

step_json(){
  local label="$1" json="$2" err="$3"; shift 3
  echo "-- $label"
  ( "$@" ) >"$json" 2>"$err" || true
  [[ -s "$json" ]] || echo "{}" >"$json"
  [[ -f "$err" ]] || : >"$err"
}

# ---------- marker + timeline sampler ----------
# Timeline schema is consistent with baseline/heatmap, but adds marker + ap mapping:
# utc_ts,marker,ssid,bssid,ap,freq_mhz,band,signal_dbm,tx_bitrate,rx_bitrate
timeline_start(){
  local out="$1" marker_state="$2" interval="$3"
  echo "utc_ts,marker,ssid,bssid,ap,freq_mhz,band,signal_dbm,tx_bitrate,rx_bitrate" >"$out"
  (
    while true; do
      local marker l ssid bssid ap freq band sig tx rx
      marker="$(cat "$marker_state" 2>/dev/null || true)"

      l="$(iw dev "$IFACE" link 2>/dev/null || true)"
      if echo "$l" | grep -q "Not connected"; then
        ssid=""; bssid=""; ap="unknown"; freq=""; band=""; sig=""; tx=""; rx=""
      else
        ssid="$(echo "$l" | extract_ssid_from_iwlink || true)"
        bssid="$(echo "$l" | extract_bssid_from_iwlink || true)"
        ap="$(map_bssid_to_ap "$bssid" || true)"
        freq="$(echo "$l" | extract_freq_from_iwlink || true)"
        band="$(band_from_freq "$freq" || true)"
        sig="$(awk '/signal:/{print $2; exit}' <<<"$l" 2>/dev/null || true)"
        tx="$(awk -F': ' '/tx bitrate:/{print $2; exit}' <<<"$l" 2>/dev/null || true)"
        rx="$(awk -F': ' '/rx bitrate:/{print $2; exit}' <<<"$l" 2>/dev/null || true)"
      fi

      printf "%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n" \
        "$(iso_utc)" \
        "$(csv_escape "$marker")" \
        "$(csv_escape "$ssid")" \
        "$(csv_escape "$bssid")" \
        "$(csv_escape "$ap")" \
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

marker_set(){
  local marker_state="$1" marker_events="$2" m="$3"
  echo "$m" >"$marker_state"
  printf "%s\t%s\n" "$(iso_utc)" "$m" >>"$marker_events"
}

# ---------- cleanup ----------
PIDS_TO_KILL=()
cleanup(){
  local pid
  for pid in "${PIDS_TO_KILL[@]:-}"; do
    [[ -n "${pid:-}" ]] || continue
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
}
trap cleanup EXIT INT TERM

# ==============================================================================
# Paths / env loading
# ==============================================================================
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT_GUESS="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
PROJ_ROOT="${PROJ_ROOT:-$PROJ_ROOT_GUESS}"

ENV_FILE=""
ENV_NAME=""
ENV_DIR="${ENV_DIR:-$PROJ_ROOT/env/generated}"

usage(){
  cat <<EOF
roaming_dual_ap.sh — Dual-AP roaming walk tests (AUT-B)

USAGE:
  $(basename "$0") --env-file <ENV> --preset <C0|C1|C2> --profile <R0|R1|R2> --route <a2b|b2a|roundtrip> [options]
  $(basename "$0") --env <NAME>    --preset <C0|C1|C2> --profile <R0|R1|R2> --route <a2b|b2a|roundtrip> [options]

ENV:
  --env <name>                 Load from \$ENV_DIR/<name>.env
  --env-file <path|name>       Source env file; if no '/', resolves under \$ENV_DIR
  --env-dir <path>             Override ENV_DIR

CORE:
  --campaign <name>            Default: autb
  --band <2p4g|5g|6g>          Optional; derived from iw link if omitted
  --preset <C0|C1|C2>          Required (for labeling)
  --profile <R0|R1|R2>         Required (for labeling)
  --route <a2b|b2a|roundtrip>  Required: movement direction label
  --path <label>               Optional path label (e.g., corridor_M1) (default: default_path)
  --ssid <ssid>                Optional; checked if STRICT_LINK_GUARD=1
  --iface <iface>              Default from env or wlan0
  --runs <N>                   Default: 5

SAMPLING:
  --timeline-interval <sec>    Default: 1
  --pre-wait-sec <sec>         Wait before starting markers/traffic (default: 2)

MOVEMENT CONTROL:
  --interactive <0|1>          Default: 1
    Interactive markers (press Enter to stamp):
      START, MID, ARRIVE, RETURN_START (roundtrip)
      START, ARRIVE (a2b/b2a)
  Timed mode (interactive=0):
    --phase1-sec <sec>         START->MID (roundtrip) or START->ARRIVE (a2b/b2a)
    --phase2-sec <sec>         MID->ARRIVE (roundtrip only)
    --return-sec <sec>         ARRIVE->RETURN_START (roundtrip only)

TRAFFIC (optional but recommended):
  --ap-ip <ip>                 Ping target for AP continuity (suggest AP mgmt IP)
  --server-ip <ip>             Ping and/or iperf3 server
  --iperf-port <port>          Default: 5201
  --ping <0|1>                 Default: 1
  --ping-to-server <0|1>       Default: 1
  --ping-interval <sec>        Default: 0.2
  --ping-timeout <sec>         Default: 1

  --iperf <0|1>                Default: 1
  --iperf-mode <tcp|udp>       Default: tcp
  --iperf-parallel <N>         Default: 1
  --iperf-udp-rate <rate>      Default: 100M
  --iperf-total-sec <sec>      Total iperf duration cap (default: 120)

AP MAPPING:
  --ap1-bssids-csv <csv>
  --ap2-bssids-csv <csv>

CONTROL:
  --strict <0|1>               If 1, any invalid run -> exit 3 (default: 0)
  --dry-run <0|1>              Default: 0
  -h, --help                   Show this help

OUTPUT:
  \$PROJ_ROOT/data/raw/dual-ap/roaming/<campaign>/<band>/<profile>/<preset>/<route>/<run_id>/

EXAMPLES:
  # 5GHz, R2, C0, roundtrip; interactive markers (recommended)
  $(basename "$0") --env-file AUT_B_5G_R2.env --band 5g --preset C0 --profile R2 --route roundtrip --runs 5 --ap-ip 192.168.1.240 --server-ip 192.168.1.50

  # Timed run (no prompts): start->arrive in 40s (a2b)
  $(basename "$0") --env-file AUT_B_5G_R0.env --preset C2 --profile R0 --route a2b --interactive 0 --phase1-sec 40

EOF
}

# ==============================================================================
# CLI parsing
# ==============================================================================
CLI_ENV_DIR=""
CLI_CAMPAIGN=""
CLI_BAND=""
CLI_PRESET=""
CLI_PROFILE=""
CLI_ROUTE=""
CLI_PATH=""
CLI_SSID=""
CLI_IFACE=""
CLI_RUNS=""

CLI_TL_INTERVAL=""
CLI_PRE_WAIT=""

CLI_INTERACTIVE=""
CLI_PHASE1=""
CLI_PHASE2=""
CLI_RETURN=""

CLI_AP_IP=""
CLI_SERVER_IP=""
CLI_IPERF_PORT=""
CLI_PING=""
CLI_PING_TO_SERVER=""
CLI_PING_INTERVAL=""
CLI_PING_TIMEOUT=""

CLI_IPERF=""
CLI_IPERF_MODE=""
CLI_IPERF_PARALLEL=""
CLI_IPERF_UDP_RATE=""
CLI_IPERF_TOTAL_SEC=""

CLI_AP1_BSSIDS_CSV=""
CLI_AP2_BSSIDS_CSV=""

CLI_STRICT=""
CLI_DRY_RUN=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) ENV_NAME="${2:-}"; shift 2 ;;
    --env-file) ENV_FILE="${2:-}"; shift 2 ;;
    --env-dir) CLI_ENV_DIR="${2:-}"; shift 2 ;;

    --campaign) CLI_CAMPAIGN="${2:-}"; shift 2 ;;
    --band) CLI_BAND="${2:-}"; shift 2 ;;
    --preset) CLI_PRESET="${2:-}"; shift 2 ;;
    --profile) CLI_PROFILE="${2:-}"; shift 2 ;;
    --route) CLI_ROUTE="${2:-}"; shift 2 ;;
    --path) CLI_PATH="${2:-}"; shift 2 ;;
    --ssid) CLI_SSID="${2:-}"; shift 2 ;;
    --iface) CLI_IFACE="${2:-}"; shift 2 ;;
    --runs) CLI_RUNS="${2:-}"; shift 2 ;;

    --timeline-interval) CLI_TL_INTERVAL="${2:-}"; shift 2 ;;
    --pre-wait-sec) CLI_PRE_WAIT="${2:-}"; shift 2 ;;

    --interactive) CLI_INTERACTIVE="${2:-}"; shift 2 ;;
    --phase1-sec) CLI_PHASE1="${2:-}"; shift 2 ;;
    --phase2-sec) CLI_PHASE2="${2:-}"; shift 2 ;;
    --return-sec) CLI_RETURN="${2:-}"; shift 2 ;;

    --ap-ip) CLI_AP_IP="${2:-}"; shift 2 ;;
    --server-ip) CLI_SERVER_IP="${2:-}"; shift 2 ;;
    --iperf-port) CLI_IPERF_PORT="${2:-}"; shift 2 ;;
    --ping) CLI_PING="${2:-}"; shift 2 ;;
    --ping-to-server) CLI_PING_TO_SERVER="${2:-}"; shift 2 ;;
    --ping-interval) CLI_PING_INTERVAL="${2:-}"; shift 2 ;;
    --ping-timeout) CLI_PING_TIMEOUT="${2:-}"; shift 2 ;;

    --iperf) CLI_IPERF="${2:-}"; shift 2 ;;
    --iperf-mode) CLI_IPERF_MODE="${2:-}"; shift 2 ;;
    --iperf-parallel) CLI_IPERF_PARALLEL="${2:-}"; shift 2 ;;
    --iperf-udp-rate) CLI_IPERF_UDP_RATE="${2:-}"; shift 2 ;;
    --iperf-total-sec) CLI_IPERF_TOTAL_SEC="${2:-}"; shift 2 ;;

    --ap1-bssids-csv) CLI_AP1_BSSIDS_CSV="${2:-}"; shift 2 ;;
    --ap2-bssids-csv) CLI_AP2_BSSIDS_CSV="${2:-}"; shift 2 ;;

    --strict) CLI_STRICT="${2:-}"; shift 2 ;;
    --dry-run) CLI_DRY_RUN="${2:-}"; shift 2 ;;

    -h|--help) usage; exit 0 ;;
    *) die "Unknown arg: $1 (use --help)" ;;
  esac
done

# ==============================================================================
# Resolve env dir / env file
# ==============================================================================
[[ -n "${CLI_ENV_DIR:-}" ]] && ENV_DIR="$CLI_ENV_DIR"

if [[ -n "${ENV_NAME:-}" && -z "${ENV_FILE:-}" ]]; then
  cand1="$ENV_DIR/${ENV_NAME}.env"
  base="$ENV_NAME"; base="${base/_R/R}"
  cand2="$ENV_DIR/${base}.env"
  if [[ -f "$cand1" ]]; then ENV_FILE="$cand1"
  elif [[ -f "$cand2" ]]; then ENV_FILE="$cand2"
  else die "Env name '$ENV_NAME' not found. Tried: $cand1 and $cand2"
  fi
fi

if [[ -n "${ENV_FILE:-}" && "$ENV_FILE" != */* ]]; then
  ENV_FILE="$ENV_DIR/$ENV_FILE"
fi

if [[ -n "${ENV_FILE:-}" ]]; then
  [[ -f "$ENV_FILE" ]] || die "Env file not found: $ENV_FILE"
  # shellcheck disable=SC1090
  source "$ENV_FILE"
else
  warn "No --env/--env-file provided. Proceeding with only environment/defaults."
fi

# ==============================================================================
# Defaults (env > defaults) then CLI overrides
# ==============================================================================
CAMPAIGN="${CAMPAIGN:-${CAMPAIGN_DEFAULT:-autb}}"
BAND="${BAND:-${BAND_DEFAULT:-}}"
PRESET="${PRESET:-${PRESET_DEFAULT:-}}"
PROFILE="${PROFILE:-${PROFILE_DEFAULT:-}}"
ROUTE="${ROUTE:-${ROUTE_DEFAULT:-}}"
PATH_LABEL="${PATH_LABEL:-${PATH_DEFAULT:-default_path}}"
SSID="${SSID:-${SSID_DEFAULT:-}}"
IFACE="${IFACE:-${IFACE_DEFAULT:-wlan0}}"
RUNS="${RUNS:-${RUNS_DEFAULT:-5}}"

TIMELINE_INTERVAL="${TIMELINE_INTERVAL:-${TIMELINE_INTERVAL_DEFAULT:-1}}"
PRE_WAIT_SEC="${PRE_WAIT_SEC:-${PRE_WAIT_SEC_DEFAULT:-2}}"

INTERACTIVE="${INTERACTIVE:-${INTERACTIVE_DEFAULT:-1}}"
PHASE1_SEC="${PHASE1_SEC:-${PHASE1_SEC_DEFAULT:-40}}"
PHASE2_SEC="${PHASE2_SEC:-${PHASE2_SEC_DEFAULT:-40}}"
RETURN_SEC="${RETURN_SEC:-${RETURN_SEC_DEFAULT:-60}}"

AP_IP="${AP_IP:-${AP_IP_DEFAULT:-}}"
SERVER_IP="${SERVER_IP:-${SERVER_IP_DEFAULT:-}}"
IPERF_PORT="${IPERF_PORT:-${IPERF_PORT_DEFAULT:-5201}}"

PING="${PING:-${PING_DEFAULT:-1}}"
PING_TO_SERVER="${PING_TO_SERVER:-${PING_TO_SERVER_DEFAULT:-1}}"
PING_INTERVAL="${PING_INTERVAL:-${PING_INTERVAL_DEFAULT:-0.2}}"
PING_TIMEOUT="${PING_TIMEOUT:-${PING_TIMEOUT_DEFAULT:-1}}"

IPERF="${IPERF:-${IPERF_DEFAULT:-1}}"
IPERF_MODE="${IPERF_MODE:-${IPERF_MODE_DEFAULT:-tcp}}"
IPERF_PARALLEL="${IPERF_PARALLEL:-${IPERF_PARALLEL_DEFAULT:-1}}"
IPERF_UDP_RATE="${IPERF_UDP_RATE:-${IPERF_UDP_RATE_DEFAULT:-100M}}"
IPERF_TOTAL_SEC="${IPERF_TOTAL_SEC:-${IPERF_TOTAL_SEC_DEFAULT:-120}}"

AP1_BSSIDS_CSV="${AP1_BSSIDS_CSV:-${AP1_BSSIDS_CSV_DEFAULT:-}}"
AP2_BSSIDS_CSV="${AP2_BSSIDS_CSV:-${AP2_BSSIDS_CSV_DEFAULT:-}}"

STRICT_LINK_GUARD="${STRICT_LINK_GUARD:-${STRICT_LINK_GUARD_DEFAULT:-0}}"
STRICT="${STRICT:-${STRICT_DEFAULT:-0}}"
DRY_RUN="${DRY_RUN:-${DRY_RUN_DEFAULT:-0}}"

# CLI overrides
[[ -n "$CLI_CAMPAIGN" ]] && CAMPAIGN="$CLI_CAMPAIGN"
[[ -n "$CLI_BAND" ]] && BAND="$CLI_BAND"
[[ -n "$CLI_PRESET" ]] && PRESET="$CLI_PRESET"
[[ -n "$CLI_PROFILE" ]] && PROFILE="$CLI_PROFILE"
[[ -n "$CLI_ROUTE" ]] && ROUTE="$CLI_ROUTE"
[[ -n "$CLI_PATH" ]] && PATH_LABEL="$CLI_PATH"
[[ -n "$CLI_SSID" ]] && SSID="$CLI_SSID"
[[ -n "$CLI_IFACE" ]] && IFACE="$CLI_IFACE"
[[ -n "$CLI_RUNS" ]] && RUNS="$CLI_RUNS"

[[ -n "$CLI_TL_INTERVAL" ]] && TIMELINE_INTERVAL="$CLI_TL_INTERVAL"
[[ -n "$CLI_PRE_WAIT" ]] && PRE_WAIT_SEC="$CLI_PRE_WAIT"

[[ -n "$CLI_INTERACTIVE" ]] && INTERACTIVE="$CLI_INTERACTIVE"
[[ -n "$CLI_PHASE1" ]] && PHASE1_SEC="$CLI_PHASE1"
[[ -n "$CLI_PHASE2" ]] && PHASE2_SEC="$CLI_PHASE2"
[[ -n "$CLI_RETURN" ]] && RETURN_SEC="$CLI_RETURN"

[[ -n "$CLI_AP_IP" ]] && AP_IP="$CLI_AP_IP"
[[ -n "$CLI_SERVER_IP" ]] && SERVER_IP="$CLI_SERVER_IP"
[[ -n "$CLI_IPERF_PORT" ]] && IPERF_PORT="$CLI_IPERF_PORT"
[[ -n "$CLI_PING" ]] && PING="$CLI_PING"
[[ -n "$CLI_PING_TO_SERVER" ]] && PING_TO_SERVER="$CLI_PING_TO_SERVER"
[[ -n "$CLI_PING_INTERVAL" ]] && PING_INTERVAL="$CLI_PING_INTERVAL"
[[ -n "$CLI_PING_TIMEOUT" ]] && PING_TIMEOUT="$CLI_PING_TIMEOUT"

[[ -n "$CLI_IPERF" ]] && IPERF="$CLI_IPERF"
[[ -n "$CLI_IPERF_MODE" ]] && IPERF_MODE="$CLI_IPERF_MODE"
[[ -n "$CLI_IPERF_PARALLEL" ]] && IPERF_PARALLEL="$CLI_IPERF_PARALLEL"
[[ -n "$CLI_IPERF_UDP_RATE" ]] && IPERF_UDP_RATE="$CLI_IPERF_UDP_RATE"
[[ -n "$CLI_IPERF_TOTAL_SEC" ]] && IPERF_TOTAL_SEC="$CLI_IPERF_TOTAL_SEC"

[[ -n "$CLI_AP1_BSSIDS_CSV" ]] && AP1_BSSIDS_CSV="$CLI_AP1_BSSIDS_CSV"
[[ -n "$CLI_AP2_BSSIDS_CSV" ]] && AP2_BSSIDS_CSV="$CLI_AP2_BSSIDS_CSV"

[[ -n "$CLI_STRICT" ]] && STRICT="$CLI_STRICT"
[[ -n "$CLI_DRY_RUN" ]] && DRY_RUN="$CLI_DRY_RUN"

# ==============================================================================
# Validate prereqs
# ==============================================================================
need_cmd date; need_cmd mkdir; need_cmd awk; need_cmd sed; need_cmd grep; need_cmd iw; need_cmd python3
command -v iperf3 >/dev/null 2>&1 || true
command -v ping  >/dev/null 2>&1 || true
command -v timeout >/dev/null 2>&1 || true

[[ "$STRICT" == "0" || "$STRICT" == "1" ]] || die "--strict must be 0|1"
[[ "$DRY_RUN" == "0" || "$DRY_RUN" == "1" ]] || die "--dry-run must be 0|1"
[[ "$INTERACTIVE" == "0" || "$INTERACTIVE" == "1" ]] || die "--interactive must be 0|1"
[[ "$PING" == "0" || "$PING" == "1" ]] || die "--ping must be 0|1"
[[ "$PING_TO_SERVER" == "0" || "$PING_TO_SERVER" == "1" ]] || die "--ping-to-server must be 0|1"
[[ "$IPERF" == "0" || "$IPERF" == "1" ]] || die "--iperf must be 0|1"

[[ -n "${PRESET// }" ]] || die "--preset is required"
[[ -n "${PROFILE// }" ]] || die "--profile is required"
[[ -n "${ROUTE// }" ]] || die "--route is required (a2b|b2a|roundtrip)"
route_lc="${ROUTE,,}"
[[ "$route_lc" == "a2b" || "$route_lc" == "b2a" || "$route_lc" == "roundtrip" ]] || die "--route must be a2b|b2a|roundtrip"

[[ -n "${IFACE:-}" ]] || die "IFACE is required"

# Derive BAND if empty from live freq
if [[ -z "${BAND// }" ]]; then
  BAND="$(band_from_freq "$(echo "$(derive_iwlink)" | extract_freq_from_iwlink 2>/dev/null || true)")"
fi
BAND="$(normalize_band "$BAND")"
[[ -n "${BAND// }" ]] || BAND="unknown-band"

# Build mapping lists
mapfile -t AP1_BSSID_LIST < <(csv_to_array_lower "$AP1_BSSIDS_CSV" || true)
mapfile -t AP2_BSSID_LIST < <(csv_to_array_lower "$AP2_BSSIDS_CSV" || true)

# Output base
OUT_BASE="$PROJ_ROOT/data/raw/dual-ap/roaming/$CAMPAIGN/$BAND/$PROFILE/$PRESET/$route_lc"
mkdir -p "$OUT_BASE"

echo "roaming_dual_ap starting"
echo "env-file       : ${ENV_FILE:-<none>}"
echo "campaign       : $CAMPAIGN"
echo "band           : $BAND"
echo "preset/profile : $PRESET / $PROFILE"
echo "route          : $route_lc"
echo "path           : $PATH_LABEL"
echo "iface          : $IFACE"
echo "ssid           : ${SSID:-<empty>}"
echo "runs           : $RUNS"
echo "out_base       : $OUT_BASE"
echo

fail_count=0

for r in $(seq 1 "$RUNS"); do
  rpad="$(printf "r%02d" "$r")"
  RUN_ID="${CAMPAIGN}_${BAND}_${route_lc}_${PRESET}_${PROFILE}_${PATH_LABEL}_${rpad}_$(ts_utc)"
  RUN_DIR="$OUT_BASE/$RUN_ID"
  mkdir -p "$RUN_DIR"

  # capture full console to file
  exec > >(tee -a "$RUN_DIR/00_console.log") 2>&1

  echo
  echo "== RUN $r/$RUNS: $RUN_ID =="
  echo

  MARKER_STATE="$RUN_DIR/.marker_state"
  MARKER_EVENTS="$RUN_DIR/07_marker_events.txt"
  echo "IDLE" >"$MARKER_STATE"
  : >"$MARKER_EVENTS"

  # meta
  {
    echo "run_id=$RUN_ID"
    echo "created_utc=$(iso_utc)"
    echo "proj_root=$PROJ_ROOT"
    echo "env_file=${ENV_FILE:-}"
    echo "campaign=$CAMPAIGN"
    echo "band=$BAND"
    echo "preset=$PRESET"
    echo "profile=$PROFILE"
    echo "route=$route_lc"
    echo "path=$PATH_LABEL"
    echo "iface=$IFACE"
    echo "ssid_expected=$SSID"
    echo "timeline_interval=$TIMELINE_INTERVAL"
    echo "interactive=$INTERACTIVE"
    echo "phase1_sec=$PHASE1_SEC"
    echo "phase2_sec=$PHASE2_SEC"
    echo "return_sec=$RETURN_SEC"
    echo "ap_ip=$AP_IP"
    echo "server_ip=$SERVER_IP"
    echo "iperf_port=$IPERF_PORT"
    echo "ping=$PING"
    echo "ping_to_server=$PING_TO_SERVER"
    echo "iperf=$IPERF"
    echo "iperf_mode=$IPERF_MODE"
    echo "iperf_parallel=$IPERF_PARALLEL"
    echo "iperf_udp_rate=$IPERF_UDP_RATE"
    echo "iperf_total_sec=$IPERF_TOTAL_SEC"
    echo "ap1_bssids_csv=$AP1_BSSIDS_CSV"
    echo "ap2_bssids_csv=$AP2_BSSIDS_CSV"
  } >"$RUN_DIR/00_meta.txt" 2>&1

  run_best_effort "$RUN_DIR/01_versions.txt" bash -lc 'uname -a; echo; (iperf3 --version | head -n 3) 2>/dev/null || true; echo; (ping -V | head -n 2) 2>/dev/null || true; echo; iw --version 2>/dev/null || iw -v 2>/dev/null || true; echo; ip -V'
  run_best_effort "$RUN_DIR/02_iw_reg_get.txt" iw reg get

  CUR_LINK="$(derive_iwlink)"
  run_best_effort "$RUN_DIR/03_link_before.txt" iw dev "$IFACE" link
  run_best_effort "$RUN_DIR/04_station_before.txt" iw dev "$IFACE" station dump

  SSID_PRE="$(echo "$CUR_LINK" | extract_ssid_from_iwlink 2>/dev/null || true)"
  BSSID_PRE="$(echo "$CUR_LINK" | extract_bssid_from_iwlink 2>/dev/null || true)"
  AP_PRE="$(map_bssid_to_ap "$BSSID_PRE")"

  RUN_VALID="1"
  REASONS=()

  if echo "$CUR_LINK" | grep -q "Not connected"; then
    RUN_VALID="0"; REASONS+=("not_connected_pre")
  fi
  if [[ "${STRICT_LINK_GUARD:-0}" == "1" && -n "${SSID:-}" && "${SSID_PRE:-}" != "$SSID" ]]; then
    RUN_VALID="0"; REASONS+=("ssid_mismatch_pre")
  fi

  # start timeline
  TIMELINE_PID=""
  if [[ "$DRY_RUN" == "1" ]]; then
    echo "utc_ts,marker,ssid,bssid,ap,freq_mhz,band,signal_dbm,tx_bitrate,rx_bitrate" >"$RUN_DIR/04b_bssid_timeline.csv"
    echo "$(iso_utc),\"DRY_RUN\",,,,,,,," >>"$RUN_DIR/04b_bssid_timeline.csv"
  else
    TIMELINE_PID="$(timeline_start "$RUN_DIR/04b_bssid_timeline.csv" "$MARKER_STATE" "$TIMELINE_INTERVAL")"
    PIDS_TO_KILL+=("$TIMELINE_PID")
  fi

  # optional pings
  PING_AP_PID=""
  PING_SRV_PID=""
  if [[ "$DRY_RUN" == "0" && "$PING" == "1" ]]; then
    [[ -n "${AP_IP:-}" ]] || warn "PING=1 but AP_IP is empty (use --ap-ip); skipping ping-to-ap"
    if [[ -n "${AP_IP:-}" && "$(command -v ping >/dev/null 2>&1; echo $?)" == "0" ]]; then
      ( ping -n -D -i "$PING_INTERVAL" -W "$PING_TIMEOUT" "$AP_IP" >"$RUN_DIR/09_ping_to_ap.txt" 2>&1 || true ) &
      PING_AP_PID=$!; PIDS_TO_KILL+=("$PING_AP_PID")
    else
      echo "ping-to-ap skipped" >"$RUN_DIR/09_ping_to_ap.txt"
    fi

    if [[ "$PING_TO_SERVER" == "1" ]]; then
      [[ -n "${SERVER_IP:-}" ]] || warn "PING_TO_SERVER=1 but SERVER_IP is empty (use --server-ip); skipping"
      if [[ -n "${SERVER_IP:-}" && "$(command -v ping >/dev/null 2>&1; echo $?)" == "0" ]]; then
        ( ping -n -D -i "$PING_INTERVAL" -W "$PING_TIMEOUT" "$SERVER_IP" >"$RUN_DIR/09b_ping_to_server.txt" 2>&1 || true ) &
        PING_SRV_PID=$!; PIDS_TO_KILL+=("$PING_SRV_PID")
      else
        echo "ping-to-server skipped" >"$RUN_DIR/09b_ping_to_server.txt"
      fi
    else
      echo "PING_TO_SERVER=0; skipped" >"$RUN_DIR/09b_ping_to_server.txt"
    fi
  else
    echo "ping disabled or DRY_RUN" >"$RUN_DIR/09_ping_to_ap.txt"
    echo "ping disabled or DRY_RUN" >"$RUN_DIR/09b_ping_to_server.txt"
  fi

  # optional background iperf
  : >"$RUN_DIR/08_iperf3_bg_err.txt"
  IPERF_PID=""
  if [[ "$DRY_RUN" == "0" && "$IPERF" == "1" ]]; then
    if ! command -v iperf3 >/dev/null 2>&1; then
      warn "iperf3 not found; skipping background iperf"
      echo "{}" >"$RUN_DIR/08_iperf3_bg.json"
    elif [[ -z "${SERVER_IP:-}" ]]; then
      warn "IPERF=1 but SERVER_IP is empty (use --server-ip); skipping background iperf"
      echo "{}" >"$RUN_DIR/08_iperf3_bg.json"
    else
      mode="${IPERF_MODE,,}"
      if command -v timeout >/dev/null 2>&1; then
        if [[ "$mode" == "udp" ]]; then
          ( timeout "$IPERF_TOTAL_SEC" iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$IPERF_UDP_RATE" -t "$IPERF_TOTAL_SEC" -J \
              >"$RUN_DIR/08_iperf3_bg.json" 2>"$RUN_DIR/08_iperf3_bg_err.txt" || true ) &
        else
          ( timeout "$IPERF_TOTAL_SEC" iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$IPERF_TOTAL_SEC" -P "$IPERF_PARALLEL" -J \
              >"$RUN_DIR/08_iperf3_bg.json" 2>"$RUN_DIR/08_iperf3_bg_err.txt" || true ) &
        fi
      else
        if [[ "$mode" == "udp" ]]; then
          ( iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$IPERF_UDP_RATE" -t "$IPERF_TOTAL_SEC" -J \
              >"$RUN_DIR/08_iperf3_bg.json" 2>"$RUN_DIR/08_iperf3_bg_err.txt" || true ) &
        else
          ( iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$IPERF_TOTAL_SEC" -P "$IPERF_PARALLEL" -J \
              >"$RUN_DIR/08_iperf3_bg.json" 2>"$RUN_DIR/08_iperf3_bg_err.txt" || true ) &
        fi
      fi
      IPERF_PID=$!; PIDS_TO_KILL+=("$IPERF_PID")
    fi
  else
    echo "{}" >"$RUN_DIR/08_iperf3_bg.json"
    echo "iperf disabled or DRY_RUN" >"$RUN_DIR/08_iperf3_bg_err.txt"
  fi

  # pre-wait
  marker_set "$MARKER_STATE" "$MARKER_EVENTS" "PRE_WAIT"
  sleep "$PRE_WAIT_SEC" || true

  # movement protocol
  if [[ "$INTERACTIVE" == "1" && "$DRY_RUN" == "0" ]]; then
    echo
    echo "Movement protocol (interactive)"
    echo "Press Enter to stamp markers at the exact moments you choose."
    echo

    read -r -p "Ready at START position. Press Enter to mark START..." _ || true
    marker_set "$MARKER_STATE" "$MARKER_EVENTS" "START"

    if [[ "$route_lc" == "roundtrip" ]]; then
      read -r -p "At MID point. Press Enter to mark MID..." _ || true
      marker_set "$MARKER_STATE" "$MARKER_EVENTS" "MID"

      read -r -p "Arrived at destination. Press Enter to mark ARRIVE..." _ || true
      marker_set "$MARKER_STATE" "$MARKER_EVENTS" "ARRIVE"

      read -r -p "Returned to start. Press Enter to mark RETURN_START..." _ || true
      marker_set "$MARKER_STATE" "$MARKER_EVENTS" "RETURN_START"
    else
      read -r -p "Arrived at destination. Press Enter to mark ARRIVE..." _ || true
      marker_set "$MARKER_STATE" "$MARKER_EVENTS" "ARRIVE"
    fi

    marker_set "$MARKER_STATE" "$MARKER_EVENTS" "POST_WAIT"
    sleep 2 || true
  else
    # timed mode (or DRY_RUN)
    marker_set "$MARKER_STATE" "$MARKER_EVENTS" "START"
    sleep "$PHASE1_SEC" || true

    if [[ "$route_lc" == "roundtrip" ]]; then
      marker_set "$MARKER_STATE" "$MARKER_EVENTS" "MID"
      sleep "$PHASE2_SEC" || true
      marker_set "$MARKER_STATE" "$MARKER_EVENTS" "ARRIVE"
      sleep "$RETURN_SEC" || true
      marker_set "$MARKER_STATE" "$MARKER_EVENTS" "RETURN_START"
    else
      marker_set "$MARKER_STATE" "$MARKER_EVENTS" "ARRIVE"
    fi

    marker_set "$MARKER_STATE" "$MARKER_EVENTS" "POST_WAIT"
    sleep 2 || true
  fi

  # stop background tasks (cleanup trap also handles, but do explicitly for determinism)
  cleanup
  PIDS_TO_KILL=()

  run_best_effort "$RUN_DIR/10_link_after.txt" iw dev "$IFACE" link
  run_best_effort "$RUN_DIR/11_station_after.txt" iw dev "$IFACE" station dump

  CUR_POST="$(derive_iwlink)"
  SSID_POST="$(echo "$CUR_POST" | extract_ssid_from_iwlink 2>/dev/null || true)"
  BSSID_POST="$(echo "$CUR_POST" | extract_bssid_from_iwlink 2>/dev/null || true)"
  AP_POST="$(map_bssid_to_ap "$BSSID_POST")"

  # validity flags
  FLAGS="$RUN_DIR/13_validity_flags.txt"
  {
    echo "run_valid=$RUN_VALID"
    echo "created_utc=$(iso_utc)"
    echo "ssid_expected=$SSID"
    echo "ssid_actual_pre=$SSID_PRE"
    echo "ssid_actual_post=$SSID_POST"
    echo "bssid_actual_pre=$BSSID_PRE"
    echo "bssid_actual_post=$BSSID_POST"
    echo "connected_ap_pre=$AP_PRE"
    echo "connected_ap_post=$AP_POST"
    if [[ ${#REASONS[@]} -gt 0 ]]; then
      printf "reasons=%s\n" "${REASONS[*]}"
    else
      echo "reasons="
    fi
  } >"$FLAGS"

  # ensure key files exist
  must_exist=("00_meta.txt" "01_versions.txt" "02_iw_reg_get.txt" "03_link_before.txt" "04b_bssid_timeline.csv" "07_marker_events.txt" "10_link_after.txt" "13_validity_flags.txt" "08_iperf3_bg.json" "08_iperf3_bg_err.txt")
  for f in "${must_exist[@]}"; do
    [[ -s "$RUN_DIR/$f" ]] || { echo "EMPTY_OR_MISSING=$f" >>"$FLAGS"; RUN_VALID="0"; }
  done
  [[ "$RUN_VALID" == "1" ]] || sed -i 's/^run_valid=1/run_valid=0/' "$FLAGS" 2>/dev/null || true

  # post-processing: roam events + summary
  python3 - "$RUN_DIR/04b_bssid_timeline.csv" "$RUN_DIR/15_roam_events.csv" "$RUN_DIR/16_roam_summary.txt" <<'PY'
import sys, csv, datetime
in_csv, out_events, out_sum = sys.argv[1], sys.argv[2], sys.argv[3]

def parse_iso(ts):
    # expected: YYYY-MM-DDTHH:MM:SSZ or with offset
    try:
        if ts.endswith('Z'):
            return datetime.datetime.fromisoformat(ts.replace('Z','+00:00'))
        return datetime.datetime.fromisoformat(ts)
    except Exception:
        return None

rows = []
with open(in_csv, newline='', encoding='utf-8', errors='replace') as f:
    r = csv.DictReader(f)
    for row in r:
        rows.append(row)

def norm(s): return (s or "").strip().strip('"')

prev_bssid = None
prev_ts = None
events = []
ap_dwell = {"AP1":0.0,"AP2":0.0,"unknown":0.0}
last_ap = None

for row in rows:
    ts = parse_iso(norm(row.get("utc_ts","")))
    bssid = norm(row.get("bssid",""))
    ap = norm(row.get("ap","unknown")) or "unknown"
    if last_ap is None:
        last_ap = ap
        prev_ts = ts
    else:
        if ts and prev_ts:
            dt = (ts - prev_ts).total_seconds()
            if dt >= 0 and dt < 60*60:
                ap_dwell[last_ap if last_ap in ap_dwell else "unknown"] += dt
        prev_ts = ts
        last_ap = ap

    if not bssid:
        continue
    if prev_bssid is None:
        prev_bssid = bssid
        continue
    if bssid != prev_bssid:
        events.append({
            "utc_ts": norm(row.get("utc_ts","")),
            "marker": norm(row.get("marker","")),
            "from_bssid": prev_bssid,
            "to_bssid": bssid,
            "from_ap": "",  # filled later if needed
            "to_ap": ap,
        })
        prev_bssid = bssid

with open(out_events, "w", newline='', encoding="utf-8") as f:
    w = csv.writer(f)
    w.writerow(["event_idx","utc_ts","marker","from_bssid","to_bssid","to_ap"])
    for i,e in enumerate(events, start=1):
        w.writerow([i,e["utc_ts"],e["marker"],e["from_bssid"],e["to_bssid"],e["to_ap"]])

first_ts = norm(rows[0].get("utc_ts","")) if rows else ""
last_ts  = norm(rows[-1].get("utc_ts","")) if rows else ""
first_marker = ""
last_marker = ""
for row in rows:
    m = norm(row.get("marker",""))
    if m and m not in ("IDLE","PRE_WAIT","POST_WAIT"):
        first_marker = first_marker or m
        last_marker = m

with open(out_sum, "w", encoding="utf-8") as f:
    f.write(f"first_sample_utc={first_ts}\n")
    f.write(f"last_sample_utc={last_ts}\n")
    f.write(f"first_marker={first_marker}\n")
    f.write(f"last_marker={last_marker}\n")
    f.write(f"roam_count={len(events)}\n")
    if events:
        f.write(f"first_roam_utc={events[0]['utc_ts']}\n")
        f.write(f"last_roam_utc={events[-1]['utc_ts']}\n")
    else:
        f.write("first_roam_utc=\n")
        f.write("last_roam_utc=\n")
    f.write(f"dwell_ap1_sec={ap_dwell['AP1']:.2f}\n")
    f.write(f"dwell_ap2_sec={ap_dwell['AP2']:.2f}\n")
    f.write(f"dwell_unknown_sec={ap_dwell['unknown']:.2f}\n")
PY

  if [[ "$RUN_VALID" != "1" ]]; then
    warn "Run marked invalid: $RUN_ID"
    fail_count=$((fail_count+1))
  fi

  echo "run_valid=$RUN_VALID"
  echo "roam_events=$(wc -l <"$RUN_DIR/15_roam_events.csv" 2>/dev/null || echo 0) (incl header)"
done

echo
echo "DONE"
echo "Output base: $OUT_BASE"
echo "Invalid runs: $fail_count"

if [[ "$STRICT" == "1" && "$fail_count" -gt 0 ]]; then
  exit 3
fi
exit 0