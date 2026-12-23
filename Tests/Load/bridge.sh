#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
baseline="$(cd "$1" && pwd)"
candidate="$PWD"
work="$(mktemp -d "$candidate/.build/bridge.XXXXXX")"
for revision in baseline candidate; do
    tree="$candidate"
    if [[ "$revision" == baseline ]]; then tree="$baseline"; fi
    (
        cd "$tree"
        swiftc -swift-version 6 -parse-as-library -target "$(uname -m)-apple-macos14.0" \
            -I Sources/CDuplix -L .build/rust Sources/DuplixCore/*.swift \
            "$candidate/Tests/Load/Bridge.swift" -o "$work/$revision"
        "$work/$revision" | tee "$work/$revision.log"
    )
done
cmp "$work/baseline.log" "$work/candidate.log"
echo "PASS matching ABI borrow, reply and release counts"
