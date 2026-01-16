#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# check_runs.sh — Final raw-data validation gate (QC)  [READ-ONLY]
#
# Goal
#   This is the last approval step before any extraction/analysis.
#   If this script reports OK (and your policy allows it), you can treat the
#   corresponding raw runs as “analysis-ready”.
#
# Input (reads)
#   Raw run directories produced by run_single_ap.sh:
#     $PROJ_ROOT/data/raw/$SCENARIO/$AP_NAME/$BAND/$POINT/<run_id>/
#   A directory is considered a “run” if it contains:
#     00_meta.txt
#
# Output (writes)
#   QC reports (never modifies raw runs):
#     $PROJ_ROOT/result/qc/$SCENARIO/$AP_NAME/$BAND/$POINT/
#       qc_runs.tsv       (one row per run; status + reasons + key counters)
#       qc_summary.txt    (human-readable overview + failing/warn lists)
#       manifest.json     (parameters + paths + counts for provenance)
#
# What it validates (high level)
#   - Required artifacts exist and are non-empty (hard failures if missing)
#   - SSID/BSSID match expectations if provided (hard failures on mismatch)
#   - iperf3 JSON files are parseable (hard failures if invalid)
#   - Ping evidence meets minimum sample counts (hard failures for baseline/AP pings)
#   - Optional artifacts (e.g., server-under-load ping, UDP sweep) are checked
#     when present and reported as WARN when incomplete, not FAIL by default.
#
# Status policy (per run)
#   OK
#     All hard requirements satisfied (final-approval ready).
#   WARN
#     Soft anomalies detected (use only if your thesis policy allows WARN).
#   FAIL
#     Hard requirements violated (do not use for analysis).
#
# Exit-code policy (batch gate)
#   Controlled by ALLOW_WARN:
#     ALLOW_WARN=0 (default) -> exit non-zero if ANY WARN or FAIL exists
#     ALLOW_WARN=1           -> exit non-zero only if ANY FAIL exists
#
# Environment / parameters
#   Supports --env-file for per-AP/per-band configs.
#   Parameter precedence:
#     CLI flags > env-file values > environment > script defaults
#
# Run (CLI)
#   ./check_runs.sh --scenario <name> --ap <ap_name> --band <band> --point <point> \
#     [--ssid <expected_ssid>] [--bssid <expected_bssid>] \
#     [--proj-root <path>] [--raw-root <path>] [--out-dir <path>] \
#     [--max-runs <N>] [--allow-warn <0|1>]
#
# Example (strict final gate: WARN is not allowed)
#   ./check_runs.sh --scenario single-ap --ap ap1 --band 5g --point near \
#     --ssid MyWiFi --allow-warn 0
#
# Run (env-file)
#   Typical env keys:
#     PROJ_ROOT=...
#     SCENARIO_DEFAULT=single-ap
#     AP_NAME_DEFAULT=ap1
#     BAND=5g
#     POINT=near
#     SSID_DEFAULT=MyWiFi
#     BSSID_DEFAULT=aa:bb:cc:dd:ee:ff   # optional
#     ALLOW_WARN=0                      # optional policy default
#
#   Command:
#     ./check_runs.sh --env-file ./env/ap1_5g.env --band 5g --point near
#
# Notes
#   - Read-only by design: no edits to raw runs, no “fixing” data.
#   - Optional artifacts are tolerated; they are reported explicitly so missingness
#     is visible and deterministic.
# ============================================================


die(){ echo "ERROR: $*" >&2; exit 2; }
need_cmd(){ command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }
iso_utc(){ date -u --iso-8601=seconds 2>/dev/null || date -u +"%Y-%m-%dT%H:%M:%SZ"; }

# -----------------------------
# Defaults (script)
# -----------------------------
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT_DEFAULT="$(cd -- "$SCRIPT_DIR/.." && pwd)"

# NOTE: these are TRUE defaults. We will apply precedence later.
PROJ_ROOT="${PROJ_ROOT:-$PROJ_ROOT_DEFAULT}"

# Env path convention (requested)
ENV_DIR_DEFAULT=""           # computed after PROJ_ROOT normalized
ENV_GEN_DIR_DEFAULT=""       # computed after PROJ_ROOT normalized

# Inputs
ENV_FILE=""
RAW_ROOT_OVERRIDE=""
OUT_DIR_OVERRIDE=""

# Selection
SCENARIO="${SCENARIO:-${SCENARIO_DEFAULT:-single-ap}}"
AP_NAME="${AP_NAME:-${AP_NAME_DEFAULT:-ap}}"
BAND="${BAND:-5g}"
POINT="${POINT:-near}"

