#!/usr/bin/env python3
# -*- coding: utf-8 -*-

import argparse
import os
import re
from pathlib import Path
import pandas as pd
import numpy as np
import matplotlib.pyplot as plt

# ---------- Helpers: parsing ----------

RUN_RE = re.compile(
    r"""^(?:(\d{8}_\d{6})_)?   # optional timestamp
        (?P<band>2p4g|5g|6g)_
        (?P<placement>near|mid|far)_
        (?P<lemma>.+?)        # usually 'cd'
        _(?P<exp_id>t\d+)
        (?:_(?P<pblob>p\d+[^_]*) )?  # p1-r1-seed1-run1 ...
        $""",
    re.VERBOSE
)

P_RE = re.compile(r"\bp(?P<p>\d+)\b")

def parse_run_folder_name(run_name: str) -> dict:
    """
    Extract band/placement/exp_id and p-index from folder basename.
    Example:
      20260130_211604_5g_mid_cd_t1_p1-r1-seed1-run1
    """
    m = RUN_RE.match(run_name)
    if not m:
        # fallback: try partial heuristics
        band = None
        placement = None
        exp_id = None
        p_idx = None

        for b in ["2p4g", "5g", "6g"]:
            if f"_{b}_" in f"_{run_name}_":
                band = b
                break
        for pl in ["near", "mid", "far"]:
            if f"_{pl}_" in f"_{run_name}_":
                placement = pl
                break
        mm = re.search(r"\b(t\d+)\b", run_name)
        exp_id = mm.group(1) if mm else None
        pm = P_RE.search(run_name)
        p_idx = int(pm.group("p")) if pm else None

        return dict(run_id=run_name, band=band, placement=placement, exp_id=exp_id, p_idx=p_idx)

    d = m.groupdict()
    pblob = d.get("pblob") or ""
    pm = P_RE.search(pblob) or P_RE.search(run_name)
    p_idx = int(pm.group("p")) if pm else None

    return dict(
        run_id=run_name,
        band=d.get("band"),
        placement=d.get("placement"),
        exp_id=d.get("exp_id"),
        p_idx=p_idx,
    )

def parse_run_meta(meta_path: Path) -> dict:
    """
    Very tolerant key:value parser.
    Will try to extract offered load if available.
    """
    out = {}
    if not meta_path.exists():
        return out

    for line in meta_path.read_text(errors="ignore").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        # accept "k=v" or "k: v"
        if "=" in line:
            k, v = line.split("=", 1)
        elif ":" in line:
            k, v = line.split(":", 1)
        else:
            continue
        k = k.strip().lower()
        v = v.strip()
        out[k] = v

    # try numeric fields
    def to_float(x):
        try:
            return float(str(x).strip())
        except Exception:
            return None

    # common guesses
    for key in ["offered_load", "load", "udp_offered_mbps", "udp_rate_mbps", "target_rate_mbps", "rate_mbps"]:
        if key in out:
            val = to_float(out[key])
            if val is not None:
                out["offered_load_val"] = val
                break

    return out

def find_run_dirs(raw_root: Path):
    """
    Expect structure like:
      raw_root/<band>_<placement>/t1/<run_folder>/flows.csv
    but we won't assume exact. We'll just search for folders that contain flows.csv/kpis.csv.
    """
    for flows_path in raw_root.rglob("flows.csv"):
        run_dir = flows_path.parent
        # ignore logs folder
        if run_dir.name == "logs":
            continue
        yield run_dir

# ---------- Load raw into DataFrames ----------

def read_csv_if_exists(path: Path) -> pd.DataFrame | None:
    if not path.exists():
        return None
    try:
        return pd.read_csv(path)
    except Exception as e:
        print(f"[WARN] failed reading {path}: {e}")
        return None

