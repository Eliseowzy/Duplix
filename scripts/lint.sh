#!/bin/bash
# Executable repository invariants for Duplix.
# Keep engineering rules in code (checked on every run) rather than docs or memory.
#
# Usage:
#   ./scripts/lint.sh            # static policy checks + Rust checks + swift test (-warnings-as-errors) + probe compile checks
#   ./scripts/lint.sh --static   # static policy checks only (fast, <1s)
#   ./scripts/lint.sh --protocol # protocol conformance suite (duplix-conformance)
set -euo pipefail

cd "$(dirname "$0")/.."
mode="${1:-all}"
failures=0

fail() {
  echo "LINT FAIL [$1]: $2" >&2
  failures=$((failures + 1))
}

pass() {
  echo "LINT PASS [$1]"
}

# 1. Browser AX enablement flags (AXEnhancedUserInterface / AXManualAccessibility) must only be defined in
#    DuplixCore/AccessibilityTree.swift and toggled inside Duplix/Accessibility.swift with restoreAll() + restoreAfterCrash().
ax_flag_leaks="$(grep -rnE "AXEnhancedUserInterface|AXManualAccessibility" Sources/ crates/ \
  | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' \
  | grep -v "^Sources/DuplixCore/AccessibilityTree\.swift:" \
  | grep -v "^Sources/Duplix/Accessibility\.swift:" || true)"
if [[ -n "$ax_flag_leaks" ]]; then
  echo "$ax_flag_leaks" >&2
  fail "ax-enablement-guarded" "AXEnhancedUserInterface / AXManualAccessibility may only be managed by ManualAccessibilityController."
elif ! grep -q "func restoreAll()" Sources/Duplix/Accessibility.swift || ! grep -q "func restoreAfterCrash()" Sources/Duplix/Accessibility.swift; then
  fail "ax-enablement-restore" "ManualAccessibilityController must implement restoreAll() and restoreAfterCrash()."
elif ! grep -q "restoreAfterCrash()" Sources/Duplix/AppHost.swift || ! grep -q "restoreAll()" Sources/Duplix/AppHost.swift; then
  fail "ax-enablement-lifecycle" "AppHost.swift must invoke restoreAfterCrash() on launch and restoreAll() on terminate."
else
  pass "ax-enablement-guarded"
fi

# 2. Centralize all raw Accessibility IPC inside Sources/Duplix/Accessibility.swift
#    so messaging timeouts, blocked-app checks, and secure-field redaction cannot be bypassed.
#    (AXIsProcessTrusted* permission checks are allowed in UI/permission entrypoints.)
ax_leaks="$(grep -rnE "AXUIElement(Create|Copy|Set|Perform|Get|Is)" Sources/ crates/ \
  | grep -v "^Sources/Duplix/Accessibility\.swift:" || true)"
if [[ -n "$ax_leaks" ]]; then
  echo "$ax_leaks" >&2
  fail "ax-centralized" "All AXUIElement IPC must go through Sources/Duplix/Accessibility.swift."
else
  pass "ax-centralized"
fi

# 3. Ensure Accessibility.swift enforces timeouts and secure-field guards before reading kAXValueAttribute/kAXSelectedTextAttribute.
if ! grep -q "AXUIElementSetMessagingTimeout" Sources/Duplix/Accessibility.swift; then
  fail "ax-timeout-required" "Sources/Duplix/Accessibility.swift must call AXUIElementSetMessagingTimeout."
elif ! grep -q "guard !isSecure else { return nil }" Sources/Duplix/Accessibility.swift; then
  fail "ax-secure-guard" "Sources/Duplix/Accessibility.swift must guard value/selection reads with !isSecure."
else
  pass "ax-timeout-and-secure-guard"
fi

