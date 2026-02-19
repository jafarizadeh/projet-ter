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

namespace ter_sim
{
using namespace ns3;

inline WifiStandard ChooseWifiStandard(const SimConfig& cfg)
{
  return (cfg.band == "2.4") ? WIFI_STANDARD_80211g : WIFI_STANDARD_80211a;
}

inline std::string ChooseRemoteStationManager(const SimConfig& cfg, WifiStandard standard)
{
  std::string mgr = cfg.wifiManager.empty() ? "ns3::AarfWifiManager" : cfg.wifiManager;

  const bool isHtOrHe =
    (standard == WIFI_STANDARD_80211n) ||
    (standard == WIFI_STANDARD_80211ac) ||
    (standard == WIFI_STANDARD_80211ax);

  if (isHtOrHe)
  {
    if (mgr == "ns3::AarfWifiManager" || mgr == "ns3::MinstrelWifiManager")
    {
      NS_LOG_UNCOND("[ter-sim] WARN: HT/HE standard selected but legacy manager '" << mgr
                     << "' was requested. Switching to ns3::MinstrelHtWifiManager.");
      mgr = "ns3::MinstrelHtWifiManager";
    }
  }
  return mgr;
}

inline void BuildWifiTopology(const SimConfig& cfg, SimContext& ctx)
{
  ctx.nodes.Create(2);

  WifiHelper wifi;
  const WifiStandard standard = ChooseWifiStandard(cfg);
  wifi.SetStandard(standard);

  const std::string mgr = ChooseRemoteStationManager(cfg, standard);
  wifi.SetRemoteStationManager(mgr);

  YansWifiChannelHelper channel;
  channel.SetPropagationDelay("ns3::ConstantSpeedPropagationDelayModel");
  channel.AddPropagationLoss("ns3::LogDistancePropagationLossModel",
                             "Exponent", DoubleValue(cfg.lossExponent));

  YansWifiPhyHelper phy;
  phy.SetChannel(channel.Create());
  phy.Set("TxPowerStart", DoubleValue(cfg.txPowerDbm));
  phy.Set("TxPowerEnd", DoubleValue(cfg.txPowerDbm));

  WifiMacHelper mac;
  Ssid ssid("ter-sim-ssid");

  mac.SetType("ns3::StaWifiMac", "Ssid", SsidValue(ssid), "ActiveProbing", BooleanValue(false));
  NetDeviceContainer staDev = wifi.Install(phy, mac, ctx.nodes.Get(1));

  mac.SetType("ns3::ApWifiMac", "Ssid", SsidValue(ssid));
  NetDeviceContainer apDev = wifi.Install(phy, mac, ctx.nodes.Get(0));

  ctx.devices.Add(apDev);   // idx0 = AP
  ctx.devices.Add(staDev);  // idx1 = STA

  MobilityHelper mobility;
  Ptr<ListPositionAllocator> pos = CreateObject<ListPositionAllocator>();
  pos->Add(Vector(0.0, 0.0, 0.0));
  const double dMeters = (cfg.distanceMeters > 0.0) ? cfg.distanceMeters : DistanceFromClass(cfg.distanceClass);
  pos->Add(Vector(dMeters, 0.0, 0.0));
  mobility.SetPositionAllocator(pos);
  mobility.SetMobilityModel("ns3::ConstantPositionMobilityModel");
  mobility.Install(ctx.nodes);

  InternetStackHelper stack;
  stack.Install(ctx.nodes);

  Ipv4AddressHelper addr;
  addr.SetBase("10.1.1.0", "255.255.255.0");
  ctx.ifaces = addr.Assign(ctx.devices);

  Ipv4GlobalRoutingHelper::PopulateRoutingTables();

  ctx.flowMon = ctx.flowHelper.InstallAll();
  NS_ABORT_MSG_IF(ctx.ifaces.GetN() != 2, "IPv4 assignment failed: expected 2 interfaces");
}

// installers...
inline void InstallTcpDlApps(const SimConfig& cfg, SimContext& ctx)
{
  PacketSinkHelper sinkHelper("ns3::TcpSocketFactory", InetSocketAddress(Ipv4Address::GetAny(), cfg.port));
  auto sinkApp = sinkHelper.Install(ctx.nodes.Get(1));
  sinkApp.Start(Seconds(0.0));
  sinkApp.Stop(Seconds(cfg.simTime));

  BulkSendHelper bulk("ns3::TcpSocketFactory", InetSocketAddress(ctx.ifaces.GetAddress(1), cfg.port));
  bulk.SetAttribute("MaxBytes", UintegerValue(0));

  auto srcApp = bulk.Install(ctx.nodes.Get(0));
  srcApp.Start(Seconds(cfg.appStartSec));
  srcApp.Stop(Seconds(cfg.simTime));
}

inline void InstallTcpUlApps(const SimConfig& cfg, SimContext& ctx)
{
  PacketSinkHelper sinkHelper("ns3::TcpSocketFactory", InetSocketAddress(Ipv4Address::GetAny(), cfg.port));
  auto sinkApp = sinkHelper.Install(ctx.nodes.Get(0));
  sinkApp.Start(Seconds(0.0));
  sinkApp.Stop(Seconds(cfg.simTime));

  BulkSendHelper bulk("ns3::TcpSocketFactory", InetSocketAddress(ctx.ifaces.GetAddress(0), cfg.port));
  bulk.SetAttribute("MaxBytes", UintegerValue(0));

  auto srcApp = bulk.Install(ctx.nodes.Get(1));
  srcApp.Start(Seconds(cfg.appStartSec));
  srcApp.Stop(Seconds(cfg.simTime));
}

inline void InstallUdpApps(const SimConfig& cfg, SimContext& ctx)
{
  PacketSinkHelper sinkHelper("ns3::UdpSocketFactory", InetSocketAddress(Ipv4Address::GetAny(), cfg.port));
  auto sinkApp = sinkHelper.Install(ctx.nodes.Get(1));
  sinkApp.Start(Seconds(0.0));
  sinkApp.Stop(Seconds(cfg.simTime));

  std::ostringstream rate;
  rate << cfg.offeredLoadMbps << "Mbps";

  OnOffHelper onoff("ns3::UdpSocketFactory", InetSocketAddress(ctx.ifaces.GetAddress(1), cfg.port));
  onoff.SetAttribute("DataRate", DataRateValue(DataRate(rate.str())));
  onoff.SetAttribute("PacketSize", UintegerValue(cfg.packetSizeBytes));
  onoff.SetAttribute("OnTime", StringValue("ns3::ConstantRandomVariable[Constant=1]"));
  onoff.SetAttribute("OffTime", StringValue("ns3::ConstantRandomVariable[Constant=0]"));

  auto srcApp = onoff.Install(ctx.nodes.Get(0));
  srcApp.Start(Seconds(cfg.appStartSec));
  srcApp.Stop(Seconds(cfg.simTime));
}

} // namespace ter_sim
#endif
