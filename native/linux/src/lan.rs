//! v3 over the local network (SPEC.md §4.1): the listener is
//! `bledrop_host::lan`; Linux brings its private addresses.

use std::net::IpAddr;
use std::sync::Arc;

use bledrop_core::v3;
pub use bledrop_host::lan::LanGuard;
use tokio::sync::mpsc;

use crate::v3link::{Event, Shared};

/// Listens on this machine's private addresses. Dropping the guard stops it.
pub fn spawn(shared: Arc<Shared>, events: mpsc::UnboundedSender<Event>) -> LanGuard {
    bledrop_host::lan::spawn(shared, events, private_addresses)
}

/// This machine's private addresses, real interfaces first: at most [`v3::LAN_ADDRS`].
/// Container and VM bridges are left out: a sender would only time out on them.
fn private_addresses() -> Vec<(IpAddr, u8)> {
    let Ok(addrs) = nix::ifaddrs::getifaddrs() else {
        return Vec::new();
    };
    let mut out: Vec<(u8, IpAddr, u8)> = Vec::new();
    for a in addrs {
        let name = a.interface_name.as_str();
        if [
            "lo",
            "docker",
            "br-",
            "veth",
            "virbr",
            "vboxnet",
            "vmnet",
            "tun",
            "tap",
            "wg",
            "tailscale",
            "zt",
        ]
        .iter()
        .any(|p| name.starts_with(p))
        {
            continue;
        }
        let (Some(addr), Some(mask)) = (a.address, a.netmask) else {
            continue;
        };
        let (ip, prefix) =
            if let (Some(v4), Some(m)) = (addr.as_sockaddr_in(), mask.as_sockaddr_in()) {
                (IpAddr::V4(v4.ip()), u32::from(m.ip()).count_ones() as u8)
            } else if let (Some(v6), Some(m)) = (addr.as_sockaddr_in6(), mask.as_sockaddr_in6()) {
                (IpAddr::V6(v6.ip()), u128::from(m.ip()).count_ones() as u8)
            } else {
                continue;
            };
        if !v3::is_lan_address(&ip) {
            continue;
        }
        // Wi-Fi and Ethernet before anything else that is left.
        let rank = if name.starts_with("wl") || name.starts_with("en") || name.starts_with("eth") {
            0
        } else {
            1
        };
        out.push((rank, ip, prefix));
    }
    out.sort_by_key(|(rank, ip, _)| (*rank, ip.is_ipv6()));
    out.dedup_by_key(|(_, ip, _)| *ip);
    out.into_iter()
        .take(v3::LAN_ADDRS)
        .map(|(_, ip, prefix)| (ip, prefix))
        .collect()
}
