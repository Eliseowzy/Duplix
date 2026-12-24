//! Provider protocols. Neither API keys nor network handles cross this boundary.
use base64::{Engine, engine::general_purpose::STANDARD as B64};
use duplix_types::prefix;
use serde::{Deserialize, Serialize};
use serde_json::{Value as V, json};
use std::collections::HashSet;

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
pub enum Service {
    #[serde(rename = "Gemini Live")]
    Gemini,
    #[serde(rename = "Qwen Omni Realtime")]
    Qwen,
    #[serde(rename = "OpenAI Realtime")]
    OpenAi,
    #[serde(rename = "OpenAI Responses")]
    OpenAiResponses,
    #[serde(rename = "OpenAI 兼容")]
    OpenAiCompatible,
    #[serde(rename = "DeepSeek")]
    DeepSeek,
}

#[derive(Deserialize)]
pub struct Profile {
    pub service: Service,
    pub model: String,
    pub effort: String,
    pub compatible_effort: Option<String>,
    pub workspace: String,
    pub region: String,
}

impl Profile {
    pub fn valid_model(&self) -> bool {
        let m = self.model.as_bytes();
        let allowed = if self.service == Service::OpenAiCompatible {
            "_.-/:"
        } else {
            "_.-"
        };
        m.len() <= 120
            && m.first().is_some_and(u8::is_ascii_alphanumeric)
            && m.iter()
                .all(|b| b.is_ascii_alphanumeric() || allowed.as_bytes().contains(b))
    }
    pub fn endpoint(&self) -> Option<String> {
        if !self.valid_model() {
            return None;
        }
        let model = &self.model;
        Some(match self.service {
            Service::Qwen=>{
                let shared=match self.region.as_str(){
                    "cn-beijing"=>"dashscope.aliyuncs.com",
                    "ap-southeast-1"=>"dashscope-intl.aliyuncs.com",
                    _=>return None,
                };
                let ws=&self.workspace;
                let host=if ws.is_empty(){shared.to_owned()}
                else if ws.len()<=63 && !ws.starts_with('-') && ws.bytes().all(|b| b.is_ascii_lowercase()||b.is_ascii_digit()||b==b'-'){
                    format!("{ws}.{}.maas.aliyuncs.com",self.region)
                }else{return None};
                format!("wss://{host}/api-ws/v1/realtime?model={model}")
            }
            Service::OpenAi=>format!("wss://api.openai.com/v1/realtime?model={model}"),
            Service::OpenAiResponses=>"https://api.openai.com/v1/responses".into(),
            Service::Gemini=>"wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent".into(),
            Service::DeepSeek if matches!(self.effort.as_str(),"low"|"high"|"max")=>"https://api.deepseek.com/responses".into(),
            _=>return None,
        })
    }

    pub fn setup(&self, instructions: &str, mut functions: Vec<V>) -> V {
        if self.service == Service::OpenAiCompatible {
            let mut body = json!({"model":self.model, "stream":false,
                "messages":[{"role":"system","content":instructions}]});
            if let Some(effort) = &self.compatible_effort {
                body["reasoning_effort"] = json!(effort);
            }
            if !functions.is_empty() {
                body["tools"] = V::Array(
                    functions
                        .into_iter()
                        .map(|f| json!({"type":"function","function":f}))
                        .collect(),
                );
            }
            return body;
        }
        for f in &mut functions {
            if let Some(obj) = f.as_object_mut() {
                if self.service == Service::Gemini {
                    obj.entry("behavior").or_insert(json!("BLOCKING"));
                } else {
                    obj.entry("type").or_insert(json!("function"));
                    if self.service == Service::OpenAiResponses {
                        // Keep optional arguments such as press_enter optional.
                        obj.entry("strict").or_insert(json!(false));
                    }
                }
            }
        }
        match self.service {
            Service::Gemini => {
                let mut body = json!({"model":format!("models/{}",self.model),
                    "generationConfig":{"responseModalities":["AUDIO"],"mediaResolution":"MEDIA_RESOLUTION_HIGH"},
                    "systemInstruction":{"parts":[{"text":instructions}]},
                    "inputAudioTranscription":{},"outputAudioTranscription":{},
                    "realtimeInputConfig":{"automaticActivityDetection":{"disabled":true}}});
                if !functions.is_empty() {
                    body["tools"] = json!([{"functionDeclarations":functions}]);
                }
                json!({"setup":body})
            }
            Service::OpenAiResponses | Service::DeepSeek => {
                let mut body = json!({"model":self.model,"instructions":instructions});
                if self.service == Service::OpenAiResponses {
                    // The client replays the complete output locally.
                    body["store"] = json!(false);
                    body["include"] = json!(["reasoning.encrypted_content"]);
                    if let Some(effort) = &self.compatible_effort {
                        body["reasoning"] = json!({"effort":effort});
                    }
                } else {
                    body["reasoning"] = json!({"effort":self.effort});
                }
                if !functions.is_empty() {
                    body["tools"] = V::Array(functions)
                }
                body
            }
            _ => {
                let mut session = if self.service == Service::Qwen {
                    json!({"modalities":["text"],"turn_detection":null,"input_audio_format":"pcm"})
                } else {
                    json!({"type":"realtime","output_modalities":["text"],"audio":{"input":{"turn_detection":null}}})
                };
                session["instructions"] = json!(instructions);
                session["tools"] = V::Array(functions);
                json!({"type":"session.update","session":session})
            }
        }
    }
}

