//! Exhaustive mapping from Duplix Core types to Execution Model v0.1 vocabulary.
//! Adding a new variant to Phase, Event, Effect or Outcome will fail to compile here.
#![deny(clippy::wildcard_enum_match_arm)]

use crate::spec::{EffectClass, SpecPhase};
use duplix_core::{Effect, Event, Outcome, State};
use duplix_types::Phase;

/// Map an implementation Phase (and terminal Outcome when applicable) to SpecPhase.
pub fn spec_phase(phase: &Phase, outcome: Option<&Outcome>) -> SpecPhase {
    match phase {
        Phase::Ready => SpecPhase::Created,
        Phase::Model | Phase::Preparing | Phase::Executing | Phase::Reading | Phase::Observing => {
            SpecPhase::Running
        }
        Phase::Asking => SpecPhase::WaitingInput,
        Phase::Confirming => SpecPhase::WaitingApproval,
        Phase::Verifying => SpecPhase::Reconciling,
        Phase::Cleaning => SpecPhase::Stopping,
        Phase::Terminal => match outcome {
            Some(Outcome::Answer { .. } | Outcome::Finished { .. }) => SpecPhase::Completed,
            Some(Outcome::Cancelled) => SpecPhase::Cancelled,
            Some(Outcome::Limit | Outcome::Failed { .. }) => SpecPhase::Failed,
            None => SpecPhase::Failed,
        },
    }
}

/// Extract SpecPhase from a Core State and the effects produced by the transition into it.
pub fn state_spec_phase(state: &State, effects: &[Effect]) -> SpecPhase {
    let outcome_from_effects = effects.iter().rev().find_map(|e| match e {
        Effect::Complete { outcome } => Some(outcome.clone()),
        Effect::Model { .. }
        | Effect::Refresh { .. }
        | Effect::Read { .. }
        | Effect::Joined { .. }
        | Effect::Prepare { .. }
        | Effect::Ask { .. }
        | Effect::Confirm { .. }
        | Effect::Execute { .. }
        | Effect::Record { .. }
        | Effect::Observe { .. }
        | Effect::Reply { .. }
        | Effect::Verify { .. }
        | Effect::Cleanup => None,
    });
    let outcome = outcome_from_effects.or_else(|| {
        if state.phase() == &Phase::Terminal {
            serde_json::to_value(state)
                .ok()
                .and_then(|v| v.get("outcome").cloned())
                .and_then(|v| serde_json::from_value::<Option<Outcome>>(v).ok())
                .flatten()
        } else {
            None
        }
    });
    spec_phase(state.phase(), outcome.as_ref())
}

/// Classify an Effect as Business or Closing (§3.2).
pub fn effect_class(effect: &Effect) -> EffectClass {
    match effect {
        Effect::Model { .. }
        | Effect::Refresh { .. }
        | Effect::Read { .. }
        | Effect::Joined { .. }
        | Effect::Prepare { .. }
        | Effect::Ask { .. }
        | Effect::Confirm { .. }
        | Effect::Execute { .. }
        | Effect::Observe { .. }
        | Effect::Reply { .. } => EffectClass::Business,
        Effect::Record { .. }
        | Effect::Verify { .. }
        | Effect::Cleanup
        | Effect::Complete { .. } => EffectClass::Closing,
    }
}

/// Canonical kind name for an Effect.
pub fn effect_kind(effect: &Effect) -> &'static str {
    match effect {
        Effect::Model { .. } => "model",
        Effect::Refresh { .. } => "refresh",
        Effect::Read { .. } => "read",
        Effect::Joined { .. } => "joined",
        Effect::Prepare { .. } => "prepare",
        Effect::Ask { .. } => "ask",
        Effect::Confirm { .. } => "confirm",
        Effect::Execute { .. } => "execute",
        Effect::Record { .. } => "record",
        Effect::Observe { .. } => "observe",
        Effect::Reply { .. } => "reply",
        Effect::Verify { .. } => "verify",
        Effect::Cleanup => "cleanup",
        Effect::Complete { .. } => "complete",
    }
}

/// Canonical kind name for an Event.
pub fn event_kind(event: &Event) -> &'static str {
    match event {
        Event::Start => "start",
        Event::Recheck => "recheck",
        Event::Reconnect => "reconnect",
        Event::End { .. } => "end",
        Event::Tools { .. } => "tools",
        Event::Reads { .. } => "reads",
        Event::ReadResult { .. } => "read_result",
        Event::Reviewed { .. } => "reviewed",
        Event::Decision { approved: true } => "decision_approve",
        Event::Decision { approved: false } => "decision_deny",
        Event::Result { .. } => "result",
        Event::Observed { .. } => "observed",
        Event::Verified { confirmed: true } => "verified_confirm",
        Event::Verified { confirmed: false } => "verified_deny",
        Event::RetryModel { .. } => "retry_model",
        Event::Constraint { .. } => "constraint",
        Event::Judgment { .. } => "judgment",
        Event::Cancel => "cancel",
        Event::Cleaned => "cleaned",
    }
}

/// Whether an Event is gated by active input blocks or revoked authorization (§4.3, §5).
pub fn gated(event: &Event) -> bool {
    match event {
        Event::Decision { approved: true }
        | Event::Reviewed { .. }
        | Event::Verified { confirmed: true }
        | Event::Tools { .. }
        | Event::Reads { .. }
        | Event::End { .. }
        | Event::Reconnect
        | Event::RetryModel { .. } => true,
        Event::Start
        | Event::Recheck
        | Event::ReadResult { .. }
        | Event::Decision { approved: false }
        | Event::Result { .. }
        | Event::Observed { .. }
        | Event::Verified { confirmed: false }
        | Event::Constraint { .. }
        | Event::Judgment { .. }
        | Event::Cancel
        | Event::Cleaned => false,
    }
}

/// Extract whether an Effect list ends with Execute and whether it was reviewed.
pub fn execute_reviewed(effects: &[Effect]) -> Option<bool> {
    effects.iter().rev().find_map(|e| match e {
        Effect::Execute { reviewed, .. } => Some(*reviewed),
        Effect::Model { .. }
        | Effect::Refresh { .. }
        | Effect::Read { .. }
        | Effect::Joined { .. }
        | Effect::Prepare { .. }
        | Effect::Ask { .. }
        | Effect::Confirm { .. }
        | Effect::Record { .. }
        | Effect::Observe { .. }
        | Effect::Reply { .. }
        | Effect::Verify { .. }
        | Effect::Cleanup
        | Effect::Complete { .. } => None,
    })
}
