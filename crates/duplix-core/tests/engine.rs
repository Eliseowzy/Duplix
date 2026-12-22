use duplix_core::{
    action::{Action, Combo, tools},
    agent::{Assessment, Batch, Budget, Limits, Narration, Next, Observation, Receipt, StallGuard},
    input::{Conflict, Voice, conflict},
    review,
    wire::{Event, Profile, Reply, Service},
};
use serde_json::{Value, json};
use std::collections::HashSet;

#[test]
fn all_tool_shapes_round_trip() {
    let samples = json!({
        "click":{"coordinate":[0,1000]},"click_element":{"id":1000},
        "move":{"coordinate":"[500, 500]"},"drag":{"from":[0,0],"to":[1000,1000]},
        "type":{"text":"中\u{0}文"},"type_element":{"id":1,"text":"你好","press_enter":true},
        "inspect_ui":{},"press_key":{"key":"⌘++"},"hotkey":{"keys":["cmd","l"]},
        "scroll":{"direction":"down"},"open_app":{"name":"browser"},"wait":{},
        "ask_user":{"question":"继续？"},"finish_task":{"message":"完成"}
    });
    let mut names = HashSet::new();
    for tool in tools().unwrap() {
        let name = tool["name"].as_str().unwrap();
        assert!(names.insert(name.to_owned()));
        let action = Action::parse(name, &samples[name]).unwrap();
        let encoded = serde_json::to_vec(&action).unwrap();
        assert_eq!(action, serde_json::from_slice(&encoded).unwrap());
    }
    assert_eq!(names.len(), samples.as_object().unwrap().len());
}

#[test]
fn malformed_numbers_and_shapes_never_become_input() {
    for n in [
        json!(false),
        json!("1"),
        json!(null),
        json!(-1),
        json!(0.01),
        json!(1001),
        json!(1e42),
    ] {
        assert!(Action::parse("move", &json!({"coordinate":[n,0]})).is_err());
        assert!(Action::parse("click_element", &json!({"id":n})).is_err());
    }
    for args in [
        json!({"seconds":null}),
        json!({"seconds":0}),
        json!({"seconds":11}),
    ] {
        assert!(Action::parse("wait", &args).is_err())
    }
    assert!(Action::parse("type", &json!({"text":"x","press_enter":1})).is_err());
    assert!(Action::parse("unknown", &json!({})).is_err());
}

#[test]
fn text_limits_count_grapheme_clusters() {
    let input = "👨‍👨‍👦".repeat(120);
    assert!(Action::parse("inspect_ui", &json!({"query":input})).is_ok());
    assert!(Action::parse("inspect_ui", &json!({"query":input+"a"})).is_err());
    let action = Action::parse(
        "finish_task",
        &json!({"message":"ok","items":vec!["é".repeat(400);20]}),
    )
    .unwrap();
    let Action::Finish { items, .. } = action else {
        panic!()
    };
    assert_eq!(items, vec!["é".repeat(300); 12])
}

#[test]
fn protected_shortcuts_and_confirmation_are_separate() {
    for key in ["cmd+q", "cmd+shift+q", "⌘+⌥+esc"] {
        assert!(Combo::parse(&[key]).unwrap().forbidden())
    }
    assert!(Combo::parse(&["cmd", "x", "q"]).is_err());
    assert_eq!(Combo::parse(&["cmd++"]).unwrap().key, "=");
    let click = Action::ClickElement { id: 1 };
    for label in [
        "s\u{200b}end",
        "确认付款",
        "delete",
        "share",
        "sign in",
        "发送",
    ] {
        let target = review::Target {
            label: Some(label.into()),
            role: "button".into(),
            ..Default::default()
        };
        assert!(review::reason(&click, &target).is_some(), "{label}")
    }
    for label in [
        None,
        Some("display"),
        Some("continue reading"),
        Some("shared folders"),
        Some("搜索"),
        Some("!"),
    ] {
        let target = review::Target {
            label: label.map(str::to_owned),
            ..Default::default()
        };
        assert_eq!(review::reason(&click, &target), None);
    }
    let chat = review::Target {
        app: review::Application::Chat,
        role: "textarea".into(),
        ..Default::default()
    };
    for sep in ["\r", "\n", "\u{85}", "\u{2028}", "\u{2029}"] {
        let action = Action::Type {
            text: sep.into(),
            enter: false,
        };
        assert!(review::reason(&action, &chat).is_some());
        assert!(review::reason(&action, &review::Target::default()).is_none());
    }
}

