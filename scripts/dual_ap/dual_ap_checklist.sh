#!/usr/bin/env bash
set -euo pipefail

# dual_ap_checklist.sh — Dual-AP execution checklist / registry (multi-task)
#
# Stores completed combinations in:
#   $PROJ_ROOT/data/meta/dual_ap_checklist.csv
#
# NEW schema:
#   utc_ts,task,band,loc_kind,loc,preset,profile
#
# task:
#   baseline | roaming | heatmap | stability
#
# loc_kind/loc by task:
#   baseline,stability: loc_kind=position  loc=ap1_near|overlap|ap2_near
#   roaming:           loc_kind=trajectory loc=ap1_to_ap2|ap2_to_ap1
#   heatmap:           loc_kind=point      loc=P1..P5 (default; configurable)
#
# Usage:
#   Record (baseline/stability):
#     ./scripts/dual_ap/dual_ap_checklist.sh --task baseline --band 2p4G --position overlap --preset C0 --profile R0
#
#   Record (roaming):
#     ./scripts/dual_ap/dual_ap_checklist.sh --task roaming --band 5G --trajectory ap1_to_ap2 --preset C1 --profile R2
#
#   Record (heatmap):
#     ./scripts/dual_ap/dual_ap_checklist.sh --task heatmap --band 5G --point P3 --preset C0 --profile R1
#
#   Check (all tasks):
#     ./scripts/dual_ap/dual_ap_checklist.sh --check
#
#   Check (single task):
#     ./scripts/dual_ap/dual_ap_checklist.sh --check --task baseline
#
# Notes:
# - --check prints ONLY compact matrices (one per task)
# - Profiles are colorized: green = recorded, red = missing
# - Backward compatible: if old DB exists (utc_ts,band,position,preset,profile), it is auto-migrated.

die(){ echo "ERROR: $*" >&2; exit 2; }
iso_utc(){ date -u --iso-8601=seconds 2>/dev/null || date -u +"%Y-%m-%dT%H:%M:%SZ"; }

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT_GUESS="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
PROJ_ROOT="${PROJ_ROOT:-$PROJ_ROOT_GUESS}"

DB_DIR="$PROJ_ROOT/data/meta"
DB_FILE="$DB_DIR/dual_ap_checklist.csv"

# ---- colors (auto-disable if not a TTY) ----
USE_COLOR=1
if [[ ! -t 1 ]]; then USE_COLOR=0; fi
if [[ "${NO_COLOR:-}" == "1" ]]; then USE_COLOR=0; fi

c_red(){   if [[ "$USE_COLOR" == "1" ]]; then printf "\033[31m%s\033[0m" "$1"; else printf "%s" "$1"; fi; }
c_green(){ if [[ "$USE_COLOR" == "1" ]]; then printf "\033[32m%s\033[0m" "$1"; else printf "%s" "$1"; fi; }

usage(){
  cat <<EOF
Dual-AP run checklist (registry) — multi-task

USAGE:
  $(basename "$0") --task <baseline|roaming|heatmap|stability> --band <2p4g|5g> --preset <C0|C1|C2> --profile <R0|R1|R2> [--position ... | --trajectory ... | --point ...]
  $(basename "$0") --check [--task <baseline|roaming|heatmap|stability>]
  $(basename "$0") --help

RECORD EXAMPLES:
  # baseline/stability:
  $(basename "$0") --task baseline  --band 2p4G --position overlap   --preset C0 --profile R0
  $(basename "$0") --task stability --band 5G   --position ap1_near  --preset C2 --profile R2

  # roaming:
  $(basename "$0") --task roaming   --band 5G   --trajectory ap1_to_ap2 --preset C1 --profile R1

  # heatmap:
  $(basename "$0") --task heatmap   --band 2p4G --point P3            --preset C0 --profile R0

CHECK:
  $(basename "$0") --check
  $(basename "$0") --check --task baseline

Database:
  $DB_FILE

Color:
  Set NO_COLOR=1 to disable colors.

Config knobs (optional):
  HEATMAP_POINTS_CSV="P1,P2,P3,P4,P5"
  ROAM_TRAJ_CSV="ap1_to_ap2,ap2_to_ap1"
EOF
}

