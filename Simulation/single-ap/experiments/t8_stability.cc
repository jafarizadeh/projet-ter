#include "t8_stability.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <limits>
#include <string>
#include <vector>

#include "ns3/core-module.h"
#include "ns3/internet-module.h"
#include "ns3/applications-module.h"
#include "ns3/internet-apps-module.h"


using namespace ns3;

namespace singleap {

NS_LOG_COMPONENT_DEFINE("T8Stability");

static std::string GetEnvOr(const char* key, const std::string& fallback)
{
  const char* v = std::getenv(key);
  if (!v) return fallback;
  return std::string(v);
}

static double GetEnvDoubleOr(const char* key, double fallback)
{
  const char* v = std::getenv(key);
  if (!v) return fallback;
  try { return std::stod(std::string(v)); } catch (...) { return fallback; }
}

static uint32_t GetEnvU32Or(const char* key, uint32_t fallback)
{
  const char* v = std::getenv(key);
  if (!v) return fallback;
  try { return static_cast<uint32_t>(std::stoul(std::string(v))); } catch (...) { return fallback; }
}

static bool GetEnvBoolOr(const char* key, bool fallback)
{
  const char* v = std::getenv(key);
  if (!v) return fallback;
  std::string s(v);
  for (auto& c : s) c = static_cast<char>(std::tolower(c));
  if (s == "1" || s == "true" || s == "yes" || s == "on") return true;
  if (s == "0" || s == "false" || s == "no"  || s == "off") return false;
  return fallback;
}

static double Percentile(std::vector<double> v, double p)
{
  if (v.empty()) return std::numeric_limits<double>::quiet_NaN();
  if (p <= 0.0)  return *std::min_element(v.begin(), v.end());
  if (p >= 100.0) return *std::max_element(v.begin(), v.end());
  std::sort(v.begin(), v.end());
  const double pos = (p / 100.0) * (static_cast<double>(v.size() - 1));
  const size_t i = static_cast<size_t>(std::floor(pos));
  const size_t j = static_cast<size_t>(std::ceil(pos));
  if (i == j) return v[i];
  const double frac = pos - static_cast<double>(i);
  return v[i] * (1.0 - frac) + v[j] * frac;
}

// -------------------------
// State for scheduled ticks
// -------------------------
struct T8State
{
  MetricsCollector* metrics = nullptr;
  Ptr<PacketSink> sink;

  uint64_t lastRxBytes = 0;

  double chunkS = 1.0;
  double stopS = 0.0;

  bool pingEnabled = true;
  std::vector<double> rttsThisChunkMs;

