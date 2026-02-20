#ifndef TER_SIM_WIFI_PROFILE_6G_H
#define TER_SIM_WIFI_PROFILE_6G_H

#include <sstream>

#include "ns3/core-module.h"
#include "ns3/wifi-module.h"

#include "wifi_config.h"
#include "wifi_profile_common.h"

namespace ter_sim
{
using namespace ns3;

inline WifiProfileParams DefaultProfile6g()
{
  WifiProfileParams p;
  p.channelNumber = 5;
  p.channelWidthMHz = 160;
  p.primary20Index = 0;
  p.rateManager = "ns3::AarfWifiManager";
  p.txPowerDbm = 20.0;
  p.ssid = "ter-sim-ssid";
  return p;
}

inline void ApplyWifiProfile6g(const SimConfig& cfg,
                              WifiHelper& wifi,
                              YansWifiPhyHelper& phy,
                              WifiMacHelper& /*mac*/,
                              Ssid& ssidOut)
{
  WifiProfileParams p = DefaultProfile6g();
  OverlayFromSimConfig(cfg, p);
  SanitizeProfile(p);

  wifi.SetStandard(WIFI_STANDARD_80211be);
  wifi.SetRemoteStationManager(p.rateManager);

  phy.Set("TxPowerStart", DoubleValue(p.txPowerDbm));
  phy.Set("TxPowerEnd", DoubleValue(p.txPowerDbm));

  std::ostringstream ch;
  ch << "{"
     << p.channelNumber << ", "
     << p.channelWidthMHz << ", "
     << "BAND_6GHZ, "
     << static_cast<uint32_t>(p.primary20Index)
     << "}";
  phy.Set("ChannelSettings", StringValue(ch.str()));

  ssidOut = Ssid(p.ssid);
}

} // namespace ter_sim

#endif // TER_SIM_WIFI_PROFILE_6G_H