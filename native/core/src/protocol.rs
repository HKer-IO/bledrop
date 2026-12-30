//! What every platform agrees on outside the v3 records: the service and NAME
//! characteristic, names, the message kinds and text rules, and which links
//! may open (SPEC.md).

pub const SERVICE_UUID: &str = "b1ed0000-7e57-4c1b-9a3d-5d2c0f1e8a01";
pub const NAME_UUID: &str = "b1ed0002-7e57-4c1b-9a3d-5d2c0f1e8a01";

pub const NAME_MAX: usize = 20;
const ADV_NAME_MAX: usize = 8;
pub const MAX_TEXT_CHARS: usize = 2000;
/// The longest `{"from","type",<type>}` JSON a [`Plaintext`] may be: what fit one 4096-byte
/// envelope before v3, kept so the text rules did not change.
const MAX_PLAINTEXT_JSON: usize = 4096 - (1 + 65 + 12 + 16);
pub const TYPE_TEXT: &str = "text";
pub const TYPE_URL: &str = "url";
pub const TYPE_SECRET: &str = "secret";
pub const TYPE_TRANSFER: &str = "transfer";

#[derive(Debug)]
pub struct ProtocolError(pub &'static str);

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Message {
    pub sender: String,
    pub kind: String,
    pub body: String,
}

pub fn truncate_name(name: &str) -> Vec<u8> {
    let raw = name.as_bytes();
    let mut end = raw.len().min(NAME_MAX);
    while end > 0 && !name.is_char_boundary(end) {
        end -= 1;
    }
    raw[..end].to_vec()
}

pub fn adv_name_for(name: &str) -> String {
    let ascii: String = name
        .chars()
        .filter(|c| c.is_ascii())
        .take(ADV_NAME_MAX)
        .collect();
    if ascii.is_empty() {
        "bledrop".to_string()
    } else {
        ascii
    }
}

/// A message that passed the sender rules (SPEC.md): its kind, sender and body.
pub struct Plaintext {
    pub kind: &'static str,
    from: String,
    body: String,
}

impl Plaintext {
    /// `url` when the trimmed text is one URL, `text` otherwise.
    pub fn new(from: &str, text: &str) -> Result<Self, ProtocolError> {
        let trimmed = text.trim_matches(['\t', '\n', '\x0b', '\x0c', '\r', ' ']);
        let (kind, body) = if is_url(trimmed) {
            (TYPE_URL, trimmed)
        } else {
            (TYPE_TEXT, text)
        };
        check_fields(from, kind, body)?;
        let quote = |s: &str| serde_json::to_string(s).expect("string to JSON");
        let json_len = format!(
            "{{\"from\":{},\"type\":\"{kind}\",\"{kind}\":{}}}",
            quote(from),
            quote(body)
        )
        .len();
        if json_len > MAX_PLAINTEXT_JSON {
            return Err(ProtocolError("envelope too large"));
        }
        Ok(Self {
            kind,
            from: from.to_string(),
            body: body.to_string(),
        })
    }

    /// `from` and the link, when this is a `"url"`.
    pub fn link(&self) -> Option<(&str, &str)> {
        (self.kind == TYPE_URL).then_some((self.from.as_str(), self.body.as_str()))
    }

    /// Who sent it, as typed.
    pub fn from(&self) -> &str {
        &self.from
    }

    /// The trimmed link or text.
    pub fn body(&self) -> &str {
        &self.body
    }
}

fn check_fields(sender: &str, kind: &str, body: &str) -> Result<(), ProtocolError> {
    if forbidden_from(sender) {
        return Err(ProtocolError("forbidden character in from"));
    }
    if kind == TYPE_TEXT && forbidden_text(body) {
        return Err(ProtocolError("forbidden character in text"));
    }
    let chars = body.chars().count();
    if chars == 0 || chars > MAX_TEXT_CHARS {
        return Err(ProtocolError("payload empty or too long"));
    }
    if kind == TYPE_URL && !is_url(body) {
        return Err(ProtocolError("not an http(s) URL"));
    }
    Ok(())
}

pub fn forbidden_from(s: &str) -> bool {
    s.chars().any(|c| {
        let cp = c as u32;
        cp <= 0x1f
            || (0x7f..=0x9f).contains(&cp)
            || matches!(
                cp,
                0x061c | 0x200e | 0x200f | 0x2028 | 0x2029 | 0x202a..=0x202e | 0x2066..=0x2069
            )
    })
}

pub fn forbidden_text(s: &str) -> bool {
    s.chars().any(|c| {
        let cp = c as u32;
        cp <= 0x08
            || cp == 0x0b
            || cp == 0x0c
            || (0x0e..=0x1f).contains(&cp)
            || (0x7f..=0x9f).contains(&cp)
    })
}

fn url_re() -> &'static regex::Regex {
    static RE: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
    RE.get_or_init(|| {
        regex::Regex::new(
            r"^https?://[A-Za-z0-9._~:\[\]!$&'()*+,;=%-]+(?:[/?#][A-Za-z0-9._~:/?#\[\]@!$&'()*+,;=%-]*)?$",
        )
        .expect("url regex")
    })
}

