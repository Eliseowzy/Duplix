#!/bin/bash
# Use an unlocked, interactive macOS session. Only the app's own synthetic events.
set -euo pipefail
cd "$(dirname "$0")/../.."
zip="${1:?candidate zip required}"
expected="${2:?expected SHA256 required}"
[[ "$(shasum -a 256 "$zip" | cut -d' ' -f1)" == "$expected" ]]
mkdir -p .build
work="$(mktemp -d "$PWD/.build/panel.XXXXXX")"
ditto -x -k "$zip" "$work"
app="$work/Duplix.app"
codesign --verify --strict "$app"
bin="$app/Contents/MacOS/Duplix"
echo "verified $expected"
for cpu in arm64 x86_64; do
    log="$work/$cpu.log"
    /usr/bin/arch "-$cpu" "$bin" --panel-test >"$log" 2>&1 || {
        status=$?
        cat "$log" >&2
        echo "$cpu --panel-test exit=$status" >&2
        exit "$status"
    }
    cat "$log"
    grep -qx 'PASS history, select all, pointer, glow, result cards and reset' "$log"
    if grep -q 'Window responder only' "$log"; then exit 1; fi
    echo "$cpu --panel-test exit=0"
done
