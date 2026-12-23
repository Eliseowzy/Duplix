use duplix_runtime::{
    adaptation::{Binding, Proposal, Registry},
    evaluation::{Request, Verdict},
    storage::Store,
};
fn change(r: &mut Registry, id: &str, scope: &str, priority: u32, version: &str) {
    let req = Request {
        binding: version.into(),
        evidence: "e1".into(),
        threshold: 5,
        required: vec![],
    };
    let component = format!("{id}-child");
    r.evaluation.accept(&component, req.clone(), true).unwrap();
    r.evaluation.publish(&component, Some(7)).unwrap();
    r.evaluation
        .accept(
            id,
            Request {
                required: vec![component],
                ..req
            },
            true,
        )
        .unwrap();
    r.evaluation.publish(id, Some(10)).unwrap();
    let binding = Binding {
        id: version.into(),
        model: version.into(),
        credential_ref: format!("secret-{version}"),
        tools: "v1".into(),
        prompt: "policy".into(),
        rules: 1,
    };
    r.propose(
        id,
        Proposal {
            base: r.generation(),
            binding,
            report: id.into(),
            scope: scope.into(),
            priority,
        },
    )
    .unwrap();
    r.approve(id, "reviewer").unwrap();
}
#[test]
fn withdrawal_and_competing_publication() {
    let mut db = Store::open(":memory:").unwrap();
    db.transact(|r| {
        change(r, "a", "default", 1, "A");
        Ok(())
    })
    .unwrap();
    db.transact(|r| {
        assert_eq!(r.evaluation.publish("a", Some(10))?, Verdict::Pass(10));
        assert!(r.evaluation.publish("a", Some(11)).is_err());
        assert!(r.evaluation.cancel("a").is_err());
        r.evaluation.withdraw("a-child")
    })
    .unwrap();
    assert!(db.transact(|r| r.activate("a")).is_err());
    db.transact(|r| {
        assert_eq!(r.generation(), 0);
        change(r, "b", "default", 1, "B");
        r.revoke("b");
        assert!(r.activate("b").is_err());
        Ok(())
    })
    .unwrap();
}
#[test]
fn activation_overlap_rollback_and_stale_replay() {
    let mut db = Store::open(":memory:").unwrap();
    db.transact(|r| {
        change(r, "a", "default", 1, "A");
        change(r, "stale", "default", 1, "X");
        r.activate("a")?;
        assert!(r.activate("stale").is_err());
        let old = r.resolve(&["default"])?.clone();
        change(r, "b", "task", 2, "B");
        r.activate("b")?;
        assert_eq!(r.resolve(&["task", "default"])?.model, "B");
        assert_eq!(old.model, "A");
        change(r, "c", "task", 2, "A");
        r.activate("c")?;
        assert_eq!(r.resolve(&["task", "default"])?, &old);
        change(r, "tie", "other", 2, "Z");
        r.activate("tie")?;
        assert!(r.resolve(&["other", "task"]).is_err());
        Ok(())
    })
    .unwrap();
    db.transact(|r| {
        assert_eq!(r.activate("a")?, 1);
        assert_eq!(r.generation(), 4);
        r.disable("secret-A");
        assert!(r.resolve(&["default"]).is_err());
        Ok(())
    })
    .unwrap();
}

#[test]
fn missing_evidence_and_cancellation_never_authorize_change() {
    let mut reg = Registry::default();
    let request = Request {
        binding: "v".into(),
        evidence: "source".into(),
        threshold: 50,
        required: vec![],
    };
    assert!(reg.evaluation.accept("a", request.clone(), false).is_err());
    reg.evaluation.accept("a", request.clone(), true).unwrap();
    assert_eq!(reg.evaluation.publish("a", None).unwrap(), Verdict::Missing);
    assert!(!reg.evaluation.valid("a", "v"));
    assert!(reg.evaluation.publish("a", Some(100)).is_err());
    reg.evaluation.accept("b", request.clone(), true).unwrap();
    reg.evaluation.cancel("b").unwrap();
    assert!(reg.evaluation.publish("b", Some(100)).is_err());
    assert!(
        reg.evaluation
            .accept(
                "aggregate",
                Request {
                    required: vec!["a".into()],
                    ..request
                },
                true
            )
            .is_err()
    );
}

