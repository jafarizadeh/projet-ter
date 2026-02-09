#!/usr/bin/env python3
# -*- coding: utf-8 -*-

"""
T2 Debug Tester for plots_baseline_singleap.py

هدف:
- پیدا کردن اینکه چرا باند 2.4G در T2 نمودارها دیده نمی‌شود.
- نمایش شمارش رکوردها به تفکیک باند در هر مرحله‌ی فیلتر.
- بررسی کیفیت ستون‌های ورودی (band/point/valid_bool/TCP/PHY).

نمونه اجرا:
    python3 test.py --ap AUT_B
    python3 test.py --ap AUT_B --scenario single-ap
    python3 test.py --input-dir /home/lord/projet-ter/results/single-ap/AUT_B/baseline
    python3 test.py --ap AUT_B --dump-bad-band 30
"""

from __future__ import annotations

import argparse
import math
import re
from pathlib import Path
from typing import Optional, List, Dict

import numpy as np
import pandas as pd


DEFAULT_PROJ_ROOT = Path("/home/lord/projet-ter")
DEFAULT_SCENARIO = "single-ap"
POINT_ORDER = ["near", "mid", "far"]
BAND_ORDER = ["2.4G", "5G", "6G"]


# -----------------------------
# Helpers (aligned with your script)
# -----------------------------
def to_num(s: pd.Series) -> pd.Series:
    return pd.to_numeric(s, errors="coerce")


def choose_col(df: pd.DataFrame, candidates: List[str]) -> Optional[str]:
    for c in candidates:
        if c in df.columns:
            return c
    return None


def normalize_band_orig(x: object) -> Optional[str]:
    """همان منطق فعلی اسکریپت اصلی"""
    if x is None or (isinstance(x, float) and math.isnan(x)):
        return None
    s = str(x).strip().lower().replace(" ", "").replace(".", "")
    if s in {"2p4g", "24g", "24ghz", "24"} or "2p4" in s or s.startswith("24"):
        return "2.4G"
    if s.startswith("5"):
        return "5G"
    if s.startswith("6"):
        return "6G"
    return None


def normalize_band_robust(x: object) -> Optional[str]:
    """نسخه مقاوم‌تر برای مقایسه و تشخیص مشکل داده"""
    if x is None or (isinstance(x, float) and math.isnan(x)):
        return None
    s = str(x).strip().lower()
    s = s.replace(" ", "").replace("ghz", "g")
    s = s.replace(",", ".").replace("_", "").replace("-", "")
    s = s.replace("wifi", "").replace("band", "")
    s2 = s.replace(".", "")

    if s in {"2.4g", "2g4", "2p4g"} or s2 in {"24g", "24"} or "2.4" in s:
        return "2.4G"
    if re.match(r"^5(\.0)?g?$", s) or s.startswith("5"):
        return "5G"
    if re.match(r"^6(\.0)?g?$", s) or s.startswith("6"):
        return "6G"
    return None


def normalize_point(x: object) -> Optional[str]:
    if x is None or (isinstance(x, float) and math.isnan(x)):
        return None
    s = str(x).strip().lower()
    if s in {"near", "mid", "far"}:
        return s
    return None


def normalize_valid_col(df: pd.DataFrame, col: str = "valid_bool") -> pd.DataFrame:
    if df.empty or col not in df.columns:
        return df
    df = df.copy()
    s = df[col]
    if pd.api.types.is_bool_dtype(s) or str(s.dtype) == "boolean":
        df[col] = s.astype("boolean")
        return df

    mapping = {
        "true": True, "1": True, "yes": True, "y": True, "ok": True,
        "pass": True, "passed": True, "success": True,
        "false": False, "0": False, "no": False, "n": False,
        "fail": False, "failed": False, "invalid": False, "error": False
    }
    df[col] = s.astype(str).str.strip().str.lower().map(mapping).astype("boolean")
    return df


def add_tcp_goodput(df: pd.DataFrame) -> pd.DataFrame:
    df = df.copy()

    def mk(prefix: str) -> None:
        mp = f"{prefix}_goodput_mbps"
        if mp in df.columns:
            df[mp] = to_num(df[mp])
            return
        recv = f"{prefix}_recv_bps"
        sent = f"{prefix}_sent_bps"
        if recv in df.columns or sent in df.columns:
            r = to_num(df[recv]) if recv in df.columns else pd.Series(np.nan, index=df.index)
            s = to_num(df[sent]) if sent in df.columns else pd.Series(np.nan, index=df.index)
            df[mp] = r.fillna(s) / 1e6

    mk("tcp_dl")
    mk("tcp_ul")
    mk("under_load")
    return df


