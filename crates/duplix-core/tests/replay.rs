use duplix_core::{Call, Effect, Event, Input, Outcome, State, Transition, step};
use duplix_types::{Initial, Phase};
use serde_json::{Value, from_value, json, to_value};

fn sample() -> Value {
    serde_json::from_str(include_str!("replay.json")).unwrap()
}
fn initial() -> Initial {
    from_value(sample()["initial"].clone()).unwrap()
}
fn send(s: &State, event: Event) -> Transition {
    step(
        s,
        Input {
            elapsed_ms: 1,
            event,
        },
    )
}

fn replay(input: Value, expected: Value) -> Result<(State, Vec<String>), String> {
    let mut actual = State::new(from_value(input["initial"].clone()).map_err(|e| e.to_string())?)?;
    let mut reference = expected["state"].clone();
    reference["initial"] = input["initial"].clone();
    let mut errors = vec![];
    let events = input["events"].as_array().ok_or("events")?;
    let checks = expected["changes"].as_array().unwrap();
    if events.len() != checks.len() {
        return Err("length mismatch".into());
    }
    for (i, (event, check)) in events.iter().zip(checks).enumerate() {
        let n = i + 1;
        let result = step(
            &actual,
            from_value(event.clone()).map_err(|e| format!("event {n}: {e}"))?,
        );
        actual = result.next_state;
        reference
            .as_object_mut()
            .unwrap()
            .extend(check[0].as_object().unwrap().clone());
        let value = to_value(&actual).unwrap();
        for key in reference.as_object().unwrap().keys() {
            if reference[key] != value[key] {
                errors.push(format!(
                    "v1 replay event {n} {key}: expected {}, got {}",
                    reference[key], value[key]
                ));
            }
        }
        if value != reference && errors.is_empty() {
            errors.push(format!("extra field {value}"))
        }
        if check[1] != to_value(&result.effects).unwrap() {
            errors.push(format!(
                "v1 replay event {n} effects: expected {}, got {:?}",
                check[1], result.effects
            ));
        }
    }
    Ok((actual, errors))
}
#[test]
fn independent_trace_and_fault_location() {
    let mut expected: Value = serde_json::from_str(include_str!("expected.json")).unwrap();
    let (end, errors) = replay(sample(), expected.clone()).unwrap();
    assert!(errors.is_empty(), "{errors:?}");
    expected["changes"][2][0]["reserved"] = json!(42);
    let (same, errors) = replay(sample(), expected.clone()).unwrap();
    assert_eq!(errors.len(), 1);
    assert!(errors[0].contains("event 3 reserved"));
    assert_eq!(same, end);
    let mut missing = sample();
    missing["events"][2]["event"]["id"] = Value::Null;
    assert!(
        replay(missing, expected.clone())
            .unwrap_err()
            .contains("event 3")
    );
    let mut unknown = sample();
    unknown["initial"]["rules"] = json!(2);
    assert!(replay(unknown, expected).is_err());
}
#[test]
fn cancelled_join_and_late_results() {
    let mut s = State::new(initial()).unwrap();
    for e in &sample()["events"].as_array().unwrap()[..3] {
        s = step(&s, from_value(e.clone()).unwrap()).next_state
    }
    assert_eq!(
        send(&s, Event::ReadResult { id: 1, value: None }).next_state,
        s
    );
    let c = send(&s, Event::Cancel);
    assert_eq!(c.effects, [Effect::Cleanup]);
    assert_eq!(c.next_state.phase(), &Phase::Cleaning);
    let late = send(
        &c.next_state,
        Event::ReadResult {
            id: 0,
            value: Some("A".into()),
        },
    );
    assert_eq!(c.next_state, late.next_state);
    assert!(late.effects.is_empty());
    let end = send(&late.next_state, Event::Cleaned);
    assert_eq!(
        end.effects,
        [Effect::Complete {
            outcome: Outcome::Cancelled
        }]
    );
    assert_eq!(
        send(&end.next_state, Event::Start).next_state,
        end.next_state
    );
}
#[test]
fn review_refusal_limit_and_feedback() {
    let s = send(&State::new(initial()).unwrap(), Event::Start).next_state;
    let s = send(
        &s,
        Event::Judgment {
            report: "v".into(),
            allow: true,
        },
    )
    .next_state;
    let s = send(
        &s,
        Event::Tools {
            superseded: false,
            calls: vec![Call {
                id: "1".into(),
                name: "type".into(),
                arguments: json!({"text":"a"}),
            }],
        },
    )
    .next_state;
    let wait = send(&s, Event::Reviewed { required: true });
    assert_eq!(wait.effects, [Effect::Confirm { index: 0 }]);
    let denied = send(&wait.next_state, Event::Decision { approved: false });
    assert_eq!(denied.effects, [Effect::Cleanup]);
    let yes = send(&wait.next_state, Event::Decision { approved: true });
    assert_eq!(
        yes.next_state.remaining_ms(),
        wait.next_state.remaining_ms()
    );
    assert!(matches!(
        yes.effects[..],
        [Effect::Execute { reviewed: true, .. }]
    ));
    let mut init = initial();
    init.steps = 1;
    let model = send(&State::new(init).unwrap(), Event::Start).next_state;
    assert_eq!(
        send(
            &model,
            Event::Reads {
                queries: vec!["a".into(), "b".into()]
            }
        )
        .effects,
        [Effect::Cleanup]
    );
    assert_eq!(
        send(
            &model,
            Event::Judgment {
                report: "withdrawn".into(),
                allow: false
            }
        )
        .effects,
        [Effect::Cleanup]
    );
}

#[test]
fn duplicate_failure_and_stale_receipts_do_not_reopen_a_join() {
    for fail_b in [false, true] {
        let mut init = initial();
        init.steps = 10;
        let mut s = State::new(init).unwrap();
        for e in &sample()["events"].as_array().unwrap()[..2] {
            s = step(&s, from_value(e.clone()).unwrap()).next_state;
        }
        let expected = [
            Some("A".to_string()),
            (!fail_b).then(|| "B".to_string()),
            Some("C".to_string()),
        ];
        let mut joins = 0;
        let mut turns = 0;
        for (i, id) in [1, 1, 2, 0, 0].into_iter().enumerate() {
            let t = send(
                &s,
                Event::ReadResult {
                    id,
                    value: expected[id as usize].clone(),
                },
            );
            if [1, 4].contains(&i) {
                assert_eq!(s, t.next_state);
                assert!(t.effects.is_empty());
            }
            for effect in t.effects {
                match effect {
                    Effect::Joined { results } => {
                        assert_eq!(results, expected);
                        joins += 1;
                    }
                    Effect::Model { .. } => turns += 1,
                    _ => panic!("unexpected join effect"),
                }
            }
            s = t.next_state;
        }
        assert_eq!((s.steps(), joins, turns), (3, 1, 1));
        let t = send(
            &s,
            Event::Reads {
                queries: vec!["new".into()],
            },
        );
        assert!(matches!(t.effects.as_slice(), [Effect::Read { id: 3, .. }]));
        let next = t.next_state;
        let stale = send(
            &next,
            Event::ReadResult {
                id: 0,
                value: Some("old".into()),
            },
        );
        assert_eq!(next, stale.next_state);
        assert!(stale.effects.is_empty());
        assert_eq!(
            send(
                &next,
                Event::ReadResult {
                    id: 3,
                    value: Some("new".into())
                }
            )
            .next_state
            .steps(),
            4
        );
    }
}
