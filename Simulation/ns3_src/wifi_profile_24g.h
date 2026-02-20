#ifndef TER_SIM_WIFI_PROFILE_24G_H
#define TER_SIM_WIFI_PROFILE_24G_H

#include <sstream>

#include "ns3/core-module.h"
#include "ns3/wifi-module.h"

#include "wifi_config.h"
#include "wifi_profile_common.h"

namespace ter_sim
{
using namespace ns3;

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

inline void ApplyWifiProfile24g(const SimConfig& cfg,
                               WifiHelper& wifi,
                               YansWifiPhyHelper& phy,
                               WifiMacHelper& /*mac*/,
                               Ssid& ssidOut)
{
  WifiProfileParams p = DefaultProfile24g();
  OverlayFromSimConfig(cfg, p);
  SanitizeProfile(p);

  // اگر واقعا Wi-Fi 7 می‌خواهی:
  wifi.SetStandard(WIFI_STANDARD_80211be);
  wifi.SetRemoteStationManager(p.rateManager);

  phy.Set("TxPowerStart", DoubleValue(p.txPowerDbm));
  phy.Set("TxPowerEnd", DoubleValue(p.txPowerDbm));

  std::ostringstream ch;
  ch << "{"
     << p.channelNumber << ", "
     << p.channelWidthMHz << ", "
     << "BAND_2_4GHZ, "
     << static_cast<uint32_t>(p.primary20Index)
     << "}";
  phy.Set("ChannelSettings", StringValue(ch.str()));

  ssidOut = Ssid(p.ssid);
}

} // namespace ter_sim

#endif // TER_SIM_WIFI_PROFILE_24G_H