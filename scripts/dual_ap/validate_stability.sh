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
need xargs

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"

usage(){
  cat <<EOF
validate_stability.sh — Validate stability_dual_ap raw outputs (goal-focused)

USAGE:
  $(basename "$0") [--campaign <name>] [--band <2p4g|5g>] [--root <path>]
                   [--out-csv <path>] [--quiet <0|1>]
                   [--min-json <N>] [--allow-fail <0|1>]
                   [--min-cov-sec <sec>] [--max-ping-loss <pct>]

DEFAULTS:
  --campaign      autb
  --band          (empty = scan all bands under campaign)
  --root          \$PROJ_ROOT/data/raw/dual-ap/stability/<campaign>[/<band>]
  --quiet         0
  --min-json      1    (at least N chunks must have a valid iperf.json)
  --allow-fail    0    (0=strict: no failed chunks allowed; 1=best-effort)
  --min-cov-sec   0    (0=disabled; uses iperf test duration per chunk)
  --max-ping-loss 100  (100=disabled)

WHAT IT CHECKS (goal-focused):
  - Each run root is discovered by presence of 00_meta.txt
  - Run must contain timeseries/chunks/chunk_*/ with iperf.json + qc_flags.txt
  - iperf.json must be parseable, must not contain "error", must have intervals, throughput > 0
  - Optional: enforce minimum total coverage seconds (sum of chunk durations from iperf json)
  - Optional: enforce ping loss upper bound (if ping files exist)

EXAMPLES:
  $(basename "$0")
  $(basename "$0") --band 5g
  $(basename "$0") --campaign autb --band 2p4g
  $(basename "$0") --min-json 10 --allow-fail 1
  $(basename "$0") --min-cov-sec 14400   # e.g., 4h target
  $(basename "$0") --out-csv "\$PROJ_ROOT/data/validated/validate_stability.csv"

EOF
}

CAMPAIGN="autb"
BAND=""
ROOT=""
OUT_CSV=""
QUIET="0"
MIN_JSON="1"
ALLOW_FAIL="0"
MIN_COV_SEC="0"
MAX_PING_LOSS="100"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --campaign) CAMPAIGN="${2:-}"; shift 2 ;;
    --band) BAND="${2:-}"; shift 2 ;;
    --root) ROOT="${2:-}"; shift 2 ;;
    --out-csv) OUT_CSV="${2:-}"; shift 2 ;;
    --quiet) QUIET="${2:-}"; shift 2 ;;
    --min-json) MIN_JSON="${2:-}"; shift 2 ;;
    --allow-fail) ALLOW_FAIL="${2:-}"; shift 2 ;;
    --min-cov-sec) MIN_COV_SEC="${2:-}"; shift 2 ;;
    --max-ping-loss) MAX_PING_LOSS="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown arg: $1 (use --help)" ;;
  esac
done

