// ============================================================================
// ter_calibration.cc
// RSSI calibration utility for ter-sim (ns-3.46).
//
// Purpose:
//  - Collect received signal strength (RSSI) samples at the STA using the
//    WifiPhy "MonitorSnifferRx" trace, and summarize them per time interval.
//  - Produce a dedicated RSSI CSV (separate from the main KPI CSV) to support
//    calibration/validation of path-loss and radio parameters across bands and
//    distance classes.
//
// How it works (high level):
//  - Reuses the common configuration/CLI parsing (SimConfig + ParseCommonArgs)
//    and the same topology builder (BuildWifiTopology).
//  - Generates lightweight UDP traffic (AP -> STA) to ensure the STA receives
//    frames beyond beacons, enabling stable RSSI sampling.
//  - During each logging interval, computes mean / p50 / p95 RSSI over all
//    MonitorSnifferRx samples observed since the previous tick.
//
// Inputs (CLI via ParseCommonArgs):
//  - band_ghz, distance class/meters, seed, simTime, warmup, logStepSec,
//    appStartSec, port, offeredLoadMbps, packetSizeBytes,
//    lossExponent, txPowerDbm, wifiManager, outputCsv (base path).
//
// Outputs:
//  - <outputCsv>.rssi.csv (default base name: "calibration" if outputCsv empty)
//    Columns: time_s, mean/p50/p95 RSSI (dBm), rx_frames, and key config fields.
//
// Notes:
//  - Samples before warmup are ignored.
//  - RSSI is approximated as the received signal power in dBm provided by
//    SignalNoiseDbm.signal.
//  - This tool is intended for parameter tuning (e.g., path-loss exponent),
//    not for throughput benchmarking.
// ============================================================================

#include <algorithm>
#include <cstdint>
#include <fstream>
#include <iomanip>
#include <numeric>
#include <sstream>
#include <string>
#include <vector>

#include "ns3/applications-module.h"
#include "ns3/core-module.h"
#include "ns3/internet-module.h"
#include "ns3/mobility-module.h"
#include "ns3/network-module.h"
#include "ns3/wifi-module.h"

#include "wifi_config.h"   // SimConfig + ParseCommonArgs + DistanceFromClass
#include "wifi_topology.h" // BuildWifiTopology

using namespace ns3;
using namespace ter_sim;

// -------------------------------
// Small stats helpers
// -------------------------------
// Helper functions to compute summary statistics over an interval of RSSI
// samples collected since the previous Tick().
static double
Percentile(std::vector<double> v, double p) // p in [0,100]
{
  if (v.empty())
  {
    return std::numeric_limits<double>::quiet_NaN();
  }
  std::sort(v.begin(), v.end());
  const double pos = (p / 100.0) * (static_cast<double>(v.size() - 1));
  const std::size_t i0 = static_cast<std::size_t>(std::floor(pos));
  const std::size_t i1 = static_cast<std::size_t>(std::ceil(pos));
  if (i0 == i1)
  {
    return v[i0];
  }
  const double w = pos - static_cast<double>(i0);
  return v[i0] * (1.0 - w) + v[i1] * w;
}

static double
Mean(const std::vector<double>& v)
{
  if (v.empty())
  {
    return std::numeric_limits<double>::quiet_NaN();
  }
  const double s = std::accumulate(v.begin(), v.end(), 0.0);
  return s / static_cast<double>(v.size());
}

// -------------------------------
// RSSI collector (interval-based)
// -------------------------------
// Collects per-frame RSSI samples via MonitorSnifferRx and periodically emits
// interval summaries (mean / percentiles / frame count) to stdout and to CSV.
class RssiCollector
{
public:
  explicit RssiCollector(const SimConfig& cfg)
    : m_cfg(cfg)
  {
    // Prepare CSV output (separate from KPI CSV).
    // The base path can be set via --outputCsv; we append ".rssi.csv".
    std::string out = cfg.outputCsv;
    if (out.empty())
    {
      out = "calibration";
    }
    m_outPath = out + ".rssi.csv";

    m_out.open(m_outPath, std::ios::out);
    NS_ABORT_MSG_IF(!m_out.is_open(), "Cannot open RSSI output: " << m_outPath);

    // Header includes both interval stats and the key parameters to keep the
    // calibration sweep self-describing.
    m_out << "time_s,mean_rssi_dbm,p50_rssi_dbm,p95_rssi_dbm,rx_frames,"
             "band_ghz,distance_class,distance_m,seed,loss_exp,tx_power_dbm,wifi_manager\n";
  }

  // Callback signature for WifiPhy "MonitorSnifferRx".
  // The SignalNoiseDbm argument provides signal/noise in dBm for the received frame.
  void
  OnMonitorSnifferRx(Ptr<const Packet> /*packet*/,
                     uint16_t /*channelFreqMhz*/,
                     WifiTxVector /*txVector*/,
                     MpduInfo /*mpdu*/,
                     SignalNoiseDbm signalNoise)
  {
    const double now = Simulator::Now().GetSeconds();
    if (now < m_cfg.warmup)
    {
      return;
    }

    // RSSI is approximated by received signal power (dBm).
    m_intervalRssiDbm.push_back(signalNoise.signal);
    m_intervalFrames++;
  }

