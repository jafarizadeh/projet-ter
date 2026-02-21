#ifndef TER_SIM_WIFI_PROFILE_24G_H
#define TER_SIM_WIFI_PROFILE_24G_H

// ============================================================================
// wifi_profile_24g.h
// 2.4 GHz band profile (band-specific application of common factors).
//
// Responsibilities:
//  - Define sane *2.4 GHz defaults* (channel, width, primary20Index, manager, Tx power, SSID).
//  - Overlay user-provided, band-agnostic factors from SimConfig (wifi_profile_common.h).
//  - Sanitize the resulting parameters (width validity, primary20Index bounds, TypeId checks).
//  - Apply the profile to ns-3 helpers (WifiHelper + YansWifiPhyHelper) and output SSID.
//
// Band-specific behavior:
//  - Constructs YansWifiPhyHelper "ChannelSettings" string using BAND_2_4GHZ.
//  - Selects the Wi-Fi standard for this profile via WifiHelper::SetStandard().
//  - The meaning/valid range of channelNumber is interpreted as 2.4 GHz channels
//    by ns-3 when BAND_2_4GHZ is used in ChannelSettings.
//
// Notes:
//  - This file is the only place where 2.4 GHz band tokens (e.g., BAND_2_4GHZ)
//    and the chosen standard for this band are specified.
//  - Rate control selection is still user-controllable via SimConfig::wifiManager
//    but validated/sanitized in the common profile helper.
// ============================================================================

#include <sstream>

#include "ns3/core-module.h"
#include "ns3/wifi-module.h"

#include "wifi_config.h"
#include "wifi_profile_common.h"

namespace ter_sim
{
using namespace ns3;

// ---------------------------------------------------------------------------
// Default parameter set for the 2.4 GHz profile.
// These defaults can be overridden by SimConfig factors via OverlayFromSimConfig().
// ---------------------------------------------------------------------------
inline WifiProfileParams DefaultProfile24g()
{
  WifiProfileParams p;
  p.channelNumber = 1;
  p.channelWidthMHz = 20;
  p.primary20Index = 0;
  p.rateManager = "ns3::AarfWifiManager";
  p.txPowerDbm = 20.0;
  p.ssid = "ter-sim-ssid";
  return p;
}

// ---------------------------------------------------------------------------
// Apply 2.4 GHz profile settings to ns-3 helpers.
// - cfg: factor-level inputs (band label, channelWidthMHz, txPowerDbm, wifiManager, ...)
// - wifi: used to set standard + station manager
// - phy: used to set Tx power + channel settings (band token included here)
// - ssidOut: returns the SSID that should be used by MAC installers
// ---------------------------------------------------------------------------
inline void ApplyWifiProfile24g(const SimConfig& cfg,
                               WifiHelper& wifi,
                               YansWifiPhyHelper& phy,
                               WifiMacHelper& /*mac*/,
                               Ssid& ssidOut)
{
  // Build the effective profile parameters: defaults -> cfg overlay -> sanitize.
  WifiProfileParams p = DefaultProfile24g();
  OverlayFromSimConfig(cfg, p);
  SanitizeProfile(p);

  // Select the Wi-Fi standard for this band profile and apply the rate manager.
  wifi.SetStandard(WIFI_STANDARD_80211be);
  wifi.SetRemoteStationManager(p.rateManager);

  // Fixed Tx power (same start/end) for reproducible comparisons.
  phy.Set("TxPowerStart", DoubleValue(p.txPowerDbm));
  phy.Set("TxPowerEnd", DoubleValue(p.txPowerDbm));

  // ChannelSettings format: {channelNumber, channelWidthMHz, band, primary20Index}
  // Band token is explicitly 2.4 GHz here.
  std::ostringstream ch;
  ch << "{"
     << p.channelNumber << ", "
     << p.channelWidthMHz << ", "
     << "BAND_2_4GHZ, "
     << static_cast<uint32_t>(p.primary20Index)
     << "}";
  phy.Set("ChannelSettings", StringValue(ch.str()));

  // Output SSID used by MAC configuration.
  ssidOut = Ssid(p.ssid);
}

} // namespace ter_sim

#endif // TER_SIM_WIFI_PROFILE_24G_H