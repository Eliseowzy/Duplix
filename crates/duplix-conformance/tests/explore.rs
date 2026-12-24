//! Bounded BFS state-space exploration over real duplix_core::step + duplix_shell::Shell.

use duplix_conformance::recorder::Recorded;
use duplix_core::{
    Call, Event, Input,
    agent::{Observation, Receipt},
    step,
};
use duplix_shell::Command;
use duplix_types::{Impact, Initial};
use serde_json::json;
use std::collections::{HashSet, VecDeque};

const MAX_DEPTH: usize = 9;

fn write_call(id: &str) -> Call {
    Call {
        id: id.into(),
        name: "type".into(),
        arguments: json!({"text": "hello"}),
    }
}

fn ask_call(id: &str) -> Call {
    Call {
        id: id.into(),
        name: "ask_user".into(),
        arguments: json!({"question": "proceed?"}),
    }
}

fn finish_call(id: &str) -> Call {
    Call {
        id: id.into(),
        name: "finish_task".into(),
        arguments: json!({"message": "done"}),
    }
}

fn obs() -> Observation {
    Observation {
        fingerprint: vec![1, 2, 3, 4],
        ui: Some("window".into()),
    }
}

fn candidate_events() -> Vec<(&'static str, Event)> {
    vec![
        ("start", Event::Start),
        ("cancel", Event::Cancel),
        ("cleaned", Event::Cleaned),
        (
            "end",
            Event::End {
                output: "final answer".into(),
                speech: false,
            },
        ),
        (
            "tools_write",
            Event::Tools {
                calls: vec![write_call("w1")],
                superseded: false,
            },
        ),
        (
            "tools_ask_write",
            Event::Tools {
                calls: vec![ask_call("a1"), write_call("w2")],
                superseded: false,
            },
        ),
        (
            "tools_write_ask",
            Event::Tools {
                calls: vec![write_call("w3"), ask_call("a2")],
                superseded: false,
            },
        ),
        (
            "tools_finish",
            Event::Tools {
                calls: vec![finish_call("f1")],
                superseded: false,
            },
        ),
        (
            "reads_two",
            Event::Reads {
                queries: vec!["q0".into(), "q1".into()],
            },
        ),
        (
            "read_res_0",
            Event::ReadResult {
                id: 0,
                value: Some("v0".into()),
            },
        ),
        (
            "read_res_1",
            Event::ReadResult {
                id: 1,
                value: Some("v1".into()),
            },
        ),
        ("reviewed_true", Event::Reviewed { required: true }),
        ("reviewed_false", Event::Reviewed { required: false }),
        ("decision_true", Event::Decision { approved: true }),
        ("decision_false", Event::Decision { approved: false }),
        (
            "result_performed",
            Event::Result {
                status: Receipt::Performed,
                message: "ok".into(),
                impact: None,
                superseded: false,
            },
        ),
        (
            "result_reviewed",
            Event::Result {
                status: Receipt::Reviewed,
                message: "ok".into(),
                impact: None,
                superseded: false,
            },
        ),
        (
            "result_uncertain",
            Event::Result {
                status: Receipt::Performed,
                message: "partial".into(),
                impact: Some(Impact {
                    known: 1,
                    uncertain: 1,
                    remaining: 1,
                }),
                superseded: false,
            },
        ),
        (
            "observed",
            Event::Observed {
                before: obs(),
                after: obs(),
            },
        ),
        ("verified_true", Event::Verified { confirmed: true }),
        ("verified_false", Event::Verified { confirmed: false }),
        ("reconnect", Event::Reconnect),
        ("retry_model", Event::RetryModel { status: 500 }),
    ]
}

fn state_key(rec: &Recorded) -> (String, String) {
    (
        serde_json::to_string(rec.shell()).expect("shell serializable"),
        serde_json::to_string(rec.monitor()).expect("monitor serializable"),
    )
}

