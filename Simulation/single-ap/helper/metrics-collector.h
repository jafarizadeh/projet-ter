#pragma once

#include <cstdint>
#include <map>
#include <string>
#include <vector>

#include "run_config.h"
#include "scenario-builder.h"

// ns-3
#include "ns3/flow-monitor.h"
#include "ns3/flow-monitor-helper.h"
#include "ns3/ptr.h"
#include "ns3/core-module.h"
#include "ns3/ipv4-flow-classifier.h"


namespace singleap {

// A single RTT sample point
struct RttSample
{
  double timeS = 0.0;     // simulation time seconds
  double rttMs = 0.0;     // RTT in milliseconds
  std::string tag;        // e.g., "baseline", "under_load", "t4", "t5"
};

// Optional time-series point (for stability plots later)
struct SeriesPoint
{
  double timeS = 0.0;
  double value = 0.0;
  std::string metric;     // e.g., "goodput_mbps", "rtt_p95_ms"
  std::string tag;        // e.g., "t8"
};

class MetricsCollector
{
public:
  explicit MetricsCollector(const RunConfig& cfg);

  // Attach monitoring to the scenario.
  // Typically called after wifi_config.Apply(ctx) so interfaces exist.
  void Attach(const ScenarioContext& ctx);

  // Experiment-side hooks:
  void AddRttSample(double rttMs, const std::string& tag = "rtt");
  void AddRttSampleAt(double timeS, double rttMs, const std::string& tag = "rtt");
  void AddSeriesPoint(double timeS, double value, const std::string& metric, const std::string& tag = "");

  // Finalize: collect FlowMonitor stats, write CSV outputs.
  void Finalize();

private:
  const RunConfig& m_cfg;

  // Flow monitor
  ns3::FlowMonitorHelper m_flowHelper;
  ns3::Ptr<ns3::FlowMonitor> m_flowMon;
  ns3::Ptr<ns3::Ipv4FlowClassifier> m_flowClassifier;

  // Stored samples
  std::vector<RttSample> m_rttSamples;
  std::vector<SeriesPoint> m_series;

  // Internals
  void WriteFlowsCsv();
  void WriteKpisCsv();
  void WriteRttSamplesCsv();
  void WriteRttSummaryCsv();
  void WriteSeriesCsv();

  static double Percentile(std::vector<double> v, double p); // p in [0,100]
  static double NowS();

  // Simple CSV utilities
  static std::string PathJoin(const std::string& a, const std::string& b);
  static std::string EscapeCsv(const std::string& s);
};

} // namespace singleap
