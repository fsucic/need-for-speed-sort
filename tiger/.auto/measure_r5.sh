#!/usr/bin/env bash
set -euo pipefail
REPO=/Users/voiys/Desktop/code/need-for-speed-sort
SCRATCH=/Users/voiys/.t3/userdata/providers/antigravity/ac0a3dfd6dddb20962cecff6ee5fe65e19d3923be20e52c5ab52ff877f7e4c32/antigravity-acp/brain/3c0558ab-d6a3-44f6-8c5a-bbc2c992fa92/scratch
ZEN5_BOX="${ZEN5_BOX:-bx_9vydvf7m}"
TMP_DIR="/tmp/tiger_r5_run"
mkdir -p "$TMP_DIR"

build_mac() {
  cd "$REPO/tiger"
  zig build-obj src/nfss_tiger.zig -OReleaseFast -mcpu=native -femit-bin=nfss_tiger.o
  rm -f libnfss_tiger.a && ar rcs libnfss_tiger.a nfss_tiger.o
  local CXX
  CXX=$(command -v g++-16 || command -v g++-15 || command -v g++-14 || command -v clang++)
  "$CXX" /tmp/vs_r5_mac/bench.o "$REPO/tiger/libnfss_tiger.a" -L/opt/homebrew/lib -ltbb -o /tmp/vs_r5_mac/nfsbench_r5
}

build_zen5() {
  tar -czf "$TMP_DIR/tiger_src.tgz" -C "$REPO/tiger" src
  boat scp "$TMP_DIR/tiger_src.tgz" "$ZEN5_BOX:/tmp/tiger_src.tgz" >/dev/null
  boat exec --timeout 180 "$ZEN5_BOX" -- bash -c '
    set -euo pipefail
    tar -xzf /tmp/tiger_src.tgz -C /home/user/nfs/tiger
    cd /home/user/nfs/tiger
    zig build-obj src/nfss_tiger.zig -OReleaseFast -mcpu=native -fPIC -femit-bin=nfss_tiger.o
    rm -f libnfss_tiger.a && ar rcs libnfss_tiger.a nfss_tiger.o
    g++ /tmp/vs_r5/bench_r5_linux.o /home/user/nfs/tiger/libnfss_tiger.a -ltbb -o /tmp/vs_r5/nfsbench_r5
  '
}

build_mac &
PID_BM=$!
build_zen5 &
PID_BZ=$!
wait "$PID_BM"
wait "$PID_BZ"

cat > "$TMP_DIR/ws_probe.c" << 'EOF'
#include <stdio.h>
#include "nfss_tiger.h"
int main(void) { printf("%zu\n", nfss_tiger_workspace_bytes_u64()); return 0; }
EOF
WS_BYTES=$(cc -O2 -I"$REPO/tiger" "$TMP_DIR/ws_probe.c" "$REPO/tiger/libnfss_tiger.a" -o "$TMP_DIR/ws_probe" 2>/dev/null && "$TMP_DIR/ws_probe")

run_mac() {
  local OUT="$TMP_DIR/mac.csv"
  echo "dist,type,n,algo,run,ns" > "$OUT"
  for d in uniform heavytail sentinel nearlysorted5 sosd_lognormal dup300 fb; do
    /tmp/vs_r5_mac/nfsbench_r5 --dist "$d" --type u64 --n 10000 --runs 5 --algos nfss,classic5,lowmem2,tiger --data "$REPO/bench/data" >> "$OUT" 2>/dev/null
  done
  for d in uniform exponential nearlysorted5 dup1000 dup10000 tail10 sosd_lognormal; do
    /tmp/vs_r5_mac/nfsbench_r5 --dist "$d" --type u64 --n 100000 --runs 5 --algos nfss,classic5,lowmem2,tiger --data "$REPO/bench/data" >> "$OUT" 2>/dev/null
  done
  for d in uniform normal exponential heavytail sentinel wiki nearlysorted5 tail10; do
    /tmp/vs_r5_mac/nfsbench_r5 --dist "$d" --type u64 --n 1000000 --runs 5 --algos nfss,classic5,lowmem2,tiger --data "$REPO/bench/data" >> "$OUT" 2>/dev/null
  done
  for d in uniform normal signednormal; do
    /tmp/vs_r5_mac/nfsbench_r5 --dist "$d" --type f64 --n 1000000 --runs 5 --algos nfss,classic5,lowmem2,tiger --data "$REPO/bench/data" >> "$OUT" 2>/dev/null
  done
  for d in uniform books fb osm wiki nearlysorted tail10; do
    /tmp/vs_r5_mac/nfsbench_r5 --dist "$d" --type u64 --n 10000000 --runs 3 --algos nfss,classic5,lowmem2,tiger --data "$REPO/bench/data" >> "$OUT" 2>/dev/null
  done
  for d in uniform books fb osm wiki nearlysorted; do
    /tmp/vs_r5_mac/nfsbench_r5 --dist "$d" --type u64 --n 100000000 --runs 3 --algos nfss,classic5,lowmem2,tiger --data "$REPO/bench/data" >> "$OUT" 2>/dev/null
  done
}

