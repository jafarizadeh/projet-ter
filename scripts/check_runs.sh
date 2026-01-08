#!/usr/bin/env bash
set -euo pipefail

# =========================
# check_runs.sh (read-only QC)
# =========================
# Purpose:
#   Read-only QC for existing run outputs (no file creation).
#   Uses shared QC logic in: lib/qc_common.sh
#
# Inputs:
#   <proj>/data/raw/<scenario>/<ap>/<distance>/<band>/<RUN_ID>/
#
# Examples:
#   ./check_runs.sh --distance near --band 2p4g --ssid "U7Pro-2.4GHZ"
#   ./check_runs.sh --distance mid  --band 5g   --ssid "U7Pro-5GHZ"
#   ./check_runs.sh --scenario single-ap --ap u7-pro --distance far --band 6g --ssid "U7Pro-6GHZ"
#   ./check_runs.sh --root ~/projet-ter/data/raw/single-ap/u7-pro/near/2p4g --ssid "U7Pro-2.4GHZ"
#   ./check_runs.sh --quiet --distance near --band 2p4g --ssid "U7Pro-2.4GHZ"
#
# Exit codes:
#   0 PASS, 1 FAIL (QC issues), 2 usage/missing tools/lib, 3 no runs found/root missing
# =========================

SCENARIO="single-ap"
AP_NAME="u7-pro"
DIST="near"
BAND="2p4g"
SSID=""
BSSID=""
ROOT=""          # optional direct root override
ERR_MODE="WARN"  # WARN or FAIL (passed to qc_run_dir)
QUIET=0

usage(){
  cat <<EOF
Usage:
  $0 [options]

Options:
  --scenario <name>          (default: $SCENARIO)
  --ap <name>                (default: $AP_NAME)
  --distance <near|mid|far>  (default: $DIST)
  --band <2p4g|5g|6g>        (default: $BAND)

  --ssid <ssid>              (REQUIRED)
  --bssid <xx:xx:..>         (optional)

  --root <path>              (optional override runs root)
  --err-mode <WARN|FAIL>     (default: $ERR_MODE)
  --quiet                    (less output)
  -h, --help                 show help

EOF
}

# ---------- parse args ----------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --scenario) SCENARIO="$2"; shift 2;;
    --ap) AP_NAME="$2"; shift 2;;
    --distance) DIST="$2"; shift 2;;
    --band) BAND="$2"; shift 2;;

    --ssid) SSID="$2"; shift 2;;
    --bssid) BSSID="$2"; shift 2;;

    --root) ROOT="$2"; shift 2;;
    --err-mode) ERR_MODE="$2"; shift 2;;
    --quiet) QUIET=1; shift 1;;

    -h|--help) usage; exit 0;;
    *) echo "ERROR: Unknown arg: $1" >&2; usage; exit 2;;
  esac
done

# ---------- locate project + qc lib ----------
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"

QC_LIB="$SCRIPT_DIR/lib/qc_common.sh"
if [[ ! -f "$QC_LIB" ]]; then
  echo "ERROR: missing QC library: $QC_LIB" >&2
  echo "       Expected: scripts/<ap>/lib/qc_common.sh" >&2
  exit 2
fi
# shellcheck source=/dev/null
source "$QC_LIB"

# ---------- resolve root ----------
if [[ -z "$ROOT" ]]; then
  ROOT="$PROJ_ROOT/data/raw/$SCENARIO/$AP_NAME/$DIST/$BAND"
else
  ROOT="$(cd -- "$ROOT" 2>/dev/null && pwd)" || { echo "ERROR: invalid --root path" >&2; exit 2; }
fi

if [[ -z "${SSID}" ]]; then
  echo "ERROR: --ssid is required for deterministic QC" >&2
  usage
  exit 2
fi

if [[ "$ERR_MODE" != "WARN" && "$ERR_MODE" != "FAIL" ]]; then
  echo "ERROR: --err-mode must be WARN or FAIL" >&2
  exit 2
fi

echo "== QC CHECK (read-only) =="
echo "Runs root: $ROOT"
echo "Config   : scenario=$SCENARIO ap=$AP_NAME distance=$DIST band=$BAND"
echo "SSID chk : $SSID"
[[ -n "$BSSID" ]] && echo "BSSID chk: $BSSID"
echo "Err mode : $ERR_MODE"
echo

if [[ ! -d "$ROOT" ]]; then
  echo "ERROR: root not found: $ROOT" >&2
  exit 3
fi

# Only consider directories that look like run folders (keeps QC deterministic)
RUN_RE='.*_(r[0-9]+|redo_r[0-9]+)_[0-9]{8}T[0-9]{6}Z$'

mapfile -t runs < <(
  find "$ROOT" -maxdepth 1 -mindepth 1 -type d -printf "%f\n" \
  | grep -E "$RUN_RE" \
  | sort
)

if [[ ${#runs[@]} -eq 0 ]]; then
  echo "ERROR: no run folders found under: $ROOT" >&2
  exit 3
fi

total=0
ok=0
warn=0
fail=0

# width for [i/N]
w=${#runs[@]}
w=${#w}

for r in "${runs[@]}"; do
  total=$((total+1))
  run_dir="$ROOT/$r"

  # IMPORTANT: never let qc_run_dir failure stop the loop (set -e safe)
  qc_out="$(qc_run_dir "$run_dir" "$SSID" "$BSSID" "$ERR_MODE" 2>&1 || true)"
  st="$(awk -F= '/^QC_STATUS=/{print $2; exit}' <<<"$qc_out")"
  [[ -z "$st" ]] && st="WARN"

  if [[ $QUIET -eq 0 ]]; then
    printf "[%*d/%d] %-45s -> %s\n" "$w" "$total" "${#runs[@]}" "$r" "$st"
  fi

  case "$st" in
    OK)   ok=$((ok+1));;
    WARN) warn=$((warn+1));;
    FAIL) fail=$((fail+1));;
    *)    warn=$((warn+1));;
  esac
done

echo
echo "== SUMMARY =="
echo "Total runs: $total"
echo "OK runs   : $ok"
echo "Warnings  : $warn"
echo "Failed    : $fail"
echo

if [[ $fail -eq 0 ]]; then
  echo "QC RESULT: PASS"
  exit 0
else
  echo "QC RESULT: FAIL"
  exit 1
fi
