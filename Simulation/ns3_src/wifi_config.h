#ifndef TER_SIM_WIFI_CONFIG_H
#define TER_SIM_WIFI_CONFIG_H

#include <string>

#include "ns3/core-module.h"
#include "ns3/flow-monitor-module.h"
#include "ns3/internet-module.h"
#include "ns3/mobility-module.h"
#include "ns3/network-module.h"
#include "ns3/wifi-module.h"

namespace ter_sim
{

using namespace ns3;

// Forward declare to avoid include cycles
class CsvLogger;

struct SimConfig
{
  std::string scenario = "tcp_dl";   // tcp_dl | tcp_ul | udp
  std::string band = "5";           // 2.4 | 5 | 6

  std::string distanceClass = "mid"; // near | mid | far
  double distanceMeters = -1.0;

  uint32_t seed = 1;
  double simTime = 60.0;
  double warmup = 10.0;

  double offeredLoadMbps = 100.0; // UDP only
  uint32_t packetSizeBytes = 1200;
  uint16_t port = 5001;

  std::string outputCsv = "results.csv";

  double lossExponent = 3.0;
  double txPowerDbm = 20.0;
  std::string wifiManager = "ns3::AarfWifiManager";
  double logStepSec = 1.0;

  double rxSensitivityDbm = -96.0; // kept for later stages (do not apply in baseline)
  double appStartSec = 2.0;
};

struct SimContext
{
  NodeContainer nodes; // [0]=AP, [1]=STA
  NetDeviceContainer devices;
  Ipv4InterfaceContainer ifaces;

  Ptr<FlowMonitor> flowMon;
  FlowMonitorHelper flowHelper;

  // Stage 2: optional pointer for RSSI trace binding
  CsvLogger* logger = nullptr;
};

inline double
DistanceFromClass(const std::string& distanceClass)
{
  if (distanceClass == "near") return 3.0;
  if (distanceClass == "mid")  return 8.0;
  if (distanceClass == "far")  return 15.0;
  return 8.0;
}

inline bool IsValidScenario(const std::string& s) { return (s == "tcp_dl" || s == "tcp_ul" || s == "udp"); }
inline bool IsValidBand(const std::string& b) { return (b == "2.4" || b == "5" || b == "6"); }
inline bool IsValidDistanceClass(const std::string& d) { return (d == "near" || d == "mid" || d == "far"); }

inline void
ParseCommonArgs(int argc, char** argv, SimConfig& cfg)
{
  CommandLine cmd(__FILE__);

  cmd.AddValue("scenario", "tcp_dl|tcp_ul|udp", cfg.scenario);
  cmd.AddValue("band", "2.4|5|6", cfg.band);
  cmd.AddValue("distance", "near|mid|far", cfg.distanceClass);
  cmd.AddValue("distanceMeters", "Override distance class with explicit meters", cfg.distanceMeters);

  cmd.AddValue("seed", "RNG run number", cfg.seed);
  cmd.AddValue("simTime", "Total simulation time (s)", cfg.simTime);
  cmd.AddValue("warmup", "Warm-up time excluded from KPI (s)", cfg.warmup);

  cmd.AddValue("offeredLoad", "UDP offered load (Mbps)", cfg.offeredLoadMbps);
  cmd.AddValue("packetSize", "Packet size (bytes)", cfg.packetSizeBytes);
  cmd.AddValue("port", "Application port", cfg.port);
  cmd.AddValue("outputCsv", "Output CSV path", cfg.outputCsv);

  cmd.AddValue("lossExp", "LogDistance path-loss exponent", cfg.lossExponent);
  cmd.AddValue("txPowerDbm", "Fixed Tx power in dBm", cfg.txPowerDbm);
  cmd.AddValue("wifiManager", "Remote station manager type", cfg.wifiManager);
  cmd.AddValue("logStep", "Periodic CSV logging step (s)", cfg.logStepSec);

  cmd.AddValue("rxSensitivityDbm", "PHY Rx sensitivity (dBm)", cfg.rxSensitivityDbm);
  cmd.AddValue("appStart", "Application start time (s)", cfg.appStartSec);

  cmd.Parse(argc, argv);

  NS_ABORT_MSG_IF(!IsValidScenario(cfg.scenario), "Invalid --scenario=" << cfg.scenario);
  NS_ABORT_MSG_IF(!IsValidBand(cfg.band), "Invalid --band=" << cfg.band);
  NS_ABORT_MSG_IF(!IsValidDistanceClass(cfg.distanceClass), "Invalid --distance=" << cfg.distanceClass);

  NS_ABORT_MSG_IF(cfg.simTime <= 0.0, "--simTime must be > 0");
  NS_ABORT_MSG_IF(cfg.warmup < 0.0, "--warmup must be >= 0");
  NS_ABORT_MSG_IF(cfg.warmup >= cfg.simTime, "--warmup must be < --simTime");

  NS_ABORT_MSG_IF(cfg.packetSizeBytes == 0, "--packetSize must be > 0");
  NS_ABORT_MSG_IF(cfg.port == 0, "--port must be > 0");

  NS_ABORT_MSG_IF(cfg.scenario == "udp" && cfg.offeredLoadMbps <= 0.0, "--offeredLoad must be > 0 for udp");
  NS_ABORT_MSG_IF(cfg.distanceMeters > 0.0 && cfg.distanceMeters < 0.1, "--distanceMeters too small");
  NS_ABORT_MSG_IF(cfg.lossExponent <= 1.0, "--lossExp should be > 1.0");
  NS_ABORT_MSG_IF(cfg.txPowerDbm < -30.0 || cfg.txPowerDbm > 40.0, "--txPowerDbm out of range");
  NS_ABORT_MSG_IF(cfg.logStepSec <= 0.0, "--logStep must be > 0");
  NS_ABORT_MSG_IF(cfg.appStartSec < 0.0 || cfg.appStartSec >= cfg.simTime, "--appStart out of range");
  NS_ABORT_MSG_IF(cfg.rxSensitivityDbm > 0.0 || cfg.rxSensitivityDbm < -200.0, "--rxSensitivityDbm out of range");

  RngSeedManager::SetSeed(1);
  RngSeedManager::SetRun(cfg.seed);
}

} // namespace ter_sim

#endif // TER_SIM_WIFI_CONFIG_H