#[derive(Deserialize)]
pub struct Reply {
    pub id: String,
    pub name: String,
    pub result: String,
}

fn image(data: &str, detail: bool) -> V {
    let mut part =
        json!({"type":"input_image","image_url":format!("data:image/jpeg;base64,{data}")});
    if detail {
        part["detail"] = json!("high")
    }
    part
}

fn message(parts: Vec<V>, http: bool) -> V {
    let item = json!({"type":"message","role":"user","content":parts});
    if http {
        item
    } else {
        json!({"type":"conversation.item.create","item":item})
    }
}

fn gemini_context(text: Option<&str>, frame: Option<&str>, complete: bool) -> Option<V> {
    let mut parts = Vec::new();
    if let Some(data) = frame {
        parts.push(json!({"inlineData":{"mimeType":"image/jpeg","data":data}}))
    }
    if let Some(s) = text {
        parts.push(json!({"text":s}))
    }
    (!parts.is_empty()).then(||json!({"clientContent":{"turns":[{"role":"user","parts":parts}],"turnComplete":complete}}))
}

fn audio_chunks(events: &mut Vec<V>, audio: &[u8], gemini: bool) {
    for chunk in audio.chunks(3200) {
        let data = B64.encode(chunk);
        events.push(if gemini {
            json!({"realtimeInput":{"audio":{"mimeType":"audio/pcm;rate=16000","data":data}}})
        } else {
            json!({"type":"input_audio_buffer.append","audio":data})
        });
    }
}

// Qwen binds images to the audio buffer. After each commit it needs fresh audio first.
fn qwen_media(out: &mut Vec<V>, audio: Option<&[u8]>, frame: Option<&str>) {
    if let Some(bytes) = audio {
        audio_chunks(out, bytes, false)
    } else if frame.is_some() {
        audio_chunks(out, &[0; 3200], false)
    }
    if let Some(data) = frame {
        out.push(json!({"type":"input_image_buffer.append","image":data}))
    }
}

impl Service {
    fn uses_responses(self) -> bool {
        matches!(self, Self::OpenAiResponses | Self::DeepSeek)
    }

    /// A supplemental frame must never start another model response.
    pub fn frame(self, data: &str) -> Vec<V> {
        match self {
            Self::Gemini => {
                vec![json!({"realtimeInput":{"video":{"mimeType":"image/jpeg","data":data}}})]
            }
            Self::Qwen => {
                let mut out = vec![];
                qwen_media(&mut out, None, Some(data));
                out
            }
            Self::OpenAi => vec![message(vec![image(data, false)], false)],
            Self::OpenAiResponses | Self::OpenAiCompatible | Self::DeepSeek => vec![],
        }
    }