  void
  Tick()
  {
    const double now = Simulator::Now().GetSeconds();
    if (now < m_cfg.warmup)
    {
      return;
    }

    // Use explicit distanceMeters if provided, otherwise map distanceClass.
    const double dMeters =
      (m_cfg.distanceMeters > 0.0) ? m_cfg.distanceMeters : DistanceFromClass(m_cfg.distanceClass);

    const double mean = Mean(m_intervalRssiDbm);
    const double p50 = Percentile(m_intervalRssiDbm, 50.0);
    const double p95 = Percentile(m_intervalRssiDbm, 95.0);

    // CLI summary (compact, for live monitoring during sweeps).
    std::cout << std::fixed << std::setprecision(2)
              << "[RSSI] t=" << now << "s"
              << " mean=" << mean
              << " p50=" << p50
              << " p95=" << p95
              << " frames=" << m_intervalFrames
              << " band=" << m_cfg.band
              << " dist=" << m_cfg.distanceClass
              << "(" << dMeters << "m)"
              << std::endl;

    // CSV row: interval statistics + configuration for traceability.
    m_out << std::fixed << std::setprecision(3)
          << now << ","
          << mean << ","
          << p50 << ","
          << p95 << ","
          << m_intervalFrames << ","
          << m_cfg.band << ","
          << m_cfg.distanceClass << ","
          << dMeters << ","
          << m_cfg.seed << ","
          << m_cfg.lossExponent << ","
          << m_cfg.txPowerDbm << ","
          << m_cfg.wifiManager << "\n";

    // Reset interval accumulators.
    m_intervalRssiDbm.clear();
    m_intervalFrames = 0;
  }

  void
  Close()
  {
    if (m_out.is_open())
    {
      m_out.flush();
      m_out.close();
    }
  }

  std::string GetOutPath() const { return m_outPath; }

private:
  const SimConfig m_cfg;
  std::vector<double> m_intervalRssiDbm;
  uint64_t m_intervalFrames{0};

  std::string m_outPath;
  std::ofstream m_out;
};

static void
ScheduleTicks(RssiCollector* c, double startAt, double stopAt, double stepSec)
{
  // Schedules Tick() calls at a fixed step to produce interval summaries.
  NS_ABORT_MSG_IF(c == nullptr, "ScheduleTicks: collector is null");
  NS_ABORT_MSG_IF(stepSec <= 0.0, "ScheduleTicks: stepSec must be > 0");
  for (double t = startAt; t <= stopAt + 1e-9; t += stepSec)
  {
    Simulator::Schedule(Seconds(t), &RssiCollector::Tick, c);
  }
}

int
main(int argc, char** argv)
{
  SimConfig cfg;
  // Reuse the common parser so the calibration runs can be controlled with the
  // same CLI flags as the main scenarios (band/distance/seed/radio params/etc.).
  // The scenario label is not used for logic here.
  cfg.scenario = "udp";
  ParseCommonArgs(argc, argv, cfg);

  // For calibration we need receptions at the STA beyond management frames.
  // Use a low offered load by default; it can be overridden from the CLI.
  if (cfg.offeredLoadMbps <= 0.0)
  {
    cfg.offeredLoadMbps = 1.0;
  }

  SimContext ctx;
  BuildWifiTopology(cfg, ctx);

  // Attach RSSI trace to the STA PHY (topology contract: node/device index 1 is STA).
  Ptr<NetDevice> staNd = ctx.devices.Get(1);
  Ptr<WifiNetDevice> staWifi = DynamicCast<WifiNetDevice>(staNd);
  NS_ABORT_MSG_IF(staWifi == nullptr, "STA device is not WifiNetDevice");

  Ptr<WifiPhy> staPhy = staWifi->GetPhy();
  NS_ABORT_MSG_IF(staPhy == nullptr, "STA phy is null");

  RssiCollector collector(cfg);
  staPhy->TraceConnectWithoutContext("MonitorSnifferRx",
                                     MakeCallback(&RssiCollector::OnMonitorSnifferRx, &collector));

  // Install light UDP apps AP->STA to generate received frames at the STA.
  // Sink on STA.
  PacketSinkHelper sinkHelper("ns3::UdpSocketFactory",
                              InetSocketAddress(Ipv4Address::GetAny(), cfg.port));
  auto sinkApp = sinkHelper.Install(ctx.nodes.Get(1));
  sinkApp.Start(Seconds(0.0));
  sinkApp.Stop(Seconds(cfg.simTime));

  // Source on AP.
  std::ostringstream rate;
  rate << cfg.offeredLoadMbps << "Mbps";

  OnOffHelper onoff("ns3::UdpSocketFactory",
                    InetSocketAddress(ctx.ifaces.GetAddress(1), cfg.port));
  onoff.SetAttribute("DataRate", DataRateValue(DataRate(rate.str())));
  onoff.SetAttribute("PacketSize", UintegerValue(cfg.packetSizeBytes));
  onoff.SetAttribute("OnTime", StringValue("ns3::ConstantRandomVariable[Constant=1]"));
  onoff.SetAttribute("OffTime", StringValue("ns3::ConstantRandomVariable[Constant=0]"));

  auto srcApp = onoff.Install(ctx.nodes.Get(0));
  srcApp.Start(Seconds(cfg.appStartSec));
  srcApp.Stop(Seconds(cfg.simTime));

  // Periodic RSSI interval summaries (after warmup).
  ScheduleTicks(&collector, cfg.warmup, cfg.simTime, cfg.logStepSec);

  Simulator::Stop(Seconds(cfg.simTime + 0.1));
  Simulator::Run();
  Simulator::Destroy();

  collector.Close();

  std::cout << "RSSI CSV written to: " << collector.GetOutPath() << std::endl;
  return 0;
}