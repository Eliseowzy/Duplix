//! Deterministic turn policy. The host supplies monotonic deadlines and performs I/O.
use crate::action::Action;
use serde::{Deserialize, Serialize};
use std::collections::VecDeque;

#[derive(Deserialize, Serialize, Default, Debug, PartialEq, Eq, Clone)]
pub struct Narration {
    last: String,
    count: u8,
    empty: u8,
}

#[derive(Serialize, Debug, PartialEq)]
#[serde(tag = "kind", content = "message", rename_all = "lowercase")]
pub enum Next {
    Answer(String),
    Continue,
    Nudge,
    Stop,
}

impl Narration {
    pub fn end(&mut self, output: String, speech: bool, steps: usize) -> Next {
        if !speech && output.is_empty() {
            if !self.last.is_empty() || steps == 0 {
                return Next::Answer(self.last.clone());
            }
            self.empty = self.empty.saturating_add(1);
            return if self.empty > 2 {
                Next::Stop
            } else {
                Next::Nudge
            };
        }
        if !speech {
            if self.count >= 3 {
                return Next::Answer(output);
            }
            self.count += 1;
        }
        self.empty = 0;
        if !output.is_empty() {
            self.last = output
        }
        Next::Continue
    }
}

pub const MAX_STEPS: u32 = 100;
pub const MAX_DEFERS: u32 = 20;
#[derive(Default, Clone, Copy, Deserialize, Serialize, Debug, PartialEq, Eq)]
pub struct Budget {
    pub steps: u32,
    pub defers: u32,
}

impl Budget {
    pub fn charge(&mut self, deferred: bool, invalid: bool) -> bool {
        if deferred {
            if self.defers >= MAX_DEFERS {
                return false;
            }
            self.defers += 1;
        } else {
            if self.steps >= MAX_STEPS {
                return false;
            }
            self.steps += 1;
            if !invalid {
                self.defers = 0
            }
        }
        true
    }
}

pub fn matches(a: &[u8], b: &[u8], tolerance: i64, fraction: f64) -> bool {
    if a.is_empty() || a.len() != b.len() {
        return false;
    }
    let limit = (a.len() as f64 * fraction) as usize;
    let mut changed = 0;
    for (&x, &y) in a.iter().zip(b) {
        if i64::from(x.abs_diff(y)) > tolerance {
            changed += 1;
            if changed > limit {
                return false;
            }
        }
    }
    true
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
pub struct Observation {
    #[serde(with = "samples")]
    pub fingerprint: Vec<u8>,
    pub ui: Option<String>,
}

mod samples {
    use base64::{Engine, engine::general_purpose::STANDARD};
    use serde::{Deserialize, Deserializer, Serializer, de::Error};
    pub fn serialize<S: Serializer>(bytes: &[u8], s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&STANDARD.encode(bytes))
    }
    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<u8>, D::Error> {
        STANDARD
            .decode(String::deserialize(d)?)
            .map_err(Error::custom)
    }
}

impl Observation {
    fn same_pixels(&self, other: &Self) -> bool {
        matches(&self.fingerprint, &other.fingerprint, 12, 0.003)
    }
    pub(crate) fn unchanged(&self, other: &Self) -> bool {
        (self.ui.is_none() || other.ui.is_none() || self.ui == other.ui) && self.same_pixels(other)
    }
}

#[derive(Default, Deserialize, Serialize, Debug, PartialEq, Eq, Clone)]
pub struct StallGuard {
    streak: usize,
    history: VecDeque<(Action, Observation)>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Limits {
    pub unchanged_warn: usize,
    pub unchanged_stop: usize,
    pub repeat_warn: usize,
    pub repeat_stop: usize,
    pub window: usize,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            unchanged_warn: 2,
            unchanged_stop: 4,
            repeat_warn: 2,
            repeat_stop: 3,
            window: 16,
        }
    }
}

#[derive(Serialize, Debug, PartialEq)]
#[serde(tag = "kind", content = "message", rename_all = "lowercase")]
pub enum Assessment {
    Ok,
    Warn(String),
    Stop(String),
}

fn signature(mut action: Action) -> Option<Action> {
    use Action::*;
    match &mut action {
        Click { x, y, .. } | Move { x, y } => {
            *x /= 20;
            *y /= 20;
        }
        Drag {
            from_x,
            from_y,
            to_x,
            to_y,
        } => {
            for n in [from_x, from_y, to_x, to_y] {
                *n /= 20
            }
        }
        Scroll { x, y, dx, dy } => {
            *x = x.map(|n| n / 20);
            *y = y.map(|n| n / 20);
            *dx = dx.signum();
            *dy = dy.signum();
        }
        InspectUi { query } => *query = query.as_ref().map(|q| q.to_lowercase()),
        OpenApp { name } => *name = name.trim().to_lowercase(),
        Wait { .. } | Ask { .. } | Finish { .. } => return None,
        _ => {}
    }
    Some(action)
}

