#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# env_probe.sh — generate ONE runnable env for current Wi-Fi
#
# Usage:
#   ./scripts/env_probe.sh <ap_name> [--allow-band-mismatch]
#
# Output:
#   <project_root>/env/generated/<ap_name>.env
#
# Guarantees:
#   - Includes env/common.env
#   - Adds LIVE facts (SSID/BSSID/FREQ/BAND)
#   - Writes concrete runnable vars for scripts:
#       SSID, IFACE, SERVER_IP, IPERF_PORT, AP_IP
#   - AP_IP is mapped from BSSID -> (AP1/AP2) -> mgmt IP (AUT-B),
#     NOT the gateway. If mapping fails -> AP_IP left empty.
#
# Note:
#   - SERVER_IP and IPERF_PORT are read from common.env defaults (stable).
#   - We intentionally DO NOT use positional $10/$11 to avoid zsh/bash issues.
# ============================================================

die() { echo "ERROR: $*" >&2; exit 2; }
warn() { echo "WARN : $*" >&2; }
need_cmd() { command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }

need_cmd awk
need_cmd sed
need_cmd grep
need_cmd ip
need_cmd iw
need_cmd date
need_cmd mkdir
need_cmd tr

usage() {
  cat <<EOF
Usage:
  $0 <ap_name> [--allow-band-mismatch]

Examples:
  $0 AUT_B_5G_R2
  $0 AUT_B_5G_R2 --allow-band-mismatch

Reads:
  <project_root>/env/common.env

Writes:
  <project_root>/env/generated/<ap_name>.env
EOF
}

# -----------------------------
# CLI
# -----------------------------
ALLOW_BAND_MISMATCH=0
AP_NAME_IN=""

