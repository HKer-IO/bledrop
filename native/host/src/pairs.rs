//! `pairs.json` in the config folder: v3 pair records (SPEC.md §6), and `device_id`,
//! this install's 16 random bytes for INFO and pairing.
//!
//! One record per peer `device_id`, whichever side asked: a pairing gives trust both ways.
//! A record is replaced only by a new pairing, and removed only by the user.

use std::fs;
use std::path::Path;

use bledrop_core::noise::PSK_LEN;
use bledrop_core::pair::DEVICE_ID_LEN;
use serde_json::{json, Map, Value};

#[derive(Clone, PartialEq, Eq)]
pub struct Pair {
    pub device_id: [u8; DEVICE_ID_LEN],
    /// The name the peer gave when pairing: what prompts call it, whatever `from` says later.
    pub name: String,
    pub psk: [u8; PSK_LEN],
    /// Seconds since the Unix epoch.
    pub created: u64,
    /// Files from this peer are fetched with no prompt (`SPEC.md` §8.5). Off until the
    /// user turns it on; a new pairing starts with it off.
    pub auto_files: bool,
}

impl std::fmt::Debug for Pair {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Pair")
            .field("device_id", &hex::encode(self.device_id))
            .field("name", &self.name)
            .finish()
    }
}

/// This install's `device_id`, made on first use and kept in `path`.
pub fn device_id(path: &Path) -> Result<[u8; DEVICE_ID_LEN], String> {
    if let Ok(raw) = fs::read_to_string(path) {
        if let Some(id) = hex::decode(raw.trim())
            .ok()
            .and_then(|b| <[u8; DEVICE_ID_LEN]>::try_from(b).ok())
        {
            return Ok(id);
        }
    }
    let id = bledrop_core::v3::new_device_id().map_err(|e| e.0.to_string())?;
    crate::write_private(path, format!("{}\n", hex::encode(id)).as_bytes())?;
    Ok(id)
}

fn parse(device_id: &str, v: &Value) -> Option<Pair> {
    Some(Pair {
        device_id: hex::decode(device_id).ok()?.try_into().ok()?,
        name: v.get("name")?.as_str()?.to_string(),
        psk: hex::decode(v.get("psk")?.as_str()?).ok()?.try_into().ok()?,
        created: v.get("created").and_then(Value::as_u64).unwrap_or(0),
        auto_files: v
            .get("auto_files")
            .and_then(Value::as_bool)
            .unwrap_or(false),
    })
}

fn read(path: &Path) -> Map<String, Value> {
    fs::read_to_string(path)
        .ok()
        .and_then(|raw| serde_json::from_str::<Value>(&raw).ok())
        .and_then(|root| root.get("pairs").and_then(Value::as_object).cloned())
        .unwrap_or_default()
}

/// As [`read`], for a change: a file that is there and does not read as pairs is an error,
/// so a damaged `pairs.json` is never written over with only the new record.
fn read_for_change(path: &Path) -> Result<Map<String, Value>, String> {
    let raw = match fs::read_to_string(path) {
        Ok(raw) => raw,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Map::new()),
        Err(e) => return Err(format!("{}: {e}", path.display())),
    };
    serde_json::from_str::<Value>(&raw)
        .ok()
        .and_then(|root| root.get("pairs").and_then(Value::as_object).cloned())
        .ok_or_else(|| {
            format!(
                "{} does not read as pairs; fix or move it, then pair again",
                path.display()
            )
        })
}

/// Every record that reads cleanly, oldest first.
pub fn all(path: &Path) -> Vec<Pair> {
    let mut pairs: Vec<Pair> = read(path)
        .iter()
        .filter_map(|(id, v)| parse(id, v))
        .collect();
    pairs.sort_by_key(|p| p.created);
    pairs
}

pub fn get(path: &Path, device_id: &[u8; DEVICE_ID_LEN]) -> Option<Pair> {
    let id = hex::encode(device_id);
    read(path).get(&id).and_then(|v| parse(&id, v))
}

/// Stores a new pairing, replacing any record for the same peer.
pub fn put(path: &Path, pair: &Pair) -> Result<(), String> {
    let mut pairs = read_for_change(path)?;
    let mut record =
        json!({"name": pair.name, "psk": hex::encode(pair.psk), "created": pair.created});
    if pair.auto_files {
        record["auto_files"] = Value::Bool(true);
    }
    pairs.insert(hex::encode(pair.device_id), record);
    write(path, pairs)
}

