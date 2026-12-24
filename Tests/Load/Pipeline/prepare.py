"""Add measurement points to an isolated Git export only. Refuse source drift."""
import sys
from pathlib import Path

tree = Path(sys.argv[1]).resolve()
assert not (tree / ".git").exists() and (tree.parent / "probe-tree").is_file()


def edit(file, old, new):
    path = tree / file
    source = path.read_text()
    if source.count(old) != 1:
        raise SystemExit(f"Missing or ambiguous measurement point {file}: {old}")
    path.write_text(source.replace(old, new))


legacy = not (tree / "crates/duplix-ffi").exists()
ffi = "crates/duplix-core/src/ffi.rs" if legacy else "crates/duplix-ffi/src/lib.rs"
models = "crates/duplix-core/src/wire.rs" if legacy else "crates/duplix-models/src/lib.rs"
# Compare buffers while both owners are live. Never export addresses.
edit(ffi, '''let bytes = audio.map(|s| STANDARD.decode(s)).transpose().ok()?;
            to_vec(&service.turn(''', '''let src = bytes.as_ptr_range();
            let media = frame.as_deref().unwrap();
            assert!(!src.contains(&media.as_ptr()));
            assert!(bytes.windows(media.len()).any(|w| w == media.as_bytes()));
            eprintln!("TRACE image copy rustParse");
            if let Some(sound) = &audio {
                assert!(!src.contains(&sound.as_ptr()));
                eprintln!("TRACE audio copy rustParse");
            }
            let bytes = audio.map(|s| STANDARD.decode(s)).transpose().ok()?;
            if bytes.is_some() { eprintln!("TRACE audio convert rustDecode"); }
            let events = service.turn(''')
edit(ffi, '''replies.as_deref(),
            ))''', '''replies.as_deref(),
            );
            let result = to_vec(&events);
            let json = result.as_ref().unwrap();
            assert!(json.windows(media.len()).any(|w| w == media.as_bytes()));
            eprintln!("TRACE image copy rustSerialize");
            if bytes.is_some() { eprintln!("TRACE audio copy rustSerialize"); }
            result''')
edit(ffi, '''let len = reply.len();
    Buffer {
        data: Box::into_raw(reply.into_boxed_slice()).cast(),''', '''let len = reply.len();
    let address = reply.as_ptr();
    let boxed = reply.into_boxed_slice();
    if len > 50_000 {
        assert_eq!(input.as_ptr(), bytes);
        let kind = if boxed.as_ptr() == address { "share" } else { "copy" };
        eprintln!("TRACE image {kind} rustBox");
        if input.windows(8).any(|s| s == br#""audio":"#) {
            eprintln!("TRACE audio {kind} rustBox");
        }
    }
    Buffer {
        data: Box::into_raw(boxed).cast(),''')
edit(models, '''events.push(if gemini {''', '''eprintln!("TRACE audio convertChunk audioBase64");
        events.push(if gemini {''')
edit(models, '''json!({"type":"input_audio_buffer.append","audio":data})
        });''', '''json!({"type":"input_audio_buffer.append","audio":data})
        });
        let event = events.last().unwrap();
        let value = if gemini { &event["realtimeInput"]["audio"]["data"] } else { &event["audio"] };
        let value = value.as_str().unwrap();
        assert_eq!(value, data);
        assert_ne!(value.as_ptr(), data.as_ptr());
        eprintln!("TRACE audio copyChunk audioEvent");''')
edit(models, '''out.push(json!({"type":"input_image_buffer.append","image":data}))''',
     '''out.push(json!({"type":"input_image_buffer.append","image":data}));
        let image = out.last().unwrap()["image"].as_str().unwrap();
        assert_eq!(image, data);
        assert_ne!(image.as_ptr(), data.as_ptr());
        eprintln!("TRACE image copy imageEvent");''')
# For image URLs, materializing the data URI, building the content element and
# serializing that element into the enclosing message are distinct operations.
edit(models, '''let mut part =
        json!({"type":"input_image","image_url":format!("data:image/jpeg;base64,{data}")});''',
     '''let uri = format!("data:image/jpeg;base64,{data}");
    let mut part = json!({"type":"input_image","image_url":uri});
    check_image(data, &uri, &part["image_url"]);''')
edit(models, '''content.push(json!({"type":"image_url",
                    "image_url":{"url":format!("data:image/jpeg;base64,{data}")}}));''',
     '''let uri = format!("data:image/jpeg;base64,{data}");
                content.push(json!({"type":"image_url","image_url":{"url":uri}}));
                check_image(data, &uri, &content.last().unwrap()["image_url"]["url"]);''')
edit(models, '''out.push(json!({"role":"user","content":content}));''',
     '''out.push(json!({"role":"user","content":content}));
                check_message(&content, &out.last().unwrap()["content"], "message");''')
edit(models, '''fn message(parts: Vec<V>, http: bool) -> V {''', '''
fn check_image(data: &str, uri: &str, field: &V) {
    let image = field.as_str().unwrap();
    assert!(uri.ends_with(data));
    assert_ne!(uri.as_ptr(), data.as_ptr());
    assert_eq!(image, uri);
    assert_ne!(image.as_ptr(), uri.as_ptr());
    eprintln!("TRACE image copy dataURI");
    eprintln!("TRACE image copy imageEvent");
}

fn check_message(parts: &[V], output: &V, stage: &str) {
    fn data(item: &V) -> Option<&str> {
        item["inlineData"]["data"].as_str().or_else(|| item["image_url"].as_str()).or_else(|| item["image_url"]["url"].as_str())
    }
    for (i, part) in parts.iter().enumerate() {
        if let Some(input) = data(part) {
            let out = data(&output[i]).unwrap();
            assert_eq!(input, out);
            assert_ne!(input.as_ptr(), out.as_ptr());
            eprintln!("TRACE image copy {stage}");
        }
    }
}

fn message(parts: Vec<V>, http: bool) -> V {''')
edit(models, '''let item = json!({"type":"message","role":"user","content":parts});''',
     '''let item = json!({"type":"message","role":"user","content":parts});
    check_message(&parts, &item["content"], "message");''')
edit(models, '''json!({"type":"conversation.item.create","item":item})
    }''',
     '''let packet = json!({"type":"conversation.item.create","item":item});
        if let Some(parts) = item["content"].as_array() {
            check_message(parts, &packet["item"]["content"], "envelope");
        }
        packet
    }''')
edit(models, '''parts.push(json!({"inlineData":{"mimeType":"image/jpeg","data":data}}))''',
     '''parts.push(json!({"inlineData":{"mimeType":"image/jpeg","data":data}}));
        let image = parts.last().unwrap()["inlineData"]["data"].as_str().unwrap();
        assert_eq!(image, data);
        assert_ne!(image.as_ptr(), data.as_ptr());
        eprintln!("TRACE image copy imageEvent");''')
edit(models, '''(!parts.is_empty()).then(||json!({"clientContent":{"turns":[{"role":"user","parts":parts}],"turnComplete":complete}}))''',
     '''(!parts.is_empty()).then(|| {
        let packet = json!({"clientContent":{"turns":[{"role":"user","parts":parts}],"turnComplete":complete}});
        check_message(&parts, &packet["clientContent"]["turns"][0]["parts"], "message");
        packet
    })''')
