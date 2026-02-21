#ifndef TER_SIM_WIFI_PROFILE_COMMON_H
#define TER_SIM_WIFI_PROFILE_COMMON_H

// ============================================================================
// wifi_profile_common.h
// Shared, band-agnostic Wi-Fi profile parameters and utilities.
//
// Purpose:
//  - Provide a small "parameter bag" (WifiProfileParams) that contains only
//    band-independent *factors* (channel width, channel number label, primary
//    20 MHz index, rate manager type, Tx power, SSID).
//  - Provide helper functions to:
//      * validate/sanitize these factors (bounds + defaults),
//      * map SimConfig (band-agnostic knobs) into WifiProfileParams,
//      * verify that the selected ns-3 TypeId exists for the station manager.
//
// Design constraints:
//  - This file MUST NOT select the Wi-Fi standard (802.11*), band center
//    frequencies, or band-specific ChannelSettings strings.
//  - Band-specific meaning/constraints of channelNumber, channelWidthMHz,
//    and primary20Index are enforced in wifi_profile_24g.h / 5g.h / 6g.h.
//  - The common layer is allowed to "sanitize" obvious invalid inputs to keep
//    runs reproducible and failures explicit.
//
// Notes:
//  - TypeExists() uses TypeId::LookupByNameFailSafe to validate user-provided
//    manager names before applying them.
//  - SanitizeProfile() enforces allowed widths and clamps primary20Index to
//    a valid sub-channel index.
//  - OverlayFromSimConfig() only overlays common factors from SimConfig; it
//    does not interpret them in any band-specific way.
// ============================================================================

#include <algorithm>
#include <cstdint>
#include <limits>
#include <sstream>
#include <string>

#include "ns3/core-module.h"
#include "ns3/wifi-module.h"

#include "wifi_config.h"

namespace ter_sim
{
using namespace ns3;

// ---------------------------------------------------------------------------
// Band-agnostic profile parameters (factors only; no band-specific logic)
// ---------------------------------------------------------------------------
struct WifiProfileParams
{
  // Channel selector as a label; actual meaning depends on band profile.
  uint16_t channelNumber = 0;     // 0 => band default
  uint16_t channelWidthMHz = 20;  // 20/40/80/160/320
  uint8_t primary20Index = 0;     // index of primary 20MHz inside the wider channel

  // Remote station manager type name (rate control).
  std::string rateManager = "ns3::AarfWifiManager";

  // Fixed Tx power factor (applied by band profile / PHY).
  double txPowerDbm = 20.0;

  // SSID used by MAC configuration (profile may override if needed).
  std::string ssid = "ter-sim-ssid";
};

// ---- Helpers ----
inline bool TypeExists(const std::string& typeName)
{
  // Validate that a user-provided TypeId exists in the current ns-3 build.
  TypeId tid;
  return TypeId::LookupByNameFailSafe(typeName, &tid);
}

inline uint16_t SanitizeWidth(uint16_t w)
{
  // Accept only standard widths already validated at the SimConfig layer.
  if (w == 20 || w == 40 || w == 80 || w == 160 || w == 320) return w;
  return 20;
}

inline void SanitizeProfile(WifiProfileParams& p)
{
  // Enforce allowed channel widths and clamp primary20Index to a valid 20 MHz slot.
  p.channelWidthMHz = SanitizeWidth(p.channelWidthMHz);

  const uint8_t n20 = static_cast<uint8_t>(p.channelWidthMHz / 20);
  if (n20 == 0) p.primary20Index = 0;
  else if (p.primary20Index >= n20) p.primary20Index = 0;

  // Ensure Tx power is finite.
  if (!std::isfinite(p.txPowerDbm)) p.txPowerDbm = 20.0;

  // Validate rate manager TypeId; fall back to a known baseline manager.
  if (p.rateManager.empty()) p.rateManager = "ns3::AarfWifiManager";
  if (!TypeExists(p.rateManager))
  {
    NS_LOG_UNCOND("[ter-sim] ERROR: rateManager type not found: '" << p.rateManager
                   << "'. Falling back to ns3::AarfWifiManager");
    p.rateManager = "ns3::AarfWifiManager";
    NS_ABORT_MSG_IF(!TypeExists(p.rateManager),
                    "[ter-sim] FATAL: fallback rateManager not found: '" << p.rateManager << "'");
  }
}

inline void OverlayFromSimConfig(const SimConfig& cfg, WifiProfileParams& p)
{
  // Overlay common factors from SimConfig into the profile parameter bag.
  // Band-specific interpretation (channel maps, channel settings strings, etc.)
  // is intentionally left to wifi_profile_*g.h.
  if (cfg.channelNumber != 0) p.channelNumber = static_cast<uint16_t>(cfg.channelNumber);
  if (cfg.channelWidthMHz != 0) p.channelWidthMHz = static_cast<uint16_t>(cfg.channelWidthMHz);
  p.txPowerDbm = cfg.txPowerDbm;

  // Map SimConfig manager name into profile rate manager.
  if (!cfg.wifiManager.empty()) p.rateManager = cfg.wifiManager;
}

} // namespace ter_sim

#endif // TER_SIM_WIFI_PROFILE_COMMON_H