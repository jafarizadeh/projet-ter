#include "metrics-collector.h"

#include <algorithm>
#include <cmath>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <sstream>

#include "ns3/internet-module.h"

using namespace ns3;

namespace singleap
{

    NS_LOG_COMPONENT_DEFINE("MetricsCollector");

    MetricsCollector::MetricsCollector(const RunConfig &cfg)
        : m_cfg(cfg)
    {
    }

    void MetricsCollector::Attach(const ScenarioContext &ctx)
    {
        // Install FlowMonitor on all nodes that participate in IP flows:
        NodeContainer all;
        all.Add(ctx.staNodes);
        all.Add(ctx.apNode);
        all.Add(ctx.serverNode);

        m_flowMon = m_flowHelper.Install(all);

        // Capture classifier (for 5-tuple decoding)
        m_flowClassifier = DynamicCast<Ipv4FlowClassifier>(m_flowHelper.GetClassifier());
        if (!m_flowClassifier)
        {
            NS_LOG_WARN("Ipv4FlowClassifier unavailable; flows.csv will miss 5-tuple details.");
        }
    }

    double MetricsCollector::NowS()
    {
        return Simulator::Now().GetSeconds();
    }

    void MetricsCollector::AddRttSample(double rttMs, const std::string &tag)
    {
        AddRttSampleAt(NowS(), rttMs, tag);
    }

    void MetricsCollector::AddRttSampleAt(double timeS, double rttMs, const std::string &tag)
    {
        RttSample s;
        s.timeS = timeS;
        s.rttMs = rttMs;
        s.tag = tag;
        m_rttSamples.push_back(std::move(s));
    }

    void MetricsCollector::AddSeriesPoint(double timeS, double value, const std::string &metric, const std::string &tag)
    {
        SeriesPoint p;
        p.timeS = timeS;
        p.value = value;
        p.metric = metric;
        p.tag = tag;
        m_series.push_back(std::move(p));
    }

    std::string MetricsCollector::PathJoin(const std::string &a, const std::string &b)
    {
        if (a.empty())
            return b;
        if (a.back() == '/')
            return a + b;
        return a + "/" + b;
    }

    std::string MetricsCollector::EscapeCsv(const std::string &s)
    {
        // Minimal CSV escaping: wrap in quotes if contains comma/quote/newline
        bool need = false;
        for (char c : s)
        {
            if (c == ',' || c == '"' || c == '\n' || c == '\r')
            {
                need = true;
                break;
            }
        }
        if (!need)
            return s;

        std::string out;
        out.reserve(s.size() + 2);
        out.push_back('"');
        for (char c : s)
        {
            if (c == '"')
                out.push_back('"'); // escape quote
            out.push_back(c);
        }
        out.push_back('"');
        return out;
    }

    double MetricsCollector::Percentile(std::vector<double> v, double p)
    {
        if (v.empty())
            return std::numeric_limits<double>::quiet_NaN();
        if (p <= 0.0)
            return *std::min_element(v.begin(), v.end());
        if (p >= 100.0)
            return *std::max_element(v.begin(), v.end());

        std::sort(v.begin(), v.end());
        const double pos = (p / 100.0) * (static_cast<double>(v.size() - 1));
        const size_t i = static_cast<size_t>(std::floor(pos));
        const size_t j = static_cast<size_t>(std::ceil(pos));
        if (i == j)
            return v[i];
        const double frac = pos - static_cast<double>(i);
        return v[i] * (1.0 - frac) + v[j] * frac;
    }

    void MetricsCollector::Finalize()
    {
        // FlowMonitor: update counters
        if (m_flowMon)
        {
            m_flowMon->CheckForLostPackets();
        }

        // Write outputs
        WriteFlowsCsv();
        WriteKpisCsv();
        WriteRttSamplesCsv();
        WriteRttSummaryCsv();
        WriteSeriesCsv();
    }

