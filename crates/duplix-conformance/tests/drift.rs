//! Drift checks: ensure conformance.json stays synchronized with
//! spec/02-agent-execution-model.md and adapter::spec_phase.
#![deny(clippy::wildcard_enum_match_arm)]

use duplix_conformance::adapter::spec_phase;
use duplix_core::Outcome;
use duplix_types::Phase;
use serde_json::Value;
use std::collections::BTreeSet;
use std::path::Path;

fn repo_root() -> &'static Path {
    Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/../.."))
}

fn extract_section<'a>(text: &'a str, start_heading: &str, end_heading: &str) -> &'a str {
    let start = text
        .find(start_heading)
        .unwrap_or_else(|| panic!("missing heading {start_heading}"));
    let rest = &text[start..];
    match rest.find(end_heading) {
        Some(end) => &rest[..end],
        None => rest,
    }
}

fn extract_table_first_col(section: &str, prefix: &str) -> BTreeSet<String> {
    let mut keys = BTreeSet::new();
    for line in section.lines() {
        let trimmed = line.trim();
        if !trimmed.starts_with('|') {
            continue;
        }
        let mut parts = trimmed.split('|');
        let _empty = parts.next();
        if let Some(cell) = parts.next() {
            let key = cell.trim();
            if key.starts_with(prefix) {
                keys.insert(key.to_string());
            }
        }
    }
    keys
}

#[test]
fn spec_tables_match_conformance_manifest() {
    let spec_path = repo_root().join("spec/02-agent-execution-model.md");
    let spec = std::fs::read_to_string(&spec_path).expect("read spec/02-agent-execution-model.md");
    let manifest: Value =
        serde_json::from_str(include_str!("../conformance.json")).expect("valid conformance.json");

    // 1. Extract INV-xxx from §7.
    let sec7 = extract_section(&spec, "## 7. ", "## 8. ");
    let spec_invs = extract_table_first_col(sec7, "INV-");
    assert_eq!(spec_invs.len(), 20, "expected 20 invariants in §7");

    let manifest_invs: BTreeSet<String> = manifest["invariants"]
        .as_object()
        .expect("invariants object")
        .keys()
        .cloned()
        .collect();
    assert_eq!(
        spec_invs, manifest_invs,
        "conformance.json invariants drifted from spec §7"
    );

    // 2. Extract EXEC-01..EXEC-09 from §8.2 and EXEC-S01..S10 from §8.3.
    let sec82 = extract_section(&spec, "### 8.2 ", "### 8.3 ");
    let sec83 = extract_section(&spec, "### 8.3 ", "### 8.4 ");
    let mut spec_scenarios = extract_table_first_col(sec82, "EXEC-");
    spec_scenarios.extend(extract_table_first_col(sec83, "EXEC-S"));
    assert_eq!(
        spec_scenarios.len(),
        19,
        "expected 9 scenarios in §8.2 + 10 in §8.3"
    );

    let manifest_scenarios: BTreeSet<String> = manifest["scenarios"]
        .as_object()
        .expect("scenarios object")
        .keys()
        .cloned()
        .collect();
    assert_eq!(
        spec_scenarios, manifest_scenarios,
        "conformance.json scenarios drifted from spec §8.2/§8.3"
    );

    // 3. Validate status schema and evidence pointers.
    let allowed_statuses = [
        "checked",
        "exercised",
        "not_applicable",
        "evidence_insufficient",
    ];
    for group in ["invariants", "scenarios"] {
        let map = manifest[group].as_object().unwrap();
        for (id, entry) in map {
            let status = entry["status"]
                .as_str()
                .unwrap_or_else(|| panic!("{group}.{id} missing status"));
            assert!(
                allowed_statuses.contains(&status),
                "{group}.{id} has invalid status {status}"
            );
            match status {
                "exercised" => {
                    let by = entry["by"]
                        .as_str()
                        .unwrap_or_else(|| panic!("{group}.{id} exercised missing 'by'"));
                    let (file, test_fn) = by.split_once("::").unwrap_or_else(|| {
                        panic!("{group}.{id} 'by' must be file::test_name, got {by}")
                    });
                    let full = repo_root().join(file);
                    let src = std::fs::read_to_string(&full)
                        .unwrap_or_else(|e| panic!("{group}.{id} cannot read {file}: {e}"));
                    let needle = format!("fn {test_fn}");
                    assert!(
                        src.contains(&needle),
                        "{group}.{id} test '{needle}' not found in {file}"
                    );
                }
                "not_applicable" => {
                    let reason = entry["reason"]
                        .as_str()
                        .unwrap_or_else(|| panic!("{group}.{id} not_applicable missing 'reason'"));
                    assert!(!reason.trim().is_empty());
                }
                "checked" | "evidence_insufficient" => {}
                _ => unreachable!(),
            }
        }
    }
}

#[test]
fn phase_map_matches_adapter() {
    let manifest: Value =
        serde_json::from_str(include_str!("../conformance.json")).expect("valid conformance.json");
    let phase_map = manifest["phase_map"].as_object().expect("phase_map object");

    let all_phases = [
        Phase::Ready,
        Phase::Model,
        Phase::Preparing,
        Phase::Confirming,
        Phase::Verifying,
        Phase::Executing,
        Phase::Asking,
        Phase::Reading,
        Phase::Observing,
        Phase::Cleaning,
        Phase::Terminal,
    ];
    assert_eq!(phase_map.len(), all_phases.len());

    for phase in &all_phases {
        let key = serde_json::to_value(phase)
            .unwrap()
            .as_str()
            .unwrap()
            .to_string();
        let declared = phase_map
            .get(&key)
            .and_then(Value::as_str)
            .unwrap_or_else(|| panic!("phase_map missing {key}"));

        match phase {
            Phase::Ready
            | Phase::Model
            | Phase::Preparing
            | Phase::Confirming
            | Phase::Verifying
            | Phase::Executing
            | Phase::Asking
            | Phase::Reading
            | Phase::Observing
            | Phase::Cleaning => {
                let actual = spec_phase(phase, None).as_str();
                assert_eq!(
                    declared, actual,
                    "phase_map[{key}]={declared} != adapter::spec_phase={actual}"
                );
            }
            Phase::Terminal => {
                assert_eq!(declared, "completed|failed|cancelled");
                assert_eq!(
                    spec_phase(phase, Some(&Outcome::Answer { text: "ok".into() })).as_str(),
                    "completed"
                );
                assert_eq!(
                    spec_phase(phase, Some(&Outcome::Cancelled)).as_str(),
                    "cancelled"
                );
                assert_eq!(spec_phase(phase, Some(&Outcome::Limit)).as_str(), "failed");
            }
        }
    }
}
