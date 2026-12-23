//! Allocation-free policies used by the audio and event callbacks.
#[repr(C)]
#[derive(Default, Clone, Copy)]
pub struct Voice {
    pub voiced: f64,
    pub quiet: f64,
    pub state: u8,
}
impl Voice {
    pub fn feed(&mut self, level: f64, seconds: f64) {
        if self.state == 2 {
            return;
        }
        if level >= 0.018 {
            self.quiet = 0.;
            self.voiced += seconds;
            if self.voiced >= 0.14 {
                self.state = 1
            }
        } else {
            self.quiet += seconds;
            if self.state == 0 && self.quiet > 0.08 {
                self.voiced = 0.
            }
            if self.state == 1 && self.quiet >= 0.85 {
                self.state = 2
            }
        }
    }
}

#[repr(u8)]
#[derive(PartialEq, Debug)]
pub enum Conflict {
    Allow = 0,
    Defer = 1,
    Interrupt = 2,
}

// Numeric values correspond to UserActivity and InputScope in the Swift adapter.
pub fn conflict(activity: u8, scope: u8) -> Conflict {
    const POINTER: u8 = 0;
    const BUTTON: u8 = 1;
    const KEYBOARD: u8 = 2;
    const DRAWING: u8 = 3;
    const PASSIVE: u8 = 4;
    match (activity, scope) {
        (_, DRAWING) => Conflict::Allow,
        (0, BUTTON) => Conflict::Defer,
        (0, POINTER | KEYBOARD | PASSIVE) | (1, PASSIVE) => Conflict::Allow,
        _ => Conflict::Interrupt,
    }
}
