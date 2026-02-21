```markdown
# ter-sim (ns-3.46) — Wi-Fi Simulation Package for Thesis

This repository contains the **ns-3.46 Wi-Fi simulation workflow** used in the thesis to generate reproducible results across:
- **Bands:** 2.4 GHz, 5 GHz, 6 GHz  
- **Distance classes:** near / mid / far (or explicit distance in meters)  
- **Traffic scenarios:** TCP downlink, TCP uplink, UDP offered-load

The workflow produces:
1. **Raw per-run time series CSVs** (periodic KPI snapshots)
2. A **manifest** and **run report** for traceability
3. Optional scripts to **validate**, **collect/aggregate**, and **plot** thesis-quality figures

---

## 1) Repository layout

```

ter-sim/
├─ ns3_src/                  # Sources synced into ns-3 scratch/
│  ├─ scenario_tcp_dl.cc     # TCP downlink scenario
│  ├─ scenario_tcp_ul.cc     # TCP uplink scenario
│  ├─ scenario_udp.cc        # UDP offered-load scenario
│  ├─ ter_calibration.cc     # RSSI calibration tool (optional run)
│  ├─ wifi_config.h          # Common CLI + factor-level configuration (band-agnostic)
│  ├─ wifi_topology.h        # Topology builder + app installers
│  ├─ wifi_logging.h         # CSV KPI logger + RSSI/probe aggregation
│  ├─ wifi_rssi.h            # MonitorSnifferRx trace connector (passive RSSI)
│  ├─ wifi_profile_common.h  # Shared profile params + sanitization helpers
│  ├─ wifi_profile_24g.h     # 2.4 GHz Wi-Fi profile
│  ├─ wifi_profile_5g.h      # 5 GHz Wi-Fi profile
│  └─ wifi_profile_6g.h      # 6 GHz Wi-Fi profile
│
├─ scripts/
│  ├─ run_batch.py           # Batch matrix runner (parallel execution)
│  ├─ validate_raw.py        # Deep validation of raw CSVs (optional but recommended)
│  ├─ aggregate.py           # Collect raw CSVs into thesis-ready tables (if present)
│  └─ plot_results.py        # Generate thesis-quality plots (if present)
│
├─ results/
│  ├─ raw/                   # Raw time series CSV outputs (per run) + manifest.csv
│  ├─ collected/             # Aggregated/collected CSV outputs (optional)
│  └─ plots_thesis/          # Final plots (optional)
│
├─ logs/
│  ├─ run_*.log              # Master run logs
│  ├─ build_*.log            # ns-3 build logs
│  ├─ batch_detail_*.log     # Detailed per-job logs
│  └─ run_report.md          # Summary report of batch run
│
└─ run.sh                    # End-to-end runner: sync → build → batch → validate

````

---

## 2) Requirements and environment

### Required software
- **ns-3.46** built from source (CMake/Ninja-based build, using `./ns3`)
- **Python 3** for batch execution and post-processing scripts
- Python packages (depending on scripts you run):
  - `pandas`, `numpy`
  - plotting: `matplotlib` (and optionally `seaborn` if used by your plot script)

### Expected ns-3 location
By default, `run.sh` assumes:
- `NS3_DIR=/home/lord/ns-3-dev`

