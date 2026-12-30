//! This PC's addresses for the TCP listener (`SPEC.md` §4.1): private IPv4 and
//! unique-local IPv6 addresses on adapters that are up and connected to a network Windows
//! calls Private. Public and domain networks are left out.

use std::collections::HashSet;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

use bledrop_core::v3;
use windows::core::GUID;
use windows::Win32::NetworkManagement::IpHelper::{
    GetAdaptersAddresses, GAA_FLAG_SKIP_ANYCAST, GAA_FLAG_SKIP_DNS_SERVER, GAA_FLAG_SKIP_MULTICAST,
    IP_ADAPTER_ADDRESSES_LH,
};
use windows::Win32::NetworkManagement::Ndis::IfOperStatusUp;
use windows::Win32::Networking::NetworkListManager::{
    INetworkConnection, INetworkListManager, NetworkListManager, NLM_NETWORK_CATEGORY_PRIVATE,
};
use windows::Win32::Networking::WinSock::{
    AF_INET, AF_INET6, AF_UNSPEC, SOCKADDR_IN, SOCKADDR_IN6,
};
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CLSCTX_ALL, COINIT_MULTITHREADED,
};

/// IANA ifType: Wi-Fi and Ethernet rank first.
const IF_TYPE_ETHERNET: u32 = 6;
const IF_TYPE_WIFI: u32 = 71;

/// The adapters connected to a Private network, by adapter GUID.
fn private_adapters() -> HashSet<GUID> {
    let mut out = HashSet::new();
    unsafe {
        // S_FALSE when this thread already joined the MTA: either way COM is usable.
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
        let Ok(nlm) =
            CoCreateInstance::<_, INetworkListManager>(&NetworkListManager, None, CLSCTX_ALL)
        else {
            eprintln!(
                "sidepass: cannot ask Windows which networks are private; not listening on any"
            );
            return out;
        };
        let Ok(connections) = nlm.GetNetworkConnections() else {
            return out;
        };
        loop {
            let mut got: [Option<INetworkConnection>; 1] = [None];
            let mut fetched = 0u32;
            if connections.Next(&mut got, Some(&mut fetched)).is_err() || fetched == 0 {
                break;
            }
            let Some(conn) = got[0].take() else { break };
            let private = conn
                .GetNetwork()
                .and_then(|n| n.GetCategory())
                .is_ok_and(|c| c == NLM_NETWORK_CATEGORY_PRIVATE);
            if private {
                if let Ok(id) = conn.GetAdapterId() {
                    out.insert(id);
                }
            }
        }
    }
    out
}

/// "{xxxxxxxx-...}" as Windows names adapters, to a GUID.
fn adapter_guid(name: &str) -> Option<GUID> {
    crate::gatt::parse_guid(name)
}

/// This PC's private addresses and their prefixes, best first: at most [`v3::LAN_ADDRS`].
pub fn private_addresses() -> Vec<(IpAddr, u8)> {
    let private = private_adapters();
    if private.is_empty() {
        return Vec::new();
    }
    let flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER;
    let mut size: u32 = 16 * 1024;
    let mut buf: Vec<u64> = Vec::new();
    let mut ok = false;
    for _ in 0..3 {
        buf = vec![0u64; (size as usize).div_ceil(8)];
        let rc = unsafe {
            GetAdaptersAddresses(
                AF_UNSPEC.0 as u32,
                flags,
                None,
                Some(buf.as_mut_ptr() as *mut IP_ADAPTER_ADDRESSES_LH),
                &mut size,
            )
        };
        if rc == 0 {
            ok = true;
            break;
        }
        // ERROR_BUFFER_OVERFLOW: `size` now says how much; anything else is a failure.
        if rc != 111 {
            break;
        }
    }
    if !ok {
        return Vec::new();
    }
    let mut out: Vec<(u8, IpAddr, u8)> = Vec::new();
    let mut adapter = buf.as_ptr() as *const IP_ADAPTER_ADDRESSES_LH;
    unsafe {
        while let Some(a) = adapter.as_ref() {
            adapter = a.Next;
            if a.OperStatus != IfOperStatusUp {
                continue;
            }
            let Some(id) = a
                .AdapterName
                .to_string()
                .ok()
                .as_deref()
                .and_then(adapter_guid)
            else {
                continue;
            };
            if !private.contains(&id) {
                continue;
            }
            let rank = if a.IfType == IF_TYPE_WIFI || a.IfType == IF_TYPE_ETHERNET {
                0
            } else {
                1
            };
            let mut unicast = a.FirstUnicastAddress;
            while let Some(u) = unicast.as_ref() {
                unicast = u.Next;
                let sa = u.Address.lpSockaddr;
                if sa.is_null() {
                    continue;
                }
                let ip = match (*sa).sa_family {
                    AF_INET => {
                        let v4 = &*(sa as *const SOCKADDR_IN);
                        IpAddr::V4(Ipv4Addr::from(u32::from_be(v4.sin_addr.S_un.S_addr)))
                    }
                    AF_INET6 => {
                        let v6 = &*(sa as *const SOCKADDR_IN6);
                        IpAddr::V6(Ipv6Addr::from(v6.sin6_addr.u.Byte))
                    }
                    _ => continue,
                };
                if v3::is_lan_address(&ip) {
                    out.push((rank, ip, u.OnLinkPrefixLength));
                }
            }
        }
    }
    out.sort_by_key(|(rank, ip, _)| (*rank, ip.is_ipv6()));
    out.dedup_by_key(|(_, ip, _)| *ip);
    out.into_iter()
        .take(v3::LAN_ADDRS)
        .map(|(_, ip, prefix)| (ip, prefix))
        .collect()
}