pub fn is_url(s: &str) -> bool {
    url_re().is_match(s)
}

pub fn url_authority(url: &str) -> Option<&str> {
    if !is_url(url) {
        return None;
    }
    let rest = if url.starts_with("https://") {
        &url[8..]
    } else {
        &url[7..]
    };
    let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let authority = &rest[..end];
    if authority.is_empty() {
        None
    } else {
        Some(authority)
    }
}

fn host_from_authority(authority: &str) -> &str {
    if let Some(rest) = authority.strip_prefix('[') {
        if let Some(end) = rest.find(']') {
            return &rest[..end];
        }
        return authority;
    }
    if authority.matches(':').count() == 1 {
        authority
            .rsplit_once(':')
            .map(|(h, _)| h)
            .unwrap_or(authority)
    } else {
        authority.split(':').next().unwrap_or(authority)
    }
}

/// Four dot-separated runs of one to three digits, in range or not.
fn is_dotted_quad(host: &str) -> bool {
    let mut n = 0;
    host.split('.').all(|p| {
        n += 1;
        (1..=3).contains(&p.len()) && p.bytes().all(|b| b.is_ascii_digit())
    }) && n == 4
}

pub fn is_openable_url(s: &str) -> bool {
    if !is_url(s) || !s.starts_with("https://") {
        return false;
    }
    let Some(authority) = url_authority(s) else {
        return false;
    };
    if authority.chars().count() > 64 {
        return false;
    }
    let host = host_from_authority(authority).to_ascii_lowercase();
    if host.is_empty() || host.contains(':') {
        return false;
    }
    if host == "localhost" || host.ends_with(".localhost") || host.ends_with(".local") {
        return false;
    }
    // A browser reads `127.1`, `0x7f.1` and `127.0.0.1.` as loopback, and decodes a
    // percent-encoded host: only a plain public DNS name opens for any sender.
    if host.contains('%') || host.split('.').any(str::is_empty) {
        return false;
    }
    if is_dotted_quad(&host) || numeric_label(host.rsplit('.').next().unwrap_or(&host)) {
        return false;
    }
    host.contains('.')
}

/// Why a link passes only the trusted-sender Open allowlist (`SPEC.md` §7.2), for the
/// lines a prompt shows about it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Reach {
    /// The link is `http://`: the page is not encrypted on its way.
    pub plain_http: bool,
    /// The host is on the local network: a private, link-local, shared or unique-local
    /// address, a single-label name, or a `.local` name.
    pub local: bool,
}

