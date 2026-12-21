//! Strict tool arguments. Keys are logical names, never OS scan codes.
use serde::{Deserialize, Serialize};
use serde_json::Value;
use unicode_segmentation::UnicodeSegmentation;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Action {
    Click {
        x: i64,
        y: i64,
        button: Button,
        count: i64,
    },
    ClickElement {
        id: i64,
    },
    Move {
        x: i64,
        y: i64,
    },
    Drag {
        from_x: i64,
        from_y: i64,
        to_x: i64,
        to_y: i64,
    },
    Type {
        #[serde(rename = "_0")]
        text: String,
        enter: bool,
    },
    TypeElement {
        id: i64,
        text: String,
        enter: bool,
    },
    Key {
        #[serde(rename = "_0")]
        combo: Combo,
    },
    Scroll {
        x: Option<i64>,
        y: Option<i64>,
        dx: i64,
        dy: i64,
    },
    #[serde(rename = "inspectUI")]
    InspectUi {
        query: Option<String>,
    },
    OpenApp {
        #[serde(rename = "_0")]
        name: String,
    },
    Wait {
        #[serde(rename = "_0")]
        seconds: i64,
    },
    Ask {
        #[serde(rename = "_0")]
        question: String,
    },
    Finish {
        message: String,
        title: Option<String>,
        items: Vec<String>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Button {
    Left,
    Right,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Combo {
    pub command: bool,
    pub shift: bool,
    pub control: bool,
    pub alt: bool,
    pub key: String,
}

impl Combo {
    pub fn parse(tokens: &[&str]) -> Result<Self, String> {
        let mut combo = Self::default();
        let mut expanded = Vec::new();
        for raw in tokens {
            match *raw {
                " " => expanded.push("space".to_owned()),
                "+" => expanded.push("+".to_owned()),
                s => {
                    expanded.extend(
                        s.trim()
                            .split(['+', ' '])
                            .filter(|t| !t.is_empty())
                            .map(str::to_lowercase),
                    );
                    if s.ends_with("++") {
                        expanded.push("+".to_owned());
                    }
                }
            }
        }
        if expanded.is_empty() {
            return Err("empty key".into());
        }
        for token in expanded {
            match token.as_str() {
                "cmd" | "command" | "⌘" | "meta" | "super" => combo.command = true,
                "shift" | "⇧" => combo.shift = true,
                "opt" | "option" | "alt" | "⌥" => combo.alt = true,
                "ctrl" | "control" | "⌃" => combo.control = true,
                name => {
                    if !combo.key.is_empty() {
                        return Err(format!(
                            "only one non-modifier key is allowed: {}",
                            tokens.join("+")
                        ));
                    }
                    combo.key = match name {
                        "enter" | "回车" | "↩" | "⏎" => "return",
                        "退格" | "bs" | "backspace" => "delete",
                        "空格" | "spacebar" => "space",
                        "⎋" | "esc" => "escape",
                        "arrowleft" => "left",
                        "arrowright" => "right",
                        "arrowup" => "up",
                        "arrowdown" => "down",
                        "page_up" | "pgup" => "pageup",
                        "page_down" | "pgdn" => "pagedown",
                        "del" => "forwarddelete",
                        "plus" | "+"
                            if combo.command || combo.shift || combo.control || combo.alt =>
                        {
                            "="
                        }
                        "plus" => "+",
                        "minus" => "-",
                        "equal" | "equals" => "=",
                        "slash" => "/",
                        "backslash" => "\\",
                        "comma" => ",",
                        "period" | "dot" => ".",
                        "backtick" | "grave" => "\u{60}",
                        "return" | "tab" | "space" | "delete" | "escape" | "forwarddelete"
                        | "home" | "end" | "pageup" | "pagedown" | "left" | "right" | "down"
                        | "up" | "f1" | "f2" | "f3" | "f4" | "f5" | "f6" | "f7" | "f8" | "f9"
                        | "f10" | "f11" | "f12" => name,
                        _ if name.graphemes(true).count() == 1 => name,
                        _ => return Err(format!("unknown key {token}")),
                    }
                    .into();
                }
            }
        }
        if combo.key.is_empty() {
            return Err(format!(
                "a non-modifier key is required: {}",
                tokens.join("+")
            ));
        }
        Ok(combo)
    }

    pub fn forbidden(&self) -> bool {
        self.command && (self.key == "q" || self.alt && self.key == "escape")
    }
}

fn integer(v: &Value) -> Option<i64> {
    let n = v.as_f64()?;
    (n.fract() == 0.0).then_some(n as i64)
}

fn point(v: &Value) -> Result<(i64, i64), String> {
    let error = "coordinate must be [x, y] with both values in 0...1000";
    let parsed;
    let pair = if let Some(s) = v.as_str() {
        parsed = serde_json::from_str::<Value>(s).map_err(|_| error)?;
        &parsed
    } else {
        v
    };
    let [x, y] = pair.as_array().ok_or(error)?.as_slice() else {
        return Err(error.into());
    };
    let check = |n| integer(n).filter(|i| (0..=1000).contains(i)).ok_or(error);
    Ok((check(x)?, check(y)?))
}

pub(crate) fn prefix(s: &str, n: usize) -> String {
    s.graphemes(true).take(n).collect()
}

impl Action {
    pub fn parse(name: &str, a: &Value) -> Result<Self, String> {
        let text = |key: &str, limit: usize| {
            a[key]
                .as_str()
                .filter(|s| !s.is_empty() && s.graphemes(true).nth(limit).is_none())
                .map(str::to_owned)
                .ok_or_else(|| {
                    format!("{key} must be a non-empty string of at most {limit} characters")
                })
        };
        let number = |key: &str, max: i64, default: Option<i64>| {
            a.get(key)
                .map_or(default, integer)
                .filter(|v| (1..=max).contains(v))
                .ok_or_else(|| format!("{key} must be an integer in 1...{max}"))
        };
        let enter = || {
            a.get("press_enter")
                .map_or(Some(false), Value::as_bool)
                .ok_or("press_enter must be a boolean")
        };
        let id = || number("id", 1000, None);
        Ok(match name {
            "click" => {
                let (x, y) = point(&a["coordinate"])?;
                let button = match a.get("button") {
                    None => Button::Left,
                    Some(v) if v == "left" => Button::Left,
                    Some(v) if v == "right" => Button::Right,
                    _ => return Err("button must be left or right".into()),
                };
                Self::Click {
                    x,
                    y,
                    button,
                    count: number("count", 3, Some(1))?,
                }
            }
            "move" => {
                let (x, y) = point(&a["coordinate"])?;
                Self::Move { x, y }
            }
            "drag" => {
                let (from_x, from_y) = point(&a["from"])?;
                let (to_x, to_y) = point(&a["to"])?;
                Self::Drag {
                    from_x,
                    from_y,
                    to_x,
                    to_y,
                }
            }
            "click_element" => Self::ClickElement { id: id()? },
            "type" => Self::Type {
                text: text("text", 4000)?,
                enter: enter()?,
            },
            "type_element" => Self::TypeElement {
                id: id()?,
                text: text("text", 4000)?,
                enter: enter()?,
            },
            "inspect_ui" => {
                let query = a
                    .get("query")
                    .map(|v| {
                        v.as_str()
                            .filter(|s| s.graphemes(true).nth(120).is_none())
                            .ok_or("query must be a string of at most 120 characters")
                    })
                    .transpose()?
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned);
                Self::InspectUi { query }
            }
            "press_key" => Self::Key {
                combo: Combo::parse(&[&text("key", 40)?])?,
            },
            "hotkey" => {
                let err = "keys must be an array of 1 to 5 key names";
                let keys = a["keys"]
                    .as_array()
                    .filter(|v| (1..=5).contains(&v.len()))
                    .ok_or(err)?
                    .iter()
                    .map(Value::as_str)
                    .collect::<Option<Vec<_>>>()
                    .ok_or(err)?;
                Self::Key {
                    combo: Combo::parse(&keys)?,
                }
            }
            "scroll" => {
                let p = a.get("coordinate").map(point).transpose()?;
                let n = number("amount", 10, Some(3))? * 120;
                let (dx, dy) = match a["direction"].as_str() {
                    Some("up") => (0, n),
                    Some("down") => (0, -n),
                    Some("left") => (n, 0),
                    Some("right") => (-n, 0),
                    _ => return Err("direction must be up, down, left or right".into()),
                };
                Self::Scroll {
                    x: p.map(|p| p.0),
                    y: p.map(|p| p.1),
                    dx,
                    dy,
                }
            }
            "open_app" => Self::OpenApp {
                name: text("name", 80)?,
            },
            "wait" => Self::Wait {
                seconds: number("seconds", 10, Some(1))?,
            },
            "ask_user" => Self::Ask {
                question: text("question", 1000)?,
            },
            "finish_task" => Self::Finish {
                message: text("message", 8000)?,
                title: a["title"]
                    .as_str()
                    .filter(|s| !s.is_empty())
                    .map(|s| prefix(s, 200)),
                items: a["items"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .take(12)
                    .map(|s| prefix(s, 300))
                    .collect(),
            },
            _ => return Err(format!("unknown tool {name}")),
        })
    }

    pub fn changes_screen(&self) -> bool {
        !matches!(
            self,
            Self::Wait { .. } | Self::Ask { .. } | Self::Finish { .. } | Self::InspectUi { .. }
        )
    }
}

/// Shared provider-neutral schema for all clients.
pub fn tools() -> serde_json::Result<Vec<Value>> {
    serde_json::from_str(include_str!("tools.json"))
}
