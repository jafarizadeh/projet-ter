#include "t3_udp.h"

#include <cstdlib>
#include <iomanip>
#include <sstream>
#include <string>
#include <vector>

#include "ns3/core-module.h"
#include "ns3/internet-module.h"

using namespace ns3;

namespace singleap {

NS_LOG_COMPONENT_DEFINE("T3Udp");

static double GetEnvDoubleOr(const char* key, double fallback)
{
  const char* v = std::getenv(key);
  if (!v) return fallback;
  try { return std::stod(std::string(v)); }
  catch (...) { return fallback; }
}

static uint32_t GetEnvU32Or(const char* key, uint32_t fallback)
{
  const char* v = std::getenv(key);
  if (!v) return fallback;
  try { return static_cast<uint32_t>(std::stoul(std::string(v))); }
  catch (...) { return fallback; }
}

static std::string RateTag(uint64_t bps)
{
  std::ostringstream os;
  double mbps = static_cast<double>(bps) / 1e6;
  os << std::fixed << std::setprecision(0) << mbps << "Mbps";
  return os.str();
}

void T3Udp::Run(const RunConfig& cfg, ScenarioContext& ctx, MetricsCollector& metrics)
{
  if (!cfg.t3EnableUdpSweep)
  {
    NS_LOG_INFO("T3 UDP sweep disabled.");
    return;
  }
  if (ctx.staNodes.GetN() == 0 || ctx.serverNode.GetN() == 0)
  {
    NS_FATAL_ERROR("T3Udp requires STA and Server nodes.");
  }
  if (ctx.staWifiIf.GetN() == 0 || ctx.serverIf.GetN() == 0)
  {
    NS_FATAL_ERROR("T3Udp requires IP interfaces assigned before Run().");
  }
  if (cfg.t3UdpRatesBps.empty())
  {
    NS_FATAL_ERROR("T3Udp: empty rate list (T3_UDP_RATES_CSV).");
  }

  const bool isUl = (cfg.t3UdpDir == RunConfig::Direction::kUl);

  Ptr<Node> sender   = isUl ? ctx.staNodes.Get(0)   : ctx.serverNode.Get(0);
  Ptr<Node> receiver = isUl ? ctx.serverNode.Get(0) : ctx.staNodes.Get(0);

  const Ipv4Address receiverIp = isUl ? ctx.serverIf.GetAddress(0) : ctx.staWifiIf.GetAddress(0);

  const double sweepStartS = GetEnvDoubleOr("T3_START_S", 1.0);
  const double segDurS = cfg.t3UdpSweepSecondsS;
  const double gapS = GetEnvDoubleOr("T3_GAP_S", 1.0);

  const size_t n = cfg.t3UdpRatesBps.size();
  const double totalDurS = n * segDurS + (n - 1) * gapS;

  const uint16_t basePort = static_cast<uint16_t>(GetEnvU32Or("T3_UDP_BASE_PORT", 53000));
  const uint32_t pktSizeB = cfg.t3UdpPktSizeB;

  std::vector<UdpFlowSpec> specs;
  specs.reserve(n);

  for (size_t i = 0; i < n; ++i)
  {
    const uint64_t rateBps = cfg.t3UdpRatesBps[i];
    const double segStart = sweepStartS + i * (segDurS + gapS);
    const double segStop  = segStart + segDurS;

    UdpFlowSpec s;
    s.sender = sender;
    s.receiver = receiver;
    s.receiverIp = receiverIp;
    s.port = static_cast<uint16_t>(basePort + i);
    s.startS = segStart;
    s.stopS  = segStop;
    s.offeredRateBps = rateBps;
    s.pktSizeB = pktSizeB;

    specs.push_back(s);

    metrics.AddSeriesPoint(segStart, static_cast<double>(rateBps) / 1e6,
                           "t3_offered_load_mbps", RateTag(rateBps));
  }

  TrafficFactory tf(cfg);
  tf.InstallUdpSweep(specs);

  Simulator::Stop(Seconds(sweepStartS + totalDurS + 2.0));

  NS_LOG_INFO("T3 UDP sweep " << (isUl ? "UL" : "DL")
              << " points=" << n << " segDur=" << segDurS << " gap=" << gapS
              << " basePort=" << basePort);
}

} // namespace singleap
