#include "wifi_config.h"

#include <algorithm>
#include <cctype>
#include <cstdlib>
#include <initializer_list>
#include <iostream>
#include <sstream>
#include <stdexcept>

#include "ns3/core-module.h"
#include "ns3/internet-module.h"
#include "ns3/traffic-control-module.h"
#include "ns3/wifi-module.h"
#include "ns3/yans-wifi-helper.h"

using namespace ns3;

namespace singleap
{

NS_LOG_COMPONENT_DEFINE("WifiConfig");

// -----------------------------------------------------------------------------
// Small env helpers (localized; no RunConfig changes required)
// -----------------------------------------------------------------------------
static std::string
ToLower(std::string s)
{
  std::transform(s.begin(), s.end(), s.begin(),
                 [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
  return s;
}

static std::string
GetEnvStr(const char* key, const std::string& defVal)
{
  const char* v = std::getenv(key);
  return (v && *v) ? std::string(v) : defVal;
}

static int
GetEnvInt(const char* key, int defVal)
{
  const char* v = std::getenv(key);
  if (!v || !*v)
  {
    return defVal;
  }
  try
  {
    return std::stoi(v);
  }
  catch (...)
  {
    return defVal;
  }
}

static bool
GetEnvBool(const char* key, bool defVal)
{
  const std::string v = ToLower(GetEnvStr(key, defVal ? "1" : "0"));
  return (v == "1" || v == "true" || v == "yes" || v == "on");
}

// Convert optional-like or plain numeric to int safely.
// If x supports has_value()/value(), treat missing as missingVal.
template <typename T>
static int
ToIntMaybeOptional(const T& x, int missingVal)
{
  if constexpr (requires { x.has_value(); x.value(); })
  {
    return x.has_value() ? static_cast<int>(x.value()) : missingVal;
  }
  else
  {
    return static_cast<int>(x);
  }
}

// -----------------------------------------------------------------------------
// Type helpers
// -----------------------------------------------------------------------------
bool
WifiConfig::TypeExists(const std::string& typeName)
{
  TypeId tid;
  return TypeId::LookupByNameFailSafe(typeName, &tid);
}

bool
WifiConfig::TypeHasAttribute(const std::string& typeName, const std::string& attrName)
{
  TypeId tid;
  if (!TypeId::LookupByNameFailSafe(typeName, &tid))
  {
    return false;
  }
  TypeId::AttributeInformation info;
  return tid.LookupAttributeByName(attrName, &info);
}

std::string
WifiConfig::QueueSizeStringPkts(uint32_t pkts)
{
  std::ostringstream os;
  os << pkts << "p";
  return os.str();
}

// -----------------------------------------------------------------------------
// Channel / band logic (ns-3.46.1-compatible)
// -----------------------------------------------------------------------------

// Map a primary 20 MHz frequency (MHz) to a channel number.
// (Enough for typical 2.4/5/6 GHz use; returns 0 if unknown.)
static uint16_t
FreqToChannel(uint32_t freqMhz)
{
  // 2.4 GHz
  if (freqMhz == 2484)
  {
    return 14;
  }
  if (freqMhz >= 2412 && freqMhz <= 2472 && ((freqMhz - 2407) % 5 == 0))
  {
    return static_cast<uint16_t>((freqMhz - 2407) / 5);
  }

  // 5 GHz
  if (freqMhz >= 5000 && freqMhz <= 5895 && ((freqMhz - 5000) % 5 == 0))
  {
    return static_cast<uint16_t>((freqMhz - 5000) / 5);
  }

  // 6 GHz (approx mapping for 20 MHz raster)
  if (freqMhz >= 5955 && freqMhz <= 7115 && ((freqMhz - 5950) % 5 == 0))
  {
    return static_cast<uint16_t>((freqMhz - 5950) / 5);
  }

  return 0;
}

// IMPORTANT: ns-3.46.1 enum names (your crash log confirmed these):
// BAND_2_4GHZ, BAND_5GHZ, BAND_6GHZ, BAND_UNSPECIFIED
static std::string
InferBandToken(uint32_t freqMhz)
{
  if (freqMhz >= 5955)
  {
    return "BAND_6GHZ";
  }
  if (freqMhz > 0 && freqMhz < 3000)
  {
    return "BAND_2_4GHZ";
  }
  return "BAND_5GHZ";
}

static uint32_t
NormalizeWidth(uint32_t w)
{
  if (w == 20 || w == 40 || w == 80 || w == 160)
  {
    return w;
  }
  return 20;
}

static uint32_t
ClampWidthForBand(uint32_t w, const std::string& bandToken)
{
  w = NormalizeWidth(w);

  // 2.4 GHz: limit to 40
  if (bandToken == "BAND_2_4GHZ" && w > 40)
  {
    return 40;
  }
  return w;
}

// Given a primary 20 MHz channel number, width (MHz), and primary20 index,
// compute a center channel number that makes WifiPhyOperatingChannel unambiguous.
//
// Convention we use:
// - idx identifies where the primary 20 MHz sits inside the wider channel.
// - width=20: idx must be 0, center=primary
// - width=40: idx in [0..1], offsets: +2, -2
// - width=80: idx in [0..3], offsets: +6, +2, -2, -6
// - width=160: idx in [0..7], offsets: +14,+10,+6,+2,-2,-6,-10,-14
static int
ComputeCenterChannel(int primaryCh, uint32_t width, int idx, int* outMaxIdx)
{
  int maxIdx = 0;
  if (width == 20) maxIdx = 0;
  else if (width == 40) maxIdx = 1;
  else if (width == 80) maxIdx = 3;
  else if (width == 160) maxIdx = 7;
  else maxIdx = 0;

  if (outMaxIdx) *outMaxIdx = maxIdx;

  if (idx < 0) idx = 0;
  if (idx > maxIdx) idx = maxIdx;

  int center = primaryCh;

  if (width == 40)
  {
    center = primaryCh + ((idx == 0) ? 2 : -2);
  }
  else if (width == 80)
  {
    static const int off[4] = {+6, +2, -2, -6};
    center = primaryCh + off[idx];
  }
  else if (width == 160)
  {
    static const int off[8] = {+14, +10, +6, +2, -2, -6, -10, -14};
    center = primaryCh + off[idx];
  }

  return center;
}

// -----------------------------------------------------------------------------
// WifiConfig
// -----------------------------------------------------------------------------
WifiConfig::WifiConfig(const RunConfig& cfg)
  : m_cfg(cfg)
{
}

void
WifiConfig::Apply(ScenarioContext& ctx)
{
  InstallWifiDevices(ctx);
  AssignWifiIps(ctx);
  SetupStaticRouting(ctx);
  ApplyQueueDisc(ctx);
}

std::string
WifiConfig::MakeSsid(const RunConfig& cfg)
{
  std::ostringstream os;
  os << "singleap-" << cfg.BandString() << "-" << cfg.PlacementString();
  return os.str();
}

// Best-effort: apply GuardInterval if the configuration types/attributes exist.
void
WifiConfig::ApplyGuardIntervalDefaults() const
{
  const int cfgGiNs = ToIntMaybeOptional(m_cfg.giNs, /*missingVal=*/0);
  const uint32_t giNs = static_cast<uint32_t>(GetEnvInt("GI_NS", cfgGiNs));
  if (giNs == 0)
  {
    return;
  }

  const Time gi = NanoSeconds(giNs);

  auto trySet = [&](const std::string& typeName, const std::string& attrName) -> bool {
    if (TypeHasAttribute(typeName, attrName))
    {
      Config::SetDefault(typeName + "::" + attrName, TimeValue(gi));
      NS_LOG_INFO("GI: SetDefault " << typeName << "::" << attrName
                                    << "=" << gi.GetNanoSeconds() << "ns");
      return true;
    }
    return false;
  };

  bool ok = false;
  ok = trySet("ns3::HeConfiguration", "GuardInterval") || ok;
  ok = trySet("ns3::VhtConfiguration", "GuardInterval") || ok;
  ok = trySet("ns3::HtConfiguration", "GuardInterval") || ok;

  if (!ok)
  {
    NS_LOG_WARN("GI_NS=" << giNs
                         << " requested but GuardInterval attribute not found in this build; "
                            "continuing without forcing GI.");
  }
}

void
WifiConfig::ConfigureWifiStandard(WifiHelper& wifi) const
{
  // Make the choice predictable; if user asked 11be, fall back to 11ax.
  switch (m_cfg.wifiStandard)
  {
    case RunConfig::WifiStandard::k80211n:
      wifi.SetStandard(WIFI_STANDARD_80211n);
      break;
    case RunConfig::WifiStandard::k80211ac:
      wifi.SetStandard(WIFI_STANDARD_80211ac);
      break;
    case RunConfig::WifiStandard::k80211ax:
      wifi.SetStandard(WIFI_STANDARD_80211ax);
      break;
    case RunConfig::WifiStandard::k80211be:
      NS_LOG_WARN("802.11be requested; ns-3.46.1 uses ax/HE; falling back to 802.11ax.");
      wifi.SetStandard(WIFI_STANDARD_80211ax);
      break;
    default:
      wifi.SetStandard(WIFI_STANDARD_80211ax);
      break;
  }
}

void
WifiConfig::ConfigureRateManager(WifiHelper& wifi) const
{
  switch (m_cfg.rateControl)
  {
    case RunConfig::RateControl::kMinstrelHt:
      wifi.SetRemoteStationManager("ns3::MinstrelHtWifiManager");
      break;

    case RunConfig::RateControl::kIdeal:
      wifi.SetRemoteStationManager("ns3::IdealWifiManager");
      break;

    case RunConfig::RateControl::kConstantRate:
    {
      // mcs may be optional<uint8_t> or plain numeric. -1 => "auto".
      const int cfgMcs = ToIntMaybeOptional(m_cfg.mcs, /*missingVal=*/-1);
      int mcs = GetEnvInt("MCS", cfgMcs);

      std::string prefix = "HtMcs";
      int maxMcs = 7;

      if (m_cfg.wifiStandard == RunConfig::WifiStandard::k80211ac)
      {
        prefix = "VhtMcs";
        maxMcs = 9;
      }
      else if (m_cfg.wifiStandard == RunConfig::WifiStandard::k80211ax ||
               m_cfg.wifiStandard == RunConfig::WifiStandard::k80211be)
      {
        prefix = "HeMcs";
        maxMcs = 11;
      }

      if (mcs < 0) mcs = 0;
      if (mcs > maxMcs) mcs = maxMcs;
      if (mcs < 0) mcs = 0;

      const std::string dataMode = prefix + std::to_string(mcs);
      const std::string ctrlMode = prefix + std::string("0");

      wifi.SetRemoteStationManager("ns3::ConstantRateWifiManager",
                                   "DataMode", StringValue(dataMode),
                                   "ControlMode", StringValue(ctrlMode));

      NS_LOG_INFO("RateControl: ConstantRate DataMode=" << dataMode
                                                        << " ControlMode=" << ctrlMode);
      break;
    }

    default:
      wifi.SetRemoteStationManager("ns3::IdealWifiManager");
      break;
  }
}

void
WifiConfig::ApplyPhyAttributes(YansWifiPhyHelper& phy) const
{
  phy.Set("TxPowerStart", DoubleValue(m_cfg.txPowerDbm));
  phy.Set("TxPowerEnd", DoubleValue(m_cfg.txPowerDbm));

  // These come from envs via RunConfig.
  const uint32_t freq = (m_cfg.freqMhz > 0) ? m_cfg.freqMhz : 5180;
  const std::string bandToken = InferBandToken(freq);
  const uint32_t width = ClampWidthForBand(m_cfg.channelWidthMhz, bandToken);

  // Primary 20 MHz channel inferred from center/primary frequency.
  uint16_t primary = FreqToChannel(freq);
  if (primary == 0)
  {
    // Safe fallback; better to run than abort.
    if (bandToken == "BAND_2_4GHZ") primary = 1;
    else if (bandToken == "BAND_6GHZ") primary = 5;
    else primary = 36;

    NS_LOG_WARN("Could not map freq=" << freq << "MHz to a 20MHz channel; using primary=" << primary);
  }

  // Disambiguation for wide channels:
  // This must be consistent with your envs (you already have WIFI_PRIMARY20_INDEX=0).
  int idx = GetEnvInt("WIFI_PRIMARY20_INDEX", 0);

  int maxIdx = 0;
  const int center = ComputeCenterChannel(static_cast<int>(primary), width, idx, &maxIdx);

  // Clamp idx after knowing the valid range.
  if (idx < 0) idx = 0;
  if (idx > maxIdx) idx = maxIdx;

  // Recompute center with clamped idx.
  const int finalCenter = ComputeCenterChannel(static_cast<int>(primary), width, idx, nullptr);

  // ns-3.46.1 expects BAND_* tokens (as your crash log showed).
  // ChannelSettings tuple format: {channelNumber, channelWidth, band, primary20Index}
  std::ostringstream ch;
  ch << "{" << finalCenter << ", " << width << ", " << bandToken << ", " << idx << "}";
  phy.Set("ChannelSettings", StringValue(ch.str()));

  NS_LOG_INFO("PHY: ChannelSettings=" << ch.str()
                                      << " freq_hint=" << freq << "MHz"
                                      << " primary20=" << primary
                                      << " txPower=" << m_cfg.txPowerDbm << "dBm");
}

void
WifiConfig::InstallWifiDevices(ScenarioContext& ctx)
{
  WifiHelper wifi;
  ConfigureWifiStandard(wifi);
  ConfigureRateManager(wifi);

  // Must happen BEFORE installing devices to affect defaults.
  ApplyGuardIntervalDefaults();

  YansWifiPhyHelper phy;
  phy.SetChannel(ctx.wifiChannel);
  ApplyPhyAttributes(phy);

  WifiMacHelper mac;
  const std::string ssidStr = MakeSsid(m_cfg);
  Ssid ssid = Ssid(ssidStr);

  // STA
  mac.SetType("ns3::StaWifiMac",
              "Ssid", SsidValue(ssid),
              "ActiveProbing", BooleanValue(false));
  ctx.staWifiDevs = wifi.Install(phy, mac, ctx.staNodes);

  // AP
  mac.SetType("ns3::ApWifiMac",
              "Ssid", SsidValue(ssid));
  ctx.apWifiDevs = wifi.Install(phy, mac, ctx.apNode);

  if (m_cfg.writePcap)
  {
    // EnablePcap on helper writes pcap with correct per-device configs.
    phy.EnablePcap(m_cfg.outDir + "/pcap_sta_wifi", ctx.staWifiDevs.Get(0), true);
    phy.EnablePcap(m_cfg.outDir + "/pcap_ap_wifi", ctx.apWifiDevs.Get(0), true);
  }
}

void
WifiConfig::AssignWifiIps(ScenarioContext& ctx)
{
  Ipv4AddressHelper ipWifi;
  ipWifi.SetBase(ctx.wifiSubnetCidr.c_str(), "255.255.255.0");
  ctx.apWifiIf = ipWifi.Assign(ctx.apWifiDevs);
  ctx.staWifiIf = ipWifi.Assign(ctx.staWifiDevs);
}

void
WifiConfig::SetupStaticRouting(ScenarioContext& ctx)
{
  Ipv4StaticRoutingHelper srh;

  // STA default route -> AP wifi IP
  Ptr<Node> sta = ctx.staNodes.Get(0);
  Ptr<Ipv4> staIpv4 = sta->GetObject<Ipv4>();
  Ptr<Ipv4StaticRouting> staRt = srh.GetStaticRouting(staIpv4);

  Ipv4Address apWifiIp = ctx.apWifiIf.GetAddress(0);
  const int32_t staIfIndex = staIpv4->GetInterfaceForDevice(ctx.staWifiDevs.Get(0));
  staRt->SetDefaultRoute(apWifiIp, staIfIndex);

  // Server route -> wifi subnet via AP backhaul IP
  Ptr<Node> server = ctx.serverNode.Get(0);
  Ptr<Ipv4> srvIpv4 = server->GetObject<Ipv4>();
  Ptr<Ipv4StaticRouting> srvRt = srh.GetStaticRouting(srvIpv4);

  Ipv4Address apBackhaulIp = ctx.apBackhaulIf.GetAddress(0);
  const int32_t srvIfIndex = srvIpv4->GetInterfaceForDevice(ctx.serverBackhaulDev.Get(0));

  srvRt->AddNetworkRouteTo(Ipv4Address("10.0.0.0"),
                           Ipv4Mask("255.255.255.0"),
                           apBackhaulIp,
                           srvIfIndex);

  // Enable forwarding on AP
  Ptr<Node> ap = ctx.apNode.Get(0);
  Ptr<Ipv4> apIpv4 = ap->GetObject<Ipv4>();
  if (apIpv4)
  {
    apIpv4->SetAttribute("IpForward", BooleanValue(true));
  }

  NS_LOG_INFO("Routing: STA default->" << apWifiIp
                                       << " | Server route 10.0.0.0/24 via " << apBackhaulIp);

  // Optional: global routing if explicitly enabled.
  if (GetEnvBool("ENABLE_GLOBAL_ROUTING", false))
  {
    Ipv4GlobalRoutingHelper::PopulateRoutingTables();
    NS_LOG_INFO("Routing: GlobalRouting populated (ENABLE_GLOBAL_ROUTING=1)");
  }
}

void
WifiConfig::ApplyQueueDisc(ScenarioContext& ctx) const
{
  TrafficControlHelper tch;

  auto pickExisting = [&](std::initializer_list<std::string> candidates) -> std::string {
    for (const auto& t : candidates)
    {
      if (TypeExists(t))
      {
        return t;
      }
    }
    return "";
  };

  std::string qdiscType;
  switch (m_cfg.aqm)
  {
    case RunConfig::Aqm::kFqCodel:
      qdiscType = pickExisting({"ns3::FqCoDelQueueDisc"});
      break;
    case RunConfig::Aqm::kCodel:
      qdiscType = pickExisting({"ns3::CoDelQueueDisc"});
      break;
    case RunConfig::Aqm::kPie:
      qdiscType = pickExisting({"ns3::PieQueueDisc"});
      break;
    case RunConfig::Aqm::kNone:
    default:
      qdiscType = pickExisting({"ns3::FifoQueueDisc", "ns3::PfifoFastQueueDisc"});
      break;
  }

  if (qdiscType.empty())
  {
    NS_LOG_WARN("No known QueueDisc type found. Skipping queue configuration.");
    return;
  }

  const std::string qs = QueueSizeStringPkts(m_cfg.queueLimitPkts);
  if (TypeHasAttribute(qdiscType, "MaxSize"))
  {
    tch.SetRootQueueDisc(qdiscType, "MaxSize", QueueSizeValue(QueueSize(qs)));
  }
  else
  {
    tch.SetRootQueueDisc(qdiscType);
  }

  // ns-3 may already have a root QueueDisc installed on some devices.
  // Remove existing root QueueDisc first to avoid fatal error.
  auto ClearRootQueueDisc = [&](const NetDeviceContainer& devs) {
    for (auto it = devs.Begin(); it != devs.End(); ++it)
    {
      Ptr<NetDevice> dev = *it;
      Ptr<Node> node = dev->GetNode();
      Ptr<TrafficControlLayer> tcl = node ? node->GetObject<TrafficControlLayer>() : nullptr;
      if (!tcl) continue;

      Ptr<QueueDisc> existing = tcl->GetRootQueueDiscOnDevice(dev);
      if (existing)
      {
        NS_LOG_INFO("Deleting existing root QueueDisc ("
                    << existing->GetInstanceTypeId().GetName()
                    << ") on device " << dev);
        tcl->DeleteRootQueueDiscOnDevice(dev);
      }
    }
  };

  ClearRootQueueDisc(ctx.staWifiDevs);
  ClearRootQueueDisc(ctx.apWifiDevs);

  // Scope control: ap|sta|both
  const std::string scope = ToLower(GetEnvStr("AQM_SCOPE", "both"));
  bool onSta = (scope == "both" || scope == "sta");
  bool onAp  = (scope == "both" || scope == "ap");

  if (!onSta && !onAp)
  {
    NS_LOG_WARN("AQM_SCOPE='" << scope << "' invalid; expected ap|sta|both. Using 'both'.");
    onSta = true;
    onAp = true;
  }

  if (onSta) (void)tch.Install(ctx.staWifiDevs);
  if (onAp)  (void)tch.Install(ctx.apWifiDevs);

  NS_LOG_INFO("QueueDisc applied: type=" << qdiscType
                                         << " queueLimitPkts=" << m_cfg.queueLimitPkts
                                         << " scope=" << scope);
}

} // namespace singleap
