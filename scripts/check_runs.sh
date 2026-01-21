#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# check_runs.sh — Final raw-data validation gate (QC)  [READ-ONLY]
#
# CLI (batch presets):
#   ./check_runs.sh --baseline
#   ./check_runs.sh --stability
#
# baseline layout (runs):
#   $RAW_ROOT/raw/<scenario>/baseline/<ap>/<band>/<point>/<run_id>/
#   run iff: 00_meta.txt exists and non-empty
#
# stability layout (runs):
#   $RAW_ROOT/raw/<scenario>/stability/<ap>/<run_id>/timeseries/chunks/chunk_XXXX/
#
# Outputs (aggregated):
#   $PROJ_ROOT/result/qc/<mode>/
#     qc_runs.tsv
#     qc_summary.txt
#     manifest.json
#
# Exit code (final gate):
#   final_approved=1 => exit 0
#   otherwise        => exit 2
# ============================================================

die(){ echo "ERROR: $*" >&2; exit 2; }
need_cmd(){ command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }
iso_utc(){ date -u --iso-8601=seconds 2>/dev/null || date -u +"%Y-%m-%dT%H:%M:%SZ"; }

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT_DEFAULT="$(cd -- "$SCRIPT_DIR/.." && pwd)"

# -----------------------------
# Defaults (may be overridden by env / CLI)
# -----------------------------
PROJ_ROOT="${PROJ_ROOT:-$PROJ_ROOT_DEFAULT}"
RAW_ROOT_OVERRIDE=""
OUT_DIR_OVERRIDE=""

MODE=""                          # baseline|stability (required via preset)
SCENARIO_FILTER=""               # optional
AP_FILTER=""                     # optional
BAND_FILTER=""                   # optional
POINT_FILTER=""                  # optional

# Expectations (baseline only; optional)
SSID_EXPECTED_GLOBAL="${SSID_EXPECTED:-${SSID:-${SSID_DEFAULT:-}}}"
BSSID_EXPECTED_GLOBAL="${BSSID_EXPECTED:-${BSSID:-${BSSID_DEFAULT:-}}}"

# Behavior
MAX_RUNS="${MAX_RUNS:-0}"                     # 0 => no limit (overall)
ALLOW_WARN="${ALLOW_WARN:-0}"                 # 0 => WARN blocks final approval
STRICT_TAG_MATCH="${STRICT_TAG_MATCH:-1}"     # default ON for batch mode
AUTO_ENV="${AUTO_ENV:-1}"                     # baseline: try env lookup per AP+band
PROGRESS_EVERY="${PROGRESS_EVERY:-1}"         # print progress every N runs (TTY only)

# baseline ping mins
PING_MIN_SAMPLES_BASE="${PING_MIN_SAMPLES_BASE:-5}"
PING_MIN_SAMPLES_LOAD_AP="${PING_MIN_SAMPLES_LOAD_AP:-5}"
PING_MIN_SAMPLES_LOAD_SRV="${PING_MIN_SAMPLES_LOAD_SRV:-5}"

# stability QC knobs
STAB_MIN_CHUNKS="${STAB_MIN_CHUNKS:-5}"
# require at least one file per chunk matching this glob (space-separated supported via env)
# default: accept any file (i.e., chunk dir non-empty)
STAB_CHUNK_REQUIRED_GLOB="${STAB_CHUNK_REQUIRED_GLOB:-*}"

