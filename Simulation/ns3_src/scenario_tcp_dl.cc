#include <algorithm>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "ns3/core-module.h"
#include "ns3/internet-module.h"
#include "ns3/network-module.h"

#include "wifi_config.h"
#include "wifi_topology.h"
#include "wifi_logging.h"
#include "wifi_rssi.h"

using namespace ns3;
using namespace ter_sim;

// ---------------------------
// ENV helpers
// ---------------------------
static bool EnvBool(const char* name, bool defVal)
{
  const char* v = std::getenv(name);
  if (!v) return defVal;
  std::string s(v);
  return !(s == "0" || s == "false" || s == "FALSE" || s == "no" || s == "NO");
}

static uint32_t EnvU32(const char* name, uint32_t defVal)
{
  const char* v = std::getenv(name);
  if (!v) return defVal;
  try
  {
    long long x = std::stoll(std::string(v));
    if (x < 0) return defVal;
    return static_cast<uint32_t>(x);
  }
  catch (...)
  {
    return defVal;
  }
}

static uint16_t EnvU16(const char* name, uint16_t defVal)
{
  const char* v = std::getenv(name);
  if (!v) return defVal;
  try
  {
    long long x = std::stoll(std::string(v));
    if (x < 0 || x > 65535) return defVal;
    return static_cast<uint16_t>(x);
  }
  catch (...)
  {
    return defVal;
  }
}

// ============================================================
// RTT probe (UDP echo): STA -> AP -> STA, compute RTT at STA
// ============================================================
class RttProbe
{
public:
  void Configure(bool enabled,
                 uint16_t port,
                 uint32_t sizeBytes,
                 uint32_t intervalMs,
                 double startTimeSec,
                 double stopTimeSec,
                 Ptr<Node> apNode,
                 Ptr<Node> staNode,
                 Ipv4Address apAddr,
                 CsvLogger* logger)
  {
    m_enabled = enabled;
    m_port = port;
    m_sizeBytes = std::max<uint32_t>(sizeBytes, kMinPayloadBytes);
    m_interval = MilliSeconds(intervalMs == 0 ? 100 : intervalMs);
    m_startTime = Seconds(startTimeSec);
    m_stopTime = Seconds(stopTimeSec);
    m_apNode = apNode;
    m_staNode = staNode;
    m_apAddr = apAddr;
    m_logger = logger;
  }

  void Start()
  {
    if (!m_enabled) return;

    NS_ABORT_MSG_IF(m_apNode == nullptr || m_staNode == nullptr, "RttProbe: nodes are null");
    NS_ABORT_MSG_IF(m_logger == nullptr, "RttProbe: logger is null");

    m_apSock = Socket::CreateSocket(m_apNode, UdpSocketFactory::GetTypeId());
    InetSocketAddress apLocal(Ipv4Address::GetAny(), m_port);
    NS_ABORT_MSG_IF(m_apSock->Bind(apLocal) != 0, "RttProbe(AP): Bind failed");
    m_apSock->SetRecvCallback(MakeCallback(&RttProbe::OnApRecv, this));

    m_staSock = Socket::CreateSocket(m_staNode, UdpSocketFactory::GetTypeId());
    InetSocketAddress staLocal(Ipv4Address::GetAny(), 0);
    NS_ABORT_MSG_IF(m_staSock->Bind(staLocal) != 0, "RttProbe(STA): Bind failed");
    m_staSock->SetRecvCallback(MakeCallback(&RttProbe::OnStaRecv, this));

    Simulator::Schedule(m_startTime, &RttProbe::SendOnce, this);
  }

private:
  static constexpr uint32_t kMagic = 0x52545430; // 'RTT0'
  static constexpr uint32_t kMinPayloadBytes = 16;

  void OnApRecv(Ptr<Socket> sock)
  {
    Address from;
    while (true)
    {
      Ptr<Packet> p = sock->RecvFrom(from);
      if (!p || p->GetSize() == 0) break;
      sock->SendTo(p, 0, from);
    }
  }

  void OnStaRecv(Ptr<Socket> /*sock*/)
  {
    Address from;
    while (true)
    {
      Ptr<Packet> p = m_staSock->RecvFrom(from);
      if (!p || p->GetSize() == 0) break;

      uint8_t buf[32] = {0};
      const uint32_t toCopy = std::min<uint32_t>(p->GetSize(), sizeof(buf));
      p->CopyData(buf, toCopy);

      if (toCopy >= kMinPayloadBytes)
      {
        uint32_t magic = 0, seq = 0;
        uint64_t tSendNs = 0;

        std::memcpy(&magic,  buf + 0, 4);
        std::memcpy(&seq,    buf + 4, 4);
        std::memcpy(&tSendNs,buf + 8, 8);

        if (magic == kMagic)
        {
          (void)seq;
          const uint64_t nowNs = static_cast<uint64_t>(Simulator::Now().GetNanoSeconds());
          if (nowNs >= tSendNs)
          {
            const double rttMs = static_cast<double>(nowNs - tSendNs) / 1e6;
            m_logger->AddProbeRttSampleMs(rttMs);
          }
        }
      }
    }
  }

