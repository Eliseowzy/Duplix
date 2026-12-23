use duplix_protocol::{HostCommand, Reply};
use duplix_shell::{Command, Event, Input, Result, Shell};
use duplix_types::Initial;

use crate::storage::{Mode, Retention, Run, Store};
use std::time::{SystemTime, UNIX_EPOCH};
fn now() -> Result<i64> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| "unknown time")?
        .as_secs()
        .try_into()
        .map_err(|_| "time overflow")
}

/// The host receives a start signal only after the configured writer commits.
pub struct Host {
    run: Run,
    store: Option<Store>,
}
impl Host {
    pub fn new(initial: Initial) -> Result<Self> {
        Ok(Self {
            run: Run::memory(initial)?,
            store: None,
        })
    }
    pub fn logged(initial: Initial, path: &str) -> Result<Self> {
        let mut store = Store::open(path)?;
        let run = store.create("local", initial, Mode::Journal)?;
        Ok(Self {
            run,
            store: Some(store),
        })
    }
    pub fn retain(initial: Initial, path: &str, full: bool) -> Result<Self> {
        let mut store = Store::open(path)?;
        let issued = now()?;
        let id = initial.run.clone();
        let run = store.retain(
            "local",
            initial,
            if full { Mode::Full } else { Mode::Journal },
            Retention {
                command: &id,
                issued,
                expires: issued.checked_add(86400).ok_or("time overflow")?,
            },
        )?;
        Ok(Self {
            run,
            store: Some(store),
        })
    }
    // The embedded desktop can reconstruct an unanswered first-turn question
    // without saving provider sessions, screen data or prior audio. Other
    // boundaries require context this adapter does not own and fail closed.
    pub fn recover(path: &str, task: &str, run_id: &str, binding: &str) -> Result<Self> {
        use duplix_types::Phase;
        let mut store = Store::open(path)?;
        let run = store.recover_checked("local", task, binding, Some((run_id, now()?)), |s|{
        if s.state().initial().run != run_id
            || s.blocked() || s.epoch()!=1
            || s.state().phase() != &Phase::Asking
            || s.state().turn() != 1
            || s.state().steps() != 0
            || !s.journal().attempts.is_empty()
            || !matches!(s.entries().last().map(|e|&e.command.input.event),Some(Event::Tools{calls,superseded:false}) if calls.len()==1)
            || s.entries().iter().any(|e| {
                matches!(
                    e.command.input.event,
                    Event::Constraint { .. } | Event::Judgment { .. }
                )
            })
        {
            return Err("cannot reattach");
        }
        Ok(())})?;
        Ok(Self {
            run,
            store: Some(store),
        })
    }
    pub fn open_reply(&self, handle: u64, restored: bool) -> Result<Reply> {
        let s = self.run.shell();
        let mut reply = Self::view(s, handle, vec![], false);
        if restored {
            let Some(Event::Tools { calls, .. }) =
                s.entries().last().map(|e| &e.command.input.event)
            else {
                return Err("missing context");
            };
            reply.restored = Some(
                serde_json::json!({"goal":s.state().initial().goal,"call":calls[0],"pending":s.pending()}),
            );
        }
        Ok(reply)
    }
    pub fn command(&mut self, handle: u64, command: HostCommand) -> Result<Reply> {
        if let Some(store) = &mut self.store {
            store.update(&mut self.run, |shell| Self::apply(shell, handle, command))
        } else {
            Self::apply(self.run.memory_writer()?, handle, command)
        }
    }
    fn apply(shell: &mut Shell, handle: u64, command: HostCommand) -> Result<Reply> {
        let mut effects = vec![];
        let mut duplicate = false;
        match command {
            HostCommand::Fact {
                id,
                parent,
                attempt,
                elapsed_ms,
                event,
            } => {
                let event: Event = serde_json::from_value(event).map_err(|_| "invalid fact")?;
                // Online feedback is disabled. Only the isolated evaluation harness submits judgments.
                if matches!(event, Event::Judgment { .. }) {
                    return Err("feedback disabled");
                }
                let result = shell.submit(Command {
                    id,
                    parent,
                    attempt,
                    input: Input { elapsed_ms, event },
                })?;
                effects = result
                    .effects
                    .iter()
                    .map(serde_json::to_value)
                    .collect::<serde_json::Result<_>>()
                    .map_err(|_| "encoding")?;
                duplicate = result.duplicate;
            }
            HostCommand::Claim { revision } => shell.claim(revision)?,
            HostCommand::Dispatch { revision } => shell.dispatch(revision)?,
            HostCommand::Block { id } => shell.block(id)?,
            HostCommand::Release { id } => shell.release(&id)?,
            HostCommand::Revoke => shell.revoke(),
            HostCommand::View => {}
        }
        Ok(Self::view(shell, handle, effects, duplicate))
    }
    fn view(shell: &Shell, handle: u64, effects: Vec<serde_json::Value>, duplicate: bool) -> Reply {
        let s = shell.state();
        Reply {
            restored: None,
            handle,
            revision: s.revision(),
            phase: s.phase().clone(),
            steps: s.steps(),
            millis: s.remaining_ms(),
            duplicate,
            effects,
            unsafe_to_repeat: shell.journal().unsafe_to_repeat(),
        }
    }
}
