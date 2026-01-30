#pragma once

#include "../helper/run_config.h"
#include "../helper/scenario-builder.h"
#include "../helper/metrics-collector.h"
#include "../helper/traffic-factory.h"

namespace singleap {

class T2Tcp
{
public:
  // TCP throughput (DL or UL) with N parallel flows.
  static void Run(const RunConfig& cfg, ScenarioContext& ctx, MetricsCollector& metrics);
};

} // namespace singleap
