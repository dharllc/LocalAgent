#!/bin/sh
# Coverage gate. Run after `swift test --enable-code-coverage`.
#
# SwiftPM builds one test bundle per test target and its own JSON export only covers the
# first, so this exports from every bundle against the merged profile and hands the result
# to coverage.py. Arguments are passed through (module names to restrict the check).
set -e
cd "$(dirname "$0")/.."

codecov_dir=$(dirname "$(swift test --show-codecov-path)")
products=$(dirname "$codecov_dir")
profile="$codecov_dir/default.profdata"
[ -f "$profile" ] || { echo "FAIL  no coverage profile at $profile (run swift test --enable-code-coverage first)"; exit 1; }

objects=""
for bundle in "$products"/*.xctest; do
  binary="$bundle/Contents/MacOS/$(basename "$bundle" .xctest)"
  [ -f "$binary" ] || continue
  if [ -z "$objects" ]; then objects="$binary"; else objects="$objects -object $binary"; fi
done
[ -n "$objects" ] || { echo "FAIL  no test bundles in $products"; exit 1; }

merged="$codecov_dir/merged.json"
# shellcheck disable=SC2086
xcrun llvm-cov export -instr-profile "$profile" $objects > "$merged"
exec ./scripts/coverage.py "$merged" "$@"
