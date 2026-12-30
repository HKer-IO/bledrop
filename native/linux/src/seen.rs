//! Receivers this machine identified recently, by Bluetooth address.
//!
//! Identifying a receiver means connecting and reading its GATT, which takes 1.6–2.2 s for a
//! phone in the foreground and 7–15 s for one in the background, often failing (akyl,
//! 2026-12-22). A send used to identify every receiver it heard, one after another, before
//! choosing one. Phones keep a resolvable private address for about 15 minutes, so an address
//! identified within that time names the same receiver: a send can show it, or go straight to
//! it, without connecting first. A public address (a Mac, a PC) never rotates and is kept for
//! days: the connection it saves is the one a stock BlueZ drops on a busy Mac.
//!
//! The record is only a hint for where to go. A PAIRED v3 session authenticates the receiver,
//! and an ANON one trusts nothing anyway. A send that fails on a remembered address forgets
//! it, so the next one identifies afresh.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

/// How long an address stays trusted to name the same receiver. iOS and Android rotate their
/// resolvable private address about every 15 minutes.
pub const FRESH: Duration = Duration::from_secs(14 * 60);

/// How long a public address stays trusted. A Mac, a Linux PC or Windows advertises from its
/// fixed controller address, which never rotates: identified once, it needs no connection for
/// days, and the connection is what a stock BlueZ drops on a busy Mac. A receiver that moved
/// (a reinstall, a new PSM) is read again when its session fails.
pub const PUBLIC_KEPT: Duration = Duration::from_secs(7 * 24 * 3600);

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Seen {
    pub name: String,
    /// INFO's `device_id`, hex (`SPEC.md` §3).
    pub id: String,
    /// INFO as read, hex.
    pub info: String,
    /// Unix seconds when it was identified.
    pub at: u64,
    /// The address is public (fixed): kept for [`PUBLIC_KEPT`], not [`FRESH`].
    #[serde(default)]
    pub public: bool,
}

impl Seen {
    fn fresh_at(&self, now: u64) -> bool {
        let life = if self.public { PUBLIC_KEPT } else { FRESH };
        now.saturating_sub(self.at) < life.as_secs()
    }
}

pub fn path(last_path: &Path) -> PathBuf {
    last_path.with_file_name("seen.json")
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs())
}

fn load(path: &Path) -> HashMap<String, Seen> {
    std::fs::read_to_string(path)
        .ok()
        .and_then(|raw| serde_json::from_str(&raw).ok())
        .unwrap_or_default()
}

fn store(path: &Path, all: &HashMap<String, Seen>) {
    let _ = std::fs::write(path, serde_json::to_string(all).unwrap_or_default());
}

/// The receiver at `addr`, when it was identified within [`FRESH`] ([`PUBLIC_KEPT`] for a
/// public address).
pub fn get(path: &Path, addr: &str) -> Option<Seen> {
    get_at(path, addr, now())
}

fn get_at(path: &Path, addr: &str, now: u64) -> Option<Seen> {
    load(path).remove(addr).filter(|s| s.fresh_at(now))
}

/// The fresh addresses of the receiver whose device id starts with `prefix`.
pub fn addresses_of(path: &Path, prefix: &str) -> Vec<String> {
    addresses_of_at(path, prefix, now())
}

fn addresses_of_at(path: &Path, prefix: &str, now: u64) -> Vec<String> {
    load(path)
        .into_iter()
        .filter(|(_, s)| s.id.starts_with(prefix) && s.fresh_at(now))
        .map(|(addr, _)| addr)
        .collect()
}

/// Records what identifying `addr` found, and drops what has gone stale.
pub fn put(path: &Path, addr: &str, public: bool, name: &str, id: &str, info: &[u8]) {
    put_at(path, addr, public, name, id, info, now())
}

