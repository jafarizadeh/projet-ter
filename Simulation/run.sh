#!/usr/bin/env bash
# ==============================================================================
# run.sh
# End-to-end runner for the ter-sim ns-3 experiment pipeline.
#
# What this script does (high level):
#  1) Resolve PROJECT_DIR (repo root) and NS3_DIR (ns-3 checkout; overridable via env).
#  2) Prepare logs/ and results/raw/ directories; create timestamped run/build logs.
#  3) Clean previous raw CSV outputs and batch report artifacts.
#  4) Sync ter-sim sources (headers + scenario mains + optional calibration) into ns-3 scratch/.
#  5) Build ns-3 (parallel jobs ~= 70% of CPU cores) and capture build output to BUILD_LOG.
#  6) Execute the Python batch runner (scripts/run_batch.py) and append output to MASTER_LOG.
#  7) Optionally validate raw outputs (scripts/validate_raw.py) if present.
#
# Inputs:
#  - Project sources under:   ${PROJECT_DIR}/ns3_src/
#  - Batch runner under:      ${PROJECT_DIR}/scripts/run_batch.py
#  - ns-3 checkout under:     ${NS3_DIR} (default: /home/lord/ns-3-dev)
#
# Outputs:
#  - Raw simulation CSVs:     ${PROJECT_DIR}/results/raw/*.csv
#  - Raw manifest:           ${PROJECT_DIR}/results/raw/manifest.csv
#  - Batch report:           ${PROJECT_DIR}/logs/run_report.md
#  - Timestamped logs:       ${PROJECT_DIR}/logs/run_*.log, build_*.log
#
# Notes:
#  - The script uses "set -euo pipefail" for fail-fast behavior.
#  - All sources are copied into ns-3 scratch/ to keep the ns-3 build workflow simple.
#  - Band profiles are mandatory if wifi_topology.h includes them.
# ==============================================================================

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

# Simple logger: always mirror to console and append to MASTER_LOG.
log() {
  echo "[RUN] $*" | tee -a "${MASTER_LOG}"
}

# Guard: directory must exist.
need_dir() {
  local d="$1"
  if [[ ! -d "$d" ]]; then
    echo "ERROR: directory not found: $d" >&2
    exit 1
  fi
}

# Guard: file must exist.
need_file() {
  local f="$1"
  if [[ ! -f "$f" ]]; then
    echo "ERROR: file not found: $f" >&2
    exit 1
  fi
}

# Basic environment checks (fail early if layout is unexpected).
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

# Clean previous outputs to avoid mixing old/new results.
log "Cleaning old outputs ..."
rm -f "${RAW_DIR}"/*.csv 2>/dev/null || true
rm -f "${LOG_DIR}/run_report.md" "${LOG_DIR}"/batch_detail_*.log 2>/dev/null || true
log "Clean done."

# Copy project sources into ns-3 scratch so they are built/run via ./ns3.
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

# Optional legacy wrapper header (kept for backward-compatibility if present).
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

# Map project scenario names to ns-3 scratch filenames used by ./ns3 run.
cp -f "${PROJECT_DIR}/ns3_src/scenario_tcp_dl.cc" "${NS3_DIR}/scratch/ter_tcp_dl.cc"
cp -f "${PROJECT_DIR}/ns3_src/scenario_tcp_ul.cc" "${NS3_DIR}/scratch/ter_tcp_ul.cc"
cp -f "${PROJECT_DIR}/ns3_src/scenario_udp.cc"    "${NS3_DIR}/scratch/ter_udp.cc"

# Optional calibration tool (copied only if present).
if [[ -f "${PROJECT_DIR}/ns3_src/ter_calibration.cc" ]]; then
  cp -f "${PROJECT_DIR}/ns3_src/ter_calibration.cc" "${NS3_DIR}/scratch/ter_calibration.cc"
  log "Calibration source synced: ter_calibration.cc"
fi

log "Sync done."

# Build parallelism heuristic: ~70% of available cores (keeps system responsive).
CPU_TOTAL="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
JOBS="$(( CPU_TOTAL * 70 / 100 ))"
[[ "${JOBS}" -lt 1 ]] && JOBS=1

# Build ns-3 and capture stdout/stderr to BUILD_LOG.
log "Building ns-3 with jobs=${JOBS} (CPU total=${CPU_TOTAL}) ..."
if ! (
  cd "${NS3_DIR}"
  ./ns3 build -j "${JOBS}"
) > "${BUILD_LOG}" 2>&1; then
  log "Build FAILED. See: ${BUILD_LOG}"
  exit 2
fi
log "Build OK. Log: ${BUILD_LOG}"

# Execute the batch runner; its stdout is appended to MASTER_LOG.
log "Starting batch (progress below) ..."
python3 "${PROJECT_DIR}/scripts/run_batch.py" | tee -a "${MASTER_LOG}"

# Optional integrity check (schema/count sanity) if validate_raw.py exists.
if [[ -f "${PROJECT_DIR}/scripts/validate_raw.py" ]]; then
  log "Quick integrity check ..."
  python3 "${PROJECT_DIR}/scripts/validate_raw.py" | tee -a "${MASTER_LOG}"
else
  log "Quick integrity check skipped: scripts/validate_raw.py not found"
fi

# Print main output locations for convenience.
log "Generated files:"
log "- Manifest: ${PROJECT_DIR}/results/raw/manifest.csv"
log "- Report:   ${PROJECT_DIR}/logs/run_report.md"
log "- Build log:${BUILD_LOG}"
log "========== TER-SIM RUN END =========="