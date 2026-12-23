#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$PATH:$HOME/.cargo/bin"
case "${DUPLIX_ARCH:-$(uname -m)}" in
  arm64) targets=(aarch64) ;;
  x64|x86_64) targets=(x86_64) ;;
  universal) targets=(aarch64 x86_64) ;;
  *) exit 2 ;;
esac
libs=()
for cpu in "${targets[@]}"; do
  target="$cpu-apple-darwin"
  MACOSX_DEPLOYMENT_TARGET=14.0 cargo build -p duplix-ffi --locked --target-dir target --target "$target" --release
  libs+=("target/$target/release/libduplix_ffi.a")
done
out=".build/rust"
mkdir -p "$out"
lib="$out/libduplix_core.a"
tmp="$(mktemp "$out/archive.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
lipo -create "${libs[@]}" -output "$tmp"
if ! cmp -s "$tmp" "$lib"; then
  mv "$tmp" "$lib"
  # SwiftPM does not track changes to archives behind -L.
  touch Sources/DuplixCore/Rust.swift
fi