    /// A user turn or (when replies are supplied) a completed tool batch.
    pub fn turn(
        self,
        text: Option<&str>,
        audio: Option<&[u8]>,
        frame: Option<&str>,
        replies: Option<&[Reply]>,
    ) -> Vec<V> {
        let mut out = vec![];
        let calls = replies.unwrap_or_default();
        if self == Self::OpenAiCompatible {
            // Chat tool messages are text-only. Send one fresh image after all results.
            for reply in calls {
                out.push(json!({"role":"tool","tool_call_id":reply.id,"content":reply.result}));
            }
            if let Some(data) = frame {
                let mut content = vec![];
                if let Some(s) = text {
                    content.push(json!({"type":"text","text":s}));
                }
                content.push(json!({"type":"image_url",
                    "image_url":{"url":format!("data:image/jpeg;base64,{data}")}}));
                out.push(json!({"role":"user","content":content}));
            } else if let Some(s) = text {
                out.push(json!({"role":"user","content":s}));
            }
            return out;
        }
        if self == Self::Gemini {
            out.extend(gemini_context(
                text,
                frame,
                audio.is_none() && replies.is_none(),
            ));
            if replies.is_some() {
                let responses: Vec<_> = calls
                    .iter()
                    .map(|r| json!({"id":r.id,"name":r.name,"response":{"result":r.result}}))
                    .collect();
                out.push(json!({"toolResponse":{"functionResponses":responses}}));
            }
            if let Some(bytes) = audio {
                out.push(json!({"realtimeInput":{"activityStart":{}}}));
                audio_chunks(&mut out, bytes, true);
                out.push(json!({"realtimeInput":{"activityEnd":{}}}));
            }
            return out;
        }
        let http = self.uses_responses();
        let commit = json!({"type":"input_audio_buffer.commit"});
        let qwen_commit = self == Self::Qwen && (audio.is_some() || frame.is_some());
        if self == Self::Qwen {
            qwen_media(&mut out, audio, frame);
            // Commit before outputs to avoid overflowing the pending input queue.
            if qwen_commit && replies.is_some() {
                out.push(commit.clone())
            }
        }
        for (i, r) in calls.iter().enumerate() {
            let mut item = json!({"type":"function_call_output","call_id":r.id,"output":r.result});
            if http {
                if let Some(data) = frame.filter(|_| i + 1 == calls.len()) {
                    item["output"] =
                        json!([{"type":"input_text","text":r.result},image(data,true)]);
                }
                out.push(item)
            } else {
                out.push(json!({"type":"conversation.item.create","item":item}))
            }
        }
        if http && !calls.is_empty() {
            // Keep steering in the user's role, separate from untrusted tool output.
            if let Some(s) = text {
                out.push(message(vec![json!({"type":"input_text","text":s})], true));
            }
            return out;
        }
        if self == Self::OpenAi
            && let Some(bytes) = audio
        {
            audio_chunks(&mut out, bytes, false);
            out.push(commit.clone());
        }
        let mut parts = vec![];
        if let Some(s) = text {
            parts.push(json!({"type":"input_text","text":s}))
        }
        if let Some(data) = frame.filter(|_| self != Self::Qwen) {
            parts.push(image(data, http))
        }
        if !parts.is_empty() {
            out.push(message(parts, http))
        }
        if qwen_commit && replies.is_none() {
            out.push(commit)
        }
        if !http {
            out.push(json!({"type":"response.create"}))
        }
        out
    }
}

#[derive(Debug, Serialize)]
pub struct Call {
    pub id: String,
    pub name: String,
    pub arguments: V,
}

#[derive(Debug, Serialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum Event {
    Ready,
    End,
    Interrupted,
    Failed {
        code: Option<String>,
        message: Option<String>,
    },
    Text {
        text: String,
    },
    Transcript {
        text: String,
    },
    Audio {
        data: String,
    },
    Tools {
        calls: Vec<Call>,
    },
}

fn objects(v: &V) -> Option<&Vec<V>> {
    v.as_array().filter(|a| a.iter().all(V::is_object))
}

fn tools(items: Vec<&V>, service: Service) -> Option<Event> {
    if !(1..=8).contains(&items.len()) {
        return None;
    }
    let mut ids = HashSet::new();
    let mut calls = vec![];
    for item in items {
        let id = item[if matches!(service, Service::Gemini | Service::OpenAiCompatible) {
            "id"
        } else {
            "call_id"
        }]
        .as_str()?;
        if id.is_empty() || id.len() > 256 || !ids.insert(id) {
            return None;
        }
        let item = if service == Service::OpenAiCompatible {
            if item["type"] != "function" {
                return None;
            }
            &item["function"]
        } else {
            item
        };
        let name = item["name"].as_str()?;
        let args: V = if service == Service::Gemini {
            item["args"].clone()
        } else {
            let json = item["arguments"].as_str()?;
            if json.len() >= 32768 {
                return None;
            }
            serde_json::from_str(json).ok()?
        };
        if !args.is_object() {
            return None;
        }
        calls.push(Call {
            id: id.into(),
            name: name.into(),
            arguments: args,
        });
    }
    Some(Event::Tools { calls })
}

