//! SPEC section 9 prompt fields. Same cases as `vectors/prompt-v1.json`.

use crate::protocol::{self, Message};
use crate::strings::{self, Lang};

pub const PREVIEW_CHARS: usize = 300;
pub const SITE_OPEN_MAX: usize = 64;
pub const TIMEOUT_SECS: i32 = 60;

const PREVIEW_MARK: &[u32] = &[
    0x061C, 0x200B, 0x200C, 0x200D, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2060,
    0x2066, 0x2067, 0x2068, 0x2069, 0xFEFF,
];

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PromptView {
    pub title: String,
    pub site: Option<String>,
    pub preview: String,
    pub truncated: bool,
    pub chars: usize,
    pub lines: usize,
    pub open: bool,
    /// The link opens only because its sender is trusted (`SPEC.md` §7.2): Open takes an
    /// explicit control, and a click on the prompt body copies it instead (§7).
    pub open_explicit: bool,
    pub body_lines: Vec<String>,
}

impl PromptView {
    pub fn body(&self) -> String {
        self.body_lines.join("\n")
    }
}

pub fn format_fingerprint(fingerprint: &str) -> String {
    fingerprint.to_ascii_lowercase()
}

fn mark_preview(text: &str) -> (String, bool) {
    let full = mark(text);
    let scalars: Vec<char> = text.chars().collect();
    if scalars.len() <= PREVIEW_CHARS {
        return (full, false);
    }
    let kept: String = scalars.into_iter().take(PREVIEW_CHARS).collect();
    (format!("{}…", mark(&kept)), true)
}

fn mark(text: &str) -> String {
    let mut out = String::new();
    for ch in text.chars() {
        let cp = ch as u32;
        if PREVIEW_MARK.contains(&cp) {
            out.push_str(&format!("[U+{cp:04X}]"));
        } else {
            out.push(ch);
        }
    }
    out
}

/// What stands in for a secret's text: its length, and nothing of it.
/// In English, for a log line.
pub fn hidden(chars: usize) -> String {
    strings::english().tn("hidden", chars, &[])
}

/// The prompt in English, as `vectors/prompt-v1.json` states it.
/// `sender_key_fingerprint` is the paired sender's id, and None for an ANON sender.
pub fn model(msg: &Message, sender_key_fingerprint: Option<&str>) -> PromptView {
    model_in(strings::english(), msg, sender_key_fingerprint)
}

/// The prompt in `lang`.
pub fn model_in(lang: &Lang, msg: &Message, sender_key_fingerprint: Option<&str>) -> PromptView {
    let is_link = msg.kind == protocol::TYPE_URL;
    let is_secret = msg.kind == protocol::TYPE_SECRET;
    let is_transfer = msg.kind == protocol::TYPE_TRANSFER;
    let sender = if msg.sender.is_empty() {
        lang.t("sender.unnamed", &[])
    } else {
        format!("\"{}\"", msg.sender)
    };
    let signed = (is_secret || is_transfer) && sender_key_fingerprint.is_some();
    // A receiver gives a link a fingerprint only when its key is pinned (`SPEC.md` §7.2).
    let trusted_link = is_link && sender_key_fingerprint.is_some();
    let state = if signed { "trusted" } else { "unverified" };
    let title_key = if trusted_link {
        "title.link.trusted".to_string()
    } else if is_link {
        "title.link".to_string()
    } else if is_secret {
        format!("title.secret.{state}")
    } else if is_transfer {
        format!("title.transfer.{state}")
    } else if sender_key_fingerprint.is_some() {
        // A receiver passes a fingerprint only for a paired sender: its text is from a pair too.
        "title.text.trusted".to_string()
    } else {
        "title.text".to_string()
    };
    let title = lang.t(&title_key, &[("sender", &sender)]);
    let site = if is_link {
        protocol::url_authority(&msg.body).map(|s| s.to_string())
    } else {
        None
    };
    let chars = msg.body.chars().count();
    // A secret is never shown: a notification stays on screen and in the server's history.
    let (preview, truncated) = if is_secret {
        (lang.tn("hidden", chars, &[]), false)
    } else {
        mark_preview(&msg.body)
    };
    let lines = if msg.body.is_empty() {
        0
    } else {
        msg.body.matches('\n').count() + 1
    };
    let can_open = is_link
        && site
            .as_ref()
            .is_some_and(|s| s.chars().count() <= SITE_OPEN_MAX)
        && protocol::is_openable_url(&msg.body);
    let reach = if trusted_link && !can_open {
        protocol::trusted_open(&msg.body)
    } else {
        None
    };
    let open_explicit = reach.is_some();
    let can_open = can_open || open_explicit;
    let mut body = Vec::new();
    if is_link {
        if let Some(site) = &site {
            body.push(site.clone());
            if !can_open {
                if site.chars().count() > SITE_OPEN_MAX {
                    body.push(lang.t("link.siteTooLong", &[]));
                } else {
                    body.push(lang.t("link.cantOpen", &[]));
                }
            }
        }
        if let Some(reach) = reach {
            if reach.plain_http {
                body.push(lang.t("link.notEncrypted", &[]));
            }
            if reach.local {
                body.push(lang.t("link.localNetwork", &[]));
            }
        }
        if let (true, Some(fp)) = (trusted_link, sender_key_fingerprint) {
            body.push(lang.t("senderKey", &[("key", &format_fingerprint(fp))]));
        }
    }
    if is_secret || is_transfer {
        if let Some(fp) = sender_key_fingerprint {
            body.push(lang.t("senderKey", &[("key", &format_fingerprint(fp))]));
        }
    }
    body.push(preview.clone());
    if truncated && !is_link {
        body.push(lang.t(
            "preview.size",
            &[("chars", &chars.to_string()), ("lines", &lines.to_string())],
        ));
    }
    PromptView {
        title,
        site,
        preview,
        truncated,
        chars,
        lines,
        open: can_open,
        open_explicit,
        body_lines: body,
    }
}