You can override it:
```bash
export NS3_DIR=/path/to/ns-3-dev
````

---

## 3) Simulation model and scenarios (high level)

### Topology contract

All scenarios use the same baseline topology:

* **2 nodes:** `[0]=AP`, `[1]=STA`
* Fixed position mobility model:

  * AP at (0,0,0)
  * STA at (distance_m,0,0), where `distance_m` is derived from:

    * `--distance=near|mid|far` or
    * `--distanceMeters=<meters>` override

### Channel model

* **YansWifiChannel** with:

  * Constant speed propagation delay
  * LogDistancePropagationLossModel using `--lossExp`

### Band profiles

Band-specific parameters (standard, channel settings, etc.) are applied via:

* `wifi_profile_24g.h`
* `wifi_profile_5g.h`
* `wifi_profile_6g.h`

### Traffic scenarios

* **tcp_dl**: BulkSend AP → PacketSink STA
* **tcp_ul**: BulkSend STA → PacketSink AP
* **udp**: OnOff AP → PacketSink STA with `--offeredLoad` Mbps

### KPI logging

A shared CSV logger writes **periodic snapshots** from FlowMonitor, plus:

* **Passive RSSI** via `MonitorSnifferRx` (AP and STA)
* Optional **probe RTT percentiles** via a lightweight UDP echo probe controlled by environment variables

> Note: the CSV column `rtt_ms` represents **FlowMonitor mean one-way delay** (legacy column name) and is not TCP RTT.

---

## 4) Running the full workflow

### One command end-to-end

From the repository root:

```bash
./run.sh
```

This performs:

1. Cleans old outputs under `results/raw/` and some logs
2. Syncs `ns3_src/*` into `NS3_DIR/scratch/`
3. Builds ns-3 (`./ns3 build`)
4. Runs the batch matrix (`scripts/run_batch.py`)
5. Runs optional integrity validation if `scripts/validate_raw.py` exists

Outputs are written to:

* Raw CSVs: `results/raw/*.csv`
* Manifest: `results/raw/manifest.csv`
* Run report: `logs/run_report.md`
* Logs: `logs/run_*.log`, `logs/build_*.log`, `logs/batch_detail_*.log`

---

## 5) Batch matrix definition (default)

By default (`TER_SIM_STAGE3=0` and `TER_SIM_STAGE4=0`), the batch runner executes:

* Bands: `2.4`, `5`, `6`
* Distances: `near`, `mid`, `far`
* Seeds: `1`, `2`, `3`
* Scenarios:

  * `tcp_dl`
  * `tcp_ul`
  * `udp` with offered loads `[10, 20, 30, 40, 50]` Mbps

Distance override used by the batch script (example contract):

* near: 3 m
* mid: 15 m
* far: 50 m

Each run produces one CSV file named by `run_id`:

* TCP: `tcp_dl_band{band}_dist{dist}_seed{seed}.csv`
* UDP: `udp_band{band}_dist{dist}_seed{seed}_load{load}.csv`

---

## 6) Useful “stage” modes for fast experiments

### Stage 3 (small distance sweep sanity)

```bash
export TER_SIM_STAGE3=1
./run.sh
```

### Stage 4 (UDP load sweep at fixed distance)

```bash
export TER_SIM_STAGE4=1
./run.sh
```

> Only enable one stage flag at a time.

---

## 7) Controlling runtime and parallelism

### Simulation time and warmup

These can be overridden for the batch runner:

```bash
export TER_SIM_SIM_TIME=60
export TER_SIM_WARMUP=10
```

### Parallel execution

Default: ~70% of CPU cores. Override:

```bash
export TER_SIM_CPU_RATIO=0.50
```

---

## 8) Optional probe RTT (environment variables)

Scenario binaries implement a lightweight UDP echo probe to produce additional RTT percentiles.
Defaults: **enabled**.

Disable:

```bash
export TER_SIM_PROBE=0
```

Tune probe:

```bash
export TER_SIM_PROBE_PORT=9000
export TER_SIM_PROBE_INTERVAL_MS=100
export TER_SIM_PROBE_SIZE_BYTES=32
```

Probe samples are aggregated per logging interval and written into:

* `probe_rtt_samples`
* `probe_rtt_p50_ms`, `probe_rtt_p95_ms`, `probe_rtt_p99_ms`

---

## 9) Validating raw outputs

If present, `scripts/validate_raw.py` performs deep checks:

* schema presence
* run_id consistency with file names
* monotonic time_s
* optional expected row count

Run manually:

```bash
python3 scripts/validate_raw.py --strict-rowcount
```

---

## 10) Aggregation and plotting (optional)

If your repository includes collection and plotting scripts:

### Aggregate/collect raw runs into thesis-friendly tables

```bash
python3 scripts/aggregate.py
```

Typical outputs:

* `results/collected/tidy_timeseries.csv`
* `results/collected/steady_state_summary.csv`
* `results/collected/group_summary.csv`
* `results/collected/schema_report.md`

### Generate thesis figures

```bash
python3 scripts/plot_results.py
```

Outputs:

* `results/plots_thesis/steady/`
* `results/plots_thesis/heatmaps/`
* `results/plots_thesis/udp_load/`
* `results/plots_thesis/timeseries/`

---

## 11) Reproducibility notes (thesis-facing)

* **Randomness control**: `wifi_config.h` sets a fixed global seed and varies the run number via `--seed`.
* **Traceability**: each output file name encodes the full factor point via `run_id`.
* **Consistent schema**: the CSV logger writes a stable header, enabling automated post-processing.
* **Band separation**: band-specific PHY/MAC standard/channel settings live in profile headers.

---

## 12) Troubleshooting

### Build issues

Check:

* `logs/build_*.log`
* Ensure `NS3_DIR` points to the correct ns-3.46 tree and `scratch/` exists.

### No CSV produced / FAIL in manifest

Check:

* `logs/batch_detail_*.log` (stderr tail captured per run)
* `results/raw/manifest.csv` for return codes and error summaries

### Signature mismatch for RSSI trace

This project targets ns-3.46 callback signature for `MonitorSnifferRx`.
If you upgrade ns-3, verify the trace signature and update bindings accordingly.

---

## 13) Citation / attribution

This simulation package is part of the thesis experimental methodology and is designed to:

* reproduce trends observed in real testbed measurements
* produce time-series and steady-state KPIs suitable for thesis figures and analysis

(If needed, add here the thesis title, supervisor names, laboratory, and date.)

```