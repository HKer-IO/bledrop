//! The pairing code a desk send waits for (SPEC.md §6), typed in the Omarchy panel.
//!
//! A `bledropd send` that pairs to send a secret has no window of its own. It writes
//! `code_wanted` (the receiver's name, and whether a code was asked for before) in the
//! user's runtime directory; `bledropd status` reports it, the panel shows a field, and
//! `bledropd code DIGITS` (or `--cancel`) writes the answer the send is waiting for.

use std::fs;
use std::path::PathBuf;
use std::time::{Duration, Instant};

/// As long as the receiver keeps its code on screen.
const WAIT: Duration = Duration::from_secs(120);
const POLL: Duration = Duration::from_millis(200);
const CANCEL: &str = "-";

fn dir() -> PathBuf {
    let base = std::env::var_os("XDG_RUNTIME_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(std::env::temp_dir);
    base.join("bledrop")
}

fn wanted_path() -> PathBuf {
    dir().join("code_wanted")
}

fn answer_path() -> PathBuf {
    dir().join("code")
}

/// Written whole or not at all, readable only by this user, in a directory only it can open.
fn write_private(path: &std::path::Path, text: &str) -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt;
    fs::create_dir_all(dir()).map_err(|e| e.to_string())?;
    let _ = fs::set_permissions(dir(), fs::Permissions::from_mode(0o700));
    bledrop_host::write_private(path, text.as_bytes())
}

/// Lines for `bledropd status` while a send waits for a code; empty otherwise.
pub fn status_lines() -> String {
    fs::read_to_string(wanted_path())
        .ok()
        .map_or(String::new(), |raw| status_of(&raw))
}

fn status_of(wanted: &str) -> String {
    let mut lines = wanted.lines();
    let name = lines.next().unwrap_or("").trim();
    let again = lines.next() == Some("again");
    if name.is_empty() {
        return String::new();
    }
    format!("\ncode_wanted={name}\ncode_again={again}")
}

fn wanted_file(name: &str, again: bool) -> String {
    // A name never spans lines in the file: `status` reads the first one.
    let shown: String = name.chars().filter(|c| !c.is_control()).collect();
    format!("{shown}\n{}\n", if again { "again" } else { "first" })
}

/// Digits and spaces, with a digit: what the receiver shows, as typed. The send itself parses it.
fn looks_like_code(code: &str) -> bool {
    code.chars().all(|c| c.is_ascii_digit() || c == ' ') && code.chars().any(|c| c.is_ascii_digit())
}

/// Waits for the code typed for `name`: None when cancelled, or after the code's life on the
/// receiver. Blocks: call it off the async runtime.
pub fn ask(name: &str, again: bool) -> Option<String> {
    let _ = fs::remove_file(answer_path());
    if let Err(e) = write_private(&wanted_path(), &wanted_file(name, again)) {
        eprintln!("bledropd: can't ask for the code: {e}");
        return None;
    }
    let started = Instant::now();
    let typed = loop {
        if let Ok(typed) = fs::read_to_string(answer_path()) {
            let _ = fs::remove_file(answer_path());
            break Some(typed.trim().to_string()).filter(|t| t != CANCEL && !t.is_empty());
        }
        if started.elapsed() > WAIT || !wanted_path().exists() {
            break None;
        }
        std::thread::sleep(POLL);
    };
    let _ = fs::remove_file(wanted_path());
    typed
}

/// `bledropd code DIGITS` / `--cancel`: the answer for the send waiting for one.
pub fn answer(code: Option<&str>) -> Result<(), String> {
    if !wanted_path().exists() {
        return Err("bledropd: no send is waiting for a code".into());
    }
    let text = match code {
        Some(code) if looks_like_code(code) => code,
        Some(_) => return Err("bledropd: a code is the 6 digits the receiver shows".into()),
        None => CANCEL,
    };
    write_private(&answer_path(), text)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn status_names_the_receiver_and_whether_it_is_asked_again() {
        assert_eq!(
            status_of(&wanted_file("Pixel", false)),
            "\ncode_wanted=Pixel\ncode_again=false"
        );
        assert_eq!(
            status_of(&wanted_file("Pixel", true)),
            "\ncode_wanted=Pixel\ncode_again=true"
        );
        assert_eq!(status_of(""), "");
    }

    #[test]
    fn a_name_cannot_add_status_lines() {
        let status = status_of(&wanted_file("Evil\nreceive=false", false));
        assert_eq!(status, "\ncode_wanted=Evilreceive=false\ncode_again=false");
    }

    #[test]
    fn only_digits_and_spaces_go_to_the_send() {
        assert!(looks_like_code("123456"));
        assert!(looks_like_code("123 456"));
        assert!(!looks_like_code(""));
        assert!(!looks_like_code("   "));
        assert!(!looks_like_code("12a456"));
        assert!(!looks_like_code("-"));
    }
}
