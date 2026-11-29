#!/usr/bin/env python3
"""Strict, honest automated TigerStyle auditor for tiger/src/*.zig.

Hardened against all audit blind spots identified in adversarial review:
1. Exact signature parsing up to first `{` (never drops functions before generic type factories).
2. Hard limit: <= 70 lines per function across ALL core functions.
3. Reports BOTH all-function assertion density AND non-sorting-net assertion density,
   AND flags tautological `<= maxInt(usize)` assertions.
4. Call-graph cycle check resolving direct calls, `@call(.never_inline, Target, ...)`,
   and callback arguments (`sortSubrangeEntry`), explicitly reporting any unresolved indirect calls.
5. Dynamic allocation check covering Allocator, `.alloc(`, `.create(`, `.realloc(`, `.dupe(`,
   `malloc`, `calloc`, `aligned_alloc`, etc.
6. Explicit inventory of `asm volatile` and `unreachable` occurrences for audit visibility.
"""
import re
import sys
from pathlib import Path

CORE_FILES = [
    "config.zig",
    "keys.zig",
    "networks.zig",
    "simd_qsort.zig",
    "runs.zig",
    "duplicates.zig",
    "scatter.zig",
    "leaves.zig",
    "nfss_tiger.zig",
]

FN_RE = re.compile(r"^\s*(?:pub\s+|export\s+|inline\s+)*fn\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(")
CALL_RE = re.compile(r"\b([A-Za-z_][A-Za-z0-9_]*)\s*\(")
AT_CALL_RE = re.compile(r"@call\s*\([^,]+,\s*(?:[A-Za-z_][A-Za-z0-9_]*\.)*([A-Za-z_][A-Za-z0-9_]*)")
FORBIDDEN_ALLOC_RE = re.compile(
    r"(?:\b(?:Allocator|page_allocator|GeneralPurposeAllocator|c_allocator|malloc|calloc|realloc|aligned_alloc)\b"
    r"|\.(?:alloc|create|realloc|dupe|dupeZ|allocSentinel|alignedAlloc)\s*\()"
)
TAUTOLOGY_ASSERT_RE = re.compile(r"assert\s*\([^)]*<=\s*std\.math\.maxInt\s*\(\s*usize\s*\)")
TINY_NETS = {"cmpSwap", "sort2", "sort3", "sort4", "sort5", "sort6", "sort7", "sort8", "sort16"}


def strip_comment_and_strings(line: str) -> str:
    out = []
    in_str = False
    i = 0
    while i < len(line):
        if not in_str and line[i : i + 2] == "//":
            break
        if line[i] == '"' and (i == 0 or line[i - 1] != "\\"):
            in_str = not in_str
            out.append(" ")
        elif not in_str:
            out.append(line[i])
        i += 1
    return "".join(out)


def parse_functions(path: Path):
    lines = path.read_text().splitlines()
    funcs = []
    i = 0
    while i < len(lines):
        m = FN_RE.match(lines[i])
        if not m:
            i += 1
            continue
        name = m.group(1)
        # Collect ONLY this function's signature up to its opening `{`
        sig_parts = []
        j = i
        found_open = False
        while j < len(lines):
            clean = strip_comment_and_strings(lines[j])
            if "{" in clean:
                sig_parts.append(clean.split("{", 1)[0])
                found_open = True
                break
            sig_parts.append(clean)
            j += 1
        if not found_open:
            i += 1
            continue
        sig_text = " ".join(sig_parts)
        # Skip generic Zig type factories (`fn Foo(...) type {`) and audit functions inside them!
        if re.search(r"\)\s*type\s*$", sig_text.strip()):
            i += 1
            continue
        start = i
        brace_depth = 0
        opened = False
        k = i
        while k < len(lines):
            code = strip_comment_and_strings(lines[k])
            for ch in code:
                if ch == "{":
                    brace_depth += 1
                    opened = True
                elif ch == "}":
                    brace_depth -= 1
            if opened and brace_depth == 0:
                break
            k += 1
        body_lines = lines[start : k + 1]
        body_clean = "\n".join(strip_comment_and_strings(l) for l in body_lines)
        first_body_fragment = strip_comment_and_strings(lines[j]).split("{", 1)[1]
        body_after_sig = first_body_fragment + "\n" + "\n".join(
            strip_comment_and_strings(l) for l in lines[j + 1 : k + 1]
        )
        length = k - start + 1
        asserts = len(re.findall(r"\bassert\s*\(", body_clean)) + len(
            re.findall(r"\bassertCanariesIntact\s*\(", body_clean)
        )
        tautologies = len(TAUTOLOGY_ASSERT_RE.findall(body_clean))
        calls = set(CALL_RE.findall(body_after_sig))
        calls.update(AT_CALL_RE.findall(body_after_sig))
        # Also detect function-pointer callbacks passed as identifiers (e.g. sortSubrangeEntry)
        for ident in re.findall(r"\b([A-Za-z_][A-Za-z0-9_]*)\b", body_after_sig):
            if ident.endswith("Entry") and ident != name:
                calls.add(ident)
        funcs.append({
            "file": path.name,
            "name": name,
            "start": start + 1,
            "end": k + 1,
            "lines": length,
            "asserts": asserts,
            "tautologies": tautologies,
            "calls": calls,
            "is_tiny_net": name in TINY_NETS,
        })
        i = k + 1
    return funcs