# 4. Centralize all synthetic CGEvent posting inside Sources/Duplix/Desktop.swift and stamp duplixEventTag.
cg_post_leaks="$(grep -rnE "\.post\(tap:|CGEventPost" Sources/ crates/ \
  | grep -v "^Sources/Duplix/Desktop\.swift:" || true)"
if [[ -n "$cg_post_leaks" ]]; then
  echo "$cg_post_leaks" >&2
  fail "cgevent-post-centralized" "Synthetic CGEvent posting is only allowed inside Sources/Duplix/Desktop.swift."
elif ! grep -q "event.setIntegerValueField(.eventSourceUserData, value: duplixEventTag)" Sources/Duplix/Desktop.swift; then
  fail "cgevent-tag-required" "Sources/Duplix/Desktop.swift must stamp duplixEventTag on posted CGEvents."
else
  pass "cgevent-post-centralized"
fi

# 5. Keep production sources free of stray print() calls (only PanelSelfTest.swift's --panel-test PASS line is allowed).
print_leaks="$(grep -rnE "(^|[^a-zA-Z0-9_])print\(" Sources/ crates/ \
  | grep -v "^Sources/Duplix/Windows/PanelSelfTest\.swift:.*PASS " || true)"
if [[ -n "$print_leaks" ]]; then
  echo "$print_leaks" >&2
  fail "no-stray-print" "Avoid stray print() calls in Sources/."
else
  pass "no-stray-print"
fi

# 6. Never commit hardcoded secrets or machine-specific /Users/ paths in Sources/ or Tests/.
secret_leaks="$(grep -rnE "(sk-[A-Za-z0-9]{20,}|AIza[0-9A-Za-z_-]{20,}|/Users/[A-Za-z0-9._-]+/)" Sources/ Tests/ crates/ || true)"
if [[ -n "$secret_leaks" ]]; then
  echo "$secret_leaks" >&2
  fail "no-secrets-or-machine-paths" "Remove hardcoded API keys or personal /Users/ paths from Sources/ and Tests/."
else
  pass "no-secrets-or-machine-paths"
fi

if grep -En 'TaskBudget\(|Narration\(|BatchPolicy\(|StallGuard\(|func (executeBatch|executeAction|endTurn)\(' Sources/Duplix/Operator.swift; then
  fail "one-decision-loop" "Only embedded step may advance Run state."
elif ! grep -q 'try await EmbeddedRun.open(' Sources/Duplix/Operator.swift; then
  fail "embedded-runtime" "Operator must use EmbeddedRun."
else
  pass "one-decision-loop"
fi

step_leaks="$(grep -rnE '(^|[^A-Za-z0-9_.])step\(' crates/*/src Sources \
  | grep -v "^crates/duplix-core/src/" \
  | grep -v "^crates/duplix-shell/src/" \
  | grep -v "^crates/duplix-conformance/" || true)"
if [[ -n "$step_leaks" ]]; then
  echo "$step_leaks" >&2
  fail "protocol-single-step" "Only duplix-shell may call Core step (ARCH-004)."
else
  pass "protocol-single-step"
fi

spec_id_ok=1
for entry in \
  "spec/common.md:COMMON" \
  "spec/agent-execution-model.md:EXEC" \
  "spec/agent-evaluation-model.md:EVAL" \
  "spec/agent-adaptation-model.md:ADAPT"; do
  spec_file="${entry%%:*}"
  spec_prefix="${entry##*:}"
  spec_tags="$(grep -oE '\*\*\[[A-Z]+-R-[0-9.]+-[0-9]+\]\*\*' "$spec_file" || true)"
  spec_bad_prefix="$(printf '%s\n' "$spec_tags" | grep -v "^\*\*\[${spec_prefix}-R-" || true)"
  spec_dups="$(printf '%s\n' "$spec_tags" | sort | uniq -d || true)"
  if [[ -z "$spec_tags" || -n "$spec_bad_prefix" || -n "$spec_dups" ]]; then
    fail "spec-requirement-ids" "$spec_file requirement IDs must exist, use ${spec_prefix}-R- and be unique."
    spec_id_ok=0
  fi
done
if [[ "$spec_id_ok" -eq 1 ]]; then
  pass "spec-requirement-ids"
fi

if [[ "$failures" -gt 0 ]]; then
  echo "Static lint failed with $failures violation(s)." >&2
  exit 1
fi

if [[ "$mode" == "--static" ]]; then
  echo "Static lint passed."
  exit 0
fi

if [[ "$mode" == "--protocol" ]]; then
  export PATH="$PATH:$HOME/.cargo/bin"
  cargo test --locked -p duplix-conformance
  echo "Protocol conformance passed."
  exit 0
fi

# 7. Check both languages and link the tested Rust core into the Swift host.
export PATH="$PATH:$HOME/.cargo/bin"
cargo fmt --check
cargo fetch --locked --target "$(rustc -vV | sed -n 's/^host: //p')"
python3 Tests/Acceptance/static.py
python3 Tests/Acceptance/handoff.py
python3 scripts/replay.py
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
./scripts/build-rust.sh
swift test -Xswiftc -warnings-as-errors
pass "swift-test-warnings-as-errors"

# 8. Verify standalone probe scripts stay compile-clean with the current source file graph.
Tests/Interaction/run.sh --build-only
Tests/Live/run.sh --build-only
Tests/G2/run.sh --build-only
node Tests/Acceptance/companion.mjs .build/debug/Duplix
node --test Tests/G2/paired.mjs Tests/G2/loopback.mjs
node Tests/Acceptance/memory.mjs
node Tests/Acceptance/retry.mjs
(cd prototypes/even-g2 && npm test)
pass "standalone-probes-build"

echo "ALL LINT AND CONTRACT CHECKS PASSED."