pub fn escape_markup(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            _ => out.push(c),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    /// SPEC section 9: whatever the language, the prompt names the sender as given, and
    /// shows the sender's key. A secret's text is in none of it.
    #[test]
    fn every_language_shows_the_name_and_the_sender_key_and_no_secret() {
        let msg = Message {
            sender: "Pixel {key}".into(),
            kind: protocol::TYPE_SECRET.into(),
            body: "hunter2-hunter2".into(),
        };
        for code in [
            "en", "de", "es", "fr", "ja", "ko", "pt-BR", "zh-CN", "zh-TW",
        ] {
            let lang = strings::lang(code);
            assert_eq!(lang.code(), code);
            for fp in [Some("F95BA516"), None] {
                let view = model_in(lang, &msg, fp);
                let all = format!("{}\n{}", view.title, view.body());
                assert!(
                    view.title.contains("\"Pixel {key}\""),
                    "{code}: {}",
                    view.title
                );
                assert_eq!(all.contains("f95ba516"), fp.is_some(), "{code}: {all}");
                assert!(
                    all.contains("15") && !all.contains("hunter2"),
                    "{code}: {all}"
                );
                assert!(
                    !all.contains('{') || all.matches('{').count() == 1,
                    "{code}: {all}"
                );
                assert_eq!(
                    view.body_lines.len(),
                    if fp.is_some() { 2 } else { 1 },
                    "{code}"
                );
            }
        }
    }

    #[test]
    fn prompt_vectors() {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../../vectors/prompt-v1.json");
        let doc: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
        for case in doc["cases"].as_array().unwrap() {
            let msg = Message {
                sender: case["from"].as_str().unwrap().to_string(),
                kind: case["type"].as_str().unwrap().to_string(),
                body: case["body"].as_str().unwrap().to_string(),
            };
            let view = model(
                &msg,
                case.get("sender_key_fingerprint").and_then(|v| v.as_str()),
            );
            let expect = &case["expect"];
            assert_eq!(
                view.title,
                expect["title"].as_str().unwrap(),
                "{}",
                case["id"]
            );
            assert_eq!(
                view.site.as_deref(),
                expect["site"].as_str(),
                "{}",
                case["id"]
            );
            assert_eq!(
                view.preview,
                expect["preview"].as_str().unwrap(),
                "{}",
                case["id"]
            );
            assert_eq!(
                view.truncated,
                expect["truncated"].as_bool().unwrap(),
                "{}",
                case["id"]
            );
            assert_eq!(
                view.chars,
                expect["chars"].as_u64().unwrap() as usize,
                "{}",
                case["id"]
            );
            assert_eq!(
                view.lines,
                expect["lines"].as_u64().unwrap() as usize,
                "{}",
                case["id"]
            );
            assert_eq!(
                view.open,
                expect["open"].as_bool().unwrap(),
                "{}",
                case["id"]
            );
            assert_eq!(
                view.open_explicit,
                expect
                    .get("open_explicit")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false),
                "{}",
                case["id"]
            );
            let lines: Vec<&str> = expect["body_lines"]
                .as_array()
                .unwrap()
                .iter()
                .map(|v| v.as_str().unwrap())
                .collect();
            assert_eq!(view.body_lines, lines, "{}", case["id"]);
        }
    }
}
