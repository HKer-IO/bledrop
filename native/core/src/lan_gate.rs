//! Who a receiver lets in over the local network (`SPEC.md` §4.1), with no sockets: every
//! receiver brings its own listener and asks this. One policy for all of them.
//!
//! - INFO gives each GATT reader a token, good once for [`TOKEN_LIFE`]. Reads from one peer
//!   within [`ONE_READ`] are one GATT connection's (a long read in parts) and see one token.
//! - A connection is taken only from a private source in a subnet listened on, and at most
//!   [`PENDING`] (and [`PENDING_PER_SOURCE`] from one source) may still owe their preamble.
//! - [`SLOTS`] sessions at once. Without a good token: one per source, and only into a free
//!   slot. With one: always, closing the oldest session that had none when all are taken.
//!
//! Each method has an `_at` form taking `now`, for the tests; the plain form uses the clock.

use std::collections::HashMap;
use std::net::IpAddr;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use crate::v3::{self, Lan, PREAMBLE_LEN, TOKEN_LEN};

/// How long a token INFO gave out admits a connection.
pub const TOKEN_LIFE: Duration = Duration::from_secs(60);
/// Reads this close together from one peer see one token.
pub const ONE_READ: Duration = Duration::from_secs(5);
/// The preamble must come this soon after the connect. The listener enforces it.
pub const PREAMBLE_WAIT: Duration = Duration::from_secs(2);
/// Sessions at once over TCP.
pub const SLOTS: usize = 4;
/// Connections still owing their preamble, at once, and from any one source.
pub const PENDING: usize = 32;
pub const PENDING_PER_SOURCE: usize = 2;

type Token = [u8; TOKEN_LEN];

/// A connection let in to read its preamble. Give it back with [`LanGate::admit`] or
/// [`LanGate::gone`], once.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct Ticket(pub u64);

/// A session's place. Give it back with [`LanGate::free`].
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct Slot(pub u64);

/// A session let in.
#[derive(Debug, PartialEq, Eq)]
pub struct Admitted {
    pub slot: Slot,
    /// It showed a good token: ANON and PAIR are taken. Without, only PAIRED and RESUME.
    pub near: bool,
    /// A session without a token that must be closed now, to make room.
    pub evict: Option<Slot>,
}

#[derive(Default)]
pub struct LanGate {
    inner: Mutex<Inner>,
}

#[derive(Default)]
struct Inner {
    /// Set while listening: the port, and the addresses with their prefix lengths.
    port: Option<u16>,
    nets: Vec<(IpAddr, u8)>,
    given: HashMap<Token, (String, Instant)>,
    pending: HashMap<u64, IpAddr>,
    slots: Vec<(Slot, IpAddr, bool)>,
    next: u64,
}

impl Inner {
    fn next(&mut self) -> u64 {
        self.next += 1;
        self.next
    }
}

