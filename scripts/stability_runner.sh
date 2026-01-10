#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# stability_runner.sh  (thesis-grade long-run stability runner)
# ============================================================
# Purpose (T8: Stability):
#   Long-duration (1–6+ hours) stability experiment for fixed AP/band/point,
#   collecting chunked time-series artifacts suitable for thesis-level analysis.
#
# Core thesis-grade properties:
#   - Chunked iperf runs (recoverable, manageable files)
#   - Continuous-ish RTT time series (ping -D) to server over entire run
#   - Optional RTT under load during each chunk (ping to AP and/or server), truly concurrent
#   - Periodic PHY/MAC snapshots (iw link + station dump)
#   - Event log (disconnect/SSID mismatch/BSSID mismatch/iperf anomalies)
#   - Machine-readable QC per chunk: chunk_valid=0|1 + reasons
#
# Output directory (aligned with collector/campaign convention used earlier):
#   <proj>/data/raw/<scenario>/<ap>/<point>/<band>/<RUN_ID>/
#
# Layout:
#   00_meta.txt
#   01_versions.txt
#   02_iw_reg_get.txt
#   03_link_start.txt
#   04_station_start.txt
#   timeseries/
#     rtt_server_ping.txt
#     chunk_index.tsv
#     chunks/chunk_0001/...
#   90_event_log.txt
#   99_summary.txt
#
# Dependencies: iw, ping, iperf3, ip, date, awk, grep, find, sort
# ============================================================

# ---------------- defaults ----------------
SCENARIO="single-ap"
AP_NAME="ap"
BAND="5g"
POINT="near"

AP_SSID=""
AP_BSSID=""                 # optional lock
IFACE="wlp0s20f3"

AP_IP=""
SERVER_IP=""
IPERF_PORT="5201"

TAG="STABILITY"

TOTAL_SECONDS=$((2*60*60))  # 2h
CHUNK_SECONDS=120           # 60–300 typical
GAP_SECONDS=5               # cooldown between chunks

MODE="tcp"                  # tcp|udp
PARALLEL=4                  # tcp streams per chunk
UDP_RATE="0"                # udp only, e.g. 300M

# continuous RTT stream (baseline E2E)
PING_BG_INTERVAL="1"        # seconds
PING_ECHO_TIMEOUT="1"       # per-echo timeout (-W)

# under-load RTT during each chunk (concurrent with iperf)
PING_LOAD_INTERVAL="0.2"    # seconds
PING_LOAD_TO_SERVER="1"
PING_TO_AP_DURING_CHUNK="1"

# snapshots and checks
SNAPSHOT_EVERY_CHUNKS=1
CHECK_SSID_EVERY_CHUNKS=1

# safety / behavior
ERR_MODE="WARN"             # WARN|FAIL
DRY_RUN="0"
# -----------------------------------------

usage(){
  cat <<EOF
Usage:
  $0 --ssid <SSID> --iface <iface> --ap-ip <AP_mgmt_ip> --server-ip <server_ip> [options]

Scenario:
  --scenario <name> --ap <ap_name> --band <band> --point <point>
  --bssid <BSSID> (optional lock)
  --iperf-port <port>

Duration:
  --total-seconds <sec>        default: $TOTAL_SECONDS
  --chunk-seconds <sec>        default: $CHUNK_SECONDS
  --gap-seconds <sec>          default: $GAP_SECONDS

Mode:
  --mode <tcp|udp>             default: $MODE
  --parallel <P>               default: $PARALLEL   (tcp)
  --udp-rate <rate>            default: $UDP_RATE   (udp)

Pings:
  --ping-bg-interval <sec>     default: $PING_BG_INTERVAL
  --ping-echo-timeout <sec>    default: $PING_ECHO_TIMEOUT
  --ping-load-interval <sec>   default: $PING_LOAD_INTERVAL
  --ping-load-to-server <0|1>  default: $PING_LOAD_TO_SERVER
  --ping-to-ap <0|1>           default: $PING_TO_AP_DURING_CHUNK

Other:
  --tag <TAG>
  --err-mode <WARN|FAIL>
  --dry-run <0|1>

EOF
}

need_cmd(){ command -v "$1" >/dev/null 2>&1 || { echo "Missing: $1" >&2; exit 1; }; }
need_cmd iw; need_cmd ping; need_cmd iperf3; need_cmd ip; need_cmd date; need_cmd awk; need_cmd sed; need_cmd grep; need_cmd mkdir; need_cmd find; need_cmd sort; need_cmd id
command -v nmcli >/dev/null 2>&1 || true
command -v timeout >/dev/null 2>&1 || true

