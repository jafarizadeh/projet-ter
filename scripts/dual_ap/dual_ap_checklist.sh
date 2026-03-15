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
need_arg(){ local flag="$1"; [[ $# -ge 2 && -n "${2:-}" ]] || die "Missing value for $flag"; }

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

# ---- modern receipt style ----
hr(){ printf "────────────────────────────────────────────\n"; }

print_record_receipt(){
  local ts="$1" task="$2" band="$3" loc_kind="$4" loc="$5" preset="$6" profile="$7" test="$8"
  hr
  printf "✔  Checklist recorded \n"
  hr
  printf "UTC      : %s\n" "$ts"
  printf "Task     : %s\n" "$task"
  printf "Band     : %s\n" "$band"
  printf "Location : %s=%s\n" "$loc_kind" "$loc"
  printf "Preset   : %s\n" "$preset"
  printf "Profile  : %s\n" "$profile"
  if [[ -n "$test" ]]; then
    printf "Test     : %s\n" "$test"
  fi
  printf "DB       : %s\n" "$DB_FILE"
  hr
}

print_already_receipt(){
  local task="$1" band="$2" loc_kind="$3" loc="$4" preset="$5" profile="$6" test="$7"
  hr
  printf "ℹ️  Checklist already recorded\n"
  hr
  printf "Task     : %s\n" "$task"
  printf "Band     : %s\n" "$band"
  printf "Location : %s=%s\n" "$loc_kind" "$loc"
  printf "Preset   : %s\n" "$preset"
  printf "Profile  : %s\n" "$profile"
  if [[ -n "$test" ]]; then
    printf "Test     : %s\n" "$test"
  fi
  printf "DB       : %s\n" "$DB_FILE"
  hr
}

usage(){
  cat <<EOF
Dual-AP run checklist (registry) — multi-task

USAGE:
  $(basename "$0") --task <baseline|roaming|heatmap|stability> --band <2p4g|5g> --preset <C0|C1|C2> --profile <R0|R1|R2> [--position ... | --trajectory ... | --point ...] [--test test1|test2]
  $(basename "$0") --check [--task <baseline|roaming|heatmap|stability>]
  $(basename "$0") --help

RECORD EXAMPLES:
  # baseline:
  $(basename "$0") --task baseline  --band 2p4G --position overlap   --preset C0 --profile R0

  # stability (split tests):
  $(basename "$0") --task stability --band 2p4G --position ap1_near  --preset C0 --profile R0 --test test1
  $(basename "$0") --task stability --band 2p4G --position ap1_near  --preset C0 --profile R0 --test test2

  # roaming:
  $(basename "$0") --task roaming   --band 5G   --trajectory ap1_to_ap2 --preset C1 --profile R1

  # heatmap:
  $(basename "$0") --task heatmap   --band 2p4G --point P3            --preset C0 --profile R0

CHECK:
  $(basename "$0") --check
  $(basename "$0") --check --task stability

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
    *) echo "" ;;
  esac
}
normalize_preset(){ local p="${1^^}"; p="${p// /}"; case "$p" in C0|C1|C2) echo "$p" ;; *) echo "" ;; esac; }
normalize_profile(){ local r="${1^^}"; r="${r// /}"; case "$r" in R0|R1|R2) echo "$r" ;; *) echo "" ;; esac; }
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
normalize_point(){ local x="${1^^}"; x="${x// /}"; [[ "$x" =~ ^P[0-9]+$ ]] && echo "$x" || echo ""; }
normalize_test(){
  local x="${1,,}"; x="${x// /}"
  case "$x" in
    test1|t1|1) echo "test1" ;;
    test2|t2|2) echo "test2" ;;
    "" ) echo "" ;;
    *) echo "" ;;
  esac
}

ensure_db_dir(){ mkdir -p "$DB_DIR"; }
db_header(){ [[ -f "$DB_FILE" ]] || return 0; head -n1 "$DB_FILE" 2>/dev/null || true; }

