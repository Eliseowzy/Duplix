//! Instrumented wrapper around duplix_shell::Shell that feeds Facts into Monitor.

use crate::adapter::{
    effect_class, effect_kind, event_kind, execute_reviewed, gated, state_spec_phase,
};
use crate::monitor::{EffectTag, Fact, Monitor};
use crate::spec::Violation;
use duplix_core::{Effect, Event, State, step};
use duplix_shell::{Candidate, Command, Commit, Result as ShellResult, Shell, Status};
use duplix_types::{Impact, Initial};

#[derive(Clone, Debug)]
pub struct Recorded {
    shell: Shell,
    monitor: Monitor,
    facts: Vec<Fact>,
}

impl Recorded {
    pub fn new(initial: Initial) -> Result<Self, String> {
        let task = initial.task.clone();
        let run = initial.run.clone();
        let shell = Shell::new(initial).map_err(|e| e.to_string())?;
        let mut monitor = Monitor::new();
        let created = Fact::Created { task, run };
        monitor.observe(&created).map_err(|v| v.to_string())?;
        Ok(Self {
            shell,
            monitor,
            facts: vec![created],
        })
    }

    pub fn shell(&self) -> &Shell {
        &self.shell
    }

    pub fn monitor(&self) -> &Monitor {
        &self.monitor
    }

    pub fn facts(&self) -> &[Fact] {
        &self.facts
    }

    fn record(&mut self, fact: Fact) -> Result<(), Violation> {
        self.monitor.observe(&fact)?;
        self.facts.push(fact);
        Ok(())
    }

    pub fn submit(&mut self, command: Command) -> Result<ShellResult<Commit>, Violation> {
        let parent = command.parent;
        let input_kind = event_kind(&command.input.event).to_string();
        let is_gated = gated(&command.input.event);
        let accepted_attempt = command.attempt;
        let reported_impact = extract_impact(&command.input.event);
        match self.shell.submit(command) {
            Ok(commit) => {
                let fact = build_commit_fact(
                    &self.shell,
                    parent,
                    &commit,
                    input_kind,
                    is_gated,
                    accepted_attempt,
                    reported_impact,
                );
                self.record(fact)?;
                Ok(Ok(commit))
            }
            Err(reason) => {
                self.record(Fact::Rejected {
                    parent,
                    reason: reason.to_string(),
                })?;
                Ok(Err(reason))
            }
        }
    }

    pub fn prepare_then_commit<F>(
        &mut self,
        command: Command,
        mutate: F,
    ) -> Result<ShellResult<Commit>, Violation>
    where
        F: FnOnce(&mut Self) -> Result<(), Violation>,
    {
        let parent = command.parent;
        let input_kind = event_kind(&command.input.event).to_string();
        let is_gated = gated(&command.input.event);
        let accepted_attempt = command.attempt;
        let reported_impact = extract_impact(&command.input.event);
        let candidate: Candidate = match self.shell.prepare(command) {
            Ok(c) => c,
            Err(reason) => {
                self.record(Fact::Rejected {
                    parent,
                    reason: reason.to_string(),
                })?;
                return Ok(Err(reason));
            }
        };
        mutate(self)?;
        match self.shell.commit(candidate) {
            Ok(commit) => {
                let fact = build_commit_fact(
                    &self.shell,
                    parent,
                    &commit,
                    input_kind,
                    is_gated,
                    accepted_attempt,
                    reported_impact,
                );
                self.record(fact)?;
                Ok(Ok(commit))
            }
            Err(reason) => {
                self.record(Fact::Rejected {
                    parent,
                    reason: reason.to_string(),
                })?;
                Ok(Err(reason))
            }
        }
    }

    pub fn claim(&mut self, revision: u64) -> Result<ShellResult<()>, Violation> {
        let res = self.shell.claim(revision);
        match res {
            Ok(()) => {
                let epoch = self.shell.epoch();
                self.record(Fact::Claim {
                    attempt: revision,
                    epoch,
                })?;
                Ok(Ok(()))
            }
            Err(reason) => {
                self.record(Fact::Rejected {
                    parent: self.shell.state().revision(),
                    reason: reason.to_string(),
                })?;
                Ok(Err(reason))
            }
        }
    }

    pub fn dispatch(&mut self, revision: u64) -> Result<ShellResult<()>, Violation> {
        let res = self.shell.dispatch(revision);
        match res {
            Ok(()) => {
                let epoch = self.shell.epoch();
                self.record(Fact::Dispatch {
                    attempt: revision,
                    epoch,
                })?;
                // Simulated executor starts the attempt once dispatch succeeds.
                self.record(Fact::Start { attempt: revision })?;
                Ok(Ok(()))
            }
            Err(reason) => {
                self.record(Fact::Rejected {
                    parent: self.shell.state().revision(),
                    reason: reason.to_string(),
                })?;
                Ok(Err(reason))
            }
        }
    }

