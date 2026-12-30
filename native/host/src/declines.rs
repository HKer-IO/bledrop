//! Auto-decline (`SPEC.md` §5.4): a peer whose pairing requests or unpaired messages
//! the user declined three times in ten minutes is declined without asking, as AirDrop does.
//! A peer is its address (Bluetooth or IP) and its `from`, since neither is authenticated.
//! Paired messages are never declined here: the pair vouches for the sender.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

pub const LIMIT: usize = 3;
pub const WINDOW: Duration = Duration::from_secs(10 * 60);

#[derive(Default)]
pub struct Declines {
    seen: Mutex<HashMap<String, Vec<Instant>>>,
}

fn key(addr: &str, from: &str) -> String {
    format!("{addr}\u{0}{from}")
}

impl Declines {
    /// The user declined `from` at `addr`.
    pub fn record(&self, addr: &str, from: &str) {
        self.record_at(addr, from, Instant::now());
    }

    /// Whether `from` at `addr` is declined without asking now.
    pub fn blocked(&self, addr: &str, from: &str) -> bool {
        self.blocked_at(addr, from, Instant::now())
    }

    fn record_at(&self, addr: &str, from: &str, now: Instant) {
        let mut seen = self.seen.lock().unwrap();
        // Old entries go, so strangers cannot grow the map without end.
        seen.retain(|_, times| {
            times.retain(|t| now.duration_since(*t) < WINDOW);
            !times.is_empty()
        });
        seen.entry(key(addr, from)).or_default().push(now);
    }

    fn blocked_at(&self, addr: &str, from: &str, now: Instant) -> bool {
        let seen = self.seen.lock().unwrap();
        seen.get(&key(addr, from)).is_some_and(|times| {
            times
                .iter()
                .filter(|t| now.duration_since(**t) < WINDOW)
                .count()
                >= LIMIT
        })
    }
}

/// What an app calls when its user declines one message: the peer it came from, held for it.
#[derive(Clone)]
pub struct DeclineNote {
    declines: Arc<Declines>,
    addr: String,
    from: String,
}

impl DeclineNote {
    pub fn new(declines: Arc<Declines>, addr: &str, from: &str) -> Self {
        DeclineNote {
            declines,
            addr: addr.to_string(),
            from: from.to_string(),
        }
    }

    pub fn record(&self) {
        self.declines.record(&self.addr, &self.from);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn three_declines_in_ten_minutes_decline_that_peer_only() {
        let d = Declines::default();
        let t0 = Instant::now();
        for i in 0..2 {
            d.record_at("AA:BB", "Pixel", t0 + Duration::from_secs(i));
            assert!(!d.blocked_at("AA:BB", "Pixel", t0 + Duration::from_secs(i)));
        }
        d.record_at("AA:BB", "Pixel", t0 + Duration::from_secs(2));
        assert!(d.blocked_at("AA:BB", "Pixel", t0 + Duration::from_secs(3)));
        // Another name at that address, or that name elsewhere, is another peer.
        assert!(!d.blocked_at("AA:BB", "Laptop", t0 + Duration::from_secs(3)));
        assert!(!d.blocked_at("CC:DD", "Pixel", t0 + Duration::from_secs(3)));
    }

    #[test]
    fn declines_older_than_ten_minutes_do_not_count() {
        let d = Declines::default();
        let t0 = Instant::now();
        d.record_at("AA:BB", "Pixel", t0);
        d.record_at("AA:BB", "Pixel", t0 + Duration::from_secs(60));
        d.record_at("AA:BB", "Pixel", t0 + Duration::from_secs(120));
        assert!(d.blocked_at("AA:BB", "Pixel", t0 + WINDOW - Duration::from_secs(1)));
        assert!(!d.blocked_at("AA:BB", "Pixel", t0 + WINDOW + Duration::from_secs(1)));
    }

    #[test]
    fn old_peers_are_forgotten() {
        let d = Declines::default();
        let t0 = Instant::now();
        d.record_at("AA:BB", "Pixel", t0);
        d.record_at("CC:DD", "Other", t0 + WINDOW + Duration::from_secs(1));
        assert_eq!(1, d.seen.lock().unwrap().len());
    }
}
