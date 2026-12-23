#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
./scripts/build-rust.sh
swift build
bin="$(swift build --show-bin-path)"
bash scripts/compile-probe.sh "$bin" \
  Sources/Duplix/{Accessibility,ActionReview,Desktop,Transport,Screen,History,Operator,OperatorTools,Microphone,Assistant,AssistantSettings,Companion}.swift \
  Tests/G2/{Simulation,RecoveryProbe}.swift -o .build/g2-host
if [[ "${1:-}" == "--build-only" ]]; then exit 0; fi
cd prototypes/even-g2
DUPLIX_SIMULATION_UI=1 DUPLIX_SIMULATION=1 npm start