def add_phy_and_signal(df: pd.DataFrame) -> pd.DataFrame:
    df = df.copy()

    tx_cands = [
        "sta_before_tx_mbps", "sta_after_tx_mbps",
        "sta_tx_mbps", "link_tx_mbps",
        "after_sta_tx_mbps", "after_link_tx_mbps",
        "link_before_tx_mbps", "link_after_tx_mbps",
    ]
    rx_cands = [
        "sta_before_rx_mbps", "sta_after_rx_mbps",
        "sta_rx_mbps", "link_rx_mbps",
        "after_sta_rx_mbps", "after_link_rx_mbps",
        "link_before_rx_mbps", "link_after_rx_mbps",
    ]
    tx = choose_col(df, tx_cands)
    rx = choose_col(df, rx_cands)

    df["phy_tx_mbps"] = to_num(df[tx]) if tx else np.nan
    df["phy_rx_mbps"] = to_num(df[rx]) if rx else np.nan
    df["phy_rate_mbps"] = df[["phy_tx_mbps", "phy_rx_mbps"]].max(axis=1, skipna=True)
    return df


def print_counts_by_band(df: pd.DataFrame, title: str) -> None:
    print(f"\n=== {title} ===")
    if df.empty:
        print("EMPTY")
        return
    if "band_norm" not in df.columns:
        print("band_norm not found")
        return

    c = df["band_norm"].value_counts(dropna=False)
    print(c.to_string())

    # counts by band+point
    if "point_norm" in df.columns:
        tbl = (
            df.groupby(["band_norm", "point_norm"], dropna=False, observed=False)
              .size()
              .unstack(fill_value=0)
        )
        print("\nby band x point:")
        print(tbl.to_string())


def print_valid_stats(df: pd.DataFrame, title: str) -> None:
    print(f"\n=== {title} ===")
    if "valid_bool" not in df.columns:
        print("valid_bool column not present")
        return
    s = df["valid_bool"]
    print("valid_bool overall:")
    print(s.value_counts(dropna=False).to_string())

    if "band_norm" in df.columns:
        t = (
            df.groupby("band_norm", observed=False)["valid_bool"]
              .value_counts(dropna=False)
              .unstack(fill_value=0)
        )
        print("\nvalid_bool by band:")
        print(t.to_string())


def finite_by_band(df: pd.DataFrame, col: str, title: str) -> None:
    print(f"\n=== {title} :: finite({col}) ===")
    if col not in df.columns:
        print(f"{col} not found")
        return
    d = df[np.isfinite(df[col])]
    if d.empty:
        print("No finite rows")
        return
    print(d["band_norm"].value_counts(dropna=False).to_string())

    if "point_norm" in d.columns:
        t = d.groupby(["band_norm", "point_norm"], observed=False).size().unstack(fill_value=0)
        print("\nfinite by band x point:")
        print(t.to_string())

    # quick stats
    g = d.groupby("band_norm", observed=False)[col].agg(["count", "median", "mean", "min", "max"])
    print("\nstats by band:")
    print(g.to_string())


def show_raw_band_diagnostics(df: pd.DataFrame, dump_bad_band: int = 20) -> None:
    print("\n=== RAW BAND diagnostics ===")
    if "band" not in df.columns:
        print("band column not found")
        return

    raw_counts = df["band"].astype(str).value_counts(dropna=False)
    print("\nTop raw band values:")
    print(raw_counts.head(30).to_string())

    # compare orig vs robust
    tmp = pd.DataFrame({
        "band_raw": df["band"],
        "band_norm_orig": df["band"].apply(normalize_band_orig),
        "band_norm_robust": df["band"].apply(normalize_band_robust),
    })

    mismatch = tmp[tmp["band_norm_orig"] != tmp["band_norm_robust"]]
    print(f"\nRows where orig != robust normalize: {len(mismatch)}")
    if len(mismatch) > 0:
        print(mismatch.head(dump_bad_band).to_string(index=False))

    unresolved = tmp[tmp["band_norm_orig"].isna()]
    print(f"\nRows unresolved by orig normalize (NaN): {len(unresolved)}")
    if len(unresolved) > 0:
        print(unresolved["band_raw"].astype(str).value_counts().head(dump_bad_band).to_string())