normalize_band(){
  local b="${1,,}"; b="${b// /}"
  case "$b" in
    2p4|2p4g|2.4|2.4g|24g|2g4|2_4g) echo "2p4g" ;;
    5|5g|5ghz) echo "5g" ;;
    6|6g|6ghz) echo "6g" ;;
    *) echo "" ;;
  esac
}
normalize_preset(){
  local p="${1^^}"; p="${p// /}"
  case "$p" in C0|C1|C2) echo "$p" ;; *) echo "" ;; esac
}
normalize_profile(){
  local r="${1^^}"; r="${r// /}"
  case "$r" in R0|R1|R2) echo "$r" ;; *) echo "" ;; esac
}
normalize_position(){
  local x="${1,,}"; x="${x// /}"
  case "$x" in
    ap1_near|ap1near|ap1-near) echo "ap1_near" ;;
    overlap|ovl|mid)           echo "overlap" ;;
    ap2_near|ap2near|ap2-near) echo "ap2_near" ;;
    *) echo "" ;;
  esac
}
normalize_task(){
  local t="${1,,}"; t="${t// /}"
  case "$t" in
    baseline|base)  echo "baseline" ;;
    roaming|roam)   echo "roaming" ;;
    heatmap|hm)     echo "heatmap" ;;
    stability|stab) echo "stability" ;;
    *) echo "" ;;
  esac
}
normalize_trajectory(){
  local x="${1,,}"; x="${x// /}"
  case "$x" in
    ap1_to_ap2|ap1toap2|ap1-ap2|a1toa2|1to2) echo "ap1_to_ap2" ;;
    ap2_to_ap1|ap2toap1|ap2-ap1|a2toa1|2to1) echo "ap2_to_ap1" ;;
    *) echo "" ;;
  esac
}
normalize_point(){
  # accept P1..P999 (case-insensitive) and strip spaces
  local x="${1^^}"; x="${x// /}"
  [[ "$x" =~ ^P[0-9]+$ ]] && echo "$x" || echo ""
}

ensure_db_dir(){
  mkdir -p "$DB_DIR"
}

db_header(){
  [[ -f "$DB_FILE" ]] || return 0
  head -n1 "$DB_FILE" 2>/dev/null || true
}

migrate_db_if_needed(){
  ensure_db_dir
  [[ -f "$DB_FILE" ]] || return 0

  local h
  h="$(db_header)"

  # Old schema: utc_ts,band,position,preset,profile
  if [[ "$h" == "utc_ts,band,position,preset,profile" ]]; then
    local tmp
    tmp="$(mktemp)"
    echo "utc_ts,task,band,loc_kind,loc,preset,profile" >"$tmp"
    awk -F',' 'NR==1{next} {print $1",baseline,"$2",position,"$3","$4","$5}' "$DB_FILE" >>"$tmp"
    mv -f "$tmp" "$DB_FILE"
    echo "Migrated DB to new schema: $DB_FILE" >&2
    return 0
  fi

  # New schema ok
  if [[ "$h" == "utc_ts,task,band,loc_kind,loc,preset,profile" ]]; then
    return 0
  fi

  die "Unknown DB schema header: '$h' (expected old or new schema). Please inspect: $DB_FILE"
}

ensure_db(){
  ensure_db_dir
  if [[ ! -f "$DB_FILE" ]]; then
    echo "utc_ts,task,band,loc_kind,loc,preset,profile" >"$DB_FILE"
  else
    migrate_db_if_needed
  fi
}

record_run(){
  local task="$1" band="$2" loc_kind="$3" loc="$4" preset="$5" profile="$6"
  ensure_db

  # idempotent: don't duplicate
  if awk -F',' -v t="$task" -v b="$band" -v k="$loc_kind" -v l="$loc" -v c="$preset" -v r="$profile" '
      NR==1{next}
      $2==t && $3==b && $4==k && $5==l && $6==c && $7==r {found=1}
      END{exit(found?0:1)}
    ' "$DB_FILE"; then
    echo "Already recorded: task=$task band=$band $loc_kind=$loc preset=$preset profile=$profile"
    exit 0
  fi

  echo "$(iso_utc),$task,$band,$loc_kind,$loc,$preset,$profile" >>"$DB_FILE"
  echo "Recorded: task=$task band=$band $loc_kind=$loc preset=$preset profile=$profile"
}

