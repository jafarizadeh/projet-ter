#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# multiclient.sh — Multi-client fairness campaign (T7)
#
# Goal
#   Orchestrate a synchronized fairness experiment across 2+ wireless clients.
#   All clients start at the same UTC epoch (“barrier start”), run identical TCP
#   workloads, then the script collects valid-only throughput and computes
#   Jain’s fairness index for thesis reporting.
#
# Reads (inputs)
#   - A clients TSV (tab-separated), header optional:
#       client_id   ssh_host   iface   ssid   ap_ip   band   point   [bssid]   [collector_path]   [proj_root]
#     Notes:
#       * band/point in TSV must match the orchestrator --band/--point.
#       * Optional columns override per-client defaults (BSSID/collector/proj_root).
#   - A local env file (optional, via --env-file) for global defaults.
#   - Connectivity: SSH access to every client host.
#
# Writes (outputs)
#   Local results (one group_id = one fairness campaign instance):
#     $LOCAL_PROJ_ROOT/result/multiclient/$SCENARIO/$AP_NAME/$BAND/$POINT/$GROUP_ID/
#       orchestrator_log.txt       (campaign log + per-client status)
#       clients_manifest.tsv       (resolved per-client configuration)
#       per_client/<client>_*.txt  (captured stdout/stderr + rc)
#       fairness_samples.tsv       (row-per-run sample: run_dir, valid flag, bps)
#       fairness_summary.tsv       (per-client aggregate throughput used for fairness)
#       manifest.json              (provenance + parameters + Jain index)
#
#   Remote raw runs (written by the remote collector; never modified here):
#     $REMOTE_PROJROOT/data/raw/$SCENARIO/$AP_NAME/$BAND/$POINT/<run_id>/
#
# How it works
#   1) Computes a future UTC epoch: now + START_DELAY_SECONDS.
#   2) SSH-es into each client and schedules the collector to wait until that
#      epoch, then run RUNS iterations with the provided parameters.
#   3) Enforces “T7-only” fairness workload by default (no UDP sweep, no extra
#      ping phases unless explicitly disabled).
#   4) After completion, queries each client’s raw run folders and extracts
#      valid-only TCP DL throughput from:
#        06_iperf3_tcp_DL.json  (sum_received.bits_per_second preferred)
#      Validity is taken from:
#        13_validity_flags.txt  (run_valid=1|0 when present; otherwise conservative markers)
#   5) Aggregates per-client throughput (median or mean) and computes Jain’s
#      fairness index across clients.
#
# Run (CLI)
#   ./multiclient.sh --clients-file <clients.tsv> --server-ip <server_ip> \
#     --scenario <name> --ap <ap_name> --band <band> --point <point> \
#     [--iperf-port 5201] [--runs 10] [--dur-tcp 60] [--parallel 1] \
#     [--start-delay 25] [--timeout-per-client 0] [--continue-on-error 1]
#
#   Example:
#     ./multiclient.sh --clients-file ./clients_ap1.tsv --server-ip 192.168.1.10 \
#       --scenario single-ap --ap ap1 --band 5g --point near \
#       --runs 12 --dur-tcp 60 --parallel 1 --start-delay 25
#
# Run (env-file)
#   Env keys commonly used:
#     LOCAL_PROJ_ROOT=...
#     SCENARIO_DEFAULT=single-ap
#     AP_NAME_DEFAULT=ap1
#     BAND=5g
#     POINT=near
#     SERVER_IP_DEFAULT=...
#     IPERF_PORT_DEFAULT=5201
#     DEFAULT_REMOTE_PROJROOT=~/proj
#     DEFAULT_REMOTE_COLLECTOR=~/proj/scripts/run_single_ap.sh
#
#   Command:
#     ./multiclient.sh --env-file ./env/ap1_5g.env \
#       --clients-file ./clients_ap1.tsv --server-ip 192.168.1.10 \
#       [other overrides...]
#
# Parameter precedence
#   CLI flags > env-file variables > script defaults
#
# Collector interface (remote)
#   Each client must have an executable collector that accepts (at minimum):
#     --scenario --ap --band --point --ssid --iface [--bssid] --ap-ip --server-ip --iperf-port
#     --tag --runs --dur-tcp --parallel --sleep --err-mode
#   The collector must write per-run artifacts under the canonical raw layout.
#
# Notes / safety
#   - Read-only with respect to raw runs: no modification of existing raw data.
#   - Remote JSON parsing uses python3 when available; otherwise a best-effort fallback.
#   - If --continue-on-error=0, any client failure stops the campaign.
# ============================================================