def main() -> None:
    parser = argparse.ArgumentParser(description="Debug T2 band filtering for baseline_runs.csv")
    parser.add_argument("--ap", required=False, help="AP name, e.g. AUT_B")
    parser.add_argument("--scenario", default=DEFAULT_SCENARIO)
    parser.add_argument("--proj-root", default=str(DEFAULT_PROJ_ROOT))
    parser.add_argument("--input-dir", default="", help="Direct baseline dir path (contains baseline_runs.csv)")
    parser.add_argument("--dump-bad-band", type=int, default=20, help="How many suspicious raw band values to print")
    args = parser.parse_args()

    proj_root = Path(args.proj_root).expanduser().resolve()

    if args.input_dir:
        in_dir = Path(args.input_dir).expanduser().resolve()
    else:
        if not args.ap:
            raise SystemExit("Either --input-dir or --ap is required.")
        in_dir = (proj_root / "results" / args.scenario / args.ap / "baseline").resolve()

    csv_path = in_dir / "baseline_runs.csv"
    if not csv_path.exists():
        raise SystemExit(f"Missing file: {csv_path}")

    print(f"Input dir: {in_dir}")
    print(f"Reading : {csv_path}")

    df = pd.read_csv(csv_path)
    print(f"\nRows: {len(df)} | Cols: {len(df.columns)}")

    # Diagnostics on raw band values
    show_raw_band_diagnostics(df, dump_bad_band=args.dump_bad_band)

    # Build normalized frame (same logic as script)
    d = df.copy()
    d["band_norm"] = d["band"].apply(normalize_band_orig) if "band" in d.columns else None
    d["point_norm"] = d["point"].apply(normalize_point) if "point" in d.columns else None
    d = normalize_valid_col(d, "valid_bool")
    d = add_tcp_goodput(d)
    d = add_phy_and_signal(d)

    print_counts_by_band(d, "Stage 0: after normalization")
    print_valid_stats(d, "valid_bool distribution")

    # Stage 1: band/point filter (same as T2)
    s1 = d[d["band_norm"].isin(BAND_ORDER) & d["point_norm"].isin(POINT_ORDER)].copy()
    print_counts_by_band(s1, "Stage 1: after band/point filter")

    # Stage 2: valid filter (same as T2 when valid_bool exists)
    if "valid_bool" in s1.columns:
        s2 = s1[s1["valid_bool"] == True].copy()  # noqa: E712
    else:
        s2 = s1.copy()
    print_counts_by_band(s2, "Stage 2: after valid_bool == True")

    # Stage 3: finite TCP goodput per direction
    for col in ["tcp_dl_goodput_mbps", "tcp_ul_goodput_mbps"]:
        finite_by_band(s2, col, f"Stage 3 ({col})")

    # Stage 4: efficiency filters
    for col in ["tcp_dl_goodput_mbps", "tcp_ul_goodput_mbps"]:
        if col not in s2.columns or "phy_rate_mbps" not in s2.columns:
            print(f"\n=== Stage 4 ({col}/phy_rate_mbps) ===")
            print("required columns missing")
            continue
        e = s2[np.isfinite(s2[col]) & np.isfinite(s2["phy_rate_mbps"]) & (s2["phy_rate_mbps"] > 0)].copy()
        e["efficiency"] = e[col] / e["phy_rate_mbps"]
        print_counts_by_band(e, f"Stage 4: efficiency base for {col}")
        finite_by_band(e, "efficiency", f"Stage 4 ({col}) efficiency stats")

    # useful alias check
    print("\n=== Column availability check ===")
    need_cols = [
        "band", "point", "valid_bool",
        "tcp_dl_goodput_mbps", "tcp_ul_goodput_mbps",
        "tcp_dl_recv_bps", "tcp_dl_sent_bps",
        "tcp_ul_recv_bps", "tcp_ul_sent_bps",
        "phy_rate_mbps",
        "sta_before_tx_mbps", "sta_before_rx_mbps",
        "sta_after_tx_mbps", "sta_after_rx_mbps",
        "link_tx_mbps", "link_rx_mbps",
    ]
    col_map: Dict[str, bool] = {c: (c in d.columns) for c in need_cols}
    for k, v in col_map.items():
        print(f"{k:24s} : {'YES' if v else 'NO'}")

    print("\nDone. Check which stage causes 2.4G to drop to zero.")


if __name__ == "__main__":
    main()
