#ifndef TER_SIM_WIFI_LOGGING_H
#define TER_SIM_WIFI_LOGGING_H

// ============================================================================
// wifi_logging.h
// Periodic KPI CSV logger shared by all scenarios.
//
// What this file does:
//  - Writes one CSV row per logging tick after warm-up.
//  - Aggregates FlowMonitor stats across all flows (tx/rx/loss/delay/jitter).
//  - Computes interval throughput (from rxBytes delta) and running average throughput.
//  - Collects passive RSSI samples for STA/AP via MonitorSnifferRx callbacks.
//  - Optionally reports probe RTT percentiles if the scenario pushes samples
//    through AddProbeRttSampleMs().
//
// Interpretation notes (to avoid confusion when sharing results):
//  - Column "rtt_ms" is the mean one-way delay from FlowMonitor delaySum/rxPackets
//    (legacy column name; it is NOT the TCP RTT).
//  - loss_counter_pct is intended for UDP-style accounting; for TCP it is NaN.
//  - RSSI is taken as SignalNoiseDbm.signal (dBm) from passive sniffer trace.
//
// ns-3.46 compatibility note:
//  - WifiPhy "MonitorSnifferRx" callback signature includes an extra uint16_t
//    parameter at the end; the bound callbacks below match that signature.
// ============================================================================

#include <algorithm>
#include <cstdint>
#include <fstream>
#include <iomanip>
#include <limits>
#include <sstream>
#include <string>
#include <vector>

#include "ns3/core-module.h"
#include "ns3/flow-monitor-module.h"
#include "ns3/wifi-module.h" // WifiTxVector, MpduInfo, SignalNoiseDbm

#include "wifi_config.h"

namespace ter_sim
{
using namespace ns3;

/**
 * CSV logger for periodic KPI snapshots + passive RSSI + (optional) probe RTT percentiles.
 *
 * Notes:
 * - "rtt_ms" is FlowMonitor mean one-way delay (legacy column name; NOT TCP RTT).
 * - loss_counter_pct is meaningful mainly for UDP; for TCP we output NaN.
 * - RSSI uses MonitorSnifferRx passive trace: SignalNoiseDbm.signal (dBm).
 * - Probe RTT (p50/p95/p99) computed from per-interval probe samples pushed by scenario code.
 *
 * IMPORTANT (ns-3.46):
 * MonitorSnifferRx callback signature includes an extra uint16_t at the end:
 *   Ptr<const Packet>, uint16_t, WifiTxVector, MpduInfo, SignalNoiseDbm, uint16_t
 */
class CsvLogger
{
public:
  inline CsvLogger(const SimConfig& cfg, Ptr<FlowMonitor> flowMon, FlowMonitorHelper* flowHelper)
    : m_cfg(cfg),
      m_flowMon(flowMon),
      m_flowHelper(flowHelper)
  {
    (void)m_flowHelper;

    NS_ABORT_MSG_IF(m_flowMon == nullptr, "CsvLogger: flowMon is null");
    NS_ABORT_MSG_IF(m_cfg.outputCsv.empty(), "CsvLogger: outputCsv is empty");

    m_out.open(m_cfg.outputCsv, std::ios::out);
    NS_ABORT_MSG_IF(!m_out.is_open(), "Cannot open outputCsv: " << m_cfg.outputCsv);

    // CSV schema is intentionally stable and band-agnostic.
    // Add new columns only when necessary, and prefer appending to keep backward compatibility.
    m_out << "time_s,"
             "throughput_mbps,"
             "rtt_ms,"
             "jitter_ms,"
             "loss_pct,"
             "loss_counter_pct,"
             "tx_packets,"
             "rx_packets,"
             "scenario,"
             "band_ghz,"
             "distance,"
             "distance_m,"
             "seed,"
             "offered_load_mbps,"
             "run_id,"
             "flow_count,"
             "rx_bytes_total,"
             "rx_bytes_delta,"
             "throughput_mbps_avg,"
             "rssi_dbm_sta_last,"
             "rssi_dbm_sta_avg,"
             "rssi_dbm_sta_min,"
             "rssi_dbm_sta_max,"
             "rssi_dbm_ap_last,"
             "rssi_dbm_ap_avg,"
             "rssi_dbm_ap_min,"
             "rssi_dbm_ap_max,"
             "probe_rtt_samples,"
             "probe_rtt_p50_ms,"
             "probe_rtt_p95_ms,"
             "probe_rtt_p99_ms\n";

    m_out.flush();
  }

