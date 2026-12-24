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
    TimedOut,
    Pass(u32),
    Fail(u32),
}
#[derive(Clone, Debug, Serialize, Deserialize)]
struct Report {
    request: Request,
    verdict: Verdict,
    withdrawn: bool,
    #[serde(default)]
    rule: Option<Check>,
}
#[derive(Default, Serialize, Deserialize)]
pub struct Evaluation {
    #[serde(default)]
    comparisons: BTreeMap<String, (String, String)>,
    reports: BTreeMap<String, Report>,
    #[serde(default)]
    batches: BTreeMap<String, (String, Vec<String>)>,
}
impl Evaluation {
    pub fn accept(&mut self, id: &str, request: Request, retention_allowed: bool) -> Result<()> {
        if !retention_allowed
            || self.batches.contains_key(id)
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
                rule: None,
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
    pub fn remove_evidence(&mut self, evidence: &str) -> usize {
        let mut count = 0;
        for report in self
            .reports
            .values_mut()
            .filter(|r| !evidence.is_empty() && r.request.evidence == evidence)
        {
            report.request.evidence.clear();
            report.rule = None;
            report.withdrawn = true;
            count += 1;
        }
        count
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
            if r.withdrawn
                || r.request.evidence.is_empty()
                || r.request.binding != binding
                || !matches!(r.verdict, Verdict::Pass(_))
            {
                return false;
            }
            if let Some((left, right)) = self.comparisons.get(key) {
                let (Ok(a), Ok(b)) = (self.summary(left), self.summary(right)) else {
                    return false;
                };
                if a.measured != 4 || b.measured != 4 || b.passed != 4 || a.passed >= b.passed {
                    return false;
                }
            }
            stack.extend(r.request.required.iter().map(String::as_str));
        }
        true
    }
}

