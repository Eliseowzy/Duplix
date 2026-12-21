#!/bin/bash
set -euo pipefail
output="${1:-.build/app}"
mkdir -p "$output"
app="$(cd "$output" && pwd)/Duplix.app"
cd "$(dirname "$0")"
./scripts/lint.sh --static
case "${DUPLIX_ARCH:-$(uname -m)}" in
  arm64) archs=(--arch arm64) ;;
  x64|x86_64) archs=(--arch x86_64) ;;
  universal) archs=(--arch arm64 --arch x86_64) ;;
  *) echo "unsupported arch: ${DUPLIX_ARCH:-}" >&2; exit 2 ;;
esac
./scripts/build-rust.sh
product=Duplix
swift build -c release "${archs[@]}" --product "$product"
bin="$(swift build -c release "${archs[@]}" --show-bin-path)"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/$product" "$app/Contents/MacOS/$product"
cp Info.plist "$app/Contents/Info.plist"
cp Assets/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp LICENSE "$app/Contents/Resources/LICENSE"
if [[ -n "${DUPLIX_SIGNING_IDENTITY:-}" ]]; then
  identity="$DUPLIX_SIGNING_IDENTITY"
else
  identity="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p; s/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -n 1 || true)"
  identity="${identity:--}"
fi
timestamp=--timestamp
if [[ "$identity" == "-" ]]; then timestamp=--timestamp=none; fi
codesign --force --options runtime "$timestamp" --sign "$identity" --entitlements Audio.entitlements "$app"
codesign --verify --strict "$app"
echo "Built $app (signed with: $identity)"
