//! Files: the item-name rule, the address rule for a bulk URL, and the words a
//! prompt shows for a files offer.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

use crate::protocol;

const CLOUD_META_V4: Ipv4Addr = Ipv4Addr::new(169, 254, 169, 254);
const CLOUD_META_V6: Ipv6Addr = Ipv6Addr::new(0xfd00, 0xec2, 0, 0, 0, 0, 0, 0x254);

#[derive(Clone, Debug)]
pub struct TransferLocation {
    pub via: String,
    pub url: Option<String>,
    /// Free text for the prompt. Not signed.
    pub note: Option<String>,
}

#[derive(Clone, Debug)]
pub struct TransferItem {
    pub name: String,
    pub size: u64,
    /// `None` when the sender left it out: the bulk tag alone vouches for the bytes.
    pub sha256: Option<Vec<u8>>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BulkUrlDecision {
    Reject,
    LocalConfirm,
}

/// Only an address literal on the local network is fetched from. A host name is refused
/// unresolved: a nearby sender serves from its own address, and a name would let anyone in
/// radio range point the receiver at a server of their choosing.
pub fn classify_bulk_http_url(url: &str) -> BulkUrlDecision {
    let Some((_scheme, host, is_ip)) = parse_host(url) else {
        return BulkUrlDecision::Reject;
    };
    if !is_ip {
        return BulkUrlDecision::Reject;
    }
    match host.parse::<IpAddr>() {
        Ok(addr) if !is_refused_ip(addr) && is_local_unicast_ip(addr) => {
            BulkUrlDecision::LocalConfirm
        }
        _ => BulkUrlDecision::Reject,
    }
}

pub fn parse_host(url: &str) -> Option<(String, String, bool)> {
    if !protocol::is_url(url) {
        return None;
    }
    // is_url admits only a lowercase scheme.
    let (scheme, rest) = url.split_once("://")?;
    // Userinfo forbidden.
    let authority_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let authority = &rest[..authority_end];
    if authority.is_empty() || authority.contains('@') {
        return None;
    }
    let host = if let Some(inner) = authority.strip_prefix('[') {
        let end = inner.find(']')?;
        inner[..end].to_string()
    } else if authority.matches(':').count() == 1 {
        authority
            .rsplit_once(':')
            .map(|(h, _)| h.to_string())
            .unwrap_or_else(|| authority.to_string())
    } else {
        authority.to_string()
    };
    let is_ip = host.parse::<IpAddr>().is_ok();
    let host = if is_ip {
        host
    } else {
        host.to_ascii_lowercase()
    };
    Some((scheme.to_string(), host, is_ip))
}

fn is_refused_ip(addr: IpAddr) -> bool {
    match addr {
        IpAddr::V4(v4) => {
            v4.is_loopback() || v4.is_unspecified() || v4.is_multicast() || v4 == CLOUD_META_V4
        }
        IpAddr::V6(v6) => {
            if let Some(v4) = v6.to_ipv4_mapped() {
                return is_refused_ip(IpAddr::V4(v4));
            }
            v6.is_loopback() || v6.is_unspecified() || v6.is_multicast() || v6 == CLOUD_META_V6
        }
    }
}

fn is_local_unicast_ip(addr: IpAddr) -> bool {
    if is_refused_ip(addr) {
        return false;
    }
    match addr {
        // 100.64.0.0/10 is shared address space (RFC 6598), which overlay networks also use.
        IpAddr::V4(v4) => {
            v4.is_private()
                || v4.is_link_local()
                || (v4.octets()[0] == 100 && v4.octets()[1] & 0xc0 == 64)
        }
        IpAddr::V6(v6) => {
            if let Some(v4) = v6.to_ipv4_mapped() {
                return is_local_unicast_ip(IpAddr::V4(v4));
            }
            // Unique local (fc00::/7) or link-local (fe80::/10)
            let octets = v6.octets();
            (octets[0] & 0xfe) == 0xfc || (octets[0] == 0xfe && (octets[1] & 0xc0) == 0x80)
        }
    }
}

pub fn offer_summary(
    kind: &str,
    secret_chars: Option<u64>,
    items: Option<&[TransferItem]>,
    at: &[TransferLocation],
    total: u64,
) -> String {
    let locs: Vec<String> = at
        .iter()
        .map(|loc| match &loc.url {
            Some(u) if !u.is_empty() => format!("{} {}", loc.via, u),
            _ => loc.via.clone(),
        })
        .collect();
    let locs = locs.join(", ");
    if kind == "secret" {
        format!(
            "secret transfer ({} chars, {} bytes) via {locs}",
            secret_chars.unwrap_or(0),
            total
        )
    } else {
        let names = items
            .unwrap_or(&[])
            .iter()
            .map(|it| format!("{} ({})", it.name, it.size))
            .collect::<Vec<_>>()
            .join(", ");
        format!("files transfer [{names}] ({total} bytes) via {locs}")
    }
}

pub fn bad_item_name(name: &str) -> bool {
    name.is_empty()
        || name.contains('/')
        || name.contains('\\')
        || name.contains('\0')
        || name.contains("..")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn offer_summary_words_the_offer() {
        let loc = |via: &str, url: Option<&str>| TransferLocation {
            via: via.into(),
            url: url.map(str::to_string),
            note: None,
        };
        let file = |name: &str, size: u64| TransferItem {
            name: name.into(),
            size,
            sha256: None,
        };
        let http = loc("http", Some("http://192.168.1.5:8000/x"));
        let l2cap = loc("l2cap", None);
        assert_eq!(
            offer_summary("secret", Some(14), None, &[http.clone(), l2cap.clone()], 42),
            "secret transfer (14 chars, 42 bytes) via http http://192.168.1.5:8000/x, l2cap"
        );
        let two = [file("a.jpg", 10), file("b.txt", 20)];
        assert_eq!(
            offer_summary("files", None, Some(&two), &[l2cap.clone()], 58),
            "files transfer [a.jpg (10), b.txt (20)] (58 bytes) via l2cap"
        );
        assert_eq!(
            offer_summary("files", None, None, &[loc("http", Some(""))], 28),
            "files transfer [] (28 bytes) via http"
        );
    }

    /// `vectors/bulk-url.json`: the URLs a receiver fetches from, and the ones it refuses.
    #[test]
    fn bulk_urls_follow_the_address_rule() {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../../vectors/bulk-url.json");
        let v: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
        for case in v["address_cases"].as_array().unwrap() {
            let url = case["url"].as_str().unwrap();
            let got = match classify_bulk_http_url(url) {
                BulkUrlDecision::Reject => "reject",
                BulkUrlDecision::LocalConfirm => "local_confirm",
            };
            assert_eq!(
                got,
                case["decision"].as_str().unwrap(),
                "url={url} note={:?}",
                case.get("note")
            );
        }
    }
}