#[test]
fn everyday_shortcuts_ignore_page_titles_but_activation_checks_live_controls() {
    use review::{Application, Target};
    let key = |k| Action::Key {
        combo: Combo::parse(&[k]).unwrap(),
    };
    let chrome = Target {
        app: Application::Browser,
        role: "webarea".into(),
        label: Some("新闻发布与支付".into()),
        ..Default::default()
    };
    for k in [
        "cmd+t",
        "cmd+shift+t",
        "cmd+l",
        "cmd+f",
        "cmd+tab",
        "cmd+1",
        "cmd+[",
        "cmd+]",
        "cmd+w",
        "cmd+r",
        "space",
        "cmd+shift+d",
    ] {
        assert_eq!(review::reason(&key(k), &chrome), None, "{k}");
    }
    let button = Target {
        role: "button".into(),
        label: Some("确认支付".into()),
        ..Default::default()
    };
    for k in ["space", "return", "cmd+return", "ctrl+return"] {
        assert!(review::reason(&key(k), &button).is_some())
    }
    assert!(review::reason(&key("cmd+t"), &button).is_none());
    let mail = Target {
        app: Application::Mail,
        ..Default::default()
    };
    assert!(review::reason(&key("cmd+shift+d"), &mail).is_some());
    let field = Target {
        role: "input".into(),
        ..Default::default()
    };
    let files = Target {
        app: Application::Files,
        role: "row".into(),
        ..Default::default()
    };
    for k in ["delete", "forwarddelete", "cmd+delete"] {
        assert!(review::reason(&key(k), &field).is_none());
        assert!(review::reason(&key(k), &files).is_some());
    }
}

#[test]
fn typing_a_draft_is_distinct_from_sending_it() {
    use review::{Application, Target};
    let chat = Target {
        app: Application::Chat,
        role: "input".into(),
        label: Some("发送消息".into()),
        ..Default::default()
    };
    let search = Target {
        app: Application::Chat,
        role: "search".into(),
        label: Some("搜索消息".into()),
        ..Default::default()
    };
    let draft = Action::TypeElement {
        id: 1,
        text: "hello".into(),
        enter: false,
    };
    let send = Action::TypeElement {
        id: 1,
        text: "hello".into(),
        enter: true,
    };
    assert_eq!(review::reason(&draft, &chat), None);
    assert!(review::reason(&send, &chat).is_some());
    assert_eq!(review::reason(&send, &search), None);
    let dialog = Target {
        default_button: Some("move to trash".into()),
        ..Default::default()
    };
    assert!(review::reason(&send, &dialog).is_some());
}

#[test]
fn bounded_steps_and_deferrals() {
    let mut b = Budget::default();
    for _ in 0..20 {
        assert!(b.charge(true, false))
    }
    assert!(!b.charge(true, false));
    assert_eq!(b.steps, 0);
    assert!(b.charge(false, true));
    assert!(!b.charge(true, false));
    assert!(b.charge(false, false));
    assert!(b.charge(true, false));
    for _ in 2..100 {
        assert!(b.charge(false, false))
    }
    assert!(!b.charge(false, false));
}

#[test]
fn batch_stops_at_confirmation_and_preserves_inspection_handles() {
    let inspect = Action::InspectUi { query: None };
    let mut b = Batch::default();
    b.record(Some(&inspect), Receipt::Performed);
    assert!(b.inspection_only && !b.settle);
    b.record(Some(&Action::ClickElement { id: 1 }), Receipt::Reviewed);
    assert!(b.skip.is_some() && b.settle && !b.inspection_only);
    b.record(None, Receipt::Deferred);
    assert!(!b.deferred);
    for status in [Receipt::InvalidQuestion, Receipt::Deferred] {
        let mut b = Batch::default();
        b.record(None, status);
        assert!(b.skip.is_some());
    }
}