fn put_at(path: &Path, addr: &str, public: bool, name: &str, id: &str, info: &[u8], now: u64) {
    if bledrop_core::v3::Lan::parse(info).ok().flatten().is_some() {
        lan_put(&path.with_file_name("lan.json"), name, id, info, now);
    }
    let mut all = load(path);
    all.retain(|_, s| s.fresh_at(now));
    // A receiver has one address at a time: a new one replaces what it had.
    all.retain(|_, s| s.id != id);
    all.insert(
        addr.to_string(),
        Seen {
            name: name.to_string(),
            id: id.to_string(),
            info: hex::encode(info),
            at: now,
            public,
        },
    );
    store(path, &all);
}

/// How long INFO naming a receiver's place on the local network is kept, by its device id. A
/// desktop keeps its address and port for days; a stale one costs a send one refused or
/// unanswered TCP connect (1 s) before it scans as usual.
pub const LAN_KEPT: Duration = Duration::from_secs(7 * 24 * 3600);

/// The last INFO with a `lan` block from the receiver whose device id starts with `prefix`,
/// read within [`LAN_KEPT`], with its name. Unlike an address, it does not rotate.
pub fn lan_of(last_path: &Path, prefix: &str) -> Option<(String, Vec<u8>)> {
    lan_of_at(&last_path.with_file_name("lan.json"), prefix, now())
}

fn lan_of_at(path: &Path, prefix: &str, now: u64) -> Option<(String, Vec<u8>)> {
    load(path)
        .into_values()
        .filter(|s| s.id.starts_with(prefix) && now.saturating_sub(s.at) < LAN_KEPT.as_secs())
        .max_by_key(|s| s.at)
        .and_then(|s| Some((s.name, hex::decode(s.info).ok()?)))
}

fn lan_put(path: &Path, name: &str, id: &str, info: &[u8], now: u64) {
    let mut all = load(path);
    all.retain(|_, s| now.saturating_sub(s.at) < LAN_KEPT.as_secs());
    all.insert(
        id.to_string(),
        Seen {
            name: name.to_string(),
            id: id.to_string(),
            info: hex::encode(info),
            at: now,
            public: false,
        },
    );
    store(path, &all);
}

/// The kept network INFO of `id` did not reach it: scan for it next time.
pub fn lan_forget(last_path: &Path, id: &str) {
    let path = last_path.with_file_name("lan.json");
    let mut all = load(&path);
    if all.remove(id).is_some() {
        store(&path, &all);
    }
}