usage(){
  cat <<EOF
Usage:
  $0 --baseline [options]
  $0 --stability [options]

Batch presets:
  --baseline                 QC baseline runs under raw/<scenario>/baseline/...
  --stability                QC stability runs under raw/<scenario>/stability/<ap>/<run_id>/...

Optional filters:
  --scenario <name>
  --ap <ap_name>
  --band <band>              (baseline: path band; stability: parsed from run_id when possible)
  --point <point>            (baseline: path point; stability: parsed from run_id when possible)

Baseline expectations (optional but recommended):
  --ssid <ssid>              Global expected SSID (applies to all baseline runs)
  --bssid <bssid>            Global expected BSSID (applies to all baseline runs)

Paths:
  --proj-root <path>         default: $PROJ_ROOT
  --raw-root <path>          default: \$PROJ_ROOT/data
  --out-dir <path>           default: \$PROJ_ROOT/result/qc/<mode>

Behavior:
  --max-runs <N>             default: $MAX_RUNS (0 => all)
  --allow-warn <0|1>         default: $ALLOW_WARN
  --strict-tag-match <0|1>   default: $STRICT_TAG_MATCH
  --auto-env <0|1>           default: $AUTO_ENV (baseline only)
  --progress-every <N>       default: $PROGRESS_EVERY (TTY only)

Baseline ping minimums:
  --ping-min-base <N>        default: $PING_MIN_SAMPLES_BASE
  --ping-min-load-ap <N>     default: $PING_MIN_SAMPLES_LOAD_AP
  --ping-min-load-srv <N>    default: $PING_MIN_SAMPLES_LOAD_SRV

Stability QC:
  --stab-min-chunks <N>      default: $STAB_MIN_CHUNKS
  --stab-chunk-glob <glob>   default: $STAB_CHUNK_REQUIRED_GLOB
                              Example: "*.json"  (require at least one json per chunk)

EOF
}

# -----------------------------
# Parse args
# -----------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --baseline) MODE="baseline"; shift;;
    --stability) MODE="stability"; shift;;

    --scenario) SCENARIO_FILTER="$2"; shift 2;;
    --ap) AP_FILTER="$2"; shift 2;;
    --band) BAND_FILTER="$2"; shift 2;;
    --point) POINT_FILTER="$2"; shift 2;;

    --ssid) SSID_EXPECTED_GLOBAL="$2"; shift 2;;
    --bssid) BSSID_EXPECTED_GLOBAL="$2"; shift 2;;

    --proj-root) PROJ_ROOT="$2"; shift 2;;
    --raw-root) RAW_ROOT_OVERRIDE="$2"; shift 2;;
    --out-dir) OUT_DIR_OVERRIDE="$2"; shift 2;;

    --max-runs) MAX_RUNS="$2"; shift 2;;
    --allow-warn) ALLOW_WARN="$2"; shift 2;;
    --strict-tag-match) STRICT_TAG_MATCH="$2"; shift 2;;
    --auto-env) AUTO_ENV="$2"; shift 2;;
    --progress-every) PROGRESS_EVERY="$2"; shift 2;;

    --ping-min-base) PING_MIN_SAMPLES_BASE="$2"; shift 2;;
    --ping-min-load-ap) PING_MIN_SAMPLES_LOAD_AP="$2"; shift 2;;
    --ping-min-load-srv) PING_MIN_SAMPLES_LOAD_SRV="$2"; shift 2;;

    --stab-min-chunks) STAB_MIN_CHUNKS="$2"; shift 2;;
    --stab-chunk-glob) STAB_CHUNK_REQUIRED_GLOB="$2"; shift 2;;

    -h|--help) usage; exit 0;;
    *) die "Unknown arg: $1";;
  esac
done

# -----------------------------
# Validate inputs
# -----------------------------
[[ -n "$MODE" ]] || die "You must pass exactly one preset: --baseline or --stability"
[[ "$ALLOW_WARN" == "0" || "$ALLOW_WARN" == "1" ]] || die "--allow-warn must be 0|1"
[[ "$STRICT_TAG_MATCH" == "0" || "$STRICT_TAG_MATCH" == "1" ]] || die "--strict-tag-match must be 0|1"
[[ "$AUTO_ENV" == "0" || "$AUTO_ENV" == "1" ]] || die "--auto-env must be 0|1"
[[ "$MAX_RUNS" =~ ^[0-9]+$ ]] || die "--max-runs must be integer"
[[ "$PROGRESS_EVERY" =~ ^[0-9]+$ ]] || die "--progress-every must be integer"
[[ "$PING_MIN_SAMPLES_BASE" =~ ^[0-9]+$ ]] || die "--ping-min-base must be integer"
[[ "$PING_MIN_SAMPLES_LOAD_AP" =~ ^[0-9]+$ ]] || die "--ping-min-load-ap must be integer"
[[ "$PING_MIN_SAMPLES_LOAD_SRV" =~ ^[0-9]+$ ]] || die "--ping-min-load-srv must be integer"
[[ "$STAB_MIN_CHUNKS" =~ ^[0-9]+$ ]] || die "--stab-min-chunks must be integer"

