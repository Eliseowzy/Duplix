#![forbid(unsafe_code)]
//! One execution writer. Candidate calculation is pure, commit checks both the
//! parent revision and coordination epoch. External starts are never replayed.
use duplix_core::Transition;
pub use duplix_core::{Call, Effect, Event, Input, Outcome, State, action, agent, review, step};
use duplix_types::{Impact, Initial, Phase};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

pub type Result<T> = std::result::Result<T, &'static str>;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Command {
    pub id: String,
    pub parent: u64,
    pub attempt: Option<u64>,
    pub input: Input,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Entry {
    pub command: Command,
    pub effects: Vec<Effect>,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub enum Status {
    Claimed,
    Dispatching,
    Completed,
    NotExecuted,
    Unknown,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Attempt {
    pub turn: u32,
    pub index: u32,
    pub epoch: u64,
    pub status: Status,
    pub reviewed: bool,
    pub impact: Option<Impact>,
    pub write: bool,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Journal {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub adoption: Option<String>,
    pub task: String,
    pub run: String,
    pub attempts: BTreeMap<u64, Attempt>,
}
impl Journal {
    /// Only a separately verified, final receipt may settle an uncertain start.
    /// No transition, permit or business effect is emitted by late evidence.
    pub fn settle(&mut self, revision: u64, evidence: Impact) -> Result<()> {
        let a = self.attempts.get_mut(&revision).ok_or("unknown attempt")?;
        if evidence.uncertain != 0
            || evidence
                .known
                .checked_add(evidence.remaining)
                .is_none_or(|n| n == 0)
        {
            return Err("incomplete evidence");
        }
        if a.impact.as_ref() == Some(&evidence) {
            return Ok(());
        }
        if !matches!(a.status, Status::Dispatching | Status::Unknown) {
            return Err("final receipt");
        }
        if let Some(old) = &a.impact {
            let total =
                |i: &Impact| u64::from(i.known) + u64::from(i.uncertain) + u64::from(i.remaining);
            if evidence.known < old.known
                || evidence.remaining < old.remaining
                || total(old) != total(&evidence)
            {
                return Err("inconsistent evidence");
            }
        }
        a.status = if evidence.known == 0 {
            Status::NotExecuted
        } else {
            Status::Completed
        };
        a.impact = Some(evidence);
        Ok(())
    }
    pub fn unsafe_to_repeat(&self) -> bool {
        self.attempts
            .values()
            .any(|a| a.write && !matches!(a.status, Status::Claimed | Status::NotExecuted))
    }
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Shell {
    state: State,
    epoch: u64,
    authorized: bool,
    blocks: BTreeSet<String>,
    entries: Vec<Entry>,
    seen: BTreeMap<String, u64>,
    journal: Journal,
}
pub struct Candidate {
    parent: State,
    epoch: u64,
    command: Command,
    transition: Transition,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Commit {
    pub revision: u64,
    pub duplicate: bool,
    pub effects: Vec<Effect>,
}
impl Shell {
    pub fn new(initial: Initial) -> Result<Self> {
        let journal = Journal {
            adoption: initial
                .binding
                .starts_with("desktop/v1/")
                .then(|| initial.binding.clone()),
            task: initial.task.clone(),
            run: initial.run.clone(),
            attempts: BTreeMap::new(),
        };
        Ok(Self {
            state: State::new(initial)?,
            epoch: 1,
            authorized: true,
            blocks: BTreeSet::new(),
            entries: vec![],
            seen: BTreeMap::new(),
            journal,
        })
    }
    pub fn state(&self) -> &State {
        &self.state
    }
    pub fn entries(&self) -> &[Entry] {
        &self.entries
    }
    pub fn journal(&self) -> &Journal {
        &self.journal
    }
    pub fn epoch(&self) -> u64 {
        self.epoch
    }
    pub fn blocked(&self) -> bool {
        !self.blocks.is_empty() || !self.authorized
    }
    pub fn blocks(&self) -> &BTreeSet<String> {
        &self.blocks
    }
    pub fn pending(&self) -> Vec<Effect> {
        if self.blocked() {
            return vec![];
        }
        match self.state.phase() {
            Phase::Reading => self
                .entries
                .iter()
                .rev()
                .find(|e| matches!(e.command.input.event, Event::Reads { .. }))
                .into_iter()
                .flat_map(|e| e.effects.iter())
                .filter(
                    |e| matches!(e,Effect::Read{id,..} if self.state.pending_reads().contains(id)),
                )
                .cloned()
                .collect(),
            // Never replay a start signal, an old confirmation or a model submission.
            Phase::Asking
            | Phase::Verifying
            | Phase::Cleaning
            | Phase::Preparing
            | Phase::Observing => self
                .entries
                .last()
                .and_then(|e| e.effects.last())
                .cloned()
                .into_iter()
                .collect(),
            _ => vec![],
        }
    }
    pub fn settle_late(&mut self, revision: u64, impact: Impact) -> Result<()> {
        if self.state.phase() == &Phase::Executing && self.state.revision() == revision {
            return Err("active attempt requires receipt");
        }
        self.journal.settle(revision, impact)
    }
    /// Keep the reservation for a new review, never let a restored writer use
    /// the pre-crash claim even when the action had no consent prompt.
    pub fn retire_precrash_claim(&mut self) -> Result<()> {
        if self
            .journal
            .attempts
            .get(&self.state.revision())
            .is_some_and(|a| a.status == Status::Claimed && a.epoch == self.epoch)
        {
            self.epoch = self
                .epoch
                .checked_add(1)
                .ok_or("expired execution generation")?;
        }
        Ok(())
    }
    pub fn revoke(&mut self) {
        self.authorized = false;
        self.epoch += 1
    }
    pub fn block(&mut self, id: String) -> Result<()> {
        if id.is_empty() {
            return Err("input identity required");
        }
        if self.blocks.insert(id) {
            self.epoch += 1
        }
        Ok(())
    }
    pub fn release(&mut self, id: &str) -> Result<()> {
        if !self.blocks.remove(id) {
            return Err("unknown block");
        }
        self.epoch += 1;
        Ok(())
    }
    pub fn prepare(&self, command: Command) -> Result<Candidate> {
        if command.id.is_empty() || command.parent != self.state.revision() {
            return Err("stale revision");
        }
        if self.seen.contains_key(&command.id) {
            return Err("duplicate command");
        }
        let event = &command.input.event;
        if matches!(event, Event::Recheck)
            && (self.blocked()
                || self
                    .journal
                    .attempts
                    .get(&command.parent)
                    .is_some_and(|a| a.status != Status::Claimed))
        {
            return Err("cannot renew a consumed permit");
        }
        if !self.authorized
            && !matches!(event, Event::Cancel | Event::Cleaned | Event::Result { .. })
        {
            return Err("revoked");
        }
        if self.blocked()
            && matches!(
                event,
                Event::Decision { approved: true }
                    | Event::Reviewed { .. }
                    | Event::Verified { confirmed: true }
                    | Event::Tools { .. }
                    | Event::Reads { .. }
                    | Event::End { .. }
                    | Event::Reconnect
                    | Event::RetryModel { .. }
            )
        {
            return Err("blocked");
        }
        if matches!(event, Event::Reconnect)
            && !self
                .entries
                .last()
                .is_some_and(|e| matches!(e.command.input.event, Event::Observed { .. }))
        {
            return Err("no acknowledged tool context");
        }
        if self.state.phase() == &Phase::Executing && matches!(event, Event::Result { .. }) {
            let id = command.attempt.ok_or("missing attempt")?;
            if id != command.parent
                || self
                    .journal
                    .attempts
                    .get(&id)
                    .is_none_or(|a| a.status != Status::Dispatching)
            {
                return Err("unmatched receipt");
            }
        } else if command.attempt.is_some() {
            return Err("unexpected attempt");
        }
        let transition = step(&self.state, command.input.clone());
        if transition.next_state.revision() == command.parent {
            return Err("inapplicable event");
        }
        Ok(Candidate {
            parent: self.state.clone(),
            epoch: self.epoch,
            command,
            transition,
        })
    }
    pub fn commit(&mut self, c: Candidate) -> Result<Commit> {
        if self.state != c.parent || self.epoch != c.epoch {
            return Err("commit conflict");
        }
        let revision = c.transition.next_state.revision();
        if matches!(c.command.input.event, Event::Recheck)
            && let Some(attempt) = self.journal.attempts.get_mut(&c.command.parent)
        {
            attempt.status = Status::NotExecuted;
        }
        if let Some(id) = c.command.attempt {
            let a = self
                .journal
                .attempts
                .get_mut(&id)
                .ok_or("missing attempt")?;
            if let Event::Result { status, impact, .. } = &c.command.input.event {
                a.impact = impact.clone();
                a.status = if impact
                    .as_ref()
                    .is_some_and(|i| i.uncertain > 0 || i.remaining > 0)
                {
                    Status::Unknown
                } else if impact.as_ref().is_some_and(|i| i.known > 0) {
                    Status::Completed
                } else if matches!(
                    status,
                    agent::Receipt::Deferred
                        | agent::Receipt::Refused
                        | agent::Receipt::ReviewedRefusal
                ) {
                    Status::NotExecuted
                } else {
                    Status::Completed
                };
            }
        }
        self.seen.insert(c.command.id.clone(), revision);
        self.entries.push(Entry {
            command: c.command,
            effects: c.transition.effects.clone(),
        });
        self.state = c.transition.next_state;
        Ok(Commit {
            revision,
            duplicate: false,
            effects: c.transition.effects,
        })
    }
    pub fn submit(&mut self, command: Command) -> Result<Commit> {
        if let Some(&revision) = self.seen.get(&command.id) {
            if self.entries[(revision - 1) as usize].command != command {
                return Err("command content mismatch");
            }
            return Ok(Commit {
                revision,
                duplicate: true,
                effects: vec![],
            });
        }
        let c = self.prepare(command)?;
        self.commit(c)
    }
    /// One exclusive host. A revision identifies exactly one serial attempt.
    pub fn claim(&mut self, revision: u64) -> Result<()> {
        if self.blocked()
            || self.state.revision() != revision
            || self.state.phase() != &Phase::Executing
        {
            return Err("claim rejected");
        }
        if self.journal.attempts.contains_key(&revision) {
            return Err("already claimed");
        }
        let Some(Effect::Execute {
            action,
            index,
            reviewed,
        }) = self.entries.last().and_then(|e| e.effects.last())
        else {
            return Err("missing execution intent");
        };
        let write = !matches!(
            action,
            action::Action::InspectUi { .. } | action::Action::Wait { .. }
        );
        self.journal.attempts.insert(
            revision,
            Attempt {
                turn: self.state.turn(),
                index: *index,
                epoch: self.epoch,
                status: Status::Claimed,
                reviewed: *reviewed,
                impact: None,
                write,
            },
        );
        Ok(())
    }
    pub fn dispatch(&mut self, revision: u64) -> Result<()> {
        if self.blocked() || self.state.revision() != revision || self.state.reserved() != 1 {
            return Err("dispatch rejected");
        }
        let a = self
            .journal
            .attempts
            .get_mut(&revision)
            .ok_or("claim required")?;
        if a.epoch != self.epoch || a.status != Status::Claimed {
            return Err("expired or consumed permit");
        }
        a.status = Status::Dispatching;
        Ok(())
    }
    /// Validate persisted facts without dispatching effects or consulting a live service.
    pub fn verify(&self) -> Result<()> {
        let mut s = State::new(self.state.initial().clone())?;
        if self.entries.len() != self.seen.len()
            || self.journal.run != s.initial().run
            || self.journal.task != s.initial().task
        {
            return Err("damaged identity");
        }
        if self.epoch == 0 || self.blocks.contains("") {
            return Err("invalid coordination facts");
        }
        for (&revision, attempt) in &self.journal.attempts {
            let Some(Effect::Execute {
                action,
                index,
                reviewed,
            }) = revision
                .checked_sub(1)
                .and_then(|i| self.entries.get(i as usize))
                .and_then(|e| e.effects.last())
            else {
                return Err("orphan attempt");
            };
            let write = !matches!(
                action,
                action::Action::InspectUi { .. } | action::Action::Wait { .. }
            );
            if attempt.epoch > self.epoch
                || attempt.write != write
                || attempt.reviewed != *reviewed
                || attempt.index != *index
            {
                return Err("invalid attempt");
            }
        }
        for e in &self.entries {
            if let Some(id) = e.command.attempt {
                let a = self.journal.attempts.get(&id).ok_or("missing attempt")?;
                if e.command.parent != id
                    || s.phase() != &Phase::Executing
                    || a.turn != s.turn()
                    || !matches!(e.command.input.event, Event::Result { .. })
                    || matches!(a.status, Status::Claimed | Status::Dispatching)
                {
                    return Err("receipt mismatch");
                }
            } else if s.phase() == &Phase::Executing
                && matches!(e.command.input.event, Event::Result { .. })
            {
                return Err("missing receipt identity");
            }

            let t = step(&s, e.command.input.clone());
            if e.command.parent != s.revision()
                || t.next_state.revision() != s.revision() + 1
                || self.seen.get(&e.command.id) != Some(&t.next_state.revision())
                || e.effects != t.effects
            {
                return Err("divergent trace");
            }
            s = t.next_state;
        }
        if self.state != s {
            return Err("divergent state");
        }
        Ok(())
    }
}