/// A send to `addr` failed: identify it again next time.
pub fn forget(path: &Path, addr: &str) {
    let mut all = load(path);
    if all.remove(addr).is_some() {
        store(path, &all);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fresh_path(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("bledrop-seen-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir.join("seen.json")
    }

    #[test]
    fn an_address_names_its_receiver_until_it_goes_stale() {
        let path = fresh_path("stale");
        put_at(
            &path,
            "58:73:DE:0D:81:E2",
            false,
            "Seeker",
            "0c66d39a",
            &[1, 2],
            1_000,
        );
        let seen = get_at(&path, "58:73:DE:0D:81:E2", 1_000 + 60).unwrap();
        assert_eq!(
            (seen.name.as_str(), seen.id.as_str(), seen.info.as_str()),
            ("Seeker", "0c66d39a", "0102")
        );
        assert_eq!(
            get_at(&path, "58:73:DE:0D:81:E2", 1_000 + FRESH.as_secs()),
            None
        );
        assert_eq!(get_at(&path, "67:8D:A3:BB:2B:D3", 1_000), None);
    }

    #[test]
    fn a_new_address_replaces_the_old_one_and_a_failure_forgets_it() {
        let path = fresh_path("moved");
        put_at(
            &path,
            "AA:AA:AA:AA:AA:AA",
            false,
            "Seeker",
            "0c66d39a",
            &[3],
            1_000,
        );
        put_at(
            &path,
            "BB:BB:BB:BB:BB:BB",
            false,
            "iPhone",
            "ca63c8e8",
            &[3],
            1_000,
        );
        put_at(
            &path,
            "CC:CC:CC:CC:CC:CC",
            false,
            "Seeker",
            "0c66d39a",
            &[3],
            1_100,
        );
        assert_eq!(get_at(&path, "AA:AA:AA:AA:AA:AA", 1_100), None);
        assert!(get_at(&path, "CC:CC:CC:CC:CC:CC", 1_100).is_some());
        assert!(get_at(&path, "BB:BB:BB:BB:BB:BB", 1_100).is_some());
        forget(&path, "CC:CC:CC:CC:CC:CC");
        assert_eq!(get_at(&path, "CC:CC:CC:CC:CC:CC", 1_100), None);
        // Stale entries go when anything is written.
        put_at(
            &path,
            "DD:DD:DD:DD:DD:DD",
            false,
            "Mac",
            "23385f21",
            &[3],
            1_000 + FRESH.as_secs(),
        );
        assert_eq!(load(&path).len(), 1);
    }

    #[test]
    fn a_public_address_is_kept_for_days_and_a_rotating_one_for_minutes() {
        let path = fresh_path("public");
        put_at(
            &path,
            "F8:4D:89:65:E2:C2",
            true,
            "Mac",
            "3d40575e",
            &[1],
            1_000,
        );
        put_at(
            &path,
            "5E:18:46:C7:0D:C1",
            false,
            "Seeker",
            "d2c16301",
            &[2],
            1_000,
        );
        let later = 1_000 + FRESH.as_secs() + 60;
        assert!(get_at(&path, "F8:4D:89:65:E2:C2", later).is_some());
        assert_eq!(get_at(&path, "5E:18:46:C7:0D:C1", later), None);
        assert_eq!(
            addresses_of_at(&path, "3d40", later),
            vec!["F8:4D:89:65:E2:C2".to_string()]
        );
        // A write keeps the public one and drops the stale rotating one.
        put_at(
            &path,
            "AA:AA:AA:AA:AA:AA",
            false,
            "iPad",
            "7e615eb9",
            &[3],
            later,
        );
        assert!(load(&path).contains_key("F8:4D:89:65:E2:C2"));
        assert!(!load(&path).contains_key("5E:18:46:C7:0D:C1"));
        assert_eq!(
            get_at(&path, "F8:4D:89:65:E2:C2", 1_000 + PUBLIC_KEPT.as_secs()),
            None
        );
        // A file from before the flag reads as rotating.
        let old: Seen =
            serde_json::from_str(r#"{"name":"Mac","id":"3d40","info":"01","at":5}"#).unwrap();
        assert!(!old.public);
    }

    #[test]
    fn where_a_receiver_listens_is_kept_by_id_for_days() {
        use bledrop_core::v3::{Info, Lan, TOKEN_LEN};
        let path = fresh_path("lan");
        let id = [0x3d; 16];
        let with_lan = Info {
            flags: 0,
            psm: 0x83,
            device_id: id,
        }
        .serve(Some(&Lan {
            token: [1; TOKEN_LEN],
            port: 41234,
            addrs: vec!["192.168.1.114".parse().unwrap()],
        }));
        let without = Info {
            flags: 0,
            psm: 0x83,
            device_id: [0x0c; 16],
        }
        .encode();
        put_at(
            &path,
            "AA:AA:AA:AA:AA:AA",
            false,
            "Mac",
            &hex::encode(id),
            &with_lan,
            1_000,
        );
        put_at(
            &path,
            "BB:BB:BB:BB:BB:BB",
            false,
            "Seeker",
            &hex::encode([0x0c; 16]),
            &without,
            1_000,
        );
        let lan = path.with_file_name("lan.json");
        // Past the address's 14 minutes, the place on the network is still known.
        let (name, info) = lan_of_at(&lan, "3d3d", 1_000 + FRESH.as_secs() + 1).unwrap();
        assert_eq!((name.as_str(), info), ("Mac", with_lan));
        assert_eq!(lan_of_at(&lan, "0c0c", 1_000), None);
        assert_eq!(lan_of_at(&lan, "3d3d", 1_000 + LAN_KEPT.as_secs()), None);
        lan_forget(&path, &hex::encode(id));
        assert_eq!(lan_of_at(&lan, "3d3d", 1_000), None);
    }
}
