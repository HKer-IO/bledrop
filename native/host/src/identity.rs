//! The receiver's name and config folder. v3 names a device by its `device_id`
//! (`pairs::device_id`); no key file is read or made.

use std::path::{Path, PathBuf};

use crate::protocol;

/// A receiver's name, as NAME serves it and as it advertises.
pub struct Identity {
    pub name: String,
    pub adv_name: String,
    pub name_bytes: Vec<u8>,
}

/// NAME's bytes and the advertised name for `name`.
pub fn named(name: &str) -> Identity {
    Identity {
        name_bytes: protocol::truncate_name(name),
        adv_name: protocol::adv_name_for(name),
        name: name.to_string(),
    }
}

/// What builds before v3 kept beside the config, and v3 reads none of: the keys, the pins,
/// the INFO senders kept by key fingerprint, and the record of who was told to pair again.
pub const OLD_KEYS: [&str; 6] = [
    "key.pem",
    "mlkem.key",
    "mldsa.key",
    "pins.json",
    "v3_known.json",
    "pair_again_told.json",
];

/// Deletes [`OLD_KEYS`] from `dir`, so no private key is left unused on disk. Only those
/// names: a file that is not there is no error, and a failure is logged, never fatal.
pub fn drop_old_keys(dir: &Path) {
    for name in OLD_KEYS {
        let path = dir.join(name);
        match std::fs::remove_file(&path) {
            Ok(()) => eprintln!("bledrop: removed {}, from before v3", path.display()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => eprintln!("bledrop: could not remove {}: {e}", path.display()),
        }
    }
}

pub fn config_dir(flag: Option<&Path>) -> PathBuf {
    if let Some(path) = flag {
        return path.to_path_buf();
    }
    config_home().join("bledrop")
}

/// `%APPDATA%` on Windows. Elsewhere `$XDG_CONFIG_HOME`, or `~/.config`.
pub fn config_home() -> PathBuf {
    if cfg!(windows) {
        if let Some(appdata) = std::env::var_os("APPDATA") {
            return PathBuf::from(appdata);
        }
    }
    if let Some(xdg) = std::env::var_os("XDG_CONFIG_HOME").filter(|v| !v.is_empty()) {
        return PathBuf::from(xdg);
    }
    std::env::var_os("HOME")
        .or_else(|| std::env::var_os("USERPROFILE"))
        .map(PathBuf::from)
        .unwrap_or_else(std::env::temp_dir)
        .join(".config")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn old_keys_go_and_everything_else_stays() {
        let dir = std::env::temp_dir().join(format!("bledrop-old-keys-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let kept = ["pairs.json", "device_id", "seen.json", "lan_port"];
        for name in OLD_KEYS.iter().chain(kept.iter()) {
            std::fs::write(dir.join(name), b"x").unwrap();
        }
        drop_old_keys(&dir);
        drop_old_keys(&dir); // nothing left to remove: no error
        for name in OLD_KEYS {
            assert!(!dir.join(name).exists(), "{name}");
        }
        for name in kept {
            assert!(dir.join(name).exists(), "{name}");
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn names_are_cut_to_valid_utf8_and_advertised_as_short_ascii() {
        let id = named(&"é🙂".repeat(20));
        assert!(id.name_bytes.len() <= 20);
        assert!(std::str::from_utf8(&id.name_bytes).is_ok_and(|cut| !cut.is_empty()));
        assert!(
            id.adv_name.is_ascii() && !id.adv_name.is_empty() && id.adv_name.len() <= 8,
            "{:?}",
            id.adv_name
        );
        let plain = named("Desk");
        assert_eq!(
            (plain.name_bytes.as_slice(), plain.adv_name.as_str()),
            (b"Desk".as_slice(), "Desk")
        );
    }
}