die(){ echo "ERROR: $*" >&2; exit 2; }

fail_or_warn(){
  local msg="$1"
  if [[ "${ERR_MODE^^}" == "FAIL" ]]; then
    echo "ERROR: $msg" >&2
    exit 2
  else
    echo "WARN : $msg" >&2
  fi
}

ts_utc(){ date -u +"%Y%m%dT%H%M%SZ"; }
iso_utc(){ date -u --iso-8601=seconds; }

clamp_ping_interval(){
  local requested="$1"
  local effective="$requested"
  if [[ "$(id -u)" -ne 0 ]]; then
    if awk "BEGIN{exit !($requested < 0.2)}"; then
      effective="0.2"
    fi
  fi
  echo "$effective"
}

json_valid(){
  local f="$1"
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$f" <<'PY'
import json,sys
p=sys.argv[1]
try:
    with open(p,'r',encoding='utf-8',errors='replace') as fp:
        json.load(fp)
    sys.exit(0)
except Exception:
    sys.exit(1)
PY
    return $?
  fi
  grep -q '"end"' "$f" 2>/dev/null
}

ping_summary_present(){
  local f="$1"
  grep -q "packets transmitted" "$f" 2>/dev/null && grep -q "packet loss" "$f" 2>/dev/null
}
ping_rtt_present(){
  local f="$1"
  grep -q "rtt min/avg/max/mdev" "$f" 2>/dev/null || grep -q "round-trip" "$f" 2>/dev/null
}

log_event(){
  local event="$1" msg="$2"
  echo -e "$(iso_utc)\t$event\t$msg" >> "$EVENT_LOG"
}

extract_ssid_from_iwlink(){
  awk -F': ' '/SSID:/{print $2; exit}'
}

# ---------------- parse args ----------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --scenario) SCENARIO="$2"; shift 2;;
    --ap) AP_NAME="$2"; shift 2;;
    --band) BAND="$2"; shift 2;;
    --point) POINT="$2"; shift 2;;

    --ssid) AP_SSID="$2"; shift 2;;
    --bssid) AP_BSSID="$2"; shift 2;;
    --iface) IFACE="$2"; shift 2;;
    --ap-ip) AP_IP="$2"; shift 2;;
    --server-ip) SERVER_IP="$2"; shift 2;;
    --iperf-port) IPERF_PORT="$2"; shift 2;;

    --tag) TAG="$2"; shift 2;;

    --total-seconds) TOTAL_SECONDS="$2"; shift 2;;
    --chunk-seconds) CHUNK_SECONDS="$2"; shift 2;;
    --gap-seconds) GAP_SECONDS="$2"; shift 2;;

    --mode) MODE="$2"; shift 2;;
    --parallel) PARALLEL="$2"; shift 2;;
    --udp-rate) UDP_RATE="$2"; shift 2;;

    --ping-bg-interval) PING_BG_INTERVAL="$2"; shift 2;;
    --ping-echo-timeout) PING_ECHO_TIMEOUT="$2"; shift 2;;
    --ping-load-interval) PING_LOAD_INTERVAL="$2"; shift 2;;
    --ping-load-to-server) PING_LOAD_TO_SERVER="$2"; shift 2;;
    --ping-to-ap) PING_TO_AP_DURING_CHUNK="$2"; shift 2;;

    --err-mode) ERR_MODE="$2"; shift 2;;
    --dry-run) DRY_RUN="$2"; shift 2;;

    -h|--help) usage; exit 0;;
    *) die "Unknown arg: $1";;
  esac
done

# ---------------- validate ----------------
[[ -n "$AP_SSID" ]] || die "Missing --ssid"
[[ -n "$AP_IP" ]] || die "Missing --ap-ip"
[[ -n "$SERVER_IP" ]] || die "Missing --server-ip"
MODE="${MODE,,}"
[[ "$MODE" == "tcp" || "$MODE" == "udp" ]] || die "--mode must be tcp|udp"
if [[ "$MODE" == "udp" && ( -z "$UDP_RATE" || "$UDP_RATE" == "0" ) ]]; then
  die "--udp-rate is required when --mode udp"
fi