die(){ echo "ERROR: $*" >&2; exit 2; }
need_cmd(){ command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }
iso_utc(){ date -u --iso-8601=seconds 2>/dev/null || date -u +"%Y-%m-%dT%H:%M:%SZ"; }
ts_utc(){ date -u +"%Y%m%dT%H%M%SZ"; }

# -----------------------------
# Defaults (env + CLI)
# -----------------------------
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_PROJ_ROOT_DEFAULT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
LOCAL_PROJ_ROOT="${LOCAL_PROJ_ROOT:-$LOCAL_PROJ_ROOT_DEFAULT}"

ENV_FILE=""
CLIENTS_FILE=""

SCENARIO="${SCENARIO:-${SCENARIO_DEFAULT:-single-ap}}"
AP_NAME="${AP_NAME:-${AP_NAME_DEFAULT:-ap}}"
BAND="${BAND:-5g}"
POINT="${POINT:-near}"

SERVER_IP="${SERVER_IP:-${IPERF_SERVER_IP:-${SERVER_HOST_IP:-${SERVER_IP_DEFAULT:-}}}}"
IPERF_PORT="${IPERF_PORT:-${IPERF_PORT_DEFAULT:-5201}}"

# Fairness run parameters
RUNS="${RUNS:-10}"                 # runs per client
DUR_TCP="${DUR_TCP:-60}"
PARALLEL="${PARALLEL:-1}"          # for fairness, 1 stream is usually cleaner
SLEEP_BETWEEN_RUNS="${SLEEP_BETWEEN_RUNS:-3}"

# Enforce fairness-only behavior by default
T7_ONLY="${T7_ONLY:-1}"            # 1 => disable UDP sweep and extra phases
ERR_MODE="${ERR_MODE:-WARN}"       # WARN|FAIL (passed to collector)

# Orchestration
GROUP_ID=""
START_DELAY_SECONDS="${START_DELAY_SECONDS:-25}"
TIMEOUT_PER_CLIENT="${TIMEOUT_PER_CLIENT:-0}"  # 0 => disabled
CONTINUE_ON_ERROR="${CONTINUE_ON_ERROR:-1}"
DRY_RUN="${DRY_RUN:-0}"

SSH_OPTS="${SSH_OPTS:--o BatchMode=yes -o StrictHostKeyChecking=accept-new}"

# Remote defaults (override per-client in TSV)
DEFAULT_REMOTE_COLLECTOR="${DEFAULT_REMOTE_COLLECTOR:-~/proj/scripts/run_single_ap.sh}"
DEFAULT_REMOTE_PROJROOT="${DEFAULT_REMOTE_PROJROOT:-~/proj}"

# Fairness extraction
FAIRNESS_METRIC="${FAIRNESS_METRIC:-tcp_dl_bps}"   # from 06_iperf3_tcp_DL.json
FAIRNESS_AGG="${FAIRNESS_AGG:-median}"             # median|mean

usage(){
  cat <<EOF
Usage:
  $0 --clients-file <clients.tsv> --server-ip <IP> [options]

Required:
  --clients-file <path>
  --server-ip <IP>

Core:
  --env-file <file>          Load env vars (optional)
  --scenario <name>          default: $SCENARIO
  --ap <ap_name>             default: $AP_NAME
  --band <band>              default: $BAND
  --point <point>            default: $POINT
  --iperf-port <port>        default: $IPERF_PORT

Runs:
  --runs <N>                 default: $RUNS
  --dur-tcp <sec>            default: $DUR_TCP
  --parallel <N>             default: $PARALLEL
  --sleep-between-runs <sec> default: $SLEEP_BETWEEN_RUNS

Fairness:
  --fairness-agg <median|mean> default: $FAIRNESS_AGG

Orchestration:
  --group-id <id>            default: auto
  --start-delay <sec>        default: $START_DELAY_SECONDS
  --timeout-per-client <sec> default: $TIMEOUT_PER_CLIENT
  --continue-on-error <0|1>  default: $CONTINUE_ON_ERROR
  --ssh-opts "<opts>"        default: $SSH_OPTS
  --dry-run <0|1>            default: $DRY_RUN

T7-only:
  --t7-only <0|1>            default: $T7_ONLY

EOF
}

