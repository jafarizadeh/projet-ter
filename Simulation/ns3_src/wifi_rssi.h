#ifndef TER_SIM_WIFI_RSSI_H
#define TER_SIM_WIFI_RSSI_H

#include <string>

#include "ns3/core-module.h"
#include "ns3/wifi-module.h"
#include "ns3/wifi-net-device.h"

#include "wifi_logging.h" // CsvLogger must be COMPLETE here

namespace ter_sim
{
using namespace ns3;

// Connect passive RSSI traces (NO PHY/Channel changes).
// Must be called AFTER CsvLogger construction (logger lifetime must cover Simulator::Run()).
//
// IMPORTANT (ns-3 in your logs):
// MonitorSnifferRx expects callback signature:
//   Ptr<const Packet>, uint16_t, WifiTxVector, MpduInfo, SignalNoiseDbm, uint16_t
// That last uint16_t is required (even if unused).
inline void
ConnectRssiTraces(const NetDeviceContainer& apDev,
                  const NetDeviceContainer& staDev,
                  CsvLogger* logger)
{
  NS_ABORT_MSG_IF(logger == nullptr, "ConnectRssiTraces: logger is null");

  using SnifferCb = Callback<void,
                             Ptr<const Packet>,
                             uint16_t,
                             WifiTxVector,
                             MpduInfo,
                             SignalNoiseDbm,
                             uint16_t>;

  auto bindOne =
    [&](const NetDeviceContainer& devs, const char* who, SnifferCb cb)
  {
    NS_ABORT_MSG_IF(devs.GetN() == 0, std::string(who) + ": empty NetDeviceContainer");

    Ptr<WifiNetDevice> wnd = devs.Get(0)->GetObject<WifiNetDevice>();
    NS_ABORT_MSG_IF(wnd == nullptr, std::string(who) + ": not a WifiNetDevice");

    Ptr<WifiPhy> phy = wnd->GetPhy();
    NS_ABORT_MSG_IF(phy == nullptr, std::string(who) + ": WifiPhy is null");

    // Passive trace source (does not affect propagation)
    const bool ok = phy->TraceConnectWithoutContext("MonitorSnifferRx", cb);

    // If this aborts, it's almost always a signature mismatch between your callback and ns-3 version.
    NS_ABORT_MSG_IF(!ok,
                    std::string(who) +
                      ": TraceConnectWithoutContext(MonitorSnifferRx) failed (signature mismatch?)");
  };

  // AP PHY samples
  bindOne(apDev, "AP", MakeBoundCallback(&CsvLogger::SnifferRxApBound, logger));

  // STA PHY samples
  bindOne(staDev, "STA", MakeBoundCallback(&CsvLogger::SnifferRxStaBound, logger));
}

} // namespace ter_sim

#endif // TER_SIM_WIFI_RSSI_H
