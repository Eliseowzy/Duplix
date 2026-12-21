#!/bin/bash
# Live verification against a configured realtime model. Not run in CI.
# --ping / --tool-ping test realtime protocol without touching the desktop;
# a goal string operates the actual desktop (keep hands off mouse and keyboard).
# Supports DUPLIX_SERVICE=gemini|qwen|openai|deepseek, DUPLIX_MODEL, DUPLIX_EFFORT, DUPLIX_TRACE_DIR and service API keys.
set -eu
cd "$(dirname "$0")/../.."
./scripts/build-rust.sh
swift build
bin="$(swift build --show-bin-path)"
bash scripts/compile-probe.sh "$bin" \
  Sources/Duplix/{Accessibility,ActionReview,Desktop,Transport,Screen,History,Operator,OperatorTools}.swift Tests/Live/Live.swift -o .build/live-test
if [[ "${1:-}" == "--build-only" ]]; then
  exit 0
fi
.build/live-test "${1:?expected --ping, --tool-ping, or a goal string}"