#[test]
fn concurrent_withdrawal_fences_prepared_activation() {
    let path = std::env::temp_dir().join(format!(
        "duplix-cas-{}-{}.sqlite",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let mut writer = Store::open(&path).unwrap();
    let mut other = Store::open(&path).unwrap();
    writer
        .transact(|r| {
            change(r, "a", "default", 1, "A");
            Ok(())
        })
        .unwrap();
    let lost = writer.transact(|r| {
        r.activate("a")?;
        other.transact(|concurrent| concurrent.evaluation.withdraw("a-child"))?;
        Ok(())
    });
    assert!(lost.is_err());
    drop(writer);
    drop(other);
    let mut reopened = Store::open(&path).unwrap();
    reopened
        .transact(|r| {
            assert_eq!(r.generation(), 0);
            assert!(!r.evaluation.valid("a", "A"));
            assert!(r.activate("a").is_err());
            change(r, "b", "default", 1, "B");
            r.activate("b")?;
            Ok(())
        })
        .unwrap();
    drop(reopened);
    std::fs::remove_file(path).unwrap();
}

#[test]
fn activation_then_withdrawal_keeps_history_but_disables_new_use() {
    let mut db = Store::open(":memory:").unwrap();
    db.transact(|r| {
        change(r, "a", "default", 1, "A");
        r.activate("a")?;
        r.evaluation.withdraw("a-child")?;
        assert!(r.resolve(&["default"]).is_err());
        assert_eq!(r.activate("a")?, 1);
        assert_eq!(r.generation(), 1);
        Ok(())
    })
    .unwrap();
}

use duplix_runtime::{
    adaptation::ProposalState,
    shell::{Command, Event, Input},
    storage::Mode,
};
use duplix_types::Initial;
fn run(id: &str, binding: &str) -> Initial {
    Initial {
        rules: 1,
        task: id.into(),
        run: id.into(),
        binding: binding.into(),
        goal: "synthetic".into(),
        millis: 1000,
        steps: 5,
    }
}
fn command(parent: u64, event: Event) -> Command {
    Command {
        id: parent.to_string(),
        parent,
        attempt: None,
        input: Input {
            event,
            elapsed_ms: 0,
        },
    }
}
#[test]
fn admission_activation_rollback_binding_and_audit() {
    let mut db = Store::open(":memory:").unwrap();
    let a = db
        .transact(|r| {
            change(r, "p1", "desktop", 1, "v1");
            r.activate("p1")?;
            change(r, "p2", "desktop", 1, "v2");
            Ok(r.resolve(&["desktop"])?.clone())
        })
        .unwrap();
    let mut first = db
        .create_bound("u", run("r1", "v1"), Mode::Full, &["desktop"], &a)
        .unwrap();
    let b = db
        .transact(|r| {
            r.activate("p2")?;
            Ok(r.resolve(&["desktop"])?.clone())
        })
        .unwrap();
    assert!(
        db.create_bound("u", run("r2", "v1"), Mode::Full, &["desktop"], &a)
            .is_err()
    );
    assert!(db.adoption("u", "r2").is_err());
    db.create_bound("u", run("r2", "v2"), Mode::Full, &["desktop"], &b)
        .unwrap();
    assert_eq!(first.shell().state().initial().binding, "v1");
    db.transact(|r| {
        change(r, "rollback", "desktop", 1, "v1");
        assert_eq!(r.activate("rollback")?, 3);
        assert_eq!(r.activate("p1")?, 1);
        assert_eq!(r.generation(), 3);
        r.revoke("p1");
        assert_eq!(r.status("p1"), Some(ProposalState::Activated(1)));
        Ok(())
    })
    .unwrap();
    assert_eq!(db.adoption("u", "r1").unwrap(), ("p1".into(), 1));
    assert_eq!(db.adoption("u", "r2").unwrap(), ("p2".into(), 2));
    assert!(db.adoption("other", "r1").is_err());
    let call = duplix_runtime::shell::Call {
        id: "1".into(),
        name: "type".into(),
        arguments: serde_json::json!({"text":"example"}),
    };
    for c in [
        command(0, Event::Start),
        command(
            1,
            Event::Tools {
                calls: vec![call],
                superseded: false,
            },
        ),
        command(2, Event::Reviewed { required: false }),
    ] {
        db.update(&mut first, |s| s.submit(c)).unwrap();
    }
    db.update(&mut first, |s| s.claim(3)).unwrap();
    db.transact(|r| {
        r.disable("secret-v1");
        Ok(())
    })
    .unwrap();
    assert!(db.update(&mut first, |s| s.dispatch(3)).is_err());
    assert!(!first.shell().journal().unsafe_to_repeat());
}
#[test]
fn isolated_feedback_crosses_commit_only_while_valid() {
    for withdraw_first in [true, false] {
        let mut db = Store::open(":memory:").unwrap();
        db.transact(|r| {
            change(r, "E19", "test", 1, "A");
            Ok(())
        })
        .unwrap();
        let mut execution = db.create("u", run("r", "A"), Mode::Full).unwrap();
        db.update(&mut execution, |s| s.submit(command(0, Event::Start)))
            .unwrap();
        let feedback = command(
            1,
            Event::Judgment {
                report: "E19".into(),
                allow: true,
            },
        );
        let candidate = execution.shell().prepare(feedback).unwrap();
        if withdraw_first {
            db.transact(|r| r.evaluation.withdraw("E19-child")).unwrap();
        }
        let commit = db.update(&mut execution, |s| s.commit(candidate));
        assert_eq!(commit.is_err(), withdraw_first);
        db.transact(|r| {
            r.evaluation.withdraw("E19-child")?;
            assert_eq!(r.status("E19"), Some(ProposalState::Withdrawn));
            assert!(r.activate("E19").is_err());
            Ok(())
        })
        .unwrap();
        let recovered = db.resume("u", "r", "A").unwrap();
        assert_eq!(
            recovered.shell().state().revision(),
            if withdraw_first { 1 } else { 2 }
        );
    }
}

#[test]
fn report_checkpoint_worker() {
    let Some(path) = std::env::var_os("DUPLIX_REPORT_CHECKPOINT") else {
        return;
    };
    let stage = std::env::var("DUPLIX_REPORT_STAGE").unwrap();
    let mut db = Store::open(path).unwrap();
    db.transact(|r| {
        r.evaluation.accept(
            "E",
            Request {
                binding: "A".into(),
                evidence: "basis".into(),
                threshold: 1,
                required: vec![],
            },
            true,
        )
    })
    .unwrap();
    db.transact(|r| {
        r.evaluation.publish("E", Some(2))?;
        if stage == "uncommitted" {
            std::process::exit(76)
        }
        Ok(())
    })
    .unwrap();
    if stage == "revoked" {
        db.transact(|r| {
            assert_eq!(r.evaluation.remove_evidence("basis"), 1);
            Ok(())
        })
        .unwrap();
    }
    std::process::exit(76)
}

#[test]
fn report_process_death_does_not_republish_or_resurrect() {
    for stage in ["uncommitted", "committed", "revoked"] {
        let path = std::env::temp_dir().join(format!(
            "duplix-{}-{}-{}.sqlite",
            std::process::id(),
            stage,
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let status = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "report_checkpoint_worker"])
            .env("DUPLIX_REPORT_STAGE", stage)
            .env("DUPLIX_REPORT_CHECKPOINT", &path)
            .status()
            .unwrap();
        assert_eq!(status.code(), Some(76));
        let mut db = Store::open(&path).unwrap();
        db.transact(|r| {
            assert_eq!(r.evaluation.valid("E", "A"), stage == "committed");
            match stage {
                "uncommitted" => {
                    assert_eq!(r.evaluation.publish("E", Some(3))?, Verdict::Pass(3));
                }
                "committed" => {
                    assert!(r.evaluation.publish("E", Some(3)).is_err());
                }
                _ => {
                    assert!(r.evaluation.publish("E", Some(2)).is_err());
                }
            }
            Ok(())
        })
        .unwrap();
        drop(db);
        std::fs::remove_file(path).unwrap();
    }
}

#[test]
fn fixed_rule_missing_evidence_timeout_and_batch_denominators() {
    use duplix_runtime::evaluation::{Check, Evaluation};
    let mut e = Evaluation::default();
    let request = Request {
        binding: "original".into(),
        evidence: "permitted-summary".into(),
        threshold: 4,
        required: vec![],
    };
    let mut check = Check {
        version: "v1".into(),
        facts: [
            ("a", Some(true)),
            ("b", Some(true)),
            ("c", Some(true)),
            ("d", Some(false)),
        ]
        .into_iter()
        .map(|(k, v)| (k.into(), v))
        .collect(),
    };
    assert_eq!(check.unmet(), ["d"]);
    assert!(e.accept("raw", request.clone(), false).is_err());
    for id in ["fail", "repeat", "a", "b", "missing", "timeout"] {
        e.accept(id, request.clone(), true).unwrap();
    }
    assert_eq!(e.check("fail", check.clone()).unwrap(), Verdict::Fail(3));
    assert_eq!(e.check("repeat", check.clone()).unwrap(), Verdict::Fail(3));
    check.facts.insert("d".into(), Some(true));
    assert!(e.check("fail", check.clone()).is_err());
    for id in ["a", "b"] {
        assert_eq!(e.check(id, check.clone()).unwrap(), Verdict::Pass(4));
    }
    assert!(!e.valid("a", "candidate"));
    check.facts.insert("d".into(), None);
    assert_eq!(e.check("missing", check).unwrap(), Verdict::Missing);
    assert_eq!(e.timeout("timeout").unwrap(), Verdict::TimedOut);
    assert!(e.publish("timeout", Some(4)).is_err());
    let batch = e
        .group(
            "all",
            "original",
            vec!["a".into(), "b".into(), "fail".into(), "missing".into()],
        )
        .unwrap();
    assert_eq!((batch.measured, batch.applicable, batch.missing), (3, 4, 1));
    assert_eq!(batch.measured_pass_rate(), Some((2, 3)));
    assert_eq!((batch.passed, batch.applicable), (2, 4));
    assert_eq!(
        e.group("none", "original", vec!["missing".into()])
            .unwrap()
            .measured_pass_rate(),
        None
    );
    e.withdraw("a").unwrap();
    assert!(e.summary("all").is_err());
    assert!(e.valid("b", "original"));
    assert!(e.publish("a", Some(4)).is_err());
}

fn test_path(name: &str) -> std::path::PathBuf {
    std::env::temp_dir().join(format!(
        "duplix-{}-{}-{}.sqlite",
        std::process::id(),
        name,
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ))
}

#[test]
fn activation_checkpoint_worker() {
    let Some(path) = std::env::var_os("DUPLIX_ACTIVATION_DB") else {
        return;
    };
    let stage = std::env::var("DUPLIX_ACTIVATION_STAGE").unwrap();
    let mut db = Store::open(path).unwrap();
    db.transact(|r| {
        assert_eq!(r.activate("p2")?, 2);
        if stage == "inside" {
            std::process::exit(77)
        }
        Ok(())
    })
    .unwrap();
    if stage == "rollback" {
        db.transact(|r| {
            change(r, "back", "desktop", 1, "v1");
            assert_eq!(r.activate("back")?, 3);
            Ok(())
        })
        .unwrap()
    }
    std::process::exit(77)
}

#[test]
fn interrupted_activation_and_two_process_admission_orders() {
    for stage in ["inside", "after", "rollback"] {
        let path = test_path(stage);
        let mut db = Store::open(&path).unwrap();
        let a = db
            .transact(|r| {
                change(r, "p1", "desktop", 1, "v1");
                r.activate("p1")?;
                change(r, "p2", "desktop", 1, "v2");
                Ok(r.resolve(&["desktop"])?.clone())
            })
            .unwrap();
        db.create_bound("u", run("first", "v1"), Mode::Full, &["desktop"], &a)
            .unwrap();
        let code = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "activation_checkpoint_worker"])
            .env("DUPLIX_ACTIVATION_DB", &path)
            .env("DUPLIX_ACTIVATION_STAGE", stage)
            .status()
            .unwrap()
            .code();
        assert_eq!(code, Some(77));
        let mut restart = Store::open(&path).unwrap();
        let (binding, generation) = restart
            .transact(|r| {
                if stage == "inside" {
                    assert_eq!(r.generation(), 1);
                    assert_eq!(r.status("p2"), Some(ProposalState::Prepared));
                } else {
                    assert_eq!(r.status("p2"), Some(ProposalState::Activated(2)));
                }
                assert_eq!(r.activate("p2")?, 2);
                assert_eq!(r.activate("p1")?, 1);
                assert_eq!(r.generation(), if stage == "rollback" { 3 } else { 2 });
                Ok((r.resolve(&["desktop"])?.clone(), r.generation()))
            })
            .unwrap();
        if stage != "rollback" {
            assert!(
                db.create_bound("u", run("second", "v1"), Mode::Full, &["desktop"], &a)
                    .is_err()
            );
            assert!(db.adoption("u", "second").is_err());
        }
        db.create_bound(
            "u",
            run("second", &binding.id),
            Mode::Full,
            &["desktop"],
            &binding,
        )
        .unwrap();
        assert_eq!(restart.adoption("u", "first").unwrap(), ("p1".into(), 1));
        let proposal = if stage == "rollback" { "back" } else { "p2" };
        assert_eq!(
            restart.adoption("u", "second").unwrap(),
            (proposal.into(), generation as i64)
        );
        assert_eq!(
            restart
                .resume("u", "first", "v1")
                .unwrap()
                .shell()
                .state()
                .initial()
                .binding,
            "v1"
        );
        drop(restart);
        drop(db);
        std::fs::remove_file(path).unwrap();
    }
}

