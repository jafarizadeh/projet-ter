#include "scenario-builder.h"

// ns-3
#include "ns3/core-module.h"
#include "ns3/internet-module.h"
#include "ns3/mobility-module.h"
#include "ns3/network-module.h"
#include "ns3/point-to-point-module.h"
#include "ns3/propagation-module.h"
#include "ns3/yans-wifi-helper.h"

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <string>

using namespace ns3;

namespace {

// A simple constant extra-loss model to calibrate RSSI.
// This avoids changing geometry per-band and is stable.
class ExtraAttenuationLossModel : public PropagationLossModel
{
public:
  static TypeId GetTypeId()
  {
    static TypeId tid =
        TypeId("ns3::ExtraAttenuationLossModel")
            .SetParent<PropagationLossModel>()
            .SetGroupName("Propagation")
            .AddConstructor<ExtraAttenuationLossModel>()
            .AddAttribute("ExtraLossDb",
                          "Constant additional attenuation in dB applied to Rx power.",
                          DoubleValue(0.0),
                          MakeDoubleAccessor(&ExtraAttenuationLossModel::m_extraLossDb),
                          MakeDoubleChecker<double>());
    return tid;
  }

  ExtraAttenuationLossModel() = default;
  ~ExtraAttenuationLossModel() override = default;

private:
  double DoCalcRxPower(double txPowerDbm,
                       Ptr<MobilityModel> a,
                       Ptr<MobilityModel> b) const override
  {
    (void)a; (void)b;
    return txPowerDbm - m_extraLossDb;
  }

  int64_t DoAssignStreams(int64_t stream) override { return stream; }

private:
  double m_extraLossDb{0.0};
};

NS_OBJECT_ENSURE_REGISTERED(ExtraAttenuationLossModel);

// Free-space path loss at 1 meter (dB), used to set LogDistance reference loss.
// FSPL(dB)=20log10(4*pi*d/lambda), with d=1m => 20log10(4*pi*f/c)
static double FsLossAt1mDb(double freqHz)
{
  const double c = 299792458.0;
  const double x = (4.0 * M_PI * freqHz) / c;
  return 20.0 * std::log10(x);
}

} // namespace

