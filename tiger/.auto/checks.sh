#!/usr/bin/env bash
set -euo pipefail
REPO=/Users/voiys/Desktop/code/need-for-speed-sort
MAX_WS="${MAX_WS:-917504}"

echo "=== 1. Strict TigerStyle Audit ==="
python3 "$REPO/tiger/scripts/audit_tigerstyle.py"

echo "=== 2. Workspace Size & Zero-Alloc Gate (<= ${MAX_WS} B) ==="
cd "$REPO/tiger"
zig build-obj src/nfss_tiger.zig -OReleaseFast -mcpu=native -femit-bin=nfss_tiger.o
rm -f libnfss_tiger.a && ar rcs libnfss_tiger.a nfss_tiger.o
cc -O2 -I. test_zero_alloc.c libnfss_tiger.a -o /tmp/tiger_zero_alloc
/tmp/tiger_zero_alloc
cat > /tmp/tiger_ws_chk.c << 'EOF'
#include <stdio.h>
#include "nfss_tiger.h"
int main(void) { printf("%zu\n", nfss_tiger_workspace_bytes_u64()); return 0; }
EOF
WS_BYTES=$(cc -O2 -I. /tmp/tiger_ws_chk.c libnfss_tiger.a -o /tmp/tiger_ws_chk 2>/dev/null && /tmp/tiger_ws_chk)
echo "Workspace bytes: $WS_BYTES (limit: $MAX_WS)"
if [ "$WS_BYTES" -gt "$MAX_WS" ]; then
  echo "FAIL: workspace $WS_BYTES exceeds $MAX_WS" >&2
  exit 1
fi

echo "=== 3. ReleaseSafe Adversarial Suite ==="
zig build-exe src/test_adversarial.zig -OReleaseSafe -femit-bin=/tmp/tiger_adv
/tmp/tiger_adv

echo "=== 4. All-34 + 8 Edge/IEEE Bit-Exact Checks (u64,i64,u32,f64) ==="
DISTS=(uniform sorted reverse organpipe normal nearlysorted fewunique exponential clustered sosd_lognormal sosd_normal sosd_dense sosd_sparse books fb osm wiki dup300 dup1000 dup10000 organpipe_overlap organpipe_mirror runs2 runs16 runs1000keys tail1 tail10 tail40 nearlysorted5 heavytail sentinel span1e19 span1p3e12 signednormal)
printf '%s\0' "${DISTS[@]}" | xargs -0 -P 8 -n 1 /tmp/vs_r5_mac/nfsbench_r5 --check --algos tiger --type u64,i64,u32,f64 --n 1,2,17,1000,10000 --runs 1 --data "$REPO/bench/data" --dist
for d in edge_equal edge_two edge_top edge_bottom; do
  /tmp/vs_r5_mac/nfsbench_r5 --check --algos tiger --type u64,i64,u32,f64 --n 1,2,17,1000,10000 --runs 1 --dist "$d"
done
for d in edge_wide edge_denorm edge_ieee edge_nan; do
  /tmp/vs_r5_mac/nfsbench_r5 --check --algos tiger --type f64 --n 1,2,17,1000,10000 --runs 1 --dist "$d"
done

echo "=== 5. TLA+ Formal Proofs & Trace Conformance ==="
bash "$REPO/tiger/verify/run_verify.sh"
echo "ALL CHECKS PASSED!"
