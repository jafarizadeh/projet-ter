// single-ap/examples/singleap-main.cc
#include <algorithm>
#include <cctype>
#include <cstdlib>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

#include "ns3/core-module.h"
#include "ns3/network-module.h"
#include "ns3/internet-module.h"
#include "ns3/system-path.h"
#include "ns3/rng-seed-manager.h"

#include "../helper/run_config.h"
#include "../helper/scenario-builder.h"
#include "../helper/wifi_config.h"
#include "../helper/metrics-collector.h"

// Experiments
#include "../experiments/t1_link.h"
#include "../experiments/t2_tcp.h"
#include "../experiments/t3_udp.h"
#include "../experiments/t4_latency.h"
#include "../experiments/t5_bufferbloat.h"
#include "../experiments/t8_stability.h"

using namespace ns3;

namespace singleap
{

  static std::string GetEnvOr(const char *key, const std::string &fallback)
  {
    const char *v = std::getenv(key);
    if (!v)
      return fallback;
    return std::string(v);
  }

  static std::string Trim(std::string s)
  {
    auto isSpace = [](unsigned char c)
    { return std::isspace(c) != 0; };
    while (!s.empty() && isSpace((unsigned char)s.front()))
      s.erase(s.begin());
    while (!s.empty() && isSpace((unsigned char)s.back()))
      s.pop_back();
    return s;
  }

  static std::string ToLower(std::string s)
  {
    std::transform(s.begin(), s.end(), s.begin(),
                   [](unsigned char c)
                   { return static_cast<char>(std::tolower(c)); });
    return s;
  }

  static std::vector<std::string> SplitCsv(const std::string &s)
  {
    std::vector<std::string> out;
    std::string cur;
    for (char c : s)
    {
      if (c == ',')
      {
        out.push_back(Trim(cur));
        cur.clear();
      }
      else
      {
        cur.push_back(c);
      }
    }
    if (!cur.empty() || (!s.empty() && s.back() == ','))
      out.push_back(Trim(cur));

    out.erase(std::remove_if(out.begin(), out.end(),
                             [](const std::string &x)
                             { return x.empty(); }),
              out.end());
    return out;
  }

  static std::vector<std::string> ExpandExperiments(const std::string &expArg)
  {
    std::string e = ToLower(Trim(expArg));
    if (e.empty() || e == "all")
    {
      return {"t1", "t2", "t3", "t4", "t5", "t8"};
    }

    auto v = SplitCsv(e);
    for (auto &x : v)
    {
      if (x == "t1_link")
        x = "t1";
      if (x == "t2_tcp")
        x = "t2";
      if (x == "t3_udp")
        x = "t3";
      if (x == "t4_latency")
        x = "t4";
      if (x == "t5_bufferbloat")
        x = "t5";
      if (x == "t8_stability")
        x = "t8";
    }
    return v;
  }

  static std::string JoinPath(const std::string &a, const std::string &b)
  {
    if (a.empty())
      return b;
    if (a.back() == '/')
      return a + b;
    return a + "/" + b;
  }

  static void WriteRunMeta(const RunConfig &cfg, uint64_t rngRun)
  {
    const std::string path = cfg.outDir + "/run_meta.txt";
    std::ofstream out(path);
    if (!out)
      return;

    out << "run_id=" << cfg.runId << "\n";
    out << "exp_id=" << cfg.expId << "\n";
    out << "out_dir=" << cfg.outDir << "\n";

    out << "band=" << cfg.BandString() << "\n";
    out << "placement=" << cfg.PlacementString() << "\n";
    out << "wifi_standard=" << static_cast<int>(cfg.wifiStandard) << "\n";
    out << "channel_width_mhz=" << cfg.channelWidthMhz << "\n";
    out << "freq_mhz=" << cfg.freqMhz << "\n";
    out << "tx_power_dbm=" << cfg.txPowerDbm << "\n";
    out << "gi_ns=" << cfg.giNs << "\n";
    out << "rate_control=" << static_cast<int>(cfg.rateControl) << "\n";

    out << "aqm=" << static_cast<int>(cfg.aqm) << "\n";
    out << "queue_limit_pkts=" << cfg.queueLimitPkts << "\n";

    out << "prop_model=" << static_cast<int>(cfg.propModel) << "\n";
    out << "pathloss_exponent=" << cfg.pathlossExponent << "\n";
    out << "shadowing_std_db=" << cfg.shadowingStdDb << "\n";

    out << "rng_seed=" << cfg.rngSeed << "\n";
    out << "rng_run=" << rngRun << "\n";
    out << "rng_run_offset=" << cfg.rngRunOffset << "\n";

    out << "config_sources_csv=" << GetEnvOr("CONFIG_SOURCES_CSV", "") << "\n";
  }

