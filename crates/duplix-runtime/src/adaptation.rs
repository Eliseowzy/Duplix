//! Human changes are committed against a single generation including their
//! report dependency graph. Rollbacks submit a fresh proposal for an old binding.
use crate::{evaluation::Evaluation, storage::Store};
use duplix_shell::Result;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Binding {
    pub id: String,
    pub model: String,
    pub credential_ref: String,
    pub tools: String,
    pub prompt: String,
    pub rules: u32,
}
impl Binding {
    fn complete(&self) -> bool {
        self.rules == duplix_types::RULES
            && [
                &self.id,
                &self.model,
                &self.credential_ref,
                &self.tools,
                &self.prompt,
            ]
            .iter()
            .all(|s| !s.is_empty())
    }
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Proposal {
    pub scope: String,
    pub priority: u32,
    pub binding: Binding,
    pub report: String,
    pub base: u64,
}
#[derive(Default, Serialize, Deserialize)]
pub struct Registry {
    pub evaluation: Evaluation,
    generation: u64,
    proposals: BTreeMap<String, Proposal>,
    grants: BTreeMap<String, String>,
    revoked: BTreeSet<String>,
    disabled: BTreeSet<String>,
    active: BTreeMap<String, String>,
    history: BTreeMap<String, u64>,
}
impl Store {
    /// CAS across report publication, withdrawal and activation. The result is
    /// returned to the caller only after SQLite commits the complete new version.
    pub fn transact<T>(&mut self, f: impl FnOnce(&mut Registry) -> Result<T>) -> Result<T> {
        let (version, bytes) = self.governance()?;
        let mut reg = if version == 0 {
            Registry::default()
        } else {
            serde_json::from_slice(&bytes).map_err(|_| "unreadable records")?
        };
        let result = f(&mut reg)?;
        self.publish(
            version,
            serde_json::to_vec(&reg).map_err(|_| "encoding failure")?,
        )?;
        Ok(result)
    }
}
impl Registry {
    pub fn generation(&self) -> u64 {
        self.generation
    }
    pub fn propose(&mut self, id: &str, p: Proposal) -> Result<()> {
        if let Some(old) = self.proposals.get(id) {
            return if old == &p {
                Ok(())
            } else {
                Err("proposal mismatch")
            };
        }
        if id.is_empty()
            || p.scope.is_empty()
            || p.base != self.generation
            || !p.binding.complete()
            || self
                .proposals
                .values()
                .any(|q| q.binding.id == p.binding.id && q.binding != p.binding)
        {
            return Err("invalid candidate");
        }
        if !self.evaluation.valid(&p.report, &p.binding.id) {
            return Err("unverified candidate");
        }
        self.proposals.insert(id.into(), p);
        Ok(())
    }
    pub fn approve(&mut self, id: &str, actor: &str) -> Result<()> {
        if actor.is_empty()
            || !self.proposals.contains_key(id)
            || self.revoked.contains(id)
            || self.grants.contains_key(id)
        {
            return Err("invalid approval");
        }
        self.grants.insert(id.into(), actor.into());
        Ok(())
    }
    pub fn revoke(&mut self, id: &str) {
        self.revoked.insert(id.into());
    }
    pub fn disable(&mut self, credential: &str) {
        self.disabled.insert(credential.into());
    }
    pub fn activate(&mut self, id: &str) -> Result<u64> {
        if let Some(old) = self.history.get(id) {
            return Ok(*old);
        }
        let p = self.proposals.get(id).ok_or("unknown proposal")?;
        if self.revoked.contains(id)
            || !self.grants.contains_key(id)
            || self.disabled.contains(&p.binding.credential_ref)
            || p.base != self.generation
            || !self.evaluation.valid(&p.report, &p.binding.id)
        {
            return Err("activation rejected");
        }
        self.generation += 1;
        self.active.insert(p.scope.clone(), id.into());
        self.history.insert(id.into(), self.generation);
        Ok(self.generation)
    }
    pub fn resolve(&self, scopes: &[&str]) -> Result<&Binding> {
        let mut matches = scopes
            .iter()
            .collect::<BTreeSet<_>>()
            .into_iter()
            .filter_map(|s| self.active.get(*s))
            .map(|id| &self.proposals[id])
            .collect::<Vec<_>>();
        matches.sort_by_key(|p| std::cmp::Reverse(p.priority));
        let p = matches.first().ok_or("no binding")?;
        if matches.get(1).is_some_and(|q| p.priority == q.priority)
            || self.disabled.contains(&p.binding.credential_ref)
            || !self.evaluation.valid(&p.report, &p.binding.id)
        {
            return Err("ambiguous or invalid binding");
        }
        Ok(&p.binding)
    }
}

use duplix_protocol::Settings;

#[derive(Serialize)]
pub struct View {
    pub generation: u64,
    pub current: Option<Binding>,
    pub previous: Option<Binding>,
    pub disabled: bool,
}
impl Registry {
    fn view(&self) -> View {
        let current = self
            .active
            .get("desktop")
            .and_then(|id| self.proposals.get(id))
            .map(|p| p.binding.clone());
        let previous = self
            .history
            .iter()
            .filter(|(_, v)| **v < self.generation)
            .filter_map(|(id, v)| self.proposals.get(id).map(|p| (v, p)))
            .filter(|(_, p)| {
                p.scope == "desktop"
                    && !self.disabled.contains(&p.binding.credential_ref)
                    && self.evaluation.valid(&p.report, &p.binding.id)
            })
            .max_by_key(|(v, _)| *v)
            .map(|(_, p)| p.binding.clone());
        View {
            generation: self.generation,
            disabled: current.is_some() && self.resolve(&["desktop"]).is_err(),
            current,
            previous,
        }
    }

