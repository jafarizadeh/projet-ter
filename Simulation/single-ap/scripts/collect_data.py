#!/usr/bin/env python3
# -*- coding: utf-8 -*-

import re
import argparse
from pathlib import Path
import pandas as pd


RUN_DIR_RE = re.compile(
    r"""
    ^
    (?:(?P<ts>\d{8}_\d{6})_)?          # optional timestamp prefix (YYYYMMDD_HHMMSS_)
    (?P<tech>[^_]+)_
    (?P<distance>[^_]+)_
    (?P<scenario>[^_]+)_
    (?P<t>t\d+)_
    p(?P<p>\d+)
    (?:-r(?P<r>\d+))?
    (?:-seed(?P<seed>\d+))?
    -run(?P<run>\d+)
    $
    """,
    re.VERBOSE,
)


def parse_run_dir_name(name: str) -> dict:
    """
    Extract metadata from run directory name.
    Example:
      20260130_232204_2p4g_far_cd_t1_p1-r1-seed1-run1
    """
    m = RUN_DIR_RE.match(name)
    if not m:
        return {}
    d = m.groupdict()
    # normalize some fields
    d["p"] = int(d["p"]) if d.get("p") is not None else None
    d["r"] = int(d["r"]) if d.get("r") is not None else None
    d["seed"] = int(d["seed"]) if d.get("seed") is not None else None
    d["run"] = int(d["run"]) if d.get("run") is not None else None
    return d


def parse_run_meta_txt(run_meta_path: Path) -> dict:
    """
    Parse run_meta.txt if exists. We keep it simple: key=value or key: value lines.
    """
    meta = {}
    if not run_meta_path.exists():
        return meta

    try:
        for line in run_meta_path.read_text(encoding="utf-8", errors="ignore").splitlines():
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            if "=" in line:
                k, v = line.split("=", 1)
            elif ":" in line:
                k, v = line.split(":", 1)
            else:
                continue
            meta[k.strip()] = v.strip()
    except Exception:
        # don't fail whole pipeline for one bad meta file
        return meta

    return meta


def read_csv_safely(path: Path) -> pd.DataFrame | None:
    try:
        return pd.read_csv(path)
    except Exception as e:
        print(f"[WARN] could not read CSV: {path} ({e})")
        return None


def write_concat_csv(dfs: list[pd.DataFrame], out_path: Path):
    if not dfs:
        print(f"[INFO] nothing to write for {out_path.name}")
        return
    out_path.parent.mkdir(parents=True, exist_ok=True)
    df = pd.concat(dfs, ignore_index=True)
    df.to_csv(out_path, index=False)
    print(f"[OK] wrote {out_path}  rows={len(df):,} cols={len(df.columns):,}")


