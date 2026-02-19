#!/usr/bin/env python3
from __future__ import annotations

import csv
import os
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path

# ============================================================
# Paths (auto-detect project root from this script location)
#   scripts/run_batch.py  -> project root = scripts/..
# ============================================================
SCRIPT_DIR = Path(__file__).resolve().parent
PROJECT_DIR = Path(os.getenv("TER_SIM_PROJECT_DIR", str(SCRIPT_DIR.parent))).resolve()

# ns-3 root: env override or default
NS3_DIR = Path(os.getenv("TER_SIM_NS3_DIR", "/home/lord/ns-3-dev")).resolve()

RAW_DIR = PROJECT_DIR / "results" / "raw"
LOG_DIR = PROJECT_DIR / "logs"

MANIFEST_PATH = RAW_DIR / "manifest.csv"
RUN_REPORT_PATH = LOG_DIR / "run_report.md"
DETAIL_LOG_PATH = LOG_DIR / f"batch_detail_{datetime.now(UTC).strftime('%Y%m%d_%H%M%S')}.log"

# ============================================================
# Time knobs (shared) - env override for convenience
# ============================================================
SIM_TIME = int(os.getenv("TER_SIM_SIM_TIME", "60"))
WARMUP = float(os.getenv("TER_SIM_WARMUP", "10"))

# ============================================================
# Stage switches (environment variables)
#   - TER_SIM_STAGE3=1 : small batch for distance sweep sanity (tcp_dl only)
#   - TER_SIM_STAGE4=1 : UDP load sweep at fixed distance (far) to approach saturation
# Default (no env): full batch matrix
# ============================================================
STAGE3_ONLY = os.getenv("TER_SIM_STAGE3", "0") == "1"
STAGE4_ONLY = os.getenv("TER_SIM_STAGE4", "0") == "1"

if STAGE3_ONLY and STAGE4_ONLY:
    raise SystemExit("Set only one of TER_SIM_STAGE3=1 or TER_SIM_STAGE4=1 (not both).")

# ============================================================
# Experiment matrix (selected by stage)
# IMPORTANT: keep DISTANCE_METERS consistent with your pipeline
# ============================================================
if STAGE3_ONLY:
    # Stage 3: only tcp_dl, band 2.4, distance sweep, seed=1
    BANDS = ["2.4"]
    DISTANCES = ["near", "mid", "far"]
    DISTANCE_METERS = {"near": 3.0, "mid": 15.0, "far": 50.0}
    SEEDS = [1]
    UDP_LOADS = [20]  # irrelevant here
    SCENARIOS = [("tcp_dl", "scratch/ter_tcp_dl")]

elif STAGE4_ONLY:
    # Stage 4: only udp, one band, fixed far, seed=1, load sweep
    BANDS = ["2.4"]
    DISTANCES = ["far"]
    DISTANCE_METERS = {"near": 3.0, "mid": 15.0, "far": 50.0}
    SEEDS = [1]
    UDP_LOADS = [10, 20, 50, 100, 150, 200, 300]
    SCENARIOS = [("udp", "scratch/ter_udp")]

else:
    # Default: full batch
    BANDS = ["2.4", "5", "6"]
    DISTANCES = ["near", "mid", "far"]
    DISTANCE_METERS = {"near": 3.0, "mid": 15.0, "far": 50.0}
    SEEDS = [1, 2, 3]
    UDP_LOADS = [10, 20, 30, 40, 50]
    SCENARIOS = [
        ("tcp_dl", "scratch/ter_tcp_dl"),
        ("tcp_ul", "scratch/ter_tcp_ul"),
        ("udp", "scratch/ter_udp"),
    ]

# ============================================================
# Parallelism
# ============================================================
CPU_RATIO = float(os.getenv("TER_SIM_CPU_RATIO", "0.70"))
CPU_TOTAL = os.cpu_count() or 4
WORKERS = max(1, int(CPU_TOTAL * CPU_RATIO))

# ============================================================
# CSV schema validation (flexible / backward compatible)
# ============================================================
REQUIRED_COLUMNS = {
    "time_s",
    "throughput_mbps",
    "jitter_ms",
    "tx_packets",
    "rx_packets",
    "scenario",
    "band_ghz",
    "distance",
    "seed",
    "offered_load_mbps",
    "run_id",
}
DELAY_COLUMNS = {"rtt_ms", "delay_ms"}              # accept either
LOSS_COLUMNS = {"loss_pct", "loss_flowmon_pct"}     # accept either