PING_LOAD_INTERVAL_EFFECTIVE="$(clamp_ping_interval "$PING_LOAD_INTERVAL")"
PING_BG_INTERVAL_EFFECTIVE="$(clamp_ping_interval "$PING_BG_INTERVAL")"
if [[ "$PING_LOAD_INTERVAL_EFFECTIVE" != "$PING_LOAD_INTERVAL" ]]; then
  fail_or_warn "ping-load-interval $PING_LOAD_INTERVAL clamped to $PING_LOAD_INTERVAL_EFFECTIVE (need root for <0.2s)"
fi
if [[ "$PING_BG_INTERVAL_EFFECTIVE" != "$PING_BG_INTERVAL" ]]; then
  fail_or_warn "ping-bg-interval $PING_BG_INTERVAL clamped to $PING_BG_INTERVAL_EFFECTIVE (need root for <0.2s)"
fi

# ---------------- output dirs ----------------
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"

# aligned ordering: <ap>/<point>/<band>
BASE_OUT="$PROJ_ROOT/data/raw/$SCENARIO/$AP_NAME/$POINT/$BAND"
RUN_ID="STAB_${TAG}_$(ts_utc)"
RUN_DIR="$BASE_OUT/$RUN_ID"
TS_DIR="$RUN_DIR/timeseries"
CH_DIR="$TS_DIR/chunks"

mkdir -p "$CH_DIR"
EVENT_LOG="$RUN_DIR/90_event_log.txt"
SUMMARY="$RUN_DIR/99_summary.txt"
CHUNK_INDEX="$TS_DIR/chunk_index.tsv"

# ---------------- sanity check connection ----------------
CUR_INFO="$(iw dev "$IFACE" link 2>/dev/null || true)"
CUR_SSID="$(awk -F': ' '/SSID:/{print $2; exit}' <<<"$CUR_INFO" || true)"
CUR_BSSID="$(awk '/Connected to/{print $3; exit}' <<<"$CUR_INFO" || true)"

if [[ "${CUR_SSID:-}" != "$AP_SSID" ]]; then
  die "Not connected to SSID=$AP_SSID (current: ${CUR_SSID:-none})"
fi
if [[ -n "$AP_BSSID" && "${CUR_BSSID,,}" != "${AP_BSSID,,}" ]]; then
  die "Connected BSSID mismatch (current: ${CUR_BSSID:-none}, expected: $AP_BSSID)"
fi

ping -c 2 -W "$PING_ECHO_TIMEOUT" "$AP_IP" >/dev/null 2>&1 || fail_or_warn "AP ping failed (ICMP blocked?)"
ping -c 2 -W "$PING_ECHO_TIMEOUT" "$SERVER_IP" >/dev/null 2>&1 || fail_or_warn "Server ping failed (ICMP blocked?)"
iw dev "$IFACE" set power_save off 2>/dev/null || true

# ---------------- write run meta ----------------
{
  echo "run_id=$RUN_ID"
  echo "created_utc=$(iso_utc)"
  echo "git_commit=$(git -C "$PROJ_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
  echo "scenario=$SCENARIO ap=$AP_NAME band=$BAND point=$POINT"
  echo "ssid=$AP_SSID bssid_expected=$AP_BSSID iface=$IFACE"
  echo "ap_ip=$AP_IP server_ip=$SERVER_IP iperf_port=$IPERF_PORT"
  echo "total_seconds=$TOTAL_SECONDS chunk_seconds=$CHUNK_SECONDS gap_seconds=$GAP_SECONDS"
  echo "mode=$MODE parallel=$PARALLEL udp_rate=$UDP_RATE"
  echo "ping_bg_interval_requested=$PING_BG_INTERVAL ping_bg_interval_effective=$PING_BG_INTERVAL_EFFECTIVE"
  echo "ping_load_interval_requested=$PING_LOAD_INTERVAL ping_load_interval_effective=$PING_LOAD_INTERVAL_EFFECTIVE"
  echo "ping_echo_timeout=$PING_ECHO_TIMEOUT"
  echo "ping_load_to_server=$PING_LOAD_TO_SERVER ping_to_ap=$PING_TO_AP_DURING_CHUNK"
  echo "snapshot_every_chunks=$SNAPSHOT_EVERY_CHUNKS check_ssid_every_chunks=$CHECK_SSID_EVERY_CHUNKS"
  uname -a
} > "$RUN_DIR/00_meta.txt" 2>&1

