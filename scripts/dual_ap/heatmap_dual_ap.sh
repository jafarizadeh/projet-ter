#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# heatmap_dual_ap.sh — Dual-AP Heatmap / Coverage-Overlap Mapping (AUT-B / Ch. 9)
#
# PURPOSE
#   Create a spatial “heatmap” dataset to identify:
#     - AP1-dominant region (near AP1)
#     - AP2-dominant region (near AP2)
#     - Overlap / boundary region (where roaming is likely)
#
#   The script samples Wi-Fi link state repeatedly at a set of measurement points
#   (grid points or named spots). It records SSID/BSSID, mapped AP (AP1/AP2),
#   RSSI (signal dBm), PHY rates, frequency/band, and optional ping/iperf sanity.
#
#   Recommended minimal campaigns:
#     - For each band: run only R0 + C2 to quickly map overlap (fast, low risk).
#
# INPUTS
#   - Measurement points:
#       * CSV file: --points-csv <file>
#         By default it expects a column "point_id" (configurable).
#       * Or a single point: --point <id>
#
#   - Environment config:
#       * --env-file <name.env|path> or --env <NAME>
#         Used to load defaults (SSID, IFACE, SERVER_IP/AP_IP, BSSID lists, etc.)
#
# OUTPUT LAYOUT (DEFAULT)
#   $PROJ_ROOT/data/raw/dual-ap/heatmap/<campaign>/<band>/<profile>/<preset>/<point_id>/<run_id>/
#     00_meta.txt
#     00_console.log
#     01_versions.txt
#     02_iw_reg_get.txt
#     03_link_before.txt
#     04_station_before.txt
#     04b_bssid_timeline.csv          (high-value heatmap samples)
#     05_ping.txt                     (optional)
#     06_iperf3.json                  (optional short sanity)
#     06_iperf3_err.txt               (may be empty)
#     10_link_after.txt
#     11_station_after.txt
#     13_validity_flags.txt
#
# EXECUTION MODEL
#   For each point_id (and repeat r01..rNN):
#     1) capture link/station "before"
#     2) run a timed sampler for --dwell-sec:
#           iw dev IFACE link  (every --timeline-interval seconds)
#           parse SSID/BSSID/freq/signal/tx/rx bitrate
#           map BSSID -> AP1/AP2 using provided BSSID lists
#     3) (optional) ping target during/after sampling
#     4) (optional) iperf3 short test for sanity
#     5) capture link/station "after"
#
# NOTE ON SAFETY / READ-ONLY
#   This script does NOT reconfigure APs. It only reads link state on the client
#   and optionally sends ping/iperf traffic to a configured server.
#
# EXIT CODES
#   0 success (dataset written)
#   2 invalid args / missing prereqs
#   3 some runs marked invalid (only if --strict 1)
# ==============================================================================

die(){ echo "ERROR: $*" >&2; exit 2; }
warn(){ echo "WARN:  $*" >&2; }
need_cmd(){ command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }

iso_utc(){ date -u --iso-8601=seconds 2>/dev/null || date -u +"%Y-%m-%dT%H:%M:%SZ"; }
ts_utc(){ date -u +"%Y%m%dT%H%M%SZ"; }

# -------- helpers to parse iw --------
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

# -------- timed sampler (heatmap timeline) --------
# Writes: utc_ts,point_id,ssid,bssid,ap,freq_mhz,band,signal_dbm,tx_bitrate,rx_bitrate
bssid_timeline_run(){
  local out="$1" point_id="$2" dwell="$3" interval="$4"
  echo "utc_ts,point_id,ssid,bssid,ap,freq_mhz,band,signal_dbm,tx_bitrate,rx_bitrate" >"$out"

  local start_s now_s end_s
  start_s="$(date -u +%s)"
  end_s=$((start_s + dwell))

  while true; do
    now_s="$(date -u +%s)"
    (( now_s >= end_s )) && break

    local l ssid bssid ap freq band sig tx rx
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
      "$(csv_escape "$point_id")" \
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
  [[ -f "$err" ]] || : >"$err"
}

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
heatmap_dual_ap.sh — Dual-AP heatmap / overlap mapping (AUT-B)