[[ $# -ge 1 ]] || { usage; exit 2; }

while [[ $# -gt 0 ]]; do
  case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    --allow-band-mismatch) ALLOW_BAND_MISMATCH=1; shift ;;
    --*) die "Unknown option: $1" ;;
    *)
      if [[ -z "${AP_NAME_IN:-}" ]]; then
        AP_NAME_IN="$1"
      else
        die "Unexpected extra argument: $1"
      fi
      shift
      ;;
  esac
done

[[ -n "${AP_NAME_IN:-}" ]] || die "ap_name is required. Example: $0 AUT_B_5G_R2"

# -----------------------------
# Resolve project root robustly
# Walk upwards until env/common.env is found.
# -----------------------------
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROBE_DIR="$SCRIPT_DIR"

PROJ_ROOT=""
for _ in 0 1 2 3 4 5; do
  if [[ -f "$PROBE_DIR/env/common.env" ]]; then
    PROJ_ROOT="$PROBE_DIR"
    break
  fi
  PROBE_DIR="$(cd -- "$PROBE_DIR/.." && pwd)"
done

[[ -n "${PROJ_ROOT:-}" ]] || die "Could not locate project root (env/common.env not found when walking up from $SCRIPT_DIR)."

COMMON_ENV="$PROJ_ROOT/env/common.env"
[[ -f "$COMMON_ENV" ]] || die "Required common env not found: $COMMON_ENV"

OUT_DIR="$PROJ_ROOT/env/generated"
mkdir -p "$OUT_DIR"
OUT_FILE="$OUT_DIR/${AP_NAME_IN}.env"

# -----------------------------
# Helpers
# -----------------------------

# .env reader (first matching key wins)
env_get_from_file() {
  local file="$1" key="$2"
  awk -F'=' -v k="$key" '
    $0 ~ /^[[:space:]]*#/ {next}
    $0 !~ /=/ {next}
    {
      kk=$1
      sub(/^[[:space:]]+|[[:space:]]+$/, "", kk)
      if (kk==k) {
        vv=$0
        sub(/^[^=]*=/, "", vv)
        sub(/^[[:space:]]+/, "", vv)
        sub(/[[:space:]]+$/, "", vv)
        gsub(/^"|"$/, "", vv)
        gsub(/^'\''|'\''$/, "", vv)
        print vv
        exit
      }
    }
  ' "$file" 2>/dev/null || true
}

pick_iface() {
  local from_common="$1"
  if [[ -n "$from_common" ]]; then
    echo "$from_common"
    return
  fi
  iw dev 2>/dev/null | awk '$1=="Interface"{print $2; exit}' || true
}

band_from_freq() {
  local f="$1"
  [[ -n "${f:-}" ]] || { echo ""; return; }
  awk -v mhz="$f" '
    BEGIN {
      mhz += 0
      if      (mhz>=2400 && mhz<=2500) print "2p4g";
      else if (mhz>=4900 && mhz<=5900) print "5g";
      else if (mhz>=5925 && mhz<=7125) print "6g";
      else print "";
    }
  '
}

band_hint_from_name() {
  local n="${1,,}"
  n="$(echo "$n" | tr '.' 'p')"  # 2.4 -> 2p4
  if echo "$n" | grep -Eq '(^|[^a-z0-9])(2p4g|24g|2p4ghz|24ghz|2g4)([^a-z0-9]|$)'; then echo "2p4g"; return; fi
  if echo "$n" | grep -Eq '(^|[^a-z0-9])(5g|5ghz)([^a-z0-9]|$)'; then echo "5g"; return; fi
  if echo "$n" | grep -Eq '(^|[^a-z0-9])(6g|6ghz)([^a-z0-9]|$)'; then echo "6g"; return; fi
  echo ""
}

# Case-insensitive CSV contains (exact element match)
csv_contains_ci() {
  local csv="${1,,}"
  local needle="${2,,}"
  [[ -n "$csv" && -n "$needle" ]] || return 1
  csv="${csv// /}"
  echo ",$csv," | grep -q ",$needle,"
}

# Map BSSID to AP mgmt IP (AUT-B)
map_ap_mgmt_ip_from_bssid() {
  local bssid="${1,,}"
  local ap1_csv ap2_csv ap1_ip ap2_ip
  ap1_csv="$(env_get_from_file "$COMMON_ENV" "AP1_BSSIDS_CSV_DEFAULT")"
  ap2_csv="$(env_get_from_file "$COMMON_ENV" "AP2_BSSIDS_CSV_DEFAULT")"
  ap1_ip="$(env_get_from_file "$COMMON_ENV" "AP1_MGMT_IP_DEFAULT")"
  ap2_ip="$(env_get_from_file "$COMMON_ENV" "AP2_MGMT_IP_DEFAULT")"

  if csv_contains_ci "$ap1_csv" "$bssid"; then
    echo "$ap1_ip"; return 0
  fi
  if csv_contains_ci "$ap2_csv" "$bssid"; then
    echo "$ap2_ip"; return 0
  fi
  echo ""  # unknown
}

write_env_file() {
  local out="$1"
  local ap_name="$2"
  local ssid="$3"
  local iface="$4"
  local bssid="$5"
  local ap_ip="$6"
  local freq="$7"
  local band="$8"
  local band_hint="$9"

  # Read stable endpoints from common.env (avoid positional $10/$11 bugs)
  local server_ip iperf_port
  server_ip="$(env_get_from_file "$COMMON_ENV" "SERVER_IP_DEFAULT")"
  iperf_port="$(env_get_from_file "$COMMON_ENV" "IPERF_PORT_DEFAULT")"

  [[ -n "${server_ip:-}" ]] || server_ip=""
  [[ -n "${iperf_port:-}" ]] || iperf_port=""

  {
    echo "# Auto-generated by scripts/env_probe.sh"
    echo "# created_utc=$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
    echo "# project_root=$PROJ_ROOT"
    echo "# source_common_env=$COMMON_ENV"
    echo "# ap_name=$ap_name"
    echo "# band_hint_from_name=${band_hint:-}"
    echo "# live_freq_mhz=${freq:-}"
    echo "# live_band_detected=${band:-}"
    echo ""

    cat "$COMMON_ENV"
    echo ""

    echo "# ---- live overrides (current connected network) ----"
    echo "PROJ_ROOT=\"$PROJ_ROOT\""
    echo "AP_NAME=\"$ap_name\""

    # Concrete runnable vars (IMPORTANT)
    echo "IFACE=\"$iface\""
    echo "SSID=\"$ssid\""
    echo "BSSID_LIVE=\"$bssid\""
    [[ -n "$band" ]] && echo "BAND=\"$band\"" || echo "BAND=\"\""
    [[ -n "$freq" ]] && echo "FREQ_MHZ=\"$freq\"" || echo "FREQ_MHZ=\"\""

    echo "SERVER_IP=\"$server_ip\""
    echo "IPERF_PORT=\"$iperf_port\""

    # AP_IP: mgmt IP if mapped, else empty (force user to set/override)
    [[ -n "$ap_ip" ]] && echo "AP_IP=\"$ap_ip\"" || echo "AP_IP=\"\""

    echo ""
    echo "# Backward-compatible defaults (optional; some scripts use *_DEFAULT)"
    echo "AP_NAME_DEFAULT=\"$ap_name\""
    [[ -n "$band"  ]] && echo "BAND_DEFAULT=\"$band\""         || echo "BAND_DEFAULT=\"\""
    [[ -n "$ssid"  ]] && echo "SSID_DEFAULT=\"$ssid\""         || echo "SSID_DEFAULT=\"\""
    [[ -n "$iface" ]] && echo "IFACE_DEFAULT=\"$iface\""       || echo "IFACE_DEFAULT=\"\""
    [[ -n "$bssid" ]] && echo "BSSID_DEFAULT=\"$bssid\""       || echo "BSSID_DEFAULT=\"\""
    [[ -n "$ap_ip" ]] && echo "AP_IP_DEFAULT=\"$ap_ip\""       || echo "AP_IP_DEFAULT=\"\""
    [[ -n "$freq"  ]] && echo "FREQ_MHZ_DEFAULT=\"$freq\""     || echo "FREQ_MHZ_DEFAULT=\"\""

    echo ""
    echo "# End of generated file."
  } > "$out"
}

# -----------------------------
# Probe live connection
# -----------------------------
IFACE_COMMON="$(env_get_from_file "$COMMON_ENV" "IFACE_DEFAULT")"
IFACE="$(pick_iface "$IFACE_COMMON")"
[[ -n "$IFACE" ]] || die "Could not determine Wi-Fi interface. Set IFACE_DEFAULT in env/common.env or connect Wi-Fi."

LINK="$(iw dev "$IFACE" link 2>/dev/null || true)"
[[ -n "$LINK" ]] || die "Could not read link info from interface: $IFACE"
if echo "$LINK" | grep -q "Not connected"; then
  die "Interface $IFACE is not connected to Wi-Fi. Connect first, then rerun."
fi

SSID_LIVE="$(awk -F': ' '/SSID:/{print $2; exit}' <<<"$LINK" || true)"
BSSID_LIVE="$(awk '/Connected to/{print $3; exit}' <<<"$LINK" || true)"
FREQ_LIVE="$(awk '/freq:/{print $2; exit}' <<<"$LINK" || true)"
BAND_LIVE="$(band_from_freq "$FREQ_LIVE" || true)"

[[ -n "${SSID_LIVE:-}"  ]] || die "Failed to detect SSID from live connection."
[[ -n "${BSSID_LIVE:-}" ]] || die "Failed to detect BSSID from live connection."

# Band guard: ap_name hint vs live detected
BAND_HINT="$(band_hint_from_name "$AP_NAME_IN")"
if [[ -n "${BAND_HINT:-}" && -n "${BAND_LIVE:-}" && "$BAND_HINT" != "$BAND_LIVE" ]]; then
  if [[ "$ALLOW_BAND_MISMATCH" == "1" ]]; then
    warn "Band mismatch: ap_name suggests '$BAND_HINT' but live is '$BAND_LIVE' (SSID='$SSID_LIVE', freq='${FREQ_LIVE:-?}' MHz)."
    warn "Continuing because --allow-band-mismatch is set. Generated env will use LIVE band."
  else
    die "Band mismatch: ap_name suggests '$BAND_HINT' but live is '$BAND_LIVE' (SSID='$SSID_LIVE', freq='${FREQ_LIVE:-?}' MHz). Not generating file."
  fi
fi

# AP mgmt IP from BSSID mapping (AUT-B). If unknown -> empty.
AP_IP_MGMT="$(map_ap_mgmt_ip_from_bssid "$BSSID_LIVE" || true)"
if [[ -z "${AP_IP_MGMT:-}" ]]; then
  warn "BSSID '$BSSID_LIVE' not found in AP1/AP2 BSSID lists. AP_IP will be left empty."
fi

# -----------------------------
# Write file
# -----------------------------
write_env_file "$OUT_FILE" "$AP_NAME_IN" "$SSID_LIVE" "$IFACE" "$BSSID_LIVE" \
  "${AP_IP_MGMT:-}" "${FREQ_LIVE:-}" "${BAND_LIVE:-}" "${BAND_HINT:-}"

echo "== ENV GENERATION DONE =="
echo "Project root : $PROJ_ROOT"
echo "Common env   : $COMMON_ENV"
echo "Output file  : $OUT_FILE"
echo "Wi-Fi iface  : $IFACE"
echo "SSID (live)  : ${SSID_LIVE:-}"
echo "BSSID (live) : ${BSSID_LIVE:-}"
echo "Freq (live)  : ${FREQ_LIVE:-}"
echo "Band (live)  : ${BAND_LIVE:-}"
echo "Band hint    : ${BAND_HINT:-<none>}"
echo "AP_IP (mgmt) : ${AP_IP_MGMT:-<empty>}"
echo "Strict band  : $((1-ALLOW_BAND_MISMATCH))"