@dataclass(frozen=True)
class Job:
    scenario: str
    target: str
    band: str
    distance: str
    seed: int
    offered_load: float | None
    output_csv: Path
    run_id: str


def ensure_dirs() -> None:
    RAW_DIR.mkdir(parents=True, exist_ok=True)
    LOG_DIR.mkdir(parents=True, exist_ok=True)


def print_progress_inline(done: int, total: int, label: str) -> None:
    width = 24
    ratio = (done / total) if total > 0 else 1.0
    fill = int(width * ratio)
    bar = "#" * fill + "-" * (width - fill)
    pct = ratio * 100.0
    print(f"\r[{bar}] {done}/{total} ({pct:5.1f} %) {label}", end="", flush=True)


def build_jobs_for_scenario(scenario: str, target: str) -> list[Job]:
    jobs: list[Job] = []

    for band in BANDS:
        for dist in DISTANCES:
            for seed in SEEDS:
                if scenario in ("tcp_dl", "tcp_ul"):
                    run_id = f"{scenario}_band{band}_dist{dist}_seed{seed}"
                    out = RAW_DIR / f"{run_id}.csv"
                    jobs.append(Job(scenario, target, band, dist, seed, None, out, run_id))
                else:
                    for load in UDP_LOADS:
                        run_id = f"{scenario}_band{band}_dist{dist}_seed{seed}_load{load}"
                        out = RAW_DIR / f"{run_id}.csv"
                        jobs.append(Job(scenario, target, band, dist, seed, float(load), out, run_id))

    return jobs


def run_one(job: Job) -> dict:
    dist_m = DISTANCE_METERS[job.distance]

    run_args = (
        f"{job.target} "
        f"--band={job.band} --distance={job.distance} --distanceMeters={dist_m} "
        f"--seed={job.seed} --simTime={SIM_TIME} --warmup={WARMUP} "
    )
    if job.offered_load is not None:
        run_args += f"--offeredLoad={job.offered_load} "
    run_args += f"--outputCsv={job.output_csv}"

    cmd = ["./ns3", "run", "--no-build", run_args]

    ts0 = time.time()
    p = subprocess.run(cmd, cwd=NS3_DIR, text=True, capture_output=True)
    elapsed = time.time() - ts0

    csv_exists = job.output_csv.exists()
    csv_nonempty = csv_exists and job.output_csv.stat().st_size > 0
    ok = (p.returncode == 0 and csv_nonempty)

    err = (p.stderr or "").strip()

    return {
        "timestamp_utc": datetime.now(UTC).isoformat(timespec="seconds"),
        "run_id": job.run_id,
        "scenario": job.scenario,
        "band_ghz": job.band,
        "distance": job.distance,
        "distance_m": dist_m,
        "seed": job.seed,
        "offered_load_mbps": "" if job.offered_load is None else job.offered_load,
        "sim_time_s": SIM_TIME,
        "warmup_s": WARMUP,
        "status": "OK" if ok else "FAIL",
        "return_code": p.returncode,
        "output_csv": str(job.output_csv),
        "elapsed_s": round(elapsed, 3),
        "stderr_tail": err[-600:],
    }


def validate_header(path: Path) -> tuple[bool, str]:
    try:
        with path.open("r", newline="") as f:
            r = csv.reader(f)
            hdr = next(r, [])

        if not hdr:
            return False, "Empty CSV header"

        hdr_set = set(hdr)

        if not (hdr_set & LOSS_COLUMNS):
            return False, f"Missing loss column. Need one of {sorted(LOSS_COLUMNS)}; got={hdr}"

        if not (hdr_set & DELAY_COLUMNS):
            return False, f"Missing delay column. Need one of {sorted(DELAY_COLUMNS)}; got={hdr}"

        missing = sorted(REQUIRED_COLUMNS - hdr_set)
        if missing:
            return False, f"Missing required columns: {missing}; got={hdr}"

        if hdr[0] != "time_s":
            return False, f"First column should be 'time_s'; got '{hdr[0]}'"

        return True, ""
    except Exception as e:
        return False, str(e)