  static void DispatchExperiment(const RunConfig &cfg, ScenarioContext &ctx, MetricsCollector &metrics)
  {
    const std::string e = ToLower(cfg.expId);

    if (e == "t1")
    {
      T1Link::Run(cfg, ctx, metrics);
      return;
    }
    if (e == "t2")
    {
      T2Tcp::Run(cfg, ctx, metrics);
      return;
    }
    if (e == "t3")
    {
      T3Udp::Run(cfg, ctx, metrics);
      return;
    }
    if (e == "t4")
    {
      T4Latency::Run(cfg, ctx, metrics);
      return;
    }
    if (e == "t5")
    {
      T5Bufferbloat::Run(cfg, ctx, metrics);
      return;
    }
    if (e == "t8")
    {
      T8Stability::Run(cfg, ctx, metrics);
      return;
    }

    NS_FATAL_ERROR("Unknown experiment id: " << cfg.expId << " (use t1,t2,t3,t4,t5,t8 or all)");
  }

} // namespace singleap

int main(int argc, char *argv[])
{
  using namespace singleap;

  std::string expArg = "all";
  CommandLine cmd;
  cmd.AddValue("exp", "Experiment(s): t1,t2,t3,t4,t5,t8 or all (comma-separated)", expArg);
  cmd.Parse(argc, argv);

  RunConfig base;
  base.LoadFromEnv();
  base.ValidateOrDie();

  const auto expList = ExpandExperiments(expArg);

  const std::string outRoot = !base.outRoot.empty() ? base.outRoot : GetEnvOr("OUT_ROOT", "results");

  const std::string baseRunId =
      !GetEnvOr("RUN_ID", "").empty() ? GetEnvOr("RUN_ID", "") : (!base.runId.empty() ? base.runId : std::string("run"));

  const uint32_t runs = (base.runs > 0) ? base.runs : 1;

  for (uint32_t r = 0; r < runs; ++r)
  {
    for (const auto &e : expList)
    {
      RunConfig cfg = base;

      cfg.rngSeed = (cfg.rngSeed != 0) ? cfg.rngSeed : 1;

      uint32_t expIndex = 0;
      for (size_t i = 0; i < expList.size(); ++i)
      {
        if (expList[i] == e)
        {
          expIndex = static_cast<uint32_t>(i);
          break;
        }
      }

      const uint64_t rngRun =
          1ull + static_cast<uint64_t>(cfg.rngRunOffset) +
          static_cast<uint64_t>(r) * 10ull +
          static_cast<uint64_t>(expIndex);

      RngSeedManager::SetSeed(cfg.rngSeed);
      RngSeedManager::SetRun(rngRun);

      cfg.expId = e;

      std::ostringstream rid;
      rid << baseRunId << "-r" << (r + 1)
          << "-seed" << cfg.rngSeed
          << "-run" << rngRun;
      cfg.runId = rid.str();

      cfg.outDir = JoinPath(JoinPath(outRoot, cfg.expId), cfg.runId);

      SystemPath::MakeDirectories(cfg.outDir);

      WriteRunMeta(cfg, rngRun);

      ScenarioBuilder builder(cfg);
      ScenarioContext ctx = builder.Build();

      WifiConfig wifi(cfg);
      wifi.Apply(ctx);

      Ipv4GlobalRoutingHelper::PopulateRoutingTables();

      MetricsCollector metrics(cfg);
      metrics.Attach(ctx);

      DispatchExperiment(cfg, ctx, metrics);

      Simulator::Run();
      metrics.Finalize();
      Simulator::Destroy();
    }
  }

  return 0;
}
