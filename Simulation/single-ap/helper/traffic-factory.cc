#include "traffic-factory.h"

#include <cstdlib>
#include <string>

#include "ns3/core-module.h"
#include "ns3/internet-module.h"
#include "ns3/applications-module.h"
#include "ns3/internet-apps-module.h"

using namespace ns3;

namespace singleap {

NS_LOG_COMPONENT_DEFINE("TrafficFactory");

TrafficFactory::TrafficFactory(const RunConfig& cfg)
  : m_cfg(cfg)
{
}

std::string
TrafficFactory::GetEnvOr(const char* key, const std::string& fallback)
{
  const char* v = std::getenv(key);
  if (!v)
  {
    return fallback;
  }
  return std::string(v);
}

uint32_t
TrafficFactory::GetEnvU32Or(const char* key, uint32_t fallback)
{
  const char* v = std::getenv(key);
  if (!v)
  {
    return fallback;
  }
  try
  {
    return static_cast<uint32_t>(std::stoul(std::string(v)));
  }
  catch (...)
  {
    return fallback;
  }
}

void
TrafficFactory::StartStop(ApplicationContainer& c, double startS, double stopS)
{
  c.Start(Seconds(startS));
  c.Stop(Seconds(stopS));
}

void
TrafficFactory::ApplyTcpDefaultsFromEnv() const
{
  // Optional:
  //  TCP_VARIANT=TcpCubic / TcpNewReno / ...
  //  TCP_SEGMENT_SIZE_B=1448
  const std::string var = GetEnvOr("TCP_VARIANT", "");
  if (!var.empty())
  {
    std::string typeName = var;
    if (typeName.rfind("ns3::", 0) != 0)
    {
      typeName = "ns3::" + typeName;
    }

    TypeId tid;
    if (TypeId::LookupByNameFailSafe(typeName, &tid))
    {
      Config::SetDefault("ns3::TcpL4Protocol::SocketType", TypeIdValue(tid));
      NS_LOG_INFO("TCP variant set: " << typeName);
    }
    else
    {
      NS_LOG_WARN("TCP_VARIANT not found: " << typeName << " (ignored)");
    }
  }

  const uint32_t seg = GetEnvU32Or("TCP_SEGMENT_SIZE_B", 0);
  if (seg > 0)
  {
    Config::SetDefault("ns3::TcpSocket::SegmentSize", UintegerValue(seg));
    NS_LOG_INFO("TCP segment size set: " << seg);
  }
}

FlowApps
TrafficFactory::InstallTcpBulk(const TcpFlowSpec& spec) const
{
  FlowApps out;

  if (!spec.sender || !spec.receiver)
  {
    NS_FATAL_ERROR("InstallTcpBulk: sender/receiver is null");
  }

  // Sink on receiver
  PacketSinkHelper sinkHelper("ns3::TcpSocketFactory",
                              InetSocketAddress(Ipv4Address::GetAny(), spec.port));
  out.sinks = sinkHelper.Install(spec.receiver);
  // keep sink alive slightly after stop to drain
  StartStop(out.sinks, 0.0, spec.stopS + 2.0);

  out.sinkPtr = DynamicCast<PacketSink>(out.sinks.Get(0));

  // Source on sender
  BulkSendHelper bulk("ns3::TcpSocketFactory", InetSocketAddress(spec.receiverIp, spec.port));
  // NOTE: attribute type is UintegerValue in many ns-3 versions; clamp to 32-bit for safety.
  // 0 means unlimited; for >4GiB runs you can extend later using a different attribute type if needed.
  bulk.SetAttribute("MaxBytes", UintegerValue(static_cast<uint32_t>(spec.maxBytes)));
  bulk.SetAttribute("SendSize", UintegerValue(spec.sendSizeB));

  out.sources = bulk.Install(spec.sender);
  StartStop(out.sources, spec.startS, spec.stopS);

  return out;
}

FlowApps
TrafficFactory::InstallUdpOnOff(const UdpFlowSpec& spec) const
{
  FlowApps out;

  if (!spec.sender || !spec.receiver)
  {
    NS_FATAL_ERROR("InstallUdpOnOff: sender/receiver is null");
  }

  // Sink on receiver
  PacketSinkHelper sinkHelper("ns3::UdpSocketFactory",
                              InetSocketAddress(Ipv4Address::GetAny(), spec.port));
  out.sinks = sinkHelper.Install(spec.receiver);
  StartStop(out.sinks, 0.0, spec.stopS + 2.0);

  out.sinkPtr = DynamicCast<PacketSink>(out.sinks.Get(0));

  // Source on sender
  OnOffHelper onoff("ns3::UdpSocketFactory", InetSocketAddress(spec.receiverIp, spec.port));
  onoff.SetAttribute("DataRate", DataRateValue(DataRate(spec.offeredRateBps)));
  onoff.SetAttribute("PacketSize", UintegerValue(spec.pktSizeB));
  onoff.SetAttribute("OnTime", StringValue("ns3::ConstantRandomVariable[Constant=1]"));
  onoff.SetAttribute("OffTime", StringValue("ns3::ConstantRandomVariable[Constant=0]"));

  out.sources = onoff.Install(spec.sender);
  StartStop(out.sources, spec.startS, spec.stopS);

  return out;
}

FlowApps
TrafficFactory::InstallUdpSweep(const std::vector<UdpFlowSpec>& specs) const
{
  FlowApps out;

  if (specs.empty())
  {
    return out;
  }

  // We install one sink per unique (receiver, port).
  // For simplicity: assume same receiver across specs (true for our T3 use-case).
  Ptr<Node> receiver = specs[0].receiver;
  if (!receiver)
  {
    NS_FATAL_ERROR("InstallUdpSweep: receiver is null");
  }

  // Sinks
  for (const auto& s : specs)
  {
    if (!s.receiver || s.receiver != receiver)
    {
      NS_FATAL_ERROR("InstallUdpSweep: mixed receivers not supported in one call");
    }
    PacketSinkHelper sinkHelper("ns3::UdpSocketFactory",
                                InetSocketAddress(Ipv4Address::GetAny(), s.port));
    ApplicationContainer one = sinkHelper.Install(receiver);
    // keep alive long enough
    StartStop(one, 0.0, s.stopS + 2.0);
    out.sinks.Add(one);

    if (!out.sinkPtr)
    {
      out.sinkPtr = DynamicCast<PacketSink>(one.Get(0));
    }
  }

  // Sources
  for (const auto& s : specs)
  {
    if (!s.sender)
    {
      NS_FATAL_ERROR("InstallUdpSweep: sender is null");
    }
    OnOffHelper onoff("ns3::UdpSocketFactory", InetSocketAddress(s.receiverIp, s.port));
    onoff.SetAttribute("DataRate", DataRateValue(DataRate(s.offeredRateBps)));
    onoff.SetAttribute("PacketSize", UintegerValue(s.pktSizeB));
    onoff.SetAttribute("OnTime", StringValue("ns3::ConstantRandomVariable[Constant=1]"));
    onoff.SetAttribute("OffTime", StringValue("ns3::ConstantRandomVariable[Constant=0]"));

    ApplicationContainer one = onoff.Install(s.sender);
    StartStop(one, s.startS, s.stopS);
    out.sources.Add(one);
  }

  return out;
}

ApplicationContainer
TrafficFactory::InstallPing(const PingSpec& spec) const
{
  if (!spec.sender)
  {
    NS_FATAL_ERROR("InstallPing: sender is null");
  }

  PingHelper ping(spec.targetIp);
  ping.SetAttribute("Interval", TimeValue(Seconds(spec.intervalS)));
  ping.SetAttribute("Size", UintegerValue(spec.sizeB));

  // "Verbose" is not available in all ns-3 versions; guard before setting it.
  {
    TypeId tid;
    if (TypeId::LookupByNameFailSafe("ns3::Ping", &tid))
    {
      TypeId::AttributeInformation info;
      if (tid.LookupAttributeByName("Verbose", &info))
      {
        ping.SetAttribute("Verbose", BooleanValue(spec.verbose));
      }
    }
  }

  ApplicationContainer apps = ping.Install(spec.sender);
  StartStop(apps, spec.startS, spec.stopS);
  return apps;
}

} // namespace singleap