# -----------------------------
# Parse args
# -----------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env-file) ENV_FILE="$2"; shift 2;;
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

    --fairness-agg) FAIRNESS_AGG="$2"; shift 2;;

    --group-id) GROUP_ID="$2"; shift 2;;
    --start-delay) START_DELAY_SECONDS="$2"; shift 2;;
    --timeout-per-client) TIMEOUT_PER_CLIENT="$2"; shift 2;;
    --continue-on-error) CONTINUE_ON_ERROR="$2"; shift 2;;
    --ssh-opts) SSH_OPTS="$2"; shift 2;;
    --dry-run) DRY_RUN="$2"; shift 2;;

    --t7-only) T7_ONLY="$2"; shift 2;;

    -h|--help) usage; exit 0;;
    *) die "Unknown arg: $1";;
  esac
done

# -----------------------------
# Load env-file (local)
# -----------------------------

# Auto-pick env file if not provided: env/generated/<ap>_<band>.env
if [[ -z "${ENV_FILE:-}" ]]; then
  if [[ -n "${AP_NAME:-}" && -n "${BAND:-}" ]]; then
    ENV_FILE="$LOCAL_PROJ_ROOT/env/generated/${AP_NAME}_${BAND}.env"
  fi
fi

# If still empty, require explicit env-file (when ap/band not known from CLI)
[[ -n "${ENV_FILE:-}" ]] || die "No --env-file provided and auto-pick not possible. Provide --env-file or pass --ap and --band."

if [[ -n "${ENV_FILE:-}" ]]; then
  [[ -f "$ENV_FILE" ]] || die "env-file not found: $ENV_FILE"
  # shellcheck disable=SC1090
  set -a; source "$ENV_FILE"; set +a

  LOCAL_PROJ_ROOT="${LOCAL_PROJ_ROOT:-$LOCAL_PROJ_ROOT_DEFAULT}"
  SCENARIO="${SCENARIO:-${SCENARIO_DEFAULT:-single-ap}}"
  AP_NAME="${AP_NAME:-${AP_NAME_DEFAULT:-ap}}"
  BAND="${BAND:-5g}"
  POINT="${POINT:-near}"
  SERVER_IP="${SERVER_IP:-${IPERF_SERVER_IP:-${SERVER_HOST_IP:-${SERVER_IP_DEFAULT:-}}}}"
  IPERF_PORT="${IPERF_PORT:-${IPERF_PORT_DEFAULT:-5201}}"
  ERR_MODE="${ERR_MODE:-WARN}"
fi

# -----------------------------
# Validate prereqs
# -----------------------------
need_cmd awk; need_cmd sed; need_cmd grep; need_cmd cut; need_cmd sort; need_cmd date; need_cmd mkdir; need_cmd ssh; need_cmd tee
need_cmd python3
command -v timeout >/dev/null 2>&1 || true

[[ -n "${CLIENTS_FILE:-}" ]] || die "--clients-file is required"
[[ -f "$CLIENTS_FILE" ]] || die "clients file not found: $CLIENTS_FILE"
[[ -n "${SERVER_IP:-}" ]] || die "--server-ip is required"
[[ "$FAIRNESS_AGG" == "median" || "$FAIRNESS_AGG" == "mean" ]] || die "--fairness-agg must be median or mean"
[[ "$ERR_MODE" == "WARN" || "$ERR_MODE" == "FAIL" ]] || die "ERR_MODE must be WARN or FAIL"

# Enforce fairness-only settings (must match run_single_ap.sh flags)
# NOTE: your run_single_ap.sh expects:
#   --ping-baseline-count, --ping-load-seconds, --ping-load-to-server, --enable-udp-sweep
#   and for load mode: --load-mode (tcp|udp)
# We keep the rest at defaults and disable extra phases.
PING_BASELINE_COUNT="0"
PING_LOAD_SECONDS="0"
PING_LOAD_TO_SERVER="0"
ENABLE_UDP_SWEEP="0"
LOAD_MODE="tcp"
LOAD_UDP_RATE="0"