def load_raw(raw_root: Path) -> dict[str, pd.DataFrame]:
    flows_rows = []
    kpis_rows = []
    series_rows = []
    rtt_samp_rows = []
    rtt_sum_rows = []

    run_dirs = list(find_run_dirs(raw_root))
    print(f"[INFO] found run_dirs={len(run_dirs)} under {raw_root}")

    for run_dir in run_dirs:
        run_name = run_dir.name
        meta = parse_run_folder_name(run_name)
        meta["run_dir"] = str(run_dir)

        run_meta = parse_run_meta(run_dir / "run_meta.txt")
        # prefer offered_load from meta file if present
        offered_load_val = run_meta.get("offered_load_val", None)

        meta["offered_load"] = offered_load_val if offered_load_val is not None else meta.get("p_idx", None)

        # Read files
        df_flows = read_csv_if_exists(run_dir / "flows.csv")
        if df_flows is not None and len(df_flows):
            # IMPORTANT: override/ignore internal run_id if inconsistent
            df_flows["run_id"] = run_name
            for k, v in meta.items():
                df_flows[k] = v
            flows_rows.append(df_flows)

        df_kpis = read_csv_if_exists(run_dir / "kpis.csv")
        if df_kpis is not None and len(df_kpis):
            df_kpis["run_id"] = run_name
            for k, v in meta.items():
                df_kpis[k] = v
            kpis_rows.append(df_kpis)

        df_series = read_csv_if_exists(run_dir / "series.csv")
        if df_series is not None and len(df_series):
            df_series["run_id"] = run_name
            for k, v in meta.items():
                df_series[k] = v
            series_rows.append(df_series)

        df_rs = read_csv_if_exists(run_dir / "rtt_samples.csv")
        if df_rs is not None and len(df_rs):
            df_rs["run_id"] = run_name
            for k, v in meta.items():
                df_rs[k] = v
            rtt_samp_rows.append(df_rs)

        df_rsum = read_csv_if_exists(run_dir / "rtt_summary.csv")
        if df_rsum is not None and len(df_rsum):
            df_rsum["run_id"] = run_name
            for k, v in meta.items():
                df_rsum[k] = v
            rtt_sum_rows.append(df_rsum)

    out = {}
    out["flows"] = pd.concat(flows_rows, ignore_index=True) if flows_rows else pd.DataFrame()
    out["kpis"] = pd.concat(kpis_rows, ignore_index=True) if kpis_rows else pd.DataFrame()
    out["series"] = pd.concat(series_rows, ignore_index=True) if series_rows else pd.DataFrame()
    out["rtt_samples"] = pd.concat(rtt_samp_rows, ignore_index=True) if rtt_samp_rows else pd.DataFrame()
    out["rtt_summary"] = pd.concat(rtt_sum_rows, ignore_index=True) if rtt_sum_rows else pd.DataFrame()

    print("[INFO] loaded:",
          {k: (len(v), list(v.columns)[:6]) for k, v in out.items()})
    return out

# ---------- Plot utilities ----------

def ecdf(x: np.ndarray):
    x = np.asarray(x)
    x = x[np.isfinite(x)]
    if len(x) == 0:
        return np.array([]), np.array([])
    xs = np.sort(x)
    ys = np.arange(1, len(xs) + 1) / len(xs)
    return xs, ys

def ensure_dir(p: Path):
    p.mkdir(parents=True, exist_ok=True)

# ---------- Figures (examples aligned with your Chapter 4 list) ----------

BANDS_ORDER = ["2p4g", "5g", "6g"]
BAND_LABEL = {"2p4g": "2.4 GHz", "5g": "5 GHz", "6g": "6 GHz"}
PLACEMENTS_ORDER = ["near", "mid", "far"]

def figure_icmp_rtt_cdf(rtt_samples: pd.DataFrame, placement: str, out_path: Path):
    """
    baseline vs under_load should be distinguishable by exp_id (e.g., t4/t5)
    You may adapt filter below to your real baseline/load test ids.
    """
    if rtt_samples.empty:
        print(f"[WARN] rtt_samples empty; skip {out_path.name}")
        return

    # Heuristic: choose two groups by exp_id:
    # - baseline: t4
    # - under_load: t5
    # Adjust to your experiment design.
    baseline_ids = {"t4"}
    under_ids = {"t5"}

    dfp = rtt_samples[rtt_samples["placement"] == placement].copy()
    if dfp.empty:
        print(f"[WARN] no rtt_samples for placement={placement}")
        return

    plt.figure(figsize=(10, 5.5))
    for band in BANDS_ORDER:
        for tag, exps in [("baseline", baseline_ids), ("under_load", under_ids)]:
            d = dfp[(dfp["band"] == band) & (dfp["exp_id"].isin(exps))]
            # find RTT column name
            rtt_col = None
            for c in ["rtt_ms", "rtt", "rtt_ms_avg", "icmp_rtt_ms"]:
                if c in d.columns:
                    rtt_col = c
                    break
            if rtt_col is None:
                # try numeric columns containing 'rtt'
                cand = [c for c in d.columns if "rtt" in c.lower()]
                rtt_col = cand[0] if cand else None
            if rtt_col is None or d.empty:
                continue

            xs, ys = ecdf(d[rtt_col].to_numpy())
            if len(xs) == 0:
                continue
            plt.step(xs, ys, where="post", label=f"{BAND_LABEL[band]} | {tag}")

    plt.grid(True, alpha=0.3)
    plt.xlabel("RTT (ms)")
    plt.ylabel("Empirical CDF")
    plt.title(f"ICMP RTT CDF ({placement}) baseline vs under-load")
    plt.legend(loc="lower right", frameon=False)
    plt.tight_layout()
    plt.savefig(out_path, dpi=150)
    plt.close()
    print(f"[OK] wrote {out_path}")

