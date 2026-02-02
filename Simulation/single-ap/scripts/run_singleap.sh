#!/usr/bin/env bash
set -Eeuo pipefail
set -o errtrace

# -------------------------
# UX / Debug knobs
# -------------------------
: "${VERBOSE:=0}"        # VERBOSE=1 => stream per-task output (recommended with PARALLEL_JOBS=1)
: "${KEEP_SCRATCH:=0}"   # KEEP_SCRATCH=1 => keep scratch dir for inspection (still refresh content)
: "${SKIP_BUILD:=0}"     # SKIP_BUILD=1 => skip ns-3 configure/build
: "${NS3_CONFIGURE_OPTS:=--enable-examples --enable-tests}"
: "${TAIL_ON_ERROR:=80}" # print last N lines of failing log

# Parallel execution knobs
: "${CPU_TARGET_PCT:=70}" # default target CPU usage (% of logical cores)
: "${PARALLEL_JOBS:=0}"   # 0 => auto (~CPU_TARGET_PCT% of cores)
: "${FAIL_FAST:=1}"       # 1 => stop remaining tasks if any task fails

SCRIPT_NAME="run_singleap"
die() { echo "[$SCRIPT_NAME] ERROR: $*" >&2; exit 2; }

# Colors (TTY only)
if [[ -t 1 ]]; then
  C_RESET=$'\033[0m'
  C_DIM=$'\033[2m'
  C_RED=$'\033[31m'
  C_GRN=$'\033[32m'
  C_YLW=$'\033[33m'
  C_BLU=$'\033[34m'
else
  C_RESET=""; C_DIM=""; C_RED=""; C_GRN=""; C_YLW=""; C_BLU=""
fi

STEP_I=0
STEP_N=0
CURRENT_STEP=""
CURRENT_LOG=""
LAST_FAIL_LOG=""
LAST_FAIL_TASK=""

step_begin() {
  STEP_I=$((STEP_I + 1))
  CURRENT_STEP="$1"
  echo -e "[$SCRIPT_NAME] ${C_BLU}[${STEP_I}/${STEP_N}]${C_RESET} ${CURRENT_STEP} ..."
}

step_ok() {
  echo -e "[$SCRIPT_NAME] ${C_GRN}OK${C_RESET} ${C_DIM}(${CURRENT_STEP})${C_RESET}"
  CURRENT_STEP=""
  CURRENT_LOG=""
}

step_fail() {
  echo -e "[$SCRIPT_NAME] ${C_RED}FAILED${C_RESET} ${C_DIM}(${CURRENT_STEP})${C_RESET}" >&2
  if [[ -n "${CURRENT_LOG}" && -f "${CURRENT_LOG}" ]]; then
    echo -e "[$SCRIPT_NAME] ${C_YLW}Log:${C_RESET} ${CURRENT_LOG}" >&2
    echo -e "[$SCRIPT_NAME] ${C_YLW}Last ${TAIL_ON_ERROR} lines:${C_RESET}" >&2
    tail -n "${TAIL_ON_ERROR}" "${CURRENT_LOG}" >&2 || true
  fi
  exit 1
}

on_err() { step_fail; }
trap on_err ERR

usage() {
  cat >&2 <<EOF
Usage: $0 <band> <place> <exp|exp_list|all> [profile] [multirun] [runs_per_instance]

band:    2p4g | 5g | 6g
place:   near | mid | far
exp:     t1 | t2 | t3 | t4 | t5 | t8 | all | t1,t2,...

profile: (optional) cd | po (default=cd)

multirun: (optional)
  - If ONE exp is selected and multirun is omitted, it defaults to auto jobs (≈ CPU_TARGET_PCT% cores).
  - If provided, runs that many parallel instances.
  - If MULTIPLE exps are selected (or exp=all), multirun is ignored and each exp runs once in parallel.

runs_per_instance: (optional)
  - Override internal RUNS for singleap-main.
  - If omitted and ONE exp with multirun>1 => defaults RUNS=1 to avoid explosion.
  - Otherwise no override (use configs/common.env).

Env:
  CPU_TARGET_PCT=70  PARALLEL_JOBS=0  FAIL_FAST=1  VERBOSE=0  SKIP_BUILD=0
EOF
  exit 2
}

