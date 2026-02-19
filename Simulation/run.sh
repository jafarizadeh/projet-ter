#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="/home/lord/ter-sim"
NS3_DIR="/home/lord/ns-3-dev"
LOG_DIR="${PROJECT_DIR}/logs"
RAW_DIR="${PROJECT_DIR}/results/raw"
TS="$(date +%Y%m%d_%H%M%S)"
MASTER_LOG="${LOG_DIR}/run_${TS}.log"
BUILD_LOG="${LOG_DIR}/build_${TS}.log"

mkdir -p "${LOG_DIR}" "${RAW_DIR}"

log() {
  echo "[RUN] $*" | tee -a "${MASTER_LOG}"
}

log "========== TER-SIM RUN START =========="
log "PROJECT_DIR=${PROJECT_DIR}"
log "NS3_DIR=${NS3_DIR}"
log "MASTER_LOG=${MASTER_LOG}"
log "BUILD_LOG=${BUILD_LOG}"

log "Cleaning old outputs ..."
rm -f "${RAW_DIR}"/*.csv 2>/dev/null || true
rm -f "${LOG_DIR}"/run_report.md "${LOG_DIR}"/batch_detail_*.log 2>/dev/null || true
log "Clean done."

log "Syncing sources to ns-3 scratch ..."

# --- Modular headers (MUST include wifi_rssi.h) ---
cp "${PROJECT_DIR}/ns3_src/wifi_config.h"      "${NS3_DIR}/scratch/wifi_config.h"
cp "${PROJECT_DIR}/ns3_src/wifi_topology.h"    "${NS3_DIR}/scratch/wifi_topology.h"
cp "${PROJECT_DIR}/ns3_src/wifi_logging.h"     "${NS3_DIR}/scratch/wifi_logging.h"
cp "${PROJECT_DIR}/ns3_src/wifi_rssi.h"        "${NS3_DIR}/scratch/wifi_rssi.h"

# --- Backward-compat wrapper (optional) ---
if [[ -f "${PROJECT_DIR}/ns3_src/wifi_common.h" ]]; then
  cp "${PROJECT_DIR}/ns3_src/wifi_common.h"    "${NS3_DIR}/scratch/wifi_common.h"
fi

# --- Scenario sources ---
cp "${PROJECT_DIR}/ns3_src/scenario_tcp_dl.cc" "${NS3_DIR}/scratch/ter_tcp_dl.cc"
cp "${PROJECT_DIR}/ns3_src/scenario_tcp_ul.cc" "${NS3_DIR}/scratch/ter_tcp_ul.cc"
cp "${PROJECT_DIR}/ns3_src/scenario_udp.cc"    "${NS3_DIR}/scratch/ter_udp.cc"

# --- Calibration (if present) ---
if [[ -f "${PROJECT_DIR}/ns3_src/ter_calibration.cc" ]]; then
  cp "${PROJECT_DIR}/ns3_src/ter_calibration.cc" "${NS3_DIR}/scratch/ter_calibration.cc"
fi

log "Sync done."

CPU_TOTAL="$(nproc)"
JOBS="$(( CPU_TOTAL * 70 / 100 ))"
[[ "${JOBS}" -lt 1 ]] && JOBS=1

log "Building ns-3 with jobs=${JOBS} (CPU total=${CPU_TOTAL}) ..."
(
  cd "${NS3_DIR}"
  ./ns3 build -j "${JOBS}"
) > "${BUILD_LOG}" 2>&1
log "Build OK. Log: ${BUILD_LOG}"

log "Starting batch (progress below) ..."
python3 "${PROJECT_DIR}/scripts/run_batch.py" | tee -a "${MASTER_LOG}"

# Optional integrity check (do not fail if missing)
if [[ -f "${PROJECT_DIR}/scripts/validate_raw.py" ]]; then
  log "Quick integrity check ..."
  python3 "${PROJECT_DIR}/scripts/validate_raw.py" | tee -a "${MASTER_LOG}"
else
  log "Quick integrity check skipped: scripts/validate_raw.py not found"
fi

log "Generated files:"
log "- Manifest: ${PROJECT_DIR}/results/raw/manifest.csv"
log "- Report:   ${PROJECT_DIR}/logs/run_report.md"
log "- Build log:${BUILD_LOG}"
log "========== TER-SIM RUN END =========="