if [[ "$T7_ONLY" != "1" ]]; then
  # If user wants non-T7-only, they can override by env on remote or by editing collector;
  # this orchestrator stays fairness-focused.
  :
fi

# -----------------------------
# Group output directory (local)
# -----------------------------
if [[ -z "${GROUP_ID:-}" ]]; then
  GROUP_ID="mc_${AP_NAME}_${BAND}_${POINT}_$(ts_utc)"
fi

OUT_DIR="$LOCAL_PROJ_ROOT/result/multiclient/$SCENARIO/$AP_NAME/$BAND/$POINT/$GROUP_ID"
PER_CLIENT_DIR="$OUT_DIR/per_client"
mkdir -p "$PER_CLIENT_DIR"

ORCH_LOG="$OUT_DIR/orchestrator_log.txt"
MANIFEST_TSV="$OUT_DIR/clients_manifest.tsv"
FAIRNESS_SAMPLES="$OUT_DIR/fairness_samples.tsv"
FAIRNESS_SUMMARY="$OUT_DIR/fairness_summary.tsv"
MANIFEST_JSON="$OUT_DIR/manifest.json"

# Barrier start time (UTC epoch)
START_EPOCH="$(date -u +%s)"
START_EPOCH=$((START_EPOCH + START_DELAY_SECONDS))
START_ISO="$(python3 - <<PY
import datetime
print(datetime.datetime.utcfromtimestamp($START_EPOCH).isoformat()+"Z")
PY
)"

{
  echo "group_id=$GROUP_ID"
  echo "created_utc=$(iso_utc)"
  echo "local_proj_root=$LOCAL_PROJ_ROOT"
  echo "scenario=$SCENARIO ap=$AP_NAME band=$BAND point=$POINT"
  echo "server_ip=$SERVER_IP iperf_port=$IPERF_PORT"
  echo "scheduled_start_utc=$START_ISO epoch=$START_EPOCH"
  echo "t7_only=$T7_ONLY"
  echo "runs=$RUNS dur_tcp=$DUR_TCP parallel=$PARALLEL sleep_between_runs=$SLEEP_BETWEEN_RUNS"
  echo "fairness_metric=$FAIRNESS_METRIC fairness_agg=$FAIRNESS_AGG"
  echo "ssh_opts=$SSH_OPTS"
  echo "timeout_per_client=$TIMEOUT_PER_CLIENT continue_on_error=$CONTINUE_ON_ERROR dry_run=$DRY_RUN"
  echo "err_mode=$ERR_MODE"
  echo ""
} | tee "$ORCH_LOG" >/dev/null

echo -e "client_id\tssh_host\tiface\tssid\tap_ip\tband\tpoint\tbssid\tcollector_path\tproj_root" > "$MANIFEST_TSV"
echo -e "group_id\tclient_id\trun_dir\tvalid\tbps" > "$FAIRNESS_SAMPLES"
echo -e "group_id\tmetric\tagg\tclient_id\tvalid_runs\tx_bps" > "$FAIRNESS_SUMMARY"

# -----------------------------
# Load clients (TSV)
# -----------------------------
declare -a CLIENT_IDS SSH_HOSTS IFACES SSIDS APIPS BSSIDS COLLECTORS PROJROOTS

while IFS=$'\t' read -r client_id ssh_host iface ssid ap_ip band point bssid collector_path proj_root; do
  [[ -z "${client_id// }" ]] && continue
  [[ "${client_id:0:1}" == "#" ]] && continue

  # Skip header line if present
  if [[ "$client_id" == "client_id" && "$ssh_host" == "ssh_host" ]]; then
    continue
  fi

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

  echo -e "$client_id\t$ssh_host\t$iface\t$ssid\t$ap_ip\t$BAND\t$POINT\t$bssid\t$collector_path\t$proj_root" >> "$MANIFEST_TSV"
done < "$CLIENTS_FILE"

NCLIENTS="${#CLIENT_IDS[@]}"
[[ "$NCLIENTS" -ge 2 ]] || die "Need at least 2 clients for fairness (got $NCLIENTS)"

echo "clients=$NCLIENTS" | tee -a "$ORCH_LOG" >/dev/null
echo "" | tee -a "$ORCH_LOG" >/dev/null

