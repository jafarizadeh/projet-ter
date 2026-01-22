# Derived outputs (extractor stage)

This folder contains analysis-ready tables extracted from raw run directories.

## Core
- runs_master.csv
  - One row per run (wide, rich). Includes qc_status and qc_approved.
- runs_kpi.csv
  - Compact run-level KPI subset.
- scenario_summary.csv
  - Aggregated median/q1/q3 per band/point (single runs).
- qc_report.csv
  - Missingness + WARN ratios per band/point.
- manifest.json
  - Provenance, parameters, and output paths.

## Plot inputs (tidy/long)
Folder: plot_inputs/
- kpi_long.csv
- scenario_long.csv

## UDP sweep
Folder: udp/
- udp_sweep_samples.csv

## Stability
Folder: stability/
- run_level_summary.csv
- chunks_master.csv
- chunks_long.csv
- chunks_qc_report.csv

## Asset index (optional)
- assets_index.csv
