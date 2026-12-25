//! Executable conformance scenarios from spec/02-agent-execution-model.md §8.2 & §8.3
//! running under the incremental Monitor.

use duplix_conformance::monitor::Monitor;
use duplix_conformance::recorder::{Recorded, facts_from_shell};
use duplix_core::{Call, Effect, Event, Input, Outcome, agent::Receipt, step};
use duplix_shell::Command;
use duplix_types::{Initial, Phase};
use serde_json::json;

fn initial() -> Initial {
    Initial {
        rules: 1,
        task: "t1".into(),
        run: "r1".into(),
        goal: "synthetic".into(),
        binding: "v1".into(),
        millis: 500,
        steps: 5,
    }
}

fn cmd(id: &str, parent: u64, event: Event) -> Command {
    Command {
        id: id.into(),
        parent,
        attempt: None,
        input: Input {
            elapsed_ms: 1,
            event,
        },
    }
}

/// §8.2 Scenario 01: Ask followed by a write in the same batch; even when answered "yes",
/// the trailing write is skipped and never prepared or executed.
#[test]
fn scenario_01_question_ends_batch() {
    let mut rec = Recorded::new(initial()).unwrap();
    rec.submit(cmd("c0", 0, Event::Start)).unwrap().unwrap();
    let batch = rec
        .submit(cmd(
            "c1",
            1,
            Event::Tools {
                superseded: false,
                calls: vec![
                    Call {
                        id: "q".into(),
                        name: "ask_user".into(),
                        arguments: json!({"question": "continue?"}),
                    },
                    Call {
                        id: "w".into(),
                        name: "type".into(),
                        arguments: json!({"text": "write"}),
                    },
                ],
            },
        ))
        .unwrap()
        .unwrap();
    assert!(matches!(batch.effects.as_slice(), [Effect::Ask { .. }]));

    // User answers "yes" -> Result(Performed) on Asking skips the trailing write.
    let ans = rec
        .submit(cmd(
            "c2",
            2,
            Event::Result {
                status: Receipt::Performed,
                message: "yes".into(),
                impact: None,
                superseded: false,
            },
        ))
        .unwrap()
        .unwrap();
    assert!(
        !ans.effects
            .iter()
            .any(|e| matches!(e, Effect::Prepare { .. } | Effect::Execute { .. })),
        "trailing write must never be prepared or executed"
    );
    assert!(
        ans.effects
            .iter()
            .any(|e| matches!(e, Effect::Record { skipped: true, .. }))
    );
    rec.shell().verify().unwrap();
}

/// §8.2 Scenario 03: Cancel commits Stopping; late model output is rejected,
/// Cleanup reaches terminal Cancelled, and subsequent events cannot reactivate.
#[test]
fn scenario_03_cancel_ignores_late_model() {
    let mut rec = Recorded::new(initial()).unwrap();
    rec.submit(cmd("c0", 0, Event::Start)).unwrap().unwrap();
    let cancel = rec.submit(cmd("c1", 1, Event::Cancel)).unwrap().unwrap();
    assert_eq!(cancel.effects, vec![Effect::Cleanup]);

    // Late model output while Cleaning must be rejected.
    let late = rec
        .submit(cmd(
            "c2",
            2,
            Event::End {
                output: "late".into(),
                speech: false,
            },
        ))
        .unwrap();
    assert!(late.is_err());

    // Cleanup completes -> terminal Cancelled.
    let done = rec.submit(cmd("c3", 2, Event::Cleaned)).unwrap().unwrap();
    assert_eq!(
        done.effects,
        vec![Effect::Complete {
            outcome: Outcome::Cancelled
        }]
    );
    assert_eq!(rec.shell().state().phase(), &Phase::Terminal);

    // Late delivery after terminal cannot reactivate.
    assert!(rec.submit(cmd("c4", 3, Event::Start)).unwrap().is_err());
    assert!(rec.claim(3).unwrap().is_err());
    rec.shell().verify().unwrap();
}

