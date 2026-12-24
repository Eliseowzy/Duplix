#!/bin/bash
# Local artifacts only. The two source trees must be clean git exports.
set -euo pipefail
cd "$(dirname "$0")/../.."
out="$PWD/dist"
mkdir -p "$out" .build
work="$(mktemp -d "$PWD/.build/bundle.XXXXXX")"
echo "validation directory $work"
package() {
    local app="$1" name="$2"
    local zip="$out/$name.zip"
    if [[ ! -e "$zip" ]]; then ditto -c -k --keepParent "$app" "$zip"; fi
    ditto -x -k "$zip" "$work/$name"
    local copy="$work/$name/Duplix.app"
    codesign --verify --strict "$copy"
    cmp "$copy/Contents/Resources/LICENSE" LICENSE
    cmp "$app/Contents/MacOS/Duplix" "$copy/Contents/MacOS/Duplix"
    local cpus
    cpus="$(lipo -archs "$copy/Contents/MacOS/Duplix")"
    [[ "$cpus" == "arm64 x86_64" || "$cpus" == "x86_64 arm64" ]]
    echo "$name strict signature, arm64+x86_64, license, extraction PASS"
    (cd "$out"; shasum -a 256 "$name.zip")
}
candidate="Duplix-embedded-$3-universal"
package "$1" "$candidate"
package "$2" "Duplix-baseline-85a4653-universal"
bin="$work/$candidate/Duplix.app/Contents/MacOS/Duplix"
for cpu in arm64 x86_64; do
    /usr/bin/arch "-$cpu" "$bin" --runtime-self-test
    echo "$cpu runtime PASS"
done
node Tests/Acceptance/companion.mjs "$bin"
mkdir "$work/probe"
"$4" --recovery-probe ask "$work/probe" && exit 1 || test "$?" = 73
task=1434EFCB-32CC-4011-8910-D1229B275CBF
run=ECDBB086-5B88-41F0-A72B-A5D39113DF8D
journal="$work/probe/recovery/"$task"_"$run".sqlite"
cp "$journal" "$work/before"
"$bin" --inspect-log "$task" "$journal" >"$work/inspection.json"
python3 - "$work/inspection.json" "$run" <<'PY'
import json,sys
assert json.load(open(sys.argv[1])) == {"run":sys.argv[2],"attempts":0,"unsafe":False,"details":[]}
PY
"$bin" --lookup-log "$task" "$run" "$journal" >"$work/linked.json"
cmp "$work/inspection.json" "$work/linked.json"
if "$bin" --lookup-log "$task" "$task" "$journal" >"$work/unlinked"; then exit 1; else test "$?" = 1; fi
test ! -s "$work/unlinked"
echo "PASS original command lookup, rejected wrong command"
if "$bin" --inspect-log "$run" "$journal" >"$work/rejected"; then exit 1; else test "$?" = 1; fi
test ! -s "$work/rejected"
cmp "$journal" "$work/before"
echo "PASS matching inspection, rejected wrong task, unchanged database"
