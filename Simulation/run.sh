#!/usr/bin/env bash
set -euo pipefail

# Resolve project root as the directory containing this script
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="${SCRIPT_DIR}"

# Allow overriding ns-3 path via environment variable
NS3_DIR="${NS3_DIR:-/home/lord/ns-3-dev}"

LOG_DIR="${PROJECT_DIR}/logs"
RAW_DIR="${PROJECT_DIR}/results/raw"

TS="$(date +%Y%m%d_%H%M%S)"
MASTER_LOG="${LOG_DIR}/run_${TS}.log"
BUILD_LOG="${LOG_DIR}/build_${TS}.log"

mkdir -p "${LOG_DIR}" "${RAW_DIR}"

log() {
  echo "[RUN] $*" | tee -a "${MASTER_LOG}"
}

need_dir() {
  local d="$1"
  if [[ ! -d "$d" ]]; then
    echo "ERROR: directory not found: $d" >&2
    exit 1
  fi
}

need_file() {
  local f="$1"
  if [[ ! -f "$f" ]]; then
    echo "ERROR: file not found: $f" >&2
    exit 1
  fi
}

need_dir "${PROJECT_DIR}"
need_dir "${NS3_DIR}"
need_dir "${NS3_DIR}/scratch"
need_dir "${PROJECT_DIR}/ns3_src"
need_dir "${PROJECT_DIR}/scripts"

log "========== TER-SIM RUN START =========="
log "PROJECT_DIR=${PROJECT_DIR}"
log "NS3_DIR=${NS3_DIR}"
log "MASTER_LOG=${MASTER_LOG}"
log "BUILD_LOG=${BUILD_LOG}"

log "Cleaning old outputs ..."
rm -f "${RAW_DIR}"/*.csv 2>/dev/null || true
rm -f "${LOG_DIR}/run_report.md" "${LOG_DIR}"/batch_detail_*.log 2>/dev/null || true
log "Clean done."

log "Syncing sources to ns-3 scratch ..."

# -----------------------------
# Common headers (shared)
# -----------------------------
need_file "${PROJECT_DIR}/ns3_src/wifi_config.h"
need_file "${PROJECT_DIR}/ns3_src/wifi_topology.h"
need_file "${PROJECT_DIR}/ns3_src/wifi_logging.h"
need_file "${PROJECT_DIR}/ns3_src/wifi_rssi.h"

cp -f "${PROJECT_DIR}/ns3_src/wifi_config.h"   "${NS3_DIR}/scratch/wifi_config.h"
cp -f "${PROJECT_DIR}/ns3_src/wifi_topology.h" "${NS3_DIR}/scratch/wifi_topology.h"
cp -f "${PROJECT_DIR}/ns3_src/wifi_logging.h"  "${NS3_DIR}/scratch/wifi_logging.h"
cp -f "${PROJECT_DIR}/ns3_src/wifi_rssi.h"     "${NS3_DIR}/scratch/wifi_rssi.h"

# Optional legacy wrapper header
if [[ -f "${PROJECT_DIR}/ns3_src/wifi_common.h" ]]; then
  cp -f "${PROJECT_DIR}/ns3_src/wifi_common.h" "${NS3_DIR}/scratch/wifi_common.h"
fi

# -----------------------------
# Band-specific profiles (MUST be synced if topology includes them)
# -----------------------------
need_file "${PROJECT_DIR}/ns3_src/wifi_profile_common.h"
need_file "${PROJECT_DIR}/ns3_src/wifi_profile_24g.h"
need_file "${PROJECT_DIR}/ns3_src/wifi_profile_5g.h"
need_file "${PROJECT_DIR}/ns3_src/wifi_profile_6g.h"

cp -f "${PROJECT_DIR}/ns3_src/wifi_profile_common.h" "${NS3_DIR}/scratch/wifi_profile_common.h"
log "Profile synced: wifi_profile_common.h"

cp -f "${PROJECT_DIR}/ns3_src/wifi_profile_24g.h" "${NS3_DIR}/scratch/wifi_profile_24g.h"
log "Profile synced: wifi_profile_24g.h"

cp -f "${PROJECT_DIR}/ns3_src/wifi_profile_5g.h" "${NS3_DIR}/scratch/wifi_profile_5g.h"
log "Profile synced: wifi_profile_5g.h"

cp -f "${PROJECT_DIR}/ns3_src/wifi_profile_6g.h" "${NS3_DIR}/scratch/wifi_profile_6g.h"
log "Profile synced: wifi_profile_6g.h"

# -----------------------------
# Scenarios
# -----------------------------
need_file "${PROJECT_DIR}/ns3_src/scenario_tcp_dl.cc"
need_file "${PROJECT_DIR}/ns3_src/scenario_tcp_ul.cc"
need_file "${PROJECT_DIR}/ns3_src/scenario_udp.cc"

cp -f "${PROJECT_DIR}/ns3_src/scenario_tcp_dl.cc" "${NS3_DIR}/scratch/ter_tcp_dl.cc"
cp -f "${PROJECT_DIR}/ns3_src/scenario_tcp_ul.cc" "${NS3_DIR}/scratch/ter_tcp_ul.cc"
cp -f "${PROJECT_DIR}/ns3_src/scenario_udp.cc"    "${NS3_DIR}/scratch/ter_udp.cc"

# Optional calibration
if [[ -f "${PROJECT_DIR}/ns3_src/ter_calibration.cc" ]]; then
  cp -f "${PROJECT_DIR}/ns3_src/ter_calibration.cc" "${NS3_DIR}/scratch/ter_calibration.cc"
  log "Calibration source synced: ter_calibration.cc"
fi

log "Sync done."

CPU_TOTAL="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
JOBS="$(( CPU_TOTAL * 70 / 100 ))"
[[ "${JOBS}" -lt 1 ]] && JOBS=1

log "Building ns-3 with jobs=${JOBS} (CPU total=${CPU_TOTAL}) ..."
if ! (
  cd "${NS3_DIR}"
  ./ns3 build -j "${JOBS}"
) > "${BUILD_LOG}" 2>&1; then
  log "Build FAILED. See: ${BUILD_LOG}"
  exit 2
fi
log "Build OK. Log: ${BUILD_LOG}"

log "Starting batch (progress below) ..."
python3 "${PROJECT_DIR}/scripts/run_batch.py" | tee -a "${MASTER_LOG}"

# Optional integrity check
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