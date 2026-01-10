#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# orchestrator_multiclient.sh  (thesis-grade T7 fairness runner)
# ============================================================
# What this version fixes / upgrades:
#   1) Enforces a *fairness-only* workload on each client by default
#      (T7 should not be polluted by T4/T5/UDP sweep, unless you explicitly allow).
#   2) Robustly locates raw outputs on each remote host (no hardcoded folder ordering).
#   3) Computes fairness using ONLY run_valid=1 (from 13_validity_flags.txt).
#   4) Produces per-client validity counts and excludes invalid runs from aggregation.
#   5) Keeps barrier-start scheduling (UTC epoch) and full traceability (manifest/logs).
#
# Requirements on remote clients:
# - SSH reachable
# - collector_single_ap.sh exists and is executable
# - python3 strongly recommended (JSON parsing). Without python3, fairness metric may be NA.
# - collector should write 13_validity_flags.txt with run_valid=0|1 (recommended).
#   If run_valid is missing, we fallback to heuristic "no hard-fail markers".
#
# Client inventory file (TSV recommended):
# client_id<TAB>ssh_host<TAB>iface<TAB>ssid<TAB>ap_ip<TAB>band<TAB>point<TAB>[bssid]<TAB>[collector_path]<TAB>[proj_root]
#
# Local output:
#   <proj>/data/multiclient/<scenario>/<RUN_GROUP_ID>/
#     manifest.tsv
#     orchestrator_log.txt
#     per_client/<client_id>_stdout.txt, <client_id>_stderr.txt, <client_id>_result.tsv
#     fairness_samples.tsv   (per-client per-run bps samples, valid-only)
#     fairness_summary.tsv   (per-client aggregated bps + Jain index)
# ============================================================

# ---------------- defaults ----------------
SCENARIO="single-ap"
AP_NAME="ap"
BAND="5g"
POINT="near"

CLIENTS_FILE=""             # required
SERVER_IP=""                # required
IPERF_PORT="5201"

# T7 (fairness) parameters
RUNS=10                     # target runs per client (collector is asked to run N times)
DUR_TCP=60
PARALLEL=4                  # keep 4 if you want multi-stream; for classic fairness you may prefer 1
SLEEP_BETWEEN_RUNS=3        # keep small so the whole cohort stays aligned

# Enforce fairness-only (recommended)
T7_ONLY="1"                 # 1 => disables baseline ping, under-load ping, UDP sweep, etc.
PING_BASELINE_COUNT="0"     # forced to 0 when T7_ONLY=1
PING_LOAD_TO_SERVER="0"     # forced to 0 when T7_ONLY=1
ENABLE_UDP_SWEEP="0"        # forced to 0 when T7_ONLY=1

# Under-load knobs kept for compatibility, but ignored when T7_ONLY=1
PING_LOAD_SECONDS=0
PING_LOAD_INTERVAL="0.2"
LOAD_MODE="tcp"
LOAD_UDP_RATE="0"
UDP_RATES_CSV="50M,100M,200M,300M,400M"
UDP_SWEEP_SECONDS=30

ERR_MODE="WARN"

# fairness computation
FAIRNESS_METRIC="tcp_dl_bps"    # receiver sum_received bps from 06_iperf3_tcp_DL.json
FAIRNESS_AGG="median"           # median|mean across valid runs per client

# orchestration behavior
SSH_OPTS="-o BatchMode=yes -o StrictHostKeyChecking=accept-new"
START_DELAY_SECONDS=25
TIMEOUT_PER_CLIENT=0            # 0 => no timeout; else seconds
CONTINUE_ON_ERROR="1"
DRY_RUN="0"

# remote paths (defaults; can be overridden per client line)
DEFAULT_REMOTE_COLLECTOR="~/proj/scripts/collector_single_ap.sh"
DEFAULT_REMOTE_PROJROOT="~/proj"

# local paths
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
OUT_ROOT_BASE="$PROJ_ROOT/data/multiclient/$SCENARIO"
# -----------------------------------------