impl LanGate {
    fn lock(&self) -> std::sync::MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }

    /// Listening on `port` at `nets` (best first; at most [`v3::LAN_ADDRS`] go in INFO).
    /// Empty `nets` is the same as [`Self::stopped`].
    pub fn listening(&self, port: u16, nets: Vec<(IpAddr, u8)>) {
        let mut inner = self.lock();
        let nets: Vec<_> = nets
            .into_iter()
            .filter(|(ip, _)| v3::is_lan_address(ip))
            .collect();
        inner.port = (!nets.is_empty() && port != 0).then_some(port);
        inner.nets = nets;
    }

    /// No longer listening: INFO drops its LAN block. Sessions already in keep their slots.
    pub fn stopped(&self) {
        let mut inner = self.lock();
        inner.port = None;
        inner.nets.clear();
        inner.given.clear();
    }

    pub fn is_listening(&self) -> bool {
        self.lock().port.is_some()
    }

    /// INFO's `lan` block for a read by `peer` (a GATT peer's name for itself on this side:
    /// an address or a CoreBluetooth identifier), with its token; None while not listening.
    pub fn block_for(&self, peer: &str) -> Option<Lan> {
        self.block_for_at(peer, Instant::now())
    }

    pub fn block_for_at(&self, peer: &str, now: Instant) -> Option<Lan> {
        let mut inner = self.lock();
        let port = inner.port?;
        inner
            .given
            .retain(|_, (_, at)| now.saturating_duration_since(*at) < TOKEN_LIFE);
        let recent = inner
            .given
            .iter()
            .filter(|(_, (p, at))| p == peer && now.saturating_duration_since(*at) < ONE_READ)
            .max_by_key(|(_, (_, at))| *at)
            .map(|(t, _)| *t);
        let token = match recent {
            Some(token) => token,
            None => {
                let token = v3::new_token().ok()?;
                inner.given.insert(token, (peer.to_string(), now));
                token
            }
        };
        Some(Lan {
            token,
            port,
            addrs: inner
                .nets
                .iter()
                .map(|(a, _)| *a)
                .take(v3::LAN_ADDRS)
                .collect(),
        })
    }

    /// INFO as served to `peer`: `base` (its first 20 bytes) with LAN and the block while
    /// listening, without them otherwise.
    pub fn info_for(&self, base: &v3::Info, peer: &str) -> Vec<u8> {
        base.serve(self.block_for(peer).as_ref())
    }

    /// A connection from `source` arrived: a ticket to read its preamble, or None to close it.
    pub fn arrive(&self, source: IpAddr) -> Option<Ticket> {
        let mut inner = self.lock();
        let local = v3::is_lan_address(&source)
            && inner
                .nets
                .iter()
                .any(|(net, prefix)| same_subnet(net, &source, *prefix));
        let mine = inner.pending.values().filter(|s| **s == source).count();
        if !local || mine >= PENDING_PER_SOURCE || inner.pending.len() >= PENDING {
            return None;
        }
        let id = inner.next();
        inner.pending.insert(id, source);
        Some(Ticket(id))
    }

    /// The preamble did not come, or did not read: the ticket goes back.
    pub fn gone(&self, ticket: Ticket) {
        self.lock().pending.remove(&ticket.0);
    }

    /// The preamble came: spends its token, and takes a slot, or None to close it. The
    /// ticket goes back either way.
    pub fn admit(&self, ticket: Ticket, preamble: &[u8]) -> Option<Admitted> {
        self.admit_at(ticket, preamble, Instant::now())
    }

    pub fn admit_at(&self, ticket: Ticket, preamble: &[u8], now: Instant) -> Option<Admitted> {
        let mut inner = self.lock();
        let source = inner.pending.remove(&ticket.0)?;
        let bytes: &[u8; PREAMBLE_LEN] = preamble.try_into().ok()?;
        let token = v3::read_preamble(bytes)?;
        let near = match token {
            Some(t) => inner
                .given
                .remove(&t)
                .is_some_and(|(_, at)| now.saturating_duration_since(at) < TOKEN_LIFE),
            None => false,
        };
        if !near && inner.slots.iter().any(|(_, s, n)| !n && *s == source) {
            return None;
        }
        let mut evict = None;
        if inner.slots.len() >= SLOTS {
            if !near {
                return None;
            }
            let oldest = inner.slots.iter().position(|(_, _, n)| !n)?;
            evict = Some(inner.slots.remove(oldest).0);
        }
        let slot = Slot(inner.next());
        inner.slots.push((slot, source, near));
        Some(Admitted { slot, near, evict })
    }

    /// A session ended (or was evicted): its slot goes back.
    pub fn free(&self, slot: Slot) {
        self.lock().slots.retain(|(s, _, _)| *s != slot);
    }
}

