#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# campaign_runner.sh  (thesis-grade campaign orchestrator)
# ============================================================
# Key thesis-grade upgrades vs. naive orchestration:
#   1) Reproducible shuffle with a recorded seed.
#   2) Post-check: count VALID runs (not just collector exit code).
#   3) Redo policy: keep invoking collector until N valid runs exist
#      (without overwriting previous runs, since collector uses unique RUN_IDs).
#   4) Rich logging: OK / INCOMPLETE / FAIL with valid_count and notes.
#
# Assumptions:
# - collector_single_ap.sh writes:
#     data/raw/<scenario>/<ap>/<band>/<point>/<run_id>/13_validity_flags.txt
#   and ideally contains "run_valid=0|1".
# - If run_valid is not present, we degrade gracefully by interpreting:
#     status OK if qc file exists and has no "EMPTY_OR_MISSING"/"MISMATCH"/"fatal".
# ============================================================

# ---------------- defaults ----------------
SCENARIO="single-ap"

BANDS_CSV="2p4g,5g,6g"
POINTS_CSV="near,mid,far"

AP_FILE=""                      # TSV: ap_name  ap_ip  iface  band  ssid  [bssid]
SERVER_IP=""
IPERF_PORT="5201"

# pass-through to collector
TARGET_VALID_RUNS=10            # thesis meaning of "runs": N VALID runs required
DUR_TCP=60
PARALLEL=4
PING_BASELINE_COUNT=100
PING_LOAD_SECONDS=60
PING_LOAD_INTERVAL="0.05"
PING_LOAD_TO_SERVER="1"
LOAD_MODE="tcp"
LOAD_UDP_RATE="0"
ENABLE_UDP_SWEEP="0"
UDP_RATES_CSV="50M,100M,200M,300M,400M"
UDP_SWEEP_SECONDS=30
SLEEP_BETWEEN_RUNS=15
ERR_MODE="WARN"

# orchestration behavior
SHUFFLE="1"
SHUFFLE_SEED=""                 # if empty, derived from time; always recorded
CONTINUE_ON_ERROR="1"
SLEEP_BETWEEN_SCENARIOS=20
DRY_RUN="0"

# redo behavior
MAX_ATTEMPTS_PER_SCENARIO=8      # safety cap: each attempt invokes collector once
ATTEMPT_BATCH_RUNS=10            # runs requested per collector invocation (batch)
# -----------------------------------------

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
COLLECTOR="$PROJ_ROOT/scripts/collector_single_ap.sh"

usage(){
  cat <<EOF
Usage:
  $0 --ap-file <aps.tsv> --server-ip <IP> [options]

Required:
  --ap-file <path>
  --server-ip <IP>

Campaign selection:
  --scenario <name>
  --bands "<csv>"               default: $BANDS_CSV
  --points "<csv>"              default: $POINTS_CSV
  --iperf-port <port>           default: $IPERF_PORT

Thesis-grade target:
  --target-valid-runs <N>       default: $TARGET_VALID_RUNS

Pass-through (collector params per attempt):
  --attempt-batch-runs <N>      default: $ATTEMPT_BATCH_RUNS
  --dur-tcp <sec> --parallel <P>
  --ping-base-count <N>
  --ping-load-seconds <sec> --ping-load-interval <sec> --ping-load-to-server <0|1>
  --load-mode <tcp|udp> --load-udp-rate <rate>
  --enable-udp-sweep <0|1> --udp-rates "<csv>" --udp-sweep-seconds <sec>
  --sleep-between-runs <sec>
  --err-mode <WARN|FAIL>

Orchestration:
  --shuffle <0|1>
  --shuffle-seed <int>          (recorded; ensures reproducible order)
  --continue-on-error <0|1>
  --sleep-between-scenarios <sec>
  --max-attempts <N>            default: $MAX_ATTEMPTS_PER_SCENARIO
  --dry-run <0|1>

Example:
  ./campaign_runner.sh --ap-file configs/aps.tsv --server-ip 192.168.1.46 \\
    --bands "2p4g,5g,6g" --points "near,mid,far" \\
    --target-valid-runs 10 --attempt-batch-runs 10 \\
    --shuffle 1 --shuffle-seed 12345 --continue-on-error 1

EOF
}

need_cmd(){ command -v "$1" >/dev/null 2>&1 || { echo "Missing: $1" >&2; exit 1; }; }
need_cmd awk; need_cmd sed; need_cmd date; need_cmd mkdir; need_cmd printf; need_cmd grep; need_cmd cut; need_cmd wc; need_cmd sort

