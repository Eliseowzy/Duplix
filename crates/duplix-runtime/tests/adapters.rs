use duplix_runtime::action::tools;
use duplix_runtime::{
    input::{Conflict, Voice, conflict},
    wire::{Event, Profile, Reply, Service},
};
use serde_json::{Value, json};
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