# -----------------------------
# Remote command builder
# -----------------------------
remote_cmd_for_client(){
  local idx="$1"
  local client_id="${CLIENT_IDS[$idx]}"
  local iface="${IFACES[$idx]}"
  local ssid="${SSIDS[$idx]}"
  local ap_ip="${APIPS[$idx]}"
  local bssid="${BSSIDS[$idx]}"
  local collector="${COLLECTORS[$idx]}"
  local projroot="${PROJROOTS[$idx]}"

  local tag="${GROUP_ID}_${client_id}"

  # IMPORTANT: args must match run_single_ap.sh (your fixed version)
  local args=(
    --scenario "$SCENARIO"
    --ap "$AP_NAME"
    --band "$BAND"
    --point "$POINT"
    --ssid "$ssid"
    --iface "$iface"
    --ap-ip "$ap_ip"
    --server-ip "$SERVER_IP"
    --iperf-port "$IPERF_PORT"
    --tag "$tag"
    --runs "$RUNS"
    --dur-tcp "$DUR_TCP"
    --parallel "$PARALLEL"
    --sleep-between-runs "$SLEEP_BETWEEN_RUNS"
    --err-mode "$ERR_MODE"
  )

  # T7-only enforcement
  if [[ "$T7_ONLY" == "1" ]]; then
    args+=(
      --ping-baseline-count "$PING_BASELINE_COUNT"
      --ping-load-seconds "$PING_LOAD_SECONDS"
      --ping-load-to-server "$PING_LOAD_TO_SERVER"
      --enable-udp-sweep "$ENABLE_UDP_SWEEP"
      --load-mode "$LOAD_MODE"
      --load-udp-rate "$LOAD_UDP_RATE"
    )
  fi

  [[ -n "$bssid" ]] && args+=( --bssid "$bssid" )

  local args_joined=""
  printf -v args_joined "%q " "${args[@]}"

  cat <<EOF
set -euo pipefail
COLLECTOR="$collector"
PROJROOT="$projroot"
CID="$client_id"

if [[ ! -x "\$COLLECTOR" ]]; then
  echo "RESULT\t\$CID\tFAIL\tcollector_not_executable:\$COLLECTOR"
  exit 127
fi

mkdir -p "\$PROJROOT/result/multiclient_groups/$SCENARIO/$GROUP_ID" || true
{
  echo "group_id=$GROUP_ID"
  echo "client_id=\$CID"
  echo "scheduled_start_epoch=$START_EPOCH"
  echo "scheduled_start_utc=$START_ISO"
  echo "scenario=$SCENARIO ap=$AP_NAME band=$BAND point=$POINT"
  echo "t7_only=$T7_ONLY"
  echo "runs=$RUNS dur_tcp=$DUR_TCP parallel=$PARALLEL sleep_between_runs=$SLEEP_BETWEEN_RUNS"
  echo "collector=\$COLLECTOR"
  echo "projroot=\$PROJROOT"
} > "\$PROJROOT/result/multiclient_groups/$SCENARIO/$GROUP_ID/group_meta_\$CID.txt" 2>/dev/null || true

now=\$(date -u +%s)
if [[ \$now -lt $START_EPOCH ]]; then
  sleep \$(( $START_EPOCH - \$now ))
fi

"\$COLLECTOR" $args_joined
rc=\$?
echo "RESULT\t\$CID\tOK\texit=\$rc"
exit \$rc
EOF
}

# -----------------------------
# Launch remote collectors in parallel
# -----------------------------
pids=()
client_status=()
client_rcs=()

echo "Launching remote collectors (scheduled start: $START_ISO) ..." | tee -a "$ORCH_LOG" >/dev/null

# We launch in the same order as arrays.
for idx in $(seq 0 $((NCLIENTS-1))); do
  cid="${CLIENT_IDS[$idx]}"
  host="${SSH_HOSTS[$idx]}"
  stdout="$PER_CLIENT_DIR/${cid}_stdout.txt"
  stderr="$PER_CLIENT_DIR/${cid}_stderr.txt"
  result="$PER_CLIENT_DIR/${cid}_result.tsv"

  cmd_remote="$(remote_cmd_for_client "$idx")"

  if [[ "$DRY_RUN" == "1" ]]; then
    echo -e "$(iso_utc)\t$cid\t$host\tDRY_RUN" > "$result"
    client_status+=("DRY_RUN")
    client_rcs+=("0")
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
ok=0; fail=0