namespace singleap {

NS_LOG_COMPONENT_DEFINE("ScenarioBuilder");

ScenarioBuilder::ScenarioBuilder(const RunConfig& cfg) : m_cfg(cfg) {}

bool ScenarioBuilder::EnvHas(const char* key)
{
  const char* v = std::getenv(key);
  return v && std::string(v).size() > 0;
}

double ScenarioBuilder::EnvDouble(const char* key, double fallback)
{
  const char* v = std::getenv(key);
  if (!v) return fallback;
  try { return std::stod(v); } catch (...) { return fallback; }
}

ScenarioContext ScenarioBuilder::Build()
{
  ScenarioContext ctx;

  // Keep subnet bases consistent with your existing routing assumptions
  ctx.wifiSubnetCidr    = "10.0.0.0";
  ctx.backhaulSubnetCidr = "10.0.1.0";

  SetupNodes(ctx);
  SetupInternet(ctx);
  SetupMobility(ctx);
  SetupWifiChannel(ctx);
  SetupBackhaul(ctx);

  return ctx;
}

void ScenarioBuilder::SetupNodes(ScenarioContext& ctx)
{
  ctx.staNodes.Create(1);
  ctx.apNode.Create(1);
  ctx.serverNode.Create(1);
}

void ScenarioBuilder::SetupInternet(ScenarioContext& ctx)
{
  InternetStackHelper stack;
  stack.Install(ctx.staNodes);
  stack.Install(ctx.apNode);
  stack.Install(ctx.serverNode);
}

void ScenarioBuilder::SetupMobility(ScenarioContext& ctx)
{
  MobilityHelper mob;
  mob.SetMobilityModel("ns3::ConstantPositionMobilityModel");

  mob.Install(ctx.apNode);
  mob.Install(ctx.staNodes);
  mob.Install(ctx.serverNode);

  const double d = m_cfg.distanceM;

  Ptr<MobilityModel> apMob  = ctx.apNode.Get(0)->GetObject<MobilityModel>();
  Ptr<MobilityModel> staMob = ctx.staNodes.Get(0)->GetObject<MobilityModel>();
  Ptr<MobilityModel> srvMob = ctx.serverNode.Get(0)->GetObject<MobilityModel>();

  // AP at origin, STA at distance d, server colocated with AP (backhaul endpoint)
  apMob->SetPosition(Vector(0.0, 0.0, 0.0));
  staMob->SetPosition(Vector(d,   0.0, 0.0));
  srvMob->SetPosition(Vector(0.0, 0.0, 0.0));
}

Ptr<PropagationLossModel> ScenarioBuilder::CreateBaseLossModel() const
{
  const double freqHz = static_cast<double>(m_cfg.freqMhz) * 1e6;

  switch (m_cfg.propModel)
  {
    case RunConfig::PropModel::kFriis:
    {
      auto friis = CreateObject<FriisPropagationLossModel>();
      friis->SetAttribute("Frequency", DoubleValue(freqHz));
      return friis;
    }

    case RunConfig::PropModel::kTwoRay:
    {
      auto tr = CreateObject<TwoRayGroundPropagationLossModel>();
      // TwoRay may not have Frequency attribute; keep defaults.
      return tr;
    }

    case RunConfig::PropModel::kHybrid:
    case RunConfig::PropModel::kLogDistance:
    default:
    {
      auto ld = CreateObject<LogDistancePropagationLossModel>();
      
      ld->SetAttribute("Exponent", DoubleValue(m_cfg.pathlossExponent));
      ld->SetAttribute("ReferenceDistance", DoubleValue(1.0));
      ld->SetAttribute("ReferenceLoss", DoubleValue(FsLossAt1mDb(freqHz)));
      return ld;
    }
  }
}

double ScenarioBuilder::EstimateRxDbm(ScenarioContext& ctx, double txPowerDbm) const
{
  Ptr<MobilityModel> apMob  = ctx.apNode.Get(0)->GetObject<MobilityModel>();
  Ptr<MobilityModel> staMob = ctx.staNodes.Get(0)->GetObject<MobilityModel>();

  Ptr<PropagationLossModel> base = CreateBaseLossModel();
  return base->CalcRxPower(txPowerDbm, apMob, staMob);
}

void ScenarioBuilder::MaybeApplyRssiTarget(ScenarioContext& ctx,
                                          YansWifiChannelHelper& chan,
                                          double txPowerDbm) const
{
  // TARGET_RSSI_DBM comes from place_*.env (e.g. -42, -58, -73)
  if (!EnvHas("TARGET_RSSI_DBM"))
  {
    ctx.rssiTargetEnabled = false;
    return;
  }

  const double target = EnvDouble("TARGET_RSSI_DBM", -58.0);
  const double estRx  = EstimateRxDbm(ctx, txPowerDbm);

  // Want: (estRx - extra) ~= target  => extra ~= estRx - target
  const double extra = std::max(0.0, estRx - target);

  chan.AddPropagationLoss("ns3::ExtraAttenuationLossModel",
                          "ExtraLossDb", DoubleValue(extra));

  ctx.rssiTargetEnabled = true;
  ctx.targetRssiDbm = target;
  ctx.extraAttenDb  = extra;

  NS_LOG_INFO("RSSI target enabled: target=" << target
              << " dBm, estRx=" << estRx
              << " dBm -> extraAtten=" << extra << " dB");
}

void ScenarioBuilder::SetupWifiChannel(ScenarioContext& ctx)
{
  // IMPORTANT: do not use YansWifiChannelHelper::Default() when adding your own loss models
  YansWifiChannelHelper chan;
  chan.SetPropagationDelay("ns3::ConstantSpeedPropagationDelayModel");

  // Base propagation model (for actual channel)
  const double freqHz = static_cast<double>(m_cfg.freqMhz) * 1e6;

  switch (m_cfg.propModel)
  {
    case RunConfig::PropModel::kFriis:
      chan.AddPropagationLoss("ns3::FriisPropagationLossModel",
                              "Frequency", DoubleValue(freqHz));
      break;

    case RunConfig::PropModel::kTwoRay:
      chan.AddPropagationLoss("ns3::TwoRayGroundPropagationLossModel");
      break;

    case RunConfig::PropModel::kHybrid:
      // Keep it simple: use LogDistance as base; you can extend later
      [[fallthrough]];
    case RunConfig::PropModel::kLogDistance:
    default:
      // Use frequency-aware reference loss through explicit ReferenceLoss at 1m
      chan.AddPropagationLoss("ns3::LogDistancePropagationLossModel",
                              "Exponent", DoubleValue(m_cfg.pathlossExponent),
                              "ReferenceDistance", DoubleValue(1.0),
                              "ReferenceLoss", DoubleValue(FsLossAt1mDb(freqHz)));
      break;
  }

  // Optional shadowing (only if you already had a real shadowing model; otherwise keep off)
  // m_cfg.shadowingStdDb is parsed, but many setups keep it 0.0 for determinism.

  // Apply RSSI calibration on top (if TARGET_RSSI_DBM is set in env)
  MaybeApplyRssiTarget(ctx, chan, m_cfg.txPowerDbm);

  ctx.wifiChannel = chan.Create();
}

void ScenarioBuilder::SetupBackhaul(ScenarioContext& ctx)
{
  PointToPointHelper p2p;
  p2p.SetDeviceAttribute("DataRate", StringValue("10Gbps"));
  p2p.SetChannelAttribute("Delay", StringValue("2ms"));

  NodeContainer pair(ctx.apNode.Get(0), ctx.serverNode.Get(0));
  NetDeviceContainer devs = p2p.Install(pair);

  // devs.Get(0) is AP side, devs.Get(1) is Server side (because of NodeContainer order)
  ctx.apBackhaulDev.Add(devs.Get(0));
  ctx.serverBackhaulDev.Add(devs.Get(1));

  // Assign IPs on backhaul
  Ipv4AddressHelper ip;
  ip.SetBase(ctx.backhaulSubnetCidr.c_str(), "255.255.255.0");
  Ipv4InterfaceContainer ifs = ip.Assign(devs);

  ctx.apBackhaulIf.Add(ifs.Get(0));
  ctx.serverBackhaulIf.Add(ifs.Get(1));
  ctx.serverIf.Add(ifs.Get(1));

}

} // namespace singleap
