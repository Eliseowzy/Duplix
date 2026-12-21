#!/bin/bash
# Link a standalone probe against the debug build produced by SwiftPM.
set -euo pipefail
bin="${1:?expected SwiftPM bin directory}"
shift
if [[ -f "$bin/DuplixCore.o" ]]; then
  core=(-I "$bin" "$bin/DuplixCore.o")
elif [[ -f "$bin/Modules/DuplixCore.swiftmodule" && -d "$bin/DuplixCore.build" ]]; then
  core=(-I "$bin/Modules" "$bin"/DuplixCore.build/*.swift.o)
else
  echo "Cannot find a DuplixCore debug build in $bin" >&2
  exit 1
fi
swiftc -I Sources/CDuplix -L .build/rust -parse-as-library -target "$(uname -m)-apple-macos14.0" "${core[@]}" "$@"