USAGE:
  $(basename "$0") --env-file <ENV> --points-csv <csv> [options]
  $(basename "$0") --env <NAME> --points-csv <csv> [options]
  $(basename "$0") --env-file <ENV> --point <id> [options]

ENV:
  --env <name>                 Load from \$ENV_DIR/<name>.env
  --env-file <path|name>       Source env file; if no '/', resolves under \$ENV_DIR
  --env-dir <path>             Override ENV_DIR (default: \$PROJ_ROOT/env/generated)

POINTS:
  --points-csv <file>          CSV containing point identifiers
  --point-col <name>           Column name for point id (default: point_id)
  --point <id>                 Run a single point (no CSV)

CORE:
  --campaign <name>            Default: autb
  --band <2p4g|5g|6g>          Optional; derived from iw link if omitted
  --preset <C0|C1|C2>          Default: C2
  --profile <R0|R1|R2>         Default: R0
  --ssid <ssid>                Optional; checked if STRICT_LINK_GUARD=1
  --iface <iface>              Default from env or wlan0
  --runs-per-point <N>         Default: 1
  --dwell-sec <sec>            Sampling duration per run (default: 15)
  --timeline-interval <sec>    Sampling interval (default: 1)

AP MAPPING (for "ap" column in timeline):
  --ap1-bssids-csv <csv>
  --ap2-bssids-csv <csv>

OPTIONAL NETWORK CHECKS:
  --ping-target <ip>           If set, run ping after sampling
  --ping-count <N>             Default: 10
  --ping-interval <sec>        Default: 0.2
  --ping-timeout <sec>         Default: 1

OPTIONAL IPERF SANITY (short):
  --iperf-server <ip>          If set, run iperf3 short test after sampling
  --iperf-port <port>          Default: 5201
  --iperf-sec <sec>            Default: 5
  --iperf-mode <tcp|udp>       Default: tcp
  --iperf-udp-rate <rate>      Default: 50M
  --iperf-parallel <N>         Default: 1
  --iperf-reverse <0|1>        Default: 0

CONTROL:
  --strict <0|1>               If 1, any invalid run -> exit 3 at end (default: 0)
  --dry-run <0|1>              Default: 0
  -h, --help                   Show this help

OUTPUT:
  \$PROJ_ROOT/data/raw/dual-ap/heatmap/<campaign>/<band>/<profile>/<preset>/<point_id>/<run_id>/

EXAMPLES:
  # Minimal heatmap per band: R0 + C2
  $(basename "$0") --env-file AUT_B_5G_R0.env --preset C2 --profile R0 --points-csv data/heatmap_points.csv --iface wlp0s20f3

  # Single point quick check
  $(basename "$0") --env-file AUT_B_2p4G_R0.env --point P05 --dwell-sec 20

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
CLI_SSID=""
CLI_IFACE=""
CLI_POINTS_CSV=""
CLI_POINT_COL=""
CLI_POINT=""
CLI_RUNS_PER_POINT=""
CLI_DWELL_SEC=""
CLI_TIMELINE_INTERVAL=""
CLI_AP1_BSSIDS_CSV=""
CLI_AP2_BSSIDS_CSV=""

CLI_PING_TARGET=""
CLI_PING_COUNT=""
CLI_PING_INTERVAL=""
CLI_PING_TIMEOUT=""