/// Input to the fixed offline evaluator. It receives only the allowed
/// predicates, never handles or a closure with access to the source material.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Check {
    pub version: String,
    pub facts: BTreeMap<String, Option<bool>>,
}
impl Check {
    pub fn unmet(&self) -> Vec<&str> {
        self.facts
            .iter()
            .filter_map(|(name, fact)| (*fact != Some(true)).then_some(name.as_str()))
            .collect()
    }
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Summary {
    pub applicable: usize,
    pub measured: usize,
    pub passed: usize,
    pub missing: usize,
    pub pending: usize,
}
impl Summary {
    pub fn measured_pass_rate(&self) -> Option<(usize, usize)> {
        (self.measured != 0).then_some((self.passed, self.measured))
    }
}
impl Evaluation {
    pub fn check(&mut self, id: &str, check: Check) -> Result<Verdict> {
        if check.version.is_empty()
            || check.facts.is_empty()
            || check.facts.keys().any(String::is_empty)
        {
            return Err("incomplete rule");
        }
        let r = self.reports.get(id).ok_or("unknown evaluation")?;
        if r.withdrawn {
            return Err("withdrawn");
        }
        if r.verdict != Verdict::Pending {
            return if r.rule.as_ref() == Some(&check) {
                Ok(r.verdict.clone())
            } else {
                Err("evaluation conflict")
            };
        }
        let score = if check.facts.values().any(Option::is_none) {
            None
        } else {
            Some(
                check
                    .facts
                    .values()
                    .filter(|v| **v == Some(true))
                    .count()
                    .try_into()
                    .map_err(|_| "excessive facts")?,
            )
        };
        let verdict = self.publish(id, score)?;
        self.reports.get_mut(id).ok_or("unknown evaluation")?.rule = Some(check);
        Ok(verdict)
    }
    pub fn timeout(&mut self, id: &str) -> Result<Verdict> {
        let r = self.reports.get_mut(id).ok_or("unknown evaluation")?;
        if r.withdrawn || !matches!(r.verdict, Verdict::Pending | Verdict::TimedOut) {
            return Err("already finalized");
        }
        r.verdict = Verdict::TimedOut;
        Ok(r.verdict.clone())
    }
    /// A batch is for measurement only. Its identity cannot be submitted as
    /// approval evidence, and every read rechecks component validity.
    pub fn group(&mut self, id: &str, binding: &str, samples: Vec<String>) -> Result<Summary> {
        if id.is_empty()
            || samples.is_empty()
            || self.reports.contains_key(id)
            || samples
                .iter()
                .collect::<std::collections::BTreeSet<_>>()
                .len()
                != samples.len()
        {
            return Err("invalid sample set");
        }
        if let Some((old, ids)) = self.batches.get(id) {
            if old != binding || *ids != samples {
                return Err("batch conflict");
            }
        } else {
            self.measure(binding, &samples)?;
            self.batches.insert(id.into(), (binding.into(), samples));
        }
        self.summary(id)
    }
    pub fn summary(&self, id: &str) -> Result<Summary> {
        let (binding, samples) = self.batches.get(id).ok_or("unknown batch")?;
        self.measure(binding, samples)
    }
    fn measure(&self, binding: &str, samples: &[String]) -> Result<Summary> {
        let mut counts = Summary {
            applicable: samples.len(),
            measured: 0,
            passed: 0,
            missing: 0,
            pending: 0,
        };
        for sample in samples {
            let r = self.reports.get(sample).ok_or("unknown report")?;
            if r.withdrawn
                || r.request.binding != binding
                || r.request.required.iter().any(|id| !self.valid(id, binding))
            {
                return Err("review required");
            }
            match r.verdict {
                Verdict::Pending => counts.pending += 1,
                Verdict::Pass(_) => {
                    counts.measured += 1;
                    counts.passed += 1;
                }
                Verdict::Fail(_) => counts.measured += 1,
                _ => counts.missing += 1,
            }
        }
        Ok(counts)
    }
}

/// A revision is checked against a caller-supplied immutable manifest. The
/// manifest stays in memory. Never manufacture rows when a repository failed.
#[derive(Serialize, Debug)]
pub struct ReviewRows {
    pub rows: Vec<String>,
    pub matched: usize,
    pub expected: usize,
    pub verified: bool,
    pub repaired: bool,
}
pub fn review_rows(
    checklist: bool,
    source: Vec<String>,
    mut rows: Vec<String>,
    complete: bool,
) -> Result<ReviewRows> {
    use std::collections::BTreeSet;
    if source.len() > 16_000 || rows.len() > 16_000 {
        return Err("oversized report");
    }
    let expected = source.len();
    let unique: BTreeSet<_> = source.iter().collect();
    if unique.len() != expected || unique.iter().any(|s| s.is_empty()) {
        return Err("ambiguous manifest");
    }
    let repaired = checklist && complete && rows != source;
    if repaired {
        rows.clone_from(&source);
    }
    let actual: BTreeSet<_> = rows.iter().collect();
    let matched = unique.intersection(&actual).count();
    let verified = complete && matched == expected && rows.len() == expected;
    Ok(ReviewRows {
        rows,
        expected,
        matched,
        verified,
        repaired,
    })
}

impl Evaluation {
    /// K1 scores entries, B7 scores independent samples. Only summaries of
    /// these four synthetic fixtures can be retained by this adapter.
    pub fn compare_reviews(&mut self, id: &str) -> Result<(usize, usize)> {
        let mut reports = vec![];
        let mut scores = vec![];
        for variant in ["C0", "C1"] {
            let mut samples = vec![];
            for index in 0..4 {
                let source = (1..=index + 2)
                    .map(|i| format!("repo-{index}#{i}"))
                    .collect::<Vec<_>>();
                let mut draft = source.clone();
                if index == 2 {
                    draft.pop();
                }
                let product = review_rows(variant == "C1", source, draft, true)?;
                let sample = format!("{id}/{variant}/{index}");
                self.accept(
                    &sample,
                    Request {
                        binding: variant.into(),
                        evidence: format!("B7/v1/{index}/{variant}"),
                        threshold: 1,
                        required: vec![],
                    },
                    true,
                )?;
                self.check(
                    &sample,
                    Check {
                        version: "K1/v1".into(),
                        facts: BTreeMap::from([("all-entries".into(), Some(product.verified))]),
                    },
                )?;
                samples.push(sample);
            }
            let batch = format!("{id}/{variant}");
            let summary = self.group(&batch, variant, samples)?;
            if summary.measured != 4 {
                return Err("incomplete comparison");
            }
            reports.push(batch);
            scores.push(summary.passed);
        }
        self.accept(
            id,
            Request {
                binding: "C1".into(),
                evidence: format!("B7/K1/v1/{id}"),
                threshold: 2,
                required: vec![],
            },
            true,
        )?;
        self.check(
            id,
            Check {
                version: "B7/K1/v1".into(),
                facts: BTreeMap::from([
                    ("improved".into(), Some(scores[0] < scores[1])),
                    ("complete".into(), Some(scores[1] == 4)),
                ]),
            },
        )?;
        self.comparisons
            .insert(id.into(), (reports[0].clone(), reports[1].clone()));
        Ok((scores[0], scores[1]))
    }
}