  inline ~CsvLogger()
  {
    Close();
  }

  // ----------------------------
  // Probe RTT API (optional)
  // ----------------------------
  // Called by scenario-level probe code to provide RTT samples that will be
  // summarized (p50/p95/p99) at the next Tick() and then cleared.
  inline void AddProbeRttSampleMs(double rttMs)
  {
    // Ignore invalid samples and anything collected during warm-up.
    if (!std::isfinite(rttMs) || rttMs < 0.0)
    {
      return;
    }
    if (Simulator::Now().GetSeconds() < m_cfg.warmup)
    {
      return;
    }
    m_probeRttMs.push_back(rttMs);
  }

  // ----------------------------
  // RSSI bound callbacks
  // ----------------------------
  // These static wrappers match the ns-3.46 MonitorSnifferRx signature and
  // forward only the received signal power (dBm) to the instance aggregator.
  static void SnifferRxStaBound(CsvLogger* lg,
                               Ptr<const Packet> /*packet*/,
                               uint16_t /*channelFreqMhz*/,
                               WifiTxVector /*txVector*/,
                               MpduInfo /*mpdu*/,
                               SignalNoiseDbm sn,
                               uint16_t /*unused*/)
  {
    if (!lg) return;
    if (Simulator::Now().GetSeconds() < lg->m_cfg.warmup) return;
    lg->AddRssiSample(true, sn.signal);
  }

  static void SnifferRxApBound(CsvLogger* lg,
                              Ptr<const Packet> /*packet*/,
                              uint16_t /*channelFreqMhz*/,
                              WifiTxVector /*txVector*/,
                              MpduInfo /*mpdu*/,
                              SignalNoiseDbm sn,
                              uint16_t /*unused*/)
  {
    if (!lg) return;
    if (Simulator::Now().GetSeconds() < lg->m_cfg.warmup) return;
    lg->AddRssiSample(false, sn.signal);
  }