  void SendOnce()
  {
    if (!m_enabled) return;
    const Time now = Simulator::Now();
    if (now >= m_stopTime) return;

    std::vector<uint8_t> payload(m_sizeBytes, 0);

    const uint32_t magic = kMagic;
    const uint32_t seq = m_seq++;
    const uint64_t tSendNs = static_cast<uint64_t>(now.GetNanoSeconds());

    std::memcpy(payload.data() + 0, &magic, 4);
    std::memcpy(payload.data() + 4, &seq, 4);
    std::memcpy(payload.data() + 8, &tSendNs, 8);

    Ptr<Packet> pkt = Create<Packet>(payload.data(), payload.size());
    InetSocketAddress dst(m_apAddr, m_port);
    m_staSock->SendTo(pkt, 0, dst);

    Simulator::Schedule(m_interval, &RttProbe::SendOnce, this);
  }

private:
  bool m_enabled{false};
  uint16_t m_port{9000};
  uint32_t m_sizeBytes{32};
  Time m_interval{MilliSeconds(100)};
  Time m_startTime{Seconds(0.0)};
  Time m_stopTime{Seconds(0.0)};

  Ptr<Node> m_apNode;
  Ptr<Node> m_staNode;
  Ipv4Address m_apAddr;

  Ptr<Socket> m_apSock;
  Ptr<Socket> m_staSock;

  uint32_t m_seq{1};
  CsvLogger* m_logger{nullptr};
};

int main(int argc, char** argv)
{
  SimConfig cfg;
  cfg.scenario = "tcp_dl";
  ParseCommonArgs(argc, argv, cfg);

  SimContext ctx;
  BuildWifiTopology(cfg, ctx);
  InstallTcpDlApps(cfg, ctx);

  CsvLogger logger(cfg, ctx.flowMon, &ctx.flowHelper);

  // RSSI traces
  NetDeviceContainer apDev;  apDev.Add(ctx.devices.Get(0));
  NetDeviceContainer staDev; staDev.Add(ctx.devices.Get(1));
  ConnectRssiTraces(apDev, staDev, &logger);

  // Probe: default ON (disable with TER_SIM_PROBE=0)
  const bool probe = EnvBool("TER_SIM_PROBE", true);
  const uint16_t probePort = EnvU16("TER_SIM_PROBE_PORT", 9000);
  const uint32_t probeIntervalMs = EnvU32("TER_SIM_PROBE_INTERVAL_MS", 100);
  const uint32_t probeSize = EnvU32("TER_SIM_PROBE_SIZE_BYTES", 32);

  const double probeStart = std::max(cfg.warmup, cfg.appStartSec);
  const double probeStop  = std::max(probeStart + 1e-6, cfg.simTime);

  RttProbe rttProbe;
  rttProbe.Configure(probe,
                     probePort,
                     probeSize,
                     probeIntervalMs,
                     probeStart,
                     probeStop,
                     ctx.nodes.Get(0),
                     ctx.nodes.Get(1),
                     ctx.ifaces.GetAddress(0),
                     &logger);
  rttProbe.Start();

  SchedulePeriodicLogging(&logger, cfg.warmup, cfg.simTime, cfg.logStepSec);

  Simulator::Stop(Seconds(cfg.simTime + 0.1));
  Simulator::Run();

  // sink check
  Ptr<PacketSink> sink = nullptr;
  const uint32_t nApps = ctx.nodes.Get(1)->GetNApplications();
  for (uint32_t i = 0; i < nApps; ++i)
  {
    Ptr<Application> app = ctx.nodes.Get(1)->GetApplication(i);
    Ptr<PacketSink> s = DynamicCast<PacketSink>(app);
    if (s) { sink = s; break; }
  }
  if (sink)
  {
    NS_LOG_UNCOND("TCP_DL sink total Rx bytes = " << sink->GetTotalRx());
  }
  else
  {
    NS_LOG_UNCOND("TCP_DL sink not found on STA");
  }

  Simulator::Destroy();
  logger.Close();
  return 0;
}