# -------------------------
# Parallel execution helpers
# -------------------------
calc_parallel_jobs() {
  local cores
  cores="$(nproc 2>/dev/null || echo 1)"

  if [[ "${VERBOSE}" == "1" && "${PARALLEL_JOBS}" == "0" ]]; then
    echo 1
    return
  fi

  if [[ "${PARALLEL_JOBS}" -gt 0 ]]; then
    echo "${PARALLEL_JOBS}"
    return
  fi

  local pct="${CPU_TARGET_PCT}"
  [[ "${pct}" =~ ^[0-9]+$ ]] || pct=70
  (( pct < 1 )) && pct=1
  (( pct > 100 )) && pct=100

  local j=$(( (cores*pct + 50) / 100 ))
  [[ "${j}" -lt 1 ]] && j=1
  [[ "${j}" -ge "${cores}" ]] && j=$((cores-1))   # leave 1 core free if possible
  [[ "${j}" -lt 1 ]] && j=1
  echo "${j}"
}

# -------------------------
# Args
# -------------------------
BAND="${1:-}"
PLACE="${2:-}"
EXP_ARG="${3:-}"
PROFILE="${4:-cd}"
MULTIRUN="${5:-}"
RUNS_PER_INSTANCE="${6:-}"

[[ -n "${BAND}" && -n "${PLACE}" && -n "${EXP_ARG}" ]] || usage
case "${BAND}" in 2p4g|5g|6g) ;; *) die "Invalid band: '${BAND}'";; esac
case "${PLACE}" in near|mid|far) ;; *) die "Invalid place: '${PLACE}'";; esac
case "${PROFILE}" in cd|po) ;; *) die "Invalid profile: '${PROFILE}' (expected cd|po)";; esac

# normalize exp list
IFS=',' read -r -a EXP_LIST <<< "${EXP_ARG}"
if [[ "${#EXP_LIST[@]}" -eq 1 && "${EXP_LIST[0]}" == "all" ]]; then
  EXP_LIST=(t1 t2 t3 t4 t5 t8)
fi
for e in "${EXP_LIST[@]}"; do
  case "${e}" in t1|t2|t3|t4|t5|t8) ;; *) die "Invalid exp: '${e}'";; esac
done

MAX_JOBS="$(calc_parallel_jobs)"

# multirun defaulting:
# - If ONE exp and multirun omitted => auto = MAX_JOBS (≈70% cores)
# - Else if provided => validate
# - Else (multi exp) => ignored
if [[ "${#EXP_LIST[@]}" -eq 1 ]]; then
  if [[ -z "${MULTIRUN}" ]]; then
    MULTIRUN="${MAX_JOBS}"
  else
    [[ "${MULTIRUN}" =~ ^[0-9]+$ ]] || die "multirun must be integer, got: '${MULTIRUN}'"
    (( MULTIRUN >= 1 )) || die "multirun must be >= 1"
  fi
else
  # multi-exp: ignore MULTIRUN
  MULTIRUN="1"
fi

# runs_per_instance defaulting:
# - If ONE exp and multirun>1 and runs_per_instance omitted => RUNS=1
# - Else if provided => validate
# - Else => no override
if [[ -n "${RUNS_PER_INSTANCE}" ]]; then
  [[ "${RUNS_PER_INSTANCE}" =~ ^[0-9]+$ ]] || die "runs_per_instance must be integer, got: '${RUNS_PER_INSTANCE}'"
  (( RUNS_PER_INSTANCE >= 1 )) || die "runs_per_instance must be >= 1"
else
  if [[ "${#EXP_LIST[@]}" -eq 1 && "${MULTIRUN}" -gt 1 ]]; then
    RUNS_PER_INSTANCE="1"
  else
    RUNS_PER_INSTANCE=""
  fi
fi

# -------------------------
# Paths
# -------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_SINGLE_AP_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SRC_CFG_DIR="${SRC_SINGLE_AP_DIR}/configs"
[[ -f "${SRC_CFG_DIR}/common.env" ]] || die "Missing configs/common.env in ${SRC_SINGLE_AP_DIR}"

# Optional local overrides (e.g., NS3_ROOT)
LOCAL_ENV="${SRC_CFG_DIR}/local.env"
if [[ -f "${LOCAL_ENV}" ]]; then
  # shellcheck disable=SC1090
  source "${LOCAL_ENV}"
fi

