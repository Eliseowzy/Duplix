#![forbid(unsafe_code)]
use unicode_segmentation::UnicodeSegmentation;
pub fn prefix(s: &str, n: usize) -> String {
    s.graphemes(true).take(n).collect()
}

use serde::{Deserialize, Serialize};
pub const RULES: u32 = 1;

/// All values are fixed at revision zero. Binding names a version, never a secret.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Initial {
    pub rules: u32,
    pub run: String,
    pub task: String,
    pub goal: String,
    pub binding: String,
    pub millis: u64,
    pub steps: u32,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Impact {
    pub known: u32,
    pub uncertain: u32,
    pub remaining: u32,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Phase {
    Ready,
    Model,
    Preparing,
    Confirming,
    Verifying,
    Executing,
    Asking,
    Reading,
    Observing,
    Cleaning,
    Terminal,
}
