#!/usr/bin/env bash
set -euo pipefail

# run_checklist.sh — Dual-AP execution checklist / registry
# Stores completed (band, position, preset, profile) combinations in:
#   $PROJ_ROOT/data/meta/run_checklist.csv
#
# Usage:
#   ./scripts/dual_ap/run_checklist.sh --band 2p4G --position overlap --preset C0 --profile R0
#   ./scripts/dual_ap/run_checklist.sh --check
#   ./scripts/dual_ap/run_checklist.sh --help
#
# Notes:
# - --check prints ONLY the compact matrix (no long remaining list)
# - Profiles are colorized: green = recorded, red = missing

die(){ echo "ERROR: $*" >&2; exit 2; }
iso_utc(){ date -u --iso-8601=seconds 2>/dev/null || date -u +"%Y-%m-%dT%H:%M:%SZ"; }

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT_GUESS="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
PROJ_ROOT="${PROJ_ROOT:-$PROJ_ROOT_GUESS}"

DB_DIR="$PROJ_ROOT/data/meta"
DB_FILE="$DB_DIR/run_checklist.csv"

# ---- colors (auto-disable if not a TTY) ----
USE_COLOR=1
if [[ ! -t 1 ]]; then USE_COLOR=0; fi
if [[ "${NO_COLOR:-}" == "1" ]]; then USE_COLOR=0; fi

c_red(){   if [[ "$USE_COLOR" == "1" ]]; then printf "\033[31m%s\033[0m" "$1"; else printf "%s" "$1"; fi; }
c_green(){ if [[ "$USE_COLOR" == "1" ]]; then printf "\033[32m%s\033[0m" "$1"; else printf "%s" "$1"; fi; }

usage(){
  cat <<EOF
Dual-AP run checklist (registry)

USAGE:
  $(basename "$0") --band <2p4g|5g> --position <ap1_near|overlap|ap2_near> --preset <C0|C1|C2> --profile <R0|R1|R2>
  $(basename "$0") --check
  $(basename "$0") --help

EXAMPLE (record a run):
  $(basename "$0") --preset C0 --profile R0 --position overlap --band 2p4G

CHECK:
  $(basename "$0") --check

Database:
  $DB_FILE

Color:
  Set NO_COLOR=1 to disable colors.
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

ensure_db(){
  mkdir -p "$DB_DIR"
  if [[ ! -f "$DB_FILE" ]]; then
    echo "utc_ts,band,position,preset,profile" >"$DB_FILE"
  fi
}

record_run(){
  local band="$1" pos="$2" preset="$3" profile="$4"
  ensure_db

  # idempotent: don't duplicate
  if awk -F',' -v b="$band" -v p="$pos" -v c="$preset" -v r="$profile" '
      NR==1{next}
      $2==b && $3==p && $4==c && $5==r {found=1}
      END{exit(found?0:1)}
    ' "$DB_FILE"; then
    echo "Already recorded: band=$band position=$pos preset=$preset profile=$profile"
    exit 0
  fi

  echo "$(iso_utc),$band,$pos,$preset,$profile" >>"$DB_FILE"
  echo "Recorded: band=$band position=$pos preset=$preset profile=$profile"
}

# Expected matrix scope (edit if you want to narrow)
BANDS=("2p4g" "5g")
POSITIONS=("ap1_near" "overlap" "ap2_near")
PRESETS=("C0" "C1" "C2")
PROFILES=("R0" "R1" "R2")

check_status(){
  ensure_db

  # Build done set: band|position|preset|profile
  local done_tmp
  done_tmp="$(mktemp)"
  awk -F',' 'NR>1 {print $2"|"$3"|"$4"|"$5}' "$DB_FILE" | sort -u >"$done_tmp"

  # Print ONLY compact matrix (like you want)
  # Example row:
  # 2p4g   overlap   C0   R0✓ R1. R2.
  local b pos pre r key token
  for b in "${BANDS[@]}"; do
    for pos in "${POSITIONS[@]}"; do
      for pre in "${PRESETS[@]}"; do
        printf "%-6s %-9s %-3s  " "$b" "$pos" "$pre"
        for r in "${PROFILES[@]}"; do
          key="${b}|${pos}|${pre}|${r}"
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

  rm -f "$done_tmp"
}

# ---------------- CLI ----------------
DO_CHECK=0
BAND_IN="" POS_IN="" PRESET_IN="" PROFILE_IN=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) DO_CHECK=1; shift ;;
    --band) BAND_IN="${2:-}"; shift 2 ;;
    --position|--point) POS_IN="${2:-}"; shift 2 ;;
    --preset) PRESET_IN="${2:-}"; shift 2 ;;
    --profile) PROFILE_IN="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown arg: $1 (use --help)" ;;
  esac
done

if [[ "$DO_CHECK" -eq 1 ]]; then
  check_status
  exit 0
fi

# Record mode requires all 4 params
band="$(normalize_band "$BAND_IN")"
pos="$(normalize_position "$POS_IN")"
preset="$(normalize_preset "$PRESET_IN")"
profile="$(normalize_profile "$PROFILE_IN")"

[[ -n "$band" ]]    || die "--band is required and must be 2p4g|5g (e.g. 2p4G, 5G)"
[[ -n "$pos" ]]     || die "--position is required and must be ap1_near|overlap|ap2_near"
[[ -n "$preset" ]]  || die "--preset is required and must be C0|C1|C2"
[[ -n "$profile" ]] || die "--profile is required and must be R0|R1|R2"

record_run "$band" "$pos" "$preset" "$profile"