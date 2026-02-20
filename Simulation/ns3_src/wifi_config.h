#ifndef TER_SIM_WIFI_CONFIG_H
#define TER_SIM_WIFI_CONFIG_H

#include <cstdint>
#include <string>

#include "ns3/core-module.h"
#include "ns3/flow-monitor-module.h"
#include "ns3/internet-module.h"
#include "ns3/network-module.h"

namespace ter_sim
{

using namespace ns3;

// Forward declaration (defined in wifi_logging.h)
class CsvLogger;

/**
 * @brief Common (band-agnostic) simulation configuration shared by all scenarios.
 *
 * Design rule:
 *  - This file must NOT contain band-specific decisions (no WifiStandard selection,
 *    no ChannelSettings strings, no BAND_* tokens).
 *  - It only holds factor-level knobs. Band-specific interpretation lives in
 *    wifi_profile_24g.h / wifi_profile_5g.h / wifi_profile_6g.h (later).
 */
struct SimConfig
{
  // -------------------------
  // Scenario selector (factor)
  // -------------------------
  std::string scenario = "tcp_dl"; // tcp_dl | tcp_ul | udp

  // -------------------------
  // Band label (factor only)
  // -------------------------
  // Expected labels in this project: "2.4" | "5" | "6"
  std::string band = "5";

  // -------------------------
  // Distance factor
  // -------------------------
  std::string distanceClass = "mid"; // near | mid | far
  double distanceMeters = -1.0;       // if > 0, overrides distanceClass

  // -------------------------
  // Run control
  // -------------------------
  uint32_t seed = 1;
  double simTime = 60.0;
  double warmup = 10.0;

  // -------------------------
  // Traffic config
  // -------------------------
  double offeredLoadMbps = 100.0; // UDP only (must be >0 for udp)
  uint32_t packetSizeBytes = 1200;
  uint16_t port = 5001;
  double appStartSec = 2.0;

  // -------------------------
  // Output
  // -------------------------
  std::string outputCsv = "results.csv";
  double logStepSec = 1.0;

  // -------------------------
  // Common radio knobs (factors)
  // -------------------------
  // These are *factors*; each band profile decides how/if to apply.
  double txPowerDbm = 20.0;
  double lossExponent = 3.0;

  // Rate control / station manager (type name).
  // Interpretation must remain band-agnostic here; profile/topology validates existence.
  std::string wifiManager = "ns3::MinstrelHtWifiManager";

  // -------------------------
  // Channel factors (interpretation is band-specific)
  // -------------------------
  // channelNumber: e.g., 1/6/11 on 2.4, 36/40/... on 5, 5/37/... on 6 (interpretation in profile).
  // channelWidthMHz: 20/40/80/160/320 (profile may restrict per band)
  // centerFreqMHz: optional explicit center freq override (if >0)
  int channelNumber = 0;       // 0 = "profile default"
  int channelWidthMHz = 20;    // baseline default
  double centerFreqMHz = 0.0;  // 0 = "derive/ignore in profile"
};

// Shared objects produced by topology builder (band-agnostic container contract)
struct SimContext
{
  NodeContainer nodes;           // [0]=AP, [1]=STA
  NetDeviceContainer devices;    // [0]=AP dev, [1]=STA dev
  Ipv4InterfaceContainer ifaces; // [0]=AP if, [1]=STA if

  Ptr<FlowMonitor> flowMon;
  FlowMonitorHelper flowHelper;

