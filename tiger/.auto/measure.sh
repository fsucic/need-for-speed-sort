#!/usr/bin/env bash
set -euo pipefail
REPO=/Users/voiys/Desktop/code/need-for-speed-sort
SCRATCH=/Users/voiys/.t3/userdata/providers/antigravity/ac0a3dfd6dddb20962cecff6ee5fe65e19d3923be20e52c5ab52ff877f7e4c32/antigravity-acp/brain/3c0558ab-d6a3-44f6-8c5a-bbc2c992fa92/scratch
ZEN5_BOX="${ZEN5_BOX:-bx_9vydvf7m}"
TMP_DIR="/tmp/tiger_auto_run"
mkdir -p "$TMP_DIR"

# 1. Build Mac M4 Max libnfss_tiger.a + fast relink paired nfsbench_r5
build_mac() {
  cd "$REPO/tiger"
  zig build-obj src/nfss_tiger.zig -OReleaseFast -mcpu=native -femit-bin=nfss_tiger.o
  rm -f libnfss_tiger.a && ar rcs libnfss_tiger.a nfss_tiger.o
  local CXX
  CXX=$(command -v g++-16 || command -v g++-15 || command -v g++-14 || command -v clang++)
  if [ ! -f /tmp/vs_r5_mac/bench.o ]; then
    local BLS_DIR
    BLS_DIR=$(dirname "$(find "$REPO/bench/third_party" -name bls.h | head -n1)")
    "$CXX" -std=c++20 -O3 -mcpu=native -DNDEBUG -c \
      -I"$SCRATCH/upstream" -I"$REPO" -I"$REPO/tiger" -I"$REPO/bench" -I"$BLS_DIR" \
      -I"$REPO/bench/third_party/ips4o/include" -I"$REPO/bench/third_party/ips2ra/include" \
      -I"$REPO/bench/third_party/pdqsort" -I/opt/homebrew/include \
      /tmp/vs_r5_mac/bench.cpp -o /tmp/vs_r5_mac/bench.o 2>/dev/null
  fi
  "$CXX" /tmp/vs_r5_mac/bench.o "$REPO/tiger/libnfss_tiger.a" -L/opt/homebrew/lib -ltbb -o /tmp/vs_r5_mac/nfsbench_r5
}

# 2. Push tiger/src/*.zig to Zen 5 and fast relink libnfss_tiger.a + nfsbench_r5
build_zen5() {
  tar -czf "$TMP_DIR/tiger_src.tgz" -C "$REPO/tiger" src
  boat scp "$TMP_DIR/tiger_src.tgz" "$ZEN5_BOX:/tmp/tiger_src.tgz" >/dev/null
  boat exec --timeout 180 "$ZEN5_BOX" -- bash -c '
    set -euo pipefail
    tar -xzf /tmp/tiger_src.tgz -C /home/user/nfs/tiger
    cd /home/user/nfs/tiger
    zig build-obj src/nfss_tiger.zig -OReleaseFast -mcpu=native -fPIC -femit-bin=nfss_tiger.o
    rm -f libnfss_tiger.a && ar rcs libnfss_tiger.a nfss_tiger.o
    if [ ! -f /tmp/vs_r5/bench_r5_linux.o ]; then
      g++ -std=c++20 -O3 -march=native -DNDEBUG -c \
        -I/tmp/vs_r5 -I/home/user/nfs -I/home/user/nfs/tiger -I/home/user/nfs/bench \
        -I/home/user/nfs/bench/third_party/ips4o/include -I/home/user/nfs/bench/third_party/ips2ra/include \
        -I/home/user/nfs/bench/third_party/pdqsort -I/home/user/nfs/bench/third_party/bls/include \
        /tmp/vs_r5/bench_r5_linux.cpp -o /tmp/vs_r5/bench_r5_linux.o 2>/dev/null
    fi
    g++ /tmp/vs_r5/bench_r5_linux.o /home/user/nfs/tiger/libnfss_tiger.a -ltbb -o /tmp/vs_r5/nfsbench_r5
  '
}

build_mac &
PID_BM=$!
build_zen5 &
PID_BZ=$!
wait "$PID_BM"
wait "$PID_BZ"

# Measure exact workspace bytes via tiny C probe
cat > "$TMP_DIR/ws_probe.c" << 'EOF'
#include <stdio.h>
#include "nfss_tiger.h"
int main(void) { printf("%zu\n", nfss_tiger_workspace_bytes_u64()); return 0; }
EOF
WS_BYTES=$(cc -O2 -I"$REPO/tiger" "$TMP_DIR/ws_probe.c" "$REPO/tiger/libnfss_tiger.a" -o "$TMP_DIR/ws_probe" 2>/dev/null && "$TMP_DIR/ws_probe")