CLI_IPERF_SERVER=""
CLI_IPERF_PORT=""
CLI_IPERF_SEC=""
CLI_IPERF_MODE=""
CLI_IPERF_UDP_RATE=""
CLI_IPERF_PARALLEL=""
CLI_IPERF_REVERSE=""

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
    --ssid) CLI_SSID="${2:-}"; shift 2 ;;
    --iface) CLI_IFACE="${2:-}"; shift 2 ;;

    --points-csv) CLI_POINTS_CSV="${2:-}"; shift 2 ;;
    --point-col) CLI_POINT_COL="${2:-}"; shift 2 ;;
    --point) CLI_POINT="${2:-}"; shift 2 ;;
    --runs-per-point) CLI_RUNS_PER_POINT="${2:-}"; shift 2 ;;
    --dwell-sec) CLI_DWELL_SEC="${2:-}"; shift 2 ;;
    --timeline-interval) CLI_TIMELINE_INTERVAL="${2:-}"; shift 2 ;;

    --ap1-bssids-csv) CLI_AP1_BSSIDS_CSV="${2:-}"; shift 2 ;;
    --ap2-bssids-csv) CLI_AP2_BSSIDS_CSV="${2:-}"; shift 2 ;;

    --ping-target) CLI_PING_TARGET="${2:-}"; shift 2 ;;
    --ping-count) CLI_PING_COUNT="${2:-}"; shift 2 ;;
    --ping-interval) CLI_PING_INTERVAL="${2:-}"; shift 2 ;;
    --ping-timeout) CLI_PING_TIMEOUT="${2:-}"; shift 2 ;;

    --iperf-server) CLI_IPERF_SERVER="${2:-}"; shift 2 ;;
    --iperf-port) CLI_IPERF_PORT="${2:-}"; shift 2 ;;
    --iperf-sec) CLI_IPERF_SEC="${2:-}"; shift 2 ;;
    --iperf-mode) CLI_IPERF_MODE="${2:-}"; shift 2 ;;
    --iperf-udp-rate) CLI_IPERF_UDP_RATE="${2:-}"; shift 2 ;;
    --iperf-parallel) CLI_IPERF_PARALLEL="${2:-}"; shift 2 ;;
    --iperf-reverse) CLI_IPERF_REVERSE="${2:-}"; shift 2 ;;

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
PRESET="${PRESET:-${PRESET_DEFAULT:-C2}}"
PROFILE="${PROFILE:-${PROFILE_DEFAULT:-R0}}"
SSID="${SSID:-${SSID_DEFAULT:-}}"
IFACE="${IFACE:-${IFACE_DEFAULT:-wlan0}}"

RUNS_PER_POINT="${RUNS_PER_POINT:-${RUNS_PER_POINT_DEFAULT:-1}}"
DWELL_SEC="${DWELL_SEC:-${DWELL_SEC_DEFAULT:-15}}"
TIMELINE_INTERVAL="${TIMELINE_INTERVAL:-${TIMELINE_INTERVAL_DEFAULT:-1}}"

PING_TARGET="${PING_TARGET:-${PING_TARGET_DEFAULT:-}}"
PING_COUNT="${PING_COUNT:-${PING_COUNT_DEFAULT:-10}}"
PING_INTERVAL="${PING_INTERVAL:-${PING_INTERVAL_DEFAULT:-0.2}}"
PING_TIMEOUT="${PING_TIMEOUT:-${PING_TIMEOUT_DEFAULT:-1}}"

IPERF_SERVER="${IPERF_SERVER:-${SERVER_IP:-${SERVER_IP_DEFAULT:-}}}"
IPERF_PORT="${IPERF_PORT:-${IPERF_PORT_DEFAULT:-5201}}"
IPERF_SEC="${IPERF_SEC:-${IPERF_SEC_DEFAULT:-5}}"
IPERF_MODE="${IPERF_MODE:-${IPERF_MODE_DEFAULT:-tcp}}"
IPERF_UDP_RATE="${IPERF_UDP_RATE:-${IPERF_UDP_RATE_DEFAULT:-50M}}"
IPERF_PARALLEL="${IPERF_PARALLEL:-${IPERF_PARALLEL_DEFAULT:-1}}"
IPERF_REVERSE="${IPERF_REVERSE:-${IPERF_REVERSE_DEFAULT:-0}}"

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
[[ -n "$CLI_SSID" ]] && SSID="$CLI_SSID"
[[ -n "$CLI_IFACE" ]] && IFACE="$CLI_IFACE"

[[ -n "$CLI_POINTS_CSV" ]] && POINTS_CSV="$CLI_POINTS_CSV"
[[ -n "$CLI_POINT_COL" ]] && POINT_COL="$CLI_POINT_COL"
[[ -n "$CLI_POINT" ]] && ONE_POINT="$CLI_POINT"

[[ -n "$CLI_RUNS_PER_POINT" ]] && RUNS_PER_POINT="$CLI_RUNS_PER_POINT"
[[ -n "$CLI_DWELL_SEC" ]] && DWELL_SEC="$CLI_DWELL_SEC"
[[ -n "$CLI_TIMELINE_INTERVAL" ]] && TIMELINE_INTERVAL="$CLI_TIMELINE_INTERVAL"

