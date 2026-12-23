//! Only this module handles foreign pointers. No borrowed input survives a call.
mod handles;
use crate::action::{Action, Combo};
use crate::wire::{Profile, Reply, Service};
use base64::{Engine, engine::general_purpose::STANDARD};
use duplix_runtime::{accessibility, action, agent, input, review, wire};
use input::Voice;
use serde::Deserialize;
use serde_json::{Value, json, to_vec};

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum Request {
    Runtime {
        request: duplix_protocol::Request,
    },
    Tools,
    Batch {
        batch: agent::Batch,
        action: Option<Action>,
        receipt: agent::Receipt,
    },
    Rank {
        controls: Vec<crate::accessibility::Control>,
        query: String,
        limit: usize,
    },
    Review {
        action: Action,
        target: crate::review::Target,
    },
    End {
        state: Option<String>,
        output: String,
        speech: bool,
        steps: usize,
    },
    Progress {
        state: Option<String>,
        actions: Vec<Action>,
        before: agent::Observation,
        after: agent::Observation,
        limits: agent::Limits,
    },
    Profile {
        profile: Profile,
    },
    Setup {
        profile: Profile,
        instructions: String,
        functions: Vec<Value>,
    },
    Frame {
        service: Service,
        frame: String,
    },
    Turn {
        service: Service,
        text: Option<String>,
        audio: Option<String>,
        frame: Option<String>,
        replies: Option<Vec<Reply>>,
    },
    Decode {
        service: Service,
        packet: Value,
    },
    Parse {
        name: String,
        arguments: Value,
    },
    Combo {
        tokens: Vec<String>,
    },
}

// Snapshots belong to a single Swift value. Copies are independent, with no
// mutable handles or global registries shared between tasks.
fn restore<T: serde::de::DeserializeOwned + Default>(state: Option<String>) -> Option<T> {
    state
        .as_deref()
        .map(serde_json::from_str)
        .transpose()
        .ok()
        .map(Option::unwrap_or_default)
}

fn transition(
    state: &impl serde::Serialize,
    decision: impl serde::Serialize,
) -> serde_json::Result<Vec<u8>> {
    let snapshot = serde_json::to_string(state)?;
    to_vec(&json!({"state":snapshot,"decision":decision}))
}

fn execute(bytes: &[u8]) -> Option<Vec<u8>> {
    let request = serde_json::from_slice::<Request>(bytes).ok()?;
    match request {
        Request::Runtime { request } => return handles::request(request),
        Request::Tools => to_vec(&crate::action::tools().ok()?),
        Request::Batch {
            mut batch,
            action,
            receipt,
        } => {
            batch.record(action.as_ref(), receipt);
            to_vec(&batch)
        }
        Request::Rank {
            controls,
            query,
            limit,
        } => {
            let (indices, truncated) = crate::accessibility::rank(&controls, &query, limit);
            to_vec(&json!({"indices":indices,"truncated":truncated}))
        }
        Request::Review { action, target } => {
            let reason = crate::review::reason(&action, &target);
            to_vec(&json!({"required":reason.is_some(), "reason":reason}))
        }
        Request::End {
            state,
            output,
            speech,
            steps,
        } => {
            let mut state: agent::Narration = restore(state)?;
            let next = state.end(output, speech, steps);
            transition(&state, next)
        }
        Request::Progress {
            state,
            actions,
            before,
            after,
            limits,
        } => {
            let mut state: agent::StallGuard = restore(state)?;
            let assessment = state.record(actions, &before, &after, &limits);
            transition(&state, assessment)
        }
        Request::Profile { profile } => {
            to_vec(&json!({"validModel":profile.valid_model(),"endpoint":profile.endpoint()}))
        }
        Request::Setup {
            profile,
            instructions,
            functions,
        } => to_vec(&profile.setup(&instructions, functions)),
        Request::Frame { service, frame } => to_vec(&service.frame(&frame)),
        Request::Turn {
            service,
            text,
            audio,
            frame,
            replies,
        } => {
            let bytes = audio.map(|s| STANDARD.decode(s)).transpose().ok()?;
            to_vec(&service.turn(
                text.as_deref(),
                bytes.as_deref(),
                frame.as_deref(),
                replies.as_deref(),
            ))
        }
        Request::Decode { service, packet } => to_vec(&service.decode(&packet)),
        Request::Parse { name, arguments } => to_vec(&Action::parse(&name, &arguments)),
        Request::Combo { tokens } => to_vec(&Combo::parse(
            &tokens.iter().map(String::as_str).collect::<Vec<_>>(),
        )),
    }
    .ok()
}

#[repr(C)]
pub struct Buffer {
    data: *mut u8,
    len: usize,
}

/// # Safety
/// The input must remain readable for len bytes until this call returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn duplix_request(bytes: *const u8, len: usize) -> Buffer {
    let empty = Buffer {
        data: std::ptr::null_mut(),
        len: 0,
    };
    if bytes.is_null() || len > isize::MAX as usize {
        return empty;
    }
    // SAFETY: The host keeps this slice readable for the synchronous call.
    let input = unsafe { std::slice::from_raw_parts(bytes, len) };
    let Ok(Some(reply)) = std::panic::catch_unwind(|| execute(input)) else {
        return empty;
    };
    let len = reply.len();
    Buffer {
        data: Box::into_raw(reply.into_boxed_slice()).cast(),
        len,
    }
}

/// # Safety
/// Pass an unmodified, live reply exactly once. A null reply is a no-op.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn duplix_free(reply: Buffer) {
    if !reply.data.is_null() {
        // SAFETY: The host returns the original boxed slice exactly once.
        unsafe {
            drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(
                reply.data, reply.len,
            )))
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn duplix_feed(mut voice: Voice, level: f64, seconds: f64) -> Voice {
    voice.feed(level, seconds);
    voice
}

#[unsafe(no_mangle)]
pub extern "C" fn duplix_conflict(activity: u8, scope: u8) -> u8 {
    crate::input::conflict(activity, scope) as u8
}

/// # Safety
/// Both arrays must remain readable for len bytes for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn duplix_matches(
    lhs: *const u8,
    rhs: *const u8,
    len: usize,
    tolerance: i64,
    fraction: f64,
) -> bool {
    if lhs.is_null() || rhs.is_null() || len > isize::MAX as usize {
        return false;
    }
    // SAFETY: The host borrows two equally sized, contiguous arrays.
    unsafe {
        agent::matches(
            std::slice::from_raw_parts(lhs, len),
            std::slice::from_raw_parts(rhs, len),
            tolerance,
            fraction,
        )
    }
}

#[repr(C)]
pub struct Budget {
    steps: u32,
    defers: u32,
}

#[unsafe(no_mangle)]
pub extern "C" fn duplix_charge(budget: &mut Budget, deferred: bool, invalid: bool) -> bool {
    let mut value = agent::Budget {
        steps: budget.steps,
        defers: budget.defers,
    };
    let accepted = value.charge(deferred, invalid);
    budget.steps = value.steps;
    budget.defers = value.defers;
    accepted
}
#[unsafe(no_mangle)]
pub extern "C" fn duplix_max_steps() -> u32 {
    agent::MAX_STEPS
}
#[unsafe(no_mangle)]
pub extern "C" fn duplix_max_defers() -> u32 {
    agent::MAX_DEFERS
}
