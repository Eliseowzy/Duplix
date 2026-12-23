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
