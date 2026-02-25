#!/usr/bin/env bash
set -euo pipefail

die(){ echo "ERROR: $*" >&2; exit 2; }
need(){ command -v "$1" >/dev/null 2>&1 || die "Missing command: $1"; }

need find
need awk
need sort
need python3

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
ROOT="$PROJ_ROOT/data/raw/dual-ap/baseline"
[[ -d "$ROOT" ]] || die "Baseline root not found: $ROOT"

REQ_FILES=(
  "00_meta.txt"
  "04b_bssid_timeline.csv"
  "05_ping_baseline_to_server.txt"
  "06_iperf3_tcp_DL.json"
  "07_iperf3_tcp_UL.json"
  "08_iperf3_under_load.json"
  "09_ping_under_load_to_AP.txt"
  "13_validity_flags.txt"
)

mapfile -t RUN_DIRS < <(
  find "$ROOT" -type f -name "00_meta.txt" -print0 \
  | xargs -0 -I{} bash -lc 'd="$(dirname "{}")"; [[ -f "$d/13_validity_flags.txt" ]] && echo "$d"' \
  | sort -u
)
[[ ${#RUN_DIRS[@]} -gt 0 ]] || die "No run directories found under: $ROOT"

# -------- progress bar helpers --------
BAR_W=40
progress(){
  local cur="$1"
  local tot="$2"

  # enforce integer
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
import sys, os, json, csv, re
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

def iperf_ok(jpath, epath):
    mutex=fatal=json_error=False
    if nonempty(epath):
        s=read_text(epath)
        mutex = bool(MUTEX.search(s))
        fatal = bool(FATAL.search(s))

    if not nonempty(jpath):
        return (False, "missing_or_empty_json", None)
    try:
        with open(jpath, "r", encoding="utf-8", errors="replace") as f:
            j=json.load(f)
    except Exception:
        return (False, "json_parse_failed", None)

    if "error" in j and str(j.get("error","")).strip():
        json_error=True

    connected = j.get("start", {}).get("connected", None)
    intervals = j.get("intervals", None)

    def getp(path):
        cur=j
        for k in path:
            if not isinstance(cur, dict) or k not in cur:
                return None
            cur=cur[k]
        return cur

    bps = getp(["end","sum_received","bits_per_second"]) or getp(["end","sum_sent","bits_per_second"]) or getp(["end","sum","bits_per_second"])

    if mutex: return (False, "mutex_error_in_err_txt", bps)
    if fatal: return (False, "fatal_error_in_err_txt", bps)
    if json_error: return (False, "iperf_json_contains_error_field", bps)
    if not isinstance(connected, list) or len(connected)==0: return (False, "start.connected_empty", bps)
    if not isinstance(intervals, list) or len(intervals)==0: return (False, "intervals_empty", bps)
    if not isinstance(bps, (int,float)) or bps<=0: return (False, "throughput_missing_or_zero", bps)

    return (True, "ok", bps)

def mbps(bps):
    return "" if not isinstance(bps,(int,float)) else f"{bps/1e6:.2f}"

meta=parse_kv_file(os.path.join(run_dir,"00_meta.txt"))
flags=parse_kv_file(os.path.join(run_dir,"13_validity_flags.txt"))

dl=iperf_ok(os.path.join(run_dir,"06_iperf3_tcp_DL.json"), os.path.join(run_dir,"06_iperf3_tcp_DL_err.txt"))
ul=iperf_ok(os.path.join(run_dir,"07_iperf3_tcp_UL.json"), os.path.join(run_dir,"07_iperf3_tcp_UL_err.txt"))
un=iperf_ok(os.path.join(run_dir,"08_iperf3_under_load.json"), os.path.join(run_dir,"08_iperf3_under_load_err.txt"))

print("run_id="+meta.get("run_id",""))
print("band="+meta.get("band",""))
print("position="+meta.get("position",""))
print("preset="+meta.get("preset",""))
print("profile="+meta.get("profile",""))
print("run_valid_flag="+flags.get("run_valid",""))
print("tcp_dl_ok="+str(dl[0])); print("tcp_dl_reason="+dl[1]); print("tcp_dl_mbps="+mbps(dl[2]))
print("tcp_ul_ok="+str(ul[0])); print("tcp_ul_reason="+ul[1]); print("tcp_ul_mbps="+mbps(ul[2]))
print("under_ok="+str(un[0]));  print("under_reason="+un[1]);  print("under_mbps="+mbps(un[2]))
'

echo "Baseline validator (CLI-only, no args)"
echo "Project root : $PROJ_ROOT"
echo "Scan root    : $ROOT"
echo "Runs found   : ${#RUN_DIRS[@]}"
echo

total=${#RUN_DIRS[@]}
ok=0; fail=0
i=0

# show bar immediately
progress 0 "$total"

for rd in "${RUN_DIRS[@]}"; do
  i=$((i+1))
  progress "$i" "$total"

  missing=()
  for f in "${REQ_FILES[@]}"; do
    [[ -s "$rd/$f" ]] || missing+=("$f")
  done

  kv="$(python3 - "$rd" <<PY
import sys
run_dir = sys.argv[1]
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
  dl_ok="$(getv tcp_dl_ok)"; dl_reason="$(getv tcp_dl_reason)"; dl_mbps="$(getv tcp_dl_mbps)"
  ul_ok="$(getv tcp_ul_ok)"; ul_reason="$(getv tcp_ul_reason)"; ul_mbps="$(getv tcp_ul_mbps)"
  un_ok="$(getv under_ok)";  un_reason="$(getv under_reason)";  un_mbps="$(getv under_mbps)"

  status="OK"; reasons=()

  if [[ ${#missing[@]} -gt 0 ]]; then status="FAIL"; reasons+=("missing:${missing[*]}"); fi
  if [[ "$rv" != "1" ]]; then status="FAIL"; reasons+=("baseline_run_valid_flag=$rv"); fi
  if [[ "$dl_ok" != "True" ]]; then status="FAIL"; reasons+=("tcp_dl:$dl_reason"); fi
  if [[ "$ul_ok" != "True" ]]; then status="FAIL"; reasons+=("tcp_ul:$ul_reason"); fi
  if [[ "$un_ok" != "True" ]]; then status="FAIL"; reasons+=("under:$un_reason"); fi

  # Collect results; print only failures immediately (so output doesn't explode)
  if [[ "$status" == "OK" ]]; then
    ok=$((ok+1))
  else
    fail=$((fail+1))
    progress_done
    printf "❌ %s  %s/%s/%s/%s\n" "${run_id:-$(basename "$rd")}" "${band:-?}" "${pos:-?}" "${preset:-?}" "${prof:-?}"
    printf "   reasons: %s\n\n" "${reasons[*]}"
    # resume bar line
    progress "$i" "$total"
  fi
done

progress_done
echo "Summary: OK=$ok  FAIL=$fail  TOTAL=$total"
[[ $fail -gt 0 ]] && exit 3 || exit 0