csv_to_array(){
  # "a,b,c" -> prints each token on new line (trim spaces)
  local s="${1:-}"
  echo "$s" | tr ',' '\n' | awk '{gsub(/^[ \t]+|[ \t]+$/,""); if(length($0)>0) print $0}'
}

# Expected scopes (edit if you want to narrow)
BANDS=("2p4g" "5g")
POSITIONS=("ap1_near" "overlap" "ap2_near")
PRESETS=("C0" "C1" "C2")
PROFILES=("R0" "R1" "R2")

# heatmap points (default 5 points)
HEATMAP_POINTS_DEFAULT="P1,P2,P3,P4,P5"
mapfile -t HEATMAP_POINTS < <(csv_to_array "${HEATMAP_POINTS_CSV:-$HEATMAP_POINTS_DEFAULT}")
[[ "${#HEATMAP_POINTS[@]}" -gt 0 ]] || die "No heatmap points defined. Set HEATMAP_POINTS_CSV or use defaults."

# roaming trajectories
ROAM_TRAJ_DEFAULT="ap1_to_ap2,ap2_to_ap1"
mapfile -t ROAM_TRAJ < <(csv_to_array "${ROAM_TRAJ_CSV:-$ROAM_TRAJ_DEFAULT}")
[[ "${#ROAM_TRAJ[@]}" -gt 0 ]] || die "No roaming trajectories defined. Set ROAM_TRAJ_CSV or use defaults."

build_done_set(){
  local out="$1"
  ensure_db
  awk -F',' 'NR>1 {print $2"|"$3"|"$4"|"$5"|"$6"|"$7}' "$DB_FILE" | sort -u >"$out"
}

print_matrix_baseline_like(){
  # args: task done_tmp
  local task="$1" done_tmp="$2"
  local b pos pre r key token
  for b in "${BANDS[@]}"; do
    for pos in "${POSITIONS[@]}"; do
      for pre in "${PRESETS[@]}"; do
        printf "%-9s %-6s %-9s %-3s  " "$task" "$b" "$pos" "$pre"
        for r in "${PROFILES[@]}"; do
          key="${task}|${b}|position|${pos}|${pre}|${r}"
          if grep -Fxq "$key" "$done_tmp"; then
            token="${r}✓"
            printf "%s " "$(c_green "$token")"
          else
            token="${r}."
            printf "%s " "$(c_red "$token")"
          fi
        done
        echo
      done
    done
  done
}

print_matrix_roaming(){
  local task="roaming" done_tmp="$1"
  local b traj pre r key token tnorm
  for b in "${BANDS[@]}"; do
    for traj in "${ROAM_TRAJ[@]}"; do
      tnorm="$(normalize_trajectory "$traj")"
      [[ -n "$tnorm" ]] || die "Invalid trajectory in ROAM_TRAJ_CSV: '$traj'"
      for pre in "${PRESETS[@]}"; do
        printf "%-9s %-6s %-12s %-3s  " "$task" "$b" "$tnorm" "$pre"
        for r in "${PROFILES[@]}"; do
          key="${task}|${b}|trajectory|${tnorm}|${pre}|${r}"
          if grep -Fxq "$key" "$done_tmp"; then
            token="${r}✓"
            printf "%s " "$(c_green "$token")"
          else
            token="${r}."
            printf "%s " "$(c_red "$token")"
          fi
        done
        echo
      done
    done
  done
}

print_matrix_heatmap(){
  local task="heatmap" done_tmp="$1"
  local b pt pre r key token pnorm
  for b in "${BANDS[@]}"; do
    for pt in "${HEATMAP_POINTS[@]}"; do
      pnorm="$(normalize_point "$pt")"
      [[ -n "$pnorm" ]] || die "Invalid point in HEATMAP_POINTS_CSV: '$pt' (expected P<number>, e.g. P1)"
      for pre in "${PRESETS[@]}"; do
        printf "%-9s %-6s %-6s %-3s  " "$task" "$b" "$pnorm" "$pre"
        for r in "${PROFILES[@]}"; do
          key="${task}|${b}|point|${pnorm}|${pre}|${r}"
          if grep -Fxq "$key" "$done_tmp"; then
            token="${r}✓"
            printf "%s " "$(c_green "$token")"
          else
            token="${r}."
            printf "%s " "$(c_red "$token")"
          fi
        done
        echo
      done
    done
  done
}