# Expectations (optional)
SSID_EXPECTED="${SSID_EXPECTED:-${SSID:-${SSID_DEFAULT:-}}}"
BSSID_EXPECTED="${BSSID_EXPECTED:-${BSSID:-${BSSID_DEFAULT:-}}}"

# Behavior
MAX_RUNS="${MAX_RUNS:-0}"                     # 0 => no limit
ALLOW_WARN="${ALLOW_WARN:-}"                  # IMPORTANT: keep empty until precedence resolved
STRICT_TAG_MATCH="${STRICT_TAG_MATCH:-0}"     # 1 => enforce meta scenario/ap/band/point matching

PING_MIN_SAMPLES_BASE="${PING_MIN_SAMPLES_BASE:-5}"
PING_MIN_SAMPLES_LOAD_AP="${PING_MIN_SAMPLES_LOAD_AP:-5}"
PING_MIN_SAMPLES_LOAD_SRV="${PING_MIN_SAMPLES_LOAD_SRV:-5}"

# Legacy knob
ERR_MODE="${ERR_MODE:-${ERR_MODE_DEFAULT:-}}" # WARN|FAIL|"" (mapped to ALLOW_WARN if ALLOW_WARN not explicitly set)

usage(){
  cat <<EOF
Usage:
  $0 [--env-file <file>] --band <band> --point <near|mid|far> [options]

Selection:
  --scenario <name>         default: $SCENARIO
  --ap <ap_name>            default: $AP_NAME
  --band <band>             default: $BAND
  --point <point>           default: $POINT

Expectations (optional but recommended):
  --ssid <ssid>             default: env SSID/SSID_DEFAULT
  --bssid <bssid>           optional

Paths:
  --proj-root <path>        default: $PROJ_ROOT
  --raw-root <path>         default: $PROJ_ROOT/data
  --out-dir <path>          default: $PROJ_ROOT/result/qc/<scenario>/<ap>/<band>/<point>

Behavior:
  --max-runs <N>            default: $MAX_RUNS (0 => all)
  --allow-warn <0|1>        policy gate:
                              0 => WARN blocks final approval
                              1 => only FAIL blocks final approval
  --strict-tag-match <0|1>  verify meta scenario/ap/band/point

Ping minimums:
  --ping-min-base <N>       default: $PING_MIN_SAMPLES_BASE
  --ping-min-load-ap <N>    default: $PING_MIN_SAMPLES_LOAD_AP
  --ping-min-load-srv <N>   default: $PING_MIN_SAMPLES_LOAD_SRV

Legacy:
  --err-mode <WARN|FAIL>    ONLY if --allow-warn not explicitly set (CLI/env):
                              WARN => allow-warn=1
                              FAIL => allow-warn=0

Env path convention:
  default env dir           : \$PROJ_ROOT/env
  generated env dir         : \$PROJ_ROOT/env/generated

EOF
}

# -----------------------------
# Track which CLI flags were explicitly set (critical for precedence correctness)
# -----------------------------
declare -A CLI_SET=()
mark_set(){ CLI_SET["$1"]="1"; }

# -----------------------------
# Parse args (CLI values captured; env-file loaded after with re-apply)
# -----------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env-file) ENV_FILE="$2"; mark_set env_file; shift 2;;

    --scenario) SCENARIO="$2"; mark_set scenario; shift 2;;
    --ap) AP_NAME="$2"; mark_set ap; shift 2;;
    --band) BAND="$2"; mark_set band; shift 2;;
    --point) POINT="$2"; mark_set point; shift 2;;

    --ssid) SSID_EXPECTED="$2"; mark_set ssid; shift 2;;
    --bssid) BSSID_EXPECTED="$2"; mark_set bssid; shift 2;;

    --proj-root) PROJ_ROOT="$2"; mark_set proj_root; shift 2;;
    --raw-root) RAW_ROOT_OVERRIDE="$2"; mark_set raw_root; shift 2;;
    --out-dir) OUT_DIR_OVERRIDE="$2"; mark_set out_dir; shift 2;;

    --max-runs) MAX_RUNS="$2"; mark_set max_runs; shift 2;;
    --allow-warn) ALLOW_WARN="$2"; mark_set allow_warn; shift 2;;
    --strict-tag-match) STRICT_TAG_MATCH="$2"; mark_set strict_tag_match; shift 2;;

    --ping-min-base) PING_MIN_SAMPLES_BASE="$2"; mark_set pmb; shift 2;;
    --ping-min-load-ap) PING_MIN_SAMPLES_LOAD_AP="$2"; mark_set pmla; shift 2;;
    --ping-min-load-srv) PING_MIN_SAMPLES_LOAD_SRV="$2"; mark_set pmls; shift 2;;

    --err-mode) ERR_MODE="$2"; mark_set err_mode; shift 2;;

    -h|--help) usage; exit 0;;
    *) die "Unknown arg: $1";;
  esac