  std::string tag = "t8";
};

// ns-3.46.1 Ping::Rtt trace signature is (uint16_t seq, Time rtt).
static void OnPingRtt(T8State* st, uint16_t /*seq*/, Time rtt)
{
  if (!st || !st->metrics) return;

  const double ms = rtt.GetMilliSeconds();
  st->metrics->AddRttSample(ms, st->tag);
  st->rttsThisChunkMs.push_back(ms);
}

static void ChunkTick(T8State* st)
{
  if (!st || !st->metrics || !st->sink) return;

  const double now = Simulator::Now().GetSeconds();

  const uint64_t rxBytes = st->sink->GetTotalRx();
  const uint64_t delta = (rxBytes >= st->lastRxBytes) ? (rxBytes - st->lastRxBytes) : 0;
  st->lastRxBytes = rxBytes;

  const double goodputMbps = (static_cast<double>(delta) * 8.0) / st->chunkS / 1e6;
  const double tMid = now - (st->chunkS / 2.0);

  st->metrics->AddSeriesPoint(tMid, goodputMbps, "goodput_mbps", st->tag);

  if (st->pingEnabled)
  {
    const double p95 = Percentile(st->rttsThisChunkMs, 95.0);
    if (!std::isnan(p95))
    {
      st->metrics->AddSeriesPoint(tMid, p95, "rtt_p95_ms", st->tag);
    }
    st->rttsThisChunkMs.clear();
  }

  const double next = now + st->chunkS;
  if (next <= st->stopS + 1e-9)
  {
    Simulator::Schedule(Seconds(st->chunkS), &ChunkTick, st);
  }
}

void T8Stability::Run(const RunConfig& cfg, ScenarioContext& ctx, MetricsCollector& metrics)
{
  if (ctx.staNodes.GetN() == 0 || ctx.serverNode.GetN() == 0)
  {
    NS_FATAL_ERROR("T8Stability requires STA and Server nodes.");
  }
  if (ctx.staWifiIf.GetN() == 0 || ctx.serverIf.GetN() == 0)
  {
    NS_FATAL_ERROR("T8Stability requires IP interfaces assigned before Run().");
  }

  Ptr<Node> sta = ctx.staNodes.Get(0);
  Ptr<Node> server = ctx.serverNode.Get(0);

  const Ipv4Address staIp = ctx.staWifiIf.GetAddress(0);
  const Ipv4Address serverIp = ctx.serverIf.GetAddress(0);

  const double startS = GetEnvDoubleOr("T8_START_S", 1.0);
  const double durS   = GetEnvDoubleOr("T8_DURATION_S", 120.0);
  const double chunkS = GetEnvDoubleOr("T8_CHUNK_S", 1.0);
  const double stopS  = startS + durS;

  if (durS <= 0.0 || chunkS <= 0.0)
  {
    NS_FATAL_ERROR("T8Stability: invalid duration/chunk.");
  }

  std::string mode = GetEnvOr("T8_LOAD_MODE", "tcp");
  for (auto& c : mode) c = static_cast<char>(std::tolower(c));
  const bool useUdp = (mode == "udp");

  TrafficFactory tf(cfg);

  // 1) Sustained load (DL: server -> STA)
  FlowApps loadApps;
  if (!useUdp)
  {
    tf.ApplyTcpDefaultsFromEnv();

    TcpFlowSpec s;
    s.sender = server;
    s.receiver = sta;
    s.receiverIp = staIp;
    s.port = 54000;
    s.startS = startS;
    s.stopS  = stopS;
    s.sendSizeB = GetEnvU32Or("T8_TCP_SEND_SIZE_B", 1448);
    s.maxBytes = 0;

    loadApps = tf.InstallTcpBulk(s);
  }
  else
  {
    const uint32_t pktSizeB = GetEnvU32Or("T8_UDP_PKT_SIZE_B", 1200);
    const std::string rateStr = GetEnvOr("T8_UDP_RATE", "200M");

    uint64_t rateBps = 200000000ULL;
    try { rateBps = RunConfig::ParseRateBps(rateStr); } catch (...) {}

    UdpFlowSpec s;
    s.sender = server;
    s.receiver = sta;
    s.receiverIp = staIp;
    s.port = 54000;
    s.startS = startS;
    s.stopS  = stopS;
    s.pktSizeB = pktSizeB;
    s.offeredRateBps = rateBps;

    loadApps = tf.InstallUdpOnOff(s);
  }

  if (!loadApps.sinkPtr)
  {
    NS_FATAL_ERROR("T8Stability: PacketSink pointer missing (needed for chunk goodput).");
  }

  // 2) Optional ping in parallel (STA -> Server)
  const bool pingEnable = GetEnvBoolOr("T8_PING_ENABLE", true);

  Ptr<ns3::Ping> pingApp;
  if (pingEnable)
  {
    PingSpec p;
    p.sender = sta;
    p.targetIp = serverIp;
    p.startS = startS;
    p.stopS  = stopS;
    p.intervalS = GetEnvDoubleOr("T8_PING_INTERVAL_S", cfg.t5PingIntervalS);
    p.sizeB = GetEnvU32Or("T8_PING_SIZE_B", 64);
    p.verbose = false;
    p.tag = "t8";

    ApplicationContainer pingApps = tf.InstallPing(p);
    pingApp = DynamicCast<ns3::Ping>(pingApps.Get(0));
    if (!pingApp)
    {
      NS_LOG_WARN("T8Stability: ns3::Ping cast failed; disabling RTT series.");
    }
  }

  // 3) Schedule chunk ticks
  auto* st = new T8State();
  st->metrics = &metrics;
  st->sink = loadApps.sinkPtr;
  st->lastRxBytes = st->sink->GetTotalRx();
  st->chunkS = chunkS;
  st->stopS = stopS;
  st->pingEnabled = (pingEnable && pingApp != nullptr);
  st->tag = "t8";

  if (st->pingEnabled)
  {
    pingApp->TraceConnectWithoutContext("Rtt", MakeBoundCallback(&OnPingRtt, st));
  }

  Simulator::Schedule(Seconds(startS + chunkS), &ChunkTick, st);

  Simulator::Stop(Seconds(stopS + 2.0));

  NS_LOG_INFO("T8 stability: mode=" << (useUdp ? "udp" : "tcp")
              << " start=" << startS << " stop=" << stopS
              << " chunk=" << chunkS
              << " ping=" << (st->pingEnabled ? "on" : "off"));
  // st intentionally leaked until Simulator::Destroy()
}

} // namespace singleap
