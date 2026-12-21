//! Review the effect of an action using local accessibility metadata.
//! The host supplies folded control names, never model-provided risk flags.
use crate::action::{Action, Combo};
use serde::Deserialize;

#[derive(Debug, Default, Clone, Copy, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Application {
    Browser,
    Chat,
    Mail,
    Files,
    #[default]
    Other,
}

#[derive(Debug, Default, Deserialize)]
pub struct Target {
    pub app: Application,
    pub role: String,
    pub label: Option<String>,
    pub default_button: Option<String>,
}

// Match complete English words and phrases. Do not treat e.g. "display",
// "posture", "shared folders" or a link's URL as a transaction.
fn phrase(words: &str, phrases: &[&str]) -> bool {
    phrases.iter().any(|p| {
        words.match_indices(p).any(|(i, _)| {
            (i == 0 || words.as_bytes()[i - 1] == b' ')
                && matches!(words.as_bytes().get(i + p.len()), None | Some(b' '))
        })
    })
}

fn words(label: &str) -> String {
    label
        .split(|c: char| !c.is_alphanumeric())
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join(" ")
}

fn contains_any(text: &str, terms: &[&str]) -> bool {
    terms.iter().any(|term| text.contains(term))
}

fn risky_control(label: &str, link: bool) -> bool {
    let w = words(label);
    let compact = w.replace(' ', "");
    if matches!(
        w.as_str(),
        "clear search"
            | "clear search field"
            | "clear text"
            | "清空搜索框"
            | "清除搜索"
            | "清空输入框"
    ) {
        return false;
    }
    if matches!(
        compact.as_str(),
        "accept"
            | "agree"
            | "同意"
            | "send"
            | "signin"
            | "signup"
            | "placeorder"
            | "buy"
            | "pay"
            | "post"
            | "share"
            | "delete"
            | "submit"
    ) {
        return true;
    }
    const EN: &[&str] = &[
        "send",
        "publish",
        "post",
        "share",
        "submit",
        "invite",
        "forward message",
        "pay",
        "payment",
        "transfer",
        "purchase",
        "buy",
        "checkout",
        "place order",
        "subscribe",
        "book now",
        "order now",
        "confirm order",
        "confirm transaction",
        "confirm booking",
        "authorize",
        "allow",
        "grant access",
        "accept terms",
        "agree",
        "sign in",
        "log in",
        "login",
        "sign up",
        "delete",
        "remove",
        "trash",
        "erase",
        "discard",
        "overwrite",
        "replace",
        "clear history",
        "clear data",
        "clear all",
        "empty bin",
        "reset password",
        "install",
        "uninstall",
        "upload",
        "download",
        "run script",
        "execute",
    ];
    const ZH: &[&str] = &[
        "发送",
        "發送",
        "傳送",
        "寄出",
        "发布",
        "發佈",
        "发表",
        "分享",
        "提交",
        "邀请",
        "付款",
        "支付",
        "转账",
        "轉帳",
        "轉賬",
        "汇款",
        "购买",
        "購買",
        "下单",
        "下單",
        "结算",
        "订阅",
        "充值",
        "结账",
        "预订",
        "立即订购",
        "扣款",
        "确认交易",
        "确认订单",
        "确认预订",
        "删除",
        "刪除",
        "移除",
        "清空",
        "清除数据",
        "清除历史",
        "废纸篓",
        "回收站",
        "抹掉",
        "覆盖",
        "替换",
        "卸载",
        "丢弃",
        "注销",
        "重置密码",
        "恢复出厂",
        "授权",
        "允许",
        "同意",
        "登录",
        "登入",
        "注册",
        "安装",
        "安裝",
        "下载",
        "下載",
        "上传",
    ];
    if link {
        // Article titles may mention the operation. On a link look for a
        // leading call to action, including common qualifiers such as "永久删除".
        let verb = [
            "立即", "确认", "永久", "直接", "一键", "批量", "点击", "重新", "去", "移到", "移至",
        ]
        .iter()
        .find_map(|prefix| compact.strip_prefix(prefix))
        .unwrap_or(&compact);
        let english = [
            "click to ",
            "permanently ",
            "confirm ",
            "move to ",
            "proceed to ",
        ]
        .iter()
        .find_map(|prefix| w.strip_prefix(prefix))
        .unwrap_or(&w);
        return ZH
            .iter()
            .any(|term| compact.starts_with(term) || verb.starts_with(term))
            || EN.iter().any(|term| {
                [w.as_str(), english].iter().any(|text| {
                    text.strip_prefix(term)
                        .is_some_and(|tail| tail.is_empty() || tail.starts_with(' '))
                })
            });
    }
    phrase(&w, EN) || contains_any(&compact, ZH)
}