/// The trusted-sender Open allowlist (`SPEC.md` §7.2): whether a link from a sender whose
/// key is pinned may be opened, and why it differs from an ordinary `https://` link.
/// `None` when it may not be opened at all.
pub fn trusted_open(s: &str) -> Option<Reach> {
    if !is_url(s) {
        return None;
    }
    let authority = url_authority(s)?;
    if authority.chars().count() > 64 {
        return None;
    }
    let host = host_from_authority(authority).to_ascii_lowercase();
    // A browser decodes a percent-encoded host, and drops one trailing dot.
    if host.contains('%') {
        return None;
    }
    let host = host.strip_suffix('.').unwrap_or(&host);
    if host.is_empty() {
        return None;
    }
    let plain_http = s.starts_with("http://");
    let ip = if authority.starts_with('[') {
        Some(std::net::IpAddr::V6(host.parse().ok()?))
    } else if host.contains(':') || authority.matches(':').count() > 1 {
        return None;
    } else if numeric_label(host.rsplit('.').next().unwrap_or(host)) {
        // A browser reads a host whose last label is a number as an IPv4 address, in
        // forms (`2130706433`, `0x7f.1`, `010.0.0.1`) that would slip past the checks
        // below. Only the plain dotted quad is taken.
        Some(std::net::IpAddr::V4(strict_dotted_quad(host)?))
    } else {
        None
    };
    let local = match ip {
        Some(ip) => ip_reach(ip)?,
        None => {
            if host == "localhost" || host.ends_with(".localhost") {
                return None;
            }
            !host.contains('.') || host.ends_with(".local")
        }
    };
    Some(Reach { plain_http, local })
}

fn numeric_label(label: &str) -> bool {
    let hex = label
        .strip_prefix("0x")
        .or_else(|| label.strip_prefix("0X"));
    match hex {
        Some(h) => h.bytes().all(|b| b.is_ascii_hexdigit()),
        None => !label.is_empty() && label.bytes().all(|b| b.is_ascii_digit()),
    }
}

fn strict_dotted_quad(host: &str) -> Option<std::net::Ipv4Addr> {
    let parts: Vec<&str> = host.split('.').collect();
    if parts.len() != 4 {
        return None;
    }
    let mut octets = [0u8; 4];
    for (i, p) in parts.iter().enumerate() {
        if p.is_empty()
            || p.len() > 3
            || !p.bytes().all(|b| b.is_ascii_digit())
            || (p.len() > 1 && p.starts_with('0'))
        {
            return None;
        }
        octets[i] = p.parse().ok()?;
    }
    Some(std::net::Ipv4Addr::from(octets))
}

/// `Some(local)` for an address a trusted link may name, `None` for one it may not.
fn ip_reach(ip: std::net::IpAddr) -> Option<bool> {
    use std::net::IpAddr;
    match ip {
        IpAddr::V4(v4) => v4_reach(v4),
        IpAddr::V6(v6) => {
            if let Some(v4) = v6.to_ipv4_mapped() {
                return v4_reach(v4);
            }
            let seg = v6.segments();
            if v6.is_loopback() || v6.is_unspecified() || v6.is_multicast() {
                return None;
            }
            // fd00:ec2::254, a cloud metadata address.
            if seg == [0xfd00, 0x0ec2, 0, 0, 0, 0, 0, 0x0254] {
                return None;
            }
            let unique_local = seg[0] & 0xfe00 == 0xfc00;
            let link_local = seg[0] & 0xffc0 == 0xfe80;
            Some(unique_local || link_local)
        }
    }
}