def figure_udp_vs_load(flows: pd.DataFrame, placement: str, out_thr: Path, out_loss: Path | None = None, out_jitter: Path | None = None):
    """
    Uses flows.csv fields: protocol(17), goodput_mbps, lost_packets, tx_packets, mean_jitter_ms.
    offered_load is taken from run_meta if available, else p_idx.
    """
    if flows.empty:
        print(f"[WARN] flows empty; skip UDP plots for {placement}")
        return

    df = flows[(flows["placement"] == placement) & (flows["protocol"] == 17)].copy()
    if df.empty:
        print(f"[WARN] no UDP flows for placement={placement}")
        return

    # ensure offered_load numeric
    df["offered_load"] = pd.to_numeric(df["offered_load"], errors="coerce")
    df = df[np.isfinite(df["offered_load"])]

    # Achieved throughput vs offered load
    plt.figure(figsize=(10, 5.5))
    for band in BANDS_ORDER:
        d = df[df["band"] == band].copy()
        if d.empty:
            continue
        # aggregate by offered_load across runs
        g = d.groupby("offered_load")["goodput_mbps"].agg(["mean", "count"]).reset_index().sort_values("offered_load")
        plt.plot(g["offered_load"], g["mean"], marker="o", label=BAND_LABEL[band])
    plt.grid(True, alpha=0.3)
    plt.xlabel("Offered load (p)")
    plt.ylabel("Achieved goodput (Mbps)")
    plt.title(f"UDP achieved goodput vs offered load ({placement})")
    plt.legend(title="Band", frameon=False)
    plt.tight_layout()
    plt.savefig(out_thr, dpi=150)
    plt.close()
    print(f"[OK] wrote {out_thr}")

    # Loss vs load (optional)
    if out_loss is not None:
        plt.figure(figsize=(10, 5.5))
        for band in BANDS_ORDER:
            d = df[df["band"] == band].copy()
            if d.empty:
                continue
            d["loss_pct"] = np.where(
                d["tx_packets"] > 0,
                100.0 * (d["lost_packets"] / d["tx_packets"]),
                np.nan
            )
            g = d.groupby("offered_load")["loss_pct"].mean().reset_index().sort_values("offered_load")
            plt.plot(g["offered_load"], g["loss_pct"], marker="o", label=BAND_LABEL[band])
        plt.grid(True, alpha=0.3)
        plt.xlabel("Offered load (p)")
        plt.ylabel("Packet loss (%)")
        plt.title(f"UDP packet loss vs offered load ({placement})")
        plt.legend(title="Band", frameon=False)
        plt.tight_layout()
        plt.savefig(out_loss, dpi=150)
        plt.close()
        print(f"[OK] wrote {out_loss}")

    # Jitter vs load (optional)
    if out_jitter is not None:
        plt.figure(figsize=(10, 5.5))
        for band in BANDS_ORDER:
            d = df[df["band"] == band].copy()
            if d.empty or "mean_jitter_ms" not in d.columns:
                continue
            g = d.groupby("offered_load")["mean_jitter_ms"].mean().reset_index().sort_values("offered_load")
            plt.plot(g["offered_load"], g["mean_jitter_ms"], marker="o", label=BAND_LABEL[band])
        plt.grid(True, alpha=0.3)
        plt.xlabel("Offered load (p)")
        plt.ylabel("Mean jitter (ms)")
        plt.title(f"UDP jitter vs offered load ({placement})")
        plt.legend(title="Band", frameon=False)
        plt.tight_layout()
        plt.savefig(out_jitter, dpi=150)
        plt.close()
        print(f"[OK] wrote {out_jitter}")

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--raw-root", default="/home/lord/projet-ter/Simulation/single-ap/results/raw", help="path to raw results")
    ap.add_argument("--plots-root", default="/home/lord/projet-ter/Simulation/single-ap/results/plots", help="output plots dir")
    args = ap.parse_args()

    raw_root = Path(args.raw_root)
    plots_root = Path(args.plots_root)
    ensure_dir(plots_root)

    data = load_raw(raw_root)
    flows = data["flows"]
    rtt_samples = data["rtt_samples"]

    # Figures 4.3-4.5 (ICMP CDF)
    figure_icmp_rtt_cdf(rtt_samples, "near", plots_root / "fig4_3_icmp_rtt_cdf_near.png")
    figure_icmp_rtt_cdf(rtt_samples, "mid",  plots_root / "fig4_4_icmp_rtt_cdf_mid.png")
    figure_icmp_rtt_cdf(rtt_samples, "far",  plots_root / "fig4_5_icmp_rtt_cdf_far.png")

    # Figures 4.6-4.8 (UDP achieved vs load)
    figure_udp_vs_load(flows, "near",
                       plots_root / "fig4_6_udp_thr_vs_load_near.png",
                       out_loss=plots_root / "fig4_9_udp_loss_vs_load_near.png",
                       out_jitter=plots_root / "fig4_10_udp_jitter_vs_load_near.png")
    figure_udp_vs_load(flows, "mid", plots_root / "fig4_7_udp_thr_vs_load_mid.png")
    figure_udp_vs_load(flows, "far", plots_root / "fig4_8_udp_thr_vs_load_far.png")

if __name__ == "__main__":
    main()