have_shuf="0"; command -v shuf >/dev/null 2>&1 && have_shuf="1"
ts_utc(){ date -u +"%Y%m%dT%H%M%SZ"; }
die(){ echo "ERROR: $*" >&2; exit 2; }
csv_to_lines(){ tr ',' '\n' <<<"$1" | sed '/^\s*$/d' | sed 's/^\s\+//; s/\s\+$//'; }

# ---------------- parse args ----------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --scenario) SCENARIO="$2"; shift 2;;
    --bands) BANDS_CSV="$2"; shift 2;;
    --points) POINTS_CSV="$2"; shift 2;;

    --ap-file) AP_FILE="$2"; shift 2;;
    --server-ip) SERVER_IP="$2"; shift 2;;
    --iperf-port) IPERF_PORT="$2"; shift 2;;

    --target-valid-runs) TARGET_VALID_RUNS="$2"; shift 2;;
    --attempt-batch-runs) ATTEMPT_BATCH_RUNS="$2"; shift 2;;

    --dur-tcp) DUR_TCP="$2"; shift 2;;
    --parallel) PARALLEL="$2"; shift 2;;
    --ping-base-count) PING_BASELINE_COUNT="$2"; shift 2;;

    --ping-load-seconds) PING_LOAD_SECONDS="$2"; shift 2;;
    --ping-load-interval) PING_LOAD_INTERVAL="$2"; shift 2;;
    --ping-load-to-server) PING_LOAD_TO_SERVER="$2"; shift 2;;

    --load-mode) LOAD_MODE="$2"; shift 2;;
    --load-udp-rate) LOAD_UDP_RATE="$2"; shift 2;;

    --enable-udp-sweep) ENABLE_UDP_SWEEP="$2"; shift 2;;
    --udp-rates) UDP_RATES_CSV="$2"; shift 2;;
    --udp-sweep-seconds) UDP_SWEEP_SECONDS="$2"; shift 2;;

    --sleep-between-runs) SLEEP_BETWEEN_RUNS="$2"; shift 2;;
    --err-mode) ERR_MODE="$2"; shift 2;;

    --shuffle) SHUFFLE="$2"; shift 2;;
    --shuffle-seed) SHUFFLE_SEED="$2"; shift 2;;
    --continue-on-error) CONTINUE_ON_ERROR="$2"; shift 2;;
    --sleep-between-scenarios) SLEEP_BETWEEN_SCENARIOS="$2"; shift 2;;
    --max-attempts) MAX_ATTEMPTS_PER_SCENARIO="$2"; shift 2;;
    --dry-run) DRY_RUN="$2"; shift 2;;

    -h|--help) usage; exit 0;;
    *) die "Unknown arg: $1";;
  esac
done

# ---------------- validate ----------------
[[ -n "$AP_FILE" ]] || die "--ap-file is required"
[[ -f "$AP_FILE" ]] || die "AP file not found: $AP_FILE"
[[ -n "$SERVER_IP" ]] || die "--server-ip is required"
[[ -x "$COLLECTOR" ]] || die "collector not executable at: $COLLECTOR (edit COLLECTOR path)"

LOAD_MODE="${LOAD_MODE,,}"
[[ "$LOAD_MODE" == "tcp" || "$LOAD_MODE" == "udp" ]] || die "--load-mode must be tcp or udp"
if [[ "$LOAD_MODE" == "udp" && ( -z "$LOAD_UDP_RATE" || "$LOAD_UDP_RATE" == "0" ) ]]; then
  die "--load-udp-rate is required when --load-mode udp"
fi

# derive a seed if not provided
if [[ -z "${SHUFFLE_SEED:-}" ]]; then
  # stable integer-ish seed from UTC time
  SHUFFLE_SEED="$(date -u +%s)"
fi

# ---------------- campaign dirs ----------------
CAMPAIGN_ID="camp_$(ts_utc)"
CAMP_DIR="$PROJ_ROOT/data/campaigns/$SCENARIO/$CAMPAIGN_ID"
mkdir -p "$CAMP_DIR"

MANIFEST="$CAMP_DIR/manifest.tsv"
RUNLOG="$CAMP_DIR/runlog.tsv"
SUMMARY="$CAMP_DIR/summary.txt"
SCENARIO_LIST="$CAMP_DIR/scenarios.tsv"

# Headers
echo -e "ap\tband\tpoint\tssid\tiface\tap_ip\tbssid" > "$MANIFEST"
echo -e "ts_utc\tap\tband\tpoint\tssid\tiface\tap_ip\tbssid\tattempt\tcollector_exit\tvalid_before\tvalid_after\ttarget_valid\tstatus\tnote" > "$RUNLOG"

