#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TIGER_DIR="$ROOT/tiger"
VERIFY_DIR="$TIGER_DIR/verify"

if command -v zig >/dev/null 2>&1; then
  ZIG=(zig)
elif command -v mise >/dev/null 2>&1; then
  ZIG=(mise exec -- zig)
else
  echo "ERROR: zig not found on PATH (and mise is unavailable)" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== 1. Build ReleaseSafe libnfss_tiger_safe.a & generate real execution traces ==="
cd "$ROOT"
"${ZIG[@]}" build-obj "$TIGER_DIR/src/nfss_tiger.zig" -O ReleaseSafe -mcpu=native -femit-bin="$TMP_DIR/nfss_tiger_safe.o"
ar rcs "$TMP_DIR/libnfss_tiger_safe.a" "$TMP_DIR/nfss_tiger_safe.o"
"${ZIG[@]}" build-exe "$TIGER_DIR/src/conform_traces.zig" "$TMP_DIR/libnfss_tiger_safe.a" -O ReleaseSafe -mcpu=native -lc -femit-bin="$TMP_DIR/conform_traces"
"$TMP_DIR/conform_traces"

cd "$VERIFY_DIR"

echo ""
echo "=== 2. Exhaustive TLA+ Model Checking (Valid Specs: Safety + Liveness) ==="
for spec in BlockScatter TlsWorkspaceCanary WorkStack CookKimExtract CdfMonotonicity SplitOrdered; do
  echo "--- Checking ${spec}.tla (${spec}.cfg) ---"
  npx -y everystate -workers auto -json "${spec}.tla" | tail -n 1
done

echo ""
echo "=== 3. Negative Mutation Verification (Broken Configs MUST Fail with Exit 12) ==="
for spec in BlockScatter TlsWorkspaceCanary WorkStack CookKimExtract CdfMonotonicity SplitOrdered; do
  echo "--- Checking ${spec}.tla (${spec}Broken.cfg) ---"
  set +e
  out="$(npx -y everystate -workers auto -json -config "${spec}Broken.cfg" "${spec}.tla" | tail -n 1)"
  rc=$?
  set -e
  echo "exit=$rc result=${out:0:180}..."
  if [ "$rc" -ne 12 ]; then
    echo "ERROR: Expected broken mutation ${spec}Broken.cfg to fail with exit 12, got $rc!"
    exit 1
  fi
done

echo ""
echo "=== 4. Real-Code Trace Conformance (everystate conform) ==="
echo "--- TlsWorkspaceCanary: real mixed-type C ABI trace (expect exit 0) ---"
npx -y everystate conform -trace traces/tls_ok.jsonl TlsWorkspaceCanary.tla
echo "--- TlsWorkspaceCanary: negative v8 broken trace vs valid spec (expect exit 20) ---"
set +e
npx -y everystate conform -trace traces/tls_broken_v8.jsonl TlsWorkspaceCanary.tla
rc=$?; set -e; [ "$rc" -eq 20 ] || { echo "Expected exit 20, got $rc"; exit 1; }
echo "--- TlsWorkspaceCanary: negative v8 broken trace vs broken spec (expect exit 12) ---"
set +e
npx -y everystate conform -trace traces/tls_broken_v8.jsonl -config TlsWorkspaceCanaryBroken.cfg TlsWorkspaceCanary.tla
rc=$?; set -e; [ "$rc" -eq 12 ] || { echo "Expected exit 12, got $rc"; exit 1; }

echo "--- BlockScatterReal: REAL Zig scatter.zig N=70,K=32,B=3 overflow run (expect exit 0) ---"
npx -y everystate conform -hidden 90 -trace traces/scatter_real_overflow_ok.jsonl -config BlockScatterReal.cfg BlockScatterReal.tla

echo "--- CookKimExtract: mid-unwind bailout restore trace (expect exit 0) ---"
npx -y everystate conform -trace traces/cookkim_bailout_ok.jsonl CookKimExtract.tla
echo "--- CookKimExtract: negative lost-key trace vs valid spec (expect exit 20) ---"
set +e
npx -y everystate conform -trace traces/cookkim_lost_key.jsonl CookKimExtract.tla
rc=$?; set -e; [ "$rc" -eq 20 ] || { echo "Expected exit 20, got $rc"; exit 1; }
echo "--- CookKimExtract: negative lost-key trace vs broken spec (expect exit 12) ---"
set +e
npx -y everystate conform -trace traces/cookkim_lost_key.jsonl -config CookKimExtractBroken.cfg CookKimExtract.tla
rc=$?; set -e; [ "$rc" -eq 12 ] || { echo "Expected exit 12, got $rc"; exit 1; }

echo "--- WorkStack: stagnant-pass fallback + largest-deepest split trace (expect exit 0) ---"
npx -y everystate conform -trace traces/workstack_ok.jsonl WorkStack.tla

echo ""
echo "=== ALL FORMAL VERIFICATION, NEGATIVE MUTATION, AND TRACE CONFORMANCE CHECKS PASSED ==="