check_status(){
  local only_task="${1:-}" # optional
  ensure_db

  local done_tmp
  done_tmp="$(mktemp)"
  build_done_set "$done_tmp"

  if [[ -z "$only_task" || "$only_task" == "baseline" ]]; then
    echo "=== baseline ==="
    print_matrix_baseline_like "baseline" "$done_tmp"
    echo
  fi

  if [[ -z "$only_task" || "$only_task" == "stability" ]]; then
    echo "=== stability ==="
    print_matrix_baseline_like "stability" "$done_tmp"
    echo
  fi

  if [[ -z "$only_task" || "$only_task" == "roaming" ]]; then
    echo "=== roaming ==="
    print_matrix_roaming "$done_tmp"
    echo
  fi

  if [[ -z "$only_task" || "$only_task" == "heatmap" ]]; then
    echo "=== heatmap ==="
    print_matrix_heatmap "$done_tmp"
    echo
  fi

  rm -f "$done_tmp"
}

# ---------------- CLI ----------------
DO_CHECK=0
TASK_IN=""
BAND_IN="" PRESET_IN="" PROFILE_IN=""
POS_IN="" TRAJ_IN="" POINT_IN=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) DO_CHECK=1; shift ;;
    --task|--script) TASK_IN="${2:-}"; shift 2 ;;
    --band) BAND_IN="${2:-}"; shift 2 ;;
    --preset) PRESET_IN="${2:-}"; shift 2 ;;
    --profile) PROFILE_IN="${2:-}"; shift 2 ;;
    --position) POS_IN="${2:-}"; shift 2 ;;
    --trajectory) TRAJ_IN="${2:-}"; shift 2 ;;
    --point) POINT_IN="${2:-}"; shift 2 ;;
    # backward-compat alias: --position|--point in old script used the same var
    --position|--point) POS_IN="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown arg: $1 (use --help)" ;;
  esac
done

task="$(normalize_task "$TASK_IN")"

if [[ "$DO_CHECK" -eq 1 ]]; then
  # allow --check without --task
  if [[ -n "$TASK_IN" ]]; then
    [[ -n "$task" ]] || die "--task must be baseline|roaming|heatmap|stability"
    check_status "$task"
  else
    check_status ""
  fi
  exit 0
fi

# Record mode requires task + band + preset + profile + correct location for task
[[ -n "$task" ]] || die "--task is required and must be baseline|roaming|heatmap|stability"

band="$(normalize_band "$BAND_IN")"
preset="$(normalize_preset "$PRESET_IN")"
profile="$(normalize_profile "$PROFILE_IN")"

[[ -n "$band" ]]    || die "--band is required and must be 2p4g|5g (e.g. 2p4G, 5G)"
[[ -n "$preset" ]]  || die "--preset is required and must be C0|C1|C2"
[[ -n "$profile" ]] || die "--profile is required and must be R0|R1|R2"

loc_kind="" loc=""

case "$task" in
  baseline|stability)
    # accept --position only
    [[ -n "$POS_IN" ]] || die "--position is required for task=$task (ap1_near|overlap|ap2_near)"
    loc_kind="position"
    loc="$(normalize_position "$POS_IN")"
    [[ -n "$loc" ]] || die "--position must be ap1_near|overlap|ap2_near (got: '$POS_IN')"
    ;;
  roaming)
    [[ -n "$TRAJ_IN" ]] || die "--trajectory is required for task=roaming (ap1_to_ap2|ap2_to_ap1)"
    loc_kind="trajectory"
    loc="$(normalize_trajectory "$TRAJ_IN")"
    [[ -n "$loc" ]] || die "--trajectory must be ap1_to_ap2|ap2_to_ap1 (got: '$TRAJ_IN')"
    ;;
  heatmap)
    [[ -n "$POINT_IN" ]] || die "--point is required for task=heatmap (e.g. P1..P5)"
    loc_kind="point"
    loc="$(normalize_point "$POINT_IN")"
    [[ -n "$loc" ]] || die "--point must match P<number> (e.g. P1, P5) (got: '$POINT_IN')"
    ;;
  *) die "Internal: unknown task '$task'" ;;
esac

record_run "$task" "$band" "$loc_kind" "$loc" "$preset" "$profile"