#!/usr/bin/env python3
"""
Comprehensive, paired, thermal-anchored Apple M4 Max benchmark & fairness suite for nfss_tiger.
Never overwrites Filip's committed CSVs in bench/results/.

Outputs:
  - bench/results/m4max-final-170.csv     : 34 dists x 5 sizes (10K..100M) for tiger,nfss,nfss_base
  - bench/results/m4max-competitors.csv   : 34 dists x 4 sizes (10K..10M) + 12 headline 100M dists
                                            paired across tiger,nfss,ips2ra,ips4o,pdq,spread,std,bls
  - bench/results/m4max-fairness.csv      : fresh-input-per-rep (100K/110K/1M), off-grid cliffs,
                                            multi-type (u64/i64/u32/f64), multi-seed (42/1337/2026)
  - bench/results/m4max-x86proxy.csv      : paired x86-64 cache-budget proxy (64B/48K/1M) 68 cells
  - bench/results/m4max-summary.json      : thermal anchors, geomeans, 95% bootstrap CIs, fairness stats
"""
import csv
import json
import math
import os
import random
import statistics
import subprocess
import sys
import time
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BENCH_DIR = ROOT / "bench"
RESULTS_DIR = BENCH_DIR / "results"
NFSBENCH = BENCH_DIR / "build" / "nfsbench"

SYNTHETIC = [
    "uniform", "sorted", "reverse", "organpipe", "normal", "nearlysorted", "fewunique",
    "exponential", "clustered", "sosd_lognormal", "sosd_normal", "sosd_dense", "sosd_sparse",
]
SOSD = ["books", "fb", "osm", "wiki"]
ROBUST = [
    "dup300", "dup1000", "dup10000", "organpipe_overlap", "organpipe_mirror",
    "runs2", "runs16", "runs1000keys", "tail1", "tail10", "tail40",
    "nearlysorted5", "heavytail", "sentinel", "span1e19", "span1p3e12", "signednormal",
]
ALL_DISTS = SYNTHETIC + SOSD + ROBUST
PATTERN_DISTS = {
    "sorted", "reverse", "organpipe", "organpipe_overlap", "organpipe_mirror",
    "nearlysorted", "nearlysorted5", "runs2", "runs16", "runs1000keys",
    "tail1", "tail10", "tail40",
}
HEADLINE_100M = [
    "uniform", "normal", "nearlysorted", "fewunique", "dup1000", "heavytail",
    "sentinel", "fb", "books", "osm", "wiki", "signednormal",
]
FIELDS = ["dist", "type", "n", "algo", "run", "ns", "seed", "protocol"]


def default_type(dist: str) -> str:
    return "f64" if dist == "signednormal" else "u64"


def run_nfsbench(binary: Path, dist: str, typ: str, sizes, runs, algos, seed=42, protocol="standard"):
    cmd = [
        str(binary),
        "--dist", dist,
        "--type", typ,
        "--n", ",".join(str(s) for s in sizes),
        "--runs", ",".join(str(r) for r in runs),
        "--algos", ",".join(algos),
        "--seed", str(seed),
        "--data", str(BENCH_DIR / "data"),
    ]
    res = subprocess.run(cmd, cwd=BENCH_DIR, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, check=True)
    rows = []
    for line in res.stdout.splitlines():
        parts = line.strip().split(",")
        if len(parts) == 6:
            rows.append({
                "dist": parts[0],
                "type": parts[1],
                "n": int(parts[2]),
                "algo": parts[3],
                "run": int(parts[4]),
                "ns": float(parts[5]),
                "seed": seed,
                "protocol": protocol,
            })
    return rows