migrate_db_if_needed(){
  ensure_db_dir
  [[ -f "$DB_FILE" ]] || return 0

  local h tmp
  h="$(db_header)"

  # Old schema: utc_ts,band,position,preset,profile
  if [[ "$h" == "utc_ts,band,position,preset,profile" ]]; then
    tmp="$(mktemp)"
    echo "utc_ts,task,band,loc_kind,loc,preset,profile,test" >"$tmp"
    awk -F',' 'NR==1{next} {print $1",baseline,"$2",position,"$3","$4","$5","}' "$DB_FILE" >>"$tmp"
    mv -f "$tmp" "$DB_FILE"
    echo "Migrated DB (old->v2): $DB_FILE" >&2
    return 0
  fi

  # v1 schema: utc_ts,task,band,loc_kind,loc,preset,profile
  if [[ "$h" == "utc_ts,task,band,loc_kind,loc,preset,profile" ]]; then
    tmp="$(mktemp)"
    echo "utc_ts,task,band,loc_kind,loc,preset,profile,test" >"$tmp"
    awk -F',' 'NR==1{next} {print $0","}' "$DB_FILE" >>"$tmp"
    mv -f "$tmp" "$DB_FILE"
    echo "Migrated DB (v1->v2): $DB_FILE" >&2
    return 0
  fi

  # v2 schema ok
  if [[ "$h" == "utc_ts,task,band,loc_kind,loc,preset,profile,test" ]]; then
    return 0
  fi

  die "Unknown DB schema header: '$h' (expected old/v1/v2). Please inspect: $DB_FILE"
}

ensure_db(){
  ensure_db_dir
  if [[ ! -f "$DB_FILE" ]]; then
    echo "utc_ts,task,band,loc_kind,loc,preset,profile,test" >"$DB_FILE"
  else
    migrate_db_if_needed
  fi
}

record_run(){
  local task="$1" band="$2" loc_kind="$3" loc="$4" preset="$5" profile="$6" test="$7"
  ensure_db

  # idempotent: don't duplicate
  if awk -F',' -v t="$task" -v b="$band" -v k="$loc_kind" -v l="$loc" -v c="$preset" -v r="$profile" -v s="$test" '
      NR==1{next}
      $2==t && $3==b && $4==k && $5==l && $6==c && $7==r && $8==s {found=1}
      END{exit(found?0:1)}
    ' "$DB_FILE"; then
    print_already_receipt "$task" "$band" "$loc_kind" "$loc" "$preset" "$profile" "$test"
    return 0
  fi

  local ts
  ts="$(iso_utc)"
  echo "$ts,$task,$band,$loc_kind,$loc,$preset,$profile,$test" >>"$DB_FILE"
  print_record_receipt "$ts" "$task" "$band" "$loc_kind" "$loc" "$preset" "$profile" "$test"
}

csv_to_array(){ local s="${1:-}"; echo "$s" | tr ',' '\n' | awk '{gsub(/^[ \t]+|[ \t]+$/,""); if(length($0)>0) print $0}'; }

# ---------------- Expected scopes ----------------
BANDS=("2p4g" "5g")
POSITIONS=("ap1_near" "overlap" "ap2_near")
PRESETS=("C0" "C1" "C2")
PROFILES=("R0" "R1" "R2")

# ---- stability limited scope ----
STAB_BANDS=("2p4g" "5g")
STAB_POSITIONS=("ap1_near" "overlap")
STAB_PRESETS=("C0" "C1")
STAB_TESTS=("test1" "test2")

# heatmap points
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
  # key: task|band|loc_kind|loc|preset|profile|test
  awk -F',' 'NR>1 {print $2"|"$3"|"$4"|"$5"|"$6"|"$7"|"$8}' "$DB_FILE" | sort -u >"$out"
}

print_matrix_baseline_like(){
  local task="$1" done_tmp="$2"
  local b pos pre r key token
  for b in "${BANDS[@]}"; do
    for pos in "${POSITIONS[@]}"; do
      for pre in "${PRESETS[@]}"; do
        printf "%-9s %-6s %-9s %-3s  " "$task" "$b" "$pos" "$pre"
        for r in "${PROFILES[@]}"; do
          key="${task}|${b}|position|${pos}|${pre}|${r}|"
          if grep -Fxq "$key" "$done_tmp"; then
            token="${r}✓"; printf "%s " "$(c_green "$token")"
          else
            token="${r}."; printf "%s " "$(c_red "$token")"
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
          key="${task}|${b}|trajectory|${tnorm}|${pre}|${r}|"
          if grep -Fxq "$key" "$done_tmp"; then
            token="${r}✓"; printf "%s " "$(c_green "$token")"
          else
            token="${r}."; printf "%s " "$(c_red "$token")"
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
          key="${task}|${b}|point|${pnorm}|${pre}|${r}|"
          if grep -Fxq "$key" "$done_tmp"; then
            token="${r}✓"; printf "%s " "$(c_green "$token")"
          else
            token="${r}."; printf "%s " "$(c_red "$token")"
          fi
        done
        echo
      done
    done
  done
}