# 3. Run paired 28-cell benchmark in parallel on Mac M4 Max and AMD Zen 5
run_mac() {
  local OUT="$TMP_DIR/mac.csv"
  echo "dist,type,n,algo,run,ns" > "$OUT"
  for d in uniform normal nearlysorted dup10000; do
    /tmp/vs_r5_mac/nfsbench_r5 --dist "$d" --type u64 --n 10000 --runs 5 --algos classic5,lowmem2,tiger --data "$REPO/bench/data" >> "$OUT" 2>/dev/null
  done
  /tmp/vs_r5_mac/nfsbench_r5 --dist signednormal --type f64 --n 10000,100000 --runs 5,5 --algos classic5,lowmem2,tiger --data "$REPO/bench/data" >> "$OUT" 2>/dev/null
  for d in uniform normal nearlysorted dup1000 sosd_lognormal; do
    /tmp/vs_r5_mac/nfsbench_r5 --dist "$d" --type u64 --n 100000 --runs 5 --algos classic5,lowmem2,tiger --data "$REPO/bench/data" >> "$OUT" 2>/dev/null
  done
  for d in uniform normal exponential heavytail fb books wiki osm dup1000 tail1 nearlysorted; do
    /tmp/vs_r5_mac/nfsbench_r5 --dist "$d" --type u64 --n 10000000 --runs 3 --algos classic5,lowmem2,tiger --data "$REPO/bench/data" >> "$OUT" 2>/dev/null
  done
  for d in uniform fb osm heavytail dup1000 nearlysorted; do
    /tmp/vs_r5_mac/nfsbench_r5 --dist "$d" --type u64 --n 100000000 --runs 2 --algos classic5,lowmem2,tiger --data "$REPO/bench/data" >> "$OUT" 2>/dev/null
  done
}

run_zen5() {
  boat exec --timeout 300 "$ZEN5_BOX" -- bash -c '
    set -euo pipefail
    OUT=/tmp/vs_r5/auto_zen5.csv
    echo "dist,type,n,algo,run,ns" > "$OUT"
    for d in uniform normal nearlysorted dup10000; do
      taskset -c 0 /tmp/vs_r5/nfsbench_r5 --dist "$d" --type u64 --n 10000 --runs 5 --algos classic5,lowmem2,tiger --data /home/user/nfs/bench/data >> "$OUT" 2>/dev/null
    done
    taskset -c 0 /tmp/vs_r5/nfsbench_r5 --dist signednormal --type f64 --n 10000,100000 --runs 5,5 --algos classic5,lowmem2,tiger --data /home/user/nfs/bench/data >> "$OUT" 2>/dev/null
    for d in uniform normal nearlysorted dup1000 sosd_lognormal; do
      taskset -c 0 /tmp/vs_r5/nfsbench_r5 --dist "$d" --type u64 --n 100000 --runs 5 --algos classic5,lowmem2,tiger --data /home/user/nfs/bench/data >> "$OUT" 2>/dev/null
    done
    for d in uniform normal exponential heavytail fb books wiki osm dup1000 tail1 nearlysorted; do
      taskset -c 0 /tmp/vs_r5/nfsbench_r5 --dist "$d" --type u64 --n 10000000 --runs 3 --algos classic5,lowmem2,tiger --data /home/user/nfs/bench/data >> "$OUT" 2>/dev/null
    done
    for d in uniform fb osm heavytail dup1000 nearlysorted; do
      taskset -c 0 /tmp/vs_r5/nfsbench_r5 --dist "$d" --type u64 --n 100000000 --runs 2 --algos classic5,lowmem2,tiger --data /home/user/nfs/bench/data >> "$OUT" 2>/dev/null
    done
  '
  boat scp "$ZEN5_BOX:/tmp/vs_r5/auto_zen5.csv" "$TMP_DIR/zen5.csv" >/dev/null
}

run_mac &
PID_RM=$!
run_zen5 &
PID_RZ=$!
wait "$PID_RM"
wait "$PID_RZ"

python3 - "$TMP_DIR/mac.csv" "$TMP_DIR/zen5.csv" "$WS_BYTES" << 'PY'
import sys, csv, math
from collections import defaultdict