    void MetricsCollector::WriteFlowsCsv()
    {
        const std::string path = PathJoin(m_cfg.outDir, "flows.csv");
        std::ofstream out(path);
        if (!out)
        {
            NS_LOG_WARN("Failed to open " << path);
            return;
        }

        out << "run_id,exp_id,flow_id,src_ip,dst_ip,src_port,dst_port,protocol,"
               "tx_packets,rx_packets,lost_packets,tx_bytes,rx_bytes,"
               "time_first_tx_s,time_last_rx_s,flow_duration_s,"
               "goodput_mbps,mean_delay_ms,mean_jitter_ms\n";

        if (!m_flowMon)
        {
            // No monitor installed; still produce empty file with header
            return;
        }

        const auto &stats = m_flowMon->GetFlowStats();

        for (const auto &kv : stats)
        {
            FlowId fid = kv.first;
            const FlowMonitor::FlowStats &st = kv.second;

            std::string srcIp = "";
            std::string dstIp = "";
            uint16_t srcPort = 0;
            uint16_t dstPort = 0;
            uint8_t proto = 0;

            if (m_flowClassifier)
            {
                Ipv4FlowClassifier::FiveTuple t = m_flowClassifier->FindFlow(fid);
                std::ostringstream s1, s2;
                s1 << t.sourceAddress;
                s2 << t.destinationAddress;
                srcIp = s1.str();
                dstIp = s2.str();
                srcPort = t.sourcePort;
                dstPort = t.destinationPort;
                proto = t.protocol;
            }

            const double tFirst = st.timeFirstTxPacket.GetSeconds();
            const double tLastRx = st.timeLastRxPacket.GetSeconds();
            const double dur = (tLastRx > tFirst) ? (tLastRx - tFirst) : 0.0;

            // Goodput: receiver-side rxBytes over receive duration
            double goodputMbps = 0.0;
            if (dur > 0.0)
            {
                goodputMbps = (static_cast<double>(st.rxBytes) * 8.0) / dur / 1e6;
            }

            // Delay/Jitter means over rxPackets
            double meanDelayMs = 0.0;
            if (st.rxPackets > 0)
            {
                meanDelayMs = (st.delaySum.GetSeconds() / static_cast<double>(st.rxPackets)) * 1000.0;
            }

            double meanJitterMs = 0.0;
            if (st.rxPackets > 1)
            {
                meanJitterMs = (st.jitterSum.GetSeconds() / static_cast<double>(st.rxPackets - 1)) * 1000.0;
            }

            out << EscapeCsv(m_cfg.runId) << ","
                << EscapeCsv(m_cfg.expId) << ","
                << fid << ","
                << EscapeCsv(srcIp) << ","
                << EscapeCsv(dstIp) << ","
                << srcPort << ","
                << dstPort << ","
                << static_cast<uint32_t>(proto) << ","
                << st.txPackets << ","
                << st.rxPackets << ","
                << st.lostPackets << ","
                << st.txBytes << ","
                << st.rxBytes << ","
                << std::fixed << std::setprecision(6)
                << tFirst << ","
                << tLastRx << ","
                << dur << ","
                << std::setprecision(3)
                << goodputMbps << ","
                << meanDelayMs << ","
                << meanJitterMs
                << "\n";
        }
    }

    void MetricsCollector::WriteKpisCsv()
    {
        // Aggregate KPIs per run (sum goodput, total loss, etc.)
        const std::string path = PathJoin(m_cfg.outDir, "kpis.csv");
        std::ofstream out(path);
        if (!out)
        {
            NS_LOG_WARN("Failed to open " << path);
            return;
        }

        out << "run_id,exp_id,band,placement,channel_width_mhz,freq_mhz,"
               "tx_power_dbm,prop_model,pathloss_exponent,shadowing_std_db,"
               "flows,total_rx_bytes,total_lost_packets,aggregate_goodput_mbps\n";

        uint64_t totalRxBytes = 0;
        uint64_t totalLost = 0;
        double sumGoodput = 0.0;
        uint32_t flowCount = 0;

        if (m_flowMon)
        {
            const auto &stats = m_flowMon->GetFlowStats();
            flowCount = static_cast<uint32_t>(stats.size());

            for (const auto &kv : stats)
            {
                const auto &st = kv.second;
                totalRxBytes += st.rxBytes;
                totalLost += st.lostPackets;

                const double tFirst = st.timeFirstTxPacket.GetSeconds();
                const double tLastRx = st.timeLastRxPacket.GetSeconds();
                const double dur = (tLastRx > tFirst) ? (tLastRx - tFirst) : 0.0;

                if (dur > 0.0)
                {
                    const double goodputMbps = (static_cast<double>(st.rxBytes) * 8.0) / dur / 1e6;
                    sumGoodput += goodputMbps;
                }
            }
        }

        out << EscapeCsv(m_cfg.runId) << ","
            << EscapeCsv(m_cfg.expId) << ","
            << EscapeCsv(m_cfg.BandString()) << ","
            << EscapeCsv(m_cfg.PlacementString()) << ","
            << m_cfg.channelWidthMhz << ","
            << m_cfg.freqMhz << ","
            << std::fixed << std::setprecision(2) << m_cfg.txPowerDbm << ","
            << EscapeCsv([&]
                         {
           switch (m_cfg.propModel) {
             case RunConfig::PropModel::kLogDistance: return std::string("logdistance");
             case RunConfig::PropModel::kFriis: return std::string("friis");
             case RunConfig::PropModel::kTwoRay: return std::string("tworay");
             case RunConfig::PropModel::kHybrid: return std::string("hybrid");
           }
           return std::string("unknown"); }())
            << ","
            << std::setprecision(3) << m_cfg.pathlossExponent << ","
            << std::setprecision(3) << m_cfg.shadowingStdDb << ","
            << flowCount << ","
            << totalRxBytes << ","
            << totalLost << ","
            << std::setprecision(3) << sumGoodput
            << "\n";
    }

