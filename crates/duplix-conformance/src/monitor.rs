//! Incremental runtime monitor checking Execution Model v0.1 invariants over Fact histories.

use crate::spec::{EffectClass, SpecPhase, Violation, allowed};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct EffectTag {
    pub class: EffectClass,
    pub kind: String,
    pub json: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum Fact {
    Created {
        task: String,
        run: String,
    },
    Commit {
        run: String,
        parent: u64,
        revision: u64,
        input_kind: String,
        gated: bool,
        phase: SpecPhase,
        effects: Vec<EffectTag>,
        duplicate: bool,
        accepted_attempt: Option<u64>,
        execute_reviewed: Option<bool>,
        reported_impact: Option<(u32, u32, u32)>,
    },
    Rejected {
        parent: u64,
        reason: String,
    },
    Claim {
        attempt: u64,
        epoch: u64,
    },
    Dispatch {
        attempt: u64,
        epoch: u64,
    },
    Start {
        attempt: u64,
    },
    Issued {
        effect_json: String,
    },
    Revoke,
    Block {
        id: String,
    },
    Release {
        id: String,
    },
    Settle {
        attempt: u64,
        known: u32,
        uncertain: u32,
        remaining: u32,
    },
}

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
struct RunTrack {
    revision: u64,
    phase: SpecPhase,
    reads_open: bool,
    joined_since_reads: u32,
    last_ended_with_execute: bool,
}

impl Default for RunTrack {
    fn default() -> Self {
        Self {
            revision: 0,
            phase: SpecPhase::Created,
            reads_open: false,
            joined_since_reads: 0,
            last_ended_with_execute: false,
        }
    }
}

/// Minimal state-machine monitor checking protocol invariants incrementally.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Monitor {
    auth_gen: u64,
    revoked: bool,
    blocks: BTreeSet<String>,
    active_run_by_task: BTreeMap<String, String>,
    run_task: BTreeMap<String, String>,
    runs: BTreeMap<String, RunTrack>,
    current_run: Option<String>,
    claimed: BTreeMap<u64, u64>,
    dispatched: BTreeSet<u64>,
    started: BTreeSet<u64>,
    accepted_attempts: BTreeSet<u64>,
    reviewed_attempts: BTreeMap<u64, u64>,
    committed_effects: BTreeSet<String>,
    impacts: BTreeMap<u64, (u32, u32, u32)>,
}

impl Default for Monitor {
    fn default() -> Self {
        Self {
            auth_gen: 1,
            revoked: false,
            blocks: BTreeSet::new(),
            active_run_by_task: BTreeMap::new(),
            run_task: BTreeMap::new(),
            runs: BTreeMap::new(),
            current_run: None,
            claimed: BTreeMap::new(),
            dispatched: BTreeSet::new(),
            started: BTreeSet::new(),
            accepted_attempts: BTreeSet::new(),
            reviewed_attempts: BTreeMap::new(),
            committed_effects: BTreeSet::new(),
            impacts: BTreeMap::new(),
        }
    }
}

