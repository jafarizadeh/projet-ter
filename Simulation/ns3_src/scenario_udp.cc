// ============================================================================
// scenario_udp.cc
// UDP offered-load scenario for ter-sim (ns-3.46).
//
// Purpose:
//  - Run a single AP/STA Wi-Fi topology with UDP traffic at a configured
//    offered load (OnOff-style) to study capacity and delay under load.
//  - Periodically log KPI snapshots to a CSV file (FlowMonitor-based),
//    including loss and jitter metrics relevant to UDP.
//  - Optionally run an in-band UDP echo RTT probe (STA <-> AP) to estimate RTT
//    independently from the offered-load stream.
//
// Inputs (CLI via ParseCommonArgs):
//  - band_ghz, distance class/meters, seed, simTime, warmup, logStepSec,
//    appStartSec, offeredLoadMbps (UDP), packetSizeBytes, and outputCsv (path).
//
// Optional inputs (environment variables):
//  - TER_SIM_PROBE (default: 1)          Enable/disable RTT probe
//  - TER_SIM_PROBE_PORT (default: 9000)  UDP echo port on AP
//  - TER_SIM_PROBE_INTERVAL_MS (100)     Probe interval
//  - TER_SIM_PROBE_SIZE_BYTES (32)       Probe payload size (min 16 bytes)
//
// Outputs:
//  - CSV time series written by CsvLogger to cfg.outputCsv.
//
// Notes:
//  - Measurement window is [warmup, simTime]; the probe starts at
//    max(warmup, appStartSec) to avoid transient startup artifacts.
// ============================================================================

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
// Environment variable helpers
// ---------------------------
// These helpers provide lightweight runtime toggles without expanding the CLI.
// Invalid or missing values fall back to the provided defaults.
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
// RTT probe (UDP echo): STA -> AP -> STA
// ============================================================
// Lightweight RTT sampling using a UDP echo path:
//  - STA sends timestamped probes to AP,
//  - AP echoes payload back to STA,
//  - STA computes RTT from embedded send timestamp.
// Samples are recorded through CsvLogger::AddProbeRttSampleMs().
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

    // Probe execution requires a valid AP/STA context and a logger sink.
    NS_ABORT_MSG_IF(m_apNode == nullptr || m_staNode == nullptr, "RttProbe: nodes are null");
    NS_ABORT_MSG_IF(m_logger == nullptr, "RttProbe: logger is null");

    // AP side: bind and echo received packets back to sender.
    m_apSock = Socket::CreateSocket(m_apNode, UdpSocketFactory::GetTypeId());
    InetSocketAddress apLocal(Ipv4Address::GetAny(), m_port);
    NS_ABORT_MSG_IF(m_apSock->Bind(apLocal) != 0, "RttProbe(AP): Bind failed");
    m_apSock->SetRecvCallback(MakeCallback(&RttProbe::OnApRecv, this));

    // STA side: bind ephemeral port, send probes to AP, receive echoes.
    m_staSock = Socket::CreateSocket(m_staNode, UdpSocketFactory::GetTypeId());
    InetSocketAddress staLocal(Ipv4Address::GetAny(), 0);
    NS_ABORT_MSG_IF(m_staSock->Bind(staLocal) != 0, "RttProbe(STA): Bind failed");
    m_staSock->SetRecvCallback(MakeCallback(&RttProbe::OnStaRecv, this));

    Simulator::Schedule(m_startTime, &RttProbe::SendOnce, this);
  }

private:
  // Probe payload header (first 16 bytes): magic | seq | tSendNs.
  static constexpr uint32_t kMagic = 0x52545430; // 'RTT0'
  static constexpr uint32_t kMinPayloadBytes = 16;

  void OnApRecv(Ptr<Socket> sock)
  {
    // Echo server behavior: no parsing, return the same packet as received.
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
    // STA computes RTT from embedded timestamp and logs samples via CsvLogger.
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

        // Filter to ensure only probe packets are used for RTT estimation.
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
    // Stop conditions: disabled or beyond configured stop time.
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
  cfg.scenario = "udp";
  ParseCommonArgs(argc, argv, cfg);

  SimContext ctx;
  BuildWifiTopology(cfg, ctx);
  InstallUdpApps(cfg, ctx);

  CsvLogger logger(cfg, ctx.flowMon, &ctx.flowHelper);

  // RSSI traces: connect MonitorSnifferRx-based callbacks for both AP and STA.
  NetDeviceContainer apDev;  apDev.Add(ctx.devices.Get(0));
  NetDeviceContainer staDev; staDev.Add(ctx.devices.Get(1));
  ConnectRssiTraces(apDev, staDev, &logger);

  // RTT probe: enabled by default; configurable via TER_SIM_PROBE* variables.
  const bool probe = EnvBool("TER_SIM_PROBE", true);
  const uint16_t probePort = EnvU16("TER_SIM_PROBE_PORT", 9000);
  const uint32_t probeIntervalMs = EnvU32("TER_SIM_PROBE_INTERVAL_MS", 100);
  const uint32_t probeSize = EnvU32("TER_SIM_PROBE_SIZE_BYTES", 32);

  // Align probe window with measurement region (skip warmup + app startup).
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

  // Periodic KPI snapshots (FlowMonitor-derived) written to the CSV logger.
  SchedulePeriodicLogging(&logger, cfg.warmup, cfg.simTime, cfg.logStepSec);

  Simulator::Stop(Seconds(cfg.simTime + 0.1));
  Simulator::Run();
  Simulator::Destroy();

  logger.Close();
  return 0;
}