    pub fn revoke(&mut self) -> Result<(), Violation> {
        self.shell.revoke();
        self.record(Fact::Revoke)
    }

    pub fn block(&mut self, id: String) -> Result<ShellResult<()>, Violation> {
        match self.shell.block(id.clone()) {
            Ok(()) => {
                self.record(Fact::Block { id })?;
                Ok(Ok(()))
            }
            Err(reason) => {
                self.record(Fact::Rejected {
                    parent: self.shell.state().revision(),
                    reason: reason.to_string(),
                })?;
                Ok(Err(reason))
            }
        }
    }

    pub fn release(&mut self, id: &str) -> Result<ShellResult<()>, Violation> {
        match self.shell.release(id) {
            Ok(()) => {
                self.record(Fact::Release { id: id.to_string() })?;
                Ok(Ok(()))
            }
            Err(reason) => {
                self.record(Fact::Rejected {
                    parent: self.shell.state().revision(),
                    reason: reason.to_string(),
                })?;
                Ok(Err(reason))
            }
        }
    }

    pub fn settle_late(
        &mut self,
        revision: u64,
        impact: Impact,
    ) -> Result<ShellResult<()>, Violation> {
        match self.shell.settle_late(revision, impact.clone()) {
            Ok(()) => {
                self.record(Fact::Settle {
                    attempt: revision,
                    known: impact.known,
                    uncertain: impact.uncertain,
                    remaining: impact.remaining,
                })?;
                Ok(Ok(()))
            }
            Err(reason) => {
                self.record(Fact::Rejected {
                    parent: self.shell.state().revision(),
                    reason: reason.to_string(),
                })?;
                Ok(Err(reason))
            }
        }
    }

    pub fn pending(&mut self) -> Result<Vec<Effect>, Violation> {
        let effects = self.shell.pending();
        for effect in &effects {
            let effect_json = serde_json::to_string(effect).expect("effect serializable");
            self.record(Fact::Issued { effect_json })?;
        }
        Ok(effects)
    }
}

fn tag_effects(effects: &[Effect]) -> Vec<EffectTag> {
    effects
        .iter()
        .map(|e| EffectTag {
            class: effect_class(e),
            kind: effect_kind(e).to_string(),
            json: serde_json::to_string(e).expect("effect serializable"),
        })
        .collect()
}

fn extract_impact(event: &Event) -> Option<(u32, u32, u32)> {
    if let Event::Result {
        impact: Some(i), ..
    } = event
    {
        Some((i.known, i.uncertain, i.remaining))
    } else {
        None
    }
}

fn build_commit_fact(
    shell: &Shell,
    parent: u64,
    commit: &Commit,
    input_kind: String,
    is_gated: bool,
    accepted_attempt: Option<u64>,
    reported_impact: Option<(u32, u32, u32)>,
) -> Fact {
    Fact::Commit {
        run: shell.state().initial().run.clone(),
        parent,
        revision: commit.revision,
        input_kind,
        gated: is_gated,
        phase: state_spec_phase(shell.state(), &commit.effects),
        effects: tag_effects(&commit.effects),
        duplicate: commit.duplicate,
        accepted_attempt: if commit.duplicate {
            None
        } else {
            accepted_attempt
        },
        execute_reviewed: if commit.duplicate {
            None
        } else {
            execute_reviewed(&commit.effects)
        },
        reported_impact: if commit.duplicate {
            None
        } else {
            reported_impact
        },
    }
}

/// Reconstruct Commit/Claim/Dispatch/Start facts from a persisted Shell for post-hoc checking.
pub fn facts_from_shell(shell: &Shell) -> Result<Vec<Fact>, &'static str> {
    let initial = shell.state().initial().clone();
    let mut state = State::new(initial.clone())?;
    let mut facts = vec![Fact::Created {
        task: initial.task.clone(),
        run: initial.run.clone(),
    }];
    let journal = shell.journal();

    for entry in shell.entries() {
        let transition = step(&state, entry.command.input.clone());
        let revision = transition.next_state.revision();
        let phase = state_spec_phase(&transition.next_state, &entry.effects);
        facts.push(Fact::Commit {
            run: initial.run.clone(),
            parent: entry.command.parent,
            revision,
            input_kind: event_kind(&entry.command.input.event).to_string(),
            gated: gated(&entry.command.input.event),
            phase,
            effects: tag_effects(&entry.effects),
            duplicate: false,
            accepted_attempt: entry.command.attempt,
            execute_reviewed: execute_reviewed(&entry.effects),
            reported_impact: extract_impact(&entry.command.input.event),
        });
        if let Some(attempt) = journal.attempts.get(&revision) {
            facts.push(Fact::Claim {
                attempt: revision,
                epoch: 1,
            });
            if !matches!(attempt.status, Status::Claimed) {
                facts.push(Fact::Dispatch {
                    attempt: revision,
                    epoch: 1,
                });
                facts.push(Fact::Start { attempt: revision });
            }
        }
        state = transition.next_state;
    }

    Ok(facts)
}
