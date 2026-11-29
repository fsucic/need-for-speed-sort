#!/usr/bin/env bash
set -euo pipefail

TIGER_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MAX_WS="${MAX_WS:-917504}"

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

echo "=== 1. TigerStyle Audit ==="
python3 "$TIGER_DIR/scripts/audit_tigerstyle.py"

echo ""
echo "=== 2. Build Static Library & Workspace Budget Check (<= ${MAX_WS} B) ==="
cd "$TIGER_DIR"
"${ZIG[@]}" build -Doptimize=ReleaseFast
LIB="$TIGER_DIR/zig-out/lib/libnfss_tiger.a"
INC="$TIGER_DIR/include"

cat > "$TMP_DIR/ws_check.c" << 'EOF'
#include <stdio.h>
#include "nfss_tiger.h"
int main(void) { printf("%zu\n", nfss_tiger_workspace_bytes_u64()); return 0; }
EOF
cc -O2 -I"$INC" "$TMP_DIR/ws_check.c" "$LIB" -o "$TMP_DIR/ws_check"
WS_BYTES="$("$TMP_DIR/ws_check")"
echo "Workspace bytes: $WS_BYTES (limit: $MAX_WS)"
if [ "$WS_BYTES" -gt "$MAX_WS" ]; then
  echo "FAIL: workspace $WS_BYTES exceeds $MAX_WS" >&2
  exit 1
fi

if [ "$(uname -s)" = "Darwin" ]; then
  echo ""
  echo "=== 3. Zero-Allocation Proof (macOS malloc_logger) ==="
  cc -O2 -I"$INC" "$TIGER_DIR/tests/zero_alloc.c" "$LIB" -o "$TMP_DIR/zero_alloc"
  "$TMP_DIR/zero_alloc"
fi

echo ""
echo "=== 4. ReleaseSafe Adversarial & Comptime Proof Suite ==="
"${ZIG[@]}" build test

if [ "${1:-}" = "--all" ]; then
  echo ""
  echo "=== 5. Deterministic VOPR Fuzzer ==="
  "${ZIG[@]}" build fuzz

  echo ""
  echo "=== 6. TLA+ Formal Verification & Trace Conformance ==="
  bash "$TIGER_DIR/verify/run.sh"
fi

echo ""
echo "ALL CHECKS PASSED!"
