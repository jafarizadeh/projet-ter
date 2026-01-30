#pragma once

#include "../helper/run_config.h"
#include "../helper/scenario-builder.h"
#include "../helper/metrics-collector.h"
#include "../helper/traffic-factory.h"

namespace singleap {

class T5Bufferbloat
{
public:
  // Run sustained load (TCP/UDP) while pinging RTT under load.
  // RTT samples are recorded as tag "under_load".
  static void Run(const RunConfig& cfg, ScenarioContext& ctx, MetricsCollector& metrics);
};

} // namespace singleap
