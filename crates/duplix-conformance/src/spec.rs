//! Executable vocabulary from spec/02-agent-execution-model.md v0.1.

use serde::{Deserialize, Serialize};
use std::fmt;

/// Run lifecycle phases defined in §4.1.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SpecPhase {
    Created,
    Running,
    WaitingConsent,
    WaitingInput,
    WaitingApproval,
    Paused,
    Reconciling,
    Stopping,
    Completed,
    Failed,
    Cancelled,
}

impl SpecPhase {
    pub const fn is_terminal(self) -> bool {
        matches!(self, Self::Completed | Self::Failed | Self::Cancelled)
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Created => "created",
            Self::Running => "running",
            Self::WaitingConsent => "waiting_consent",
            Self::WaitingInput => "waiting_input",
            Self::WaitingApproval => "waiting_approval",
            Self::Paused => "paused",
            Self::Reconciling => "reconciling",
            Self::Stopping => "stopping",
            Self::Completed => "completed",
            Self::Failed => "failed",
            Self::Cancelled => "cancelled",
        }
    }
}

/// Allowed phase transitions from §4.1.
pub const fn allowed(from: SpecPhase, to: SpecPhase) -> bool {
    use SpecPhase::*;
    if from.is_terminal() {
        return false;
    }
    if matches!(
        (from, to),
        (Created, Created)
            | (Running, Running)
            | (WaitingConsent, WaitingConsent)
            | (WaitingInput, WaitingInput)
            | (WaitingApproval, WaitingApproval)
            | (Paused, Paused)
            | (Reconciling, Reconciling)
            | (Stopping, Stopping)
    ) {
        return true;
    }
    if matches!(to, Stopping) {
        return true;
    }
    match from {
        Created => matches!(to, Running | WaitingConsent),
        Running => matches!(
            to,
            WaitingInput | WaitingConsent | WaitingApproval | Paused | Reconciling
        ),
        WaitingConsent => matches!(to, Running),
        WaitingInput => matches!(to, Running | Paused),
        WaitingApproval => matches!(to, Running | Paused),
        Paused => matches!(to, Running),
        Reconciling => matches!(to, Running),
        Stopping => to.is_terminal(),
        Completed | Failed | Cancelled => false,
    }
}

/// Business vs closing effects defined in §3.2.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EffectClass {
    Business,
    Closing,
}

/// A conformance violation against a specific invariant or phase rule.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Violation {
    pub inv: &'static str,
    pub detail: String,
}

impl Violation {
    pub fn new(inv: &'static str, detail: impl Into<String>) -> Self {
        Self {
            inv,
            detail: detail.into(),
        }
    }
}

impl fmt::Display for Violation {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "[{}] {}", self.inv, self.detail)
    }
}