def main():
    ap = argparse.ArgumentParser(description="Collect raw simulation CSVs into consolidated datasets.")
    ap.add_argument("--raw", default="/home/lord/projet-ter/Simulation/single-ap/results/raw",
                    help="Path to raw results directory")
    ap.add_argument("--out", default="/home/lord/projet-ter/Simulation/single-ap/results/data",
                    help="Path to output data directory")
    ap.add_argument("--include-run-meta", action="store_true",
                    help="Also parse run_meta.txt and add its keys as columns (can add many columns)")
    ap.add_argument("--no-recursive", action="store_true",
                    help="Only scan direct children (not recommended).")
    args = ap.parse_args()

    raw_root = Path(args.raw).expanduser().resolve()
    out_root = Path(args.out).expanduser().resolve()
    out_root.mkdir(parents=True, exist_ok=True)

    if not raw_root.exists():
        raise SystemExit(f"[ERROR] raw dir does not exist: {raw_root}")

    # Collectors
    kpis_dfs = []
    flows_dfs = []
    series_dfs = []
    rtt_samples_dfs = []
    rtt_summary_dfs = []
    runs_index_rows = []

    # Find candidate run directories: ones that contain at least one known file
    patterns = ["kpis.csv", "flows.csv", "series.csv", "rtt_samples.csv", "rtt_summary.csv", "run_meta.txt"]
    if args.no_recursive:
        candidates = [p for p in raw_root.iterdir() if p.is_dir()]
    else:
        # scan for csvs then get parent dirs
        parents = set()
        for pat in patterns:
            for f in raw_root.rglob(pat):
                if f.is_file():
                    parents.add(f.parent)
        candidates = sorted(parents)

    print(f"[INFO] raw_root={raw_root}")
    print(f"[INFO] out_root={out_root}")
    print(f"[INFO] found {len(candidates)} candidate run folders")

    for run_dir in candidates:
        # extract info from path + folder name
        meta_from_name = parse_run_dir_name(run_dir.name)

        # if name doesn't match, try infer some from hierarchy (tech/distance/scenario/tX)
        # expected hierarchy: raw/TECH/DIST/SCENARIO/tX/RUNFOLDER
        parts = run_dir.relative_to(raw_root).parts
        inferred = {}
        if len(parts) >= 5:
            inferred["tech"] = parts[0]
            inferred["distance"] = parts[1]
            inferred["scenario"] = parts[2]
            inferred["t"] = parts[3]

        meta = {**inferred, **meta_from_name}

        # attach stable identifiers
        meta["run_dir"] = str(run_dir)
        meta["run_folder"] = run_dir.name

        # run_meta parsing optional
        run_meta_path = run_dir / "run_meta.txt"
        run_meta_kv = parse_run_meta_txt(run_meta_path) if args.include_run_meta else {}

        # index row
        idx_row = dict(meta)
        idx_row["has_kpis"] = (run_dir / "kpis.csv").exists()
        idx_row["has_flows"] = (run_dir / "flows.csv").exists()
        idx_row["has_series"] = (run_dir / "series.csv").exists()
        idx_row["has_rtt_samples"] = (run_dir / "rtt_samples.csv").exists()
        idx_row["has_rtt_summary"] = (run_dir / "rtt_summary.csv").exists()
        runs_index_rows.append({**idx_row, **(run_meta_kv if args.include_run_meta else {})})

        def add_meta_cols(df: pd.DataFrame) -> pd.DataFrame:
            for k, v in meta.items():
                df[k] = v
            if args.include_run_meta:
                for k, v in run_meta_kv.items():
                    # avoid overwriting existing columns unless you want to
                    if k not in df.columns:
                        df[k] = v
            return df

        # Read each known CSV if exists
        kpis_path = run_dir / "kpis.csv"
        if kpis_path.exists():
            df = read_csv_safely(kpis_path)
            if df is not None:
                kpis_dfs.append(add_meta_cols(df))

        flows_path = run_dir / "flows.csv"
        if flows_path.exists():
            df = read_csv_safely(flows_path)
            if df is not None:
                flows_dfs.append(add_meta_cols(df))

        series_path = run_dir / "series.csv"
        if series_path.exists():
            df = read_csv_safely(series_path)
            if df is not None:
                series_dfs.append(add_meta_cols(df))

        rtt_samples_path = run_dir / "rtt_samples.csv"
        if rtt_samples_path.exists():
            df = read_csv_safely(rtt_samples_path)
            if df is not None:
                rtt_samples_dfs.append(add_meta_cols(df))

        rtt_summary_path = run_dir / "rtt_summary.csv"
        if rtt_summary_path.exists():
            df = read_csv_safely(rtt_summary_path)
            if df is not None:
                rtt_summary_dfs.append(add_meta_cols(df))

    # Write outputs
    write_concat_csv(kpis_dfs, out_root / "kpis_all.csv")
    write_concat_csv(flows_dfs, out_root / "flows_all.csv")
    write_concat_csv(series_dfs, out_root / "series_all.csv")
    write_concat_csv(rtt_samples_dfs, out_root / "rtt_samples_all.csv")
    write_concat_csv(rtt_summary_dfs, out_root / "rtt_summary_all.csv")

    # runs index
    if runs_index_rows:
        idx_df = pd.DataFrame(runs_index_rows)
        idx_df.to_csv(out_root / "runs_index.csv", index=False)
        print(f"[OK] wrote {out_root / 'runs_index.csv'}  rows={len(idx_df):,} cols={len(idx_df.columns):,}")

    print("[DONE]")


if __name__ == "__main__":
    main()