usage(){
  cat <<EOF
Usage:
  $0 --clients-file <clients.tsv> --server-ip <IP> [options]

Required:
  --clients-file <path>
  --server-ip <IP>

Scenario:
  --scenario <name> --ap <ap_name> --band <band> --point <point>
  --iperf-port <port>

T7 params:
  --runs <N> --dur-tcp <sec> --parallel <P>
  --t7-only <0|1>               default: $T7_ONLY
  --sleep-between-runs <sec>    default: $SLEEP_BETWEEN_RUNS

Fairness:
  --fairness-agg <median|mean>  default: $FAIRNESS_AGG

Orchestration:
  --start-delay <sec>           default: $START_DELAY_SECONDS
  --timeout-per-client <sec>    default: $TIMEOUT_PER_CLIENT
  --continue-on-error <0|1>
  --ssh-opts "<opts>"
  --dry-run <0|1>

EOF
}

need_cmd(){ command -v "$1" >/dev/null 2>&1 || { echo "Missing: $1" >&2; exit 1; }; }
need_cmd awk; need_cmd sed; need_cmd date; need_cmd mkdir; need_cmd printf; need_cmd ssh; need_cmd tee; need_cmd cut; need_cmd sort; need_cmd grep
command -v timeout >/dev/null 2>&1 || true   # optional

die(){ echo "ERROR: $*" >&2; exit 2; }
ts_utc(){ date -u +"%Y%m%dT%H%M%SZ"; }
iso_utc(){ date -u --iso-8601=seconds; }

# ---------------- parse args ----------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --clients-file) CLIENTS_FILE="$2"; shift 2;;
    --server-ip) SERVER_IP="$2"; shift 2;;
    --iperf-port) IPERF_PORT="$2"; shift 2;;

    --scenario) SCENARIO="$2"; shift 2;;
    --ap) AP_NAME="$2"; shift 2;;
    --band) BAND="$2"; shift 2;;
    --point) POINT="$2"; shift 2;;

    --runs) RUNS="$2"; shift 2;;
    --dur-tcp) DUR_TCP="$2"; shift 2;;
    --parallel) PARALLEL="$2"; shift 2;;
    --sleep-between-runs) SLEEP_BETWEEN_RUNS="$2"; shift 2;;

    --t7-only) T7_ONLY="$2"; shift 2;;
    --fairness-agg) FAIRNESS_AGG="$2"; shift 2;;

    --start-delay) START_DELAY_SECONDS="$2"; shift 2;;
    --timeout-per-client) TIMEOUT_PER_CLIENT="$2"; shift 2;;
    --continue-on-error) CONTINUE_ON_ERROR="$2"; shift 2;;
    --ssh-opts) SSH_OPTS="$2"; shift 2;;
    --dry-run) DRY_RUN="$2"; shift 2;;

    -h|--help) usage; exit 0;;
    *) die "Unknown arg: $1";;
  esac
done

# ---------------- validate ----------------
[[ -n "$CLIENTS_FILE" ]] || die "--clients-file is required"
[[ -f "$CLIENTS_FILE" ]] || die "clients file not found: $CLIENTS_FILE"
[[ -n "$SERVER_IP" ]] || die "--server-ip is required"
[[ "$FAIRNESS_AGG" == "median" || "$FAIRNESS_AGG" == "mean" ]] || die "--fairness-agg must be median or mean"

# Enforce fairness-only defaults unless user explicitly turns it off
if [[ "$T7_ONLY" == "1" ]]; then
  PING_BASELINE_COUNT="0"
  PING_LOAD_SECONDS="0"
  PING_LOAD_TO_SERVER="0"
  ENABLE_UDP_SWEEP="0"
  # under-load knobs become irrelevant
  LOAD_MODE="tcp"
  LOAD_UDP_RATE="0"
fi

# ---------------- create group dir ----------------
RUN_GROUP_ID="mc_${AP_NAME}_${BAND}_${POINT}_$(ts_utc)"
OUT_DIR="$OUT_ROOT_BASE/$RUN_GROUP_ID"
PER_CLIENT_DIR="$OUT_DIR/per_client"
mkdir -p "$PER_CLIENT_DIR"

MANIFEST="$OUT_DIR/manifest.tsv"
ORCH_LOG="$OUT_DIR/orchestrator_log.txt"
FAIRNESS_SAMPLES="$OUT_DIR/fairness_samples.tsv"
FAIRNESS_SUMMARY="$OUT_DIR/fairness_summary.tsv"

