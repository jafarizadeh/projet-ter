#include "wifi_config.h"
#include "wifi_topology.h"
#include "wifi_logging.h"
#include "wifi_rssi.h"  

using namespace ns3;
using namespace ter_sim;

int main(int argc, char** argv)
{
  SimConfig cfg;
  cfg.scenario = "tcp_ul";
  ParseCommonArgs(argc, argv, cfg);

  SimContext ctx;
  BuildWifiTopology(cfg, ctx);
  InstallTcpUlApps(cfg, ctx);

  CsvLogger logger(cfg, ctx.flowMon, &ctx.flowHelper);

  // --- Stage2: bind passive RSSI traces AFTER logger construction ---
  NS_ABORT_MSG_IF(ctx.devices.GetN() < 2, "Expected ctx.devices >= 2 (AP+STA)");

  NetDeviceContainer apDev;
  apDev.Add(ctx.devices.Get(0));   // index 0 = AP

  NetDeviceContainer staDev;
  staDev.Add(ctx.devices.Get(1));  // index 1 = STA

  ConnectRssiTraces(apDev, staDev, &logger);
  // ---------------------------------------------------------------

  SchedulePeriodicLogging(&logger, cfg.warmup, cfg.simTime, cfg.logStepSec);

  Simulator::Stop(Seconds(cfg.simTime + 0.1));
  Simulator::Run();
  Simulator::Destroy();

  logger.Close();
  return 0;
}
