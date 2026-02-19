#!/usr/bin/env bash
set -euo pipefail

# ------------------------------------------------------------
# run_test_receive.sh (parallel + CLI summary)
# Quick sanity test for 3 scenarios × 3 bands × 3 distances
# - Uses ~70% CPU cores in parallel
# - Prints a detailed table + aggregated summary (no need to open CSVs)
# - Parses last CSV row using header-based column indices (robust)
# ------------------------------------------------------------

TER_SIM_DIR="/home/lord/ter-sim"
NS3_DIR="/home/lord/ns-3-dev"

# Scenario program names in ns-3 scratch (adjust if your names differ)
PROG_TCP_DL="scratch/ter_tcp_dl"
PROG_TCP_UL="scratch/ter_tcp_ul"
PROG_UDP="scratch/ter_udp"

# Quick-run settings
SIM_TIME="12"     # seconds
WARMUP="2"        # seconds
LOG_STEP="1"      # seconds
APP_START="2"     # seconds

UDP_LOAD="20"     # Mbps (sanity)
PKT_SIZE="1200"   # bytes
PORT="5001"

SEED="1"
LOSS_EXP="3.0"
TX_PWR="20"
WIFI_MGR="ns3::AarfWifiManager"

declare -A DIST_M
DIST_M["near"]="3"
DIST_M["mid"]="8"
DIST_M["far"]="15"

BANDS=("2.4" "5" "6")
DISTS=("near" "mid" "far")
SCENS=("tcp_dl" "tcp_ul" "udp")

OUT_DIR="${TER_SIM_DIR}/results/test_receive"
mkdir -p "$OUT_DIR"

# -----------------------------
# Parallelism: ~70% of CPU
# -----------------------------
CPU_TOTAL="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
WORKERS="$(( (CPU_TOTAL * 70 + 99) / 100 ))"   # ceil(0.7*CPU)
if [[ "$WORKERS" -lt 1 ]]; then WORKERS=1; fi

# Basic checks
if [[ ! -d "$NS3_DIR" ]]; then
  echo "ERROR: NS3_DIR not found: $NS3_DIR"
  exit 1
fi

# -----------------------------
# Simple semaphore (no deps)
# -----------------------------
sem_init () {
  local n="$1"
  mkfifo /tmp/ter_sem_$$
  exec 9<>/tmp/ter_sem_$$
  rm -f /tmp/ter_sem_$$
  for ((i=0; i<n; i++)); do
    printf '.' >&9
  done
}
sem_acquire () { read -r -n1 <&9; }
sem_release () { printf '.' >&9; }
sem_close () { exec 9>&- 9<&- || true; }

# -----------------------------
# Robust CSV parsing by header
# -----------------------------
# Output fields:
# scenario band dist dist_m tx rx rx_pct thr delay loss status out_csv err_log
parse_last_row () {
  local csv_path="$1"

  awk -F',' '
    function idx(name,   i) {
      for (i=1; i<=NF; i++) if ($i==name) return i
      return 0
    }

    NR==1 {
      # header indices (support both delay_ms and rtt_ms)
      i_thr   = idx("throughput_mbps")
      i_tx    = idx("tx_packets")
      i_rx    = idx("rx_packets")
      i_loss  = idx("loss_pct")
      i_delay = idx("delay_ms")
      if (i_delay==0) i_delay = idx("rtt_ms")
      next
    }

    NR>1 { last=$0 }

    END {
      if (last=="") { print "__NO_DATA__"; exit }
      split(last, a, ",")

      thr   = (i_thr   ? a[i_thr]   : "nan")
      tx    = (i_tx    ? a[i_tx]    : "0")
      rx    = (i_rx    ? a[i_rx]    : "0")
      loss  = (i_loss  ? a[i_loss]  : "nan")
      delay = (i_delay ? a[i_delay] : "nan")

      # rx%
      if (tx+0 > 0) { rxpct = sprintf("%.2f", 100.0*(rx+0)/(tx+0)) } else { rxpct="nan" }

      printf("%s %s %s %s %s\n", tx, rx, rxpct, thr, delay " " loss)
    }
  ' "$csv_path"
}