  // ----------------------------
  // Periodic KPI snapshot
  // ----------------------------
  // Called on a fixed schedule (see SchedulePeriodicLogging) to append one CSV row.
  inline void Tick()
  {
    const double now = Simulator::Now().GetSeconds();
    if (now < m_cfg.warmup)
    {
      return;
    }

    const double nan = std::numeric_limits<double>::quiet_NaN();

    // ---- Probe RTT percentiles (interval-based) ----
    // Samples are collected continuously by the scenario; we summarize and clear them at each Tick.
    const uint64_t probeSamples = static_cast<uint64_t>(m_probeRttMs.size());
    double probeP50 = nan, probeP95 = nan, probeP99 = nan;

    if (!m_probeRttMs.empty())
    {
      std::vector<double> v = m_probeRttMs;
      std::sort(v.begin(), v.end());
      probeP50 = PercentileSorted(v, 50.0);
      probeP95 = PercentileSorted(v, 95.0);
      probeP99 = PercentileSorted(v, 99.0);
      m_probeRttMs.clear();
    }

    // ---- FlowMonitor aggregation ----
    // We aggregate across all flows to keep scenario code simple and to match
    // the "single-link" topology contract used in this project.
    m_flowMon->CheckForLostPackets();
    const auto stats = m_flowMon->GetFlowStats();
    const uint32_t flowCount = static_cast<uint32_t>(stats.size());

    uint64_t txPackets = 0, rxPackets = 0, rxBytes = 0, lostPackets = 0;
    double delaySumSec = 0.0;
    double jitterSumSec = 0.0;

    for (const auto& kv : stats)
    {
      const auto& st = kv.second;
      txPackets += st.txPackets;
      rxPackets += st.rxPackets;
      rxBytes += st.rxBytes;
      lostPackets += st.lostPackets;
      delaySumSec += st.delaySum.GetSeconds();
      jitterSumSec += st.jitterSum.GetSeconds();
    }

    // Interval throughput from rxBytes delta (computed only after we have a previous point).
    uint64_t rxBytesDelta = 0;
    double throughputMbpsInst = 0.0;
    if (m_hasPrev)
    {
      const double dt = now - m_prevTime;
      if (dt > 0.0)
      {
        rxBytesDelta = (rxBytes >= m_prevRxBytes) ? (rxBytes - m_prevRxBytes) : 0u;
        throughputMbpsInst = (static_cast<double>(rxBytesDelta) * 8.0) / (dt * 1e6);
      }
    }

    // rtt_ms: mean one-way delay (legacy name kept for backward compatibility).
    double rttMs = nan;
    if (rxPackets > 0)
    {
      rttMs = (delaySumSec / static_cast<double>(rxPackets)) * 1000.0;
    }

    // jitter_ms: mean jitter from FlowMonitor (defined over rxPackets-1).
    double jitterMs = nan;
    if (rxPackets > 1)
    {
      jitterMs = (jitterSumSec / static_cast<double>(rxPackets - 1)) * 1000.0;
    }

    // loss_pct: FlowMonitor lostPackets / txPackets.
    double lossPct = 0.0;
    if (txPackets > 0)
    {
      lossPct = 100.0 * static_cast<double>(lostPackets) / static_cast<double>(txPackets);
    }

    // loss_counter_pct: simple (tx-rx)/tx, meaningful mainly for UDP; for TCP we output NaN.
    double lossCounterOut = nan;
    if (txPackets > 0 && m_cfg.scenario == "udp")
    {
      lossCounterOut = 100.0 * static_cast<double>(txPackets - rxPackets) / static_cast<double>(txPackets);
    }

    // Avg throughput from the first post-warmup Tick (running mean over time).
    double throughputMbpsAvg = 0.0;
    if (!m_hasStart)
    {
      m_startTime = now;
      m_startRxBytes = rxBytes;
      m_hasStart = true;
    }
    const double dur = now - m_startTime;
    if (dur > 0.0)
    {
      const uint64_t rxBytesFromStart = (rxBytes >= m_startRxBytes) ? (rxBytes - m_startRxBytes) : 0u;
      throughputMbpsAvg = (static_cast<double>(rxBytesFromStart) * 8.0) / (dur * 1e6);
    }

    // Physical distance (explicit override wins).
    const double dMeters =
      (m_cfg.distanceMeters > 0.0) ? m_cfg.distanceMeters : DistanceFromClass(m_cfg.distanceClass);

    // run_id must remain consistent with batch script naming (used for downstream joins).
    std::ostringstream runId;
    runId << m_cfg.scenario
          << "_band" << m_cfg.band
          << "_dist" << m_cfg.distanceClass
          << "_seed" << m_cfg.seed;
    if (m_cfg.scenario == "udp")
    {
      runId << "_load" << m_cfg.offeredLoadMbps;
    }

    // RSSI aggregates (last/avg/min/max over all samples collected since start).
    const double staLast = m_rssiSta.has ? m_rssiSta.last : nan;
    const double staAvg =
      (m_rssiSta.has && m_rssiSta.count > 0) ? (m_rssiSta.sum / static_cast<double>(m_rssiSta.count)) : nan;
    const double staMin = m_rssiSta.has ? m_rssiSta.minv : nan;
    const double staMax = m_rssiSta.has ? m_rssiSta.maxv : nan;

    const double apLast = m_rssiAp.has ? m_rssiAp.last : nan;
    const double apAvg =
      (m_rssiAp.has && m_rssiAp.count > 0) ? (m_rssiAp.sum / static_cast<double>(m_rssiAp.count)) : nan;
    const double apMin = m_rssiAp.has ? m_rssiAp.minv : nan;
    const double apMax = m_rssiAp.has ? m_rssiAp.maxv : nan;

    // Append CSV row.
    m_out << std::fixed << std::setprecision(3)
          << now << ","
          << throughputMbpsInst << ","
          << rttMs << ","
          << jitterMs << ","
          << lossPct << ","
          << lossCounterOut << ","
          << txPackets << ","
          << rxPackets << ","
          << m_cfg.scenario << ","
          << m_cfg.band << ","
          << m_cfg.distanceClass << ","
          << dMeters << ","
          << m_cfg.seed << ","
          << m_cfg.offeredLoadMbps << ","
          << runId.str() << ","
          << flowCount << ","
          << rxBytes << ","
          << rxBytesDelta << ","
          << throughputMbpsAvg << ","
          << staLast << "," << staAvg << "," << staMin << "," << staMax << ","
          << apLast << "," << apAvg << "," << apMin << "," << apMax << ","
          << probeSamples << ","
          << probeP50 << ","
          << probeP95 << ","
          << probeP99
          << "\n";

    // Update state for next interval throughput computation.
    m_prevTime = now;
    m_prevRxBytes = rxBytes;
    m_hasPrev = true;
  }