fn chat_events(packet: &V) -> Option<Vec<Event>> {
    let choice = objects(&packet["choices"])?.first()?;
    let msg = &choice["message"];
    if msg["role"] != "assistant" {
        return None;
    }
    if !msg["refusal"].is_null() || choice["finish_reason"] == "content_filter" {
        return Some(vec![Event::Failed {
            code: Some("content_filter".into()),
            message: None,
        }]);
    }
    let mut out = vec![];
    if let Some(text) = msg["content"].as_str().filter(|s| !s.trim().is_empty()) {
        out.push(Event::Text { text: text.into() });
    }
    let calls = if msg["tool_calls"].is_null() {
        &[][..]
    } else {
        objects(&msg["tool_calls"])?.as_slice()
    };
    match choice["finish_reason"].as_str()? {
        "tool_calls" | "stop" if !calls.is_empty() => {
            out.push(tools(calls.iter().collect(), Service::OpenAiCompatible)?);
        }
        "stop" if !out.is_empty() => out.push(Event::End),
        "length" => {
            return Some(vec![Event::Failed {
                code: Some("incomplete".into()),
                message: None,
            }]);
        }
        _ => return None,
    }
    Some(out)
}

impl Service {
    pub fn decode(self, p: &V) -> Vec<Event> {
        self.events(p).unwrap_or_else(|| {
            vec![Event::Failed {
                code: None,
                message: None,
            }]
        })
    }

    fn events(self, p: &V) -> Option<Vec<Event>> {
        let err = &p["error"];
        if !err.is_null() || p["type"] == "error" {
            return Some(vec![Event::Failed {
                code: err["code"]
                    .as_str()
                    .or_else(|| err["type"].as_str())
                    .map(str::to_owned),
                message: err["message"].as_str().map(|s| prefix(s, 300)),
            }]);
        }
        let mut out = vec![];
        if self == Self::OpenAiCompatible {
            return chat_events(p);
        }
        if self == Self::Gemini {
            if p.get("setupComplete").is_some() {
                return Some(vec![Event::Ready]);
            }
            if p.get("goAway").is_some() || p.get("toolCallCancellation").is_some() {
                return Some(vec![Event::Interrupted]);
            }
            if let Some(tool) = p.get("toolCall") {
                return Some(vec![tools(
                    objects(&tool["functionCalls"])?.iter().collect(),
                    self,
                )?]);
            }
            let body = &p["serverContent"];
            if body["interrupted"] == true {
                return Some(vec![Event::Interrupted]);
            }
            if let Some(s) = body["outputTranscription"]["text"].as_str() {
                out.push(Event::Transcript { text: s.into() })
            }
            for part in objects(&body["modelTurn"]["parts"]).into_iter().flatten() {
                if part["thought"] == true {
                    continue;
                }
                if let Some(s) = part["text"].as_str() {
                    out.push(Event::Text { text: s.into() })
                }
                if let Some(s) = part["inlineData"]["data"].as_str() {
                    out.push(Event::Audio { data: s.into() })
                }
            }
            if body["turnComplete"] == true {
                out.push(Event::End)
            }
        } else if self.uses_responses() {
            let status = p["status"].as_str()?;
            if status != "completed" {
                return Some(vec![Event::Failed {
                    code: Some(status.into()),
                    message: Some(
                        p["incomplete_details"]["reason"]
                            .as_str()
                            .map(str::to_owned)
                            .unwrap_or_else(|| format!("响应未完成（{status}）")),
                    ),
                }]);
            }
            let mut calls = vec![];
            for item in objects(&p["output"])? {
                match item["type"].as_str() {
                    Some("message") => {
                        for part in objects(&item["content"]).into_iter().flatten() {
                            if part["type"] == "refusal" {
                                return Some(vec![Event::Failed {
                                    code: Some("content_filter".into()),
                                    message: None,
                                }]);
                            }
                            if matches!(part["type"].as_str(), Some("text" | "output_text"))
                                && let Some(s) = part["text"].as_str().filter(|s| !s.is_empty())
                            {
                                out.push(Event::Text { text: s.into() })
                            }
                        }
                    }
                    Some("function_call") => calls.push(item),
                    _ => {}
                }
            }
            out.push(if calls.is_empty() {
                Event::End
            } else {
                tools(calls, self)?
            })
        } else {
            match p["type"].as_str() {
                Some("session.updated") => out.push(Event::Ready),
                Some("response.text.delta" | "response.output_text.delta") => {
                    out.push(Event::Text {
                        text: p["delta"].as_str()?.into(),
                    })
                }
                Some("response.done") => {
                    let r = &p["response"];
                    if r["status"] != "completed" {
                        return None;
                    }
                    let calls: Vec<_> = objects(&r["output"])?
                        .iter()
                        .filter(|v| v["type"] == "function_call")
                        .collect();
                    out.push(if calls.is_empty() {
                        Event::End
                    } else {
                        tools(calls, self)?
                    })
                }
                _ => {}
            }
        }
        Some(out)
    }
}
