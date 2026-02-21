#ifndef TER_SIM_WIFI_TOPOLOGY_H
#define TER_SIM_WIFI_TOPOLOGY_H

// ============================================================================
// wifi_topology.h
// Single-link Wi-Fi topology builder + application installers.
//
// Purpose:
//  - Build the common ns-3 topology used by all scenarios (TCP DL, TCP UL, UDP):
//      * 2 nodes: [0]=AP, [1]=STA
//      * Yans channel + LogDistance path-loss (Exponent is a factor)
//      * PHY/MAC configured via band profile (2.4/5/6 GHz)
//      * ConstantPosition mobility with configurable AP–STA distance
//      * IPv4 stack + /24 addressing + routing tables
//      * FlowMonitor installed on all nodes
//
// Design constraints:
//  - Band-specific decisions MUST be isolated in wifi_profile_*.h.
//    This file only selects the correct profile based on cfg.band and then
//    builds a stable topology/container contract.
//
// Container contract (must remain stable for scripts and scenario code):
//  - ctx.nodes:   [0]=AP, [1]=STA
//  - ctx.devices: [0]=AP device, [1]=STA device
//  - ctx.ifaces:  [0]=AP IPv4,   [1]=STA IPv4
//
// Notes:
//  - ActiveProbing is disabled on the STA to reduce variability.
//  - FlowMonitor provides aggregate per-flow counters used by CsvLogger.
// ============================================================================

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
  // Topology contract: exactly 2 nodes (AP, STA).
  ctx.nodes.Create(2);

  // 1) Wi-Fi helper (standard/rate control set by band profile).
  WifiHelper wifi;

  // 2) Channel: propagation delay + log-distance path loss (factor-level exponent).
  YansWifiChannelHelper channel;
  channel.SetPropagationDelay("ns3::ConstantSpeedPropagationDelayModel");
  channel.AddPropagationLoss("ns3::LogDistancePropagationLossModel",
                             "Exponent", DoubleValue(cfg.lossExponent));

  // 3) PHY bound to the channel (band profile will set channel settings and Tx power).
  YansWifiPhyHelper phy;
  phy.SetChannel(channel.Create());

  // 4) MAC helper + SSID placeholder (SSID may be overridden/validated by profile).
  WifiMacHelper mac;
  Ssid ssid("ter-sim-ssid");

  // 5) Apply band profile:
  //    This is where standard, channel settings, rate manager, Tx power, etc. are set.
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

  // 6) Install devices with stable ordering:
  //    devices[0]=AP, devices[1]=STA (do not change without updating scripts).
  mac.SetType("ns3::StaWifiMac",
              "Ssid", SsidValue(ssid),
              "ActiveProbing", BooleanValue(false));
  NetDeviceContainer staDev = wifi.Install(phy, mac, ctx.nodes.Get(1));

  mac.SetType("ns3::ApWifiMac",
              "Ssid", SsidValue(ssid));
  NetDeviceContainer apDev = wifi.Install(phy, mac, ctx.nodes.Get(0));

  ctx.devices.Add(apDev);
  ctx.devices.Add(staDev);

  // 7) Mobility: AP at origin, STA placed at effective distance (class or explicit meters).
  MobilityHelper mobility;
  Ptr<ListPositionAllocator> pos = CreateObject<ListPositionAllocator>();
  pos->Add(Vector(0.0, 0.0, 0.0));

  const double dMeters =
    (cfg.distanceMeters > 0.0) ? cfg.distanceMeters : DistanceFromClass(cfg.distanceClass);

  pos->Add(Vector(dMeters, 0.0, 0.0));
  mobility.SetPositionAllocator(pos);
  mobility.SetMobilityModel("ns3::ConstantPositionMobilityModel");
  mobility.Install(ctx.nodes);

  // 8) IP stack + addressing.
  InternetStackHelper stack;
  stack.Install(ctx.nodes);

  Ipv4AddressHelper addr;
  addr.SetBase("10.1.1.0", "255.255.255.0");
  ctx.ifaces = addr.Assign(ctx.devices);

  // Populate routes (simple single-subnet topology, but keep for completeness).
  Ipv4GlobalRoutingHelper::PopulateRoutingTables();

  // 9) FlowMonitor for KPI logging (installed on all nodes).
  ctx.flowMon = ctx.flowHelper.InstallAll();

  // Sanity check: AP + STA must each have an interface.
  NS_ABORT_MSG_IF(ctx.ifaces.GetN() != 2, "IPv4 assignment failed: expected 2 interfaces");
}

// -----------------------------
// Application installers (unchanged)
// -----------------------------
inline void InstallTcpDlApps(const SimConfig& cfg, SimContext& ctx)
{
  // TCP downlink: AP sends bulk data to STA; STA runs PacketSink.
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
  // TCP uplink: STA sends bulk data to AP; AP runs PacketSink.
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
  // UDP offered-load: AP sends OnOff UDP traffic to STA; STA runs PacketSink.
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