# Wait for same number of pids we started (DRY_RUN has none)
for i in "${!pids[@]}"; do
  pid="${pids[$i]}"
  # pid index corresponds to launch order among non-dry runs; we still map conservatively later.
  if wait "$pid"; then
    ok=$((ok+1))
  else
    fail=$((fail+1))
    overall_fail="1"
  fi
done

# Build per-client status by reading per-client result files (robust)
echo "" | tee -a "$ORCH_LOG" >/dev/null
echo "== CLIENT RESULTS ==" | tee -a "$ORCH_LOG" >/dev/null

client_status=()
client_rcs=()
for idx in $(seq 0 $((NCLIENTS-1))); do
  cid="${CLIENT_IDS[$idx]}"
  host="${SSH_HOSTS[$idx]}"
  result="$PER_CLIENT_DIR/${cid}_result.tsv"

  st="FAIL"; rc="999"
  if [[ -f "$result" ]]; then
    # last token like rc=0
    rc="$(awk -F'rc=' '{print $2}' "$result" 2>/dev/null | tail -n1 | tr -d '\r\n' || echo 999)"
    [[ "$rc" == "0" ]] && st="OK"
  else
    [[ "$DRY_RUN" == "1" ]] && st="DRY_RUN" && rc="0"
  fi

  client_status+=("$st")
  client_rcs+=("$rc")
  echo "client=$cid host=$host status=$st rc=$rc" | tee -a "$ORCH_LOG" >/dev/null
done

if [[ "$fail" -gt 0 && "$CONTINUE_ON_ERROR" != "1" ]]; then
  echo "Stopping due to continue_on_error=0" | tee -a "$ORCH_LOG" >/dev/null
  exit 2
fi

# -----------------------------
# Remote extraction: valid-only samples
# -----------------------------
remote_extract_samples(){
  cat <<'EOF'
set -euo pipefail
PROJROOT="__PROJROOT__"
SCENARIO="__SCENARIO__"
AP="__AP__"
BAND="__BAND__"
POINT="__POINT__"
TAG_PREFIX="__TAG_PREFIX__"

BASE="$PROJROOT/data/raw/$SCENARIO/$AP/$BAND/$POINT"
if [[ ! -d "$BASE" ]]; then
  exit 0
fi

# Find run dirs by scanning validity flags and matching tag prefix by folder name or meta tag.
find "$BASE" -type f -name "13_validity_flags.txt" 2>/dev/null | while read -r vf; do
  run_dir="${vf%/13_validity_flags.txt}"

  # Fast tag match by folder name
  if ! echo "$run_dir" | grep -Fq "$TAG_PREFIX"; then
    # Fallback: check meta file for tag
    if [[ -f "$run_dir/00_meta.txt" ]]; then
      if ! grep -q -E "^tag=${TAG_PREFIX}$" "$run_dir/00_meta.txt" 2>/dev/null; then
        continue
      fi
    else
      continue
    fi
  fi

  jf="$run_dir/06_iperf3_tcp_DL.json"
  [[ -s "$jf" ]] || continue

  valid="0"
  if grep -q "^run_valid=1" "$vf" 2>/dev/null; then
    valid="1"
  else
    # Conservative fallback if run_valid missing
    if grep -q "MISSING_OR_EMPTY" "$vf" 2>/dev/null; then valid="0"
    elif grep -q "MISMATCH" "$vf" 2>/dev/null; then valid="0"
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
  paths=(("end","sum_received","bits_per_second"),("end","sum","bits_per_second"),("end","sum_sent","bits_per_second"))
  for path in paths:
    cur=j
    ok=True
    for k in path:
      if isinstance(cur,dict) and k in cur: cur=cur[k]
      else: ok=False; break
    if ok and isinstance(cur,(int,float)):
      bps=float(cur); break
  if bps is not None:
    print(bps)
except Exception:
  pass
PY
)"
    else
      # Minimal fallback without python3: grep the first bits_per_second after sum_received (best-effort)
      bps="$(grep -n '"sum_received"' -A40 "$jf" 2>/dev/null | grep -m1 '"bits_per_second"' | grep -Eo '[0-9]+(\.[0-9]+)?' | head -n1 || true)"
    fi
  fi

  echo -e "$run_dir\t$valid\t${bps:-}"
