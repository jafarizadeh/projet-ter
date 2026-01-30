#include "t2_tcp.h"

#include <cstdlib>
#include <string>

#include "ns3/core-module.h"
#include "ns3/internet-module.h"

using namespace ns3;

namespace singleap {

NS_LOG_COMPONENT_DEFINE("T2Tcp");

static uint32_t GetEnvU32Or(const char* key, uint32_t fallback)
{
  const char* v = std::getenv(key);
  if (!v) return fallback;
  try { return static_cast<uint32_t>(std::stoul(std::string(v))); }
  catch (...) { return fallback; }
}

static uint64_t GetEnvU64Or(const char* key, uint64_t fallback)
{
  const char* v = std::getenv(key);
  if (!v) return fallback;
  try { return static_cast<uint64_t>(std::stoull(std::string(v))); }
  catch (...) { return fallback; }
}

void T2Tcp::Run(const RunConfig& cfg, ScenarioContext& ctx, MetricsCollector& /*metrics*/)
{
  if (ctx.staNodes.GetN() == 0 || ctx.serverNode.GetN() == 0)
  {
    NS_FATAL_ERROR("T2Tcp requires STA and Server nodes.");
  }
  if (ctx.staWifiIf.GetN() == 0 || ctx.serverIf.GetN() == 0)
  {
    NS_FATAL_ERROR("T2Tcp requires IP interfaces assigned before Run().");
  }

  TrafficFactory tf(cfg);
  tf.ApplyTcpDefaultsFromEnv();

  const double startT = cfg.t2WarmupS;
  const double stopT  = cfg.t2WarmupS + cfg.t2DurTcpS;

  const bool isDl = (cfg.t2Dir == RunConfig::Direction::kDl);

  Ptr<Node> sender   = isDl ? ctx.serverNode.Get(0) : ctx.staNodes.Get(0);
  Ptr<Node> receiver = isDl ? ctx.staNodes.Get(0)   : ctx.serverNode.Get(0);

  const Ipv4Address receiverIp = isDl ? ctx.staWifiIf.GetAddress(0) : ctx.serverIf.GetAddress(0);

  const uint16_t basePort = 50000;
  const uint16_t nFlows = cfg.t2Parallel;

  const uint32_t sendSizeB = GetEnvU32Or("T2_SEND_SIZE_B", 1448);
  const uint64_t maxBytes  = GetEnvU64Or("T2_MAX_BYTES", 0); // 0 => unlimited

  for (uint16_t i = 0; i < nFlows; ++i)
  {
    TcpFlowSpec s;
    s.sender = sender;
    s.receiver = receiver;
    s.receiverIp = receiverIp;
    s.port = static_cast<uint16_t>(basePort + i);
    s.startS = startT;
    s.stopS  = stopT;
    s.sendSizeB = sendSizeB;
    s.maxBytes  = maxBytes;

    tf.InstallTcpBulk(s);
  }

  Simulator::Stop(Seconds(stopT + 2.0));

  NS_LOG_INFO("T2 TCP " << (isDl ? "DL" : "UL")
                       << " flows=" << nFlows
                       << " start=" << startT << " stop=" << stopT
                       << " recvIp=" << receiverIp
                       << " sendSizeB=" << sendSizeB);
}

} // namespace singleap
