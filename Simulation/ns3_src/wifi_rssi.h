#ifndef TER_SIM_WIFI_RSSI_H
#define TER_SIM_WIFI_RSSI_H

// ============================================================================
// wifi_rssi.h
// Passive RSSI trace wiring for the simulation.
//
// Purpose:
//  - Connect WifiPhy "MonitorSnifferRx" traces on AP and STA devices to CsvLogger,
//    so RSSI samples (SignalNoiseDbm.signal in dBm) are collected during the run.
//
// Design constraints:
//  - This file MUST NOT alter any PHY/Channel/MAC settings.
//  - It only connects trace sources to existing callbacks (pure observation).
//
// Usage contract:
//  - Call after building topology (devices created) and after CsvLogger construction.
//  - CsvLogger must remain alive until after Simulator::Run() completes.
//
// ns-3.46 compatibility note:
//  - MonitorSnifferRx expects callback signature:
//      Ptr<const Packet>, uint16_t, WifiTxVector, MpduInfo, SignalNoiseDbm, uint16_t
//    The bound callbacks in CsvLogger must match this signature exactly.
// ============================================================================

#include <string>

#include "ns3/core-module.h"
#include "ns3/wifi-module.h"
#include "ns3/wifi-net-device.h"

#include "wifi_logging.h" // CsvLogger must be complete here

namespace ter_sim
{
using namespace ns3;

/**
 * Connect passive RSSI traces (NO PHY/Channel changes).
 * Must be called AFTER CsvLogger construction (logger lifetime must cover Simulator::Run()).
 *
 * IMPORTANT (ns-3.46):
 * MonitorSnifferRx expects callback signature:
 *   Ptr<const Packet>, uint16_t, WifiTxVector, MpduInfo, SignalNoiseDbm, uint16_t
 */
inline void
ConnectRssiTraces(const NetDeviceContainer& apDev,
                  const NetDeviceContainer& staDev,
                  CsvLogger* logger)
{
  // Logger is the sink for RSSI samples; without it, attaching traces has no meaning.
  NS_ABORT_MSG_IF(logger == nullptr, "ConnectRssiTraces: logger is null");

  // Explicit callback type for MonitorSnifferRx to detect signature mismatches at compile time.
  using SnifferCb = Callback<void,
                             Ptr<const Packet>,
                             uint16_t,
                             WifiTxVector,
                             MpduInfo,
                             SignalNoiseDbm,
                             uint16_t>;

  // Helper: connect a single device's PHY trace to the provided callback.
  // The containers are expected to hold at least one WifiNetDevice each (AP/STA).
  auto bindOne = [&](const NetDeviceContainer& devs, const char* who, SnifferCb cb)
  {
    NS_ABORT_MSG_IF(devs.GetN() == 0, std::string(who) + ": empty NetDeviceContainer");

    Ptr<WifiNetDevice> wnd = devs.Get(0)->GetObject<WifiNetDevice>();
    NS_ABORT_MSG_IF(wnd == nullptr, std::string(who) + ": not a WifiNetDevice");

    Ptr<WifiPhy> phy = wnd->GetPhy();
    NS_ABORT_MSG_IF(phy == nullptr, std::string(who) + ": WifiPhy is null");

    // Attach the trace without context strings to keep overhead low and wiring simple.
    // If this fails, it usually indicates a signature mismatch for MonitorSnifferRx.
    const bool ok = phy->TraceConnectWithoutContext("MonitorSnifferRx", cb);
    NS_ABORT_MSG_IF(!ok,
                    std::string(who) +
                      ": TraceConnectWithoutContext(MonitorSnifferRx) failed (signature mismatch?)");
  };

  // AP PHY samples (forwarded into CsvLogger AP aggregator).
  bindOne(apDev, "AP", MakeBoundCallback(&CsvLogger::SnifferRxApBound, logger));

  // STA PHY samples (forwarded into CsvLogger STA aggregator).
  bindOne(staDev, "STA", MakeBoundCallback(&CsvLogger::SnifferRxStaBound, logger));
}

} // namespace ter_sim

#endif // TER_SIM_WIFI_RSSI_H