done
EOF
}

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

  script="$(remote_extract_samples)"
  script="${script//__PROJROOT__/$projroot}"
  script="${script//__SCENARIO__/$SCENARIO}"
  script="${script//__AP__/$AP_NAME}"
  script="${script//__BAND__/$BAND}"
  script="${script//__POINT__/$POINT}"
  script="${script//__TAG_PREFIX__/${GROUP_ID}_${cid}}"

  set +e
  samples="$(ssh $SSH_OPTS "$host" "bash -lc $(printf "%q" "$script")" 2>/dev/null)"
  rc=$?
  set -e
  [[ $rc -eq 0 ]] || continue
  [[ -n "${samples// }" ]] || continue

  valid_bps_lines=""
  valid_count=0

  while IFS=$'\t' read -r run_dir valid bps; do
    [[ -n "${run_dir:-}" ]] || continue
    echo -e "$GROUP_ID\t$cid\t$run_dir\t$valid\t${bps:-}" >> "$FAIRNESS_SAMPLES"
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
      echo -e "$GROUP_ID\t$FAIRNESS_METRIC\t$FAIRNESS_AGG\t$cid\t$valid_count\t$x" >> "$FAIRNESS_SUMMARY"
    fi
  fi
done

# Jain's fairness index across clients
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

# -----------------------------
# Manifest JSON (local)
# -----------------------------
python3 - "$MANIFEST_JSON" <<PY
import json,datetime
m = {
  "group_id": "$GROUP_ID",
  "created_utc": datetime.datetime.utcnow().isoformat()+"Z",
  "local_proj_root": "$LOCAL_PROJ_ROOT",
  "scenario": "$SCENARIO",
  "ap": "$AP_NAME",
  "band": "$BAND",
  "point": "$POINT",
  "server_ip": "$SERVER_IP",
  "iperf_port": int("$IPERF_PORT"),
  "scheduled_start_utc": "$START_ISO",
  "scheduled_start_epoch": int("$START_EPOCH"),
  "t7_only": int("$T7_ONLY"),
  "runs_per_client": int("$RUNS"),
  "dur_tcp": int("$DUR_TCP"),
  "parallel": int("$PARALLEL"),
  "sleep_between_runs": float("$SLEEP_BETWEEN_RUNS"),
  "err_mode": "$ERR_MODE",
  "fairness_metric": "$FAIRNESS_METRIC",
  "fairness_agg": "$FAIRNESS_AGG",
  "clients_manifest_tsv": "$MANIFEST_TSV",
  "per_client_dir": "$PER_CLIENT_DIR",
  "fairness_samples_tsv": "$FAIRNESS_SAMPLES",
  "fairness_summary_tsv": "$FAIRNESS_SUMMARY",
  "jains_index": "$JAIN",
  "clients_total": int("$NCLIENTS"),
  "clients_with_valid_samples": int("$clients_with_data"),
}
open("$MANIFEST_JSON","w",encoding="utf-8").write(json.dumps(m, indent=2))
PY

# -----------------------------
# Final log
# -----------------------------
{
  echo ""
  echo "== FAIRNESS =="
  echo "metric=$FAIRNESS_METRIC agg=$FAIRNESS_AGG"
  echo "clients_total=$NCLIENTS"
  echo "clients_with_data=$clients_with_data"
  echo "jains_index=$JAIN"
  echo "samples_file=$FAIRNESS_SAMPLES"
  echo "summary_file=$FAIRNESS_SUMMARY"
  echo "manifest_json=$MANIFEST_JSON"
} | tee -a "$ORCH_LOG" >/dev/null

echo ""
echo "== DONE =="
echo "Group   : $GROUP_ID"
echo "Out dir : $OUT_DIR"
echo "Jain    : $JAIN"
echo "Samples : $FAIRNESS_SAMPLES"
echo "Summary : $FAIRNESS_SUMMARY"
echo "Log     : $ORCH_LOG"
echo "Manifest: $MANIFEST_JSON"

exit 0
