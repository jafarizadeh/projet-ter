#!/usr/bin/env bash
set -euo pipefail

die(){ echo "ERROR: $*" >&2; exit 2; }
need(){ command -v "$1" >/dev/null 2>&1 || die "Missing command: $1"; }

need find
need awk
need sort
need python3
need dirname
need sed

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

usage(){
  cat <<EOF
validate_baseline.sh — Validate baseline_dual_ap raw outputs

USAGE:
  $(basename "$0") [--root <path>] [--scenario <name>] [--out-csv <path>] [--quiet <0|1>] [--err-required <0|1>]

DEFAULTS:
  --scenario     dual-ap
  --root         \$PROJ_ROOT/data/raw/<scenario>/baseline
  --quiet        0
  --err-required 1   (err.txt must exist, but may be empty)

NOTES:
  - Primary data files (json/ping/timeline/meta/flags) must be non-empty.
  - *_err.txt files are allowed to be empty. By default they must exist.

EXAMPLES:
  $(basename "$0")
  $(basename "$0") --scenario dual-ap
  $(basename "$0") --root "$PROJ_ROOT/data/raw/dual-ap/baseline"
  $(basename "$0") --out-csv "$PROJ_ROOT/data/derived/baseline_validation.csv"
  $(basename "$0") --err-required 0   # for older datasets where err.txt were not created

EOF
}

SCENARIO="dual-ap"
ROOT=""
OUT_CSV=""
QUIET="0"
ERR_REQUIRED="1"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --scenario) SCENARIO="${2:-}"; shift 2 ;;
    --root) ROOT="${2:-}"; shift 2 ;;
    --out-csv) OUT_CSV="${2:-}"; shift 2 ;;
    --quiet) QUIET="${2:-}"; shift 2 ;;
    --err-required) ERR_REQUIRED="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown arg: $1 (use --help)" ;;
  esac
done

[[ "$QUIET" == "0" || "$QUIET" == "1" ]] || die "--quiet must be 0|1"
[[ "$ERR_REQUIRED" == "0" || "$ERR_REQUIRED" == "1" ]] || die "--err-required must be 0|1"

[[ -n "${ROOT:-}" ]] || ROOT="$PROJ_ROOT/data/raw/$SCENARIO/baseline"
[[ -d "$ROOT" ]] || die "Baseline root not found: $ROOT"

# Must be non-empty
REQ_NONEMPTY=(
  "00_meta.txt"
  "04b_bssid_timeline.csv"
  "05_ping_baseline_to_server.txt"
  "06_iperf3_tcp_DL.json"
  "07_iperf3_tcp_UL.json"
  "08_iperf3_under_load.json"
  "09_ping_under_load_to_AP.txt"
  "13_validity_flags.txt"
)

# Must exist (may be empty). If --err-required 0, we won't fail if missing.
REQ_EXIST_ERR=(
  "06_iperf3_tcp_DL_err.txt"
  "07_iperf3_tcp_UL_err.txt"
  "08_iperf3_under_load_err.txt"
)