[[ "$QUIET" == "0" || "$QUIET" == "1" ]] || die "--quiet must be 0|1"
[[ "$ALLOW_FAIL" == "0" || "$ALLOW_FAIL" == "1" ]] || die "--allow-fail must be 0|1"
[[ "$MIN_JSON" =~ ^[0-9]+$ ]] || die "--min-json must be integer >=0"
[[ "$MIN_COV_SEC" =~ ^[0-9]+$ ]] || die "--min-cov-sec must be integer >=0"
[[ "$MAX_PING_LOSS" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "--max-ping-loss must be number"

if [[ -z "${ROOT:-}" ]]; then
  ROOT="$PROJ_ROOT/data/raw/dual-ap/stability/$CAMPAIGN"
  [[ -n "${BAND:-}" ]] && ROOT="$ROOT/$BAND"
fi
[[ -d "$ROOT" ]] || die "Stability root not found: $ROOT"

# -------- discover run directories (RUN ROOT = directory that contains 00_meta.txt) --------
mapfile -t RUN_DIRS < <(
  find "$ROOT" -type f -name "00_meta.txt" -print0 \
  | xargs -0 -r -n1 dirname \
  | sort -u
)
[[ ${#RUN_DIRS[@]} -gt 0 ]] || die "No run directories found under: $ROOT (expected 00_meta.txt)"

# -------- progress bar helpers --------
BAR_W=40
progress(){
  local cur="$1" tot="$2"
  cur=$((cur+0)); tot=$((tot+0))
  (( tot > 0 )) || tot=1
  local filled=$(( cur * BAR_W / tot ))
  (( filled < 0 )) && filled=0
  (( filled > BAR_W )) && filled=$BAR_W
  local empty=$(( BAR_W - filled ))
  printf -v bar "%*s" "$filled" ""; bar="${bar// /#}"
  printf -v dots "%*s" "$empty" ""; dots="${dots// /.}"
  printf "\r[%s%s] %d/%d" "$bar" "$dots" "$cur" "$tot"
}
progress_done(){ echo; }

py_validate='
import sys, os, json, re

run_dir = sys.argv[1]
min_json = int(sys.argv[2])
allow_fail = int(sys.argv[3])
min_cov_sec = int(sys.argv[4])
max_ping_loss = float(sys.argv[5])

def nonempty(p): return os.path.isfile(p) and os.path.getsize(p) > 0
def read_text(p):
    try:
        with open(p,"r",encoding="utf-8",errors="replace") as f: return f.read()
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
        if not isinstance(cur, dict) or k not in cur: return None
        cur=cur[k]
    return cur

def iperf_ok(jpath, epath):
    mutex=fatal=json_error=False

    if nonempty(epath):
        s=read_text(epath)
        mutex = bool(MUTEX.search(s))
        fatal = bool(FATAL.search(s))

    if not nonempty(jpath):
        return (False, "missing_or_empty_json", None, None, None)

    try:
        with open(jpath, "r", encoding="utf-8", errors="replace") as f:
            j=json.load(f)
    except Exception:
        return (False, "json_parse_failed", None, None, None)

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
    if isinstance(proto, str): proto = proto.upper()

    dur = getp(j, ["start","test_start","duration"])
    if not isinstance(dur, (int,float)) or dur <= 0:
        # fallback: sometimes duration is elsewhere or missing; keep None
        dur = None

    if mutex: return (False, "mutex_error_in_err_txt", bps, proto, dur)
    if fatal: return (False, "fatal_error_in_err_txt", bps, proto, dur)
    if json_error: return (False, "iperf_json_contains_error_field", bps, proto, dur)
    if not isinstance(connected, list) or len(connected)==0: return (False, "start.connected_empty", bps, proto, dur)
    if not isinstance(intervals, list) or len(intervals)==0: return (False, "intervals_empty", bps, proto, dur)
    if not isinstance(bps, (int,float)) or bps<=0: return (False, "throughput_missing_or_zero", bps, proto, dur)

    # UDP minimal presence checks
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
            return (False, "udp_missing_loss_or_jitter_fields", bps, proto, dur)

    return (True, "ok", bps, proto, dur)

def mbps(bps):
    return "" if not isinstance(bps,(int,float)) else f"{bps/1e6:.2f}"

def parse_ping_loss_pct(p):
    # typical ping summary line: "X packets transmitted, Y received, Z% packet loss, time ..."
    if not nonempty(p): return None
    s=read_text(p)
    m=re.search(r"(\\d+(?:\\.\\d+)?)%\\s*packet\\s*loss", s)
    if not m: return None
    try: return float(m.group(1))
    except: return None

meta = parse_kv_file(os.path.join(run_dir,"00_meta.txt"))

# Locate chunks
chunks_root = os.path.join(run_dir,"timeseries","chunks")
chunk_dirs=[]
if os.path.isdir(chunks_root):
    for name in sorted(os.listdir(chunks_root)):
        if name.startswith("chunk_"):
            d=os.path.join(chunks_root,name)
            if os.path.isdir(d):
                chunk_dirs.append(d)

# Basic run-level missing
missing=[]
if not nonempty(os.path.join(run_dir,"00_meta.txt")): missing.append("00_meta.txt")
if not os.path.isdir(os.path.join(run_dir,"timeseries")): missing.append("timeseries/")
if not nonempty(os.path.join(run_dir,"timeseries","chunk_index.tsv")): missing.append("timeseries/chunk_index.tsv")
if not os.path.isdir(chunks_root): missing.append("timeseries/chunks/")
if len(chunk_dirs)==0: missing.append("timeseries/chunks/chunk_*")

# Validate chunks
ok_chunks=0
fail_chunks=0
total_chunks=len(chunk_dirs)
reasons=set()
total_cov=0.0

ping_worst=None

for cd in chunk_dirs:
    jpath=os.path.join(cd,"iperf.json")
    epath=os.path.join(cd,"iperf_err.txt")
    qpath=os.path.join(cd,"qc_flags.txt")

    if not nonempty(qpath):
        fail_chunks += 1
        reasons.add("chunk_missing_or_empty_qc_flags")
        continue

    ok, why, bps, proto, dur = iperf_ok(jpath, epath)
    if ok:
        ok_chunks += 1
        if isinstance(dur,(int,float)) and dur>0:
            total_cov += float(dur)
    else:
        fail_chunks += 1
        reasons.add("iperf:"+why)

    # ping loss (optional)
    for pn in ("ping_under_load_to_AP.txt", "ping_under_load_to_server.txt"):
        pl=parse_ping_loss_pct(os.path.join(cd,pn))
        if pl is not None:
            ping_worst = pl if ping_worst is None else max(ping_worst, pl)

# Goal-focused decisions
status="OK"
why_list=[]

if missing:
    status="FAIL"
    why_list.append("missing:"+" ".join(missing))

if ok_chunks < min_json:
    status="FAIL"
    why_list.append(f"ok_chunks<{min_json}")

if allow_fail == 0 and fail_chunks > 0:
    status="FAIL"
    why_list.append(f"failed_chunks={fail_chunks}")

if min_cov_sec > 0:
    if total_cov < float(min_cov_sec):
        status="FAIL"
        why_list.append(f"coverage<{min_cov_sec}s")

if max_ping_loss < 100.0 and ping_worst is not None:
    if ping_worst > max_ping_loss:
        status="FAIL"
        why_list.append(f"ping_loss>{max_ping_loss}%")

# Print KV output for bash
def out(k,v): print(f"{k}={v}")

out("run_id", meta.get("run_id",""))
out("band", meta.get("band",""))
out("position", meta.get("position",""))
out("preset", meta.get("preset",""))
out("profile", meta.get("profile",""))

out("status", status)
out("reasons", " ".join(why_list) if why_list else "")

out("chunks_total", str(total_chunks))
out("chunks_ok", str(ok_chunks))
out("chunks_fail", str(fail_chunks))
out("coverage_sec", str(int(round(total_cov))) if total_cov>0 else "0")

out("ping_worst_loss_pct", "" if ping_worst is None else f"{ping_worst:.2f}")

# also emit a compact reason set for debugging (not necessarily fatal)
out("chunk_reason_set", ",".join(sorted(reasons)) if reasons else "")
'

echo "Stability validator"
echo "Project root : $PROJ_ROOT"
echo "Scan root    : $ROOT"
echo "Runs found   : ${#RUN_DIRS[@]}"
echo "Err required : 0 (existence only; may be empty, best-effort)"
echo "min_json     : $MIN_JSON"
echo "allow_fail   : $ALLOW_FAIL"
echo "min_cov_sec  : $MIN_COV_SEC (0=disabled)"
echo "max_ping_loss: $MAX_PING_LOSS (100=disabled)"
echo

if [[ -n "${OUT_CSV:-}" ]]; then
  mkdir -p "$(dirname "$OUT_CSV")"
  echo "run_dir,run_id,band,position,preset,profile,status,reasons,chunks_total,chunks_ok,chunks_fail,coverage_sec,ping_worst_loss_pct,chunk_reason_set" >"$OUT_CSV"
fi

total=${#RUN_DIRS[@]}
ok=0; fail=0
i=0

declare -A REASON_HIST=()

[[ "$QUIET" == "1" ]] || progress 0 "$total"

for rd in "${RUN_DIRS[@]}"; do
  i=$((i+1))
  [[ "$QUIET" == "1" ]] || progress "$i" "$total"

  kv="$(python3 - "$rd" "$MIN_JSON" "$ALLOW_FAIL" "$MIN_COV_SEC" "$MAX_PING_LOSS" <<PY
${py_validate}
PY
)"

  getv(){ echo "$kv" | awk -F= -v k="$1" '$1==k{print substr($0,index($0,"=")+1); exit}'; }

  run_id="$(getv run_id)"
  band="$(getv band)"
  pos="$(getv position)"
  preset="$(getv preset)"
  prof="$(getv profile)"

  status="$(getv status)"
  reasons="$(getv reasons)"

  ct="$(getv chunks_total)"
  co="$(getv chunks_ok)"
  cf="$(getv chunks_fail)"
  cov="$(getv coverage_sec)"
  pwl="$(getv ping_worst_loss_pct)"
  crs="$(getv chunk_reason_set)"

  # Optional filter by --band (when ROOT is campaign-wide)
  if [[ -n "${BAND:-}" ]]; then
    # if meta band mismatches, skip (do not count)
    if [[ -n "${band:-}" && "${band}" != "${BAND}" ]]; then
      continue
    fi
  fi

  if [[ "$status" == "OK" ]]; then
    ok=$((ok+1))
  else
    fail=$((fail+1))
    if [[ "$QUIET" != "1" ]]; then progress_done; fi

    printf "❌ %s  %s/%s/%s/%s\n" \
      "${run_id:-$(basename "$rd")}" "${band:-?}" "${pos:-?}" "${preset:-?}" "${prof:-?}"
    printf "   reasons: %s\n" "${reasons:-}"
    printf "   chunks: total=%s ok=%s fail=%s  coverage=%ss  ping_worst_loss=%s%%\n" \
      "${ct:-?}" "${co:-?}" "${cf:-?}" "${cov:-?}" "${pwl:-?}"
    [[ -n "${crs:-}" ]] && printf "   detail: %s\n" "${crs}"
    echo

    # histogram by primary reason token
    if [[ -n "${reasons:-}" ]]; then
      for tok in $reasons; do
        key="$tok"
        key="${key%%:*}"
        REASON_HIST["$key"]=$(( ${REASON_HIST["$key"]:-0} + 1 ))
      done
    else
      REASON_HIST["unknown"]=$(( ${REASON_HIST["unknown"]:-0} + 1 ))
    fi

    [[ "$QUIET" == "1" ]] || progress "$i" "$total"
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
      printf "%s," "$(esc "$reasons")"
      printf "%s," "$(esc "$ct")"
      printf "%s," "$(esc "$co")"
      printf "%s," "$(esc "$cf")"
      printf "%s," "$(esc "$cov")"
      printf "%s," "$(esc "$pwl")"
      printf "%s\n" "$(esc "$crs")"
    } >>"$OUT_CSV"
  fi
done

[[ "$QUIET" == "1" ]] || progress_done
echo "Summary: OK=$ok  FAIL=$fail  TOTAL=$((ok+fail))"
echo

if [[ $fail -gt 0 ]]; then
  echo "Failure reason histogram:"
  for k in "${!REASON_HIST[@]}"; do
    printf "%s %s\n" "${REASON_HIST[$k]}" "$k"
  done | sort -nr | awk '{printf "  %-32s : %d\n", $2, $1}'
  echo
fi

[[ $fail -gt 0 ]] && exit 3 || exit 0