run_zen5() {
  boat exec --timeout 420 "$ZEN5_BOX" -- bash -c '
    set -euo pipefail
    OUT=/tmp/vs_r5/auto_r5_zen5.csv
    echo "dist,type,n,algo,run,ns" > "$OUT"
    for d in uniform heavytail sentinel nearlysorted5 sosd_lognormal dup300 fb; do
      taskset -c 0 /tmp/vs_r5/nfsbench_r5 --dist "$d" --type u64 --n 10000 --runs 5 --algos nfss,classic5,lowmem2,tiger --data /home/user/nfs/bench/data >> "$OUT" 2>/dev/null
    done
    for d in uniform exponential nearlysorted5 dup1000 dup10000 tail10 sosd_lognormal; do
      taskset -c 0 /tmp/vs_r5/nfsbench_r5 --dist "$d" --type u64 --n 100000 --runs 5 --algos nfss,classic5,lowmem2,tiger --data /home/user/nfs/bench/data >> "$OUT" 2>/dev/null
    done
    for d in uniform normal exponential heavytail sentinel wiki nearlysorted5 tail10; do
      taskset -c 0 /tmp/vs_r5/nfsbench_r5 --dist "$d" --type u64 --n 1000000 --runs 5 --algos nfss,classic5,lowmem2,tiger --data /home/user/nfs/bench/data >> "$OUT" 2>/dev/null
    done
    for d in uniform normal signednormal; do
      taskset -c 0 /tmp/vs_r5/nfsbench_r5 --dist "$d" --type f64 --n 1000000 --runs 5 --algos nfss,classic5,lowmem2,tiger --data /home/user/nfs/bench/data >> "$OUT" 2>/dev/null
    done
    for d in uniform books fb osm wiki nearlysorted tail10; do
      taskset -c 0 /tmp/vs_r5/nfsbench_r5 --dist "$d" --type u64 --n 10000000 --runs 3 --algos nfss,classic5,lowmem2,tiger --data /home/user/nfs/bench/data >> "$OUT" 2>/dev/null
    done
    for d in uniform books fb osm wiki nearlysorted; do
      taskset -c 0 /tmp/vs_r5/nfsbench_r5 --dist "$d" --type u64 --n 100000000 --runs 3 --algos nfss,classic5,lowmem2,tiger --data /home/user/nfs/bench/data >> "$OUT" 2>/dev/null
    done
  '
  boat scp "$ZEN5_BOX:/tmp/vs_r5/auto_r5_zen5.csv" "$TMP_DIR/zen5.csv" >/dev/null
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
def gm(vals): return math.exp(sum(math.log(v) for v in vals) / len(vals))

def stats(med):
    cells = sorted({(d,t,n) for (d,t,n,a) in med if a == 'tiger'})
    vs3, vs2, by_n = [], [], defaultdict(list)
    for c in cells:
        tg = med[(*c,'tiger')]
        b2 = min(med[(*c,'classic5')], med[(*c,'lowmem2')])
        b3 = min(b2, med[(*c,'nfss')])
        vs2.append(b2 / tg)
        vs3.append(b3 / tg)
        by_n[c[2]].append(b3 / tg)
    return {
        'cells': cells, 'vs2': vs2, 'vs3': vs3,
        'gm2': gm(vs2), 'gm3': gm(vs3),
        'w3': sum(r > 1.02 for r in vs3), 'l3': sum(r < 0.98 for r in vs3),
        'by_n': {k: gm(v) for k, v in by_n.items()},
    }

sm, sz = stats(m4), stats(z5)
print(f"METRIC r5_xarch_gm3={gm(sm['vs3'] + sz['vs3']):.4f}")
print(f"METRIC r5_xarch_gm2={gm(sm['vs2'] + sz['vs2']):.4f}")
print(f"METRIC r5_m4_gm3={sm['gm3']:.4f}  (W/L: {sm['w3']}W/{sm['l3']}L)")
print(f"METRIC r5_z5_gm3={sz['gm3']:.4f}  (W/L: {sz['w3']}W/{sz['l3']}L)")
print(f"METRIC r5_m4_by_n=10k:{sm['by_n'][10000]:.3f} 100k:{sm['by_n'][100000]:.3f} 1m:{sm['by_n'][1000000]:.3f} 10m:{sm['by_n'][10000000]:.3f} 100m:{sm['by_n'][100000000]:.3f}")
print(f"METRIC r5_z5_by_n=10k:{sz['by_n'][10000]:.3f} 100k:{sz['by_n'][100000]:.3f} 1m:{sz['by_n'][1000000]:.3f} 10m:{sz['by_n'][10000000]:.3f} 100m:{sz['by_n'][100000000]:.3f}")
print(f"METRIC ws_bytes={ws} ({ws/1024:.1f} KiB)")
print("--- Per-cell (ns/key: tiger vs min(nfss,c5,lm2)) ---")
for c in sm['cells']:
    d, t, n = c
    mt, mb = m4[(*c,'tiger')], min(m4[(*c,'nfss')], m4[(*c,'classic5')], m4[(*c,'lowmem2')])
    zt, zb = z5[(*c,'tiger')], min(z5[(*c,'nfss')], z5[(*c,'classic5')], z5[(*c,'lowmem2')])
    lbl = f"{d}:{t}" if t != 'u64' else d
    print(f"  {lbl:18s} {n:>9} | M4 {mt:5.2f}/{mb:5.2f} ({mb/mt:.2f}x) | Z5 {zt:5.2f}/{zb:5.2f} ({zb/zt:.2f}x)")
PY
