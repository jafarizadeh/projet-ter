#pragma once

#include "../helper/run_config.h"
#include "../helper/scenario-builder.h"
#include "../helper/metrics-collector.h"
#include "../helper/traffic-factory.h"

namespace singleap {

class T3Udp
{
public:
  // UDP sweep with per-rate flow separation (port per rate).
  static void Run(const RunConfig& cfg, ScenarioContext& ctx, MetricsCollector& metrics);
};

} // namespace singleap
