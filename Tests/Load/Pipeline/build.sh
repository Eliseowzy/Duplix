#!/bin/bash
# Compile only disposable exports. No app installation or external dependencies.
set -euo pipefail
cd "$(dirname "$0")/../../.."
export PATH="$HOME/.cargo/bin:$PATH"
src="$PWD/Tests/Load/Pipeline"
mkdir -p .build
work="$(mktemp -d "$PWD/.build/pipeline.XXXXXX")"
echo "$work"
touch "$work/probe-tree"
export CARGO_TARGET_DIR="$work/target"
export MACOSX_DEPLOYMENT_TARGET=14.0
for version in 85a4653 "$1"; do
    tree="$work/$version"
    mkdir "$tree"
    git archive "$version" Cargo.toml Cargo.lock crates Sources | tar -x -C "$tree"
    python3 "$src/prepare.py" "$tree"
    rust=duplix-ffi
    if [[ "$version" = 85a4653 ]]; then rust=duplix-core; fi
    (cd "$tree" && cargo build --locked --offline -p "$rust" --release)
    cp "$work/target/release/lib${rust//-/_}.a" "$tree/libduplix_core.a"
done
bash "$src/swift.sh" "$work" "$1"