[[ -n "$CLI_AP1_BSSIDS_CSV" ]] && AP1_BSSIDS_CSV="$CLI_AP1_BSSIDS_CSV"
[[ -n "$CLI_AP2_BSSIDS_CSV" ]] && AP2_BSSIDS_CSV="$CLI_AP2_BSSIDS_CSV"

[[ -n "$CLI_PING_TARGET" ]] && PING_TARGET="$CLI_PING_TARGET"
[[ -n "$CLI_PING_COUNT" ]] && PING_COUNT="$CLI_PING_COUNT"
[[ -n "$CLI_PING_INTERVAL" ]] && PING_INTERVAL="$CLI_PING_INTERVAL"
[[ -n "$CLI_PING_TIMEOUT" ]] && PING_TIMEOUT="$CLI_PING_TIMEOUT"

[[ -n "$CLI_IPERF_SERVER" ]] && IPERF_SERVER="$CLI_IPERF_SERVER"
[[ -n "$CLI_IPERF_PORT" ]] && IPERF_PORT="$CLI_IPERF_PORT"
[[ -n "$CLI_IPERF_SEC" ]] && IPERF_SEC="$CLI_IPERF_SEC"
[[ -n "$CLI_IPERF_MODE" ]] && IPERF_MODE="$CLI_IPERF_MODE"
[[ -n "$CLI_IPERF_UDP_RATE" ]] && IPERF_UDP_RATE="$CLI_IPERF_UDP_RATE"
[[ -n "$CLI_IPERF_PARALLEL" ]] && IPERF_PARALLEL="$CLI_IPERF_PARALLEL"
[[ -n "$CLI_IPERF_REVERSE" ]] && IPERF_REVERSE="$CLI_IPERF_REVERSE"

[[ -n "$CLI_STRICT" ]] && STRICT="$CLI_STRICT"
[[ -n "$CLI_DRY_RUN" ]] && DRY_RUN="$CLI_DRY_RUN"

POINTS_CSV="${POINTS_CSV:-}"
POINT_COL="${POINT_COL:-point_id}"
ONE_POINT="${ONE_POINT:-}"

# ==============================================================================
# Validate prereqs
# ==============================================================================
need_cmd date; need_cmd mkdir; need_cmd awk; need_cmd sed; need_cmd grep; need_cmd iw
command -v iperf3 >/dev/null 2>&1 || true
command -v ping  >/dev/null 2>&1 || true
command -v git   >/dev/null 2>&1 || true
command -v timeout >/dev/null 2>&1 || true

[[ -n "${IFACE:-}" ]] || die "IFACE is required"
[[ "$STRICT" == "0" || "$STRICT" == "1" ]] || die "--strict must be 0|1"
[[ "$DRY_RUN" == "0" || "$DRY_RUN" == "1" ]] || die "--dry-run must be 0|1"

# Derive BAND if empty from live freq
if [[ -z "${BAND// }" ]]; then
  BAND="$(band_from_freq "$(echo "$(derive_iwlink)" | extract_freq_from_iwlink 2>/dev/null || true)")"
fi
BAND="$(normalize_band "$BAND")"
[[ -n "${BAND// }" ]] || BAND="unknown-band"

# Build mapping lists
mapfile -t AP1_BSSID_LIST < <(csv_to_array_lower "$AP1_BSSIDS_CSV" || true)
mapfile -t AP2_BSSID_LIST < <(csv_to_array_lower "$AP2_BSSIDS_CSV" || true)

# Points list
POINTS=()
if [[ -n "$ONE_POINT" ]]; then
  POINTS+=("$ONE_POINT")
