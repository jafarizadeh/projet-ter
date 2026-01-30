#include "t5_bufferbloat.h"

#include <cstdlib>
#include <string>

#include "ns3/core-module.h"
#include "ns3/internet-module.h"
#include "ns3/applications-module.h"
#include "ns3/internet-apps-module.h"

using namespace ns3;

namespace singleap {

NS_LOG_COMPONENT_DEFINE("T5Bufferbloat");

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

static void OnPingRtt(MetricsCollector* metrics, const std::string& tag, uint16_t /*seq*/, ns3::Time rtt)
{
  if (!metrics) return;
  const double ms = rtt.GetMilliSeconds();
  metrics->AddRttSample(ms, tag);
}


void T5Bufferbloat::Run(const RunConfig& cfg, ScenarioContext& ctx, MetricsCollector& metrics)
{
  if (ctx.staNodes.GetN() == 0 || ctx.serverNode.GetN() == 0)
  {
    NS_FATAL_ERROR("T5Bufferbloat requires STA and Server nodes.");
  }
  if (ctx.staWifiIf.GetN() == 0 || ctx.serverIf.GetN() == 0)
  {
    NS_FATAL_ERROR("T5Bufferbloat requires IP interfaces assigned before Run().");
  }

  Ptr<Node> sta = ctx.staNodes.Get(0);
  Ptr<Node> server = ctx.serverNode.Get(0);

  const Ipv4Address staIp = ctx.staWifiIf.GetAddress(0);
  const Ipv4Address serverIp = ctx.serverIf.GetAddress(0);

  const double loadStartS = GetEnvDoubleOr("T5_LOAD_START_S", 1.0);
  const double pingStartS = GetEnvDoubleOr("T5_PING_START_S", 2.0);

  const double pingStopS = pingStartS + cfg.t5PingUnderLoadS;
  const double loadStopS = pingStopS + 1.0;

  TrafficFactory tf(cfg);

  // 1) Load (default DL: server -> STA)
  if (cfg.t5LoadMode == RunConfig::LoadMode::kTcp)
  {
    tf.ApplyTcpDefaultsFromEnv();

    TcpFlowSpec s;
    s.sender = server;
    s.receiver = sta;
    s.receiverIp = staIp;
    s.port = 51000;
    s.startS = loadStartS;
    s.stopS  = loadStopS;
    s.sendSizeB = GetEnvU32Or("T5_TCP_SEND_SIZE_B", 1448);
    s.maxBytes  = 0;

    tf.InstallTcpBulk(s);
  }
  else
  {
    UdpFlowSpec s;
    s.sender = server;
    s.receiver = sta;
    s.receiverIp = staIp;
    s.port = 52000;
    s.startS = loadStartS;
    s.stopS  = loadStopS;
    s.pktSizeB = GetEnvU32Or("T5_UDP_PKT_SIZE_B", 1200);
    s.offeredRateBps = cfg.t5LoadUdpRateBps;

    tf.InstallUdpOnOff(s);
  }

  // 2) Ping under load (STA -> Server)
  PingSpec p;
  p.sender = sta;
  p.targetIp = serverIp;
  p.startS = pingStartS;
  p.stopS  = pingStopS;
  p.intervalS = cfg.t5PingIntervalS;
  p.sizeB = GetEnvU32Or("T5_PING_SIZE_B", 64);
  p.verbose = false;
  p.tag = "under_load";

  ApplicationContainer pingApps = tf.InstallPing(p);

  Ptr<ns3::Ping> v4p = DynamicCast<ns3::Ping>(pingApps.Get(0));
  if (v4p)
  {
    v4p->TraceConnectWithoutContext("Rtt",
      MakeBoundCallback(&OnPingRtt, &metrics, std::string("under_load")));
  }
  else
  {
    NS_LOG_WARN("T5Bufferbloat: ns3::Ping cast failed; RTT samples not recorded.");
  }

  Simulator::Stop(Seconds(loadStopS + 2.0));

  NS_LOG_INFO("T5 bufferbloat: loadStart=" << loadStartS
              << " pingStart=" << pingStartS
              << " pingStop=" << pingStopS
              << " loadMode=" << (cfg.t5LoadMode == RunConfig::LoadMode::kTcp ? "tcp" : "udp"));
}

} // namespace singleap
