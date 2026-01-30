#include "run_config.h"

#include <algorithm>
#include <cctype>
#include <cstdlib>
#include <iostream>
#include <sstream>
#include <stdexcept>

namespace singleap {
namespace {

// ---------- string utils ----------
static inline std::string Trim(std::string s)
{
  auto notSpace = [](unsigned char c) { return !std::isspace(c); };
  s.erase(s.begin(), std::find_if(s.begin(), s.end(), notSpace));
  s.erase(std::find_if(s.rbegin(), s.rend(), notSpace).base(), s.end());
  return s;
}

static inline std::string ToLower(std::string s)
{
  std::transform(s.begin(), s.end(), s.begin(),
                 [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
  return s;
}

static inline std::string StripQuotes(std::string s)
{
  s = Trim(s);
  if (s.size() >= 2)
  {
    if ((s.front() == '"' && s.back() == '"') || (s.front() == '\'' && s.back() == '\''))
    {
      return s.substr(1, s.size() - 2);
    }
  }
  return s;
}

static inline std::optional<std::string> GetEnv(const char* key)
{
  const char* v = std::getenv(key);
  if (!v) return std::nullopt;
  return StripQuotes(std::string(v));
}

static inline bool ParseBool(const std::string& s)
{
  const std::string v = ToLower(Trim(s));
  return (v == "1" || v == "true" || v == "yes" || v == "y" || v == "on");
}

static inline uint64_t ParseU64(const std::string& s)
{
  size_t idx = 0;
  uint64_t val = 0;
  try {
    val = static_cast<uint64_t>(std::stoull(Trim(s), &idx, 10));
  } catch (...) {
    throw std::invalid_argument("invalid uint64: " + s);
  }
  return val;
}

static inline uint32_t ParseU32(const std::string& s)
{
  const auto v = ParseU64(s);
  if (v > 0xFFFFFFFFULL) throw std::invalid_argument("uint32 overflow: " + s);
  return static_cast<uint32_t>(v);
}

static inline uint16_t ParseU16(const std::string& s)
{
  const auto v = ParseU64(s);
  if (v > 0xFFFFULL) throw std::invalid_argument("uint16 overflow: " + s);
  return static_cast<uint16_t>(v);
}

static inline double ParseDouble(const std::string& s)
{
  size_t idx = 0;
  try {
    return std::stod(Trim(s), &idx);
  } catch (...) {
    throw std::invalid_argument("invalid double: " + s);
  }
}

// ---------- enum parsing ----------
static RunConfig::LogLevel ParseLogLevel(const std::string& s)
{
  const auto v = ToLower(Trim(s));
  if (v == "error") return RunConfig::LogLevel::kError;
  if (v == "warn" || v == "warning") return RunConfig::LogLevel::kWarn;
  if (v == "info") return RunConfig::LogLevel::kInfo;
  if (v == "debug") return RunConfig::LogLevel::kDebug;
  throw std::invalid_argument("invalid LOG_LEVEL: " + s);
}

static RunConfig::Placement ParsePlacement(const std::string& s)
{
  const auto v = ToLower(Trim(s));
  if (v == "near") return RunConfig::Placement::kNear;
  if (v == "mid")  return RunConfig::Placement::kMid;
  if (v == "far")  return RunConfig::Placement::kFar;
  throw std::invalid_argument("invalid PLACEMENT: " + s);
}

static RunConfig::Band ParseBand(const std::string& s)
{
  const auto v = ToLower(Trim(s));
  if (v == "2p4g" || v == "2.4g" || v == "2g4") return RunConfig::Band::k2p4g;
  if (v == "5g") return RunConfig::Band::k5g;
  if (v == "6g") return RunConfig::Band::k6g;
  throw std::invalid_argument("invalid BAND: " + s);
}

static RunConfig::WifiStandard ParseWifiStandard(const std::string& s)
{
  const auto v = ToLower(Trim(s));
  if (v == "80211n"  || v == "11n")  return RunConfig::WifiStandard::k80211n;
  if (v == "80211ac" || v == "11ac") return RunConfig::WifiStandard::k80211ac;
  if (v == "80211ax" || v == "11ax") return RunConfig::WifiStandard::k80211ax;
  if (v == "80211be" || v == "11be") return RunConfig::WifiStandard::k80211be;
  throw std::invalid_argument("invalid WIFI_STANDARD: " + s);
}

static RunConfig::RateControl ParseRateControl(const std::string& s)
{
  const auto v = ToLower(Trim(s));
  if (v == "minstrelht" || v == "minstrel") return RunConfig::RateControl::kMinstrelHt;
  if (v == "ideal") return RunConfig::RateControl::kIdeal;
  if (v == "constantrate" || v == "constant") return RunConfig::RateControl::kConstantRate;
  throw std::invalid_argument("invalid RATE_CONTROL: " + s);
}

static RunConfig::PropModel ParsePropModel(const std::string& s)
{
  const auto v = ToLower(Trim(s));
  if (v == "logdistance") return RunConfig::PropModel::kLogDistance;
  if (v == "friis")       return RunConfig::PropModel::kFriis;
  if (v == "tworay")      return RunConfig::PropModel::kTwoRay;
  if (v == "hybrid")      return RunConfig::PropModel::kHybrid;
  throw std::invalid_argument("invalid PROP_MODEL: " + s);
}

static RunConfig::Direction ParseDirection(const std::string& s, const char* keyName)
{
  const auto v = ToLower(Trim(s));
  if (v == "dl" || v == "downlink") return RunConfig::Direction::kDl;
  if (v == "ul" || v == "uplink")   return RunConfig::Direction::kUl;
  throw std::invalid_argument(std::string("invalid ") + keyName + ": " + s);
}

static RunConfig::LoadMode ParseLoadMode(const std::string& s)
{
  const auto v = ToLower(Trim(s));
  if (v == "tcp") return RunConfig::LoadMode::kTcp;
  if (v == "udp") return RunConfig::LoadMode::kUdp;
  throw std::invalid_argument("invalid T5_LOAD_MODE: " + s);
}

static RunConfig::Aqm ParseAqm(const std::string& s)
{
  const auto v = ToLower(Trim(s));
  if (v == "none")     return RunConfig::Aqm::kNone;
  if (v == "fq_codel" || v == "fqcodel") return RunConfig::Aqm::kFqCodel;
  if (v == "codel")    return RunConfig::Aqm::kCodel;
  if (v == "pie")      return RunConfig::Aqm::kPie;
  throw std::invalid_argument("invalid AQM: " + s);
}

static std::optional<uint8_t> ParseOptionalU8(const std::string& s, const char* keyName, bool* isAutoOut)
{
  const auto v = ToLower(Trim(s));
  if (v == "auto")
  {
    if (isAutoOut) *isAutoOut = true;
    return std::nullopt;
  }
  if (isAutoOut) *isAutoOut = false;
  const auto u = ParseU64(v);
  if (u > 255) throw std::invalid_argument(std::string("invalid ") + keyName + ": " + s);
  return static_cast<uint8_t>(u);
}

static void FatalConfig(const std::string& msg)
{
  std::cerr << "[run_config] FATAL: " << msg << "\n";
  std::exit(2);
}

} // namespace

// -----------------------------
// Public helpers
// -----------------------------
uint64_t RunConfig::ParseRateBps(const std::string& input)
{
  std::string s = ToLower(Trim(input));
  s.erase(std::remove_if(s.begin(), s.end(), [](unsigned char c){ return std::isspace(c); }), s.end());

  // common endings to strip
  auto strip_suffix = [&](const std::string& suf) {
    if (s.size() >= suf.size() && s.compare(s.size()-suf.size(), suf.size(), suf) == 0)
      s = s.substr(0, s.size()-suf.size());
  };

  strip_suffix("bitspersecond");
  strip_suffix("bitpersecond");
  strip_suffix("bit/s");
  strip_suffix("b/s");
  strip_suffix("bps");
  strip_suffix("mbps");
  strip_suffix("gbps");
  strip_suffix("kbps");

  // Now expect something like: "200m" or "100" or "1.5g"
  if (s.empty()) throw std::invalid_argument("empty rate");

  char unit = 0;
  if (std::isalpha(static_cast<unsigned char>(s.back())))
  {
    unit = s.back();
    s.pop_back();
  }

  double val = ParseDouble(s);
  double mult = 1.0;

  if (unit == 'k') mult = 1e3;
  else if (unit == 'm') mult = 1e6;
  else if (unit == 'g') mult = 1e9;
  else if (unit == 0) mult = 1.0;
  else throw std::invalid_argument("invalid rate unit in: " + input);

  const double bps = val * mult;
  if (bps < 0) throw std::invalid_argument("negative rate: " + input);
  return static_cast<uint64_t>(bps + 0.5); // round to nearest
}

std::vector<uint64_t> RunConfig::ParseRateCsv(const std::string& csv)
{
  std::vector<uint64_t> out;
  std::stringstream ss(csv);
  std::string item;
  while (std::getline(ss, item, ','))
  {
    item = Trim(item);
    if (item.empty()) continue;
    out.push_back(ParseRateBps(item));
  }
  return out;
}

std::string RunConfig::BandString() const
{
  switch (band)
  {
    case Band::k2p4g: return "2p4g";
    case Band::k5g:   return "5g";
    case Band::k6g:   return "6g";
  }
  return "unknown";
}

std::string RunConfig::PlacementString() const
{
  switch (placement)
  {
    case Placement::kNear: return "near";
    case Placement::kMid:  return "mid";
    case Placement::kFar:  return "far";
  }
  return "unknown";
}

std::string RunConfig::WifiStandardString() const
{
  switch (wifiStandard)
  {
    case WifiStandard::k80211n:  return "80211n";
    case WifiStandard::k80211ac: return "80211ac";
    case WifiStandard::k80211ax: return "80211ax";
    case WifiStandard::k80211be: return "80211be";
  }
  return "unknown";
}

// -----------------------------
// LoadFromEnv
// -----------------------------
void RunConfig::LoadFromEnv()
{
  try
  {
    if (auto v = GetEnv("SCENARIO")) scenario = *v;
    if (auto v = GetEnv("AUT_ID")) autId = *v;

    if (auto v = GetEnv("RUNS")) runs = ParseU32(*v);
    if (auto v = GetEnv("RNG_SEED")) rngSeed = ParseU64(*v);
    if (auto v = GetEnv("RNG_RUN_OFFSET")) rngRunOffset = ParseU64(*v);
    if (auto v = GetEnv("SIM_TIME_GUARD_S")) simTimeGuardS = ParseDouble(*v);

    if (auto v = GetEnv("OUT_ROOT")) outRoot = *v;
    if (auto v = GetEnv("WRITE_PCAP")) writePcap = ParseBool(*v);
    if (auto v = GetEnv("WRITE_ASCII")) writeAscii = ParseBool(*v);
    if (auto v = GetEnv("LOG_LEVEL")) logLevel = ParseLogLevel(*v);

    if (auto v = GetEnv("PLACEMENT")) placement = ParsePlacement(*v);
    if (auto v = GetEnv("DISTANCE_M")) distanceM = ParseDouble(*v);

    if (auto v = GetEnv("WIFI_STANDARD")) wifiStandard = ParseWifiStandard(*v);
    if (auto v = GetEnv("BAND")) band = ParseBand(*v);
    if (auto v = GetEnv("FREQ_MHZ")) freqMhz = ParseU32(*v);
    if (auto v = GetEnv("CHANNEL_WIDTH_MHZ")) channelWidthMhz = ParseU16(*v);
    if (auto v = GetEnv("GI_NS")) giNs = ParseU16(*v);
    if (auto v = GetEnv("TX_POWER_DBM")) txPowerDbm = ParseDouble(*v);

    if (auto v = GetEnv("RATE_CONTROL")) rateControl = ParseRateControl(*v);
    if (auto v = GetEnv("MCS")) mcs = ParseOptionalU8(*v, "MCS", &mcsAuto);
    if (auto v = GetEnv("NSS")) nss = ParseOptionalU8(*v, "NSS", &nssAuto);

    if (auto v = GetEnv("PROP_MODEL")) propModel = ParsePropModel(*v);
    if (auto v = GetEnv("PATHLOSS_EXPONENT")) pathlossExponent = ParseDouble(*v);
    if (auto v = GetEnv("SHADOWING_STD_DB")) shadowingStdDb = ParseDouble(*v);

    // T2
    if (auto v = GetEnv("T2_DUR_TCP_S")) t2DurTcpS = ParseDouble(*v);
    if (auto v = GetEnv("T2_PARALLEL")) t2Parallel = ParseU16(*v);
    if (auto v = GetEnv("T2_DIR")) t2Dir = ParseDirection(*v, "T2_DIR");
    if (auto v = GetEnv("T2_WARMUP_S")) t2WarmupS = ParseDouble(*v);

    // T3
    if (auto v = GetEnv("T3_ENABLE_UDP_SWEEP")) t3EnableUdpSweep = ParseBool(*v);
    if (auto v = GetEnv("T3_UDP_DIR")) t3UdpDir = ParseDirection(*v, "T3_UDP_DIR");
    if (auto v = GetEnv("T3_UDP_RATES_CSV")) t3UdpRatesCsv = *v;
    if (auto v = GetEnv("T3_UDP_SWEEP_SECONDS_S")) t3UdpSweepSecondsS = ParseDouble(*v);
    if (auto v = GetEnv("T3_UDP_PKT_SIZE_B")) t3UdpPktSizeB = ParseU32(*v);

    // T4
    if (auto v = GetEnv("T4_PING_INTERVAL_S")) t4PingIntervalS = ParseDouble(*v);
    if (auto v = GetEnv("T4_PING_COUNT")) t4PingCount = ParseU32(*v);

    // T5
    if (auto v = GetEnv("T5_LOAD_MODE")) t5LoadMode = ParseLoadMode(*v);
    if (auto v = GetEnv("T5_LOAD_UDP_RATE")) t5LoadUdpRateBps = ParseRateBps(*v);
    if (auto v = GetEnv("T5_PING_UNDER_LOAD_S")) t5PingUnderLoadS = ParseDouble(*v);
    if (auto v = GetEnv("T5_PING_INTERVAL_S")) t5PingIntervalS = ParseDouble(*v);

    // Queue / AQM
    if (auto v = GetEnv("AQM")) aqm = ParseAqm(*v);
    if (auto v = GetEnv("QUEUE_LIMIT_PKTS")) queueLimitPkts = ParseU32(*v);

    // Derived parsing
    t3UdpRatesBps = ParseRateCsv(t3UdpRatesCsv);
  }
  catch (const std::exception& e)
  {
    FatalConfig(std::string("LoadFromEnv failed: ") + e.what());
  }
}

// -----------------------------
// Validation
// -----------------------------
void RunConfig::ValidateOrDie() const
{
  auto die = [](const std::string& m) { FatalConfig(m); };

  if (scenario.empty()) die("SCENARIO is empty");
  if (autId.empty()) die("AUT_ID is empty");

  if (runs == 0) die("RUNS must be >= 1");
  if (simTimeGuardS < 0) die("SIM_TIME_GUARD_S must be >= 0");

  if (outRoot.empty()) die("OUT_ROOT is empty");

  if (distanceM <= 0) die("DISTANCE_M must be > 0");

  if (freqMhz == 0) die("FREQ_MHZ must be > 0");
  if (channelWidthMhz == 0) die("CHANNEL_WIDTH_MHZ must be > 0");
  if (giNs == 0) die("GI_NS must be > 0");

  if (t2DurTcpS <= 0) die("T2_DUR_TCP_S must be > 0");
  if (t2Parallel == 0) die("T2_PARALLEL must be >= 1");
  if (t2WarmupS < 0) die("T2_WARMUP_S must be >= 0");
  if (t2WarmupS >= t2DurTcpS) die("T2_WARMUP_S must be < T2_DUR_TCP_S");

  if (t4PingIntervalS <= 0) die("T4_PING_INTERVAL_S must be > 0");
  if (t4PingCount == 0) die("T4_PING_COUNT must be >= 1");

  if (t5PingUnderLoadS <= 0) die("T5_PING_UNDER_LOAD_S must be > 0");
  if (t5PingIntervalS <= 0) die("T5_PING_INTERVAL_S must be > 0");
  if (t5LoadMode == LoadMode::kUdp && t5LoadUdpRateBps == 0)
    die("T5_LOAD_UDP_RATE must be > 0 when T5_LOAD_MODE=udp");

  if (queueLimitPkts == 0) die("QUEUE_LIMIT_PKTS must be >= 1");

  if (!mcsAuto && !mcs.has_value()) die("MCS parsing inconsistent");
  if (!nssAuto && !nss.has_value()) die("NSS parsing inconsistent");

  if (rateControl == RateControl::kConstantRate)
  {
    // For constant-rate, having MCS/NSS fixed makes results repeatable.
    if (mcsAuto) die("RATE_CONTROL=ConstantRate requires MCS != auto");
    if (nssAuto) die("RATE_CONTROL=ConstantRate requires NSS != auto");
  }

  if (t3EnableUdpSweep)
  {
    if (t3UdpRatesBps.empty()) die("T3_UDP_RATES_CSV parsed empty while T3_ENABLE_UDP_SWEEP=1");
    if (t3UdpSweepSecondsS <= 0) die("T3_UDP_SWEEP_SECONDS_S must be > 0");
    if (t3UdpPktSizeB < 64) die("T3_UDP_PKT_SIZE_B should be >= 64");
  }
}

} // namespace singleap