# Compute barrier start time
START_EPOCH="$(date -u +%s)"
START_EPOCH=$((START_EPOCH + START_DELAY_SECONDS))
START_ISO="$(date -u -d "@$START_EPOCH" --iso-8601=seconds 2>/dev/null || true)"
if [[ -z "$START_ISO" ]]; then
  START_ISO="$(python3 - <<PY
import datetime
print(datetime.datetime.utcfromtimestamp($START_EPOCH).isoformat()+"+00:00")
PY
)"
fi

{
  echo "run_group_id=$RUN_GROUP_ID"
  echo "created_utc=$(iso_utc)"
  echo "scenario=$SCENARIO ap=$AP_NAME band=$BAND point=$POINT"
  echo "server_ip=$SERVER_IP iperf_port=$IPERF_PORT"
  echo "scheduled_start_utc=$START_ISO (epoch=$START_EPOCH)"
  echo "t7_only=$T7_ONLY"
  echo "runs=$RUNS dur_tcp=$DUR_TCP parallel=$PARALLEL sleep_between_runs=$SLEEP_BETWEEN_RUNS"
  echo "fairness_metric=$FAIRNESS_METRIC fairness_agg=$FAIRNESS_AGG"
  echo "ssh_opts=$SSH_OPTS"
  echo "timeout_per_client=$TIMEOUT_PER_CLIENT continue_on_error=$CONTINUE_ON_ERROR dry_run=$DRY_RUN"
} | tee "$ORCH_LOG" >/dev/null

echo -e "client_id\tssh_host\tiface\tssid\tap_ip\tband\tpoint\tbssid\tcollector_path\tproj_root" > "$MANIFEST"
echo -e "run_group_id\tclient_id\trun_dir\tvalid\tbps" > "$FAIRNESS_SAMPLES"
echo -e "run_group_id\tmetric\tagg\tclient_id\tvalid_runs\tx_bps" > "$FAIRNESS_SUMMARY"

# ---------------- load clients ----------------
declare -a CLIENT_IDS SSH_HOSTS IFACES SSIDS APIPS BSSIDS COLLECTORS PROJROOTS

while IFS=$'\t' read -r client_id ssh_host iface ssid ap_ip band point bssid collector_path proj_root; do
  [[ -z "${client_id// }" ]] && continue
  [[ "${client_id:0:1}" == "#" ]] && continue

  [[ -n "${ssh_host:-}" && -n "${iface:-}" && -n "${ssid:-}" && -n "${ap_ip:-}" ]] || \
    die "Bad clients.tsv line (need at least 5 fields): $client_id $ssh_host $iface $ssid $ap_ip"

  band="${band:-$BAND}"
  point="${point:-$POINT}"
  [[ "$band" == "$BAND" ]] || die "Client $client_id has band=$band but orchestrator band=$BAND"
  [[ "$point" == "$POINT" ]] || die "Client $client_id has point=$point but orchestrator point=$POINT"

  bssid="${bssid:-}"
  collector_path="${collector_path:-$DEFAULT_REMOTE_COLLECTOR}"
  proj_root="${proj_root:-$DEFAULT_REMOTE_PROJROOT}"

  CLIENT_IDS+=("$client_id")
  SSH_HOSTS+=("$ssh_host")
  IFACES+=("$iface")
  SSIDS+=("$ssid")
  APIPS+=("$ap_ip")
  BSSIDS+=("$bssid")
  COLLECTORS+=("$collector_path")
  PROJROOTS+=("$proj_root")

  echo -e "$client_id\t$ssh_host\t$iface\t$ssid\t$ap_ip\t$BAND\t$POINT\t$bssid\t$collector_path\t$proj_root" >> "$MANIFEST"
done < "$CLIENTS_FILE"

NCLIENTS="${#CLIENT_IDS[@]}"
[[ "$NCLIENTS" -ge 2 ]] || die "Need at least 2 clients for fairness (got $NCLIENTS)"

echo "" | tee -a "$ORCH_LOG" >/dev/null
echo "clients=$NCLIENTS" | tee -a "$ORCH_LOG" >/dev/null