{
  echo "campaign_id=$CAMPAIGN_ID"
  echo "created_utc=$(date -u --iso-8601=seconds)"
  echo "scenario=$SCENARIO"
  echo "server_ip=$SERVER_IP"
  echo "iperf_port=$IPERF_PORT"
  echo "bands=$BANDS_CSV"
  echo "points=$POINTS_CSV"
  echo "target_valid_runs=$TARGET_VALID_RUNS"
  echo "attempt_batch_runs=$ATTEMPT_BATCH_RUNS"
  echo "max_attempts_per_scenario=$MAX_ATTEMPTS_PER_SCENARIO"
  echo "dur_tcp=$DUR_TCP"
  echo "parallel=$PARALLEL"
  echo "ping_base_count=$PING_BASELINE_COUNT"
  echo "ping_load_seconds=$PING_LOAD_SECONDS"
  echo "ping_load_interval=$PING_LOAD_INTERVAL"
  echo "ping_load_to_server=$PING_LOAD_TO_SERVER"
  echo "load_mode=$LOAD_MODE"
  echo "load_udp_rate=$LOAD_UDP_RATE"
  echo "enable_udp_sweep=$ENABLE_UDP_SWEEP"
  echo "udp_rates=$UDP_RATES_CSV"
  echo "udp_sweep_seconds=$UDP_SWEEP_SECONDS"
  echo "sleep_between_runs=$SLEEP_BETWEEN_RUNS"
  echo "sleep_between_scenarios=$SLEEP_BETWEEN_SCENARIOS"
  echo "shuffle=$SHUFFLE"
  echo "shuffle_seed=$SHUFFLE_SEED"
  echo "continue_on_error=$CONTINUE_ON_ERROR"
  echo "dry_run=$DRY_RUN"
  echo "collector_path=$COLLECTOR"
  echo "git_commit=$(git -C "$PROJ_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
} > "$SUMMARY"

# ---------------- load inventory ----------------
mapfile -t BANDS < <(csv_to_lines "$BANDS_CSV")
mapfile -t POINTS < <(csv_to_lines "$POINTS_CSV")

declare -A APIP IFACE SSID BSSID
while IFS=$'\t' read -r ap_name ap_ip iface band ssid bssid_rest; do
  [[ -z "${ap_name// }" ]] && continue
  [[ "${ap_name:0:1}" == "#" ]] && continue
  [[ -n "${ap_ip:-}" && -n "${iface:-}" && -n "${band:-}" && -n "${ssid:-}" ]] || die "Bad line in $AP_FILE (need 5 fields): $ap_name $ap_ip $iface $band $ssid"
  key="${ap_name}|${band}"
  APIP["$key"]="$ap_ip"
  IFACE["$key"]="$iface"
  SSID["$key"]="$ssid"
  BSSID["$key"]="${bssid_rest:-}"
done < "$AP_FILE"

# Build scenario list (one per ap|band plus point)
tmp_list="$CAMP_DIR/scenarios.tmp"
: > "$tmp_list"

for apband in "${!APIP[@]}"; do
  ap="${apband%%|*}"
  band="${apband##*|}"
  keep="0"
  for b in "${BANDS[@]}"; do [[ "$band" == "$b" ]] && keep="1"; done
  [[ "$keep" == "1" ]] || continue

  for p in "${POINTS[@]}"; do
    ssid="${SSID[$apband]}"
    iface="${IFACE[$apband]}"
    ap_ip="${APIP[$apband]}"
    bssid="${BSSID[$apband]}"
    echo -e "${ap}\t${band}\t${p}\t${ssid}\t${iface}\t${ap_ip}\t${bssid}" >> "$MANIFEST"
    echo -e "${ap}\t${band}\t${p}" >> "$tmp_list"
  done
done

# Shuffle deterministically
if [[ "$SHUFFLE" == "1" ]]; then
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$tmp_list" "$SCENARIO_LIST" "$SHUFFLE_SEED" <<'PY'
import random,sys
inp,outp,seed=sys.argv[1],sys.argv[2],int(sys.argv[3])
lines=[l.rstrip("\n") for l in open(inp,"r",encoding="utf-8",errors="ignore") if l.strip()]
random.seed(seed)
random.shuffle(lines)
with open(outp,"w",encoding="utf-8") as f:
    for l in lines:
        f.write(l+"\n")