/// §8.2 Scenario 05: Fixed version, initial state and ordered events produce identical
/// states and effects across two pure replays, with zero external calls or mutations.
#[test]
fn scenario_05_deterministic_pure_replay() {
    let init = initial();
    let inputs = vec![
        Input {
            elapsed_ms: 1,
            event: Event::Start,
        },
        Input {
            elapsed_ms: 1,
            event: Event::Reads {
                queries: vec!["a".into(), "b".into()],
            },
        },
        Input {
            elapsed_ms: 1,
            event: Event::ReadResult {
                id: 1,
                value: Some("vb".into()),
            },
        },
        Input {
            elapsed_ms: 1,
            event: Event::ReadResult {
                id: 0,
                value: Some("va".into()),
            },
        },
        Input {
            elapsed_ms: 1,
            event: Event::Tools {
                superseded: false,
                calls: vec![Call {
                    id: "f1".into(),
                    name: "finish_task".into(),
                    arguments: json!({"message": "done"}),
                }],
            },
        },
        Input {
            elapsed_ms: 1,
            event: Event::Cleaned,
        },
    ];

    let run_once = || {
        let mut s = duplix_core::State::new(init.clone()).unwrap();
        let mut trace = Vec::new();
        for inp in &inputs {
            let t = step(&s, inp.clone());
            trace.push((t.next_state.clone(), t.effects.clone()));
            s = t.next_state;
        }
        trace
    };

    assert_eq!(run_once(), run_once());

    // Also run through Recorded + Monitor and verify post-hoc facts_from_shell.
    let mut rec = Recorded::new(init).unwrap();
    for (i, inp) in inputs.into_iter().enumerate() {
        let c = Command {
            id: format!("r{i}"),
            parent: i as u64,
            attempt: None,
            input: inp,
        };
        rec.submit(c).unwrap().unwrap();
    }
    rec.shell().verify().unwrap();
    let rebuilt = facts_from_shell(rec.shell()).unwrap();
    assert!(Monitor::check(&rebuilt).is_empty());
}

/// §8.2 Scenario 06: Competing answers on the same pending question — only the first
/// valid commit wins; the second is rejected as stale; re-submitting the winning command
/// returns duplicate with empty effects.
#[test]
fn scenario_06_competing_answers_and_duplicate() {
    let mut rec = Recorded::new(initial()).unwrap();
    rec.submit(cmd("c0", 0, Event::Start)).unwrap().unwrap();
    rec.submit(cmd(
        "c1",
        1,
        Event::Tools {
            superseded: false,
            calls: vec![Call {
                id: "q".into(),
                name: "ask_user".into(),
                arguments: json!({"question": "which?"}),
            }],
        },
    ))
    .unwrap()
    .unwrap();

    let winner = cmd(
        "ans_a",
        2,
        Event::Result {
            status: Receipt::Performed,
            message: "option A".into(),
            impact: None,
            superseded: false,
        },
    );
    let loser = cmd(
        "ans_b",
        2,
        Event::Result {
            status: Receipt::Performed,
            message: "option B".into(),
            impact: None,
            superseded: false,
        },
    );

    let first = rec.submit(winner.clone()).unwrap().unwrap();
    assert!(!first.duplicate);
    assert!(rec.submit(loser).unwrap().is_err());

    let dup = rec.submit(winner).unwrap().unwrap();
    assert!(dup.duplicate);
    assert!(dup.effects.is_empty());
    rec.shell().verify().unwrap();
}

/// §8.3 EXEC-S01: Duplicate command delivery returns original revision without extra effects,
/// and pending() recovers committed work without issuing uncommitted effects.
#[test]
fn exec_s01_commit_dedupe_and_pending_recovery() {
    let mut rec = Recorded::new(initial()).unwrap();
    rec.submit(cmd("c0", 0, Event::Start)).unwrap().unwrap();
    let reads = cmd(
        "c1",
        1,
        Event::Reads {
            queries: vec!["q0".into(), "q1".into()],
        },
    );
    let first = rec.submit(reads.clone()).unwrap().unwrap();
    assert_eq!(first.effects.len(), 2);

    // Lost response -> re-submit same command id.
    let dup = rec.submit(reads).unwrap().unwrap();
    assert!(dup.duplicate);
    assert_eq!(dup.revision, first.revision);
    assert!(dup.effects.is_empty());

    // Lost dispatch notification -> pending() recovers the two committed Read effects.
    let pending = rec.pending().unwrap();
    assert_eq!(pending.len(), 2);

    // Finish one read, pending() only returns the remaining one.
    rec.submit(cmd(
        "c2",
        2,
        Event::ReadResult {
            id: 0,
            value: Some("v0".into()),
        },
    ))
    .unwrap()
    .unwrap();
    let pending2 = rec.pending().unwrap();
    assert_eq!(pending2.len(), 1);
    rec.shell().verify().unwrap();
}