# ---------------- remote runner ----------------
remote_cmd_for_client(){
  local idx="$1"
  local client_id="${CLIENT_IDS[$idx]}"
  local iface="${IFACES[$idx]}"
  local ssid="${SSIDS[$idx]}"
  local ap_ip="${APIPS[$idx]}"
  local bssid="${BSSIDS[$idx]}"
  local collector="${COLLECTORS[$idx]}"
  local projroot="${PROJROOTS[$idx]}"

  local tag="${RUN_GROUP_ID}_${client_id}"

  # Build collector args; enforce fairness-only when T7_ONLY=1
  local args=(
    "--scenario" "$SCENARIO"
    "--ap" "$AP_NAME"
    "--band" "$BAND"
    "--point" "$POINT"
    "--ssid" "$ssid"
    "--iface" "$iface"
    "--ap-ip" "$ap_ip"
    "--server-ip" "$SERVER_IP"
    "--iperf-port" "$IPERF_PORT"
    "--tag" "$tag"
    "--runs" "$RUNS"
    "--dur-tcp" "$DUR_TCP"
    "--parallel" "$PARALLEL"
    "--sleep" "$SLEEP_BETWEEN_RUNS"
    "--err-mode" "$ERR_MODE"
  )

  if [[ "$T7_ONLY" == "1" ]]; then
    # Requires collector to accept 0 counts/seconds and simply skip those phases.
    args+=(
      "--ping-base-count" "0"
      "--ping-load-seconds" "0"
      "--ping-load-to-server" "0"
      "--enable-udp-sweep" "0"
      "--load-mode" "tcp"
      "--load-udp-rate" "0"
    )
  fi

  [[ -n "$bssid" ]] && args+=( "--bssid" "$bssid" )

  local args_joined=""
  printf -v args_joined "%q " "${args[@]}"

  cat <<EOF
set -euo pipefail
COLLECTOR="$collector"
PROJROOT="$projroot"

if [[ ! -x "\$COLLECTOR" ]]; then
  echo "RESULT\t$client_id\tFAIL\tcollector_not_executable:\$COLLECTOR"
  exit 127
fi

mkdir -p "\$PROJROOT/data/multiclient_groups/$SCENARIO/$RUN_GROUP_ID" || true
{
  echo "run_group_id=$RUN_GROUP_ID"
  echo "client_id=$client_id"
  echo "scheduled_start_epoch=$START_EPOCH"
  echo "scheduled_start_utc=$START_ISO"
  echo "t7_only=$T7_ONLY"
} > "\$PROJROOT/data/multiclient_groups/$SCENARIO/$RUN_GROUP_ID/group_meta_${client_id}.txt" 2>/dev/null || true

now=\$(date -u +%s)
if [[ \$now -lt $START_EPOCH ]]; then
  sleep \$(( $START_EPOCH - \$now ))
fi

"\$COLLECTOR" $args_joined
rc=\$?
echo "RESULT\t$client_id\tOK\texit=\$rc"
exit \$rc
EOF
}

# ---------------- launch all clients in parallel ----------------
pids=()
client_rcs=()
client_status=()

echo "" | tee -a "$ORCH_LOG" >/dev/null
echo "Launching remote collectors (scheduled start: $START_ISO) ..." | tee -a "$ORCH_LOG" >/dev/null

for idx in $(seq 0 $((NCLIENTS-1))); do
  cid="${CLIENT_IDS[$idx]}"
  host="${SSH_HOSTS[$idx]}"
  stdout="$PER_CLIENT_DIR/${cid}_stdout.txt"
  stderr="$PER_CLIENT_DIR/${cid}_stderr.txt"
  result="$PER_CLIENT_DIR/${cid}_result.tsv"
  cmd_remote="$(remote_cmd_for_client "$idx")"

  if [[ "$DRY_RUN" == "1" ]]; then
    echo -e "$(iso_utc)\t$cid\t$host\tDRY_RUN" > "$result"
    continue
  fi

  (
    set +e
    if [[ "$TIMEOUT_PER_CLIENT" != "0" ]] && command -v timeout >/dev/null 2>&1; then
      timeout "$TIMEOUT_PER_CLIENT" ssh $SSH_OPTS "$host" "bash -lc $(printf "%q" "$cmd_remote")" \
        >"$stdout" 2>"$stderr"
      rc=$?
    else
      ssh $SSH_OPTS "$host" "bash -lc $(printf "%q" "$cmd_remote")" \
        >"$stdout" 2>"$stderr"
      rc=$?
    fi
    echo -e "$(iso_utc)\t$cid\t$host\trc=$rc" > "$result"
    exit $rc
  ) &
  pids+=("$!")
