#pragma once

#include <cstdint>
#include <optional>
#include <string>
#include <vector>

namespace singleap {

struct RunConfig
{
  // -----------------------------
  // Enums (strongly-typed knobs)
  // -----------------------------
  enum class LogLevel { kError, kWarn, kInfo, kDebug };
  enum class Placement { kNear, kMid, kFar };
  enum class Band { k2p4g, k5g, k6g };
  enum class WifiStandard { k80211n, k80211ac, k80211ax, k80211be };
  enum class RateControl { kMinstrelHt, kIdeal, kConstantRate };
  enum class PropModel { kLogDistance, kFriis, kTwoRay, kHybrid };
  enum class Direction { kDl, kUl };
  enum class LoadMode { kTcp, kUdp };
  enum class Aqm { kNone, kFqCodel, kCodel, kPie };

  // -----------------------------
  // Identity / reproducibility
  // -----------------------------
  std::string scenario = "single-ap";
  std::string autId = "AUT_A";

  uint32_t runs = 10;                 // RUNS
  uint64_t rngSeed = 1;               // RNG_SEED
  uint64_t rngRunOffset = 0;          // RNG_RUN_OFFSET
  double simTimeGuardS = 5.0;         // SIM_TIME_GUARD_S

  // Runtime-only (set by main)
  std::string expId;                  // "t1","t2",...
  std::string runId;                  // deterministic or timestamp-based (set by main)
  std::string outRoot = "results";    // OUT_ROOT
  std::string outDir;                 // outRoot/runId (set by main)

  bool writePcap = false;             // WRITE_PCAP
  bool writeAscii = false;            // WRITE_ASCII
  LogLevel logLevel = LogLevel::kInfo;// LOG_LEVEL

  // -----------------------------
  // Scenario / placement
  // -----------------------------
  Placement placement = Placement::kNear;  // PLACEMENT
  double distanceM = 3.0;                 // DISTANCE_M

  // -----------------------------
  // Wi-Fi configuration
  // -----------------------------
  WifiStandard wifiStandard = WifiStandard::k80211ax; // WIFI_STANDARD
  Band band = Band::k5g;                              // BAND
  uint32_t freqMhz = 5180;                            // FREQ_MHZ
  uint16_t channelWidthMhz = 80;                      // CHANNEL_WIDTH_MHZ
  uint16_t giNs = 800;                                // GI_NS
  double txPowerDbm = 18.0;                           // TX_POWER_DBM

  // Rate control
  RateControl rateControl = RateControl::kMinstrelHt; // RATE_CONTROL
  bool mcsAuto = true;                                // MCS="auto"
  std::optional<uint8_t> mcs;                         // MCS=<int> when fixed
  bool nssAuto = true;                                // NSS="auto"
  std::optional<uint8_t> nss;                         // NSS=<1|2> when fixed

  // Propagation
  PropModel propModel = PropModel::kLogDistance; // PROP_MODEL
  double pathlossExponent = 2.4;                 // PATHLOSS_EXPONENT
  double shadowingStdDb = 0.0;                   // SHADOWING_STD_DB

  // -----------------------------
  // T2 TCP throughput
  // -----------------------------
  double t2DurTcpS = 60.0;             // T2_DUR_TCP_S
  uint16_t t2Parallel = 4;             // T2_PARALLEL
  Direction t2Dir = Direction::kDl;    // T2_DIR
  double t2WarmupS = 5.0;              // T2_WARMUP_S

  // -----------------------------
  // T3 UDP sweep
  // -----------------------------
  bool t3EnableUdpSweep = true;        // T3_ENABLE_UDP_SWEEP
  Direction t3UdpDir = Direction::kUl; // T3_UDP_DIR
  std::string t3UdpRatesCsv = "50M,100M,200M,300M,400M"; // T3_UDP_RATES_CSV
  std::vector<uint64_t> t3UdpRatesBps; // parsed from CSV
  double t3UdpSweepSecondsS = 30.0;    // T3_UDP_SWEEP_SECONDS_S
  uint32_t t3UdpPktSizeB = 1200;       // T3_UDP_PKT_SIZE_B

  // -----------------------------
  // T4 Latency baseline
  // -----------------------------
  double t4PingIntervalS = 0.2;        // T4_PING_INTERVAL_S
  uint32_t t4PingCount = 60;           // T4_PING_COUNT

  // -----------------------------
  // T5 Bufferbloat / under-load
  // -----------------------------
  LoadMode t5LoadMode = LoadMode::kTcp;// T5_LOAD_MODE
  uint64_t t5LoadUdpRateBps = 200000000ULL; // T5_LOAD_UDP_RATE
  double t5PingUnderLoadS = 60.0;      // T5_PING_UNDER_LOAD_S
  double t5PingIntervalS = 0.2;        // T5_PING_INTERVAL_S

  // Queue / AQM
  Aqm aqm = Aqm::kNone;                // AQM
  uint32_t queueLimitPkts = 1000;      // QUEUE_LIMIT_PKTS

  // -----------------------------
  // API
  // -----------------------------
  void LoadFromEnv();
  void ValidateOrDie() const;

  // Helpers for main/helper code (optional)
  std::string BandString() const;
  std::string PlacementString() const;
  std::string WifiStandardString() const;

  // Utilities (public static so others can reuse)
  static uint64_t ParseRateBps(const std::string& s);            // "200M", "400Mbps", ...
  static std::vector<uint64_t> ParseRateCsv(const std::string& csv);
};

} // namespace singleap
