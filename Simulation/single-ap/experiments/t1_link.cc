// single-ap/experiments/t1_link.cc
#include "t1_link.h"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <string>

#include "ns3/applications-module.h"
#include "ns3/core-module.h"
#include "ns3/internet-module.h"
#include "ns3/wifi-module.h"

using namespace ns3;

namespace singleap {

NS_LOG_COMPONENT_DEFINE("T1Link");

static std::string GetEnvOr(const char* key, const std::string& fallback)
{
  const char* v = std::getenv(key);
  if (!v)
    return fallback;
  return std::string(v);
}

static double GetEnvDoubleOr(const char* key, double fallback)
{
  const char* v = std::getenv(key);
  if (!v)
    return fallback;
  try
  {
    return std::stod(std::string(v));
  }
  catch (...)
  {
    return fallback;
  }
}

static uint32_t GetEnvU32Or(const char* key, uint32_t fallback)
{
  const char* v = std::getenv(key);
  if (!v)
    return fallback;
  try
  {
    return static_cast<uint32_t>(std::stoul(std::string(v)));
  }
  catch (...)
  {
    return fallback;
  }
}

static std::string ToLower(std::string s)
{
  std::transform(s.begin(),
                 s.end(),
                 s.begin(),
                 [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
  return s;
}

struct LinkSnrState
{
  MetricsCollector* metrics = nullptr;

  uint64_t count = 0;
  double sumSignalDbm = 0.0;
  double sumNoiseDbm  = 0.0;
  double sumSnrDb     = 0.0;

  uint32_t sampleEveryN = 50; // کاهش حجم خروجی
};

static void OnMonitorSnifferRx(LinkSnrState* st,
                               Ptr<const Packet> /*p*/,
                               uint16_t /*channelFreqMhz*/,
                               WifiTxVector /*txVector*/,
                               MpduInfo /*aMpdu*/,
                               SignalNoiseDbm sn,
                               uint16_t extra)
{
  // ns-3.46.1: MonitorSnifferRx یک پارامتر اضافه (uint16_t) دارد
  (void)extra;

  if (!st || !st->metrics)
    return;

  const double signalDbm = sn.signal;
  const double noiseDbm  = sn.noise;
  const double snrDb     = signalDbm - noiseDbm;

  st->count++;
  st->sumSignalDbm += signalDbm;
  st->sumNoiseDbm  += noiseDbm;
  st->sumSnrDb     += snrDb;

  if (st->sampleEveryN > 0 && (st->count % st->sampleEveryN) == 0)
  {
    const double t = Simulator::Now().GetSeconds();

    // مقدار لحظه‌ای (نمونه‌ای)
    st->metrics->AddSeriesPoint(t, signalDbm, "rx_power_dbm", "t1");
    st->metrics->AddSeriesPoint(t, noiseDbm,  "noise_dbm",    "t1");
    st->metrics->AddSeriesPoint(t, snrDb,     "snr_db",       "t1");

    // میانگین تجمعی تا این لحظه (اگر می‌خواهی)
    const double meanSnr = st->sumSnrDb / static_cast<double>(st->count);
    st->metrics->AddSeriesPoint(t, meanSnr, "mean_snr_db", "t1");
  }
}

static void FinalizeSnr(LinkSnrState* st)
{
  if (!st || !st->metrics)
    return;
  if (st->count == 0)
    return;

  const double meanSnr = st->sumSnrDb / static_cast<double>(st->count);
  const double meanSig = st->sumSignalDbm / static_cast<double>(st->count);
  const double meanN   = st->sumNoiseDbm  / static_cast<double>(st->count);

  const double t = Simulator::Now().GetSeconds();
  st->metrics->AddSeriesPoint(t, meanSig, "mean_rx_power_dbm", "t1");
  st->metrics->AddSeriesPoint(t, meanN,   "mean_noise_dbm",    "t1");
  st->metrics->AddSeriesPoint(t, meanSnr, "mean_snr_db",       "t1");
}

void T1Link::Run(const RunConfig& cfg, ScenarioContext& ctx, MetricsCollector& metrics)
{
  // Preconditions
  if (ctx.staNodes.GetN() == 0 || ctx.apNode.GetN() == 0)
  {
    NS_FATAL_ERROR("T1Link requires STA and AP nodes.");
  }
  if (ctx.staWifiIf.GetN() == 0 || ctx.apWifiIf.GetN() == 0)
  {
    NS_FATAL_ERROR("T1Link requires Wi-Fi IP interfaces assigned before Run().");
  }
  if (ctx.staWifiDevs.GetN() == 0 || ctx.apWifiDevs.GetN() == 0)
  {
    NS_FATAL_ERROR("T1Link requires Wi-Fi NetDevices installed before Run().");
  }

  const std::string dir = ToLower(GetEnvOr("T1_DIR", "dl")); // dl: AP->STA, ul: STA->AP
  const bool isUl = (dir == "ul" || dir == "uplink");

  Ptr<Node> sender   = isUl ? ctx.staNodes.Get(0) : ctx.apNode.Get(0);
  Ptr<Node> receiver = isUl ? ctx.apNode.Get(0)   : ctx.staNodes.Get(0);

  Ipv4Address receiverIp = isUl ? ctx.apWifiIf.GetAddress(0) : ctx.staWifiIf.GetAddress(0);

  const double startS = GetEnvDoubleOr("T1_START_S", 1.0);
  const double durS   = GetEnvDoubleOr("T1_DURATION_S", 10.0);
  const double stopS  = startS + durS;

  const uint32_t pktSizeB = GetEnvU32Or("T1_PKT_SIZE_B", 1200);

  // Offered rate (default very high to saturate; use env for control)
  const std::string offered = GetEnvOr("T1_OFFERED_RATE", "1G");
  uint64_t offeredBps = 1000000000ULL;
  try
  {
    offeredBps = RunConfig::ParseRateBps(offered);
  }
  catch (...)
  {
    // keep default
  }

  const uint16_t port = 55000;

  // Receiver sink
  PacketSinkHelper sinkHelper("ns3::UdpSocketFactory",
                              InetSocketAddress(Ipv4Address::GetAny(), port));
  ApplicationContainer sinkApps = sinkHelper.Install(receiver);
  sinkApps.Start(Seconds(0.0));
  sinkApps.Stop(Seconds(stopS + 2.0));

  // Sender OnOff (UDP)
  OnOffHelper onoff("ns3::UdpSocketFactory", InetSocketAddress(receiverIp, port));
  onoff.SetAttribute("DataRate", DataRateValue(DataRate(offeredBps)));
  onoff.SetAttribute("PacketSize", UintegerValue(pktSizeB));
  onoff.SetAttribute("OnTime", StringValue("ns3::ConstantRandomVariable[Constant=1]"));
  onoff.SetAttribute("OffTime", StringValue("ns3::ConstantRandomVariable[Constant=0]"));

  ApplicationContainer apps = onoff.Install(sender);
  apps.Start(Seconds(startS));
  apps.Stop(Seconds(stopS));

  // PHY SNR hooks: attach to RECEIVER Wi-Fi PHY
  Ptr<NetDevice> rxDev = isUl ? ctx.apWifiDevs.Get(0) : ctx.staWifiDevs.Get(0);
  Ptr<WifiNetDevice> wifiNd = DynamicCast<WifiNetDevice>(rxDev);
  if (!wifiNd)
  {
    NS_LOG_WARN("T1Link: receiver device is not WifiNetDevice; SNR tracing disabled.");
  }
  else
  {
    Ptr<WifiPhy> phy = wifiNd->GetPhy();
    if (!phy)
    {
      NS_LOG_WARN("T1Link: receiver WifiPhy not found; SNR tracing disabled.");
    }
    else
    {
      auto* st = new LinkSnrState();
      st->metrics = &metrics;
      st->sampleEveryN = GetEnvU32Or("T1_SERIES_SAMPLE_EVERY_N", 50);

      // MonitorSnifferRx provides SignalNoiseDbm (+ extra uint16_t in ns-3.46.1)
      phy->TraceConnectWithoutContext("MonitorSnifferRx", MakeBoundCallback(&OnMonitorSnifferRx, st));

      // Finalize mean SNR near the end
      Simulator::Schedule(Seconds(stopS + 0.1), &FinalizeSnr, st);
      // st intentionally leaked until Simulator::Destroy()
    }
  }

  // Stop sim after tail (main also has a guard stop)
  Simulator::Stop(Seconds(stopS + 2.0));

  NS_LOG_INFO("T1 link: UDP " << (isUl ? "UL (STA->AP)" : "DL (AP->STA)")
                              << " offered=" << offeredBps << "bps"
                              << " pkt=" << pktSizeB << "B"
                              << " start=" << startS << " stop=" << stopS
                              << " dst=" << receiverIp << ":" << port);

  (void)cfg; // cfg فعلاً در T1 استفاده نمی‌شود
}

} // namespace singleap