# -----------------------------
# One job: run and extract stats
# Each job writes a single TSV line to RESULTS_TSV
# -----------------------------
RESULTS_TSV="$(mktemp /tmp/ter_test_receive_results_XXXXXX.tsv)"
cleanup () {
  rm -f "$RESULTS_TSV" 2>/dev/null || true
  sem_close || true
}
trap cleanup EXIT

run_one () {
  local scenario="$1"
  local band="$2"
  local dist="$3"
  local dist_m="${DIST_M[$dist]}"

  local ts out_csv err_log prog extra_args cmd_str

  ts="$(date +%Y%m%d_%H%M%S)"
  out_csv="${OUT_DIR}/${scenario}_band${band}_dist${dist}_seed${SEED}_${ts}.csv"
  err_log="${out_csv%.csv}.err"

  case "$scenario" in
    tcp_dl) prog="$PROG_TCP_DL"; extra_args="";;
    tcp_ul) prog="$PROG_TCP_UL"; extra_args="";;
    udp)    prog="$PROG_UDP"; extra_args="--offeredLoad=${UDP_LOAD} --packetSize=${PKT_SIZE}";;
    *) echo "ERROR: unknown scenario: $scenario" >&2; return 2;;
  esac

  cmd_str="${prog} --scenario=${scenario} --band=${band} --distance=${dist} --distanceMeters=${dist_m} \
--seed=${SEED} --simTime=${SIM_TIME} --warmup=${WARMUP} --logStep=${LOG_STEP} --appStart=${APP_START} \
--lossExp=${LOSS_EXP} --txPowerDbm=${TX_PWR} --wifiManager=${WIFI_MGR} --port=${PORT} --outputCsv=${out_csv} \
${extra_args}"

  # run
  if ! (cd "$NS3_DIR" && ./ns3 run --no-build "${cmd_str}" > /dev/null 2> "${err_log}"); then
    printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
      "$scenario" "$band" "$dist" "$dist_m" "0" "0" "0.00" "nan" "nan" "nan" \
      "RUN_FAIL" "$out_csv" "$err_log" >> "$RESULTS_TSV"
    return 0
  fi

  if [[ ! -s "$out_csv" ]]; then
    printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
      "$scenario" "$band" "$dist" "$dist_m" "0" "0" "0.00" "nan" "nan" "nan" \
      "CSV_EMPTY" "$out_csv" "$err_log" >> "$RESULTS_TSV"
    return 0
  fi

  local parsed
  parsed="$(parse_last_row "$out_csv")"
  if [[ "$parsed" == "__NO_DATA__" ]]; then
    printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
      "$scenario" "$band" "$dist" "$dist_m" "0" "0" "0.00" "nan" "nan" "nan" \
      "NO_DATA" "$out_csv" "$err_log" >> "$RESULTS_TSV"
    return 0
  fi

  # parsed: tx rx rxpct thr delay loss
  local tx rx rxpct thr delay loss
  read -r tx rx rxpct thr delay loss <<< "$parsed"

  local status="OK"
  if [[ "$rx" == "0" ]]; then
    status="FAIL_RX0"
  fi

  printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
    "$scenario" "$band" "$dist" "$dist_m" "$tx" "$rx" "$rxpct" "$thr" "$delay" "$loss" \
    "$status" "$out_csv" "$err_log" >> "$RESULTS_TSV"
}

# -----------------------------
# Run all jobs in parallel
# -----------------------------
echo "== Quick Receive Test (Parallel) =="
echo "NS3_DIR:   ${NS3_DIR}"
echo "OUT_DIR:   ${OUT_DIR}"
echo "CPU:       total=${CPU_TOTAL}, workers=${WORKERS} (~70%)"
echo "Settings:  simTime=${SIM_TIME}s warmup=${WARMUP}s appStart=${APP_START}s logStep=${LOG_STEP}s seed=${SEED} udpLoad=${UDP_LOAD}Mbps"
echo