  // Optional: scenario can store pointer here if needed (lifetime owned by scenario).
  CsvLogger* logger = nullptr;
};

// ------------------ distance helpers ------------------

inline double DistanceFromClass(const std::string& distanceClass)
{
  if (distanceClass == "near") return 3.0;
  if (distanceClass == "mid")  return 8.0;
  if (distanceClass == "far")  return 15.0;
  return 8.0;
}

inline double EffectiveDistanceMeters(const SimConfig& cfg)
{
  return (cfg.distanceMeters > 0.0) ? cfg.distanceMeters : DistanceFromClass(cfg.distanceClass);
}

// ------------------ validation helpers ------------------

inline bool IsValidScenario(const std::string& s)
{
  return (s == "tcp_dl" || s == "tcp_ul" || s == "udp");
}

inline bool IsValidBandLabel(const std::string& b)
{
  return (b == "2.4" || b == "5" || b == "6");
}

inline bool IsValidDistanceClass(const std::string& d)
{
  return (d == "near" || d == "mid" || d == "far");
}

// ------------------ CLI parsing (common only) ------------------

inline void ParseCommonArgs(int argc, char** argv, SimConfig& cfg)
{
  CommandLine cmd(__FILE__);

  // Factors
  cmd.AddValue("scenario", "tcp_dl|tcp_ul|udp", cfg.scenario);
  cmd.AddValue("band", "Band label factor: 2.4|5|6 (interpreted by wifi_profile_*)", cfg.band);

  cmd.AddValue("distance", "near|mid|far", cfg.distanceClass);
  cmd.AddValue("distanceMeters", "Override distance class with explicit meters (>0)", cfg.distanceMeters);

  // Run control
  cmd.AddValue("seed", "RNG run number", cfg.seed);
  cmd.AddValue("simTime", "Total simulation time (s)", cfg.simTime);
  cmd.AddValue("warmup", "Warm-up time excluded from KPI (s)", cfg.warmup);

  // Traffic
  cmd.AddValue("offeredLoad", "UDP offered load (Mbps)", cfg.offeredLoadMbps);
  cmd.AddValue("packetSize", "Packet size (bytes)", cfg.packetSizeBytes);
  cmd.AddValue("port", "Application port", cfg.port);
  cmd.AddValue("appStart", "Application start time (s)", cfg.appStartSec);

  // Output + logging
  cmd.AddValue("outputCsv", "Output CSV path", cfg.outputCsv);
  cmd.AddValue("logStep", "Periodic CSV logging step (s)", cfg.logStepSec);

  // Common radio factors
  cmd.AddValue("txPowerDbm", "Fixed Tx power in dBm (factor)", cfg.txPowerDbm);
  cmd.AddValue("lossExp", "LogDistance path-loss exponent (factor)", cfg.lossExponent);
  cmd.AddValue("wifiManager", "Remote station manager type name", cfg.wifiManager);

  // Channel factors (profile interprets)
  cmd.AddValue("channelNumber", "Channel number (meaning depends on band/profile)", cfg.channelNumber);
  cmd.AddValue("channelWidthMHz", "Channel width MHz (20/40/80/160/320)", cfg.channelWidthMHz);
  cmd.AddValue("centerFreqMHz", "Explicit center frequency MHz (0 = auto/profile)", cfg.centerFreqMHz);

  cmd.Parse(argc, argv);

  // ---- Factor-level validation (common) ----
  NS_ABORT_MSG_IF(!IsValidScenario(cfg.scenario), "Invalid --scenario=" << cfg.scenario);
  NS_ABORT_MSG_IF(!IsValidBandLabel(cfg.band), "Invalid --band=" << cfg.band);
  NS_ABORT_MSG_IF(!IsValidDistanceClass(cfg.distanceClass), "Invalid --distance=" << cfg.distanceClass);

    // ------------------------------------------------------------
  // Normalize scenario-specific semantics
  // offeredLoadMbps is meaningful only for UDP.
  // For TCP scenarios, force it to 0 to avoid confusing CSV outputs.
  // ------------------------------------------------------------
  if (cfg.scenario != "udp")
  {
    cfg.offeredLoadMbps = 0.0;
  }
  else
  {
    // Optional: keep a sane default if user passed 0 accidentally
    if (cfg.offeredLoadMbps <= 0.0)
    {
      cfg.offeredLoadMbps = 100.0;
    }
  }
  
  // Run control
  NS_ABORT_MSG_IF(cfg.simTime <= 0.0, "--simTime must be > 0");
  NS_ABORT_MSG_IF(cfg.warmup < 0.0, "--warmup must be >= 0");
  NS_ABORT_MSG_IF(cfg.warmup >= cfg.simTime, "--warmup must be < --simTime");
  NS_ABORT_MSG_IF(cfg.appStartSec < 0.0 || cfg.appStartSec >= cfg.simTime, "--appStart out of range");

  // IO + traffic
  NS_ABORT_MSG_IF(cfg.outputCsv.empty(), "--outputCsv must not be empty");
  NS_ABORT_MSG_IF(cfg.packetSizeBytes == 0, "--packetSize must be > 0");
  NS_ABORT_MSG_IF(cfg.port == 0, "--port must be > 0");
  NS_ABORT_MSG_IF(cfg.scenario == "udp" && cfg.offeredLoadMbps <= 0.0,
                  "--offeredLoad must be > 0 for udp");

  // Common PHY sanity (still band-agnostic)
  NS_ABORT_MSG_IF(cfg.lossExponent <= 1.0, "--lossExp should be > 1.0");
  NS_ABORT_MSG_IF(cfg.txPowerDbm < -30.0 || cfg.txPowerDbm > 40.0, "--txPowerDbm out of range");
  NS_ABORT_MSG_IF(cfg.logStepSec <= 0.0, "--logStep must be > 0");

  // Channel width sanity (profile may further restrict by band)
  NS_ABORT_MSG_IF(cfg.channelWidthMHz != 20 &&
                  cfg.channelWidthMHz != 40 &&
                  cfg.channelWidthMHz != 80 &&
                  cfg.channelWidthMHz != 160 &&
                  cfg.channelWidthMHz != 320,
                  "--channelWidthMHz must be one of 20/40/80/160/320");

  NS_ABORT_MSG_IF(cfg.distanceMeters > 0.0 && cfg.distanceMeters < 0.1, "--distanceMeters too small");
  NS_ABORT_MSG_IF(cfg.centerFreqMHz < 0.0, "--centerFreqMHz must be >= 0");

  // Reproducibility control (global seed fixed; run varies)
  RngSeedManager::SetSeed(1);
  RngSeedManager::SetRun(cfg.seed);
}

} // namespace ter_sim

#endif // TER_SIM_WIFI_CONFIG_H