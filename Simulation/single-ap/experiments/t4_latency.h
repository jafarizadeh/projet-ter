// single-ap/experiments/t4_latency.h
#pragma once

#include "../helper/run_config.h"
#include "../helper/scenario-builder.h"
#include "../helper/metrics-collector.h"

namespace singleap {

class T4Latency
{
public:
  // Baseline latency (RTT) measurement using ICMP ping.
  // Default behavior: STA pings Server over Wi-Fi + wired backhaul.
  // RTT samples are recorded into metrics as tag "baseline".
  static void Run(const RunConfig& cfg, ScenarioContext& ctx, MetricsCollector& metrics);
};

} // namespace singleap