impl Target {
    fn editable(&self) -> bool {
        matches!(
            self.role.as_str(),
            "input" | "search" | "textarea" | "combobox"
        )
    }

    fn search(&self) -> bool {
        if self.role == "search" {
            return true;
        }
        if !self.editable() && !self.role.is_empty() {
            return false;
        }
        let label = self.label.as_deref().unwrap_or_default();
        phrase(
            &words(label),
            &[
                "search",
                "find",
                "address bar",
                "location bar",
                "web address",
                "omnibox",
            ],
        ) || contains_any(
            label,
            &[
                "搜索",
                "搜尋",
                "查找",
                "地址栏",
                "地址列",
                "输入网址",
                "輸入網址",
            ],
        )
    }

    fn activation(&self) -> bool {
        // Focusing an input and reading a page do not activate the text in their labels.
        let Some(label) = self.label.as_deref() else {
            return false;
        };
        !self.editable()
            && !matches!(
                self.role.as_str(),
                "webarea" | "window" | "application" | "heading" | "tab"
            )
            && risky_control(label, self.role == "link")
    }

    fn submit(&self) -> Option<&'static str> {
        if self.activation() {
            return Some("激活可能提交或更改数据的控件");
        }
        if self.search() {
            return None;
        }
        if self
            .default_button
            .as_deref()
            .is_some_and(|name| risky_control(name, false))
        {
            return Some("回车将触发当前窗口的敏感确认按钮");
        }
        let label = self.label.as_deref().unwrap_or_default();
        if self.app == Application::Chat
            || phrase(
                &words(label),
                &["message", "chat", "reply", "comment", "compose", "prompt"],
            )
            || contains_any(
                label,
                &[
                    "消息", "聊天", "回复", "评论", "发言", "发送", "私信", "訊息",
                ],
            )
        {
            return Some("回车可能发送消息或发布内容");
        }
        if self.editable() && risky_control(label, false) {
            return Some("回车可能提交敏感表单");
        }
        // Many web chat composers expose only an unnamed editable area.
        if self.app == Application::Browser && self.role == "textarea" && label.is_empty() {
            return Some("网页输入区的回车可能直接发送内容");
        }
        None
    }

    fn key(&self, c: &Combo) -> Option<&'static str> {
        // Desktop always refuses these, even after approval.
        if c.forbidden() {
            return None;
        }
        match c.key.as_str() {
            "return" if self.activation() => self.submit(),
            "return" if self.search() => None,
            "return" if c.command || c.control => Some("组合键可能发送消息或提交表单"),
            "return" if !c.shift => self.submit(),
            "space" if !c.command && !c.control && !c.alt && self.activation() => {
                Some("空格可能激活敏感控件")
            }
            "delete" | "forwarddelete"
                if c.command && c.shift
                    || !self.editable()
                        && (c.command
                            || matches!(
                                self.app,
                                Application::Files | Application::Mail | Application::Chat
                            )
                            || matches!(
                                self.role.as_str(),
                                "row" | "cell" | "list" | "outline" | "table"
                            )
                            || self.activation()) =>
            {
                Some("可能删除文件、记录或消息")
            }
            "d" if c.command && c.shift && self.app == Application::Mail => {
                Some("快捷键可能发送邮件")
            }
            _ => None,
        }
    }
}

pub fn reason(action: &Action, target: &Target) -> Option<&'static str> {
    use Action::*;
    match action {
        Click { .. } | ClickElement { .. } if target.activation() => {
            Some("点击可能发送、付款、删除或授权的控件")
        }
        Drag { .. } if target.activation() || target.app == Application::Files => {
            Some("拖动可能移动、覆盖或删除文件")
        }
        Type { text, enter } | TypeElement { text, enter, .. }
            if *enter
                || text.contains([
                    '\n', '\r', '\u{b}', '\u{c}', '\u{85}', '\u{2028}', '\u{2029}',
                ]) =>
        {
            target.submit()
        }
        Key { combo } => target.key(combo),
        _ => None,
    }
}
