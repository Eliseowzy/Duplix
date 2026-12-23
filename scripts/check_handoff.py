"""Offline operator checklist for returning to Duplix 0.4.0. Never starts an app."""
import json
import sys
from pathlib import Path


# Each true value must come from an independent observation in the same freeze
# window. Missing, unknown or contradictory values are not affirmative evidence.
REQUIRED = (
    "writes_frozen", "candidate_exited", "no_other_desktop_owner",
    "input_released", "focus_restored", "ax_reconciled",
    "baseline_signature_checked", "baseline_protocol_checked",
    "legacy_settings_unchanged", "legacy_credential_revalidated",
    "legacy_consent_current", "no_new_dispatches", "no_consumed_permits",
    "no_pending_attempts", "no_unknown_effects", "no_active_blocks",
    "no_new_bindings", "no_unrepresentable_revocations",
    "no_unrepresentable_withdrawals", "new_storage_isolated", "new_tasks_only",
)


def examine(report):
    if not isinstance(report, dict) or report.get("baseline") != "85a4653":
        return ["unverified baseline"]
    # The legacy binary has no reader or revocation fence for live candidate
    # state. It is only a fallback before the new command entry point opens.
    if report.get("phase") != "before_open":
        return ["candidate active or cutover state unknown"]
    if set(report) != {"phase", "baseline", "evidence"}:
        return ["unrecognized checklist"]
    evidence = report.get("evidence")
    if not isinstance(evidence, dict) or set(evidence) != set(REQUIRED):
        return ["incomplete checklist"]
    return [fact for fact in REQUIRED if evidence[fact] is not True]


def unique(entries):
    values = dict(entries)
    if len(entries) != len(values):
        raise ValueError("duplicate field")
    return values


def main():
    try:
        if len(sys.argv) != 2:
            raise ValueError("one JSON file expected")
        path = Path(sys.argv[1])
        if not path.is_file() or path.stat().st_size > 65536:
            raise ValueError("invalid report")
        errors = examine(json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique))
    except (OSError, ValueError, RecursionError):
        errors = ["unreadable evidence"]
    if errors:
        print("HOLD", ", ".join(errors))
        return 1
    print("Pre-cutover checklist complete. Manual handoff for new tasks only.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