{
  echo "iperf3_version:"; iperf3 --version | head -n 3
  echo; echo "iw_version:"; iw --version 2>/dev/null || true
  if command -v nmcli >/dev/null 2>&1; then
    echo; echo "nmcli_version:"; nmcli --version || true
  fi
} > "$RUN_DIR/01_versions.txt" 2>&1 || true

iw reg get > "$RUN_DIR/02_iw_reg_get.txt" 2>&1 || true

{
  echo "ip -4 addr show $IFACE"; ip -4 addr show "$IFACE"
  echo; echo "iw dev $IFACE info"; iw dev "$IFACE" info
  echo; echo "iw dev $IFACE link"; iw dev "$IFACE" link
} > "$RUN_DIR/03_link_start.txt" 2>&1 || true
iw dev "$IFACE" station dump > "$RUN_DIR/04_station_start.txt" 2>&1 || true

{
  echo -e "created_utc\t$(iso_utc)"
  echo -e "note\tevents include disconnect/ssid_mismatch/bssid_mismatch/chunk_invalid"
} > "$EVENT_LOG"

echo -e "chunk\tchunk_start_utc\tchunk_end_utc\tiperf_json\tping_ap\tping_server\tchunk_valid\tvalid_reasons" > "$CHUNK_INDEX"

# ---------------- background ping to server (entire run) ----------------
mkdir -p "$TS_DIR"
BG_PING_FILE="$TS_DIR/rtt_server_ping.txt"
BG_PING_PID=""

if [[ "$DRY_RUN" == "1" ]]; then
  echo "DRY_RUN: would start background ping -> $BG_PING_FILE"
else
  ( ping -D -i "$PING_BG_INTERVAL_EFFECTIVE" -W "$PING_ECHO_TIMEOUT" -w "$TOTAL_SECONDS" "$SERVER_IP" \
      > "$BG_PING_FILE" 2>&1 || true ) &
  BG_PING_PID=$!
fi

# ---------------- chunk loop ----------------
start_epoch="$(date -u +%s)"
end_epoch=$((start_epoch + TOTAL_SECONDS))

chunk_idx=0
chunks_valid=0
chunks_invalid=0

# QC for a chunk directory
qc_chunk(){
  local cdir="$1"
  local reasons=()
  local valid="1"

  if [[ ! -s "$cdir/iperf.json" ]]; then
    reasons+=("iperf_missing")
    valid="0"
  else
    if json_valid "$cdir/iperf.json"; then
      : # ok
    else
      reasons+=("iperf_json_invalid")
      valid="0"
    fi
  fi

  # ping during chunk (if enabled)
  if [[ "$PING_TO_AP_DURING_CHUNK" == "1" ]]; then
    if [[ -s "$cdir/ping_under_load_to_AP.txt" ]]; then
      ping_summary_present "$cdir/ping_under_load_to_AP.txt" || { reasons+=("ping_ap_no_summary"); valid="0"; }
      ping_rtt_present "$cdir/ping_under_load_to_AP.txt"     || { reasons+=("ping_ap_no_rtt"); valid="0"; }
    else
      reasons+=("ping_ap_missing")
      valid="0"
    fi
  fi

  if [[ "$PING_LOAD_TO_SERVER" == "1" ]]; then
    if [[ -s "$cdir/ping_under_load_to_server.txt" ]]; then
      ping_summary_present "$cdir/ping_under_load_to_server.txt" || { reasons+=("ping_srv_no_summary"); valid="0"; }
      ping_rtt_present "$cdir/ping_under_load_to_server.txt"     || { reasons+=("ping_srv_no_rtt"); valid="0"; }
    else
      reasons+=("ping_srv_missing")
      valid="0"
    fi
  fi

  # connectivity check based on iw link outputs if present
  if [[ -s "$cdir/link_after.txt" ]]; then
    if grep -q "Not connected" "$cdir/link_after.txt" 2>/dev/null; then
      reasons+=("wifi_disconnected")
      valid="0"
    fi
  fi

  local reason_str="OK"
  if [[ "${#reasons[@]}" -gt 0 ]]; then
    reason_str="$(IFS=,; echo "${reasons[*]}")"
  fi
  echo "$valid|$reason_str"
}

echo
echo "== STABILITY RUN =="
echo "Run dir    : $RUN_DIR"
echo "Total (s)  : $TOTAL_SECONDS"
echo "Chunk (s)  : $CHUNK_SECONDS"
echo "Mode       : $MODE"
echo "Start UTC  : $(iso_utc)"
echo