done

# -----------------------------
# Normalize PROJ_ROOT early (needed for default env dir behavior)
# -----------------------------
PROJ_ROOT="$(cd -- "$PROJ_ROOT" && pwd)"
ENV_DIR_DEFAULT="$PROJ_ROOT/env"
ENV_GEN_DIR_DEFAULT="$ENV_DIR_DEFAULT/generated"


ALLOW_WARN_SET_BY_ENV="0"


if [[ -n "${ENV_FILE:-}" ]]; then
  # Resolve env-file path:
  # 1) use as-is if absolute or exists in cwd
  # 2) else try $PROJ_ROOT/env/<name>
  # 3) else try $PROJ_ROOT/env/generated/<name>
  if [[ "$ENV_FILE" != /* ]]; then
    if [[ ! -f "$ENV_FILE" ]]; then
      if [[ -f "$ENV_DIR_DEFAULT/$ENV_FILE" ]]; then
        ENV_FILE="$ENV_DIR_DEFAULT/$ENV_FILE"
      elif [[ -f "$ENV_GEN_DIR_DEFAULT/$ENV_FILE" ]]; then
        ENV_FILE="$ENV_GEN_DIR_DEFAULT/$ENV_FILE"
      fi
    fi
  fi

  [[ -f "$ENV_FILE" ]] || die "env-file not found: $ENV_FILE"

  # Snapshot CLI values ONLY when flag explicitly set
  _cli_PROJ_ROOT="";        [[ -n "${CLI_SET[proj_root]+x}" ]] && _cli_PROJ_ROOT="$PROJ_ROOT"
  _cli_SCENARIO="";         [[ -n "${CLI_SET[scenario]+x}" ]] && _cli_SCENARIO="$SCENARIO"
  _cli_AP_NAME="";          [[ -n "${CLI_SET[ap]+x}" ]] && _cli_AP_NAME="$AP_NAME"
  _cli_BAND="";             [[ -n "${CLI_SET[band]+x}" ]] && _cli_BAND="$BAND"
  _cli_POINT="";            [[ -n "${CLI_SET[point]+x}" ]] && _cli_POINT="$POINT"

  _cli_SSID="";             [[ -n "${CLI_SET[ssid]+x}" ]] && _cli_SSID="$SSID_EXPECTED"
  _cli_BSSID="";            [[ -n "${CLI_SET[bssid]+x}" ]] && _cli_BSSID="$BSSID_EXPECTED"

  _cli_RAWROOT="";          [[ -n "${CLI_SET[raw_root]+x}" ]] && _cli_RAWROOT="$RAW_ROOT_OVERRIDE"
  _cli_OUTDIR="";           [[ -n "${CLI_SET[out_dir]+x}" ]] && _cli_OUTDIR="$OUT_DIR_OVERRIDE"

  _cli_MAXRUNS="";          [[ -n "${CLI_SET[max_runs]+x}" ]] && _cli_MAXRUNS="$MAX_RUNS"
  _cli_ALLOWWARN="";        [[ -n "${CLI_SET[allow_warn]+x}" ]] && _cli_ALLOWWARN="$ALLOW_WARN"
  _cli_STRICT="";           [[ -n "${CLI_SET[strict_tag_match]+x}" ]] && _cli_STRICT="$STRICT_TAG_MATCH"
  _cli_ERRMODE="";          [[ -n "${CLI_SET[err_mode]+x}" ]] && _cli_ERRMODE="$ERR_MODE"

  _cli_PMB="";              [[ -n "${CLI_SET[pmb]+x}" ]] && _cli_PMB="$PING_MIN_SAMPLES_BASE"
  _cli_PMLA="";             [[ -n "${CLI_SET[pmla]+x}" ]] && _cli_PMLA="$PING_MIN_SAMPLES_LOAD_AP"
  _cli_PMLS="";             [[ -n "${CLI_SET[pmls]+x}" ]] && _cli_PMLS="$PING_MIN_SAMPLES_LOAD_SRV"

  # Detect if env-file defines ALLOW_WARN (even if it's 0)
  unset ALLOW_WARN 2>/dev/null || true

  # shellcheck disable=SC1090
  set -a; source "$ENV_FILE"; set +a

  if [[ -v ALLOW_WARN ]]; then
    ALLOW_WARN_SET_BY_ENV="1"
  fi

  # Re-apply explicitly set CLI snapshots (only those)
  [[ -n "$_cli_PROJ_ROOT" ]] && PROJ_ROOT="$_cli_PROJ_ROOT"
  [[ -n "$_cli_SCENARIO" ]] && SCENARIO="$_cli_SCENARIO"
  [[ -n "$_cli_AP_NAME" ]] && AP_NAME="$_cli_AP_NAME"
  [[ -n "$_cli_BAND" ]] && BAND="$_cli_BAND"
  [[ -n "$_cli_POINT" ]] && POINT="$_cli_POINT"

  [[ -n "$_cli_SSID" ]] && SSID_EXPECTED="$_cli_SSID"
  [[ -n "$_cli_BSSID" ]] && BSSID_EXPECTED="$_cli_BSSID"

  [[ -n "$_cli_RAWROOT" ]] && RAW_ROOT_OVERRIDE="$_cli_RAWROOT"
  [[ -n "$_cli_OUTDIR" ]] && OUT_DIR_OVERRIDE="$_cli_OUTDIR"

  [[ -n "$_cli_MAXRUNS" ]] && MAX_RUNS="$_cli_MAXRUNS"
  [[ -n "$_cli_ALLOWWARN" ]] && ALLOW_WARN="$_cli_ALLOWWARN"
  [[ -n "$_cli_STRICT" ]] && STRICT_TAG_MATCH="$_cli_STRICT"
  [[ -n "$_cli_ERRMODE" ]] && ERR_MODE="$_cli_ERRMODE"

  [[ -n "$_cli_PMB" ]] && PING_MIN_SAMPLES_BASE="$_cli_PMB"
  [[ -n "$_cli_PMLA" ]] && PING_MIN_SAMPLES_LOAD_AP="$_cli_PMLA"
  [[ -n "$_cli_PMLS" ]] && PING_MIN_SAMPLES_LOAD_SRV="$_cli_PMLS"

  # Re-normalize after possible env override
  PROJ_ROOT="$(cd -- "$PROJ_ROOT" && pwd)"
  ENV_DIR_DEFAULT="$PROJ_ROOT/env"
  ENV_GEN_DIR_DEFAULT="$ENV_DIR_DEFAULT/generated"
fi


if [[ -n "${CLI_SET[allow_warn]+x}" ]]; then
  : # keep ALLOW_WARN as CLI set
else
  if [[ "$ALLOW_WARN_SET_BY_ENV" == "1" ]]; then
    : # keep ALLOW_WARN from env
  else
    if [[ -n "${ERR_MODE:-}" ]]; then
      if [[ "$ERR_MODE" == "WARN" ]]; then
        ALLOW_WARN="1"
      elif [[ "$ERR_MODE" == "FAIL" ]]; then
        ALLOW_WARN="0"
      else
        die "--err-mode must be WARN or FAIL (got: $ERR_MODE)"
      fi
    fi
  fi
fi
ALLOW_WARN="${ALLOW_WARN:-0}"

# -----------------------------
# Validate inputs
# -----------------------------
[[ -n "$SCENARIO" && -n "$AP_NAME" && -n "$BAND" && -n "$POINT" ]] || die "scenario/ap/band/point must be set"
[[ "$ALLOW_WARN" == "0" || "$ALLOW_WARN" == "1" ]] || die "--allow-warn must be 0|1"
[[ "$STRICT_TAG_MATCH" == "0" || "$STRICT_TAG_MATCH" == "1" ]] || die "--strict-tag-match must be 0|1"
[[ "$MAX_RUNS" =~ ^[0-9]+$ ]] || die "--max-runs must be integer"
[[ "$PING_MIN_SAMPLES_BASE" =~ ^[0-9]+$ ]] || die "--ping-min-base must be integer"
[[ "$PING_MIN_SAMPLES_LOAD_AP" =~ ^[0-9]+$ ]] || die "--ping-min-load-ap must be integer"
[[ "$PING_MIN_SAMPLES_LOAD_SRV" =~ ^[0-9]+$ ]] || die "--ping-min-load-srv must be integer"

need_cmd awk; need_cmd sed; need_cmd grep; need_cmd find; need_cmd sort; need_cmd wc; need_cmd date
command -v python3 >/dev/null 2>&1 || true

RAW_ROOT="${RAW_ROOT_OVERRIDE:-$PROJ_ROOT/data}"
RUN_BASE="$RAW_ROOT/raw/$SCENARIO/$AP_NAME/$BAND/$POINT"
[[ -d "$RUN_BASE" ]] || die "Raw base not found: $RUN_BASE"

OUT_DIR="${OUT_DIR_OVERRIDE:-$PROJ_ROOT/result/qc/$SCENARIO/$AP_NAME/$BAND/$POINT}"
mkdir -p "$OUT_DIR"

REPORT_TSV="$OUT_DIR/qc_runs.tsv"
SUMMARY_TXT="$OUT_DIR/qc_summary.txt"
MANIFEST_JSON="$OUT_DIR/manifest.json"

# -----------------------------
# Helpers
# -----------------------------
append_reason(){
  local var_name="$1" msg="$2"
  local cur="${!var_name:-}"
  if [[ -z "$cur" ]]; then
    printf -v "$var_name" "%s" "$msg"
  else
    printf -v "$var_name" "%s | %s" "$cur" "$msg"
  fi
}

meta_get(){
  # Usage: meta_get <file> <key>
  local f="$1" k="$2"
  awk -F'=' -v key="$k" '
    $1==key {sub(/^[^=]*=/,""); print $0; exit}
  ' "$f" 2>/dev/null || true
}

file_required(){
  local run_dir="$1" rel="$2"
  [[ -s "$run_dir/$rel" ]]
}

count_ping_samples(){
  local f="$1"
  [[ -s "$f" ]] || { echo "0"; return; }
  grep -Eo 'time[=<][[:space:]]*[0-9.]+' "$f" 2>/dev/null | wc -l | awk '{print $1}'
}

ping_has_summary(){
  local f="$1"
  [[ -s "$f" ]] || return 1
  grep -q "packets transmitted" "$f" 2>/dev/null && grep -q "packet loss" "$f" 2>/dev/null
}

json_check_and_extract_bps(){
  # Usage: json_check_and_extract_bps <json_file>
  # Output: "OK<TAB><bps_or_empty>" or "BAD<TAB>"
  local jf="$1"
  if [[ ! -s "$jf" ]]; then
    echo -e "BAD\t"
    return
  fi

  if command -v python3 >/dev/null 2>&1; then
    python3 - "$jf" <<'PY' 2>/dev/null
import json,sys
p=sys.argv[1]
try:
  j=json.load(open(p,'r',encoding='utf-8',errors='replace'))
  bps=None
  for path in (("end","sum_received","bits_per_second"),
               ("end","sum","bits_per_second"),
               ("end","sum_sent","bits_per_second")):
    cur=j
    ok=True
    for k in path:
      if isinstance(cur,dict) and k in cur:
        cur=cur[k]
      else:
        ok=False; break
    if ok and isinstance(cur,(int,float)):
      bps=float(cur); break
  if bps is None:
    print("OK\t")
  else:
    print("OK\t%.6f" % bps)
except Exception:
  print("BAD\t")
PY
  else
    head -c 1 "$jf" | grep -q '{' && tail -c 1 "$jf" | grep -q '}' && echo -e "OK\t" || echo -e "BAD\t"
  fi
}

stderr_nonempty_flag(){
  local run_dir="$1"
  local ef
  shopt -s nullglob
  for ef in "$run_dir/"*_err.txt; do
    if [[ -f "$ef" && -s "$ef" ]]; then
      echo "1"; return
    fi
  done
  shopt -u nullglob
  echo "0"
}

# -----------------------------
# Discover run directories (only real runs: must contain 00_meta.txt)
# -----------------------------
mapfile -t RUN_DIRS < <(
  find "$RUN_BASE" -mindepth 1 -maxdepth 1 -type d 2>/dev/null \
  | sort \
  | while read -r d; do
      [[ -s "$d/00_meta.txt" ]] && echo "$d"
    done
)
[[ "${#RUN_DIRS[@]}" -gt 0 ]] || die "No run directories (with 00_meta.txt) found under: $RUN_BASE"

if [[ "$MAX_RUNS" != "0" ]]; then
  RUN_DIRS=("${RUN_DIRS[@]:0:$MAX_RUNS}")
fi

# -----------------------------
# Report headers
# -----------------------------
echo -e "checked_utc\trun_id\tstatus\trun_valid\twarn\trun_dir\treasons\tssid_expected\tssid_actual\tbssid_expected\tbssid_actual\tmeta_scenario\tmeta_ap\tmeta_band\tmeta_point\tjson_tcp_dl\tjson_tcp_ul\tbps_tcp_dl\tbps_tcp_ul\tping_base_n\tping_load_ap_n\tping_load_srv_n\tping_base_summary\tping_load_ap_summary\tping_load_srv_summary\tudp_files\tstderr_nonempty" > "$REPORT_TSV"

ok=0; warn=0; fail=0

# -----------------------------
# Main loop
# -----------------------------
for run_dir in "${RUN_DIRS[@]}"; do
  run_id="$(basename "$run_dir")"
  checked_utc="$(iso_utc)"

  reasons=""
  status="OK"
  run_valid="1"
  warn_flag="0"

  meta="$run_dir/00_meta.txt"
  flags="$run_dir/13_validity_flags.txt"
  link_id="$run_dir/04_link_identity.txt"

  # Hard required files aligned to run_single_ap.sh (final-approval gate)
  hard_files=(
    "00_meta.txt"
    "01_versions.txt"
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
    if ! file_required "$run_dir" "$f"; then
      append_reason reasons "MISSING_OR_EMPTY:$f"
      status="FAIL"
      run_valid="0"
    fi
  done

  # Read identity actuals
  ssid_actual=""; bssid_actual=""
  if [[ -s "$link_id" ]]; then
    ssid_actual="$(meta_get "$link_id" "ssid_actual")"
    bssid_actual="$(meta_get "$link_id" "bssid_actual")"
  fi

  # Meta fields (optional; can be enforced with STRICT_TAG_MATCH)
  meta_scenario=""; meta_ap=""; meta_band=""; meta_point=""
  if [[ -s "$meta" ]]; then
    meta_scenario="$(meta_get "$meta" "scenario")"
    meta_ap="$(meta_get "$meta" "ap")"
    meta_band="$(meta_get "$meta" "band")"
    meta_point="$(meta_get "$meta" "point")"
  fi

  if [[ "$STRICT_TAG_MATCH" == "1" ]]; then
    if [[ -n "$meta_scenario" && "$meta_scenario" != "$SCENARIO" ]]; then
      append_reason reasons "META_MISMATCH:scenario"
      status="FAIL"; run_valid="0"
    fi
    if [[ -n "$meta_ap" && "$meta_ap" != "$AP_NAME" ]]; then
      append_reason reasons "META_MISMATCH:ap"
      status="FAIL"; run_valid="0"
    fi
    if [[ -n "$meta_band" && "$meta_band" != "$BAND" ]]; then
      append_reason reasons "META_MISMATCH:band"
      status="FAIL"; run_valid="0"
    fi
    if [[ -n "$meta_point" && "$meta_point" != "$POINT" ]]; then
      append_reason reasons "META_MISMATCH:point"
      status="FAIL"; run_valid="0"
    fi
  fi

  # SSID/BSSID expectation checks (hard if expected provided)
  if [[ -n "${SSID_EXPECTED:-}" ]]; then
    if [[ -z "${ssid_actual:-}" ]]; then
      append_reason reasons "SSID_ACTUAL_MISSING"
      status="FAIL"; run_valid="0"
    elif [[ "$ssid_actual" != "$SSID_EXPECTED" ]]; then
      append_reason reasons "SSID_MISMATCH"
      status="FAIL"; run_valid="0"
    fi
  fi

  if [[ -n "${BSSID_EXPECTED:-}" ]]; then
    if [[ -z "${bssid_actual:-}" ]]; then
      append_reason reasons "BSSID_ACTUAL_MISSING"
      status="FAIL"; run_valid="0"
    elif [[ "${bssid_actual,,}" != "${BSSID_EXPECTED,,}" ]]; then
      append_reason reasons "BSSID_MISMATCH"
      status="FAIL"; run_valid="0"
    fi
  fi

  # Ping sample counts + summary presence
  ping_base_file="$run_dir/05_ping_baseline_to_server.txt"
  ping_load_ap_file="$run_dir/09_ping_under_load_to_AP.txt"
  ping_load_srv_file="$run_dir/09b_ping_under_load_to_server.txt" # optional

  ping_base_n="$(count_ping_samples "$ping_base_file")"
  ping_load_ap_n="$(count_ping_samples "$ping_load_ap_file")"
  ping_load_srv_n="$(count_ping_samples "$ping_load_srv_file")"

  ping_base_summary="0"; ping_load_ap_summary="0"; ping_load_srv_summary="0"
  ping_has_summary "$ping_base_file" && ping_base_summary="1" || true
  ping_has_summary "$ping_load_ap_file" && ping_load_ap_summary="1" || true
  if [[ -s "$ping_load_srv_file" ]]; then
    ping_has_summary "$ping_load_srv_file" && ping_load_srv_summary="1" || ping_load_srv_summary="0"
  fi

  # Hard minimums for final approval
  if [[ "$ping_base_n" -lt "$PING_MIN_SAMPLES_BASE" || "$ping_base_summary" != "1" ]]; then
    append_reason reasons "PING_BASE_INSUFFICIENT"
    status="FAIL"; run_valid="0"
  fi
  if [[ "$ping_load_ap_n" -lt "$PING_MIN_SAMPLES_LOAD_AP" || "$ping_load_ap_summary" != "1" ]]; then
    append_reason reasons "PING_LOAD_AP_INSUFFICIENT"
    status="FAIL"; run_valid="0"
  fi

  # Under-load server ping is OPTIONAL. If file exists, validate it; otherwise do nothing.
  if [[ -s "$ping_load_srv_file" ]]; then
    if [[ "$ping_load_srv_n" -lt "$PING_MIN_SAMPLES_LOAD_SRV" || "$ping_load_srv_summary" != "1" ]]; then
      append_reason reasons "PING_LOAD_SRV_INSUFFICIENT"
      warn_flag="1"
      [[ "$status" == "OK" ]] && status="WARN"
    fi
  fi

  # JSON validity + bps extraction
  json_tcp_dl="OK"; json_tcp_ul="OK"
  bps_tcp_dl=""; bps_tcp_ul=""

  dl_res="$(json_check_and_extract_bps "$run_dir/06_iperf3_tcp_DL.json")"
  ul_res="$(json_check_and_extract_bps "$run_dir/07_iperf3_tcp_UL.json")"

  json_tcp_dl="$(echo "$dl_res" | awk -F'\t' '{print $1}')"
  bps_tcp_dl="$(echo "$dl_res" | awk -F'\t' '{print $2}')"
  json_tcp_ul="$(echo "$ul_res" | awk -F'\t' '{print $1}')"
  bps_tcp_ul="$(echo "$ul_res" | awk -F'\t' '{print $2}')"

  if [[ "$json_tcp_dl" != "OK" ]]; then
    append_reason reasons "JSON_BAD:06_iperf3_tcp_DL.json"
    status="FAIL"; run_valid="0"
  fi
  if [[ "$json_tcp_ul" != "OK" ]]; then
    append_reason reasons "JSON_BAD:07_iperf3_tcp_UL.json"
    status="FAIL"; run_valid="0"
  fi

  # Stderr non-empty is WARN (iperf/ping sometimes write benign warnings)
  stderr_nonempty="$(stderr_nonempty_flag "$run_dir")"
  if [[ "$stderr_nonempty" == "1" ]]; then
    append_reason reasons "STDERR_NONEMPTY"
    warn_flag="1"
    [[ "$status" == "OK" ]] && status="WARN"
  fi

  # Optional UDP sweep files count
  udp_files="$(find "$run_dir" -maxdepth 1 -type f -name "10_udp_*.json" 2>/dev/null | wc -l | awk '{print $1}')"

  # Cross-check existing run_valid in flags (WARN on mismatch)
  existing_run_valid=""
  if [[ -s "$flags" ]]; then
    existing_run_valid="$(meta_get "$flags" "run_valid")"
  fi
  if [[ -n "${existing_run_valid:-}" ]]; then
    if [[ "$existing_run_valid" != "$run_valid" ]]; then
      append_reason reasons "RUN_VALID_MISMATCH(existing:$existing_run_valid computed:$run_valid)"
      warn_flag="1"
      [[ "$status" == "OK" ]] && status="WARN"
    fi
  else
    append_reason reasons "RUN_VALID_MISSING_IN_FLAGS"
    warn_flag="1"
    [[ "$status" == "OK" ]] && status="WARN"
  fi

  [[ -n "$reasons" ]] || reasons="OK"

  echo -e "${checked_utc}\t${run_id}\t${status}\t${run_valid}\t${warn_flag}\t${run_dir}\t${reasons}\t${SSID_EXPECTED}\t${ssid_actual}\t${BSSID_EXPECTED}\t${bssid_actual}\t${meta_scenario}\t${meta_ap}\t${meta_band}\t${meta_point}\t${json_tcp_dl}\t${json_tcp_ul}\t${bps_tcp_dl}\t${bps_tcp_ul}\t${ping_base_n}\t${ping_load_ap_n}\t${ping_load_srv_n}\t${ping_base_summary}\t${ping_load_ap_summary}\t${ping_load_srv_summary}\t${udp_files}\t${stderr_nonempty}" >> "$REPORT_TSV"

  if [[ "$status" == "OK" ]]; then
    ok=$((ok+1))
  elif [[ "$status" == "WARN" ]]; then
    warn=$((warn+1))
  else
    fail=$((fail+1))
  fi
done

# -----------------------------
# Summary
# -----------------------------
total=$((ok+warn+fail))
final_approved="0"
if [[ "$fail" -eq 0 ]]; then
  if [[ "$ALLOW_WARN" == "1" ]]; then
    final_approved="1"
  else
    [[ "$warn" -eq 0 ]] && final_approved="1" || final_approved="0"
  fi
fi

{
  echo "checked_utc=$(iso_utc)"
  echo "proj_root=$PROJ_ROOT"
  echo "env_dir_default=$ENV_DIR_DEFAULT"
  echo "env_generated_dir=$ENV_GEN_DIR_DEFAULT"
  echo "env_file=${ENV_FILE:-}"
  echo "raw_base=$RUN_BASE"
  echo "scenario=$SCENARIO ap=$AP_NAME band=$BAND point=$POINT"
  echo "ssid_expected=$SSID_EXPECTED"
  echo "bssid_expected=$BSSID_EXPECTED"
  echo "allow_warn=$ALLOW_WARN strict_tag_match=$STRICT_TAG_MATCH"
  echo "ping_mins: base=$PING_MIN_SAMPLES_BASE load_ap=$PING_MIN_SAMPLES_LOAD_AP load_srv=$PING_MIN_SAMPLES_LOAD_SRV"
  echo "runs_total=$total ok=$ok warn=$warn fail=$fail"
  echo "FINAL_APPROVED=$final_approved"
  echo ""
  echo "Report: $REPORT_TSV"
  echo ""
  echo "Failing runs:"
  awk -F'\t' 'NR>1 && $3=="FAIL"{print " - " $2 " :: " $7}' "$REPORT_TSV" || true
  echo ""
  echo "Warn runs:"
  awk -F'\t' 'NR>1 && $3=="WARN"{print " - " $2 " :: " $7}' "$REPORT_TSV" || true
} > "$SUMMARY_TXT"

# -----------------------------
# Manifest JSON
# -----------------------------
python3 - "$MANIFEST_JSON" <<PY 2>/dev/null || true
import json,datetime
m = {
  "checked_utc": datetime.datetime.utcnow().isoformat()+"Z",
  "proj_root": "${PROJ_ROOT}",
  "env_dir_default": "${ENV_DIR_DEFAULT}",
  "env_generated_dir": "${ENV_GEN_DIR_DEFAULT}",
  "env_file": "${ENV_FILE}",
  "raw_base": "${RUN_BASE}",
  "scenario": "${SCENARIO}",
  "ap": "${AP_NAME}",
  "band": "${BAND}",
  "point": "${POINT}",
  "ssid_expected": "${SSID_EXPECTED}",
  "bssid_expected": "${BSSID_EXPECTED}",
  "allow_warn": int("${ALLOW_WARN}"),
  "strict_tag_match": int("${STRICT_TAG_MATCH}"),
  "ping_min_samples": {
    "base": int("${PING_MIN_SAMPLES_BASE}"),
    "load_ap": int("${PING_MIN_SAMPLES_LOAD_AP}"),
    "load_srv": int("${PING_MIN_SAMPLES_LOAD_SRV}")
  },
  "counts": {"total": ${total}, "ok": ${ok}, "warn": ${warn}, "fail": ${fail}},
  "final_approved": int(${final_approved}),
  "outputs": {
    "qc_runs_tsv": "${REPORT_TSV}",
    "qc_summary_txt": "${SUMMARY_TXT}"
  }
}
open("${MANIFEST_JSON}","w",encoding="utf-8").write(json.dumps(m, indent=2))
PY

# -----------------------------
# Console summary
# -----------------------------
echo "== QC DONE =="
echo "Raw base       : $RUN_BASE"
echo "Out dir        : $OUT_DIR"
echo "Counts         : total=$total ok=$ok warn=$warn fail=$fail"
echo "ALLOW_WARN     : $ALLOW_WARN (0 => WARN blocks final approval)"
echo "FINAL_APPROVED : $final_approved"
echo "Report         : $REPORT_TSV"
echo "Summary        : $SUMMARY_TXT"
echo "Manifest       : $MANIFEST_JSON"

# -----------------------------
# Exit policy (final approval gate)
# -----------------------------
if [[ "$final_approved" == "1" ]]; then
  exit 0
fi
exit 2