RESULTS_BASE_DIR="${SRC_SINGLE_AP_DIR}/results/raw"
mkdir -p "${RESULTS_BASE_DIR}"

RUN_STAMP="$(date +%Y%m%d_%H%M%S)"
RUN_LOG_DIR="${RESULTS_BASE_DIR}/_logs/${RUN_STAMP}_${BAND}_${PLACE}_${EXP_ARG}_${PROFILE}"
mkdir -p "${RUN_LOG_DIR}"

# -------------------------
# Resolve NS3_ROOT
# -------------------------
find_ns3_root_candidates_upwards() {
  local start_dir="$1"
  local d="$start_dir"
  while [[ -n "$d" && "$d" != "/" ]]; do
    [[ -x "${d}/ns3" ]] && echo "$d"

    local c
    while IFS= read -r c; do [[ -x "${c}/ns3" ]] && echo "$c"; done < <(ls -d "${d}"/ns-3* 2>/dev/null || true)
    while IFS= read -r c; do [[ -x "${c}/ns3" ]] && echo "$c"; done < <(ls -d "${d}"/ns3* 2>/dev/null || true)

    d="$(dirname "$d")"
  done
}

pick_single_ns3_root() {
  local start="$1"
  local -a arr=()
  local line
  while IFS= read -r line; do [[ -n "$line" ]] && arr+=("$line"); done < <(find_ns3_root_candidates_upwards "$start" | awk '!seen[$0]++')

  if ((${#arr[@]} == 0)); then
    return 1
  elif ((${#arr[@]} == 1)); then
    echo "${arr[0]}"
    return 0
  else
    echo "[$SCRIPT_NAME] Multiple ns-3 candidates found:" >&2
    for x in "${arr[@]}"; do echo "  - $x" >&2; done
    die "Ambiguous ns-3 root. Please set NS3_ROOT explicitly."
  fi
}

NS3_ROOT="${NS3_ROOT:-}"
if [[ -z "${NS3_ROOT}" ]]; then
  if NS3_ROOT="$(pick_single_ns3_root "$(pwd)")"; then :
  elif NS3_ROOT="$(pick_single_ns3_root "${SCRIPT_DIR}")"; then :
  else
    die "NS3_ROOT is not set and could not find executable './ns3'. Set NS3_ROOT and re-run."
  fi
fi
[[ -x "${NS3_ROOT}/ns3" ]] || die "ns-3 runner not found at: ${NS3_ROOT}/ns3"

DST_SINGLE_AP_DIR="${NS3_ROOT}/scratch/single-ap"
DST_CFG_DIR="${DST_SINGLE_AP_DIR}/configs"
SCRATCH_CMAKE="${NS3_ROOT}/scratch/CMakeLists.txt"

MARK_BEGIN="# BEGIN SINGLE_AP_AUTOGEN"
MARK_END="# END SINGLE_AP_AUTOGEN"

# -------------------------
# Logging runner
# -------------------------
run_cmd() {
  local log_file="$1"; shift
  CURRENT_LOG="$log_file"
  mkdir -p "$(dirname "$log_file")"

  local rc=0
  if [[ "${VERBOSE}" == "1" ]]; then
    ( "$@" ) 2>&1 | tee "${log_file}" || rc=$?
  else
    ( "$@" ) >"${log_file}" 2>&1 || rc=$?
  fi

  if [[ "$rc" != "0" ]]; then
    return "$rc"
  fi
}

# -------------------------
# Scratch sync
# -------------------------
copy_into_scratch() {
  mkdir -p "${NS3_ROOT}/scratch"
  local sync_log="${RUN_LOG_DIR}/00_sync.log"
  CURRENT_LOG="${sync_log}"

  if command -v rsync >/dev/null 2>&1; then
    mkdir -p "${DST_SINGLE_AP_DIR}"

    if [[ "${VERBOSE}" == "1" ]]; then
      rsync -a --delete --exclude 'results/' "${SRC_SINGLE_AP_DIR}/" "${DST_SINGLE_AP_DIR}/" 2>&1 | tee "${sync_log}"
    else
      rsync -a --delete --exclude 'results/' "${SRC_SINGLE_AP_DIR}/" "${DST_SINGLE_AP_DIR}/" >"${sync_log}" 2>&1
    fi
  else
    rm -rf "${DST_SINGLE_AP_DIR}"
    cp -a "${SRC_SINGLE_AP_DIR}" "${DST_SINGLE_AP_DIR}"
    : > "${sync_log}"
  fi

  chmod +x "${DST_SINGLE_AP_DIR}/scripts/"*.sh 2>/dev/null || true
  CURRENT_LOG=""
}

ensure_scratch_cmake() {
  mkdir -p "${NS3_ROOT}/scratch"
  if [[ ! -f "${SCRATCH_CMAKE}" ]]; then
    cat > "${SCRATCH_CMAKE}" <<'EOF'
# Scratch programs can be added here.
EOF
  fi
}

remove_old_block_safe() {
  local has_begin="0" has_end="0"
  grep -qF "${MARK_BEGIN}" "${SCRATCH_CMAKE}" && has_begin="1" || true
  grep -qF "${MARK_END}"   "${SCRATCH_CMAKE}" && has_end="1"   || true

  if [[ "${has_begin}" == "1" && "${has_end}" == "1" ]]; then
    awk -v b="${MARK_BEGIN}" -v e="${MARK_END}" '
      $0==b {skip=1; next}
      $0==e {skip=0; next}
      skip!=1 {print}
    ' "${SCRATCH_CMAKE}" > "${SCRATCH_CMAKE}.tmp"
    mv "${SCRATCH_CMAKE}.tmp" "${SCRATCH_CMAKE}"
  elif [[ "${has_begin}" == "1" || "${has_end}" == "1" ]]; then
    die "Scratch CMakeLists has incomplete autogen marker block: ${SCRATCH_CMAKE}"
  fi
}

append_new_block() {
  local HAS_RUNCFG_CC="0"
  [[ -f "${DST_SINGLE_AP_DIR}/helper/run_config.cc" ]] && HAS_RUNCFG_CC="1"

  {
    echo "${MARK_BEGIN}"
    echo "build_exec("
    echo "  EXECNAME singleap-main"
    echo "  EXECNAME_PREFIX scratch_"
    echo "  EXECUTABLE_DIRECTORY_PATH \${CMAKE_OUTPUT_DIRECTORY}/scratch/"
    echo "  SOURCE_FILES"
    echo "    single-ap/examples/singleap-main.cc"
    echo "    single-ap/helper/scenario-builder.cc"
    echo "    single-ap/helper/wifi_config.cc"
    echo "    single-ap/helper/metrics-collector.cc"
    echo "    single-ap/helper/traffic-factory.cc"
    [[ "${HAS_RUNCFG_CC}" == "1" ]] && echo "    single-ap/helper/run_config.cc"
    echo "    single-ap/experiments/t1_link.cc"
    echo "    single-ap/experiments/t2_tcp.cc"
    echo "    single-ap/experiments/t3_udp.cc"
    echo "    single-ap/experiments/t4_latency.cc"
    echo "    single-ap/experiments/t5_bufferbloat.cc"
    echo "    single-ap/experiments/t8_stability.cc"
    echo "  HEADER_FILES"
    echo "    single-ap/helper/run_config.h"
    echo "    single-ap/helper/scenario-builder.h"
    echo "    single-ap/helper/wifi_config.h"
    echo "    single-ap/helper/metrics-collector.h"
    echo "    single-ap/helper/traffic-factory.h"
    echo "    single-ap/experiments/t1_link.h"
    echo "    single-ap/experiments/t2_tcp.h"
    echo "    single-ap/experiments/t3_udp.h"
    echo "    single-ap/experiments/t4_latency.h"
    echo "    single-ap/experiments/t5_bufferbloat.h"
    echo "    single-ap/experiments/t8_stability.h"
    echo "  LIBRARIES_TO_LINK"
    echo "    \${libcore}"
    echo "    \${libnetwork}"
    echo "    \${libinternet}"
    echo "    \${libinternet-apps}"
    echo "    \${libwifi}"
    echo "    \${libmobility}"
    echo "    \${libpropagation}"
    echo "    \${libpoint-to-point}"
    echo "    \${libapplications}"
    echo "    \${libflow-monitor}"
    echo "    \${libtraffic-control}"
    echo ")"
    echo "${MARK_END}"
    echo
  } >> "${SCRATCH_CMAKE}"
}

run_one_isolated() {
  local exp="$1"
  local profile="$2"
  local instance="$3"

  (
    set -euo pipefail

    local common_env="${DST_CFG_DIR}/common.env"
    local profile_env="${DST_CFG_DIR}/profile_${profile}.env"
    local band_env="${DST_CFG_DIR}/band_${BAND}.env"
    local place_env="${DST_CFG_DIR}/place_${PLACE}.env"

    [[ -f "${common_env}"  ]] || exit 90
    [[ -f "${profile_env}" ]] || exit 91
    [[ -f "${band_env}"    ]] || exit 92
    [[ -f "${place_env}"   ]] || exit 93

    local OUT_BASE="${RESULTS_BASE_DIR}/${BAND}/${PLACE}/${profile}"
    mkdir -p "${OUT_BASE}/${exp}/logs"
    local run_log="${OUT_BASE}/${exp}/logs/run_${instance}.log"

    set -a
    # shellcheck disable=SC1090
    source "${common_env}"
    # shellcheck disable=SC1090
    source "${profile_env}"
    # shellcheck disable=SC1090
    source "${band_env}"
    # shellcheck disable=SC1090
    source "${place_env}"

    export CONFIG_SOURCES_CSV="${common_env},${profile_env},${band_env},${place_env}"
    export OUT_ROOT="${OUT_BASE}"
    export RUN_BAND="${BAND}"
    export RUN_PLACE="${PLACE}"
    export RUN_PROFILE="${profile}"
    export RUN_EXP="${exp}"

    export AUT_ID="${RUN_STAMP}_${BAND}_${PLACE}_${profile}_${exp}_p${instance}"
    export RUN_ID="${AUT_ID}"

    local base_off="${RNG_RUN_OFFSET:-0}"
    if [[ ! "${base_off}" =~ ^-?[0-9]+$ ]]; then base_off=0; fi
    export RNG_RUN_OFFSET=$(( base_off + (instance-1)*100 ))

    if [[ -n "${RUNS_PER_INSTANCE}" ]]; then
      export RUNS="${RUNS_PER_INSTANCE}"
    fi
    set +a

    cd "${NS3_ROOT}"
    if [[ "${VERBOSE}" == "1" ]]; then
      ./ns3 run "singleap-main --exp=${exp}" 2>&1 | tee "${run_log}"
      exit "${PIPESTATUS[0]}"
    else
      ./ns3 run "singleap-main --exp=${exp}" >"${run_log}" 2>&1
    fi
  )
}

run_tasks_parallel() {
  local -a tasks=("$@")
  local max_jobs="${MAX_JOBS}"
  echo -e "[$SCRIPT_NAME] ${C_DIM}Parallel: jobs=${max_jobs} (CPU_TARGET_PCT=${CPU_TARGET_PCT}%) fail_fast=${FAIL_FAST}${C_RESET}"

  local -a pids=()
  declare -A pid2task=()
  declare -A pid2log=()

  start_one() {
    local t="$1"
    local exp profile inst
    IFS=':' read -r exp profile inst <<< "${t}"
    local out_base="${RESULTS_BASE_DIR}/${BAND}/${PLACE}/${profile}"
    local log="${out_base}/${exp}/logs/run_${inst}.log"

    echo "[$SCRIPT_NAME] START ${exp} (${profile}) instance=${inst}"
    run_one_isolated "${exp}" "${profile}" "${inst}" &
    local pid=$!
    pids+=("${pid}")
    pid2task["${pid}"]="${exp}:${profile}:${inst}"
    pid2log["${pid}"]="${log}"
  }

  local i=0 total="${#tasks[@]}" failed=0
  while [[ $i -lt $total || ${#pids[@]} -gt 0 ]]; do
    while [[ $i -lt $total && ${#pids[@]} -lt $max_jobs ]]; do
      start_one "${tasks[$i]}"
      i=$((i+1))
    done

    [[ ${#pids[@]} -gt 0 ]] || break

    local done_pid="" rc=0
    if wait -n -p done_pid 2>/dev/null; then
      rc=$?
    else
      done_pid="${pids[0]}"
      if wait "${done_pid}"; then rc=0; else rc=$?; fi
    fi

    local -a new_pids=()
    for pid in "${pids[@]}"; do [[ "${pid}" == "${done_pid}" ]] && continue; new_pids+=("${pid}"); done
    pids=("${new_pids[@]}")

    local task="${pid2task[$done_pid]}"
    local log="${pid2log[$done_pid]}"
    unset "pid2task[$done_pid]" "pid2log[$done_pid]"

    if [[ "$rc" -eq 0 ]]; then
      echo -e "[$SCRIPT_NAME] ${C_GRN}DONE${C_RESET} ${task}"
    else
      echo -e "[$SCRIPT_NAME] ${C_RED}FAIL${C_RESET} ${task}" >&2
      if [[ -f "${log}" ]]; then
        echo -e "[$SCRIPT_NAME] ${C_YLW}Log:${C_RESET} ${log}" >&2
        echo -e "[$SCRIPT_NAME] ${C_YLW}Last ${TAIL_ON_ERROR} lines:${C_RESET}" >&2
        tail -n "${TAIL_ON_ERROR}" "${log}" >&2 || true
      fi
      LAST_FAIL_TASK="${task}"
      LAST_FAIL_LOG="${log}"
      failed=1
      if [[ "${FAIL_FAST}" == "1" ]]; then
        echo "[$SCRIPT_NAME] Stopping remaining jobs..." >&2
        for pid in "${pids[@]}"; do kill "${pid}" 2>/dev/null || true; done
        for pid in "${pids[@]}"; do wait "${pid}" 2>/dev/null || true; done
        return 1
      fi
    fi
  done
  return "${failed}"
}

main() {
  STEP_N=6

  echo -e "[$SCRIPT_NAME] ${C_DIM}band=${BAND} place=${PLACE} exp=${EXP_ARG} profile=${PROFILE} multirun=${MULTIRUN} runs_per_instance=${RUNS_PER_INSTANCE:-<from env>} jobs=${MAX_JOBS}${C_RESET}"
  echo -e "[$SCRIPT_NAME] ${C_DIM}NS3_ROOT=${NS3_ROOT}${C_RESET}"
  echo -e "[$SCRIPT_NAME] ${C_DIM}Logs: ${RUN_LOG_DIR}${C_RESET}"
  echo -e "[$SCRIPT_NAME] ${C_DIM}Results: ${RESULTS_BASE_DIR}/${BAND}/${PLACE}/...${C_RESET}"

  step_begin "Prepare scratch (sync project)"
  copy_into_scratch
  step_ok

  step_begin "Ensure scratch CMakeLists"
  ensure_scratch_cmake
  step_ok

  step_begin "Refresh scratch build_exec block"
  remove_old_block_safe
  append_new_block
  step_ok

  step_begin "Configure ns-3"
  if [[ "${SKIP_BUILD}" == "1" ]]; then
    echo "[$SCRIPT_NAME] ${C_DIM}SKIP_BUILD=1 -> skipped${C_RESET}"
  else
    run_cmd "${RUN_LOG_DIR}/01_configure.log" bash -lc "cd '${NS3_ROOT}' && ./ns3 configure ${NS3_CONFIGURE_OPTS}"
  fi
  step_ok

  step_begin "Build ns-3"
  if [[ "${SKIP_BUILD}" == "1" ]]; then
    echo "[$SCRIPT_NAME] ${C_DIM}SKIP_BUILD=1 -> skipped${C_RESET}"
  else
    run_cmd "${RUN_LOG_DIR}/02_build.log" bash -lc "cd '${NS3_ROOT}' && ./ns3 build"
  fi
  step_ok

  step_begin "Run experiments (parallel)"
  TASKS=()

  if [[ "${#EXP_LIST[@]}" -eq 1 ]]; then
    e="${EXP_LIST[0]}"
    for ((k=1; k<=MULTIRUN; k++)); do
      TASKS+=("${e}:${PROFILE}:${k}")
    done
  else
    for e in "${EXP_LIST[@]}"; do
      TASKS+=("${e}:${PROFILE}:1")
    done
  fi

  OLD_TRAP="$(trap -p ERR || true)"
  trap - ERR

  set +e
  run_tasks_parallel "${TASKS[@]}"
  rc=$?
  set -e

  if [[ -n "${OLD_TRAP}" ]]; then
    eval "${OLD_TRAP}"
  else
    trap on_err ERR
  fi

  if [[ "${rc}" -ne 0 ]]; then
    CURRENT_LOG="${LAST_FAIL_LOG}"
    step_fail
  fi
  step_ok

  echo -e "[$SCRIPT_NAME] ${C_GRN}DONE${C_RESET} -> ${RESULTS_BASE_DIR}/${BAND}/${PLACE}/..."
}

main
