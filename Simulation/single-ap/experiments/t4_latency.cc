// single-ap/experiments/t4_latency.cc
#include "t4_latency.h"

#include <cstdlib>
#include <string>

#include "ns3/core-module.h"
#include "ns3/internet-module.h"
#include "ns3/applications-module.h"
#include "ns3/internet-apps-module.h"

using namespace ns3;

namespace singleap {

NS_LOG_COMPONENT_DEFINE("T4Latency");

static std::string GetEnvOr(const char* key, const std::string& fallback)
{
  const char* v = std::getenv(key);
  if (!v) return fallback;
  return std::string(v);
}

static uint32_t GetEnvU32Or(const char* key, uint32_t fallback)
{
  const char* v = std::getenv(key);
  if (!v) return fallback;
  try { return static_cast<uint32_t>(std::stoul(std::string(v))); }
  catch (...) { return fallback; }
}

static double GetEnvDoubleOr(const char* key, double fallback)
{
  const char* v = std::getenv(key);
  if (!v) return fallback;
  try { return std::stod(std::string(v)); }
  catch (...) { return fallback; }
}

// ns3::Ping "Rtt" trace callback signature is (Time rtt).
static void OnPingRtt(MetricsCollector* metrics,
                      const std::string tag,
                      uint16_t seq, 
                      Time rtt)
{
  (void)seq;
  if (!metrics) return;
  metrics->AddRttSample(rtt.GetMilliSeconds(), tag);
}

void T4Latency::Run(const RunConfig& cfg, ScenarioContext& ctx, MetricsCollector& metrics)
{
  // Preconditions: wifi_config must have assigned these:
  if (ctx.staNodes.GetN() == 0 || ctx.serverNode.GetN() == 0)
  {
    NS_FATAL_ERROR("T4Latency requires STA and Server nodes.");
  }
  if (ctx.staWifiIf.GetN() == 0 || ctx.serverIf.GetN() == 0)
  {
    NS_FATAL_ERROR("T4Latency requires Wi-Fi and server IP interfaces assigned before Run().");
  }

  Ptr<Node> sta = ctx.staNodes.Get(0);
  Ipv4Address serverIp = ctx.serverIf.GetAddress(0);

  // Optional overrides (env); otherwise defaults apply
  const double startS = GetEnvDoubleOr("T4_START_S", 1.0);
  const uint32_t pingSizeB = GetEnvU32Or("T4_PING_SIZE_B", 64);

  // ns3::Ping supports Interval and Size attributes.
  // NOTE: Some ns-3 versions do NOT have a "Verbose" attribute on ns3::Ping, so we must not set it.
  ns3::PingHelper ping(serverIp);
  ping.SetAttribute("Interval", TimeValue(Seconds(cfg.t4PingIntervalS)));
  ping.SetAttribute("Size", UintegerValue(pingSizeB));

  // NOTE: ns3::Ping does not have a direct "Count" attribute in all ns-3 versions.
  // We'll stop the app after count*interval to approximate count samples.
  const double approxDurS = cfg.t4PingIntervalS * static_cast<double>(cfg.t4PingCount);

  ApplicationContainer apps = ping.Install(sta);
  apps.Start(Seconds(startS));
  apps.Stop(Seconds(startS + approxDurS));

  // Attach RTT trace
  // ns3::Ping exposes trace source "Rtt" (Time).
  Ptr<Application> app0 = apps.Get(0);
  Ptr<ns3::Ping> v4p = DynamicCast<ns3::Ping>(app0);
  if (v4p)
  {
    v4p->TraceConnectWithoutContext("Rtt",
      MakeBoundCallback(&OnPingRtt, &metrics, std::string("baseline")));
  }
  else
  {
    NS_LOG_WARN("Failed to DynamicCast to ns3::Ping; RTT samples will not be recorded.");
  }

  // Stop simulation after a small tail, so late replies are captured
  Simulator::Stop(Seconds(startS + approxDurS + 2.0));

  NS_LOG_INFO("T4 Latency baseline: STA->Server ping"
              << " serverIp=" << serverIp
              << " start=" << startS << "s"
              << " interval=" << cfg.t4PingIntervalS << "s"
              << " count~=" << cfg.t4PingCount
              << " size=" << pingSizeB << "B"
              << " stop=" << (startS + approxDurS) << "s");
}

} // namespace singleap
