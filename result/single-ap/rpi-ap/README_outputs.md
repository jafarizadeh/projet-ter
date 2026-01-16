# Derived outputs

This folder contains reproducible KPI tables extracted from raw measurements.

## Core (run-level)
- runs_summary.csv
  - One row per run. Use for scatter/box/violin plots per band/point.
- scenario_summary.csv
  - Aggregated (median/q1/q3) per band/point (WARN excluded by default).
- qc_report.csv
  - Missingness + WARN ratios.
- manifest.json
  - Parameters + output paths.

## Plot inputs (tidy/long)
Folder: plot_inputs/
- kpi_long.csv
  - Run-level tidy table: (metric, value, unit) + identifiers.
- scenario_long.csv
  - Scenario-level tidy table: (metric, stat, value) for errorbars/IQR.

## UDP sweep
Folder: udp/
- udp_sweep_samples.csv
  - One row per UDP offered rate file. Use for capacity/loss/jitter curves.

## Stability / T8
Folder: stability/
- run_level_summary.csv
  - One row per STAB run (baseline RTT + chunk validity counts).
- chunks_summary.csv
  - One row per chunk. Ideal for time-series plots.
- chunks_qc_report.csv
  - QC summary per run_id.
- chunks_long.csv
  - Chunk-level tidy table for quick plotting.
