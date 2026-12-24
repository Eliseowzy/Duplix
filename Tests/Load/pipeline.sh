#!/bin/bash
# Compare the two pinned revisions without modifying the working source tree.
set -euo pipefail
cd "$(dirname "$0")/../.."
ulimit -c 0
work="$(bash Tests/Load/Pipeline/build.sh)"
echo "Media evidence $work"
node Tests/Load/Pipeline/measure.mjs "$work" 120 | tee "$work/pipeline.log"