else
  [[ -n "$POINTS_CSV" ]] || die "Provide --point <id> OR --points-csv <file>"
  [[ -f "$POINTS_CSV" ]] || die "points-csv not found: $POINTS_CSV"

  # Parse CSV header; find column index for POINT_COL
  header="$(head -n 1 "$POINTS_CSV" | tr -d '\r')"
  IFS=',' read -r -a cols <<<"$header"
  idx=-1
  for i in "${!cols[@]}"; do
    c="$(echo "${cols[$i]}" | sed 's/^ *//; s/ *$//')"
    if [[ "$c" == "$POINT_COL" ]]; then idx="$i"; break; fi
  done
  [[ "$idx" -ge 0 ]] || die "points-csv header missing column '$POINT_COL'"

  # Read point ids (skip header, trim spaces, ignore blanks)
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line//$'\r'/}"
    [[ -z "${line// }" ]] && continue
    IFS=',' read -r -a f <<<"$line"
    pid="$(echo "${f[$idx]:-}" | sed 's/^ *//; s/ *$//')"
    [[ -n "${pid:-}" ]] || continue
    POINTS+=("$pid")
  done < <(tail -n +2 "$POINTS_CSV")
fi

[[ ${#POINTS[@]} -gt 0 ]] || die "No points to run"

# Output base
OUT_BASE="$PROJ_ROOT/data/raw/dual-ap/heatmap/$CAMPAIGN/$BAND/$PROFILE/$PRESET"
mkdir -p "$OUT_BASE"

echo "heatmap_dual_ap starting"
echo "env-file      : ${ENV_FILE:-<none>}"
echo "campaign      : $CAMPAIGN"
echo "band          : $BAND"
echo "preset/profile: $PRESET / $PROFILE"
echo "iface         : $IFACE"
echo "ssid          : ${SSID:-<empty>}"
echo "points        : ${#POINTS[@]}"
echo "runs/point    : $RUNS_PER_POINT"
echo "dwell-sec     : $DWELL_SEC"
echo "interval-sec  : $TIMELINE_INTERVAL"
echo "out_base      : $OUT_BASE"
echo

fail_count=0

for point_id in "${POINTS[@]}"; do
  for r in $(seq 1 "$RUNS_PER_POINT"); do
    rpad="$(printf "r%02d" "$r")"
    RUN_ID="${CAMPAIGN}_${BAND}_${PRESET}_${PROFILE}_${point_id}_${rpad}_$(ts_utc)"
    RUN_DIR="$OUT_BASE/$point_id/$RUN_ID"
    mkdir -p "$RUN_DIR"

    # Capture everything for this run into 00_console.log
    exec > >(tee -a "$RUN_DIR/00_console.log") 2>&1

    echo
    echo "== POINT $point_id | RUN $r/$RUNS_PER_POINT: $RUN_ID =="
    echo

    {
      echo "run_id=$RUN_ID"
      echo "created_utc=$(iso_utc)"
      echo "proj_root=$PROJ_ROOT"
      echo "env_file=${ENV_FILE:-}"
      echo "campaign=$CAMPAIGN"
      echo "band=$BAND"
      echo "preset=$PRESET"
      echo "profile=$PROFILE"
      echo "point_id=$point_id"
      echo "iface=$IFACE"
      echo "ssid_expected=$SSID"
      echo "points_csv=${POINTS_CSV:-}"
      echo "point_col=$POINT_COL"
      echo "runs_per_point=$RUNS_PER_POINT"
      echo "dwell_sec=$DWELL_SEC"
      echo "timeline_interval=$TIMELINE_INTERVAL"
      echo "ping_target=$PING_TARGET"
      echo "iperf_server=$IPERF_SERVER"
      echo "iperf_port=$IPERF_PORT"
      echo "iperf_sec=$IPERF_SEC"
      echo "iperf_mode=$IPERF_MODE"
      echo "iperf_udp_rate=$IPERF_UDP_RATE"
      echo "iperf_parallel=$IPERF_PARALLEL"
      echo "iperf_reverse=$IPERF_REVERSE"
      echo "ap1_bssids_csv=$AP1_BSSIDS_CSV"
      echo "ap2_bssids_csv=$AP2_BSSIDS_CSV"
    } >"$RUN_DIR/00_meta.txt" 2>&1

    run_best_effort "$RUN_DIR/01_versions.txt" bash -lc 'uname -a; echo; iw --version 2>/dev/null || iw -v 2>/dev/null || true; echo; ip -V; echo; (command -v iperf3 >/dev/null 2>&1 && iperf3 --version | head -n 3) || true; echo; (command -v ping >/dev/null 2>&1 && ping -V | head -n 2) || true; echo; (command -v git >/dev/null 2>&1 && git --version) || true'
    run_best_effort "$RUN_DIR/02_iw_reg_get.txt" iw reg get

    CUR_LINK="$(derive_iwlink)"
    run_best_effort "$RUN_DIR/03_link_before.txt" iw dev "$IFACE" link
    run_best_effort "$RUN_DIR/04_station_before.txt" iw dev "$IFACE" station dump

    SSID_ACTUAL_PRE="$(echo "$CUR_LINK" | extract_ssid_from_iwlink 2>/dev/null || true)"
    BSSID_ACTUAL_PRE="$(echo "$CUR_LINK" | extract_bssid_from_iwlink 2>/dev/null || true)"
    FREQ_ACTUAL_PRE="$(echo "$CUR_LINK" | extract_freq_from_iwlink 2>/dev/null || true)"
    AP_ACTUAL_PRE="$(map_bssid_to_ap "$BSSID_ACTUAL_PRE")"

    RUN_VALID="1"
    REASONS=()

    if echo "$CUR_LINK" | grep -q "Not connected"; then
      RUN_VALID="0"; REASONS+=("not_connected_pre")
    fi

    if [[ "${STRICT_LINK_GUARD:-0}" == "1" && -n "${SSID:-}" && "${SSID_ACTUAL_PRE:-}" != "$SSID" ]]; then
      RUN_VALID="0"; REASONS+=("ssid_mismatch_pre")
    fi

    # Main sampler
    if [[ "$DRY_RUN" == "1" ]]; then
      echo "utc_ts,point_id,ssid,bssid,ap,freq_mhz,band,signal_dbm,tx_bitrate,rx_bitrate" >"$RUN_DIR/04b_bssid_timeline.csv"
      echo "$(iso_utc),\"$point_id\",\"DRY_RUN\",,,," >>"$RUN_DIR/04b_bssid_timeline.csv"
    else
      bssid_timeline_run "$RUN_DIR/04b_bssid_timeline.csv" "$point_id" "$DWELL_SEC" "$TIMELINE_INTERVAL" || true
      [[ -s "$RUN_DIR/04b_bssid_timeline.csv" ]] || { RUN_VALID="0"; REASONS+=("timeline_empty"); }
    fi

    # Optional ping
    if [[ -n "${PING_TARGET:-}" && "$DRY_RUN" == "0" ]]; then
      if command -v ping >/dev/null 2>&1; then
        ping -n -D -i "$PING_INTERVAL" -W "$PING_TIMEOUT" -c "$PING_COUNT" "$PING_TARGET" \
          >"$RUN_DIR/05_ping.txt" 2>&1 || true
      else
        echo "ping not available" >"$RUN_DIR/05_ping.txt"
      fi
    else
      echo "ping skipped" >"$RUN_DIR/05_ping.txt"
    fi

    # Optional iperf sanity
    : >"$RUN_DIR/06_iperf3_err.txt"
    if [[ -n "${CLI_IPERF_SERVER:-$IPERF_SERVER}" && "$DRY_RUN" == "0" ]]; then
      if command -v iperf3 >/dev/null 2>&1; then
        mode="${IPERF_MODE,,}"
        rev="${IPERF_REVERSE:-0}"
        if [[ "$mode" == "udp" ]]; then
          if [[ "$rev" == "1" ]]; then
            step_json "iperf3 UDP sanity (DL reverse)" "$RUN_DIR/06_iperf3.json" "$RUN_DIR/06_iperf3_err.txt" \
              iperf3 -c "$IPERF_SERVER" -p "$IPERF_PORT" -u -b "$IPERF_UDP_RATE" -t "$IPERF_SEC" -R -J
          else
            step_json "iperf3 UDP sanity (UL)" "$RUN_DIR/06_iperf3.json" "$RUN_DIR/06_iperf3_err.txt" \
              iperf3 -c "$IPERF_SERVER" -p "$IPERF_PORT" -u -b "$IPERF_UDP_RATE" -t "$IPERF_SEC" -J
          fi
        else
          if [[ "$rev" == "1" ]]; then
            step_json "iperf3 TCP sanity (DL reverse)" "$RUN_DIR/06_iperf3.json" "$RUN_DIR/06_iperf3_err.txt" \
              iperf3 -c "$IPERF_SERVER" -p "$IPERF_PORT" -t "$IPERF_SEC" -P "$IPERF_PARALLEL" -R -J
          else
            step_json "iperf3 TCP sanity (UL)" "$RUN_DIR/06_iperf3.json" "$RUN_DIR/06_iperf3_err.txt" \
              iperf3 -c "$IPERF_SERVER" -p "$IPERF_PORT" -t "$IPERF_SEC" -P "$IPERF_PARALLEL" -J
          fi
        fi
      else
        echo "{}" >"$RUN_DIR/06_iperf3.json"
        echo "iperf3 not available" >>"$RUN_DIR/06_iperf3_err.txt"
      fi
    else
      echo "{}" >"$RUN_DIR/06_iperf3.json"
      echo "iperf skipped" >>"$RUN_DIR/06_iperf3_err.txt"
    fi

    run_best_effort "$RUN_DIR/10_link_after.txt" iw dev "$IFACE" link
    run_best_effort "$RUN_DIR/11_station_after.txt" iw dev "$IFACE" station dump

    # Post identity
    CUR_LINK_POST="$(derive_iwlink)"
    SSID_ACTUAL_POST="$(echo "$CUR_LINK_POST" | extract_ssid_from_iwlink 2>/dev/null || true)"
    BSSID_ACTUAL_POST="$(echo "$CUR_LINK_POST" | extract_bssid_from_iwlink 2>/dev/null || true)"
    FREQ_ACTUAL_POST="$(echo "$CUR_LINK_POST" | extract_freq_from_iwlink 2>/dev/null || true)"
    AP_ACTUAL_POST="$(map_bssid_to_ap "$BSSID_ACTUAL_POST")"

    FLAGS="$RUN_DIR/13_validity_flags.txt"
    {
      echo "run_valid=$RUN_VALID"
      echo "created_utc=$(iso_utc)"
      echo "ssid_expected=$SSID"
      echo "ssid_actual_pre=$SSID_ACTUAL_PRE"
      echo "ssid_actual_post=$SSID_ACTUAL_POST"
      echo "bssid_actual_pre=$BSSID_ACTUAL_PRE"
      echo "bssid_actual_post=$BSSID_ACTUAL_POST"
      echo "freq_mhz_pre=$FREQ_ACTUAL_PRE"
      echo "freq_mhz_post=$FREQ_ACTUAL_POST"
      echo "connected_ap_pre=$AP_ACTUAL_PRE"
      echo "connected_ap_post=$AP_ACTUAL_POST"
      if [[ ${#REASONS[@]} -gt 0 ]]; then
        printf "reasons=%s\n" "${REASONS[*]}"
      else
        echo "reasons="
      fi
    } >"$FLAGS"

    # Ensure core files exist/non-empty where expected
    must_nonempty=("00_meta.txt" "01_versions.txt" "02_iw_reg_get.txt" "03_link_before.txt" "04b_bssid_timeline.csv" "10_link_after.txt" "13_validity_flags.txt")
    for f in "${must_nonempty[@]}"; do
      [[ -s "$RUN_DIR/$f" ]] || { RUN_VALID="0"; echo "EMPTY_OR_MISSING=$f" >>"$FLAGS"; }
    done
    [[ -f "$RUN_DIR/06_iperf3_err.txt" ]] || : >"$RUN_DIR/06_iperf3_err.txt"

    if [[ "$RUN_VALID" != "1" ]]; then
      sed -i 's/^run_valid=1/run_valid=0/' "$FLAGS" 2>/dev/null || true
      warn "Run marked invalid: $RUN_ID"
      fail_count=$((fail_count+1))
    fi

    echo "run_valid=$RUN_VALID"
  done
done

echo
echo "DONE"
echo "Output base: $OUT_BASE"
echo "Invalid runs: $fail_count"

if [[ "$STRICT" == "1" && "$fail_count" -gt 0 ]]; then
  exit 3
fi
exit 0