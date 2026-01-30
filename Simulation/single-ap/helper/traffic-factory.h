#pragma once

#include <cstdint>
#include <string>
#include <vector>

#include "run_config.h"
#include "scenario-builder.h"

// ns-3
#include "ns3/applications-module.h"
#include "ns3/ipv4-address.h"
#include "ns3/ptr.h"
#include "ns3/packet-sink.h"
#include "ns3/node.h"

namespace singleap {

struct TcpFlowSpec
{
  ns3::Ptr<ns3::Node> sender;
  ns3::Ptr<ns3::Node> receiver;

  ns3::Ipv4Address receiverIp;
  uint16_t port = 50000;

  double startS = 1.0;
  double stopS  = 61.0;

  uint32_t sendSizeB = 1448;
  uint64_t maxBytes  = 0;   // 0 => unlimited
};

struct UdpFlowSpec
{
  ns3::Ptr<ns3::Node> sender;
  ns3::Ptr<ns3::Node> receiver;

  ns3::Ipv4Address receiverIp;
  uint16_t port = 53000;

  double startS = 1.0;
  double stopS  = 31.0;

  uint64_t offeredRateBps = 100000000ULL;
  uint32_t pktSizeB = 1200;
};

struct PingSpec
{
  ns3::Ptr<ns3::Node> sender;
  ns3::Ipv4Address targetIp;

  double startS = 1.0;
  double stopS  = 11.0;

  double intervalS = 0.2;
  uint32_t sizeB = 64;
  bool verbose = false;

  std::string tag = "ping";
};

struct FlowApps
{
  ns3::ApplicationContainer sources;
  ns3::ApplicationContainer sinks;

  // Optional: first sink cast to PacketSink (when applicable)
  ns3::Ptr<ns3::PacketSink> sinkPtr;
};

class TrafficFactory
{
public:
  explicit TrafficFactory(const RunConfig& cfg);

  // TCP: PacketSink + BulkSend
  FlowApps InstallTcpBulk(const TcpFlowSpec& spec) const;

  // UDP: PacketSink + OnOff (constant on)
  FlowApps InstallUdpOnOff(const UdpFlowSpec& spec) const;

  // UDP sweep helper: creates one sink per port and one onoff per spec entry
  // Useful for T3: provide multiple specs with different rate/port/start/stop.
  FlowApps InstallUdpSweep(const std::vector<UdpFlowSpec>& specs) const;

  // ICMP Ping: returns application container (caller can connect traces)
  ns3::ApplicationContainer InstallPing(const PingSpec& spec) const;

  // Optional TCP tuning from env (same knobs used in experiments)
  void ApplyTcpDefaultsFromEnv() const;

private:
  const RunConfig& m_cfg;

  static std::string GetEnvOr(const char* key, const std::string& fallback);
  static uint32_t GetEnvU32Or(const char* key, uint32_t fallback);

  static void StartStop(ns3::ApplicationContainer& c, double startS, double stopS);
};

} // namespace singleap
