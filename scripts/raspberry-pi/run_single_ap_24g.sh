#!/usr/bin/env bash
set -euo pipefail

### ===== CONFIG =====
AP_SSID="RPI_AP_24"
IFACE="wlp0s20f3"
AP_IP="10.42.0.1"
SERVER_IP="192.168.100.46"

TAG="RPI_AP_24_24G_mid"
RUNS=10

PING_BASELINE_COUNT=100
DUR_TCP=60
PARALLEL=4

PING_LOAD_SECONDS=60
PING_LOAD_INTERVAL="0.05"   # 20Hz ping
SLEEP_BETWEEN_RUNS=15

OUT_ROOT="$HOME/runs"
### ==================

need_cmd(){ command -v "$1" >/dev/null 2>&1 || { echo "Missing: $1" >&2; exit 1; }; }
need_cmd iw; need_cmd nmcli; need_cmd ip; need_cmd ping; need_cmd iperf3; need_cmd uname; need_cmd date; need_cmd timeout

ts_utc(){ date -u +"%Y%m%dT%H%M%SZ"; }

echo "[*] Sanity checks..."
CUR_SSID="$(iw dev "$IFACE" link 2>/dev/null | awk -F': ' '/SSID:/{print $2; exit}')"
if [[ "${CUR_SSID:-}" != "$AP_SSID" ]]; then
  echo "ERROR: Not connected to SSID=$AP_SSID (current: ${CUR_SSID:-none})" >&2
  exit 2
fi

mkdir -p "$OUT_ROOT"

# Warmup quick checks
ping -c 3 "$AP_IP" >/dev/null
ping -c 3 "$SERVER_IP" >/dev/null || echo "WARN: server ping failed (ICMP may be blocked)."

for i in $(seq -w 1 "$RUNS"); do
  RUN_ID="${TAG}_r${i}_$(ts_utc)"
  RUN_DIR="$OUT_ROOT/$RUN_ID"
  mkdir -p "$RUN_DIR"

  echo "========== $RUN_ID =========="

  # 00 meta
  {
    echo "run_id=$RUN_ID"
    echo "ts_utc=$(date -u --iso-8601=seconds)"
    echo "ap_ssid=$AP_SSID"
    echo "iface=$IFACE"
    echo "ap_ip=$AP_IP"
    echo "server_ip=$SERVER_IP"
    echo "dur_tcp=$DUR_TCP"
    echo "parallel=$PARALLEL"
    uname -a
  } > "$RUN_DIR/00_meta.txt"

  # 01 versions
  {
    echo "iperf3_version:"; iperf3 --version | head -n 2
    echo; echo "nmcli_version:"; nmcli --version || true
    echo; echo "iw_version:"; iw --version 2>/dev/null || true
  } > "$RUN_DIR/01_versions.txt" 2>&1 || true

  # 02 regdomain
  iw reg get > "$RUN_DIR/02_iw_reg_get.txt" 2>&1 || true

  # 03 link before
  {
    echo "ip -4 addr show $IFACE"; ip -4 addr show "$IFACE"
    echo; echo "iw dev $IFACE link"; iw dev "$IFACE" link
  } > "$RUN_DIR/03_link_before.txt" 2>&1 || true
  iw dev "$IFACE" station dump > "$RUN_DIR/04_station_before.txt" 2>&1 || true

  # 05 ping baseline to server
  ping -c "$PING_BASELINE_COUNT" "$SERVER_IP" > "$RUN_DIR/05_ping_baseline.txt" 2>&1 || true

  # 06 TCP DL (server->client) using -R
  iperf3 -c "$SERVER_IP" -R -t "$DUR_TCP" -P "$PARALLEL" \
    > "$RUN_DIR/06_iperf3_tcp_DL.txt" 2> "$RUN_DIR/06_iperf3_tcp_DL_err.txt" || true

  # 07 TCP UL (client->server)
  iperf3 -c "$SERVER_IP" -t "$DUR_TCP" -P "$PARALLEL" \
    > "$RUN_DIR/07_iperf3_tcp_UL.txt" 2> "$RUN_DIR/07_iperf3_tcp_UL_err.txt" || true

  # 08 under-load iperf in background + 09 ping under load to AP
  (
    iperf3 -c "$SERVER_IP" -t "$PING_LOAD_SECONDS" -P "$PARALLEL" \
      > "$RUN_DIR/08_iperf3_under_load.txt" 2> "$RUN_DIR/08_iperf3_under_load_err.txt" || true
  ) &
  BG=$!

  timeout "${PING_LOAD_SECONDS}s" ping -i "$PING_LOAD_INTERVAL" "$AP_IP" \
    > "$RUN_DIR/09_ping_under_load_to_AP.txt" 2>&1 || true

  wait "$BG" || true

  # 10 link after
  iw dev "$IFACE" link > "$RUN_DIR/10_link_after.txt" 2>&1 || true
  iw dev "$IFACE" station dump > "$RUN_DIR/11_station_after.txt" 2>&1 || true

  echo "[*] Saved -> $RUN_DIR"
  sleep "$SLEEP_BETWEEN_RUNS"
done

echo "Done. Output: $OUT_ROOT"