PY
  elif [[ "$have_shuf" == "1" ]]; then
    # shuf cannot be seeded portably everywhere; fallback to deterministic order if no python3
    cp "$tmp_list" "$SCENARIO_LIST"
    echo "WARN: python3 not found; using deterministic (unshuffled) order" >&2
  else
    cp "$tmp_list" "$SCENARIO_LIST"
    echo "WARN: no shuf/python3; using deterministic (unshuffled) order" >&2
  fi
else
  cp "$tmp_list" "$SCENARIO_LIST"
fi

total_scenarios="$(wc -l < "$SCENARIO_LIST" | awk '{print $1}')"

echo
echo "== CAMPAIGN =="
echo "Campaign ID : $CAMPAIGN_ID"
echo "Server      : $SERVER_IP:$IPERF_PORT"
echo "Bands       : $BANDS_CSV"
echo "Points      : $POINTS_CSV"
echo "Scenarios   : $total_scenarios"
echo "Shuffle     : $SHUFFLE (seed=$SHUFFLE_SEED)"
echo "Output dir  : $CAMP_DIR"
echo

# ---------------- thesis-grade validity counter ----------------
RAW_ROOT="$PROJ_ROOT/data/raw/$SCENARIO"

# Count valid runs for a given scenario folder.
# We expect raw structure: data/raw/<scenario>/<ap>/<band>/<point>/<run_id>/13_validity_flags.txt
# Validity detection priority:
#   1) If file contains "run_valid=1" => valid.
#   2) Else treat as valid if it contains NONE of the hard-fail markers below.
count_valid_runs(){
  local ap="$1" band="$2" point="$3"
  local base="$RAW_ROOT/$ap/$band/$point"
  [[ -d "$base" ]] || { echo 0; return; }

  # list run_id dirs newest first (lexicographic works since timestamp in name)
  # then count valid
  local n=0
  while IFS= read -r flags; do
    [[ -f "$flags" ]] || continue
    if grep -q "^run_valid=1" "$flags" 2>/dev/null; then
      n=$((n+1))
      continue
    fi
    # fallback heuristic if run_valid is not present
    if grep -q "EMPTY_OR_MISSING" "$flags" 2>/dev/null; then continue; fi
    if grep -q "ssid_.*=MISMATCH" "$flags" 2>/dev/null; then continue; fi
    if grep -q "bssid_.*=MISMATCH" "$flags" 2>/dev/null; then continue; fi
    if grep -q "_err.txt_class=fatal" "$flags" 2>/dev/null; then continue; fi
    n=$((n+1))
  done < <(find "$base" -maxdepth 2 -type f -name "13_validity_flags.txt" 2>/dev/null | sort -r)
  echo "$n"
}

lookup_manifest_row(){
  local ap="$1" band="$2" point="$3"
  awk -F'\t' -v A="$ap" -v B="$band" -v P="$point" 'NR>1 && $1==A && $2==B && $3==P {print; exit}' "$MANIFEST"
}

# ---------------- run scenarios with redo ----------------
idx=0
ok=0
incomplete=0
fail=0
w="${#total_scenarios}"

