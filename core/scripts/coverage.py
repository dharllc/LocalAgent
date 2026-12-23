#!/usr/bin/env python3
"""Coverage gate: every gated source file must have 100% line coverage.

Usage: scripts/coverage.sh [Module ...]   (which calls: coverage.py <export.json> [Module ...])

Reads an llvm-cov export JSON covering every test bundle (coverage.sh produces it). With module
names, only files under Sources/<Module>/ are checked (useful while working on one module).
Files matching a pattern in scripts/coverage-exclusions.txt are reported but not gated.
Exits non-zero if any gated file is below 100%, or if a gated module has no files.
"""
import fnmatch
import json
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EXCLUSIONS = os.path.join(ROOT, "scripts", "coverage-exclusions.txt")


def load_exclusions():
    patterns = []
    with open(EXCLUSIONS) as handle:
        for line in handle:
            line = line.split("#", 1)[0].strip()
            if line:
                patterns.append(line)
    return patterns


def uncovered_regions(segments):
    """Start positions (line:col) of code regions that never ran."""
    regions = []
    for line, col, count, has_count, _is_entry, is_gap in segments:
        if has_count and count == 0 and not is_gap:
            regions.append(f"{line}:{col}")
    return regions


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    with open(sys.argv[1]) as handle:
        export = json.load(handle)
    modules = sys.argv[2:]
    exclusions = load_exclusions()

    gated, excluded = [], []
    for entry in export["data"][0]["files"]:
        path = os.path.relpath(os.path.realpath(entry["filename"]), os.path.realpath(ROOT))
        if not path.startswith("Sources" + os.sep):
            continue
        if modules and path.split(os.sep)[1] not in modules:
            continue
        lines = entry["summary"]["lines"]
        row = (path, lines["covered"], lines["count"], entry.get("segments", []))
        if any(fnmatch.fnmatch(path, pattern) for pattern in exclusions):
            excluded.append(row)
        else:
            gated.append(row)

    failures = [row for row in gated if row[1] < row[2]]
    covered = sum(row[1] for row in gated)
    total = sum(row[2] for row in gated)

    for path, file_covered, file_total, segments in sorted(failures):
        print(f"FAIL  {path}: {file_covered}/{file_total} lines")
        regions = uncovered_regions(segments)
        if regions:
            print(f"      uncovered regions start at: {', '.join(regions[:40])}")
    if excluded:
        ex_covered = sum(row[1] for row in excluded)
        ex_total = sum(row[2] for row in excluded)
        percent = 100.0 * ex_covered / ex_total if ex_total else 100.0
        print(f"note  {len(excluded)} excluded files (not gated): {ex_covered}/{ex_total} lines, {percent:.1f}%")
    scope = ", ".join(modules) if modules else "all modules"
    if not gated:
        print(f"FAIL  no gated source files found for {scope}")
        return 1
    percent = 100.0 * covered / total if total else 100.0
    print(f"{'FAIL' if failures else 'ok  '}  {scope}: {covered}/{total} lines, {percent:.2f}% across {len(gated)} gated files")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
