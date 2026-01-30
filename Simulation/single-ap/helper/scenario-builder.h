#pragma once

#include "run_config.h"

// ns-3
#include "ns3/core-module.h"
#include "ns3/internet-module.h"
#include "ns3/mobility-module.h"
#include "ns3/network-module.h"
#include "ns3/node-container.h"
#include "ns3/point-to-point-module.h"
#include "ns3/propagation-module.h"
#include "ns3/yans-wifi-helper.h"

#include <string>

namespace singleap {

// Keep this struct compatible with wifi_config.cc usage
struct ScenarioContext
{
  // Nodes
  ns3::NodeContainer staNodes;
  ns3::NodeContainer apNode;       // NOTE: singular name expected by wifi_config.cc
  ns3::NodeContainer serverNode;   // NOTE: singular name expected by wifi_config.cc

  // Wi-Fi
  ns3::Ptr<ns3::YansWifiChannel> wifiChannel;
  ns3::NetDeviceContainer staWifiDevs;
  ns3::NetDeviceContainer apWifiDevs;

  // IP (Wi-Fi)
  std::string wifiSubnetCidr = "10.0.0.0"; // base (mask assumed /24 in wifi_config.cc)
  ns3::Ipv4InterfaceContainer apWifiIf;
  ns3::Ipv4InterfaceContainer staWifiIf;

  // Backhaul (AP <-> Server)
  std::string backhaulSubnetCidr = "10.0.1.0"; // base (mask /24)
  ns3::NetDeviceContainer serverBackhaulDev;    // expected by wifi_config.cc
  ns3::Ipv4InterfaceContainer apBackhaulIf;     // expected by wifi_config.cc
  ns3::Ipv4InterfaceContainer serverIf;         // expected by experiments (server-side IP)

  // Optional (not required by wifi_config.cc but useful)
  ns3::NetDeviceContainer apBackhaulDev;
  ns3::Ipv4InterfaceContainer serverBackhaulIf;

  // RSSI calibration (optional, for logging/debug)
  bool rssiTargetEnabled = false;
  double targetRssiDbm = 0.0;
  double extraAttenDb = 0.0;
};

class ScenarioBuilder
{
public:
  explicit ScenarioBuilder(const RunConfig& cfg);

  // singleap-main.cc expects this signature
  ScenarioContext Build();

private:
  const RunConfig& m_cfg;

  void SetupNodes(ScenarioContext& ctx);
  void SetupInternet(ScenarioContext& ctx);
  void SetupMobility(ScenarioContext& ctx);
  void SetupWifiChannel(ScenarioContext& ctx);
  void SetupBackhaul(ScenarioContext& ctx);

  // Env helpers (so you can drive RSSI targets via place_*.env)
  static bool EnvHas(const char* key);
  static double EnvDouble(const char* key, double fallback);

  // Build a base propagation model object for estimation
  ns3::Ptr<ns3::PropagationLossModel> CreateBaseLossModel() const;

  // Estimate Rx power between AP and STA at current placement (dBm)
  double EstimateRxDbm(ScenarioContext& ctx, double txPowerDbm) const;

  // Apply extra attenuation to meet TARGET_RSSI_DBM (if set)
  void MaybeApplyRssiTarget(ScenarioContext& ctx,
                            ns3::YansWifiChannelHelper& chan,
                            double txPowerDbm) const;
};

} // namespace singleap
