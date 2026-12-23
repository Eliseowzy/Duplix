use duplix_runtime::{
    shell::{agent::Receipt, *},
    storage::{Mode, Run, Store},
};
use duplix_types::{Impact, Initial, Phase};
use serde_json::json;

fn initial() -> Initial {
    Initial {
        rules: 1,
        task: "t".into(),
        run: "r".into(),
        goal: "synthetic".into(),
        binding: "v1".into(),
        millis: 500,
        steps: 5,
    }
}
fn command(parent: u64, event: Event) -> Command {
    Command {
        id: format!("e{parent}"),
        parent,
        attempt: None,
        input: Input {
            elapsed_ms: 1,
            event,
        },
    }
}
fn review() -> Vec<Command> {
    vec![
        command(0, Event::Start),
        command(
            1,
            Event::Tools {
                superseded: false,
                calls: vec![Call {
                    id: "c".into(),
                    name: "type".into(),
                    arguments: json!({"text":"test"}),
                }],
            },
        ),
        command(2, Event::Reviewed { required: true }),
        command(3, Event::Decision { approved: true }),
    ]
}
fn prepared() -> Shell {
    let mut s = Shell::new(initial()).unwrap();
    for cmd in review() {
        s.submit(cmd).unwrap();
    }
    s
}
#[test]
fn conflicts_revoke_and_stop() {
    let mut s = Shell::new(initial()).unwrap();
    let a = s.prepare(command(0, Event::Start)).unwrap();
    let b = s.prepare(command(0, Event::Cancel)).unwrap();
    s.commit(b).unwrap();
    assert!(s.commit(a).is_err());
    let mut s = Shell::new(initial()).unwrap();
    let a = s.prepare(command(0, Event::Start)).unwrap();
    s.revoke();
    assert!(s.commit(a).is_err());
    let mut s = prepared();
    s.claim(4).unwrap();
    s.revoke();
    assert!(s.dispatch(4).is_err());
    let mut s = prepared();
    s.claim(4).unwrap();
    s.block("audio".into()).unwrap();
    s.block("text".into()).unwrap();
    assert!(s.dispatch(4).is_err());
    s.release("audio").unwrap();
    assert!(s.blocked());
    s.release("text").unwrap();
    assert!(s.dispatch(4).is_err());
    let mut s = prepared();
    s.claim(4).unwrap();
    s.submit(command(4, Event::Cancel)).unwrap();
    assert!(s.dispatch(4).is_err());
}
#[test]
fn permit_start_and_partial_receipt() {
    let mut s = prepared();
    s.claim(4).unwrap();
    assert!(s.claim(4).is_err());
    let mut calls = 0;
    for _ in 0..3 {
        if s.dispatch(4).is_ok() {
            calls += 1
        }
    }
    assert_eq!(calls, 1);
    let impact = Impact {
        known: 2,
        uncertain: 1,
        remaining: 4,
    };
    let mut cmd = command(
        4,
        Event::Result {
            status: Receipt::Reviewed,
            message: "interrupted".into(),
            impact: Some(impact.clone()),
        },
    );
    cmd.attempt = Some(3);
    assert!(s.submit(cmd.clone()).is_err());
    cmd.attempt = Some(4);
    assert_eq!(s.submit(cmd.clone()).unwrap().effects, [Effect::Cleanup]);
    assert!(s.submit(cmd.clone()).unwrap().duplicate);
    cmd.input.elapsed_ms = 2;
    assert!(s.submit(cmd).is_err());
    assert_eq!(s.state().steps(), 1);
    assert_eq!(s.state().unresolved(), Some(&impact));
    assert_eq!(s.journal().attempts[&4].status, Status::Unknown);
    assert!(s.journal().unsafe_to_repeat());
}
#[test]
fn virtual_host_replay() {
    for mode in [Mode::Memory, Mode::Full, Mode::Journal] {
        let mut db = Store::open(":memory:").unwrap();
        let mut run = db.create("user", initial(), mode).unwrap();
        let events = [
            Event::Start,
            Event::Reads {
                queries: vec!["a".into(), "b".into()],
            },
            Event::ReadResult { id: 1, value: None },
            Event::ReadResult {
                id: 0,
                value: Some("A".into()),
            },
            Event::End {
                output: "ok".into(),
                speech: false,
            },
            Event::End {
                output: "".into(),
                speech: false,
            },
            Event::Cleaned,
        ];
        let mut model = 0;
        let mut joined = 0;
        let mut completed = 0;
        let mut reads = 0;
        for (i, event) in events.into_iter().enumerate() {
            let cmd = command(i as u64, event);
            for _ in 0..2 {
                let commit = db.update(&mut run, |s| s.submit(cmd.clone())).unwrap();
                for effect in commit.effects {
                    match effect {
                        Effect::Model { .. } => model += 1,
                        Effect::Joined { .. } => joined += 1,
                        Effect::Complete { .. } => completed += 1,
                        Effect::Read { .. } => reads += 1,
                        _ => {}
                    }
                }
            }
        }
        assert_eq!((reads, joined, model, completed), (2, 1, 3, 1));
        run.shell().verify().unwrap();
        assert_eq!(run.shell().state().phase(), &Phase::Terminal);
        if mode == Mode::Full {
            let restored = db.resume("user", "t", "v1").unwrap();
            assert_eq!(restored.shell().state(), run.shell().state());
        } else {
            assert!(db.resume("user", "t", "v1").is_err())
        }
    }
}
#[test]
fn crash_writer() {
    let Some(path) = std::env::var_os("DUPLIX_CRASH_FIXTURE") else {
        return;
    };
    let mut db = Store::open(path).unwrap();
    let mode = if std::env::var_os("DUPLIX_ONLY_LOG").is_some() {
        Mode::Journal
    } else {
        Mode::Full
    };
    let mut r = db.create("user", initial(), mode).unwrap();
    for cmd in review() {
        db.update(&mut r, |s| s.submit(cmd)).unwrap();
    }
    db.update(&mut r, |s| s.claim(4)).unwrap();
    db.update(&mut r, |s| s.dispatch(4)).unwrap();
    std::process::exit(73)
}
#[test]
fn process_restart_after_lost_receipt() {
    for only_log in [false, true] {
        let path = std::env::temp_dir().join(format!(
            "duplix-{}-{only_log}-{}.sqlite",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let mut child = std::process::Command::new(std::env::current_exe().unwrap());
        child
            .args(["--exact", "crash_writer"])
            .env("DUPLIX_CRASH_FIXTURE", &path);
        if only_log {
            child.env("DUPLIX_ONLY_LOG", "1");
        }
        assert_eq!(child.status().unwrap().code(), Some(73));
        let mut db = Store::open(&path).unwrap();
        assert!(db.inspect("other", "t").is_err());
        assert!(db.inspect("user", "t").unwrap().unsafe_to_repeat());
        assert!(db.resume("user", "t", "wrong").is_err());
        if only_log {
            assert!(db.resume("user", "t", "v1").is_err())
        } else {
            let mut stale = db.resume("user", "t", "v1").unwrap();
            let mut current = db.resume("user", "t", "v1").unwrap();
            assert!(
                db.update(&mut stale, |s| s.submit(command(4, Event::Cancel)))
                    .is_err()
            );
            assert!(db.update(&mut current, |s| s.dispatch(4)).is_err());
            assert!(
                db.update(&mut current, |s| s.submit(review().pop().unwrap()))
                    .unwrap()
                    .duplicate
            );
        }
        db.erase("user", "t").unwrap();
        assert!(db.inspect("user", "t").is_err());
        drop(db);
        std::fs::remove_file(path).unwrap();
    }
}
#[test]
fn latency_and_queue_limits() {
    let mut times = vec![];
    for _ in 0..30 {
        let mut s = prepared();
        s.claim(4).unwrap();
        let now = std::time::Instant::now();
        s.block("audio".into()).unwrap();
        assert!(s.dispatch(4).is_err());
        s.submit(command(4, Event::Cancel)).unwrap();
        assert_eq!(s.state().phase(), &Phase::Cleaning);
        times.push(now.elapsed().as_micros());
    }
    times.sort();
    eprintln!(
        "local block through snapshot μs p50={} p95={} max={}",
        times[14], times[28], times[29]
    );
    assert!(times[28] < 10000 && times[29] < 50000);
    for n in [1, 100, 101] {
        let mut init = initial();
        init.steps = 100;
        let mut s = Shell::new(init).unwrap();
        s.submit(command(0, Event::Start)).unwrap();
        let work = s
            .submit(command(
                1,
                Event::Reads {
                    queries: vec!["q".into(); n],
                },
            ))
            .unwrap();
        if n > 100 {
            assert_eq!(work.effects, [Effect::Cleanup]);
        } else {
            assert_eq!(work.effects.len(), n);
            assert_eq!(
                s.submit(command(2, Event::Cancel)).unwrap().effects,
                [Effect::Cleanup]
            );
        }
    }
}

#[test]
fn same_fixture_across_embedded_and_persistent_hosts() {
    use duplix_protocol::HostCommand;
    use duplix_runtime::host::Host;
    let fixture: serde_json::Value =
        serde_json::from_str(include_str!("../../duplix-core/tests/replay.json")).unwrap();
    let initial: Initial = serde_json::from_value(fixture["initial"].clone()).unwrap();
    let mut kernel = State::new(initial.clone()).unwrap();
    let mut host = Host::new(initial.clone()).unwrap();
    let mut store = Store::open(":memory:").unwrap();
    let mut durable = store.create("user", initial.clone(), Mode::Full).unwrap();
    let mut memory = Run::memory(initial.clone()).unwrap();
    for (i, raw) in fixture["events"].as_array().unwrap().iter().enumerate() {
        let input: Input = serde_json::from_value(raw.clone()).unwrap();
        let parent = i as u64;
        let command = Command {
            id: i.to_string(),
            parent,
            input: input.clone(),
            attempt: None,
        };
        let reply = host
            .command(
                1,
                HostCommand::Fact {
                    id: i.to_string(),
                    parent,
                    elapsed_ms: input.elapsed_ms,
                    event: raw["event"].clone(),
                    attempt: None,
                },
            )
            .unwrap();
        let expected = step(&kernel, input);
        assert_eq!(
            reply.effects,
            serde_json::to_value(&expected.effects)
                .unwrap()
                .as_array()
                .unwrap()
                .clone()
        );
        kernel = expected.next_state;
        assert_eq!(
            (reply.revision, reply.steps, reply.millis),
            (kernel.revision(), kernel.steps(), kernel.remaining_ms())
        );
        assert_eq!(&reply.phase, kernel.phase());
        for run in [&mut memory, &mut durable] {
            let commit = store.update(run, |s| s.submit(command.clone())).unwrap();
            assert_eq!(commit.effects, expected.effects);
            assert_eq!(run.shell().state(), &kernel, "event {i}");
        }
        durable = store
            .resume("user", &initial.task, &initial.binding)
            .unwrap();
        assert_eq!(durable.shell().state(), &kernel, "reopened event {i}");
    }
}

#[test]
fn time_is_monotone_and_question_waits_are_free() {
    let mut s = Shell::new(initial()).unwrap();
    for c in review().into_iter().take(3) {
        s.submit(c).unwrap();
    }
    let prior = s.state().remaining_ms();
    let mut yes = command(3, Event::Decision { approved: true });
    yes.input.elapsed_ms = u64::MAX;
    s.submit(yes.clone()).unwrap();
    assert!(s.submit(yes).unwrap().duplicate);
    assert_eq!(s.state().remaining_ms(), prior);
    s.claim(4).unwrap();
    s.dispatch(4).unwrap();
    let mut end = command(
        4,
        Event::Result {
            status: Receipt::Reviewed,
            message: "ok".into(),
            impact: None,
        },
    );
    end.attempt = Some(4);
    end.input.elapsed_ms = u64::MAX;
    assert_eq!(s.submit(end).unwrap().effects, [Effect::Cleanup]);
    assert_eq!(s.state().remaining_ms(), 0);
    assert!(s.dispatch(4).is_err());
}

#[test]
fn model_retry_has_one_owner() {
    let mut s = Shell::new(initial()).unwrap();
    s.submit(command(0, Event::Start)).unwrap();
    let retry = command(1, Event::RetryModel { status: 503 });
    assert_eq!(
        s.submit(retry.clone()).unwrap().effects,
        [Effect::Model {
            turn: 1,
            retry: true
        }]
    );
    assert!(s.submit(retry).unwrap().effects.is_empty());
    assert!(
        s.submit(command(2, Event::RetryModel { status: 429 }))
            .is_err()
    );
    s.submit(command(2, Event::Cancel)).unwrap();
    assert!(
        s.submit(command(3, Event::RetryModel { status: 503 }))
            .is_err()
    );
}

#[test]
fn durable_barrier_survives_restart_and_deleted_store_fails_closed() {
    let mut db = Store::open(":memory:").unwrap();
    let mut run = db.create("user", initial(), Mode::Full).unwrap();
    for cmd in review() {
        db.update(&mut run, |s| s.submit(cmd)).unwrap();
    }
    db.update(&mut run, |s| s.claim(4)).unwrap();
    db.update(&mut run, |s| s.block("voice".into())).unwrap();
    let mut restored = db.resume("user", "t", "v1").unwrap();
    assert!(restored.shell().blocked());
    assert!(db.update(&mut restored, |s| s.dispatch(4)).is_err());
    db.update(&mut restored, |s| s.release("voice")).unwrap();
    assert!(db.update(&mut restored, |s| s.dispatch(4)).is_err());
    db.erase("user", "t").unwrap();
    assert!(
        db.update(&mut restored, |s| s.submit(command(4, Event::Cancel)))
            .is_err()
    );
    assert_eq!(restored.shell().state().revision(), 4);
    assert!(db.resume("user", "t", "v1").is_err());
}

#[test]
fn final_reservation_has_one_winner() {
    let mut init = initial();
    init.steps = 1;
    let mut s = Shell::new(init).unwrap();
    s.submit(command(0, Event::Start)).unwrap();
    let a = s
        .prepare(command(
            1,
            Event::Reads {
                queries: vec!["A".into()],
            },
        ))
        .unwrap();
    let b = s
        .prepare(command(
            1,
            Event::Reads {
                queries: vec!["B".into()],
            },
        ))
        .unwrap();
    assert_eq!(s.commit(a).unwrap().effects.len(), 1);
    assert!(s.commit(b).is_err());
    assert_eq!(s.state().reserved(), 1);
    let receipt = command(2, Event::ReadResult { id: 0, value: None });
    s.submit(receipt.clone()).unwrap();
    assert!(s.submit(receipt).unwrap().effects.is_empty());
    assert_eq!((s.state().reserved(), s.state().steps()), (0, 1));
    assert_eq!(
        s.submit(command(
            3,
            Event::Reads {
                queries: vec!["B".into()]
            }
        ))
        .unwrap()
        .effects,
        [Effect::Cleanup]
    );
}