#[test]
fn empty_turns_and_speech() {
    let mut n = Narration::default();
    for _ in 0..2 {
        assert_eq!(n.end(String::new(), false, 1), Next::Nudge)
    }
    assert_eq!(n.end(String::new(), false, 1), Next::Stop);
    assert_eq!(n.end("update".into(), true, 1), Next::Continue);
    assert_eq!(
        n.end(String::new(), false, 1),
        Next::Answer("update".into())
    );
}

#[test]
fn repeat_detector_groups_similar_clicks_and_resets_on_question() {
    let mut guard = StallGuard::default();
    let before = Observation {
        fingerprint: vec![55; 1440],
        ui: Some("state".into()),
    };
    let after = Observation {
        fingerprint: vec![100; 1440],
        ui: None,
    };
    let mut record = |actions| guard.record(actions, &before, &after, &Limits::default());
    let click = |x| Action::parse("click", &json!({"coordinate":[x,11]})).unwrap();
    assert_eq!(record(vec![click(1), click(10)]), Assessment::Ok);
    assert!(matches!(record(vec![click(11)]), Assessment::Warn(_)));
    assert!(matches!(record(vec![click(19)]), Assessment::Stop(_)));
    assert_eq!(
        record(vec![Action::Ask {
            question: "?".into()
        }]),
        Assessment::Ok
    );
    assert_eq!(record(vec![click(1)]), Assessment::Ok);
}

#[test]
fn microphone_and_pointer_boundaries() {
    let mut v = Voice::default();
    v.feed(0.02, 0.1);
    v.feed(0., 0.09);
    v.feed(0.02, 0.1);
    assert_eq!(v.state, 0);
    v.feed(0.02, 0.05);
    assert_eq!(v.state, 1);
    v.feed(0., 0.85);
    v.feed(1., 1.);
    assert_eq!(v.state, 2);
    assert_eq!(conflict(0, 1), Conflict::Defer);
    for s in 0..5 {
        assert_ne!(conflict(0, s), Conflict::Interrupt)
    }
    assert_eq!(conflict(1, 2), Conflict::Interrupt);
    assert_eq!(conflict(2, 4), Conflict::Interrupt);
}

#[test]
fn credentials_can_only_target_allowed_hosts() {
    let mut p = Profile {
        service: Service::Qwen,
        workspace: "ws1".into(),
        region: "cn-beijing".into(),
        effort: "low".into(),
        compatible_effort: None,
        model: "ok".into(),
    };
    assert!(p.endpoint().is_some());
    for bad in ["x.y", "/evil", "x\n", "a@b", "-test", "界"] {
        p.workspace = bad.into();
        assert!(p.endpoint().is_none())
    }
    p.workspace.clear();
    for bad in ["x&x=1", "m\n", "", "a#fragment", "a b"] {
        p.model = bad.into();
        assert!(p.endpoint().is_none())
    }
}

fn completion(output: Vec<Value>) -> Value {
    json!({"type":"response.done","response":{"status":"completed","output":output}})
}

#[test]
fn reject_malformed_batches_atomically() {
    let valid = json!({"type":"function_call","call_id":"1","name":"wait","arguments":"{}"});
    let service = Service::OpenAi;
    for bad in [
        valid.clone(),
        json!({"type":"function_call","call_id":"2","name":"wait","arguments":"[]"}),
        json!({"type":"function_call","call_id":"3","name":"wait","arguments":" ".repeat(32768)}),
    ] {
        assert!(matches!(
            service
                .decode(&completion(vec![valid.clone(), bad]))
                .as_slice(),
            [Event::Failed { .. }]
        ))
    }
    let many = (0..9)
        .map(|i| {
            let mut call = valid.clone();
            call["call_id"] = json!(i.to_string());
            call
        })
        .collect();
    assert!(matches!(
        service.decode(&completion(many)).as_slice(),
        [Event::Failed { .. }]
    ));
}

