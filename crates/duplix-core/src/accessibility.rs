//! Ranking operates only on sanitized, visible controls. Native handles never leave the host.
use serde::Deserialize;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Control {
    pub role: String,
    pub short_role: String,
    pub name: String,
    pub value: Option<String>,
    pub url: Option<String>,
    pub actionable: bool,
    pub enabled: bool,
    pub layer: Option<String>,
    pub in_web_area: bool,
    pub center_x: u16,
    pub center_y: u16,
}

impl Control {
    fn tier(&self) -> u8 {
        match (
            self.layer.is_some(),
            self.actionable,
            self.enabled,
            self.in_web_area,
        ) {
            (true, true, true, _) => 0,
            (true, ..) => 1,
            (_, true, true, true) => 2,
            (_, true, true, false) => 3,
            (_, true, false, _) => 4,
            (_, _, _, true) => 5,
            _ => 6,
        }
    }

    fn specificity(&self) -> u8 {
        let base = match self.short_role.as_str() {
            "group" | "text" => 0,
            "row" | "cell" | "image" => 1,
            _ => 2,
        };
        base + u8::from(self.url.is_some())
    }
}

struct Candidate<'a> {
    index: usize,
    control: &'a Control,
    name: String,
    exact: bool,
}

impl Candidate<'_> {
    fn overlaps(&self, other: &Self) -> bool {
        let (a, b) = (self.control, other.control);
        if a.center_x.abs_diff(b.center_x) > 8 || a.center_y.abs_diff(b.center_y) > 8 {
            return false;
        }
        let generic = |c: &Control| matches!(c.short_role.as_str(), "group" | "text");
        let related = !self.name.is_empty()
            && !other.name.is_empty()
            && (self.name.contains(&other.name) || other.name.contains(&self.name));
        related && (a.short_role == b.short_role || generic(a) || generic(b))
            || a.short_role == b.short_role && self.name == other.name && a.value == b.value
    }
}

/// Returns indices into the original candidate list, in display order, before numbering.
pub fn rank(controls: &[Control], query: &str, limit: usize) -> (Vec<usize>, bool) {
    let lower = query.to_lowercase();
    let tokens: Vec<_> = lower.split_whitespace().collect();
    let mut candidates = vec![];
    for (index, c) in controls.iter().enumerate() {
        let mut exact = true;
        if !tokens.is_empty() {
            let haystack = [
                c.name.as_str(),
                c.value.as_deref().unwrap_or_default(),
                c.url.as_deref().unwrap_or_default(),
                &c.short_role,
                &c.role,
            ]
            .join(" ")
            .to_lowercase();
            if !tokens.iter().any(|t| haystack.contains(t)) {
                continue;
            }
            exact = tokens.iter().all(|t| haystack.contains(t));
        }
        candidates.push(Candidate {
            index,
            control: c,
            name: c.name.to_lowercase(),
            exact,
        })
    }
    if candidates.iter().any(|c| c.exact) {
        candidates.retain(|c| c.exact)
    }
    candidates.sort_unstable_by_key(|item| {
        let c = item.control;
        (c.tier(), c.center_y / 12, c.center_x, item.index)
    });
    let mut unique: Vec<Candidate> = vec![];
    for item in candidates {
        if let Some(prev) = unique.iter_mut().find(|prev| prev.overlaps(&item)) {
            if item.control.specificity() > prev.control.specificity() {
                *prev = item
            }
        } else {
            unique.push(item)
        }
    }
    let truncated = unique.len() > limit;
    (
        unique
            .into_iter()
            .take(limit)
            .map(|item| item.index)
            .collect(),
        truncated,
    )
}
