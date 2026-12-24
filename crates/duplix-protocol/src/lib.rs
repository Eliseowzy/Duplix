#![forbid(unsafe_code)]
//! Only the trusted native adapter can post facts and consume work.
use duplix_types::{Initial, Phase};
use serde::{Deserialize, Serialize};
use serde_json::Value;
pub const VERSION: u32 = 1;
#[derive(Deserialize, Debug)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum Request {
    ReviewPolicy {
        version: u32,
        path: String,
        change: ReviewChange,
    },
    ReviewRows {
        version: u32,
        checklist: bool,
        source: Vec<String>,
        rows: Vec<String>,
        complete: bool,
    },
    Settings {
        version: u32,
        path: String,
        change: Settings,
    },
    Adopt {
        version: u32,
        initial: Initial,
        configuration: String,
        journal: Option<String>,
        full: bool,
    },
    Open {
        version: u32,
        initial: Initial,
        journal: Option<String>,
    },
    Retain {
        version: u32,
        initial: Initial,
        path: String,
        full: bool,
    },
    Recover {
        version: u32,
        configuration: Option<String>,
        path: String,
        task: String,
        run: String,
        binding: String,
    },
    Inspect {
        original: Option<String>,
        version: u32,
        journal: String,
        task: String,
    },
    Host {
        request_id: Option<String>,
        version: u32,
        handle: u64,
        command: HostCommand,
    },
    Close {
        version: u32,
        handle: u64,
    },
}
#[derive(Deserialize, Debug)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum HostCommand {
    Fact {
        id: String,
        parent: u64,
        attempt: Option<u64>,
        elapsed_ms: u64,
        event: Value,
    },
    Claim {
        revision: u64,
    },
    Dispatch {
        revision: u64,
    },
    Block {
        id: String,
    },
    Release {
        id: String,
    },
    Revoke,
    View,
}
#[derive(Serialize, Debug)]
pub struct Reply {
    pub handle: u64,
    pub revision: u64,
    pub phase: Phase,
    pub steps: u32,
    pub millis: u64,
    pub effects: Vec<Value>,
    pub duplicate: bool,
    pub unsafe_to_repeat: bool,
    pub restored: Option<Value>,
}

/// Native settings UI only. The supplied profile must never contain a key.
#[derive(Debug, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum Settings {
    Stage {
        credential: String,
    },
    Retire {
        credential: String,
    },
    Collected {
        credential: String,
    },
    View,
    Activate {
        id: String,
        base: u64,
        profile: String,
        credential: String,
        imported_minutes: Option<u32>,
        legacy_reference: Option<String>,
    },
    Rollback {
        id: String,
        base: u64,
        target: String,
    },
    Disable {
        credential: String,
    },
}

#[derive(Debug, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum ReviewChange {
    View,
    Prepare {
        proposal: String,
        base: u64,
        checklist: bool,
    },
    Activate {
        proposal: String,
        approval: String,
    },
    Withdraw {
        proposal: String,
    },
}