# -------- discover run directories robustly --------
mapfile -t RUN_DIRS < <(
  find "$ROOT" -type f -name "13_validity_flags.txt" -print0 \
  | xargs -0 -n1 dirname \
  | sort -u
)
[[ ${#RUN_DIRS[@]} -gt 0 ]] || die "No run directories found under: $ROOT"

# -------- progress bar helpers --------
BAR_W=40
progress(){
  local cur="$1"
  local tot="$2"
  cur=$((cur+0))
  tot=$((tot+0))
  (( tot > 0 )) || tot=1

  local filled=$(( cur * BAR_W / tot ))
  (( filled < 0 )) && filled=0
  (( filled > BAR_W )) && filled=$BAR_W
  local empty=$(( BAR_W - filled ))

  printf -v bar "%*s" "$filled" ""
  bar="${bar// /#}"
  printf -v dots "%*s" "$empty" ""
  dots="${dots// /.}"

  printf "\r[%s%s] %d/%d" "$bar" "$dots" "$cur" "$tot"
}
progress_done(){ echo; }

py_validate='
import sys, os, json, re

run_dir = sys.argv[1]

def nonempty(p):
    return os.path.isfile(p) and os.path.getsize(p) > 0

def read_text(p):
    try:
        with open(p, "r", encoding="utf-8", errors="replace") as f:
            return f.read()
    except Exception:
        return ""

def parse_kv_file(p):
    d={}
    if not nonempty(p): return d
    for line in read_text(p).splitlines():
        if "=" in line:
            k,v=line.split("=",1)
            d[k.strip()] = v.strip()
    return d

MUTEX=re.compile(r"pthread_mutex_(lock|unlock)", re.I)
FATAL=re.compile(r"(iperf_errexit|interrupt - the client has terminated|^error\\b)", re.I)

def getp(j, path):
    cur=j
    for k in path:
        if not isinstance(cur, dict) or k not in cur:
            return None
        cur=cur[k]
    return cur

def iperf_ok(jpath, epath):
    mutex=fatal=json_error=False

    # err.txt checks (only if present & non-empty)
    if nonempty(epath):
        s=read_text(epath)
        mutex = bool(MUTEX.search(s))
        fatal = bool(FATAL.search(s))

    if not nonempty(jpath):
        return (False, "missing_or_empty_json", None, None)

    try:
        with open(jpath, "r", encoding="utf-8", errors="replace") as f:
            j=json.load(f)
    except Exception:
        return (False, "json_parse_failed", None, None)

    if "error" in j and str(j.get("error","")).strip():
        json_error=True

    connected = getp(j, ["start","connected"])
    intervals = j.get("intervals", None)

    bps = (
        getp(j, ["end","sum_received","bits_per_second"]) or
        getp(j, ["end","sum_sent","bits_per_second"]) or
        getp(j, ["end","sum","bits_per_second"])
    )

    proto = getp(j, ["start","test_start","protocol"])
    if isinstance(proto, str):
        proto = proto.upper()

    if mutex: return (False, "mutex_error_in_err_txt", bps, proto)
    if fatal: return (False, "fatal_error_in_err_txt", bps, proto)
    if json_error: return (False, "iperf_json_contains_error_field", bps, proto)
    if not isinstance(connected, list) or len(connected)==0: return (False, "start.connected_empty", bps, proto)
    if not isinstance(intervals, list) or len(intervals)==0: return (False, "intervals_empty", bps, proto)
    if not isinstance(bps, (int,float)) or bps<=0: return (False, "throughput_missing_or_zero", bps, proto)

    # UDP-aware minimal sanity (presence checks)
    if proto == "UDP":
        lp = (
            getp(j, ["end","sum","lost_percent"]) or
            getp(j, ["end","sum_received","lost_percent"]) or
            getp(j, ["end","sum_sent","lost_percent"])
        )
        jit = (
            getp(j, ["end","sum","jitter_ms"]) or
            getp(j, ["end","sum_received","jitter_ms"]) or
            getp(j, ["end","sum_sent","jitter_ms"])
        )
        if lp is None and jit is None:
            return (False, "udp_missing_loss_or_jitter_fields", bps, proto)

    return (True, "ok", bps, proto)

def mbps(bps):
    return "" if not isinstance(bps,(int,float)) else f"{bps/1e6:.2f}"

meta=parse_kv_file(os.path.join(run_dir,"00_meta.txt"))
flags=parse_kv_file(os.path.join(run_dir,"13_validity_flags.txt"))

dl=iperf_ok(os.path.join(run_dir,"06_iperf3_tcp_DL.json"), os.path.join(run_dir,"06_iperf3_tcp_DL_err.txt"))
ul=iperf_ok(os.path.join(run_dir,"07_iperf3_tcp_UL.json"), os.path.join(run_dir,"07_iperf3_tcp_UL_err.txt"))
un=iperf_ok(os.path.join(run_dir,"08_iperf3_under_load.json"), os.path.join(run_dir,"08_iperf3_under_load_err.txt"))

# If flags contain EMPTY_OR_MISSING markers, expose count
flags_txt = read_text(os.path.join(run_dir,"13_validity_flags.txt"))
missing_markers = len([ln for ln in flags_txt.splitlines() if ln.startswith("EMPTY_OR_MISSING=")])

print("run_id="+meta.get("run_id",""))
print("band="+meta.get("band",""))
print("position="+meta.get("position",""))
print("preset="+meta.get("preset",""))
print("profile="+meta.get("profile",""))
print("run_valid_flag="+flags.get("run_valid",""))
print("flags_missing_markers="+str(missing_markers))

print("tcp_dl_ok="+str(dl[0])); print("tcp_dl_reason="+dl[1]); print("tcp_dl_mbps="+mbps(dl[2])); print("tcp_dl_proto="+str(dl[3] or ""))
print("tcp_ul_ok="+str(ul[0])); print("tcp_ul_reason="+ul[1]); print("tcp_ul_mbps="+mbps(ul[2])); print("tcp_ul_proto="+str(ul[3] or ""))
print("under_ok="+str(un[0]));  print("under_reason="+un[1]);  print("under_mbps="+mbps(un[2]));  print("under_proto="+str(un[3] or ""))
'

echo "Baseline validator"
echo "Project root : $PROJ_ROOT"
echo "Scan root    : $ROOT"
echo "Runs found   : ${#RUN_DIRS[@]}"
echo "Err required : $ERR_REQUIRED (existence only; may be empty)"
[[ -n "${OUT_CSV:-}" ]] && echo "CSV output   : $OUT_CSV"
echo

# Prepare CSV (optional)
if [[ -n "${OUT_CSV:-}" ]]; then
  mkdir -p "$(dirname "$OUT_CSV")"
  echo "run_dir,run_id,band,position,preset,profile,status,reasons,dl_mbps,ul_mbps,under_mbps,dl_proto,ul_proto,under_proto,run_valid_flag,flags_missing_markers" >"$OUT_CSV"
fi

total=${#RUN_DIRS[@]}
ok=0; fail=0
i=0

declare -A REASON_HIST=()

[[ "$QUIET" == "1" ]] || progress 0 "$total"

for rd in "${RUN_DIRS[@]}"; do
  i=$((i+1))
  [[ "$QUIET" == "1" ]] || progress "$i" "$total"

  missing=()

  # Must be non-empty
  for f in "${REQ_NONEMPTY[@]}"; do
    [[ -s "$rd/$f" ]] || missing+=("$f")
  done

  # Err files: existence only, may be empty
  if [[ "$ERR_REQUIRED" == "1" ]]; then
    for f in "${REQ_EXIST_ERR[@]}"; do
      [[ -f "$rd/$f" ]] || missing+=("$f")
    done
  fi

  kv="$(python3 - "$rd" <<PY
${py_validate}
PY
)"

  getv(){ echo "$kv" | awk -F= -v k="$1" '$1==k{print substr($0,index($0,"=")+1); exit}'; }

  run_id="$(getv run_id)"
  band="$(getv band)"
  pos="$(getv position)"
  preset="$(getv preset)"
  prof="$(getv profile)"

  rv="$(getv run_valid_flag)"
  mm="$(getv flags_missing_markers)"

  dl_ok="$(getv tcp_dl_ok)"; dl_reason="$(getv tcp_dl_reason)"; dl_mbps="$(getv tcp_dl_mbps)"; dl_proto="$(getv tcp_dl_proto)"
  ul_ok="$(getv tcp_ul_ok)"; ul_reason="$(getv tcp_ul_reason)"; ul_mbps="$(getv tcp_ul_mbps)"; ul_proto="$(getv tcp_ul_proto)"
  un_ok="$(getv under_ok)";  un_reason="$(getv under_reason)";  un_mbps="$(getv under_mbps)";  un_proto="$(getv under_proto)"

  status="OK"; reasons=()

  if [[ ${#missing[@]} -gt 0 ]]; then status="FAIL"; reasons+=("missing:${missing[*]}"); fi
  if [[ "$rv" != "1" ]]; then status="FAIL"; reasons+=("baseline_run_valid_flag=$rv"); fi
  if [[ "${mm:-0}" != "0" ]]; then status="FAIL"; reasons+=("flags_empty_or_missing_markers=$mm"); fi
  if [[ "$dl_ok" != "True" ]]; then status="FAIL"; reasons+=("tcp_dl:$dl_reason"); fi
  if [[ "$ul_ok" != "True" ]]; then status="FAIL"; reasons+=("tcp_ul:$ul_reason"); fi
  if [[ "$un_ok" != "True" ]]; then status="FAIL"; reasons+=("under:$un_reason"); fi

  if [[ "$status" == "FAIL" ]]; then
    for r in "${reasons[@]}"; do
      key="$r"
      key="${key%%:*}"
      key="${key%%=*}"
      REASON_HIST["$key"]=$(( ${REASON_HIST["$key"]:-0} + 1 ))
    done
  fi

  if [[ -n "${OUT_CSV:-}" ]]; then
    esc(){ local s="${1:-}"; s="${s//\"/\"\"}"; printf "\"%s\"" "$s"; }
    {
      printf "%s," "$(esc "$rd")"
      printf "%s," "$(esc "$run_id")"
      printf "%s," "$(esc "$band")"
      printf "%s," "$(esc "$pos")"
      printf "%s," "$(esc "$preset")"
      printf "%s," "$(esc "$prof")"
      printf "%s," "$(esc "$status")"
      printf "%s," "$(esc "${reasons[*]}")"
      printf "%s," "$(esc "$dl_mbps")"
      printf "%s," "$(esc "$ul_mbps")"
      printf "%s," "$(esc "$un_mbps")"
      printf "%s," "$(esc "$dl_proto")"
      printf "%s," "$(esc "$ul_proto")"
      printf "%s," "$(esc "$un_proto")"
      printf "%s," "$(esc "$rv")"
      printf "%s\n" "$(esc "$mm")"
    } >>"$OUT_CSV"
  fi

  if [[ "$status" == "OK" ]]; then
    ok=$((ok+1))
  else
    fail=$((fail+1))
    if [[ "$QUIET" != "1" ]]; then progress_done; fi
    printf "❌ %s  %s/%s/%s/%s\n" "${run_id:-$(basename "$rd")}" "${band:-?}" "${pos:-?}" "${preset:-?}" "${prof:-?}"
    printf "   reasons: %s\n" "${reasons[*]}"
    printf "   dl=%s Mbps (%s)  ul=%s Mbps (%s)  under=%s Mbps (%s)\n\n" \
      "${dl_mbps:-}" "${dl_reason:-}" "${ul_mbps:-}" "${ul_reason:-}" "${un_mbps:-}" "${un_reason:-}"
    [[ "$QUIET" == "1" ]] || progress "$i" "$total"
  fi
done

[[ "$QUIET" == "1" ]] || progress_done
echo "Summary: OK=$ok  FAIL=$fail  TOTAL=$total"
echo

if [[ $fail -gt 0 ]]; then
  echo "Failure reason histogram:"
  for k in "${!REASON_HIST[@]}"; do
    printf "%s %s\n" "${REASON_HIST[$k]}" "$k"
  done | sort -nr | awk '{printf "  %-32s : %d\n", $2, $1}'
  echo
fi

[[ $fail -gt 0 ]] && exit 3 || exit 0