while IFS=$'\t' read -r ap band point; do
  idx=$((idx+1))
  row="$(lookup_manifest_row "$ap" "$band" "$point")"
  [[ -n "$row" ]] || die "Internal: missing manifest row for $ap $band $point"

  ssid="$(cut -f4 <<<"$row")"
  iface="$(cut -f5 <<<"$row")"
  ap_ip="$(cut -f6 <<<"$row")"
  bssid="$(cut -f7 <<<"$row")"

  echo "[$(printf "%*s" "$w" "$idx")/$total_scenarios] Scenario: ap=$ap band=$band point=$point ssid=$ssid"

  valid_before="$(count_valid_runs "$ap" "$band" "$point")"
  target="$TARGET_VALID_RUNS"
  attempt=0
  scenario_status="INCOMPLETE"
  note="target_valid=$target"

  while [[ "$valid_before" -lt "$target" && "$attempt" -lt "$MAX_ATTEMPTS_PER_SCENARIO" ]]; do
    attempt=$((attempt+1))
    need=$((target - valid_before))
    batch="$ATTEMPT_BATCH_RUNS"
    # optional: shrink batch when close to target (avoid too many extras)
    if [[ "$need" -lt "$batch" ]]; then batch="$need"; fi
    [[ "$batch" -lt 1 ]] && batch=1

    tag="${ap}_${band}_${point}_a${attempt}"

    cmd=(
      "$COLLECTOR"
      --scenario "$SCENARIO"
      --ap "$ap"
      --band "$band"
      --point "$point"
      --ssid "$ssid"
      --iface "$iface"
      --ap-ip "$ap_ip"
      --server-ip "$SERVER_IP"
      --iperf-port "$IPERF_PORT"
      --tag "$tag"
      --runs "$batch"
      --dur-tcp "$DUR_TCP"
      --parallel "$PARALLEL"
      --ping-base-count "$PING_BASELINE_COUNT"
      --ping-load-seconds "$PING_LOAD_SECONDS"
      --ping-load-interval "$PING_LOAD_INTERVAL"
      --ping-load-to-server "$PING_LOAD_TO_SERVER"
      --load-mode "$LOAD_MODE"
      --load-udp-rate "$LOAD_UDP_RATE"
      --enable-udp-sweep "$ENABLE_UDP_SWEEP"
      --udp-rates "$UDP_RATES_CSV"
      --udp-sweep-seconds "$UDP_SWEEP_SECONDS"
      --sleep "$SLEEP_BETWEEN_RUNS"
      --err-mode "$ERR_MODE"
    )
    [[ -n "$bssid" ]] && cmd+=( --bssid "$bssid" )

    if [[ "$DRY_RUN" == "1" ]]; then
      printf "DRY_RUN attempt=%s: %q " "$attempt" "${cmd[@]}"; echo
      echo -e "$(date -u --iso-8601=seconds)\t$ap\t$band\t$point\t$ssid\t$iface\t$ap_ip\t$bssid\t$attempt\t0\t$valid_before\t$valid_before\t$target\tDRY_RUN\t-" >> "$RUNLOG"
      scenario_status="DRY_RUN"
      break
    fi

    set +e
    "${cmd[@]}"
    rc=$?
    set -e

    valid_after="$(count_valid_runs "$ap" "$band" "$point")"

    status="OK"
    note2="-"
    if [[ $rc -ne 0 ]]; then
      status="FAIL"
      note2="collector_exit=$rc"
    fi
    if [[ "$valid_after" -lt "$target" ]]; then
      # even if collector rc=0, campaign meaning is still incomplete
      status="INCOMPLETE"
      note2="valid_after=$valid_after (<$target)"
    fi

    echo -e "$(date -u --iso-8601=seconds)\t$ap\t$band\t$point\t$ssid\t$iface\t$ap_ip\t$bssid\t$attempt\t$rc\t$valid_before\t$valid_after\t$target\t$status\t$note2" >> "$RUNLOG"

    valid_before="$valid_after"

    if [[ "$status" == "FAIL" && "$CONTINUE_ON_ERROR" != "1" ]]; then
      scenario_status="FAIL"
      break
    fi

    # short cooldown between attempts in same scenario
    sleep 3
  done

  # finalize scenario status
  if [[ "$DRY_RUN" == "1" ]]; then
    : # already set
  elif [[ "$valid_before" -ge "$target" ]]; then
    scenario_status="OK"
    ok=$((ok+1))
  else
    # could not reach target within attempts or failed hard
    if grep -q $'\tFAIL\t' "$RUNLOG" | tail -n 1 >/dev/null 2>&1; then
      scenario_status="FAIL"
      fail=$((fail+1))
    else
      scenario_status="INCOMPLETE"
      incomplete=$((incomplete+1))
    fi

    echo "  -> Scenario ended as $scenario_status (valid=$valid_before target=$target attempts=$attempt)"
    if [[ "$scenario_status" == "FAIL" && "$CONTINUE_ON_ERROR" != "1" ]]; then
      echo "Stopping due to --continue-on-error=0"
      break
    fi
  fi

  # cooldown between scenarios
  sleep "$SLEEP_BETWEEN_SCENARIOS"
done < "$SCENARIO_LIST"

# ---------------- final summary ----------------
{
  echo
  echo "== CAMPAIGN SUMMARY =="
  echo "campaign_id=$CAMPAIGN_ID"
  echo "scenarios_total=$total_scenarios"
  echo "scenarios_ok=$ok"
  echo "scenarios_incomplete=$incomplete"
  echo "scenarios_fail=$fail"
  echo "manifest=$MANIFEST"
  echo "scenario_list=$SCENARIO_LIST"
  echo "runlog=$RUNLOG"
} >> "$SUMMARY"

echo
echo "== DONE =="
echo "Campaign ID : $CAMPAIGN_ID"
echo "OK          : $ok"
echo "INCOMPLETE  : $incomplete"
echo "FAIL        : $fail"
echo "Manifest    : $MANIFEST"
echo "ScenarioLst : $SCENARIO_LIST"
echo "Run log     : $RUNLOG"
echo "Summary     : $SUMMARY"