def write_manifest(rows: list[dict]) -> None:
    fields = [
        "timestamp_utc",
        "run_id",
        "scenario",
        "band_ghz",
        "distance",
        "distance_m",
        "seed",
        "offered_load_mbps",
        "sim_time_s",
        "warmup_s",
        "status",
        "return_code",
        "output_csv",
        "elapsed_s",
        "stderr_tail",
    ]
    with MANIFEST_PATH.open("w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=fields)
        w.writeheader()
        for r in rows:
            w.writerow(r)


def write_report(total: int, ok_count: int, fail_count: int) -> None:
    with RUN_REPORT_PATH.open("w", encoding="utf-8") as f:
        f.write("# Run report\n\n")
        f.write(f"- Project: `{PROJECT_DIR}`\n")
        f.write(f"- NS-3: `{NS3_DIR}`\n")
        f.write(f"- Total: {total}\n")
        f.write(f"- OK: {ok_count}\n")
        f.write(f"- FAIL: {fail_count}\n")
        f.write(f"- Manifest: `{MANIFEST_PATH}`\n")
        f.write(f"- Detail: `{DETAIL_LOG_PATH}`\n")


def main() -> None:
    ensure_dirs()

    if not NS3_DIR.exists():
        raise SystemExit(f"NS3_DIR does not exist: {NS3_DIR} (set TER_SIM_NS3_DIR)")

    stage = "FULL"
    if STAGE3_ONLY:
        stage = "STAGE3"
    elif STAGE4_ONLY:
        stage = "STAGE4"

    print("==> Batch runner start")
    print(f"==> Project={PROJECT_DIR}")
    print(f"==> NS3_DIR={NS3_DIR}")
    print(f"==> Mode={stage}")
    print(f"==> CPU total={CPU_TOTAL}, parallel workers={WORKERS} (~{int(CPU_RATIO*100)}%)")
    print(f"==> SIM_TIME={SIM_TIME}s, WARMUP={WARMUP}s")

    # Build check before batch run.
    b = subprocess.run(["./ns3", "build"], cwd=NS3_DIR, text=True, capture_output=True)
    if b.returncode != 0:
        print("==> Build check FAILED")
        print((b.stderr or "")[-1000:])
        raise SystemExit(2)
    print("==> Build check OK")

    all_rows: list[dict] = []
    total_ok = 0
    total_fail = 0

    with DETAIL_LOG_PATH.open("w", encoding="utf-8") as detail:
        for scenario, target in SCENARIOS:
            jobs = build_jobs_for_scenario(scenario, target)
            total = len(jobs)

            done = 0
            ok_count = 0
            fail_count = 0

            print(f"==> {scenario}: total runs = {total}, workers = {WORKERS}")
            print_progress_inline(0, total, scenario)

            with ThreadPoolExecutor(max_workers=WORKERS) as ex:
                futures = [ex.submit(run_one, j) for j in jobs]

                for fut in as_completed(futures):
                    row = fut.result()

                    if row["status"] == "OK":
                        h_ok, h_msg = validate_header(Path(row["output_csv"]))
                        if not h_ok:
                            row["status"] = "FAIL"
                            row["stderr_tail"] = (row["stderr_tail"] + " | " + h_msg).strip()

                    all_rows.append(row)
                    done += 1

                    if row["status"] == "OK":
                        ok_count += 1
                    else:
                        fail_count += 1

                    detail.write(str(row) + "\n")
                    print_progress_inline(done, total, scenario)

            print()
            print(f"==> {scenario} done: OK={ok_count}, FAIL={fail_count}")

            total_ok += ok_count
            total_fail += fail_count

    write_manifest(all_rows)
    write_report(len(all_rows), total_ok, total_fail)

    print("==> Batch finished")
    print(f"Summary: OK={total_ok}, FAIL={total_fail}, TOTAL={len(all_rows)}")
    print(f"Manifest: {MANIFEST_PATH}")
    print(f"Report:   {RUN_REPORT_PATH}")
    print(f"Detail:   {DETAIL_LOG_PATH}")


if __name__ == "__main__":
    main()
