#!/bin/bash
# Compare the two pinned revisions without modifying the working source tree.
set -euo pipefail
cd "$(dirname "$0")/../.."
ulimit -c 0
candidate="$(git rev-parse --short=7 --verify "${1:-HEAD}^{commit}")"
[[ "$candidate" =~ ^[0-9a-f]{7,40}$ && "$candidate" != 85a4653 ]]
work="$(bash Tests/Load/Pipeline/build.sh "$candidate")"
echo "Media evidence $work"
node Tests/Load/Pipeline/measure.mjs "$work" 120 "$candidate" | tee "$work/pipeline.log"