print_matrix_stability_8lines(){
  local done_tmp="$1"
  local b pos pre r key token label test

  for b in "${STAB_BANDS[@]}"; do
    for pos in "${STAB_POSITIONS[@]}"; do
      for test in "${STAB_TESTS[@]}"; do
        label="$test"
        printf "%-9s [%-5s] %-6s %-9s  " "stability" "$label" "$b" "$pos"

        # show presets side-by-side on the same line (keeps 8 lines total)
        for pre in "${STAB_PRESETS[@]}"; do
          printf "%s " "$pre"
          for r in "${PROFILES[@]}"; do
            key="stability|${b}|position|${pos}|${pre}|${r}|${test}"
            if grep -Fxq "$key" "$done_tmp"; then
              token="${r}✓"; printf "%s " "$(c_green "$token")"
            else
              token="${r}."; printf "%s " "$(c_red "$token")"
            fi
          done
          printf "  "   # spacing between C0 and C1 blocks
        done

        echo
      done
    done
  done
}

check_status(){
  local only_task="${1:-}"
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
    print_matrix_stability_8lines "$done_tmp"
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
TEST_IN=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) DO_CHECK=1; shift ;;
    --task|--script) need_arg "$1" "$@"; TASK_IN="$2"; shift 2 ;;
    --band)         need_arg "$1" "$@"; BAND_IN="$2"; shift 2 ;;
    --preset)       need_arg "$1" "$@"; PRESET_IN="$2"; shift 2 ;;
    --profile)      need_arg "$1" "$@"; PROFILE_IN="$2"; shift 2 ;;
    --position)     need_arg "$1" "$@"; POS_IN="$2"; shift 2 ;;
    --trajectory)   need_arg "$1" "$@"; TRAJ_IN="$2"; shift 2 ;;
    --point)        need_arg "$1" "$@"; POINT_IN="$2"; shift 2 ;;
    --test)         need_arg "$1" "$@"; TEST_IN="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown arg: $1 (use --help)" ;;
  esac
done

task="$(normalize_task "$TASK_IN")"

if [[ "$DO_CHECK" -eq 1 ]]; then
  if [[ -n "$TASK_IN" ]]; then
    [[ -n "$task" ]] || die "--task must be baseline|roaming|heatmap|stability"
    check_status "$task"
  else
    check_status ""
  fi
  exit 0
fi

[[ -n "$task" ]] || die "--task is required and must be baseline|roaming|heatmap|stability"

band="$(normalize_band "$BAND_IN")"
preset="$(normalize_preset "$PRESET_IN")"
profile="$(normalize_profile "$PROFILE_IN")"

[[ -n "$band" ]]    || die "--band is required and must normalize to 2p4g|5g (examples: 2p4G, 2.4G, 24G, 5G)"
[[ -n "$preset" ]]  || die "--preset is required and must be C0|C1|C2"
[[ -n "$profile" ]] || die "--profile is required and must be R0|R1|R2"

loc_kind="" loc=""
test=""

case "$task" in
  baseline)
    [[ -n "$POS_IN" ]] || die "--position is required for task=baseline (ap1_near|overlap|ap2_near)"
    loc_kind="position"
    loc="$(normalize_position "$POS_IN")"
    [[ -n "$loc" ]] || die "--position must be ap1_near|overlap|ap2_near (got: '$POS_IN')"
    ;;
  stability)
    [[ -n "$POS_IN" ]] || die "--position is required for task=stability (ap1_near|overlap|ap2_near)"
    loc_kind="position"
    loc="$(normalize_position "$POS_IN")"
    [[ -n "$loc" ]] || die "--position must be ap1_near|overlap|ap2_near (got: '$POS_IN')"

    test="$(normalize_test "$TEST_IN")"
    if [[ -z "$test" ]]; then
      # default: if omitted, assume test1 (safer than empty)
      test="test1"
    fi
    [[ "$test" == "test1" || "$test" == "test2" ]] || die "--test must be test1|test2 (got: '$TEST_IN')"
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

record_run "$task" "$band" "$loc_kind" "$loc" "$preset" "$profile" "$test"