#[test]
fn deletion_of_adoption_or_link_never_silently_weakens_recovery() {
    use duplix_runtime::storage::Retention;
    for table in ["adoptions", "links"] {
        let path = test_path(table);
        let mut db = Store::open(&path).unwrap();
        let mut active = if table == "adoptions" {
            let binding = db
                .transact(|r| {
                    change(r, "p1", "desktop", 1, "v1");
                    r.activate("p1")?;
                    Ok(r.resolve(&["desktop"])?.clone())
                })
                .unwrap();
            db.create_bound("u", run("first", "v1"), Mode::Full, &["desktop"], &binding)
                .unwrap()
        } else {
            db.retain(
                "u",
                run("first", "v1"),
                Mode::Full,
                Retention {
                    command: "c",
                    issued: 1,
                    expires: 500,
                },
            )
            .unwrap()
        };
        for c in [
            command(0, Event::Start),
            command(
                1,
                Event::Tools {
                    calls: vec![duplix_runtime::shell::Call {
                        id: "a".into(),
                        name: "type".into(),
                        arguments: serde_json::json!({"text":"test"}),
                    }],
                    superseded: false,
                },
            ),
            command(2, Event::Reviewed { required: false }),
        ] {
            db.update(&mut active, |s| s.submit(c)).unwrap();
        }
        db.update(&mut active, |s| s.claim(3)).unwrap();
        rusqlite::Connection::open(&path)
            .unwrap()
            .execute(&format!("DELETE FROM {table}"), [])
            .unwrap();
        assert!(db.update(&mut active, |s| s.dispatch(3)).is_err());
        assert!(!active.shell().journal().unsafe_to_repeat());
        assert!(db.resume("u", "first", "v1").is_err());
        assert!(db.recover("u", "first", "v1", Some(("c", 7))).is_err());
        assert!(db.inspect("u", "first").is_ok());
        db.update(&mut active, |s| s.submit(command(3, Event::Cancel)))
            .unwrap();
        db.create("u", run("independent", "v1"), Mode::Full)
            .unwrap();
        drop(db);
        std::fs::remove_file(path).unwrap();
    }
}