need_cmd awk; need_cmd sed; need_cmd grep; need_cmd find; need_cmd sort; need_cmd wc; need_cmd date

PROJ_ROOT="$(cd -- "$PROJ_ROOT" && pwd)"
RAW_ROOT="${RAW_ROOT_OVERRIDE:-$PROJ_ROOT/data}"
RAW_ROOT="$(cd -- "$RAW_ROOT" && pwd)"

RAW_BASE="$RAW_ROOT/raw"
[[ -d "$RAW_BASE" ]] || die "Raw base not found: $RAW_BASE"

OUT_DIR="${OUT_DIR_OVERRIDE:-$PROJ_ROOT/result/qc/$MODE}"
mkdir -p "$OUT_DIR"

REPORT_TSV="$OUT_DIR/qc_runs.tsv"
SUMMARY_TXT="$OUT_DIR/qc_summary.txt"
MANIFEST_JSON="$OUT_DIR/manifest.json"

ENV_DIR="$PROJ_ROOT/env"
ENV_GEN_DIR="$ENV_DIR/generated"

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
  local f="$1" k="$2"
  awk -F'=' -v key="$k" '
    $1==key {sub(/^[^=]*=/,""); print $0; exit}
  ' "$f" 2>/dev/null || true
}

env_get(){
  local f="$1" k="$2"
  [[ -f "$f" ]] || return 0
  awk -v key="$k" '
    BEGIN{FS="="}
    /^[[:space:]]*#/ {next}
    /^[[:space:]]*$/ {next}
    {
      line=$0
      sub(/^[[:space:]]*export[[:space:]]+/,"",line)
      split(line, a, "=")
      kk=a[1]
      gsub(/^[[:space:]]+|[[:space:]]+$/,"",kk)
      if (kk!=key) next
      vv=substr(line, index(line,"=")+1)
      gsub(/^[[:space:]]+|[[:space:]]+$/,"",vv)
      if (vv ~ /^".*"$/) {vv=substr(vv,2,length(vv)-2)}
      if (vv ~ /^'\''.*'\''$/) {vv=substr(vv,2,length(vv)-2)}
      print vv
      exit
    }
  ' "$f" 2>/dev/null || true
}

auto_env_file_for(){
  local ap="$1" band="$2"
  local cand
  for cand in \
    "$ENV_DIR/${ap}_${band}.env" \
    "$ENV_GEN_DIR/${ap}_${band}.env" \
    "$ENV_DIR/${ap}.env" \
    "$ENV_GEN_DIR/${ap}.env"
  do
    [[ -f "$cand" ]] && { echo "$cand"; return; }
  done
  echo ""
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
      echo "1"; shopt -u nullglob; return
    fi
  done
  shopt -u nullglob
  echo "0"
}

progress_tick(){
  local cur="$1" total="$2" mode="$3" ok="$4" warn="$5" fail="$6"
  [[ -t 2 ]] || return 0
  [[ "$total" -gt 0 ]] || return 0

  if (( cur == 1 || cur == total || cur % PROGRESS_EVERY == 0 )); then
    local pct=$(( cur * 100 / total ))
    printf "\r\033[2KQC %-9s %3d%%  (%d/%d)  ok=%d warn=%d fail=%d" \
      "$mode" "$pct" "$cur" "$total" "$ok" "$warn" "$fail" >&2
  fi
}