fn v4_reach(v4: std::net::Ipv4Addr) -> Option<bool> {
    let o = v4.octets();
    if v4.is_loopback()
        || v4.is_unspecified()
        || v4.is_multicast()
        || v4.is_broadcast()
        || o[0] == 0
    {
        return None;
    }
    // 169.254.169.254, a cloud metadata address.
    if o == [169, 254, 169, 254] {
        return None;
    }
    let shared = o[0] == 100 && (o[1] & 0xc0) == 64;
    Some(v4.is_private() || v4.is_link_local() || shared)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_trusted_sender_allowlist_opens_local_and_plain_links_and_never_this_machine() {
        let open = |s: &str| trusted_open(s).map(|r| (r.plain_http, r.local));
        // Ordinary https opens for anyone, and also here.
        assert_eq!(open("https://example.com/"), Some((false, false)));
        // Local network and plain http, with why.
        assert_eq!(open("http://192.168.1.50:8080/"), Some((true, true)));
        assert_eq!(open("https://10.0.0.2/"), Some((false, true)));
        assert_eq!(open("http://172.16.0.1/"), Some((true, true)));
        assert_eq!(open("http://100.64.0.1/"), Some((true, true)));
        assert_eq!(open("http://169.254.10.1/"), Some((true, true)));
        assert_eq!(open("http://[fd12::1]:8123/"), Some((true, true)));
        assert_eq!(open("http://[fe80::1]/"), Some((true, true)));
        assert_eq!(open("http://nas.local/"), Some((true, true)));
        assert_eq!(open("http://NAS.Local./"), Some((true, true)));
        assert_eq!(open("http://nas/"), Some((true, true)));
        assert_eq!(open("http://example.com/"), Some((true, false)));
        assert_eq!(open("http://203.0.113.5/"), Some((true, false)));
        assert_eq!(open("http://[2001:db8::1]/"), Some((true, false)));
        // This machine, its metadata services, and what is not one address.
        for refused in [
            "http://localhost:3000/",
            "http://LOCALHOST./",
            "http://app.localhost/",
            "http://127.0.0.1/",
            "http://127.1.2.3/",
            "http://[::1]/",
            "http://0.0.0.0/",
            "http://[::]/",
            "http://169.254.169.254/latest/",
            "http://[fd00:ec2::254]/",
            "http://224.0.0.1/",
            "http://255.255.255.255/",
            "http://[ff02::1]/",
            "http://[::ffff:127.0.0.1]/",
            "http://0.1.2.3/",
            // Numbers a browser reads as an address, in forms that hide which.
            "http://2130706433/",
            "http://0x7f000001/",
            "http://0x7f.1/",
            "http://127.1/",
            "http://010.0.0.1/",
            "http://192.168.1.256/",
            "http://1.2.3.4.5/",
            "http://127%2E0%2E0%2E1/",
            "http://a:b:c/",
            "nas.local",
            "ftp://nas.local/",
        ] {
            assert_eq!(trusted_open(refused), None, "{refused}");
        }
        let long = format!("http://{}.local/", "a".repeat(60));
        assert_eq!(trusted_open(&long), None);
    }

    #[test]
    fn clipboard_classifies_like_the_other_senders() {
        let url = Plaintext::new("akyl", "  https://example.com/a?b=1\n").unwrap();
        assert_eq!(url.kind, TYPE_URL);
        assert_eq!(url.body(), "https://example.com/a?b=1");
        assert_eq!(
            Plaintext::new("akyl", "see https://example.com/")
                .unwrap()
                .kind,
            TYPE_TEXT
        );
        assert_eq!(
            Plaintext::new("akyl", "HTTPS://example.com/").unwrap().kind,
            TYPE_TEXT
        );
        assert!(Plaintext::new("akyl", &"a".repeat(MAX_TEXT_CHARS)).is_ok());
        assert!(Plaintext::new("akyl", &"a".repeat(MAX_TEXT_CHARS + 1)).is_err());
        assert!(Plaintext::new("akyl", &"é".repeat(MAX_TEXT_CHARS)).is_err());
        assert!(Plaintext::new("akyl", "bell\u{7}").is_err());
        assert!(Plaintext::new("akyl\u{202e}", "hi").is_err());
        assert!(Plaintext::new("akyl", "").is_err());
    }
}
