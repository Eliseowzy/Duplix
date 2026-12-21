#!/bin/bash
# Drives a throwaway window with real CGEvents. Needs Accessibility and Screen Recording
# for the terminal running it. Do not touch the mouse or keyboard for ~10 seconds.
set -eu
cd "$(dirname "$0")/../.."
./scripts/build-rust.sh
swift build
bin="$(swift build --show-bin-path)"
bash scripts/compile-probe.sh "$bin" \
  Sources/Duplix/{Accessibility,ActionReview,Desktop,Transport}.swift Tests/Interaction/Probe.swift -o .build/interaction-test
if [[ "${1:-}" == "--build-only" ]]; then
  exit 0
fi
.build/interaction-test