# -----------------------------
# Required files preset (baseline)
# -----------------------------
hard_files_baseline=(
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

# -----------------------------
# Discover runs
# -----------------------------
RUN_DIRS=()
RUN_KEYS=() # scenario|ap|band|point|run_id

if [[ "$MODE" == "baseline" ]]; then
  mapfile -t META_FILES < <( find "$RAW_BASE" -type f -name "00_meta.txt" 2>/dev/null | sort )
  [[ "${#META_FILES[@]}" -gt 0 ]] || die "No 00_meta.txt found anywhere under: $RAW_BASE"

  for mf in "${META_FILES[@]}"; do
    [[ -s "$mf" ]] || continue
    rel="${mf#$RAW_BASE/}"             # <scenario>/<mode>/<ap>/<band>/<point>/<run_id>/00_meta.txt
    scenario="${rel%%/*}"
    rest="${rel#*/}"
    mode="${rest%%/*}"
    [[ "$mode" == "baseline" ]] || continue

    rest2="${rest#*/}"                 # <ap>/<band>/<point>/<run_id>/00_meta.txt
    ap="${rest2%%/*}"
    rest3="${rest2#*/}"
    band="${rest3%%/*}"
    rest4="${rest3#*/}"
    point="${rest4%%/*}"
    rest5="${rest4#*/}"
    run_id="${rest5%%/*}"

    [[ -n "$scenario" && -n "$ap" && -n "$band" && -n "$point" && -n "$run_id" ]] || continue

    [[ -n "$SCENARIO_FILTER" && "$scenario" != "$SCENARIO_FILTER" ]] && continue
    [[ -n "$AP_FILTER" && "$ap" != "$AP_FILTER" ]] && continue
    [[ -n "$BAND_FILTER" && "$band" != "$BAND_FILTER" ]] && continue
    [[ -n "$POINT_FILTER" && "$point" != "$POINT_FILTER" ]] && continue

    run_dir="$RAW_BASE/$scenario/baseline/$ap/$band/$point/$run_id"
    [[ -d "$run_dir" ]] || continue
    RUN_DIRS+=("$run_dir")
    RUN_KEYS+=("${scenario}|${ap}|${band}|${point}|${run_id}")
  done

else
  # stability layout (runs):
  # $RAW_ROOT/raw/<scenario>/stability/<ap>/<run_id>/
  # run iff: 00_meta.txt exists and non-empty (created by stability_runner.sh)

  mapfile -t STAB_META < <(
    find "$RAW_BASE" -type f -path "*/stability/*/*/00_meta.txt" 2>/dev/null | sort
  )
  [[ "${#STAB_META[@]}" -gt 0 ]] || die "No stability runs found under: $RAW_BASE (expected raw/<scenario>/stability/<ap>/<run_id>/00_meta.txt)"

  for mf in "${STAB_META[@]}"; do
    [[ -s "$mf" ]] || continue

    # rel: <scenario>/stability/<ap>/<run_id>/00_meta.txt
    rel="${mf#$RAW_BASE/}"
    scenario="${rel%%/*}"
    rest="${rel#*/}"
    submode="${rest%%/*}"
    [[ "$submode" == "stability" ]] || continue

    rest2="${rest#*/}"          # <ap>/<run_id>/00_meta.txt
    ap="${rest2%%/*}"
    rest3="${rest2#*/}"
    run_id="${rest3%%/*}"

    [[ -n "$scenario" && -n "$ap" && -n "$run_id" ]] || continue

    [[ -n "$SCENARIO_FILTER" && "$scenario" != "$SCENARIO_FILTER" ]] && continue
    [[ -n "$AP_FILTER" && "$ap" != "$AP_FILTER" ]] && continue

    # Extract band + point from run_id (best effort)
    band=""; point=""
    [[ "$run_id" == *_2p4g_* ]] && band="2p4g"
    [[ "$run_id" == *_5g_*   ]] && band="5g"
    [[ "$run_id" == *_6g_*   ]] && band="6g"

    [[ "$run_id" == *_near_* ]] && point="near"
    [[ "$run_id" == *_mid_*  ]] && point="mid"
    [[ "$run_id" == *_far_*  ]] && point="far"

    [[ -n "$BAND_FILTER"  && -n "$band"  && "$band"  != "$BAND_FILTER"  ]] && continue
    [[ -n "$POINT_FILTER" && -n "$point" && "$point" != "$POINT_FILTER" ]] && continue

    run_dir="$RAW_BASE/$scenario/stability/$ap/$run_id"
    [[ -d "$run_dir" ]] || continue

    RUN_DIRS+=("$run_dir")
    RUN_KEYS+=("${scenario}|${ap}|${band}|${point}|${run_id}")
  done
fi


[[ "${#RUN_DIRS[@]}" -gt 0 ]] || die "No runs discovered for mode=$MODE with given filters"

if [[ "$MAX_RUNS" != "0" ]]; then
  RUN_DIRS=("${RUN_DIRS[@]:0:$MAX_RUNS}")
  RUN_KEYS=("${RUN_KEYS[@]:0:$MAX_RUNS}")
fi

total_runs="${#RUN_DIRS[@]}"

# -----------------------------
# Report headers
# -----------------------------
if [[ "$MODE" == "baseline" ]]; then
  echo -e "checked_utc\tscenario\tmode\tap\tband\tpoint\trun_id\tstatus\trun_valid\twarn\trun_dir\treasons\tssid_expected\tssid_actual\tbssid_expected\tbssid_actual\tmeta_scenario\tmeta_ap\tmeta_band\tmeta_point\tjson_tcp_dl\tjson_tcp_ul\tbps_tcp_dl\tbps_tcp_ul\tping_base_n\tping_load_ap_n\tping_load_srv_n\tping_base_summary\tping_load_ap_summary\tping_load_srv_summary\tudp_files\tstderr_nonempty\tenv_file_used" > "$REPORT_TSV"
else
  echo -e "checked_utc\tscenario\tmode\tap\tband\tpoint\trun_id\tstatus\trun_valid\twarn\trun_dir\treasons\tchunks_total\tchunks_ok\tchunks_bad" > "$REPORT_TSV"
fi

ok=0; warn=0; fail=0

# -----------------------------
# Main loop
# -----------------------------
for i in "${!RUN_DIRS[@]}"; do
  run_dir="${RUN_DIRS[$i]}"
  IFS='|' read -r scenario ap band point run_id <<<"${RUN_KEYS[$i]}"
  checked_utc="$(iso_utc)"


  reasons=""
  status="OK"
  run_valid="1"
  warn_flag="0"

  if [[ "$MODE" == "baseline" ]]; then
    meta="$run_dir/00_meta.txt"
    flags="$run_dir/13_validity_flags.txt"
    link_id="$run_dir/04_link_identity.txt"

    # Determine expected SSID/BSSID (per-run)
    ssid_expected="$SSID_EXPECTED_GLOBAL"
    bssid_expected="$BSSID_EXPECTED_GLOBAL"
    env_used=""

    if [[ -z "${ssid_expected:-}" && "$AUTO_ENV" == "1" ]]; then
      env_used="$(auto_env_file_for "$ap" "$band")"
      if [[ -n "$env_used" ]]; then
        ssid_expected="$(env_get "$env_used" "SSID_EXPECTED")"
        [[ -z "$ssid_expected" ]] && ssid_expected="$(env_get "$env_used" "SSID")"
        [[ -z "$ssid_expected" ]] && ssid_expected="$(env_get "$env_used" "SSID_DEFAULT")"
        bssid_expected="$(env_get "$env_used" "BSSID_EXPECTED")"
        [[ -z "$bssid_expected" ]] && bssid_expected="$(env_get "$env_used" "BSSID")"
        [[ -z "$bssid_expected" ]] && bssid_expected="$(env_get "$env_used" "BSSID_DEFAULT")"
      fi
    else
      [[ "$AUTO_ENV" == "1" ]] && env_used="$(auto_env_file_for "$ap" "$band")"
    fi

    # Hard required files
    for f in "${hard_files_baseline[@]}"; do
      if ! file_required "$run_dir" "$f"; then
        append_reason reasons "MISSING_OR_EMPTY:$f"
        status="FAIL"
        run_valid="0"
      fi
    done

    # Identity actuals
    ssid_actual=""; bssid_actual=""
    if [[ -s "$link_id" ]]; then
      ssid_actual="$(meta_get "$link_id" "ssid_actual")"
      bssid_actual="$(meta_get "$link_id" "bssid_actual")"
    fi

    # Meta tags
    meta_scenario=""; meta_ap=""; meta_band=""; meta_point=""
    if [[ -s "$meta" ]]; then
      meta_scenario="$(meta_get "$meta" "scenario")"
      meta_ap="$(meta_get "$meta" "ap")"
      meta_band="$(meta_get "$meta" "band")"
      meta_point="$(meta_get "$meta" "point")"
    fi

    if [[ "$STRICT_TAG_MATCH" == "1" ]]; then
      [[ -n "$meta_scenario" && "$meta_scenario" != "$scenario" ]] && { append_reason reasons "META_MISMATCH:scenario"; status="FAIL"; run_valid="0"; }
      [[ -n "$meta_ap"       && "$meta_ap"       != "$ap"       ]] && { append_reason reasons "META_MISMATCH:ap";       status="FAIL"; run_valid="0"; }
      [[ -n "$meta_band"     && "$meta_band"     != "$band"     ]] && { append_reason reasons "META_MISMATCH:band";     status="FAIL"; run_valid="0"; }
      [[ -n "$meta_point"    && "$meta_point"    != "$point"    ]] && { append_reason reasons "META_MISMATCH:point";    status="FAIL"; run_valid="0"; }
    fi

    # SSID/BSSID checks (hard if expected provided)
    if [[ -n "${ssid_expected:-}" ]]; then
      [[ -z "${ssid_actual:-}" ]] && { append_reason reasons "SSID_ACTUAL_MISSING"; status="FAIL"; run_valid="0"; }
      [[ -n "${ssid_actual:-}" && "$ssid_actual" != "$ssid_expected" ]] && { append_reason reasons "SSID_MISMATCH"; status="FAIL"; run_valid="0"; }
    fi
    if [[ -n "${bssid_expected:-}" ]]; then
      [[ -z "${bssid_actual:-}" ]] && { append_reason reasons "BSSID_ACTUAL_MISSING"; status="FAIL"; run_valid="0"; }
      [[ -n "${bssid_actual:-}" && "${bssid_actual,,}" != "${bssid_expected,,}" ]] && { append_reason reasons "BSSID_MISMATCH"; status="FAIL"; run_valid="0"; }
    fi

    # Ping checks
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

    if [[ "$ping_base_n" -lt "$PING_MIN_SAMPLES_BASE" || "$ping_base_summary" != "1" ]]; then
      append_reason reasons "PING_BASE_INSUFFICIENT"
      status="FAIL"; run_valid="0"
    fi
    if [[ "$ping_load_ap_n" -lt "$PING_MIN_SAMPLES_LOAD_AP" || "$ping_load_ap_summary" != "1" ]]; then
      append_reason reasons "PING_LOAD_AP_INSUFFICIENT"
      status="FAIL"; run_valid="0"
    fi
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

    [[ "$json_tcp_dl" != "OK" ]] && { append_reason reasons "JSON_BAD:06_iperf3_tcp_DL.json"; status="FAIL"; run_valid="0"; }
    [[ "$json_tcp_ul" != "OK" ]] && { append_reason reasons "JSON_BAD:07_iperf3_tcp_UL.json"; status="FAIL"; run_valid="0"; }

    # Stderr WARN
    stderr_nonempty="$(stderr_nonempty_flag "$run_dir")"
    if [[ "$stderr_nonempty" == "1" ]]; then
      append_reason reasons "STDERR_NONEMPTY"
      warn_flag="1"
      [[ "$status" == "OK" ]] && status="WARN"
    fi

    udp_files="$(find "$run_dir" -maxdepth 1 -type f -name "10_udp_*.json" 2>/dev/null | wc -l | awk '{print $1}')"

    # Cross-check run_valid in flags (WARN)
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

    echo -e "${checked_utc}\t${scenario}\tbaseline\t${ap}\t${band}\t${point}\t${run_id}\t${status}\t${run_valid}\t${warn_flag}\t${run_dir}\t${reasons}\t${ssid_expected}\t${ssid_actual}\t${bssid_expected}\t${bssid_actual}\t${meta_scenario}\t${meta_ap}\t${meta_band}\t${meta_point}\t${json_tcp_dl}\t${json_tcp_ul}\t${bps_tcp_dl}\t${bps_tcp_ul}\t${ping_base_n}\t${ping_load_ap_n}\t${ping_load_srv_n}\t${ping_base_summary}\t${ping_load_ap_summary}\t${ping_load_srv_summary}\t${udp_files}\t${stderr_nonempty}\t${env_used}" >> "$REPORT_TSV"

  else
    # -----------------------
    # STABILITY QC
    # -----------------------
    if [[ ! -s "$run_dir/00_meta.txt" ]]; then
      append_reason reasons "MISSING_OR_EMPTY:00_meta.txt"
      status="FAIL"; run_valid="0"
    fi

    if [[ ! -s "$run_dir/timeseries/chunk_index.tsv" ]]; then
      append_reason reasons "MISSING_OR_EMPTY:timeseries/chunk_index.tsv"
      status="FAIL"; run_valid="0"
    fi

    chunks_dir="$run_dir/timeseries/chunks"
    chunks_total=0
    chunks_ok=0
    chunks_bad=0

    if [[ ! -d "$chunks_dir" ]]; then
      append_reason reasons "MISSING_DIR:timeseries/chunks"
      status="FAIL"; run_valid="0"
    else
      # chunk dirs like chunk_0001
      mapfile -t CHUNKS < <( find "$chunks_dir" -mindepth 1 -maxdepth 1 -type d -name "chunk_*" 2>/dev/null | sort )
      chunks_total="${#CHUNKS[@]}"
      if [[ "$chunks_total" -lt "$STAB_MIN_CHUNKS" ]]; then
        append_reason reasons "CHUNKS_TOO_FEW(min:${STAB_MIN_CHUNKS} got:${chunks_total})"
        status="FAIL"; run_valid="0"
      fi

      # check each chunk has at least one file matching glob (default: any file)
      for cd in "${CHUNKS[@]}"; do
        shopt -s nullglob
        files=( "$cd"/$STAB_CHUNK_REQUIRED_GLOB )
        shopt -u nullglob
        if [[ "${#files[@]}" -gt 0 ]]; then
          chunks_ok=$((chunks_ok+1))
        else
          chunks_bad=$((chunks_bad+1))
        fi
      done

      if [[ "$chunks_bad" -gt 0 ]]; then
        append_reason reasons "CHUNKS_EMPTY_OR_NO_MATCH(bad:${chunks_bad} glob:${STAB_CHUNK_REQUIRED_GLOB})"
        # treat as WARN by default (data exists but partial)
        warn_flag="1"
        [[ "$status" == "OK" ]] && status="WARN"
      fi
    fi

    [[ -n "$reasons" ]] || reasons="OK"
    echo -e "${checked_utc}\t${scenario}\tstability\t${ap}\t${band}\t${point}\t${run_id}\t${status}\t${run_valid}\t${warn_flag}\t${run_dir}\t${reasons}\t${chunks_total}\t${chunks_ok}\t${chunks_bad}" >> "$REPORT_TSV"
  fi

  if [[ "$status" == "OK" ]]; then
    ok=$((ok+1))
  elif [[ "$status" == "WARN" ]]; then
    warn=$((warn+1))
  else
    fail=$((fail+1))
  fi
  
  progress_tick "$((i+1))" "$total_runs" "$MODE" "$ok" "$warn" "$fail" "$run_id"

done

# end progress line
if [[ -t 2 ]]; then
  printf "\n" >&2
fi

# -----------------------------
# Summary + final approval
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
  echo "raw_root=$RAW_ROOT"
  echo "raw_base=$RAW_BASE"
  echo "mode=$MODE"
  echo "filters: scenario=${SCENARIO_FILTER:-*} ap=${AP_FILTER:-*} band=${BAND_FILTER:-*} point=${POINT_FILTER:-*}"
  echo "allow_warn=$ALLOW_WARN strict_tag_match=$STRICT_TAG_MATCH auto_env=$AUTO_ENV progress_every=$PROGRESS_EVERY"
  if [[ "$MODE" == "baseline" ]]; then
    echo "ssid_expected_global=${SSID_EXPECTED_GLOBAL:-}"
    echo "bssid_expected_global=${BSSID_EXPECTED_GLOBAL:-}"
    echo "ping_mins: base=$PING_MIN_SAMPLES_BASE load_ap=$PING_MIN_SAMPLES_LOAD_AP load_srv=$PING_MIN_SAMPLES_LOAD_SRV"
  else
    echo "stability: min_chunks=$STAB_MIN_CHUNKS chunk_glob=$STAB_CHUNK_REQUIRED_GLOB"
  fi
  echo "runs_total=$total ok=$ok warn=$warn fail=$fail"
  echo "FINAL_APPROVED=$final_approved"
  echo ""
  echo "Report: $REPORT_TSV"
  echo ""
  echo "Failing runs:"
  if [[ "$MODE" == "baseline" ]]; then
    awk -F'\t' 'NR>1 && $8=="FAIL"{print " - " $2 "/" $4 "/" $5 "/" $6 "/" $7 " :: " $12}' "$REPORT_TSV" || true
  else
    awk -F'\t' 'NR>1 && $8=="FAIL"{print " - " $2 "/" $4 "/" $7 " :: " $12}' "$REPORT_TSV" || true
  fi
  echo ""
  echo "Warn runs:"
  if [[ "$MODE" == "baseline" ]]; then
    awk -F'\t' 'NR>1 && $8=="WARN"{print " - " $2 "/" $4 "/" $5 "/" $6 "/" $7 " :: " $12}' "$REPORT_TSV" || true
  else
    awk -F'\t' 'NR>1 && $8=="WARN"{print " - " $2 "/" $4 "/" $7 " :: " $12}' "$REPORT_TSV" || true
  fi
} > "$SUMMARY_TXT"