done

overall_fail="0"
for idx in "${!pids[@]}"; do
  pid="${pids[$idx]}"
  cid="${CLIENT_IDS[$idx]}"
  if wait "$pid"; then
    client_rcs+=("0"); client_status+=("OK")
  else
    rc=$?
    client_rcs+=("$rc"); client_status+=("FAIL")
    overall_fail="1"
  fi
done

echo "" | tee -a "$ORCH_LOG" >/dev/null
echo "== CLIENT RESULTS ==" | tee -a "$ORCH_LOG" >/dev/null

ok=0; fail=0
for idx in $(seq 0 $((NCLIENTS-1))); do
  cid="${CLIENT_IDS[$idx]}"
  st="${client_status[$idx]}"
  rc="${client_rcs[$idx]}"
  echo "client=$cid status=$st rc=$rc" | tee -a "$ORCH_LOG" >/dev/null
  [[ "$st" == "OK" ]] && ok=$((ok+1)) || fail=$((fail+1))
done

if [[ "$fail" -gt 0 && "$CONTINUE_ON_ERROR" != "1" ]]; then
  echo "ERROR: One or more clients failed; stopping (continue-on-error=0)" | tee -a "$ORCH_LOG" >/dev/null
  exit 2
fi

# ---------------- fairness extraction (valid-only, robust paths) ----------------
# We avoid hardcoding directory layout. We search under:
#   $PROJROOT/data/raw/$SCENARIO/$AP_NAME
# for run directories that match prefix tag and contain:
#   06_iperf3_tcp_DL.json and 13_validity_flags.txt
#
# We then:
#   - read run_valid
#   - if valid, parse bps from JSON
#   - return samples as "run_dir<TAB>valid<TAB>bps"

remote_extract_samples(){
  local cid="$1"
  local projroot="$2"
  local tag="${RUN_GROUP_ID}_${cid}"

  cat <<'EOF'
set -euo pipefail
CID="__CID__"
PROJROOT="__PROJROOT__"
SCENARIO="__SCENARIO__"
AP="__AP__"
TAG="__TAG__"

BASE="$PROJROOT/data/raw/$SCENARIO/$AP"
if [[ ! -d "$BASE" ]]; then
  exit 0
fi

# Find candidate run directories by tag prefix (robust to any nesting order)
# We look for validity file first, then derive run_dir and check json exists.
find "$BASE" -type f -name "13_validity_flags.txt" 2>/dev/null | grep -E "/${TAG}_r[0-9]+_[0-9]{8}T[0-9]{6}Z/13_validity_flags\.txt$" || true | while read -r vf; do
  run_dir="${vf%/13_validity_flags.txt}"
  jf="$run_dir/06_iperf3_tcp_DL.json"
  if [[ ! -s "$jf" ]]; then
    continue
  fi

  valid="0"
  if grep -q "^run_valid=1" "$vf" 2>/dev/null; then
    valid="1"
  else
    # heuristic fallback if run_valid absent: reject hard-fail markers
    if grep -q "EMPTY_OR_MISSING" "$vf" 2>/dev/null; then valid="0"
    elif grep -q "ssid_.*=MISMATCH" "$vf" 2>/dev/null; then valid="0"
    elif grep -q "bssid_.*=MISMATCH" "$vf" 2>/dev/null; then valid="0"
    elif grep -q "_err.txt_class=fatal" "$vf" 2>/dev/null; then valid="0"
    else valid="1"
    fi
  fi

  bps=""
  if [[ "$valid" == "1" ]]; then
    if command -v python3 >/dev/null 2>&1; then
      bps="$(python3 - "$jf" <<'PY' 2>/dev/null || true
import json,sys
p=sys.argv[1]
try:
  j=json.load(open(p,'r',encoding='utf-8',errors='replace'))
  bps=None
  try:
    bps=j["end"]["sum_received"]["bits_per_second"]
  except Exception:
    try:
      bps=j["end"]["sum"]["bits_per_second"]
    except Exception:
      bps=None
  if bps is not None:
    print(bps)
except Exception:
  pass
PY
)"
    fi
  fi

  # Print sample row: run_dir \t valid \t bps
  echo -e "$run_dir\t$valid\t${bps:-}"