/// Turns auto-accept for files on or off for the records [`remove`] would match. Returns
/// their names.
pub fn set_auto_files(path: &Path, prefix: &str, on: bool) -> Result<Vec<String>, String> {
    let mut pairs = read_for_change(path)?;
    let mut names = Vec::new();
    for (id, v) in pairs.iter_mut() {
        if !matches(id, v, prefix) {
            continue;
        }
        let Some(record) = v.as_object_mut() else {
            continue;
        };
        if on {
            record.insert("auto_files".into(), Value::Bool(true));
        } else {
            record.remove("auto_files");
        }
        names.extend(
            record
                .get("name")
                .and_then(Value::as_str)
                .map(str::to_string),
        );
    }
    if !names.is_empty() {
        write(path, pairs)?;
    }
    Ok(names)
}

/// A record whose `device_id` starts with `prefix` (hex), or whose name is `prefix`.
fn matches(id: &str, v: &Value, prefix: &str) -> bool {
    let needle = prefix.to_ascii_lowercase();
    (!needle.is_empty() && id.starts_with(&needle))
        || v.get("name").and_then(Value::as_str) == Some(prefix)
}

/// Removes the records whose `device_id` starts with `prefix` (hex), or whose name is
/// `prefix`. Returns the names removed.
pub fn remove(path: &Path, prefix: &str) -> Result<Vec<String>, String> {
    let mut pairs = read_for_change(path)?;
    let gone: Vec<String> = pairs
        .iter()
        .filter(|(id, v)| matches(id, v, prefix))
        .map(|(id, _)| id.clone())
        .collect();
    let names = gone
        .iter()
        .filter_map(|id| pairs.remove(id))
        .filter_map(|v| v.get("name")?.as_str().map(str::to_string))
        .collect();
    write(path, pairs)?;
    Ok(names)
}

fn write(path: &Path, pairs: Map<String, Value>) -> Result<(), String> {
    let mut body =
        serde_json::to_vec_pretty(&json!({ "pairs": pairs })).map_err(|e| e.to_string())?;
    body.push(b'\n');
    crate::write_private(path, &body)
}

pub fn now() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn records_are_kept_found_replaced_and_removed() {
        let dir = std::env::temp_dir().join(format!("bledrop-pairs-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let path = dir.join("pairs.json");
        assert!(all(&path).is_empty());
        let a = Pair {
            device_id: [0xaa; 16],
            name: "Pixel".into(),
            psk: [1; 32],
            created: 2,
            auto_files: false,
        };
        let b = Pair {
            device_id: [0xbb; 16],
            name: "Laptop".into(),
            psk: [2; 32],
            created: 1,
            auto_files: false,
        };
        put(&path, &a).unwrap();
        put(&path, &b).unwrap();
        assert_eq!(all(&path), vec![b.clone(), a.clone()]);
        let a2 = Pair {
            psk: [3; 32],
            created: 3,
            ..a.clone()
        };
        put(&path, &a2).unwrap();
        assert_eq!(get(&path, &[0xaa; 16]), Some(a2.clone()));
        // Auto-accept is per record, by id prefix or name, and only the named one changes.
        assert_eq!(
            set_auto_files(&path, "Pixel", true).unwrap(),
            vec!["Pixel".to_string()]
        );
        assert!(get(&path, &[0xaa; 16]).unwrap().auto_files);
        assert!(!get(&path, &[0xbb; 16]).unwrap().auto_files);
        assert!(set_auto_files(&path, "nobody", true).unwrap().is_empty());
        // A new pairing with the same peer starts with it off again.
        put(&path, &a2).unwrap();
        assert!(!get(&path, &[0xaa; 16]).unwrap().auto_files);
        set_auto_files(&path, "aaaa", true).unwrap();
        assert_eq!(
            set_auto_files(&path, "aaaa", false).unwrap(),
            vec!["Pixel".to_string()]
        );
        assert!(!fs::read_to_string(&path).unwrap().contains("auto_files"));
        assert_eq!(remove(&path, "bbbb").unwrap(), vec!["Laptop".to_string()]);
        assert_eq!(remove(&path, "Pixel").unwrap(), vec!["Pixel".to_string()]);
        assert!(remove(&path, "").unwrap().is_empty());
        assert!(all(&path).is_empty());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                fs::metadata(&path).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }

        let id_path = dir.join("device_id");
        let id = device_id(&id_path).unwrap();
        assert_eq!(device_id(&id_path).unwrap(), id);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_damaged_file_is_not_written_over() {
        let dir =
            std::env::temp_dir().join(format!("bledrop-pairs-damaged-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("pairs.json");
        let damaged = "{\"pairs\": {\"aa\": {\"name\": \"Pixel\",}}";
        fs::write(&path, damaged).unwrap();
        let p = Pair {
            device_id: [0xcc; 16],
            name: "New".into(),
            psk: [4; 32],
            created: 5,
            auto_files: false,
        };
        assert!(put(&path, &p).is_err());
        assert!(set_auto_files(&path, "Pixel", true).is_err());
        assert!(remove(&path, "Pixel").is_err());
        assert_eq!(fs::read_to_string(&path).unwrap(), damaged);
        let _ = fs::remove_dir_all(&dir);
    }
}