python3 - "$MANIFEST_JSON" <<PY 2>/dev/null || true
import json,datetime
m = {
  "checked_utc": datetime.datetime.utcnow().isoformat()+"Z",
  "proj_root": "${PROJ_ROOT}",
  "raw_root": "${RAW_ROOT}",
  "raw_base": "${RAW_BASE}",
  "mode": "${MODE}",
  "filters": {
    "scenario": "${SCENARIO_FILTER}",
    "ap": "${AP_FILTER}",
    "band": "${BAND_FILTER}",
    "point": "${POINT_FILTER}",
  },
  "allow_warn": int("${ALLOW_WARN}"),
  "strict_tag_match": int("${STRICT_TAG_MATCH}"),
  "auto_env": int("${AUTO_ENV}"),
  "progress_every": int("${PROGRESS_EVERY}"),
  "baseline": {
    "ssid_expected_global": "${SSID_EXPECTED_GLOBAL}",
    "bssid_expected_global": "${BSSID_EXPECTED_GLOBAL}",
    "ping_min_samples": {
      "base": int("${PING_MIN_SAMPLES_BASE}"),
      "load_ap": int("${PING_MIN_SAMPLES_LOAD_AP}"),
      "load_srv": int("${PING_MIN_SAMPLES_LOAD_SRV}")
    }
  },
  "stability": {
    "min_chunks": int("${STAB_MIN_CHUNKS}"),
    "chunk_glob": "${STAB_CHUNK_REQUIRED_GLOB}"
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

echo "== QC DONE =="
echo "Mode           : $MODE"
echo "Raw base       : $RAW_BASE"
echo "Out dir        : $OUT_DIR"
echo "Counts         : total=$total ok=$ok warn=$warn fail=$fail"
echo "ALLOW_WARN     : $ALLOW_WARN (0 => WARN blocks final approval)"
echo "FINAL_APPROVED : $final_approved"
echo "Report         : $REPORT_TSV"
echo "Summary        : $SUMMARY_TXT"
echo "Manifest       : $MANIFEST_JSON"

if [[ "$final_approved" == "1" ]]; then
  exit 0
fi
exit 2
