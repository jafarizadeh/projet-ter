// single-ap/experiments/t1_link.h
#pragma once

#include "../helper/run_config.h"
#include "../helper/scenario-builder.h"
#include "../helper/metrics-collector.h"

namespace singleap {

class T1Link
{
public:
  // Link sanity / characterization:
  // - Generates a single saturated UDP flow over the Wi-Fi link (AP<->STA)
  // - Collects FlowMonitor stats via MetricsCollector (goodput/loss in flows.csv)
  // - Hooks Wi-Fi PHY MonitorSnifferRx at the receiver to estimate mean RX power / noise / SNR
  // - Writes time-series samples to metrics.series.csv:
  //     metric=rx_power_dbm, noise_dbm, snr_db, mean_snr_db
  //
  // Optional env overrides:
  //   T1_DIR=dl|ul                 (default dl)
  //   T1_START_S=1.0
  //   T1_DURATION_S=10.0
  //   T1_PKT_SIZE_B=1200
  //   T1_OFFERED_RATE=1G           (supports 500M, 200Mbps, etc.)
  //   T1_SERIES_SAMPLE_EVERY_N=50  (record every N received frames to reduce output size)
  static void Run(const RunConfig& cfg, ScenarioContext& ctx, MetricsCollector& metrics);
};

} // namespace singleap