    fn desktop_change(&mut self, id: String, base: u64, binding: Binding) -> Result<()> {
        if self.history.contains_key(&id) {
            let previous = &self.proposals[&id];
            return if previous.binding == binding && previous.base == base {
                Ok(())
            } else {
                Err("changed request")
            };
        }
        let model: serde_json::Value =
            serde_json::from_str(&binding.model).map_err(|_| "malformed profile")?;
        let fields = model.as_object().ok_or("malformed profile")?;
        let allowed = [
            "service",
            "model",
            "credentialID",
            "baseURL",
            "compatibleAPI",
            "compatibleEffort",
            "compatibleLevels",
            "workspace",
            "region",
            "effort",
        ];
        if fields.keys().any(|key| !allowed.contains(&key.as_str())) {
            return Err("unexpected profile field");
        }
        // This offline rule only certifies completeness. Endpoint, permission
        // and Keychain checks belong to the trusted host, and run again at use.
        let score = ["service", "model"]
            .iter()
            .filter(|key| model[**key].as_str().is_some_and(|v| !v.trim().is_empty()))
            .count() as u32;
        let report = format!("config:{id}");
        self.evaluation.accept(
            &report,
            crate::evaluation::Request {
                binding: binding.id.clone(),
                evidence: format!("profile-v1:{id}"),
                threshold: 2,
                required: vec![],
            },
            true,
        )?;
        self.evaluation.publish(&report, Some(score))?;
        self.propose(
            &id,
            Proposal {
                scope: "desktop".into(),
                priority: 0,
                binding,
                report,
                base,
            },
        )?;
        self.approve(&id, "local-settings")?;
        self.activate(&id)?;
        Ok(())
    }
}

pub fn settings(path: &str, change: Settings) -> Result<View> {
    let mut store = Store::open(path)?;
    if matches!(change, Settings::View) {
        let (version, bytes) = store.governance()?;
        let reg = if version == 0 {
            Registry::default()
        } else {
            serde_json::from_slice(&bytes).map_err(|_| "invalid configuration")?
        };
        return Ok(reg.view());
    }
    store.transact(|r| {
        match change {
            Settings::Activate {
                id,
                base,
                profile,
                credential,
            } => {
                let binding = Binding {
                    id: id.clone(),
                    model: profile,
                    credential_ref: credential,
                    tools: "desktop-1".into(),
                    prompt: "operator-1".into(),
                    rules: duplix_types::RULES,
                };
                r.desktop_change(id, base, binding)?;
            }
            Settings::Rollback { id, base, target } => {
                let binding = r
                    .view()
                    .previous
                    .filter(|p| p.id == target)
                    .ok_or("invalid rollback")?;
                r.desktop_change(id, base, binding)?;
            }
            Settings::Disable { credential } => r.disable(&credential),
            Settings::View => unreachable!(),
        }
        Ok(r.view())
    })
}