impl Monitor {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn observe(&mut self, fact: &Fact) -> Result<(), Violation> {
        match fact {
            Fact::Created { task, run } => {
                if let Some(existing) = self.active_run_by_task.get(task)
                    && existing != run
                {
                    return Err(Violation::new(
                        "INV-012",
                        format!(
                            "task {task} already has active run {existing}, cannot create {run}"
                        ),
                    ));
                }
                self.active_run_by_task.insert(task.clone(), run.clone());
                self.run_task.insert(run.clone(), task.clone());
                self.runs.entry(run.clone()).or_default();
                self.current_run = Some(run.clone());
                Ok(())
            }
            Fact::Commit {
                run,
                parent,
                revision,
                input_kind,
                gated,
                phase,
                effects,
                duplicate,
                accepted_attempt,
                execute_reviewed,
                reported_impact,
            } => {
                self.current_run = Some(run.clone());
                if *duplicate {
                    if !effects.is_empty() {
                        return Err(Violation::new(
                            "INV-008",
                            format!("duplicate commit at revision {revision} emitted effects"),
                        ));
                    }
                    let track = self.runs.entry(run.clone()).or_default();
                    if *revision == 0 || *revision > track.revision {
                        return Err(Violation::new(
                            "INV-002",
                            format!(
                                "duplicate commit revision {revision} out of range (current {})",
                                track.revision
                            ),
                        ));
                    }
                    return Ok(());
                }

                // INV-016 / INV-019: revoked or blocked must not commit gated inputs.
                if *gated {
                    if self.revoked {
                        return Err(Violation::new(
                            "INV-016",
                            format!("committed gated input {input_kind} while revoked"),
                        ));
                    }
                    if !self.blocks.is_empty() {
                        return Err(Violation::new(
                            "INV-019",
                            format!("committed gated input {input_kind} while blocked"),
                        ));
                    }
                }

                let track = self.runs.entry(run.clone()).or_default();
                let prev_phase = track.phase;

                // INV-003: terminal phase is irreversible.
                if prev_phase.is_terminal() {
                    return Err(Violation::new(
                        "INV-003",
                        format!("non-duplicate commit after terminal phase {prev_phase:?}"),
                    ));
                }

                // INV-002: single linear revision chain.
                if *parent != track.revision || *revision != parent + 1 {
                    return Err(Violation::new(
                        "INV-002",
                        format!(
                            "non-linear commit: expected parent {} -> {}, got {parent} -> {revision}",
                            track.revision,
                            track.revision + 1
                        ),
                    ));
                }

                // PHASE: allowed transition table (§4.1).
                if !allowed(prev_phase, *phase) {
                    return Err(Violation::new(
                        "PHASE",
                        format!("forbidden phase transition {prev_phase:?} -> {phase:?}"),
                    ));
                }

                // INV-007: no business effects once entering/in Stopping, Reconciling, or Terminal.
                if (matches!(*phase, SpecPhase::Stopping | SpecPhase::Reconciling)
                    || phase.is_terminal()
                    || matches!(prev_phase, SpecPhase::Stopping | SpecPhase::Reconciling))
                    && let Some(bad) = effects.iter().find(|e| e.class == EffectClass::Business)
                {
                    return Err(Violation::new(
                        "INV-007",
                        format!(
                            "business effect {} emitted across {prev_phase:?} -> {phase:?}",
                            bad.kind
                        ),
                    ));
                }

                // INV-008: accepted receipt must reference a dispatched attempt at most once.
                if let Some(a) = *accepted_attempt {
                    if !self.dispatched.contains(&a) {
                        return Err(Violation::new(
                            "INV-008",
                            format!("accepted receipt for undispatched attempt {a}"),
                        ));
                    }
                    if !self.accepted_attempts.insert(a) {
                        return Err(Violation::new(
                            "INV-008",
                            format!("attempt {a} receipt accepted more than once"),
                        ));
                    }
                    if let Some(imp) = *reported_impact {
                        self.impacts.insert(a, imp);
                    }
                }

                // INV-013: batch boundary (no Execute/Prepare after Ask/Confirm) & single join.
                let mut saw_barrier = false;
                for e in effects {
                    if saw_barrier && matches!(e.kind.as_str(), "execute" | "prepare") {
                        return Err(Violation::new(
                            "INV-013",
                            format!("effect {} appeared after ask/confirm in same batch", e.kind),
                        ));
                    }
                    if matches!(e.kind.as_str(), "ask" | "confirm") {
                        saw_barrier = true;
                    }
                    if e.kind == "joined" {
                        if !track.reads_open || track.joined_since_reads > 0 {
                            return Err(Violation::new(
                                "INV-013",
                                "duplicate or unexpected joined effect for reads batch",
                            ));
                        }
                        track.joined_since_reads += 1;
                    }
                }
                if input_kind == "reads" && effects.iter().any(|e| e.kind == "read") {
                    track.reads_open = true;
                    track.joined_since_reads = 0;
                } else if effects.iter().any(|e| e.kind == "model") && track.joined_since_reads > 0
                {
                    track.reads_open = false;
                    track.joined_since_reads = 0;
                }

                // INV-004: reviewed Execute must be authorized by Decision{approved:true}.
                if *execute_reviewed == Some(true) {
                    if input_kind != "decision_approve" {
                        return Err(Violation::new(
                            "INV-004",
                            format!(
                                "reviewed Execute emitted by {input_kind} instead of decision_approve"
                            ),
                        ));
                    }
                    self.reviewed_attempts.insert(*revision, self.auth_gen);
                }

                // Commit state updates.
                for e in effects {
                    self.committed_effects.insert(e.json.clone());
                }
                track.revision = *revision;
                track.phase = *phase;
                track.last_ended_with_execute = effects.last().is_some_and(|e| e.kind == "execute");

                if phase.is_terminal()
                    && let Some(task) = self.run_task.get(run)
                    && self.active_run_by_task.get(task) == Some(run)
                {
                    self.active_run_by_task.remove(task);
                }
                Ok(())
            }
            Fact::Rejected { .. } => Ok(()),
            Fact::Claim { attempt, epoch: _ } => {
                if self.revoked {
                    return Err(Violation::new("INV-016", "claim while revoked"));
                }
                if !self.blocks.is_empty() {
                    return Err(Violation::new("INV-019", "claim while blocked"));
                }
                if let Some(track) = self.current_track()
                    && (track.phase == SpecPhase::Stopping || track.phase.is_terminal())
                {
                    return Err(Violation::new(
                        "INV-007",
                        format!("claim during {:?}", track.phase),
                    ));
                }
                if self.claimed.contains_key(attempt) {
                    return Err(Violation::new(
                        "INV-017",
                        format!("attempt {attempt} claimed more than once"),
                    ));
                }
                self.claimed.insert(*attempt, self.auth_gen);
                Ok(())
            }
            Fact::Dispatch { attempt, epoch: _ } => {
                if self.revoked {
                    return Err(Violation::new("INV-016", "dispatch while revoked"));
                }
                if !self.blocks.is_empty() {
                    return Err(Violation::new("INV-019", "dispatch while blocked"));
                }
                if let Some(track) = self.current_track() {
                    if track.phase == SpecPhase::Stopping || track.phase.is_terminal() {
                        return Err(Violation::new(
                            "INV-007",
                            format!("dispatch during {:?}", track.phase),
                        ));
                    }
                    // INV-011: dispatch must correspond to latest committed Execute.
                    if track.revision != *attempt || !track.last_ended_with_execute {
                        return Err(Violation::new(
                            "INV-011",
                            format!(
                                "dispatch attempt {attempt} does not match latest committed Execute (rev {})",
                                track.revision
                            ),
                        ));
                    }
                } else {
                    return Err(Violation::new(
                        "INV-011",
                        format!("dispatch attempt {attempt} without committed Execute"),
                    ));
                }

                let is_reviewed = self.reviewed_attempts.contains_key(attempt);

                // INV-009 / INV-017: at-most-once dispatch.
                if self.dispatched.contains(attempt) {
                    let inv = if is_reviewed { "INV-009" } else { "INV-017" };
                    return Err(Violation::new(
                        inv,
                        format!("attempt {attempt} dispatched more than once"),
                    ));
                }

                // INV-017: dispatch requires prior claim.
                let Some(&claimed_auth_gen) = self.claimed.get(attempt) else {
                    return Err(Violation::new(
                        "INV-017",
                        format!("dispatch attempt {attempt} without prior claim"),
                    ));
                };

                // INV-004: for reviewed attempts, no Revoke between approval and dispatch.
                if let Some(&approved_auth_gen) = self.reviewed_attempts.get(attempt)
                    && approved_auth_gen != self.auth_gen
                {
                    return Err(Violation::new(
                        "INV-004",
                        format!(
                            "reviewed attempt {attempt} dispatched after authorization revoked ({approved_auth_gen} -> {})",
                            self.auth_gen
                        ),
                    ));
                }

                // INV-009: no Revoke between Claim and Dispatch.
                if claimed_auth_gen != self.auth_gen {
                    return Err(Violation::new(
                        "INV-009",
                        format!(
                            "dispatch after authorization revoked since claim for attempt {attempt}"
                        ),
                    ));
                }

                self.dispatched.insert(*attempt);
                Ok(())
            }
            Fact::Start { attempt } => {
                if let Some(track) = self.current_track()
                    && (track.phase == SpecPhase::Stopping || track.phase.is_terminal())
                {
                    return Err(Violation::new(
                        "INV-007",
                        format!("start during {:?}", track.phase),
                    ));
                }
                if !self.dispatched.contains(attempt) {
                    return Err(Violation::new(
                        "INV-017",
                        format!("start attempt {attempt} without prior dispatch"),
                    ));
                }
                if !self.started.insert(*attempt) {
                    return Err(Violation::new(
                        "INV-017",
                        format!("attempt {attempt} started more than once"),
                    ));
                }
                Ok(())
            }
            Fact::Issued { effect_json } => {
                if !self.committed_effects.contains(effect_json) {
                    return Err(Violation::new(
                        "INV-011",
                        format!("issued uncommitted effect: {effect_json}"),
                    ));
                }
                Ok(())
            }
            Fact::Revoke => {
                self.revoked = true;
                self.auth_gen += 1;
                Ok(())
            }
            Fact::Block { id } => {
                self.blocks.insert(id.clone());
                Ok(())
            }
            Fact::Release { id } => {
                if !self.blocks.remove(id) {
                    return Err(Violation::new(
                        "INV-019",
                        format!("released unknown block {id}"),
                    ));
                }
                Ok(())
            }
            Fact::Settle {
                attempt,
                known,
                uncertain,
                remaining,
            } => {
                if let Some(&(old_k, old_u, old_r)) = self.impacts.get(attempt) {
                    let old_total = u64::from(old_k) + u64::from(old_u) + u64::from(old_r);
                    let new_total =
                        u64::from(*known) + u64::from(*uncertain) + u64::from(*remaining);
                    if *known < old_k || new_total != old_total {
                        return Err(Violation::new(
                            "INV-018",
                            format!(
                                "invalid settle for attempt {attempt}: ({old_k},{old_u},{old_r}) -> ({known},{uncertain},{remaining})"
                            ),
                        ));
                    }
                }
                self.impacts
                    .insert(*attempt, (*known, *uncertain, *remaining));
                Ok(())
            }
        }
    }

    fn current_track(&self) -> Option<&RunTrack> {
        self.current_run.as_ref().and_then(|run| self.runs.get(run))
    }

    /// Fold a full history of Facts and return all observed Violations.
    pub fn check(history: &[Fact]) -> Vec<Violation> {
        let mut monitor = Self::new();
        let mut violations = Vec::new();
        for fact in history {
            if let Err(v) = monitor.observe(fact) {
                violations.push(v);
            }
        }
        violations
    }
}
