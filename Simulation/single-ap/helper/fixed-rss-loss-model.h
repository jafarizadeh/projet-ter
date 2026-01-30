#pragma once
#include "ns3/propagation-loss-model.h"
#include "ns3/object.h"
#include "ns3/type-id.h"

namespace ns3 {

/**
 * A simple loss model that applies a constant extra attenuation (dB)
 * on top of the existing propagation model chain.
 *
 * RxPower = TxPower - ExtraAttenDb
 *
 * This is used to calibrate near/mid/far to a target RSSI.
 */
class FixedRssLossModel : public PropagationLossModel
{
public:
  static TypeId GetTypeId ();

  FixedRssLossModel ();
  ~FixedRssLossModel () override = default;

  void SetExtraAttenDb (double db);

private:
  double DoCalcRxPower (double txPowerDbm,
                        Ptr<MobilityModel> a,
                        Ptr<MobilityModel> b) const override;

  int64_t DoAssignStreams (int64_t stream) override;

private:
  double m_extraAttenDb {0.0};
};

} // namespace ns3