  inline void Close()
  {
    if (m_out.is_open())
    {
      m_out.flush();
      m_out.close();
    }
  }

private:
  // Simple running aggregates for RSSI.
  struct RssiAgg
  {
    bool has = false;
    uint64_t count = 0;
    double last = 0.0;
    double sum = 0.0;
    double minv = 0.0;
    double maxv = 0.0;
  };

  // Adds a single RSSI sample (dBm) to the STA or AP aggregator.
  inline void AddRssiSample(bool isSta, double rssiDbm)
  {
    RssiAgg& a = isSta ? m_rssiSta : m_rssiAp;

    if (!a.has)
    {
      a.has = true;
      a.count = 1;
      a.last = rssiDbm;
      a.sum = rssiDbm;
      a.minv = rssiDbm;
      a.maxv = rssiDbm;
      return;
    }

    a.count++;
    a.last = rssiDbm;
    a.sum += rssiDbm;
    if (rssiDbm < a.minv) a.minv = rssiDbm;
    if (rssiDbm > a.maxv) a.maxv = rssiDbm;
  }

  // Percentile computation for an already-sorted vector (linear interpolation).
  static inline double PercentileSorted(const std::vector<double>& vSorted, double p)
  {
    if (vSorted.empty())
    {
      return std::numeric_limits<double>::quiet_NaN();
    }
    if (p <= 0.0) return vSorted.front();
    if (p >= 100.0) return vSorted.back();

    const double pos = (p / 100.0) * static_cast<double>(vSorted.size() - 1);
    const std::size_t i0 = static_cast<std::size_t>(std::floor(pos));
    const std::size_t i1 = static_cast<std::size_t>(std::ceil(pos));
    if (i0 == i1) return vSorted[i0];

    const double w = pos - static_cast<double>(i0);
    return vSorted[i0] * (1.0 - w) + vSorted[i1] * w;
  }

private:
  const SimConfig m_cfg;
  Ptr<FlowMonitor> m_flowMon;
  FlowMonitorHelper* m_flowHelper;
  std::ofstream m_out;

  // Interval throughput state (rxBytes delta / dt).
  double m_prevTime = 0.0;
  uint64_t m_prevRxBytes = 0;
  bool m_hasPrev = false;

  // Running average throughput state (from first post-warmup tick).
  double m_startTime = 0.0;
  uint64_t m_startRxBytes = 0;
  bool m_hasStart = false;

  // RSSI aggregators.
  RssiAgg m_rssiSta;
  RssiAgg m_rssiAp;

  // Probe RTT samples collected since last Tick().
  std::vector<double> m_probeRttMs;
};

// Periodic logging scheduler (shared)
inline void
SchedulePeriodicLogging(CsvLogger* logger, double startAt, double stopAt, double stepSec = 1.0)
{
  NS_ABORT_MSG_IF(logger == nullptr, "SchedulePeriodicLogging: logger is null");
  NS_ABORT_MSG_IF(stepSec <= 0.0, "SchedulePeriodicLogging: stepSec must be > 0");
  NS_ABORT_MSG_IF(stopAt < startAt, "SchedulePeriodicLogging: stopAt must be >= startAt");

  // Schedules Tick() at fixed times; inclusive of stopAt (with epsilon).
  for (double t = startAt; t <= stopAt + 1e-9; t += stepSec)
  {
    Simulator::Schedule(Seconds(t), &CsvLogger::Tick, logger);
  }
}

} // namespace ter_sim

#endif // TER_SIM_WIFI_LOGGING_H