#include "fixed-rss-loss-model.h"
#include "ns3/log.h"

namespace ns3 {

NS_LOG_COMPONENT_DEFINE ("FixedRssLossModel");
NS_OBJECT_ENSURE_REGISTERED (FixedRssLossModel);

TypeId
FixedRssLossModel::GetTypeId ()
{
  static TypeId tid =
      TypeId ("ns3::FixedRssLossModel")
          .SetParent<PropagationLossModel> ()
          .SetGroupName ("Propagation")
          .AddConstructor<FixedRssLossModel> ()
          .AddAttribute ("ExtraAttenDb",
                         "Constant additional attenuation in dB applied to Rx power.",
                         DoubleValue (0.0),
                         MakeDoubleAccessor (&FixedRssLossModel::m_extraAttenDb),
                         MakeDoubleChecker<double> ());
  return tid;
}

FixedRssLossModel::FixedRssLossModel ()
{
  NS_LOG_FUNCTION (this);
}

void
FixedRssLossModel::SetExtraAttenDb (double db)
{
  m_extraAttenDb = db;
}

double
FixedRssLossModel::DoCalcRxPower (double txPowerDbm,
                                  Ptr<MobilityModel> /*a*/,
                                  Ptr<MobilityModel> /*b*/) const
{
  // Apply constant attenuation (dB)
  return txPowerDbm - m_extraAttenDb;
}

int64_t
FixedRssLossModel::DoAssignStreams (int64_t stream)
{
  // No RNG streams used.
  return stream;
}

} // namespace ns3
