#pragma once

#include "run_config.h"
#include "scenario-builder.h"
#include <string>

// ns-3
#include "ns3/wifi-module.h"

namespace singleap {

class WifiConfig
{
public:
  explicit WifiConfig(const RunConfig& cfg);

  // Installs Wi-Fi devices on STA + AP, assigns Wi-Fi IPs, sets routing,
  // and applies AQM/QueueDisc based on cfg.aqm + cfg.queueLimitPkts.
  void Apply(ScenarioContext& ctx);

private:
  const RunConfig& m_cfg;

  void InstallWifiDevices(ScenarioContext& ctx);
  void AssignWifiIps(ScenarioContext& ctx);
  void SetupStaticRouting(ScenarioContext& ctx);

  // Standard + rate manager
  void ConfigureWifiStandard(ns3::WifiHelper& wifi) const;
  void ConfigureRateManager(ns3::WifiHelper& wifi) const;

  // PHY knobs
  void ApplyPhyAttributes(ns3::YansWifiPhyHelper& phy) const;

  // GI (best-effort)
  void ApplyGuardIntervalDefaults() const;

  // Queue/AQM
  void ApplyQueueDisc(ScenarioContext& ctx) const;

  static std::string MakeSsid(const RunConfig& cfg);

  // Utilities for compatibility across ns-3 versions
  static bool TypeExists(const std::string& typeName);
  static bool TypeHasAttribute(const std::string& typeName, const std::string& attrName);
  static std::string QueueSizeStringPkts(uint32_t pkts);
};

} // namespace singleap
