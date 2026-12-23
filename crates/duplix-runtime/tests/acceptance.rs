// Additional acceptance tests use the public API only. No production services.
use duplix_runtime::{
    adaptation::{Binding, Proposal, ProposalState, Registry},
    evaluation::{Check, Request, Verdict},
    storage::{Mode, Store},
};
use duplix_types::Initial;

fn binding(id: &str) -> Binding {
    Binding {
        id: id.into(),
        model: id.into(),
        credential_ref: format!("credential-{id}"),
        tools: "tools-1".into(),
        prompt: "policy-1".into(),
        rules: 1,
    }
}
fn request(id: &str) -> Request {
    Request {
        binding: id.into(),
        evidence: format!("summary-{id}"),
        threshold: 4,
        required: vec![],
    }
}
fn proposal(id: &str, report: &str) -> Proposal {
    Proposal {
        scope: "default".into(),
        binding: binding(id),
        report: report.into(),
        priority: 1,
        base: 0,
    }
}
fn checks(fourth: Option<bool>) -> Check {
    Check {
        version: "criteria-v1".into(),
        facts: [
            ("a".into(), Some(true)),
            ("b".into(), Some(true)),
            ("c".into(), Some(true)),
            ("d".into(), fourth),
        ]
        .into(),
    }
}
#[test]
fn four_predicates_two_versions_and_grants() {
    let mut r = Registry::default();
    for id in ["first", "independent", "missing", "timeout", "baseline"] {
        r.evaluation.accept(id, request("v1"), true).unwrap();
    }
    r.evaluation.accept("current", request("v2"), true).unwrap();
    for id in ["first", "independent"] {
        let check = checks(Some(false));
        assert_eq!(check.unmet(), ["d"]);
        assert_eq!(r.evaluation.check(id, check).unwrap(), Verdict::Fail(3));
        assert!(!r.evaluation.valid(id, "v2"));
    }
    assert!(r.evaluation.accept("first", request("v2"), true).is_err());
    assert_eq!(
        r.evaluation.check("missing", checks(None)).unwrap(),
        Verdict::Missing
    );
    assert_eq!(r.evaluation.timeout("timeout").unwrap(), Verdict::TimedOut);
    assert_eq!(
        r.evaluation.check("baseline", checks(Some(true))).unwrap(),
        Verdict::Pass(4)
    );
    assert!(!r.evaluation.valid("baseline", "v2"));
    assert!(r.propose("candidate", proposal("v2", "baseline")).is_err());
    assert!(r.propose("candidate", proposal("v2", "current")).is_err());
    r.evaluation.check("current", checks(Some(true))).unwrap();
    r.propose("candidate", proposal("v2", "current")).unwrap();
    assert!(r.activate("candidate").is_err());
    assert!(r.approve("candidate", "").is_err());
    r.approve("candidate", "reviewer").unwrap();
    let mut altered = proposal("v2", "current");
    altered.binding.tools = "different".into();
    assert!(r.propose("candidate", altered).is_err());
    r.revoke("candidate");
    assert!(r.activate("candidate").is_err());
    assert_eq!(r.status("candidate"), Some(ProposalState::Withdrawn));
    assert_eq!(r.generation(), 0);
    r.propose("fresh", proposal("v2", "current")).unwrap();
    r.approve("fresh", "reviewer").unwrap();
    assert_eq!(r.activate("fresh").unwrap(), 1);
    assert!(r.approve("fresh", "new").is_err());
}
#[test]
fn two_connections_publish_cancel_activate_and_revoke() {
    for order in ["cancel", "publish", "revoke", "activate"] {
        let path = std::env::temp_dir().join(format!(
            "duplix-race-{}-{order}-{}.sqlite",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let mut a = Store::open(&path).unwrap();
        let mut b = Store::open(&path).unwrap();
        a.transact(|r| {
            r.evaluation.accept("r", request("v1"), true)?;
            if matches!(order, "revoke" | "activate") {
                r.evaluation.publish("r", Some(4))?;
                r.propose("p", proposal("v1", "r"))?;
                r.approve("p", "reviewer")?;
            }
            Ok(())
        })
        .unwrap();
        // Pause before A's compare-and-swap. B commits against the original version.
        let loser = a.transact(|r| {
            match order {
                "cancel" => {
                    r.evaluation.publish("r", Some(4))?;
                    b.transact(|t| t.evaluation.cancel("r"))?;
                }
                "publish" => {
                    r.evaluation.cancel("r")?;
                    b.transact(|t| t.evaluation.publish("r", Some(4)))?;
                }
                "revoke" => {
                    r.activate("p")?;
                    b.transact(|t| {
                        t.revoke("p");
                        Ok(())
                    })?;
                }
                _ => {
                    r.revoke("p");
                    b.transact(|t| t.activate("p"))?;
                }
            }
            Ok(())
        });
        assert_eq!(loser, Err("configuration conflict"));
        a.transact(|r| {
            match order {
                "cancel" => assert!(r.evaluation.publish("r", Some(4)).is_err()),
                "publish" => {
                    assert!(r.evaluation.cancel("r").is_err());
                    assert!(r.evaluation.valid("r", "v1"));
                }
                "revoke" => {
                    assert!(r.activate("p").is_err());
                    assert_eq!(r.generation(), 0);
                }
                _ => {
                    r.revoke("p");
                    assert_eq!(r.activate("p")?, 1);
                    r.disable("credential-v1");
                    assert_eq!(r.status("p"), Some(ProposalState::ReviewRequired(1)));
                    assert!(r.resolve(&["default"]).is_err());
                }
            }
            Ok(())
        })
        .unwrap();
        drop(a);
        drop(b);
        std::fs::remove_file(path).unwrap();
    }
}
#[test]
fn overlapping_selection_changed_before_revision_zero() {
    let mut db = Store::open(":memory:").unwrap();
    let mut chosen = binding("v1");
    for (id, scope, priority) in [("v1", "default", 1), ("v2", "task", 2), ("v3", "team", 2)] {
        db.transact(|r| {
            r.evaluation.accept(id, request(id), true)?;
            r.evaluation.publish(id, Some(4))?;
            r.propose(
                id,
                Proposal {
                    scope: scope.into(),
                    priority,
                    base: r.generation(),
                    ..proposal(id, id)
                },
            )?;
            r.approve(id, "human")?;
            r.activate(id)?;
            Ok(())
        })
        .unwrap();
        let init = |v: &str| Initial {
            task: id.into(),
            run: id.into(),
            binding: v.into(),
            rules: 1,
            millis: 1000,
            steps: 1,
            goal: "local".into(),
        };
        let scopes = ["default", "task", "team"];
        if id == "v1" {
            continue;
        }
        assert!(
            db.create_bound("u", init(&chosen.id), Mode::Full, &scopes, &chosen)
                .is_err()
        );
        assert!(db.adoption("u", id).is_err());
        if id == "v2" {
            chosen = binding("v2");
            db.create_bound("u", init("v2"), Mode::Full, &scopes, &chosen)
                .unwrap();
        } else {
            assert!(db.transact(|r| Ok(r.resolve(&scopes)?.clone())).is_err());
            assert!(db.resume("u", "v3", "v3").is_err());
        }
    }
    assert_eq!(db.adoption("u", "v2").unwrap(), ("v2".into(), 2));
}

#[test]
fn timed_grant_is_checked_at_activation_and_not_spent_by_a_retry() {
    let mut db = Store::open(":memory:").unwrap();
    db.transact(|r| {
        r.evaluation.accept("r", request("v1"), true)?;
        r.evaluation.publish("r", Some(4))?;
        for id in ["expired", "live"] {
            r.propose(id, proposal("v1", "r"))?;
            r.approve_window(id, "owner", 10, 20)?;
        }
        Ok(())
    })
    .unwrap();
    for clock in [None, Some(9), Some(20), Some(100)] {
        assert!(db.transact(|r| r.activate_at("expired", clock)).is_err());
    }
    db.transact(|r| {
        assert_eq!(r.generation(), 0);
        assert_eq!(r.activate_at("live", Some(19))?, 1);
        assert_eq!(r.activate_at("live", Some(100))?, 1);
        assert_eq!(r.generation(), 1);
        Ok(())
    })
    .unwrap();
}