def measure_stream_anchor() -> dict:
    """Measure single-core STREAM copy throughput via tiger/roofline binary as thermal drift anchor."""
    roof_bin = ROOT / "tiger" / "roofline"
    if not roof_bin.exists():
        subprocess.run(
            ["mise", "exec", "--", "zig", "build-exe", "tiger/roofline.zig", "-O", "ReleaseFast",
             "-mcpu=native", "-femit-bin=tiger/roofline"],
            cwd=ROOT, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
    out = subprocess.check_output([str(roof_bin)], cwd=ROOT, text=True)
    for line in out.splitlines():
        if "STREAM copy" in line:
            return {"raw": line.strip(), "ts": time.time()}
    return {"raw": out.strip().splitlines()[0] if out.strip() else "unknown", "ts": time.time()}


def write_csv(path: Path, rows):
    tmp = path.with_suffix(".tmp")
    with tmp.open("w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=FIELDS)
        w.writeheader()
        w.writerows(rows)
    os.replace(tmp, path)


def bootstrap_geomean_ci(ratios, iters=5000, seed=2026):
    if not ratios:
        return (0.0, 0.0, 0.0)
    rng = random.Random(seed)
    n = len(ratios)
    logs = [math.log(r) for r in ratios]
    point = math.exp(sum(logs) / n)
    samples = []
    for _ in range(iters):
        s = sum(logs[rng.randrange(n)] for _ in range(n))
        samples.append(math.exp(s / n))
    samples.sort()
    return (point, samples[int(0.025 * iters)], samples[int(0.975 * iters)])


def build_x86_proxy_binary() -> Path:
    """Builds isolated tiger (x86_proxy) + nfsbench_x86proxy (Filip 64B/48K/1M) without touching main build."""
    proxy_dir = ROOT / "bench" / "build_x86proxy"
    proxy_dir.mkdir(parents=True, exist_ok=True)
    proxy_root = ROOT / "tiger" / "src" / "_tmp_x86proxy_root.zig"
    proxy_root.write_text(
        'pub const tiger_use_x86_proxy: bool = true;\n'
        'comptime { _ = @import("nfss_tiger.zig"); }\n'
    )
    proxy_obj = proxy_dir / "nfss_tiger_x86proxy.o"
    proxy_lib = proxy_dir / "libnfss_tiger_x86proxy.a"
    try:
        subprocess.run(
            ["mise", "exec", "--", "zig", "build-obj", str(proxy_root),
             "-O", "ReleaseFast", "-mcpu=native", "-target", "aarch64-macos.15.0",
             f"-femit-bin={proxy_obj}"],
            cwd=ROOT, check=True,
        )
    finally:
        proxy_root.unlink(missing_ok=True)
    subprocess.run(["/usr/bin/libtool", "-static", "-o", str(proxy_lib), str(proxy_obj)], check=True)

    # Compile bench.cpp directly with Filip's x86-64 proxy defines linked to libnfss_tiger_x86proxy.a
    proxy_bin = proxy_dir / "nfsbench_x86proxy"
    subprocess.run([
        "/opt/homebrew/bin/g++-16", "-std=c++20", "-O3", "-mcpu=native", "-DNDEBUG",
        "-DNFS_BENCH_TIGER",
        "-DNFS_CLASSIC_CACHE_LINE_BYTES=64",
        "-DNFS_CLASSIC_L1D_BYTES=49152",
        "-DNFS_CLASSIC_L2_BYTES=1048576",
        f"-I{ROOT}", f"-I{ROOT / 'tiger'}", f"-I{BENCH_DIR}",
        f"-I{BENCH_DIR / 'third_party'}",
        f"-I{BENCH_DIR / 'third_party/ips4o/include'}",
        f"-I{BENCH_DIR / 'third_party/ips2ra/include'}",
        f"-I{BENCH_DIR / 'third_party/pdqsort'}",
        f"-I{BENCH_DIR / 'third_party/bls/include'}",
        "-I/opt/homebrew/include",
        str(BENCH_DIR / "bench.cpp"),
        str(proxy_lib),
        "-L/opt/homebrew/lib", "-Wl,-rpath,/opt/homebrew/lib", "-ltbb",
        "-o", str(proxy_bin),
    ], cwd=ROOT, check=True)
    return proxy_bin


def main():
    RESULTS_DIR.mkdir(parents=True, exist_ok=True)
    anchor_start = measure_stream_anchor()
    print(f"[ANCHOR START] {anchor_start['raw']}", flush=True)

    # 1. Full 170-cell M4 Max grid (34 dists x 10K, 100K, 1M, 10M, 100M) for tiger, nfss, nfss_base
    print("\n=== [1/4] Full 170-cell M4 Max Grid (tiger vs nfss vs nfss_base) ===", flush=True)
    rows_170 = []
    sizes_170 = [10_000, 100_000, 1_000_000, 10_000_000, 100_000_000]
    runs_170 = [10, 10, 7, 5, 3]
    for idx, d in enumerate(ALL_DISTS, 1):
        typ = default_type(d)
        r = run_nfsbench(NFSBENCH, d, typ, sizes_170, runs_170, ["tiger", "nfss", "nfss_base"], seed=42, protocol="grid170")
        rows_170.extend(r)
        if idx % 6 == 0 or idx == len(ALL_DISTS):
            print(f"  170-cell progress: {idx}/{len(ALL_DISTS)} dists ({len(rows_170)} rows)", flush=True)
    write_csv(RESULTS_DIR / "m4max-final-170.csv", rows_170)

    # 2. Competitors matrix: all 34 dists at 10K..10M + 12 headline dists at 100M
    print("\n=== [2/4] Full Competitors Matrix (tiger, nfss, ips2ra, ips4o, pdq, spread, std, bls) ===", flush=True)
    rows_comp = []
    comp_all = ["tiger", "nfss", "ips2ra", "ips4o", "pdq", "spread", "std", "bls"]
    for idx, d in enumerate(ALL_DISTS, 1):
        typ = default_type(d)
        r = run_nfsbench(NFSBENCH, d, typ, [10_000, 100_000, 1_000_000, 10_000_000], [7, 7, 5, 3], comp_all, seed=42, protocol="comp_10k_10m")
        rows_comp.extend(r)
        if idx % 6 == 0 or idx == len(ALL_DISTS):
            print(f"  competitors 10K..10M progress: {idx}/{len(ALL_DISTS)} dists", flush=True)
    for d in HEADLINE_100M:
        typ = default_type(d)
        algos = [a for a in comp_all if not (d == "heavytail" and a == "bls")]
        r = run_nfsbench(NFSBENCH, d, typ, [100_000_000], [3], algos, seed=42, protocol="comp_100m")
        rows_comp.extend(r)
        print(f"  competitors 100M done: {d}", flush=True)
    write_csv(RESULTS_DIR / "m4max-competitors.csv", rows_comp)

    # 3. Fairness & anti-gaming suite
    print("\n=== [3/4] Fairness Suite (fresh-input-per-rep, off-grid cliffs, multi-type, multi-seed) ===", flush=True)
    rows_fair = []
    # 3a. Fresh input every rep (7 distinct seeds) at 100K, 110K, 1M across ALL 34 dists!
    fresh_seeds = [101, 202, 303, 404, 505, 606, 707]
    for idx, d in enumerate(ALL_DISTS, 1):
        typ = default_type(d)
        for rep, sd in enumerate(fresh_seeds):
            rr = run_nfsbench(NFSBENCH, d, typ, [100_000, 110_000, 1_000_000], [1, 1, 1], ["tiger", "nfss"], seed=sd, protocol="fresh_input")
            for row in rr:
                row["run"] = rep
            rows_fair.extend(rr)
        if idx % 8 == 0 or idx == len(ALL_DISTS):
            print(f"  fresh-input progress: {idx}/{len(ALL_DISTS)} dists", flush=True)

    # 3b. Off-grid cliff checks
    for d in ["uniform", "sosd_dense", "dup10000", "normal"]:
        rr = run_nfsbench(NFSBENCH, d, "u64", [104_000, 105_000, 110_000, 131_072, 131_073, 200_000], [7, 7, 7, 7, 7, 7], ["tiger", "nfss"], seed=42, protocol="offgrid_cliff")
        rows_fair.extend(rr)
    rows_fair.extend(run_nfsbench(NFSBENCH, "uniform", "u64", [110_000_000], [3], ["tiger", "nfss"], seed=42, protocol="offgrid_cliff"))

    # 3c. Multi-type sweep (u64, i64, u32, f64) across 10 diverse dists at 100K and 10M
    mt_dists = ["uniform", "normal", "exponential", "clustered", "fewunique", "dup1000", "dup10000", "nearlysorted", "heavytail", "signednormal"]
    for typ in ["u64", "i64", "u32", "f64"]:
        for d in mt_dists:
            if d == "signednormal" and typ != "f64":
                continue
            rr = run_nfsbench(NFSBENCH, d, typ, [100_000, 10_000_000], [7, 5], ["tiger", "nfss"], seed=42, protocol="multi_type")
            rows_fair.extend(rr)
    print("  multi-type sweep done", flush=True)

    # 3d. Multi-seed sweep (42, 1337, 2026)
    for sd in [42, 1337, 2026]:
        for d in ["uniform", "normal", "dup1000", "dup10000", "clustered", "signednormal"]:
            typ = default_type(d)
            rr = run_nfsbench(NFSBENCH, d, typ, [100_000, 10_000_000], [7, 5], ["tiger", "nfss"], seed=sd, protocol="multi_seed")
            rows_fair.extend(rr)
    print("  multi-seed sweep done", flush=True)
    write_csv(RESULTS_DIR / "m4max-fairness.csv", rows_fair)

    # 4. Paired x86-64 cache-budget proxy (64B / 48 KiB / 1 MiB) on 68 cells
    print("\n=== [4/4] Paired x86-64 Cache-Budget Proxy (64B / 48K / 1M, 68 cells) ===", flush=True)
    proxy_bin = build_x86_proxy_binary()
    rows_x86 = []
    for idx, d in enumerate(ALL_DISTS, 1):
        typ = default_type(d)
        rr = run_nfsbench(proxy_bin, d, typ, [100_000, 10_000_000], [7, 5], ["tiger", "nfss"], seed=42, protocol="x86_proxy")
        rows_x86.extend(rr)
        if idx % 8 == 0 or idx == len(ALL_DISTS):
            print(f"  x86-proxy progress: {idx}/{len(ALL_DISTS)} dists", flush=True)
    write_csv(RESULTS_DIR / "m4max-x86proxy.csv", rows_x86)

    anchor_end = measure_stream_anchor()
    print(f"\n[ANCHOR END] {anchor_end['raw']}", flush=True)

    # Compute comprehensive summary with 95% bootstrap CIs
    def summarize_geomeans(rows, sizes_filter=None, algo_a="tiger", algo_b="nfss", protocol_filter=None):
        meds = defaultdict(list)
        for r in rows:
            if protocol_filter and r["protocol"] != protocol_filter:
                continue
            if sizes_filter and r["n"] not in sizes_filter:
                continue
            meds[(r["dist"], r["type"], r["n"], r["algo"])].append(r["ns"] / r["n"])
        m = {k: statistics.median(v) for k, v in meds.items()}
        all_r, nopat_r, sosd_r = [], [], []
        for (d, t, n) in sorted({k[:3] for k in m}):
            ta, tb = m.get((d, t, n, algo_a)), m.get((d, t, n, algo_b))
            if ta and tb:
                ratio = tb / ta
                all_r.append(ratio)
                if d not in PATTERN_DISTS:
                    nopat_r.append(ratio)
                if d in SOSD:
                    sosd_r.append(ratio)
        return {
            "cells": len(all_r),
            "all": bootstrap_geomean_ci(all_r),
            "non_pattern": bootstrap_geomean_ci(nopat_r),
            "sosd": bootstrap_geomean_ci(sosd_r),
        }

    summary = {
        "anchor_start": anchor_start,
        "anchor_end": anchor_end,
        "grid170_vs_nfss": summarize_geomeans(rows_170, algo_a="tiger", algo_b="nfss"),
        "grid170_vs_base": summarize_geomeans(rows_170, algo_a="tiger", algo_b="nfss_base"),
        "grid170_by_size_vs_nfss": {
            str(sz): summarize_geomeans(rows_170, sizes_filter={sz}, algo_a="tiger", algo_b="nfss")
            for sz in sizes_170
        },
        "fresh_100k": summarize_geomeans(rows_fair, sizes_filter={100_000}, protocol_filter="fresh_input"),
        "fresh_110k": summarize_geomeans(rows_fair, sizes_filter={110_000}, protocol_filter="fresh_input"),
        "fresh_1m": summarize_geomeans(rows_fair, sizes_filter={1_000_000}, protocol_filter="fresh_input"),
        "x86_proxy_68": summarize_geomeans(rows_x86, protocol_filter="x86_proxy"),
        "multi_type_by_type": {
            typ: summarize_geomeans([r for r in rows_fair if r["protocol"] == "multi_type" and r["type"] == typ])
            for typ in ["u64", "i64", "u32", "f64"]
        },
        "multi_type_10m_by_type": {
            typ: summarize_geomeans([r for r in rows_fair if r["protocol"] == "multi_type" and r["type"] == typ and r["n"] == 10_000_000])
            for typ in ["u64", "i64", "u32", "f64"]
        },
    }
    (RESULTS_DIR / "m4max-summary.json").write_text(json.dumps(summary, indent=2))
    print("\n=== SUMMARY WRITTEN TO bench/results/m4max-summary.json ===", flush=True)
    print(json.dumps(summary, indent=2), flush=True)


if __name__ == "__main__":
    main()