def load(path):
    by_cell = defaultdict(list)
    for r in csv.DictReader(open(path)):
        by_cell[(r['dist'], r['type'], int(r['n']), r['algo'])].append(float(r['ns']) / int(r['n']))
    return {k: sorted(v)[len(v)//2] for k, v in by_cell.items()}

m4 = load(sys.argv[1])
z5 = load(sys.argv[2])
ws = int(sys.argv[3])

def gm(vals):
    return math.exp(sum(math.log(v) for v in vals) / len(vals))

def stats(med):
    cells = sorted({(d,t,n) for (d,t,n,a) in med if a == 'tiger'})
    vs_best, vs_c5, vs_lm2, r10k, r100k, r10m, r100m = [], [], [], [], [], [], []
    for c in cells:
        tg, c5, lm = med[(*c,'tiger')], med[(*c,'classic5')], med[(*c,'lowmem2')]
        bf = min(c5, lm)
        vs_best.append(bf / tg)
        vs_c5.append(c5 / tg)
        vs_lm2.append(lm / tg)
        if c[2] == 10000: r10k.append(bf / tg)
        elif c[2] == 100000: r100k.append(bf / tg)
        elif c[2] == 10000000: r10m.append(bf / tg)
        elif c[2] == 100000000: r100m.append(bf / tg)
    return {
        'cells': cells, 'vs_best': vs_best,
        'gm_best': gm(vs_best), 'gm_c5': gm(vs_c5), 'gm_lm2': gm(vs_lm2),
        'gm_10k': gm(r10k), 'gm_100k': gm(r100k), 'gm_10m': gm(r10m), 'gm_100m': gm(r100m),
        'wins': sum(1 for r in vs_best if r > 1.02),
        'losses': sum(1 for r in vs_best if r < 0.98),
    }

sm = stats(m4)
sz = stats(z5)
xarch = gm(sm['vs_best'] + sz['vs_best'])

print(f"METRIC xarch_gm_vs_best_filip={xarch:.4f}")
print(f"METRIC m4_gm_vs_best={sm['gm_best']:.4f}")
print(f"METRIC zen5_gm_vs_best={sz['gm_best']:.4f}")
print(f"METRIC m4_gm_vs_c5={sm['gm_c5']:.4f}")
print(f"METRIC m4_gm_vs_lm2={sm['gm_lm2']:.4f}")
print(f"METRIC zen5_gm_vs_c5={sz['gm_c5']:.4f}")
print(f"METRIC zen5_gm_vs_lm2={sz['gm_lm2']:.4f}")
print(f"METRIC m4_10k={sm['gm_10k']:.4f}")
print(f"METRIC zen5_10k={sz['gm_10k']:.4f}")
print(f"METRIC m4_100k={sm['gm_100k']:.4f}")
print(f"METRIC zen5_100k={sz['gm_100k']:.4f}")
print(f"METRIC m4_10m={sm['gm_10m']:.4f}")
print(f"METRIC zen5_10m={sz['gm_10m']:.4f}")
print(f"METRIC m4_100m={sm['gm_100m']:.4f}")
print(f"METRIC zen5_100m={sz['gm_100m']:.4f}")
print(f"METRIC m4_unif_100m={m4[('uniform','u64',100000000,'tiger')]:.2f}")
print(f"METRIC zen5_unif_100m={z5[('uniform','u64',100000000,'tiger')]:.2f}")
print(f"METRIC m4_osm_100m={m4[('osm','u64',100000000,'tiger')]:.2f}")
print(f"METRIC zen5_osm_100m={z5[('osm','u64',100000000,'tiger')]:.2f}")
print(f"METRIC ws_bytes={ws}")
print(f"# M4 W/L vs best_filip: {sm['wins']}W / {sm['losses']}L | Zen5 W/L: {sz['wins']}W / {sz['losses']}L | ws={ws/1024:.1f} KiB")
print("--- Per-cell (ns/key: tiger vs best_filip) ---")
for c in sm['cells']:
    d, t, n = c
    mt, mb = m4[(*c,'tiger')], min(m4[(*c,'classic5')], m4[(*c,'lowmem2')])
    zt, zb = z5[(*c,'tiger')], min(z5[(*c,'classic5')], z5[(*c,'lowmem2')])
    print(f"  {d:14s} {n:>9} | M4 {mt:5.2f}/{mb:5.2f} ({mb/mt:.2f}x) | Z5 {zt:5.2f}/{zb:5.2f} ({zb/zt:.2f}x)")
PY