fn explore_from(initial: Initial, max_depth: usize) -> usize {
    let root = Recorded::new(initial).expect("valid initial");
    let mut visited: HashSet<(String, String)> = HashSet::new();
    let mut queue: VecDeque<(Recorded, usize)> = VecDeque::new();
    visited.insert(state_key(&root));
    queue.push_back((root, 0));

    let events = candidate_events();

    while let Some((rec, depth)) = queue.pop_front() {
        // Verify persisted invariants (INV-006 / INV-015 / ARCH-005).
        rec.shell()
            .verify()
            .expect("Shell::verify failed on reachable state");

        // Also check pending() only issues committed effects (INV-011).
        {
            let mut probe = rec.clone();
            probe
                .pending()
                .expect("pending() violated monitor invariant");
        }

        if depth >= max_depth {
            continue;
        }

        let rev = rec.shell().state().revision();

        // 1. Submit each candidate Event.
        for (label, event) in &events {
            let attempt = if matches!(event, Event::Result { .. }) {
                Some(rev)
            } else {
                None
            };
            let input = Input {
                elapsed_ms: 1,
                event: event.clone(),
            };
            let cmd = Command {
                id: format!("d{depth}_r{rev}_{label}"),
                parent: rev,
                attempt,
                input: input.clone(),
            };

            let mut next = rec.clone();
            let before_state = next.shell().state().clone();
            match next.submit(cmd) {
                Ok(Ok(_commit)) => {
                    // INV-001: double step determinism check.
                    let t1 = step(&before_state, input.clone());
                    let t2 = step(&before_state, input);
                    assert_eq!(t1, t2, "INV-001 non-deterministic step for {label}");
                    let key = state_key(&next);
                    if visited.insert(key) {
                        queue.push_back((next, depth + 1));
                    }
                }
                Ok(Err(_)) => {}
                Err(v) => panic!("Monitor violation on submit({label}) at depth {depth}: {v}"),
            }
        }

        // 2. Shell-level actions: claim, dispatch, revoke, block, release, duplicate submit,
        //    stale parent submit, prepare+revoke+commit, prepare+block+commit, settle_late.
        // claim(rev)
        {
            let mut next = rec.clone();
            match next.claim(rev) {
                Ok(Ok(())) => {
                    if visited.insert(state_key(&next)) {
                        queue.push_back((next, depth + 1));
                    }
                }
                Ok(Err(_)) => {}
                Err(v) => panic!("Monitor violation on claim({rev}): {v}"),
            }
        }

        // dispatch(rev)
        {
            let mut next = rec.clone();
            match next.dispatch(rev) {
                Ok(Ok(())) => {
                    if visited.insert(state_key(&next)) {
                        queue.push_back((next, depth + 1));
                    }
                }
                Ok(Err(_)) => {}
                Err(v) => panic!("Monitor violation on dispatch({rev}): {v}"),
            }
        }

        // revoke
        {
            let mut next = rec.clone();
            next.revoke().expect("Monitor violation on revoke");
            if visited.insert(state_key(&next)) {
                queue.push_back((next, depth + 1));
            }
        }

        // block("b1")
        {
            let mut next = rec.clone();
            match next.block("b1".into()) {
                Ok(Ok(())) => {
                    if visited.insert(state_key(&next)) {
                        queue.push_back((next, depth + 1));
                    }
                }
                Ok(Err(_)) => {}
                Err(v) => panic!("Monitor violation on block: {v}"),
            }
        }

        // release("b1")
        {
            let mut next = rec.clone();
            match next.release("b1") {
                Ok(Ok(())) => {
                    if visited.insert(state_key(&next)) {
                        queue.push_back((next, depth + 1));
                    }
                }
                Ok(Err(_)) => {}
                Err(v) => panic!("Monitor violation on release: {v}"),
            }
        }

        // Replay last command verbatim (duplicate submit).
        if let Some(last_entry) = rec.shell().entries().last() {
            let mut next = rec.clone();
            match next.submit(last_entry.command.clone()) {
                Ok(Ok(commit)) => {
                    assert!(
                        commit.duplicate,
                        "re-submitting last command must be duplicate"
                    );
                    assert!(commit.effects.is_empty());
                }
                Ok(Err(_)) => {}
                Err(v) => panic!("Monitor violation on duplicate submit: {v}"),
            }
        }

        // Stale parent submit.
        if rev > 0 {
            let mut next = rec.clone();
            let stale = Command {
                id: format!("stale_d{depth}_r{rev}"),
                parent: rev - 1,
                attempt: None,
                input: Input {
                    elapsed_ms: 1,
                    event: Event::Cancel,
                },
            };
            match next.submit(stale) {
                Ok(Ok(_)) => panic!("stale parent command must be rejected"),
                Ok(Err(_)) => {}
                Err(v) => panic!("Monitor violation on stale submit: {v}"),
            }
        }

        // prepare -> revoke -> commit (must fail commit).
        {
            let mut next = rec.clone();
            let cmd = Command {
                id: format!("prep_rev_d{depth}_r{rev}"),
                parent: rev,
                attempt: None,
                input: Input {
                    elapsed_ms: 1,
                    event: Event::Start,
                },
            };
            match next.prepare_then_commit(cmd, |r| r.revoke()) {
                Ok(Ok(_)) => panic!("commit after revoke must fail"),
                Ok(Err(_)) => {}
                Err(v) => panic!("Monitor violation on prepare+revoke+commit: {v}"),
            }
        }

        // prepare -> block -> commit (must fail commit).
        {
            let mut next = rec.clone();
            let cmd = Command {
                id: format!("prep_blk_d{depth}_r{rev}"),
                parent: rev,
                attempt: None,
                input: Input {
                    elapsed_ms: 1,
                    event: Event::Start,
                },
            };
            match next.prepare_then_commit(cmd, |r| {
                let _ = r.block("b_prep".into())?;
                Ok(())
            }) {
                Ok(Ok(_)) => panic!("commit after block must fail"),
                Ok(Err(_)) => {}
                Err(v) => panic!("Monitor violation on prepare+block+commit: {v}"),
            }
        }

        // settle_late on any attempt in journal.
        for &attempt_rev in rec.shell().journal().attempts.keys() {
            let mut next = rec.clone();
            let settlement = Impact {
                known: 2,
                uncertain: 0,
                remaining: 1,
            };
            match next.settle_late(attempt_rev, settlement) {
                Ok(Ok(())) => {
                    if visited.insert(state_key(&next)) {
                        queue.push_back((next, depth + 1));
                    }
                }
                Ok(Err(_)) => {}
                Err(v) => panic!("Monitor violation on settle_late: {v}"),
            }
        }
    }

    visited.len()
}

#[test]
fn bounded_state_space_exploration() {
    let init_a = Initial {
        rules: 1,
        run: "r_a".into(),
        task: "t_a".into(),
        goal: "synthetic".into(),
        binding: "v1".into(),
        millis: 500,
        steps: 5,
    };
    let init_b = Initial {
        rules: 1,
        run: "r_b".into(),
        task: "t_b".into(),
        goal: "limit".into(),
        binding: "v1".into(),
        millis: 2,
        steps: 1,
    };

    let states_a = explore_from(init_a, MAX_DEPTH);
    let states_b = explore_from(init_b, MAX_DEPTH);
    let total = states_a + states_b;
    eprintln!("EXPLORER depth={MAX_DEPTH} states_a={states_a} states_b={states_b} total={total}");
    assert!(total > 50, "expected non-trivial state space, got {total}");
}
