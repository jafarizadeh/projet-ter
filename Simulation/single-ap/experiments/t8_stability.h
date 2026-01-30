#pragma once

#include "../helper/run_config.h"
#include "../helper/scenario-builder.h"
#include "../helper/metrics-collector.h"
#include "../helper/traffic-factory.h"

namespace singleap {

class T8Stability
{
public:
  // Time-series stability:
  // - sustained load (TCP default) + optional ping
  // - per-chunk goodput from PacketSink + per-chunk RTT p95
  static void Run(const RunConfig& cfg, ScenarioContext& ctx, MetricsCollector& metrics);
};

} // namespace singleap
