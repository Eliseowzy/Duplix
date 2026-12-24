#!/bin/bash
set -euo pipefail
src="$(cd "$(dirname "$0")" && pwd)"
work="$(cd "$1" && pwd)"
test -f "$work/probe-tree"
for version in 85a4653 89c43b8; do
    tree="$work/$version"
    bin="$(mktemp -d "$work/swift.XXXXXX")"
    cp -R "$tree/Sources" "$bin/"
    python3 "$src/swift.py" "$bin"
    (
        cd "$bin"
        flags=(-target "$(uname -m)-apple-macos14.0" -parse-as-library -I Sources/CDuplix -L "$tree")
        swiftc "${flags[@]}" -emit-module -emit-object -whole-module-optimization -module-name DuplixCore \
            -swift-version 6 Sources/DuplixCore/*.swift "$src/Trace.swift" -o DuplixCore.o
        swiftc "${flags[@]}" -I . DuplixCore.o \
            Sources/Duplix/{Accessibility,ActionReview,Desktop,Transport,Screen,History,Operator,OperatorTools,Microphone}.swift \
            "$src/Driver.swift" -o "$tree/probe"
    )
done
