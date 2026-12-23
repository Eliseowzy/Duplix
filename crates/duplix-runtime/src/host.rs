use duplix_protocol::{HostCommand, Reply};
use duplix_shell::{Command, Event, Input, Result, Shell};
use duplix_types::Initial;

use crate::storage::{Mode, Run, Store};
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
        let s = shell.state();
        Ok(Reply {
            handle,
            revision: s.revision(),
            phase: s.phase().clone(),
            steps: s.steps(),
            millis: s.remaining_ms(),
            duplicate,
            effects,
            unsafe_to_repeat: shell.journal().unsafe_to_repeat(),
        })
    }
}
