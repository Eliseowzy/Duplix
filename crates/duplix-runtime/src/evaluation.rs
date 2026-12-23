//! Offline rule evaluations for configuration verification only. Persist the
//! decision facts, never the screenshots or raw model responses.
use duplix_shell::Result;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Request {
    pub binding: String,
    pub evidence: String,
    pub threshold: u32,
    pub required: Vec<String>,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub enum Verdict {
    Pending,
    Cancelled,
    Missing,
    Pass(u32),
    Fail(u32),
}
#[derive(Clone, Debug, Serialize, Deserialize)]
struct Report {
    request: Request,
    verdict: Verdict,
    withdrawn: bool,
}
#[derive(Default, Serialize, Deserialize)]
pub struct Evaluation {
    reports: BTreeMap<String, Report>,
}
impl Evaluation {
    pub fn accept(&mut self, id: &str, request: Request, retention_allowed: bool) -> Result<()> {
        if !retention_allowed
            || id.is_empty()
            || request.binding.is_empty()
            || request.evidence.is_empty()
        {
            return Err("unauthorized evaluation");
        }
        if let Some(r) = self.reports.get(id) {
            return if r.request == request {
                Ok(())
            } else {
                Err("evaluation conflict")
            };
        }
        // Dependencies must predate the request, so a withdrawal cannot be hidden by a cycle.
        for dependency in &request.required {
            if !self.valid(dependency, &request.binding) {
                return Err("invalid component");
            }
        }
        self.reports.insert(
            id.into(),
            Report {
                request,
                verdict: Verdict::Pending,
                withdrawn: false,
            },
        );
        Ok(())
    }
    pub fn publish(&mut self, id: &str, score: Option<u32>) -> Result<Verdict> {
        let r = self.reports.get_mut(id).ok_or("unknown evaluation")?;
        if r.withdrawn {
            return Err("withdrawn");
        }
        let verdict = match score {
            None => Verdict::Missing,
            Some(n) if n >= r.request.threshold => Verdict::Pass(n),
            Some(n) => Verdict::Fail(n),
        };
        if r.verdict != Verdict::Pending && r.verdict != verdict {
            return Err("already finalized");
        }
        r.verdict = verdict.clone();
        Ok(verdict)
    }
    pub fn cancel(&mut self, id: &str) -> Result<()> {
        let r = self.reports.get_mut(id).ok_or("unknown evaluation")?;
        if !matches!(r.verdict, Verdict::Pending | Verdict::Cancelled) {
            return Err("already finalized");
        }
        r.verdict = Verdict::Cancelled;
        Ok(())
    }
    pub fn withdraw(&mut self, id: &str) -> Result<()> {
        self.reports
            .get_mut(id)
            .ok_or("unknown evaluation")?
            .withdrawn = true;
        Ok(())
    }
    pub fn valid(&self, id: &str, binding: &str) -> bool {
        let mut stack = vec![id];
        let mut seen = std::collections::BTreeSet::new();
        while let Some(key) = stack.pop() {
            if !seen.insert(key) {
                continue;
            }
            let Some(r) = self.reports.get(key) else {
                return false;
            };
            if r.withdrawn || r.request.binding != binding || !matches!(r.verdict, Verdict::Pass(_))
            {
                return false;
            }
            stack.extend(r.request.required.iter().map(String::as_str));
        }
        true
    }
}
