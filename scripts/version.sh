#!/bin/sh
# Read the same release metadata from the root, the package script or the smoke test.
set -eu
cd "$(dirname "$0")/.."
exec node scripts/release.mjs "$@"