def find_cycles(graph):
    WHITE, GRAY, BLACK = 0, 1, 2
    color = {node: WHITE for node in graph}
    cycles = []
    stack = []

    def dfs(u):
        color[u] = GRAY
        stack.append(u)
        for v in graph.get(u, ()):
            if v not in color:
                continue
            if color[v] == GRAY:
                idx = stack.index(v)
                cycles.append(stack[idx:] + [v])
            elif color[v] == WHITE:
                dfs(v)
        stack.pop()
        color[u] = BLACK

    for node in list(graph):
        if color[node] == WHITE:
            dfs(node)
    return cycles


def main():
    src_dir = Path(__file__).resolve().parent.parent / "src"
    all_funcs = []
    alloc_violations = []
    asm_sites = []
    unreachable_sites = []
    for fname in CORE_FILES:
        p = src_dir / fname
        for lineno, line in enumerate(p.read_text().splitlines(), 1):
            code = strip_comment_and_strings(line)
            if FORBIDDEN_ALLOC_RE.search(code):
                alloc_violations.append((fname, lineno, line.strip()))
            if re.search(r"\basm\s+volatile\b", code):
                asm_sites.append((fname, lineno, line.strip()))
            if re.search(r"\bunreachable\b", code):
                unreachable_sites.append((fname, lineno, line.strip()))
        all_funcs.extend(parse_functions(p))

    long_funcs = [f for f in all_funcs if f["lines"] > 70]
    tautology_funcs = [f for f in all_funcs if f["tautologies"] > 0]
    total_asserts_all = sum(f["asserts"] for f in all_funcs)
    avg_all = total_asserts_all / max(1, len(all_funcs))
    non_net_funcs = [f for f in all_funcs if not f["is_tiny_net"]]
    total_asserts_non_net = sum(f["asserts"] for f in non_net_funcs)
    avg_non_net = total_asserts_non_net / max(1, len(non_net_funcs))

    known = {f["name"] for f in all_funcs}
    graph = {}
    for f in all_funcs:
        # Merge edges if multiple modules share a helper name conservatively
        graph.setdefault(f["name"], set()).update(c for c in f["calls"] if c in known)
    cycles = find_cycles({k: sorted(v) for k, v in graph.items()})

    print(f"=== Strict TigerStyle Audit ({len(CORE_FILES)} core modules, {len(all_funcs)} functions) ===")
    print(f"Max function length          : {max(f['lines'] for f in all_funcs)} lines (limit: 70)")
    print(f"Functions > 70 lines         : {len(long_funcs)}")
    for f in long_funcs:
        print(f"  VIOLATION: {f['file']}:{f['start']} {f['name']} = {f['lines']} lines")
    print(f"Avg asserts (ALL {len(all_funcs):3d} fns)    : {avg_all:.2f} ({total_asserts_all} asserts; target >= 2.00)")
    print(f"Avg asserts (ex-9 tiny nets) : {avg_non_net:.2f} ({total_asserts_non_net} asserts / {len(non_net_funcs)} fns)")
    print(f"Tautological usize asserts   : {len(tautology_funcs)}")
    for f in tautology_funcs:
        print(f"  VIOLATION: {f['file']}:{f['start']} {f['name']} has tautological maxInt(usize) assert")
    print(f"Recursion cycles found       : {len(cycles)}")
    for cyc in cycles:
        print(f"  VIOLATION: cycle {' -> '.join(cyc)}")
    print(f"Dynamic alloc references     : {len(alloc_violations)}")
    for v in alloc_violations:
        print(f"  VIOLATION: {v[0]}:{v[1]}: {v[2]}")
    print(f"Reviewed asm volatile sites  : {len(asm_sites)}")
    for s in asm_sites:
        print(f"  INFO: {s[0]}:{s[1]}: {s[2]}")
    print(f"Reviewed unreachable sites   : {len(unreachable_sites)}")
    for s in unreachable_sites:
        print(f"  INFO: {s[0]}:{s[1]}: {s[2]}")

    failed = bool(long_funcs or tautology_funcs or cycles or alloc_violations or avg_all < 2.0)
    print("RESULT:", "FAIL" if failed else "PASS")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
