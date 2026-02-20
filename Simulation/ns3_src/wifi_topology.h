#ifndef TER_SIM_WIFI_TOPOLOGY_H
#define TER_SIM_WIFI_TOPOLOGY_H

#include <sstream>
#include <string>

#include "ns3/applications-module.h"
#include "ns3/core-module.h"
#include "ns3/internet-module.h"
#include "ns3/mobility-module.h"
#include "ns3/network-module.h"
#include "ns3/wifi-module.h"

#include "wifi_config.h"

// band-specific profiles
#include "wifi_profile_common.h"
#include "wifi_profile_24g.h"
#include "wifi_profile_5g.h"
#include "wifi_profile_6g.h"

namespace ter_sim
{
using namespace ns3;

// -----------------------------
// Topology
// -----------------------------
inline void BuildWifiTopology(const SimConfig& cfg, SimContext& ctx)
{
  ctx.nodes.Create(2);

  // 1) Wi-Fi helper
  WifiHelper wifi;

  // 2) Channel
  YansWifiChannelHelper channel;
  channel.SetPropagationDelay("ns3::ConstantSpeedPropagationDelayModel");
  channel.AddPropagationLoss("ns3::LogDistancePropagationLossModel",
                             "Exponent", DoubleValue(cfg.lossExponent));

  // 3) PHY
  YansWifiPhyHelper phy;
  phy.SetChannel(channel.Create());

  // 4) MAC + SSID (SSID will be set by profile apply)
  WifiMacHelper mac;
  Ssid ssid("ter-sim-ssid");

  // 5) Apply band profile (this sets: standard + rateManager + TxPower + ChannelSettings + ssidOut)
  if (cfg.band == "2.4")
  {
    ApplyWifiProfile24g(cfg, wifi, phy, mac, ssid);
  }
  else if (cfg.band == "5")
  {
    ApplyWifiProfile5g(cfg, wifi, phy, mac, ssid);
  }
  else if (cfg.band == "6")
  {
    ApplyWifiProfile6g(cfg, wifi, phy, mac, ssid);
  }
  else
  {
    NS_ABORT_MSG("Invalid cfg.band=" << cfg.band);
  }

  // 6) Install devices (stable ordering: devices[0]=AP, devices[1]=STA)
  mac.SetType("ns3::StaWifiMac",
              "Ssid", SsidValue(ssid),
              "ActiveProbing", BooleanValue(false));
  NetDeviceContainer staDev = wifi.Install(phy, mac, ctx.nodes.Get(1));

  mac.SetType("ns3::ApWifiMac",
              "Ssid", SsidValue(ssid));
  NetDeviceContainer apDev = wifi.Install(phy, mac, ctx.nodes.Get(0));

  ctx.devices.Add(apDev);
  ctx.devices.Add(staDev);

  // 7) Mobility
  MobilityHelper mobility;
  Ptr<ListPositionAllocator> pos = CreateObject<ListPositionAllocator>();
  pos->Add(Vector(0.0, 0.0, 0.0));

  const double dMeters =
    (cfg.distanceMeters > 0.0) ? cfg.distanceMeters : DistanceFromClass(cfg.distanceClass);

  pos->Add(Vector(dMeters, 0.0, 0.0));
  mobility.SetPositionAllocator(pos);
  mobility.SetMobilityModel("ns3::ConstantPositionMobilityModel");
  mobility.Install(ctx.nodes);

  // 8) IP stack
  InternetStackHelper stack;
  stack.Install(ctx.nodes);

  Ipv4AddressHelper addr;
  addr.SetBase("10.1.1.0", "255.255.255.0");
  ctx.ifaces = addr.Assign(ctx.devices);

  Ipv4GlobalRoutingHelper::PopulateRoutingTables();

  // 9) FlowMonitor
  ctx.flowMon = ctx.flowHelper.InstallAll();

  NS_ABORT_MSG_IF(ctx.ifaces.GetN() != 2, "IPv4 assignment failed: expected 2 interfaces");
}

// -----------------------------
// Application installers (unchanged)
// -----------------------------
inline void InstallTcpDlApps(const SimConfig& cfg, SimContext& ctx)
{
  PacketSinkHelper sinkHelper("ns3::TcpSocketFactory",
                              InetSocketAddress(Ipv4Address::GetAny(), cfg.port));
  auto sinkApp = sinkHelper.Install(ctx.nodes.Get(1));
  sinkApp.Start(Seconds(0.0));
  sinkApp.Stop(Seconds(cfg.simTime));

  BulkSendHelper bulk("ns3::TcpSocketFactory",
                      InetSocketAddress(ctx.ifaces.GetAddress(1), cfg.port));
  bulk.SetAttribute("MaxBytes", UintegerValue(0));

  auto srcApp = bulk.Install(ctx.nodes.Get(0));
  srcApp.Start(Seconds(cfg.appStartSec));
  srcApp.Stop(Seconds(cfg.simTime));
}

inline void InstallTcpUlApps(const SimConfig& cfg, SimContext& ctx)
{
  PacketSinkHelper sinkHelper("ns3::TcpSocketFactory",
                              InetSocketAddress(Ipv4Address::GetAny(), cfg.port));
  auto sinkApp = sinkHelper.Install(ctx.nodes.Get(0));
  sinkApp.Start(Seconds(0.0));
  sinkApp.Stop(Seconds(cfg.simTime));

  BulkSendHelper bulk("ns3::TcpSocketFactory",
                      InetSocketAddress(ctx.ifaces.GetAddress(0), cfg.port));
  bulk.SetAttribute("MaxBytes", UintegerValue(0));

  auto srcApp = bulk.Install(ctx.nodes.Get(1));
  srcApp.Start(Seconds(cfg.appStartSec));
  srcApp.Stop(Seconds(cfg.simTime));
}

inline void InstallUdpApps(const SimConfig& cfg, SimContext& ctx)
{
  PacketSinkHelper sinkHelper("ns3::UdpSocketFactory",
                              InetSocketAddress(Ipv4Address::GetAny(), cfg.port));
  auto sinkApp = sinkHelper.Install(ctx.nodes.Get(1));
  sinkApp.Start(Seconds(0.0));
  sinkApp.Stop(Seconds(cfg.simTime));

  std::ostringstream rate;
  rate << cfg.offeredLoadMbps << "Mbps";

  OnOffHelper onoff("ns3::UdpSocketFactory",
                    InetSocketAddress(ctx.ifaces.GetAddress(1), cfg.port));
  onoff.SetAttribute("DataRate", DataRateValue(DataRate(rate.str())));
  onoff.SetAttribute("PacketSize", UintegerValue(cfg.packetSizeBytes));
  onoff.SetAttribute("OnTime", StringValue("ns3::ConstantRandomVariable[Constant=1]"));
  onoff.SetAttribute("OffTime", StringValue("ns3::ConstantRandomVariable[Constant=0]"));

  auto srcApp = onoff.Install(ctx.nodes.Get(0));
  srcApp.Start(Seconds(cfg.appStartSec));
  srcApp.Stop(Seconds(cfg.simTime));
}

} // namespace ter_sim

#endif // TER_SIM_WIFI_TOPOLOGY_H