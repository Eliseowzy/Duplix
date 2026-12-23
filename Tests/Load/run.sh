#!/bin/bash
# Both trees need the debug Swift build and native Rust archive used in lint.
set -euo pipefail
cd "$(dirname "$0")/../.."
candidate="$PWD"
baseline="$(cd "${1:?path to built baseline}" && pwd)"
driver="$candidate/Tests/Load/Media.swift"
work="$(mktemp -d "$candidate/.build/media.XXXXXX")"
echo "media logs: $work"
for revision in baseline candidate; do
    tree="$candidate"
    if [[ "$revision" == baseline ]]; then tree="$baseline"; fi
    (cd "$tree"; bash scripts/compile-probe.sh "$tree/.build/debug" "$driver" -o "$work/$revision")
    for i in 1 2 3; do "$work/$revision" > "$work/$revision-$i.json"; done
done
python3 - "$work" <<'PY'
import json, pathlib, sys, statistics
root=pathlib.Path(sys.argv[1])
def report(label):
    trials=[json.loads(f.read_text()) for f in sorted(root.glob(label+"-*.json"))]
    assert len(trials)==3
    result={k:statistics.median(t[k] for t in trials) for k in trials[0]}
    result["worstPeak"]=max(t["peak"] for t in trials)
    print(label,result)
    return result["worstPeak"]
base=report("baseline")
current=report("candidate")
print(f"peak ratio {current/base:.4f}")
if current>1.20*base: raise SystemExit("media peak exceeds predeclared 20% limit")
PY
bash scripts/compile-probe.sh "$candidate/.build/debug" Tests/Load/Stop.swift -o "$work/stop"
"$work/stop"