done
EOF
}

# helper: aggregate
aggregate_bps(){
  local agg="$1"
  if [[ "$agg" == "mean" ]]; then
    awk '{s+=$1; n+=1} END{ if(n>0) printf("%.6f\n", s/n); }'
  else
    awk '{print $1}' | sort -n | awk '
      {a[NR]=$1}
      END{
        n=NR
        if(n==0) exit 0
        if(n%2==1) {print a[(n+1)/2]}
        else {print (a[n/2]+a[n/2+1])/2}
      }'
  fi
}

declare -a X
clients_with_data=0

for idx in $(seq 0 $((NCLIENTS-1))); do
  cid="${CLIENT_IDS[$idx]}"
  host="${SSH_HOSTS[$idx]}"
  projroot="${PROJROOTS[$idx]}"

  [[ "${client_status[$idx]}" == "OK" ]] || continue

  # Build remote extractor script with substitutions
  script="$(remote_extract_samples "$cid" "$projroot")"
  script="${script//__CID__/$cid}"
  script="${script//__PROJROOT__/$projroot}"
  script="${script//__SCENARIO__/$SCENARIO}"
  script="${script//__AP__/$AP_NAME}"
  script="${script//__TAG__/${RUN_GROUP_ID}_${cid}}"

  set +e
  samples="$(ssh $SSH_OPTS "$host" "bash -lc $(printf "%q" "$script")" 2>/dev/null)"
  rc=$?
  set -e
  [[ $rc -eq 0 ]] || continue
  [[ -n "${samples// }" ]] || continue

  # Write valid-only bps samples to FAIRNESS_SAMPLES
  valid_bps_lines=""
  valid_count=0
  while IFS=$'\t' read -r run_dir valid bps; do
    [[ -n "${run_dir:-}" ]] || continue
    echo -e "$RUN_GROUP_ID\t$cid\t$run_dir\t$valid\t${bps:-}" >> "$FAIRNESS_SAMPLES"
    if [[ "$valid" == "1" && -n "${bps:-}" ]]; then
      valid_bps_lines+="${bps}"$'\n'
      valid_count=$((valid_count+1))
    fi
  done <<<"$samples"

  if [[ "$valid_count" -ge 1 ]]; then
    x="$(printf "%s" "$valid_bps_lines" | aggregate_bps "$FAIRNESS_AGG" || true)"
    if [[ -n "${x// }" ]]; then
      X+=("$x")
      clients_with_data=$((clients_with_data+1))
      echo -e "$RUN_GROUP_ID\t$FAIRNESS_METRIC\t$FAIRNESS_AGG\t$cid\t$valid_count\t$x" >> "$FAIRNESS_SUMMARY"
    fi
  fi
done

# Jain's fairness index across clients (aggregated x per client)
JAIN="NA"
if [[ "${#X[@]}" -ge 2 ]]; then
  JAIN="$(printf "%s\n" "${X[@]}" | awk '
    {x=$1; s+=x; ss+=x*x; n+=1}
    END{
      if(n<2 || ss==0){print "NA"; exit}
      j=(s*s)/(n*ss)
      printf("%.6f\n", j)
    }')"
fi

{
  echo ""
  echo "== FAIRNESS =="
  echo "metric=$FAIRNESS_METRIC agg=$FAIRNESS_AGG"
  echo "clients_total=$NCLIENTS clients_ok=$ok"
  echo "clients_with_data=$clients_with_data"
  echo "jains_index=$JAIN"
  echo "samples_file=$FAIRNESS_SAMPLES"
  echo "summary_file=$FAIRNESS_SUMMARY"
} | tee -a "$ORCH_LOG" >/dev/null

echo
echo "== DONE =="
echo "Run group : $RUN_GROUP_ID"
echo "Output    : $OUT_DIR"
echo "Clients   : $NCLIENTS (OK=$ok FAIL=$fail)"
echo "Jain      : $JAIN"
echo "Manifest  : $MANIFEST"
echo "Samples   : $FAIRNESS_SAMPLES"
echo "Summary   : $FAIRNESS_SUMMARY"
echo "Log       : $ORCH_LOG"

if [[ "$overall_fail" == "1" && "$CONTINUE_ON_ERROR" != "1" ]]; then
  exit 2
fi