sem_init "$WORKERS"

total_jobs=0
for s in "${SCENS[@]}"; do
  for b in "${BANDS[@]}"; do
    for d in "${DISTS[@]}"; do
      total_jobs=$((total_jobs+1))
      sem_acquire
      (
        run_one "$s" "$b" "$d" || true
        sem_release
      ) &
    done
  done
done

wait
sem_close

# -----------------------------
# CLI: Detailed table (27 lines)
# -----------------------------
printf "%-6s  %-6s  %-14s  %-11s  %-11s  %-7s  %-10s  %-10s  %-8s  %s\n" \
  "SCEN" "BAND" "DIST" "TX_PKTS" "RX_PKTS" "RX%" "THR(Mbps)" "DELAY(ms)" "LOSS%" "STATUS"
echo "------------------------------------------------------------------------------------------------------------------------"

# sort: scenario, band, dist for stable display
sort -t$'\t' -k1,1 -k2,2 -k3,3 "$RESULTS_TSV" | while IFS=$'\t' read -r scen band dist distm tx rx rxpct thr delay loss status outcsv errlog; do
  printf "%-6s  %-6s  %-4s(%2sm)  %-11s  %-11s  %-7s  %-10s  %-10s  %-8s  %s\n" \
    "$scen" "$band" "$dist" "$distm" "$tx" "$rx" "$rxpct" "$thr" "$delay" "$loss" "$status"
done

echo
# -----------------------------
# CLI: Aggregated summary
# -----------------------------
echo "== Summary =="
awk -F'\t' '
  function isnum(x){ return (x ~ /^-?[0-9]+(\.[0-9]+)?$/) }
  BEGIN{
    ok=0; fail=0; rx0=0; runfail=0;
    min_rxpct=101; min_thr=1e18;
  }
  {
    scen=$1; band=$2; dist=$3;
    rxpct=$7; thr=$8; loss=$10; status=$11;

    key=scen "|" band;
    n[key]++;

    if (status=="OK") ok++;
    else fail++;

    if (status=="FAIL_RX0") rx0++;
    if (status=="RUN_FAIL") runfail++;

    if (isnum(thr)) { thr_sum[key]+=thr; thr_n[key]++; if (thr < min_thr) min_thr=thr }
    if (isnum(loss)) { loss_sum[key]+=loss; loss_n[key]++ }
    if (isnum(rxpct)) { if (rxpct < min_rxpct) min_rxpct=rxpct }
  }
  END{
    printf("Total jobs: %d | OK: %d | FAIL: %d | FAIL_RX0: %d | RUN_FAIL: %d\n", ok+fail, ok, fail, rx0, runfail);
    printf("Worst RX%% observed: %s\n", (min_rxpct<=100? sprintf("%.2f", min_rxpct) : "n/a"));
    printf("Min throughput observed (Mbps): %s\n", (min_thr<1e17? sprintf("%.3f", min_thr) : "n/a"));
    print "";
    print "Per (scenario × band) averages from last-row snapshots:";
    printf("%-8s %-6s %-14s %-14s\n", "SCEN", "BAND", "AVG_THR(Mbps)", "AVG_LOSS(%)");
    print "-----------------------------------------------------------";
    for (k in n){
      split(k,a,"|"); scen=a[1]; band=a[2];
      avg_thr = (thr_n[k]>0 ? thr_sum[k]/thr_n[k] : 0/0);
      avg_loss = (loss_n[k]>0 ? loss_sum[k]/loss_n[k] : 0/0);
      printf("%-8s %-6s %-14.3f %-14.3f\n", scen, band, avg_thr, avg_loss);
    }
  }
' "$RESULTS_TSV" | sort

echo
echo "Done. CSV files saved in: ${OUT_DIR}"
echo "Tip: If you see FAIL_RX0 or RUN_FAIL, check the corresponding *.err next to the CSV."
