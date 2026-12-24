//! A decision never starts work. The shell commits the returned ordered effects.
use crate::{action::Action, agent::*};
use duplix_types::{Impact, Initial, Phase, RULES};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet, VecDeque};

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Call {
    pub id: String,
    pub name: String,
    pub arguments: Value,
}

fn is_false(value: &bool) -> bool {
    !*value
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum Event {
    Start,
    /// The previous permit never started. A new attempt requires new review.
    Recheck,
    Reconnect,
    End {
        output: String,
        speech: bool,
    },
    Tools {
        calls: Vec<Call>,
        #[serde(default)]
        superseded: bool,
    },
    /// Independent read-only queries. This variant cannot name a desktop operation.
    Reads {
        queries: Vec<String>,
    },
    ReadResult {
        id: u32,
        value: Option<String>,
    },
    Reviewed {
        required: bool,
    },
    Decision {
        approved: bool,
    },
    Result {
        status: Receipt,
        message: String,
        impact: Option<Impact>,
        /// The receipt still counts, but later calls (including finish) are stale.
        #[serde(default, skip_serializing_if = "is_false")]
        superseded: bool,
    },
    Observed {
        before: Observation,
        after: Observation,
    },
    Verified {
        confirmed: bool,
    },
    RetryModel {
        status: u16,
    },
    Constraint {
        id: String,
        text: String,
    },
    Judgment {
        report: String,
        allow: bool,
    },
    Cancel,
    Cleaned,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Effect {
    Model {
        turn: u32,
        retry: bool,
    },
    Refresh {
        nudge: bool,
    },
    Read {
        id: u32,
        query: String,
    },
    Joined {
        results: Vec<Option<String>>,
    },
    Prepare {
        index: u32,
        action: Action,
    },
    Ask {
        index: u32,
        question: String,
    },
    Confirm {
        index: u32,
    },
    Execute {
        index: u32,
        action: Action,
        reviewed: bool,
    },
    Record {
        index: u32,
        message: String,
        skipped: bool,
    },
    Observe {
        deferred: bool,
        settle: bool,
        inspection: bool,
    },
    Reply {
        note: String,
        inspection: bool,
    },
    Verify {
        turns: Vec<u32>,
    },
    Cleanup,
    Complete {
        outcome: Outcome,
    },
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Outcome {
    Answer {
        text: String,
    },
    Finished {
        index: u32,
        message: String,
        title: Option<String>,
        items: Vec<String>,
    },
    Cancelled,
    Limit,
    Failed {
        reason: String,
    },
}
#[derive(Default, Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
struct Serial {
    calls: VecDeque<Call>,
    index: u32,
    policy: Batch,
    active: Option<Action>,
    reviewed: bool,
    performed: Vec<Action>,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct State {
    initial: Initial,
    revision: u64,
    phase: Phase,
    turn: u32,
    retried: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    reconnected_at: Option<u32>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    writes: Vec<Action>,
    budget: Budget,
    remaining_ms: u64,
    reserved: u32,
    narration: Narration,
    stall: StallGuard,
    serial: Serial,
    pending: BTreeSet<u32>,
    results: BTreeMap<u32, Option<String>>,
    constraints: BTreeMap<String, String>,
    judgments: BTreeMap<String, bool>,
    outcome: Option<Outcome>,
    unresolved: Option<Impact>,
    verification: Vec<u32>,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Transition {
    pub next_state: State,
    pub effects: Vec<Effect>,
}

impl State {
    pub fn new(initial: Initial) -> Result<Self, &'static str> {
        if initial.rules != RULES {
            return Err("unknown rule version");
        }
        if [&initial.run, &initial.task, &initial.goal, &initial.binding]
            .iter()
            .any(|s| s.is_empty())
            || initial.millis == 0
            || !(1..=MAX_STEPS).contains(&initial.steps)
        {
            return Err("incomplete initial facts");
        }
        Ok(Self {
            remaining_ms: initial.millis,
            initial,
            revision: 0,
            phase: Phase::Ready,
            turn: 0,
            retried: false,
            reconnected_at: None,
            writes: vec![],
            budget: Budget::default(),
            reserved: 0,
            narration: Narration::default(),
            stall: StallGuard::default(),
            serial: Serial::default(),
            pending: BTreeSet::new(),
            results: BTreeMap::new(),
            constraints: BTreeMap::new(),
            judgments: BTreeMap::new(),
            outcome: None,
            unresolved: None,
            verification: vec![],
        })
    }
    pub fn initial(&self) -> &Initial {
        &self.initial
    }
    pub fn revision(&self) -> u64 {
        self.revision
    }
    pub fn phase(&self) -> &Phase {
        &self.phase
    }
    pub fn steps(&self) -> u32 {
        self.budget.steps
    }
    pub fn reserved(&self) -> u32 {
        self.reserved
    }
    pub fn remaining_ms(&self) -> u64 {
        self.remaining_ms
    }
    pub fn pending_reads(&self) -> &BTreeSet<u32> {
        &self.pending
    }
    pub fn turn(&self) -> u32 {
        self.turn
    }
    pub fn unresolved(&self) -> Option<&Impact> {
        self.unresolved.as_ref()
    }
    fn model(&mut self, out: &mut Vec<Effect>) {
        self.phase = Phase::Model;
        self.turn += 1;
        self.retried = false;
        out.push(Effect::Model {
            turn: self.turn,
            retry: false,
        });
    }
    fn close(&mut self, result: Outcome, out: &mut Vec<Effect>) {
        let verify = matches!(result, Outcome::Answer { .. } | Outcome::Finished { .. })
            && !self.verification.is_empty();
        self.outcome = Some(result);
        if verify {
            self.phase = Phase::Verifying;
            out.push(Effect::Verify {
                turns: self.verification.clone(),
            });
            return;
        }
        self.phase = Phase::Cleaning;
        out.push(Effect::Cleanup);
    }
    fn fail(&mut self, why: &str, out: &mut Vec<Effect>) {
        self.close(Outcome::Failed { reason: why.into() }, out)
    }
    fn execute(&mut self, reviewed: bool, out: &mut Vec<Effect>) {
        self.phase = Phase::Executing;
        self.serial.reviewed = reviewed;
        out.push(Effect::Execute {
            index: self.serial.index - 1,
            action: self.serial.active.clone().unwrap(),
            reviewed,
        });
    }
    fn advance(&mut self, out: &mut Vec<Effect>) {
        while let Some(call) = self.serial.calls.pop_front() {
            let index = self.serial.index;
            self.serial.index += 1;
            if let Some(reason) = &self.serial.policy.skip {
                out.push(Effect::Record {
                    index,
                    message: reason.clone(),
                    skipped: true,
                });
                continue;
            }
            if self.steps() >= self.initial.steps {
                return self.close(Outcome::Limit, out);
            }
            let action = match Action::parse(&call.name, &call.arguments) {
                Ok(a) => a,
                Err(reason) => {
                    self.budget.charge(false, true);
                    self.serial.policy.record(
                        None,
                        if call.name == "ask_user" {
                            Receipt::InvalidQuestion
                        } else {
                            Receipt::Invalid
                        },
                    );
                    out.push(Effect::Record {
                        index,
                        message: format!("Not executed: {reason}"),
                        skipped: false,
                    });
                    continue;
                }
            };
            if self.reconnected_at.is_some() && self.writes.contains(&action) {
                self.fail("连接恢复后收到重复操作，请核实之前的结果", out);
                return;
            }
            self.serial.active = Some(action.clone());
            self.reserved = 1;
            match action {
                Action::Finish {
                    message,
                    title,
                    items,
                } => {
                    self.reserved = 0;
                    self.budget.charge(false, false);
                    if self.unresolved.is_some() || self.judgments.values().any(|v| !v) {
                        return self.fail("任务结果尚未核实", out);
                    }
                    self.close(
                        Outcome::Finished {
                            index,
                            message,
                            title,
                            items,
                        },
                        out,
                    )
                }
                Action::Ask { question } => {
                    self.phase = Phase::Asking;
                    out.push(Effect::Ask { index, question })
                }
                _ => {
                    self.phase = Phase::Preparing;
                    out.push(Effect::Prepare { index, action })
                }
            }
            return;
        }
        self.phase = Phase::Observing;
        let p = &self.serial.policy;
        out.push(Effect::Observe {
            deferred: p.deferred,
            settle: p.settle,
            inspection: p.inspection_only,
        });
    }
    fn apply(&mut self, event: Event, out: &mut Vec<Effect>) -> bool {
        use Event::*;
        use Phase::*;
        match (&self.phase, event) {
            (Terminal, _) => return false,
            (Cleaning, Cleaned) => {
                self.phase = Terminal;
                self.serial = Serial::default();
                self.pending.clear();
                self.reserved = 0;
                out.push(Effect::Complete {
                    outcome: self.outcome.clone().unwrap(),
                });
            }
            (Cleaning, _) => return false,
            (_, Cancel) => self.close(Outcome::Cancelled, out),
            (Verifying, Verified { confirmed: true }) => {
                self.verification.clear();
                self.phase = Cleaning;
                out.push(Effect::Cleanup)
            }
            (Verifying, Verified { confirmed: false }) => {
                self.fail("未核实外部操作结果，请先确认，勿重复执行", out)
            }
            (Ready, Start) => self.model(out),
            (Model, Reconnect)
                if !self.retried && self.reconnected_at.is_none() && self.turn > 1 =>
            {
                self.reconnected_at = Some(self.turn);
                self.retried = true;
                out.push(Effect::Model {
                    turn: self.turn,
                    retry: true,
                });
            }
            (Model, RetryModel { status })
                if !self.retried && matches!(status, 429 | 500 | 502 | 503 | 504) =>
            {
                self.retried = true;
                out.push(Effect::Model {
                    turn: self.turn,
                    retry: true,
                });
            }
            (Model, End { output, speech }) => {
                match self
                    .narration
                    .end(output, speech, self.budget.steps as usize)
                {
                    Next::Answer(text) => self.close(Outcome::Answer { text }, out),
                    Next::Stop => self.fail("模型未返回后续操作，已停止。", out),
                    next => {
                        out.push(Effect::Refresh {
                            nudge: next == Next::Nudge,
                        });
                        self.model(out)
                    }
                }
            }
            (Model, Tools { calls, superseded }) => {
                let ids: BTreeSet<_> = calls.iter().map(|c| &c.id).collect();
                if calls.is_empty()
                    || calls.len() > MAX_STEPS as usize
                    || ids.len() != calls.len()
                    || calls.iter().any(|c| c.id.is_empty())
                {
                    self.fail("无效工具批次", out)
                } else {
                    self.narration = Narration::default();
                    self.serial = Serial {
                        calls: calls.into(),
                        ..Default::default()
                    };
                    if superseded {
                        self.serial.policy.skip = Some(
                            "Skipped after additional user input. Reconsider the batch.".into(),
                        );
                    }
                    self.advance(out)
                }
            }
            (Model, Reads { queries }) => {
                if queries.is_empty()
                    || queries.len() > (self.initial.steps - self.steps()) as usize
                    || queries.iter().any(String::is_empty)
                {
                    self.close(Outcome::Limit, out)
                } else {
                    self.phase = Reading;
                    self.results.clear();
                    self.reserved = queries.len() as u32;
                    // Completed batches charge one step per receipt, including failures.
                    // Never recycle an ID while late results can reach this Run.
                    for (id, query) in (self.steps()..).zip(queries) {
                        self.pending.insert(id);
                        out.push(Effect::Read { id, query });
                    }
                }
            }
            (Reading, ReadResult { id, value }) if self.pending.contains(&id) => {
                self.pending.remove(&id);
                self.reserved -= 1;
                self.budget.charge(false, false);
                self.results.insert(id, value);
                if self.pending.is_empty() {
                    out.push(Effect::Joined {
                        results: self.results.values().cloned().collect(),
                    });
                    self.model(out)
                }
            }
            (Executing | Confirming, Recheck) => {
                self.phase = Preparing;
                self.serial.reviewed = false;
                out.push(Effect::Prepare {
                    index: self.serial.index - 1,
                    action: self.serial.active.clone().unwrap(),
                });
            }
            (Preparing, Reviewed { required: true }) => {
                self.phase = Confirming;
                out.push(Effect::Confirm {
                    index: self.serial.index - 1,
                })
            }
            (Preparing, Reviewed { required: false }) => self.execute(false, out),
            (Confirming, Decision { approved: true }) => self.execute(true, out),
            (Confirming, Decision { approved: false }) => self.close(Outcome::Cancelled, out),
            (
                Executing | Asking | Preparing | Confirming,
                Result {
                    status,
                    message,
                    impact,
                    superseded,
                },
            ) => {
                let performed = matches!(status, Receipt::Performed | Receipt::Reviewed);
                if (status == Receipt::Deferred
                    && impact
                        .as_ref()
                        .is_some_and(|i| i.known > 0 || i.uncertain > 0))
                    || matches!(status, Receipt::Invalid | Receipt::InvalidQuestion)
                    || (performed && !matches!(self.phase, Executing | Asking))
                    || (matches!(status, Receipt::Reviewed | Receipt::ReviewedRefusal)
                        && !self.serial.reviewed)
                    || (self.serial.reviewed
                        && matches!(status, Receipt::Performed | Receipt::Refused))
                {
                    return false;
                }
                let action = self.serial.active.take().unwrap();
                self.serial.policy.record(Some(&action), status.clone());
                if superseded {
                    self.serial.policy.skip =
                        Some("Skipped after additional user input. Reconsider the batch.".into());
                    self.serial.policy.inspection_only = false;
                }
                self.serial.reviewed = false;
                if status == Receipt::Reviewed {
                    self.verification.push(self.turn)
                }
                if performed {
                    if !matches!(
                        action,
                        Action::Ask { .. } | Action::Wait { .. } | Action::InspectUi { .. }
                    ) {
                        self.writes.push(action.clone());
                    }
                    self.serial.performed.push(action)
                }
                self.reserved = 0;
                if !self.budget.charge(status == Receipt::Deferred, false) {
                    self.close(Outcome::Limit, out)
                } else if impact
                    .as_ref()
                    .is_some_and(|i| i.uncertain != 0 || i.remaining != 0)
                {
                    self.unresolved = impact;
                    self.fail("操作部分完成或结果未知，请先核实", out)
                } else {
                    out.push(Effect::Record {
                        index: self.serial.index - 1,
                        message,
                        skipped: false,
                    });
                    self.advance(out);
                }
            }
            (Observing, Observed { before, after }) => {
                let mut notes = vec![];
                let actions = std::mem::take(&mut self.serial.performed);
                if !self.serial.policy.deferred && !actions.is_empty() {
                    if before.unchanged(&after) && actions.iter().any(Action::changes_screen) {
                        notes.push(if matches!(actions.last(),Some(Action::Scroll{..})){"No visible change on screen; the target may not be scrollable or reached the boundary."}else{"No visible change on screen."}.to_string());
                    }
                    match self
                        .stall
                        .record(actions, &before, &after, &Limits::default())
                    {
                        Assessment::Stop(reason) => {
                            self.fail(&reason, out);
                            return true;
                        }
                        Assessment::Warn(note) => notes.push(note),
                        Assessment::Ok => {}
                    }
                }
                out.push(Effect::Reply {
                    note: notes.join(" "),
                    inspection: self.serial.policy.inspection_only,
                });
                self.serial = Serial::default();
                self.model(out)
            }
            (Model, Constraint { id, text })
                if !id.is_empty() && !text.is_empty() && !self.constraints.contains_key(&id) =>
            {
                self.constraints.insert(id, text);
            }
            (Model, Judgment { report, allow })
                if !report.is_empty() && !self.judgments.contains_key(&report) =>
            {
                self.judgments.insert(report, allow);
                if !allow {
                    self.fail("评估未通过", out)
                }
            }
            _ => return false,
        }
        true
    }
}

/// Duration is a committed fact, never read from a clock inside the kernel.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Input {
    pub elapsed_ms: u64,
    pub event: Event,
}

pub fn step(state: &State, input: Input) -> Transition {
    let mut next = state.clone();
    let mut effects = vec![];
    let elapsed = if matches!(
        state.phase,
        Phase::Asking | Phase::Confirming | Phase::Verifying | Phase::Cleaning
    ) {
        0
    } else {
        input.elapsed_ms
    };
    let cancelled = matches!(input.event, Event::Cancel);
    if !next.apply(input.event, &mut effects) {
        return Transition {
            next_state: state.clone(),
            effects: vec![],
        };
    }
    next.remaining_ms = next.remaining_ms.saturating_sub(elapsed);
    if next.remaining_ms == 0 && !matches!(state.phase, Phase::Cleaning) && !cancelled {
        effects.clear();
        next.close(Outcome::Limit, &mut effects)
    }
    next.revision += 1;
    Transition {
        next_state: next,
        effects,
    }
}