impl StallGuard {
    pub fn record(
        &mut self,
        actions: Vec<Action>,
        before: &Observation,
        after: &Observation,
        limits: &Limits,
    ) -> Assessment {
        if actions.iter().any(|a| matches!(a, Action::Ask { .. })) {
            *self = Self::default();
            return Assessment::Ok;
        }
        let unchanged = before.unchanged(after);
        let visual = actions.iter().any(Action::changes_screen);
        let mut keys = vec![];
        for key in actions.into_iter().filter_map(signature) {
            if !keys.contains(&key) {
                keys.push(key)
            }
        }
        if keys.is_empty() {
            if !unchanged
                && ((!before.fingerprint.is_empty() && !after.fingerprint.is_empty())
                    || before.ui != after.ui)
            {
                self.streak = 0
            }
            return Assessment::Ok;
        }
        let mut repeats = 0;
        if !before.fingerprint.is_empty() || before.ui.is_some() {
            for key in keys {
                self.history.push_back((key.clone(), before.clone()));
                while self.history.len() > limits.window {
                    self.history.pop_front();
                }
                let count = self
                    .history
                    .iter()
                    .filter(|(k, prior)| {
                        k == &key
                            && (prior.same_pixels(before)
                                || prior.ui.is_some() && prior.ui == before.ui)
                    })
                    .count();
                repeats = repeats.max(count);
            }
        }
        if visual {
            self.streak = if unchanged {
                self.streak.saturating_add(1)
            } else {
                0
            }
        }
        if self.streak >= limits.unchanged_stop {
            Assessment::Stop("画面连续无变化，已停止。".into())
        } else if repeats >= limits.repeat_stop {
            Assessment::Stop("检测到重复循环且无进展，已停止。".into())
        } else if self.streak >= limits.unchanged_warn {
            Assessment::Warn(format!(
                "Warning: the last {} actions produced no visible change on screen. Try a different approach, keyboard shortcut, or call ask_user.",
                self.streak
            ))
        } else if repeats >= limits.repeat_warn {
            Assessment::Warn("Warning: you have repeated this same action on the same screen state without progress. Try a different approach (such as keyboard shortcuts) or call ask_user.".into())
        } else {
            Assessment::Ok
        }
    }
}

/// A batch cannot resume after a question, approval or deferred input.
/// Native hosts report receipts, but never choose which trailing actions to skip.
#[derive(Default, Deserialize, Serialize, Debug, PartialEq, Eq, Clone)]
#[serde(rename_all = "camelCase")]
pub struct Batch {
    pub skip: Option<String>,
    pub deferred: bool,
    pub settle: bool,
    pub inspection_only: bool,
    pub performed: bool,
}

#[derive(Deserialize, Serialize, Debug, PartialEq, Eq, Clone)]
#[serde(rename_all = "camelCase")]
pub enum Receipt {
    Performed,
    Reviewed,
    ReviewedRefusal,
    Deferred,
    Refused,
    Invalid,
    InvalidQuestion,
}

impl Batch {
    pub fn record(&mut self, action: Option<&Action>, receipt: Receipt) {
        if self.skip.is_some() {
            return;
        }
        self.skip = match receipt {
            Receipt::Deferred => {
                self.deferred = true;
                Some("Skipped because the preceding action was skipped; check the next picture.")
            }
            Receipt::InvalidQuestion => {
                Some("Skipped after ask_user. Reconsider this action using the user's answer.")
            }
            Receipt::Reviewed | Receipt::ReviewedRefusal => {
                Some("Skipped after local confirmation. Check the new screen before continuing.")
            }
            Receipt::Performed if matches!(action, Some(Action::Ask { .. })) => {
                Some("Skipped after ask_user. Reconsider this action using the user's answer.")
            }
            _ => None,
        }
        .map(str::to_owned);
        if let Some(a) =
            action.filter(|_| matches!(receipt, Receipt::Performed | Receipt::Reviewed))
        {
            self.inspection_only =
                (!self.performed || self.inspection_only) && matches!(a, Action::InspectUi { .. });
            self.performed = true;
            self.settle |= a.changes_screen() || matches!(a, Action::Wait { .. });
        }
        if self.skip.is_some() {
            self.inspection_only = false
        }
    }
}
