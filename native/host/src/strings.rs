//! User-facing text, by language. The catalogs are the flat JSON files in `i18n/` at the
//! root of the repository: one per language code, `{name}` placeholders, and an object
//! keyed by plural category for a string that counts something.
//!
//! `bledropd status` and notification action keys are read by code and stay as they are.
//! A log line is English, except where it repeats a message the user was shown.

use serde_json::Value;
use std::collections::HashMap;
use std::sync::OnceLock;

macro_rules! catalogs {
    ($($code:literal),* $(,)?) => {
        &[$(($code, include_str!(concat!("../../../i18n/", $code, ".json")))),*]
    };
}

/// English first: it is the fallback for a string another language lacks.
const CATALOGS: &[(&str, &str)] =
    catalogs!["en", "de", "es", "fr", "ja", "ko", "pt-BR", "zh-CN", "zh-TW"];

pub struct Lang {
    code: &'static str,
    strings: HashMap<String, Value>,
}

fn all() -> &'static [Lang] {
    static ALL: OnceLock<Vec<Lang>> = OnceLock::new();
    ALL.get_or_init(|| {
        CATALOGS
            .iter()
            .map(|(code, text)| Lang {
                code,
                strings: serde_json::from_str(text).unwrap_or_default(),
            })
            .collect()
    })
}

pub fn english() -> &'static Lang {
    &all()[0]
}

/// The catalog for a language code such as `pt-BR`: that language, else its base
/// language (`pt`), else English.
pub fn lang(code: &str) -> &'static Lang {
    let code = code.trim();
    let base = code.split('-').next().unwrap_or_default();
    // Exact, as the Omarchy shell matches a catalog file, so the cards and the bar agree.
    let find = |want: &str| all().iter().find(|l| l.code == want);
    find(code).or_else(|| find(base)).unwrap_or_else(english)
}

/// The language code of a POSIX locale such as `zh_TW.UTF-8`. Chinese has no base
/// catalog, so its regions go to the script they write.
pub fn code_of_locale(locale: &str) -> String {
    let name = locale
        .split(['.', '@'])
        .next()
        .unwrap_or_default()
        .replace('_', "-");
    let lower = name.to_ascii_lowercase();
    if lower == "zh" || lower.starts_with("zh-") {
        let traditional = ["tw", "hk", "mo", "hant"].iter().any(|r| lower.contains(r));
        return if traditional { "zh-TW" } else { "zh-CN" }.into();
    }
    name
}

/// The language code to use. Under Omarchy its language file decides as the shell reads
/// it: a missing file or a code that is not one means English, whatever the locale says,
/// so the cards agree with the bar. Elsewhere the locale decides.
pub fn choose(omarchy: bool, file: Option<&str>, locale: Option<&str>) -> String {
    if !omarchy {
        return locale.map(code_of_locale).unwrap_or_default();
    }
    let code = file.unwrap_or_default().trim();
    let (base, region) = code.split_once('-').unwrap_or((code, "aa"));
    let letters = |s: &str| s.chars().all(|c| c.is_ascii_alphabetic());
    let valid = (2..=3).contains(&base.len())
        && base.chars().all(|c| c.is_ascii_lowercase())
        && region.len() == 2
        && letters(region);
    if valid {
        code.to_string()
    } else {
        "en".into()
    }
}

impl Lang {
    pub fn code(&self) -> &'static str {
        self.code
    }

    fn entry(&self, key: &str) -> Option<(&Value, &'static str)> {
        self.strings
            .get(key)
            .map(|v| (v, self.code))
            .or_else(|| english().strings.get(key).map(|v| (v, "en")))
    }

    /// The string for `key` with each `{name}` in it replaced. A missing key gives the
    /// key, so the gap is seen.
    pub fn t(&self, key: &str, args: &[(&str, &str)]) -> String {
        match self.entry(key) {
            Some((Value::String(text), _)) => fill(text, args),
            _ => key.to_string(),
        }
    }

    /// The form of a counted string for `count`, which also fills `{count}`. The
    /// language that carries the entry decides the plural rule.
    pub fn tn(&self, key: &str, count: usize, args: &[(&str, &str)]) -> String {
        let Some((Value::Object(forms), code)) = self.entry(key) else {
            return key.to_string();
        };
        let form = forms
            .get(plural(code, count))
            .or_else(|| forms.get("other"));
        let Some(Value::String(text)) = form else {
            return key.to_string();
        };
        let count = count.to_string();
        let mut all = vec![("count", count.as_str())];
        all.extend_from_slice(args);
        fill(text, &all)
    }
}

/// One pass over the template. A value is never read for placeholders, so a sender's
/// name that holds `{key}` stays those five characters.
fn fill(template: &str, args: &[(&str, &str)]) -> String {
    let mut out = String::with_capacity(template.len());
    let mut rest = template;
    while let Some(start) = rest.find('{') {
        out.push_str(&rest[..start]);
        let after = &rest[start + 1..];
        let known = after.find('}').and_then(|end| {
            args.iter()
                .find(|(name, _)| *name == &after[..end])
                .map(|(_, value)| (end, *value))
        });
        match known {
            Some((end, value)) => {
                out.push_str(value);
                rest = &after[end + 1..];
            }
            None => {
                out.push('{');
                rest = after;
            }
        }
    }
    out.push_str(rest);
    out
}