/// §8.3 EXEC-S02: Revoking authorization between prepare and commit rejects the stale
/// candidate; revoking after commit and claim prevents dispatch.
#[test]
fn exec_s02_revoke_before_commit_and_dispatch() {
    // Part A: revoke between prepare and commit.
    let mut rec = Recorded::new(initial()).unwrap();
    let res = rec
        .prepare_then_commit(cmd("c0", 0, Event::Start), |r| r.revoke())
        .unwrap();
    assert!(res.is_err());
    assert_eq!(rec.shell().state().revision(), 0);

    // Part B: revoke after commit and claim, before dispatch.
    let mut rec = Recorded::new(initial()).unwrap();
    rec.submit(cmd("c0", 0, Event::Start)).unwrap().unwrap();
    rec.submit(cmd(
        "c1",
        1,
        Event::Tools {
            superseded: false,
            calls: vec![Call {
                id: "w".into(),
                name: "type".into(),
                arguments: json!({"text": "x"}),
            }],
        },
    ))
    .unwrap()
    .unwrap();
    rec.submit(cmd("c2", 2, Event::Reviewed { required: true }))
        .unwrap()
        .unwrap();
    rec.submit(cmd("c3", 3, Event::Decision { approved: true }))
        .unwrap()
        .unwrap();
    rec.claim(4).unwrap().unwrap();
    rec.revoke().unwrap();
    assert!(rec.dispatch(4).unwrap().is_err());
    rec.shell().verify().unwrap();
}

/// §8.3 EXEC-S03: Single-use permit can be claimed once, dispatched once, started once;
/// repeated dispatch or re-submitting the receipt does not grant a second start.
#[test]
fn exec_s03_single_permit_single_dispatch() {
    let mut rec = Recorded::new(initial()).unwrap();
    rec.submit(cmd("c0", 0, Event::Start)).unwrap().unwrap();
    rec.submit(cmd(
        "c1",
        1,
        Event::Tools {
            superseded: false,
            calls: vec![Call {
                id: "w".into(),
                name: "type".into(),
                arguments: json!({"text": "x"}),
            }],
        },
    ))
    .unwrap()
    .unwrap();
    rec.submit(cmd("c2", 2, Event::Reviewed { required: true }))
        .unwrap()
        .unwrap();
    rec.submit(cmd("c3", 3, Event::Decision { approved: true }))
        .unwrap()
        .unwrap();

    rec.claim(4).unwrap().unwrap();
    assert!(rec.claim(4).unwrap().is_err());
    rec.dispatch(4).unwrap().unwrap();
    assert!(rec.dispatch(4).unwrap().is_err());

    let receipt = Command {
        id: "c4".into(),
        parent: 4,
        attempt: Some(4),
        input: Input {
            elapsed_ms: 1,
            event: Event::Result {
                status: Receipt::Reviewed,
                message: "done".into(),
                impact: None,
                superseded: false,
            },
        },
    };
    let first = rec.submit(receipt.clone()).unwrap().unwrap();
    assert!(!first.duplicate);
    let dup = rec.submit(receipt).unwrap().unwrap();
    assert!(dup.duplicate);
    assert!(dup.effects.is_empty());
    rec.shell().verify().unwrap();
}

/// §4.3: A transient block->release with no conflicting commit allows subsequent claim+dispatch;
/// conversely, Duplix is stricter than the spec when block->release occurs between claim and dispatch.
#[test]
fn released_block_without_conflict_allows_dispatch() {
    // Part A: block -> release before claim -> claim and dispatch both succeed under Monitor.
    let mut rec = Recorded::new(initial()).unwrap();
    rec.submit(cmd("c0", 0, Event::Start)).unwrap().unwrap();
    rec.submit(cmd(
        "c1",
        1,
        Event::Tools {
            superseded: false,
            calls: vec![Call {
                id: "w".into(),
                name: "type".into(),
                arguments: json!({"text": "x"}),
            }],
        },
    ))
    .unwrap()
    .unwrap();
    rec.submit(cmd("c2", 2, Event::Reviewed { required: true }))
        .unwrap()
        .unwrap();
    rec.submit(cmd("c3", 3, Event::Decision { approved: true }))
        .unwrap()
        .unwrap();
    rec.block("b1".into()).unwrap().unwrap();
    rec.release("b1").unwrap().unwrap();
    rec.claim(4).unwrap().unwrap();
    rec.dispatch(4).unwrap().unwrap();
    rec.shell().verify().unwrap();

    // Part B: claim -> block -> release -> dispatch is rejected by Shell (stricter than spec).
    let mut rec2 = Recorded::new(initial()).unwrap();
    rec2.submit(cmd("c0", 0, Event::Start)).unwrap().unwrap();
    rec2.submit(cmd(
        "c1",
        1,
        Event::Tools {
            superseded: false,
            calls: vec![Call {
                id: "w".into(),
                name: "type".into(),
                arguments: json!({"text": "x"}),
            }],
        },
    ))
    .unwrap()
    .unwrap();
    rec2.submit(cmd("c2", 2, Event::Reviewed { required: true }))
        .unwrap()
        .unwrap();
    rec2.submit(cmd("c3", 3, Event::Decision { approved: true }))
        .unwrap()
        .unwrap();
    rec2.claim(4).unwrap().unwrap();
    rec2.block("b1".into()).unwrap().unwrap();
    rec2.release("b1").unwrap().unwrap();
    assert!(rec2.dispatch(4).unwrap().is_err());
    rec2.shell().verify().unwrap();
}