    void MetricsCollector::WriteRttSamplesCsv()
    {
        if (m_rttSamples.empty())
            return;

        const std::string path = PathJoin(m_cfg.outDir, "rtt_samples.csv");
        std::ofstream out(path);
        if (!out)
        {
            NS_LOG_WARN("Failed to open " << path);
            return;
        }

        out << "run_id,exp_id,time_s,rtt_ms,tag\n";
        out << std::fixed << std::setprecision(6);

        for (const auto &s : m_rttSamples)
        {
            out << EscapeCsv(m_cfg.runId) << ","
                << EscapeCsv(m_cfg.expId) << ","
                << s.timeS << ","
                << std::setprecision(3) << s.rttMs << ","
                << EscapeCsv(s.tag) << "\n";
        }
    }

    void MetricsCollector::WriteRttSummaryCsv()
    {
        if (m_rttSamples.empty())
            return;

        // Summarize by tag: p50/p95/p99 + mean
        std::map<std::string, std::vector<double>> byTag;
        for (const auto &s : m_rttSamples)
        {
            byTag[s.tag].push_back(s.rttMs);
        }

        const std::string path = PathJoin(m_cfg.outDir, "rtt_summary.csv");
        std::ofstream out(path);
        if (!out)
        {
            NS_LOG_WARN("Failed to open " << path);
            return;
        }

        out << "run_id,exp_id,tag,count,mean_ms,p50_ms,p95_ms,p99_ms\n";

        for (auto &kv : byTag)
        {
            const std::string &tag = kv.first;
            std::vector<double> &v = kv.second;

            double mean = 0.0;
            for (double x : v)
                mean += x;
            mean /= static_cast<double>(v.size());

            const double p50 = Percentile(v, 50.0);
            const double p95 = Percentile(v, 95.0);
            const double p99 = Percentile(v, 99.0);

            out << EscapeCsv(m_cfg.runId) << ","
                << EscapeCsv(m_cfg.expId) << ","
                << EscapeCsv(tag) << ","
                << v.size() << ","
                << std::fixed << std::setprecision(3)
                << mean << ","
                << p50 << ","
                << p95 << ","
                << p99 << "\n";
        }
    }

    void MetricsCollector::WriteSeriesCsv()
    {
        if (m_series.empty())
            return;

        const std::string path = PathJoin(m_cfg.outDir, "series.csv");
        std::ofstream out(path);
        if (!out)
        {
            NS_LOG_WARN("Failed to open " << path);
            return;
        }

        out << "run_id,exp_id,time_s,metric,value,tag\n";
        out << std::fixed << std::setprecision(6);

        for (const auto &p : m_series)
        {
            out << EscapeCsv(m_cfg.runId) << ","
                << EscapeCsv(m_cfg.expId) << ","
                << p.timeS << ","
                << EscapeCsv(p.metric) << ","
                << std::setprecision(6) << p.value << ","
                << EscapeCsv(p.tag) << "\n";
        }
    }

} // namespace singleap