/// CLDR cardinal category of a whole count, for the languages that have a catalog.
fn plural(code: &str, count: usize) -> &'static str {
    match code {
        "ja" | "ko" | "zh-CN" | "zh-TW" => "other",
        "fr" | "pt-BR" if count <= 1 => "one",
        _ if count == 1 => "one",
        _ => "other",
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeSet;

    fn placeholders(text: &str) -> BTreeSet<String> {
        let mut found = BTreeSet::new();
        let mut rest = text;
        while let Some(start) = rest.find('{') {
            rest = &rest[start + 1..];
            if let Some(end) = rest.find('}') {
                found.insert(rest[..end].to_string());
            }
        }
        found
    }

    fn forms(value: &Value) -> Vec<(&str, &str)> {
        match value {
            Value::String(text) => vec![("", text.as_str())],
            Value::Object(map) => map
                .iter()
                .filter_map(|(k, v)| v.as_str().map(|v| (k.as_str(), v)))
                .collect(),
            _ => Vec::new(),
        }
    }

    /// A translation that drops `{sender}` or `{key}` drops something SPEC section 9
    /// says the prompt MUST show.
    #[test]
    fn every_catalog_has_the_keys_and_placeholders_of_english() {
        let english = english();
        assert!(
            english.strings.len() > 40,
            "the English catalog did not parse"
        );
        for lang in all() {
            let mut keys: Vec<_> = lang.strings.keys().collect();
            let mut want: Vec<_> = english.strings.keys().collect();
            keys.sort();
            want.sort();
            assert_eq!(keys, want, "{}: keys differ from English", lang.code);
            for (key, value) in &english.strings {
                let theirs = &lang.strings[key];
                assert_eq!(theirs.is_object(), value.is_object(), "{} {key}", lang.code);
                let need: BTreeSet<String> = forms(value)
                    .iter()
                    .flat_map(|(_, text)| placeholders(text))
                    .collect();
                let theirs = forms(theirs);
                assert!(!theirs.is_empty(), "{} {key}: no text", lang.code);
                if value.is_object() {
                    assert!(
                        theirs.iter().any(|(form, _)| *form == "other"),
                        "{} {key}",
                        lang.code
                    );
                }
                for (form, text) in theirs {
                    assert!(!text.trim().is_empty(), "{} {key} {form}: empty", lang.code);
                    assert_eq!(placeholders(text), need, "{} {key} {form}", lang.code);
                }
            }
        }
    }

    #[test]
    fn a_value_is_not_read_for_placeholders() {
        let text = fill(
            "From {sender}, key {key}",
            &[("sender", "{key}"), ("key", "abcd")],
        );
        assert_eq!(text, "From {key}, key abcd");
        assert_eq!(fill("a {unknown} b {", &[]), "a {unknown} b {");
    }

    #[test]
    fn a_language_falls_back_to_its_base_and_then_to_english() {
        assert_eq!(lang("pt-BR").code(), "pt-BR");
        assert_eq!(lang("pt").code(), "en");
        assert_eq!(lang("es-MX").code(), "es");
        assert_eq!(lang("zh-TW").code(), "zh-TW");
        assert_eq!(lang("xx").code(), "en");
        assert_eq!(lang("zh-tw").code(), "en");
        assert_eq!(lang("").code(), "en");
        assert_eq!(code_of_locale("zh_HK.UTF-8"), "zh-TW");
        assert_eq!(code_of_locale("zh_CN.UTF-8"), "zh-CN");
        assert_eq!(code_of_locale("de_DE.UTF-8@euro"), "de-DE");
        assert_eq!(lang(&code_of_locale("de_DE.UTF-8")).code(), "de");
        assert_eq!(lang(&code_of_locale("C")).code(), "en");
        assert_eq!(english().t("no.such.key", &[]), "no.such.key");
    }

    #[test]
    fn omarchy_decides_the_language_when_it_is_there() {
        let pick = |omarchy, file, locale| lang(&choose(omarchy, file, locale)).code();
        assert_eq!(pick(true, Some("ja\n"), Some("de_DE.UTF-8")), "ja");
        assert_eq!(pick(true, Some("es-MX"), None), "es");
        assert_eq!(pick(true, Some("zh-TW"), None), "zh-TW");
        assert_eq!(pick(true, None, Some("de_DE.UTF-8")), "en");
        assert_eq!(pick(true, Some("../../etc"), Some("de_DE.UTF-8")), "en");
        assert_eq!(pick(true, Some("da"), Some("de_DE.UTF-8")), "en");
        assert_eq!(pick(false, Some("ja"), Some("de_DE.UTF-8")), "de");
        assert_eq!(pick(false, None, None), "en");
    }

    #[test]
    fn a_count_picks_its_plural_form() {
        assert_eq!(english().tn("hidden", 1, &[]), "1 character, hidden");
        assert_eq!(english().tn("hidden", 14, &[]), "14 characters, hidden");
        assert_eq!(english().tn("saved", 3, &[]), "Saved 3 files");
        assert_eq!(plural("fr", 0), "one");
        assert_eq!(plural("pt-BR", 0), "one");
        assert_eq!(plural("de", 0), "other");
        assert_eq!(plural("ja", 1), "other");
    }
}