while true; do
  now="$(date -u +%s)"
  [[ "$now" -lt "$end_epoch" ]] || break

  chunk_idx=$((chunk_idx+1))
  chunk_name="$(printf "chunk_%04d" "$chunk_idx")"
  cdir="$CH_DIR/$chunk_name"
  mkdir -p "$cdir"

  chunk_start_utc="$(iso_utc)"

  {
    echo "chunk=$chunk_name"
    echo "chunk_start_utc=$chunk_start_utc"
    echo "epoch_start=$now"
    echo "seconds_remaining=$((end_epoch - now))"
  } > "$cdir/meta.txt" 2>&1

  # SSID/BSSID check
  if [[ "$CHECK_SSID_EVERY_CHUNKS" == "1" ]]; then
    cur="$(iw dev "$IFACE" link 2>/dev/null || true)"
    ssid_now="$(extract_ssid_from_iwlink <<<"$cur" || true)"
    bssid_now="$(awk '/Connected to/{print $3; exit}' <<<"$cur" || true)"

    if [[ -z "${ssid_now:-}" ]]; then
      log_event "disconnect" "iw_link_empty"
      fail_or_warn "Wi-Fi disconnected during stability run"
    fi
    if [[ "${ssid_now:-}" != "$AP_SSID" ]]; then
      log_event "ssid_mismatch" "expected=$AP_SSID got=${ssid_now:-none}"
      fail_or_warn "SSID mismatch detected during stability run"
    fi
    if [[ -n "$AP_BSSID" && "${bssid_now,,}" != "${AP_BSSID,,}" ]]; then
      log_event "bssid_mismatch" "expected=$AP_BSSID got=${bssid_now:-none}"
      fail_or_warn "BSSID mismatch detected during stability run"
    fi
  fi

  # snapshots before
  if [[ "$SNAPSHOT_EVERY_CHUNKS" == "1" ]]; then
    ( iw dev "$IFACE" link > "$cdir/link_before.txt" 2>&1 || true )
    ( iw dev "$IFACE" station dump > "$cdir/station_before.txt" 2>&1 || true )
  fi

  # Run iperf + ping(s) concurrently for CHUNK_SECONDS
  iperf_pid=""
  ping_ap_pid=""
  ping_srv_pid=""

  if [[ "$DRY_RUN" == "1" ]]; then
    echo "DRY_RUN: would run chunk $chunk_name in $cdir"
    : > "$cdir/iperf.json"
    : > "$cdir/iperf_err.txt"
    [[ "$PING_TO_AP_DURING_CHUNK" == "1" ]] && : > "$cdir/ping_under_load_to_AP.txt"
    [[ "$PING_LOAD_TO_SERVER" == "1" ]] && : > "$cdir/ping_under_load_to_server.txt"
  else
    # iperf (guarded by timeout if available)
    if [[ "$MODE" == "tcp" ]]; then
      (
        if command -v timeout >/dev/null 2>&1; then
          timeout $((CHUNK_SECONDS + 10)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$CHUNK_SECONDS" -P "$PARALLEL" -J \
            > "$cdir/iperf.json" 2> "$cdir/iperf_err.txt" || true
        else
          iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -t "$CHUNK_SECONDS" -P "$PARALLEL" -J \
            > "$cdir/iperf.json" 2> "$cdir/iperf_err.txt" || true
        fi
      ) &
    else
      (
        if command -v timeout >/dev/null 2>&1; then
          timeout $((CHUNK_SECONDS + 10)) iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$UDP_RATE" -t "$CHUNK_SECONDS" -J \
            > "$cdir/iperf.json" 2> "$cdir/iperf_err.txt" || true
        else
          iperf3 -c "$SERVER_IP" -p "$IPERF_PORT" -u -b "$UDP_RATE" -t "$CHUNK_SECONDS" -J \
            > "$cdir/iperf.json" 2> "$cdir/iperf_err.txt" || true
        fi
      ) &
    fi
    iperf_pid=$!

    # ping to AP (background)
    if [[ "$PING_TO_AP_DURING_CHUNK" == "1" ]]; then
      (
        if command -v timeout >/dev/null 2>&1; then
          timeout $((CHUNK_SECONDS + 10)) ping -D -i "$PING_LOAD_INTERVAL_EFFECTIVE" -W "$PING_ECHO_TIMEOUT" -w "$CHUNK_SECONDS" "$AP_IP" \
            > "$cdir/ping_under_load_to_AP.txt" 2>&1 || true
        else
          ping -D -i "$PING_LOAD_INTERVAL_EFFECTIVE" -W "$PING_ECHO_TIMEOUT" -w "$CHUNK_SECONDS" "$AP_IP" \
            > "$cdir/ping_under_load_to_AP.txt" 2>&1 || true
        fi
      ) &
      ping_ap_pid=$!
    fi

    # ping to server during chunk (background)
    if [[ "$PING_LOAD_TO_SERVER" == "1" ]]; then
      (
        if command -v timeout >/dev/null 2>&1; then
          timeout $((CHUNK_SECONDS + 10)) ping -D -i "$PING_LOAD_INTERVAL_EFFECTIVE" -W "$PING_ECHO_TIMEOUT" -w "$CHUNK_SECONDS" "$SERVER_IP" \
            > "$cdir/ping_under_load_to_server.txt" 2>&1 || true
        else
          ping -D -i "$PING_LOAD_INTERVAL_EFFECTIVE" -W "$PING_ECHO_TIMEOUT" -w "$CHUNK_SECONDS" "$SERVER_IP" \
            > "$cdir/ping_under_load_to_server.txt" 2>&1 || true
        fi
      ) &
      ping_srv_pid=$!
    fi

    # wait all
    wait "$iperf_pid" 2>/dev/null || true
    [[ -n "${ping_ap_pid:-}" ]] && wait "$ping_ap_pid" 2>/dev/null || true
    [[ -n "${ping_srv_pid:-}" ]] && wait "$ping_srv_pid" 2>/dev/null || true
  fi

  # snapshots after
  if [[ "$SNAPSHOT_EVERY_CHUNKS" == "1" ]]; then
    ( iw dev "$IFACE" link > "$cdir/link_after.txt" 2>&1 || true )
    ( iw dev "$IFACE" station dump > "$cdir/station_after.txt" 2>&1 || true )
  fi

  # QC
  qc_out="$(qc_chunk "$cdir")"
  chunk_valid="${qc_out%%|*}"
  reasons="${qc_out#*|}"

  {
    echo "chunk=$chunk_name"
    echo "chunk_valid=$chunk_valid"
    echo "reasons=$reasons"
    [[ -s "$cdir/iperf_err.txt" ]] && echo "iperf_err_nonempty=1" || echo "iperf_err_nonempty=0"
  } > "$cdir/qc_flags.txt"

  chunk_end_utc="$(iso_utc)"

  echo -e "$chunk_name\t$chunk_start_utc\t$chunk_end_utc\t$cdir/iperf.json\t$cdir/ping_under_load_to_AP.txt\t$cdir/ping_under_load_to_server.txt\t$chunk_valid\t$reasons" \
    >> "$CHUNK_INDEX"

  if [[ "$chunk_valid" == "1" ]]; then
    chunks_valid=$((chunks_valid+1))
    echo "[$chunk_name] valid=1"
  else
    chunks_invalid=$((chunks_invalid+1))
    log_event "chunk_invalid" "$chunk_name reasons=$reasons"
    echo "[$chunk_name] valid=0 reasons=$reasons"
  fi

  sleep "$GAP_SECONDS"
done

# ---------------- teardown background ping ----------------
if [[ -n "${BG_PING_PID:-}" ]]; then
  wait "$BG_PING_PID" 2>/dev/null || true
fi

# ---------------- write summary ----------------
{
  echo "run_id=$RUN_ID"
  echo "finished_utc=$(iso_utc)"
  echo "total_seconds=$TOTAL_SECONDS"
  echo "chunk_seconds=$CHUNK_SECONDS"
  echo "chunks_total=$chunk_idx"
  echo "chunks_valid=$chunks_valid"
  echo "chunks_invalid=$chunks_invalid"
  echo "background_ping_file=$BG_PING_FILE"
  echo "chunk_index=$CHUNK_INDEX"
  echo "event_log=$EVENT_LOG"
} > "$SUMMARY"

echo
echo "== DONE =="
echo "Run ID       : $RUN_ID"
echo "Run dir      : $RUN_DIR"
echo "Chunks       : total=$chunk_idx valid=$chunks_valid invalid=$chunks_invalid"
echo "Ping TS      : $BG_PING_FILE"
echo "Chunk index  : $CHUNK_INDEX"
echo "Events       : $EVENT_LOG"
echo "Summary      : $SUMMARY"