pub fn same_subnet(a: &IpAddr, b: &IpAddr, prefix: u8) -> bool {
    match (a, b) {
        (IpAddr::V4(a), IpAddr::V4(b)) => {
            let mask = if prefix == 0 {
                0
            } else {
                u32::MAX << (32 - prefix.min(32))
            };
            u32::from(*a) & mask == u32::from(*b) & mask
        }
        (IpAddr::V6(a), IpAddr::V6(b)) => {
            let mask = if prefix == 0 {
                0
            } else {
                u128::MAX << (128 - prefix.min(128))
            };
            u128::from(*a) & mask == u128::from(*b) & mask
        }
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ip(s: &str) -> IpAddr {
        s.parse().unwrap()
    }

    fn gate() -> LanGate {
        let g = LanGate::default();
        g.listening(
            40000,
            vec![(ip("192.168.1.27"), 24), (ip("fd00:1::27"), 64)],
        );
        g
    }

    fn with(token: &Token) -> Vec<u8> {
        v3::preamble(Some(token)).to_vec()
    }

    fn without() -> Vec<u8> {
        v3::preamble(None).to_vec()
    }

    #[test]
    fn subnets_match_by_prefix() {
        assert!(same_subnet(&ip("192.168.1.27"), &ip("192.168.1.200"), 24));
        assert!(!same_subnet(&ip("192.168.1.27"), &ip("192.168.2.1"), 24));
        assert!(same_subnet(&ip("fd00:1::5"), &ip("fd00:1::9"), 64));
        assert!(!same_subnet(&ip("192.168.1.27"), &ip("fd00::1"), 24));
    }

    #[test]
    fn info_carries_lan_only_while_listening() {
        let g = gate();
        let base = v3::Info {
            flags: v3::FLAG_UNPAIRED | v3::FLAG_PAIRING,
            psm: 192,
            device_id: [7; 16],
        };
        let served = g.info_for(&base, "peer");
        assert_eq!(served[1] & v3::FLAG_LAN, v3::FLAG_LAN);
        let lan = Lan::parse(&served).unwrap().unwrap();
        assert_eq!((lan.port, lan.addrs.len()), (40000, 2));
        g.stopped();
        assert_eq!(g.info_for(&base, "peer"), base.serve(None));
    }

    #[test]
    fn one_gatt_connection_sees_one_token_and_a_new_one_its_own() {
        let g = gate();
        let t0 = Instant::now();
        let a = g.block_for_at("p", t0).unwrap().token;
        assert_eq!(
            g.block_for_at("p", t0 + Duration::from_secs(1))
                .unwrap()
                .token,
            a
        );
        assert_ne!(g.block_for_at("p", t0 + ONE_READ).unwrap().token, a);
        assert_ne!(g.block_for_at("q", t0).unwrap().token, a);
    }

    #[test]
    fn a_token_admits_once_within_its_life() {
        let g = gate();
        let t0 = Instant::now();
        let token = g.block_for_at("p", t0).unwrap().token;
        let t = g.arrive(ip("192.168.1.50")).unwrap();
        let a = g
            .admit_at(t, &with(&token), t0 + Duration::from_secs(10))
            .unwrap();
        assert!(a.near);
        // Spent: the same token again is a connection without one.
        let t = g.arrive(ip("192.168.1.51")).unwrap();
        assert!(
            !g.admit_at(t, &with(&token), t0 + Duration::from_secs(11))
                .unwrap()
                .near
        );
        // Too old.
        let late = g.block_for_at("r", t0).unwrap().token;
        let t = g.arrive(ip("192.168.1.52")).unwrap();
        assert!(!g.admit_at(t, &with(&late), t0 + TOKEN_LIFE).unwrap().near);
    }

    #[test]
    fn strangers_and_bad_preambles_are_closed() {
        let g = gate();
        assert!(g.arrive(ip("192.168.2.9")).is_none(), "another subnet");
        assert!(g.arrive(ip("8.8.8.8")).is_none(), "not private");
        let t = g.arrive(ip("192.168.1.9")).unwrap();
        assert!(g.admit(t, b"HTTP/1.1 200").is_none(), "bad magic");
        assert!(g.admit(t, &without()).is_none(), "a ticket goes back once");
        let stopped = LanGate::default();
        assert!(stopped.arrive(ip("192.168.1.9")).is_none(), "not listening");
    }

    #[test]
    fn preambles_owed_are_bounded_per_source() {
        let g = gate();
        let a = g.arrive(ip("192.168.1.9")).unwrap();
        let _b = g.arrive(ip("192.168.1.9")).unwrap();
        assert!(g.arrive(ip("192.168.1.9")).is_none());
        g.gone(a);
        assert!(g.arrive(ip("192.168.1.9")).is_some());
    }

    #[test]
    fn without_a_token_one_session_per_source_and_never_an_eviction() {
        let g = gate();
        let t = g.arrive(ip("192.168.1.9")).unwrap();
        let first = g.admit(t, &without()).unwrap();
        assert!(!first.near);
        let t = g.arrive(ip("192.168.1.9")).unwrap();
        assert!(g.admit(t, &without()).is_none());
        g.free(first.slot);
        let t = g.arrive(ip("192.168.1.9")).unwrap();
        assert!(g.admit(t, &without()).is_some());
        for n in 10..13 {
            let t = g.arrive(ip(&format!("192.168.1.{n}"))).unwrap();
            assert!(g.admit(t, &without()).is_some());
        }
        let t = g.arrive(ip("192.168.1.20")).unwrap();
        assert!(g.admit(t, &without()).is_none(), "full");
    }

    #[test]
    fn a_token_closes_the_oldest_session_without_one() {
        let g = gate();
        let mut held = Vec::new();
        for n in 10..14 {
            let t = g.arrive(ip(&format!("192.168.1.{n}"))).unwrap();
            held.push(g.admit(t, &without()).unwrap().slot);
        }
        let token = g.block_for("p").unwrap().token;
        let t = g.arrive(ip("192.168.1.50")).unwrap();
        let a = g.admit(t, &with(&token)).unwrap();
        assert_eq!((a.near, a.evict), (true, Some(held[0])));
        // All four with tokens: the newcomer is closed.
        let g = gate();
        for n in 10..14 {
            let token = g.block_for(&format!("p{n}")).unwrap().token;
            let t = g.arrive(ip(&format!("192.168.1.{n}"))).unwrap();
            assert!(g.admit(t, &with(&token)).unwrap().near);
        }
        let token = g.block_for("late").unwrap().token;
        let t = g.arrive(ip("192.168.1.50")).unwrap();
        assert!(g.admit(t, &with(&token)).is_none());
    }
}