#[test]
fn gemini_omits_thoughts_and_preserves_transcript_order() {
    let events=Service::Gemini.decode(&json!({"serverContent":{"turnComplete":true,"outputTranscription":{"text":"hi"},
        "modelTurn":{"parts":[{"thought":true,"text":"omit"},{"text":"hello"},{"inlineData":{"data":"YQ=="}}]}}}));
    assert!(
        matches!(events.as_slice(),[Event::Transcript{..},Event::Text{text},Event::Audio{..},Event::End] if text=="hello")
    )
}

#[test]
fn compatible_chat_rejects_unfinished_or_duplicate_calls() {
    let service = Service::OpenAiCompatible;
    let call = json!({"id":"one","type":"function","function":{"name":"wait","arguments":"{}"}});
    let decode = |reason: &str, calls: Vec<Value>| {
        service.decode(&json!({"choices":[
        {"finish_reason":reason,"message":{"role":"assistant","content":null,"tool_calls":calls}}
    ]}))
    };
    assert!(
        matches!(decode("tool_calls", vec![call.clone()]).as_slice(),
        [Event::Tools{calls}] if calls[0].name == "wait" && calls[0].id == "one")
    );
    for events in [
        decode("length", vec![call.clone()]),
        decode("content_filter", vec![call.clone()]),
        decode("tool_calls", vec![]),
        decode("tool_calls", vec![call.clone(), call]),
        decode(
            "tool_calls",
            vec![json!({"id":"bad","type":"function","function":{"name":"wait","arguments":"{"}})],
        ),
    ] {
        assert!(matches!(events.as_slice(), [Event::Failed { .. }]));
    }
}

#[test]
fn openai_responses_uses_stateless_http_and_stops_on_refusal() {
    let profile = Profile {
        service: Service::OpenAiResponses,
        model: "custom-model".into(),
        effort: "max".into(), // Previously selected for DeepSeek.
        compatible_effort: None,
        workspace: String::new(),
        region: String::new(),
    };
    let body = profile.setup("operate", tools().unwrap());
    assert_eq!(body["model"], "custom-model");
    assert_eq!(body["store"], false);
    assert!(body.get("reasoning").is_none());
    assert!(body["tools"].as_array().unwrap().iter().all(|t| {
        t["type"] == "function" && t["strict"] == false && t.get("behavior").is_none()
    }));
    let events = profile
        .service
        .decode(&json!({"status":"completed","output":[
            {"type":"message","content":[{"type":"refusal","refusal":"declined"}]},
            {"type":"function_call","call_id":"call_1","name":"wait","arguments":"{}"}
        ]}));
    assert!(
        matches!(events.as_slice(), [Event::Failed {code: Some(code), ..}] if code == "content_filter")
    );
}

#[test]
fn output_order_and_last_image_only() {
    let replies: Vec<_> = ["1", "2"]
        .map(|id| Reply {
            id: id.into(),
            name: "wait".into(),
            result: "ok".into(),
        })
        .into();
    for service in [Service::DeepSeek, Service::OpenAiResponses] {
        let out = service.turn(None, None, Some("AA=="), Some(&replies));
        assert_eq!(out.len(), 2);
        assert_eq!(out[0]["output"], "ok");
        assert_eq!(out[1]["call_id"], "2");
        assert_eq!(out[1]["output"][1]["detail"], "high");
    }
    let out = Service::Qwen.turn(None, Some(&[0; 3201]), Some("AA=="), Some(&replies));
    let kinds: Vec<_> = out.iter().map(|v| v["type"].as_str().unwrap()).collect();
    assert_eq!(
        kinds,
        [
            "input_audio_buffer.append",
            "input_audio_buffer.append",
            "input_image_buffer.append",
            "input_audio_buffer.commit",
            "conversation.item.create",
            "conversation.item.create",
            "response.create"
        ]
    );
}
