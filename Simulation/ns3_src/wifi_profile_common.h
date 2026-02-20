#ifndef TER_SIM_WIFI_PROFILE_COMMON_H
#define TER_SIM_WIFI_PROFILE_COMMON_H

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

// پارامترهای مشترک همه‌ی باندها (فقط factorها / بدون منطق باند)
struct WifiProfileParams
{
  uint16_t channelNumber = 0;     // 0 => band default
  uint16_t channelWidthMHz = 20;  // 20/40/80/160/320
  uint8_t primary20Index = 0;     // index of primary 20MHz inside the wider channel

  std::string rateManager = "ns3::AarfWifiManager";
  double txPowerDbm = 20.0;

  std::string ssid = "ter-sim-ssid";
};

// ---- Helpers ----
inline bool TypeExists(const std::string& typeName)
{
  TypeId tid;
  return TypeId::LookupByNameFailSafe(typeName, &tid);
}

inline uint16_t SanitizeWidth(uint16_t w)
{
  // فقط مقادیر استانداردی که در cfg هم چک می‌کنی
  if (w == 20 || w == 40 || w == 80 || w == 160 || w == 320) return w;
  return 20;
}

inline void SanitizeProfile(WifiProfileParams& p)
{
  p.channelWidthMHz = SanitizeWidth(p.channelWidthMHz);

  const uint8_t n20 = static_cast<uint8_t>(p.channelWidthMHz / 20);
  if (n20 == 0) p.primary20Index = 0;
  else if (p.primary20Index >= n20) p.primary20Index = 0;

  if (!std::isfinite(p.txPowerDbm)) p.txPowerDbm = 20.0;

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
  // اینجا فقط factorهای مشترک را از cfg روی profile می‌نشانیم
  if (cfg.channelNumber != 0) p.channelNumber = static_cast<uint16_t>(cfg.channelNumber);
  if (cfg.channelWidthMHz != 0) p.channelWidthMHz = static_cast<uint16_t>(cfg.channelWidthMHz);
  p.txPowerDbm = cfg.txPowerDbm;

  // اسم درست: cfg.wifiManager -> profile.rateManager
  if (!cfg.wifiManager.empty()) p.rateManager = cfg.wifiManager;
}

} // namespace ter_sim

#endif // TER_SIM_WIFI_PROFILE_COMMON_H