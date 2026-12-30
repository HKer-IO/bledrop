//! v3 on the CoC (SPEC.md §3–§7): records, INFO, the payload, and both sides of one
//! session as state machines that do no I/O. The radio code moves the records; these types
//! say what each record means and what to send next.
//!
//! Receiver: [`ReceiverHello::new`] gives HELLO. [`ReceiverHello::read_msg`] reads MSG and
//! gives a message to ACK, a pairing request to answer with a code, or a REFUSE to send.
//!
//! Sender: [`send`] or [`pair`] reads HELLO and gives MSG, then each step reads one record.

use ciborium::Value;
use subtle::ConstantTimeEq;
use zeroize::Zeroize;

use crate::noise::{self, Mode, Session, HINT_LEN, INFO_LEN, PSK_LEN, RESUME_ID_LEN};
use crate::pair::{Ids, ReceiverPairing, SenderPairing, CODE_LEN, DEVICE_ID_LEN, MAC_LEN};
use crate::protocol::{self, ProtocolError};

// ------------------------------------------------------------ records ---

pub const HELLO: u8 = 0x01;
pub const MSG: u8 = 0x02;
pub const ACK: u8 = 0x03;
pub const PAIR_CHAL: u8 = 0x04;
pub const PAIR_FIN: u8 = 0x05;
/// Receiver → sender, empty: send the files body now, on this CoC (§8.6).
pub const FETCH: u8 = 0x06;
/// Sender → receiver: a piece of the files body (§8.3), in order (§8.6).
pub const BULK: u8 = 0x07;
/// Sender → receiver, in place of MSG on a new CoC: go on with the pairing run this id names
/// (§6.1). PAIR_FIN follows it.
pub const RESUME: u8 = 0x08;
pub const REFUSE: u8 = 0x7f;

/// The largest record body (§4).
pub const MAX_BODY: usize = 16_384;
const HEADER_LEN: usize = 4;

/// ACK statuses (§5.3).
pub const QUEUED: u8 = 0x00;
pub const UNSUPPORTED: u8 = 0x01;
pub const TOO_LARGE: u8 = 0x02;
pub const BUSY: u8 = 0x03;
pub const DECLINED: u8 = 0x04;
pub const PAIRED: u8 = 0x05;
/// The pairing did not verify: the code typed was not the one shown, or someone is in between.
pub const MISMATCH: u8 = 0x06;

/// REFUSE statuses (§5.3), not authenticated.
pub const UNKNOWN_PAIR: u8 = 0x10;
pub const UNPAIRED_OFF: u8 = 0x11;
pub const PAIRING_OFF: u8 = 0x12;
/// MSG did not open: a stale INFO, a damaged record, or not a bledrop v3 sender.
pub const UNREADABLE: u8 = 0x13;
/// RESUME named no pairing run waiting here (§6.1): it ended, ran out, or never was.
pub const NO_RUN: u8 = 0x14;
/// REFUSE: ANON or PAIR over TCP without a token read over GATT lately (§4.1).
pub const NOT_NEARBY: u8 = 0x15;

fn err(msg: &'static str) -> ProtocolError {
    ProtocolError(msg)
}

/// `kind (1) | length (3, big-endian) | body`.
pub fn record(kind: u8, body: &[u8]) -> Result<Vec<u8>, ProtocolError> {
    if body.len() > MAX_BODY {
        return Err(err("v3 record too large"));
    }
    let n = body.len() as u32;
    let mut out = Vec::with_capacity(HEADER_LEN + body.len());
    out.push(kind);
    out.extend_from_slice(&n.to_be_bytes()[1..]);
    out.extend_from_slice(body);
    Ok(out)
}

/// Whole records out of the bytes a CoC delivers, which may split or join them.
#[derive(Default)]
pub struct Records {
    buf: Vec<u8>,
}

impl Records {
    pub fn new() -> Records {
        Records::default()
    }

    pub fn push(&mut self, data: &[u8]) {
        self.buf.extend_from_slice(data);
    }

    /// The next whole record, `(kind, body)`, if one has arrived.
    pub fn next_record(&mut self) -> Result<Option<(u8, Vec<u8>)>, ProtocolError> {
        if self.buf.len() < HEADER_LEN {
            return Ok(None);
        }
        let n = u32::from_be_bytes([0, self.buf[1], self.buf[2], self.buf[3]]) as usize;
        if n > MAX_BODY {
            return Err(err("v3 record too large"));
        }
        if self.buf.len() < HEADER_LEN + n {
            return Ok(None);
        }
        let kind = self.buf[0];
        let body = self.buf[HEADER_LEN..HEADER_LEN + n].to_vec();
        self.buf.drain(..HEADER_LEN + n);
        Ok(Some((kind, body)))
    }
}

// --------------------------------------------------------------- INFO ---

pub const VERSION: u8 = 0x03;
/// INFO flags bit 0: messages from unpaired devices are taken now.
pub const FLAG_UNPAIRED: u8 = 0x01;
/// INFO flags bit 1: a pairing request is taken now.
pub const FLAG_PAIRING: u8 = 0x02;

/// INFO flags bit 2: v3 over TCP on the local network is taken now, and a [`Lan`] block
/// follows the 20 bytes (§4.1).
pub const FLAG_LAN: u8 = 0x04;

/// The INFO characteristic (§3): `version | flags | psm (LE) | device_id`, then, with
/// [`FLAG_LAN`], a [`Lan`] block, which [`Info`] does not hold.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Info {
    pub flags: u8,
    pub psm: u16,
    pub device_id: [u8; DEVICE_ID_LEN],
}

impl Info {
    pub fn encode(&self) -> [u8; INFO_LEN] {
        let mut out = [0u8; INFO_LEN];
        out[0] = VERSION;
        out[1] = self.flags;
        out[2..4].copy_from_slice(&self.psm.to_le_bytes());
        out[4..].copy_from_slice(&self.device_id);
        out
    }

    /// What the handshake binds (§5.1): the 20 bytes with LAN cleared, so neither the
    /// `lan` block nor a listener coming and going changes the session.
    pub fn bound(&self) -> [u8; INFO_LEN] {
        Info {
            flags: self.flags & !FLAG_LAN,
            ..*self
        }
        .encode()
    }

    /// INFO as served: the 20 bytes, then `lan` when there is one (and LAN set with it).
    pub fn serve(&self, lan: Option<&Lan>) -> Vec<u8> {
        let flags = match lan {
            Some(_) => self.flags | FLAG_LAN,
            None => self.flags & !FLAG_LAN,
        };
        let mut out = Info { flags, ..*self }.encode().to_vec();
        if let Some(lan) = lan {
            out.extend_from_slice(&lan.encode());
        }
        out
    }

    /// The first 20 bytes; anything after them is [`Lan::parse`]'s, or ignored.
    pub fn parse(value: &[u8]) -> Result<Info, ProtocolError> {
        let value: &[u8; INFO_LEN] = value
            .get(..INFO_LEN)
            .and_then(|v| v.try_into().ok())
            .ok_or_else(|| err("INFO must be at least 20 bytes"))?;
        if value[0] != VERSION {
            return Err(err("INFO is not version 3"));
        }
        let mut device_id = [0u8; DEVICE_ID_LEN];
        device_id.copy_from_slice(&value[4..]);
        Ok(Info {
            flags: value[1],
            psm: u16::from_le_bytes([value[2], value[3]]),
            device_id,
        })
    }

    pub fn takes_unpaired(&self) -> bool {
        self.flags & FLAG_UNPAIRED != 0
    }

    pub fn takes_pairing(&self) -> bool {
        self.flags & FLAG_PAIRING != 0
    }
}

pub const TOKEN_LEN: usize = 8;
/// At most this many addresses in a [`Lan`] block.
pub const LAN_ADDRS: usize = 4;
/// What a TCP connection starts with, before its token (§4.1).
pub const LAN_MAGIC: &[u8; 4] = b"BDv3";
pub const PREAMBLE_LEN: usize = 4 + TOKEN_LEN;

/// INFO's `lan` block (§3, §4.1): `token (8) | port (2, LE) | count (1) | count × address`,
/// an address being `family (1: 4 or 6) | 4 or 16 bytes`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Lan {
    pub token: [u8; TOKEN_LEN],
    pub port: u16,
    pub addrs: Vec<std::net::IpAddr>,
}

impl Lan {
    /// Only addresses [`is_lan_address`] takes, at most [`LAN_ADDRS`].
    pub fn encode(&self) -> Vec<u8> {
        let addrs: Vec<_> = self
            .addrs
            .iter()
            .filter(|a| is_lan_address(a))
            .take(LAN_ADDRS)
            .collect();
        let mut out = Vec::with_capacity(TOKEN_LEN + 3 + 17 * addrs.len());
        out.extend_from_slice(&self.token);
        out.extend_from_slice(&self.port.to_le_bytes());
        out.push(addrs.len() as u8);
        for a in addrs {
            match a {
                std::net::IpAddr::V4(v4) => {
                    out.push(4);
                    out.extend_from_slice(&v4.octets());
                }
                std::net::IpAddr::V6(v6) => {
                    out.push(6);
                    out.extend_from_slice(&v6.octets());
                }
            }
        }
        out
    }

    /// The block of an INFO value with LAN set; None without LAN. Addresses that are not
    /// private IPv4 or unique-local IPv6 are dropped, as §3 tells a sender to.
    pub fn parse(info: &[u8]) -> Result<Option<Lan>, ProtocolError> {
        let flags = *info.get(1).ok_or_else(|| err("INFO too short"))?;
        if flags & FLAG_LAN == 0 {
            return Ok(None);
        }
        let mut rest = info.get(INFO_LEN..).ok_or_else(|| err("INFO too short"))?;
        let mut take = |n: usize| -> Result<&[u8], ProtocolError> {
            if rest.len() < n {
                return Err(err("INFO's lan block is cut short"));
            }
            let (head, tail) = rest.split_at(n);
            rest = tail;
            Ok(head)
        };
        let mut token = [0u8; TOKEN_LEN];
        token.copy_from_slice(take(TOKEN_LEN)?);
        let port = u16::from_le_bytes(take(2)?.try_into().expect("two bytes"));
        let count = take(1)?[0] as usize;
        let mut addrs = Vec::new();
        for _ in 0..count {
            let addr: std::net::IpAddr = match take(1)?[0] {
                4 => <[u8; 4]>::try_from(take(4)?).expect("four bytes").into(),
                6 => <[u8; 16]>::try_from(take(16)?)
                    .expect("sixteen bytes")
                    .into(),
                _ => return Err(err("INFO's lan block has an unknown address family")),
            };
            if is_lan_address(&addr) && addrs.len() < LAN_ADDRS {
                addrs.push(addr);
            }
        }
        if port == 0 {
            return Err(err("INFO's lan block has no port"));
        }
        Ok(Some(Lan { token, port, addrs }))
    }
}

/// An address §3 lets INFO carry: private IPv4 (10/8, 172.16/12, 192.168/16) or unique-local
/// IPv6 (fc00::/7). Never global IPv6, which the internet reaches and which may carry a
/// hardware id, nor link-local, whose scope a sender cannot know.
pub fn is_lan_address(addr: &std::net::IpAddr) -> bool {
    match addr {
        std::net::IpAddr::V4(v4) => v4.is_private(),
        std::net::IpAddr::V6(v6) => (v6.segments()[0] & 0xfe00) == 0xfc00,
    }
}

/// A TCP connection's first bytes (§4.1): the magic, then the token, or zeros for none.
pub fn preamble(token: Option<&[u8; TOKEN_LEN]>) -> [u8; PREAMBLE_LEN] {
    let mut out = [0u8; PREAMBLE_LEN];
    out[..4].copy_from_slice(LAN_MAGIC);
    if let Some(token) = token {
        out[4..].copy_from_slice(token);
    }
    out
}

/// The token of a preamble: None for a bad magic, Some(None) for the zero token.
pub fn read_preamble(bytes: &[u8; PREAMBLE_LEN]) -> Option<Option<[u8; TOKEN_LEN]>> {
    if &bytes[..4] != LAN_MAGIC {
        return None;
    }
    let token: [u8; TOKEN_LEN] = bytes[4..].try_into().expect("eight bytes");
    Some(if token == [0u8; TOKEN_LEN] {
        None
    } else {
        Some(token)
    })
}

/// A fresh token for INFO's `lan` block.
pub fn new_token() -> Result<[u8; TOKEN_LEN], ProtocolError> {
    let mut token = [0u8; TOKEN_LEN];
    getrandom::getrandom(&mut token).map_err(|_| err("no system randomness"))?;
    if token == [0u8; TOKEN_LEN] {
        token[0] = 1;
    }
    Ok(token)
}

/// A fresh `device_id`: 16 random bytes, made once per install.
pub fn new_device_id() -> Result<[u8; DEVICE_ID_LEN], ProtocolError> {
    let mut id = [0u8; DEVICE_ID_LEN];
    getrandom::getrandom(&mut id).map_err(|_| err("no system randomness"))?;
    Ok(id)
}

// ------------------------------------------------------------ payload ---

/// What MSG carries (§7), and the pairing request's own payload (§6).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Payload {
    Text {
        from: String,
        body: String,
    },
    Url {
        from: String,
        body: String,
    },
    /// A text that is copy-only: never shown, logged or stored.
    Secret {
        from: String,
        body: String,
    },
    /// MSG in PAIR mode: who asks, and their `device_id`.
    Pair {
        from: String,
        device_id: [u8; DEVICE_ID_LEN],
    },
    /// An offer of files (§8): fetched from one of `at` after Accept, sealed under the
    /// session's bulk key. `at` holds the `http` URLs and [`AT_L2CAP`] (§8.6); locations of
    /// other kinds are dropped.
    Files {
        from: String,
        items: Vec<FileItem>,
        at: Vec<String>,
    },
}

/// One file of an offer.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FileItem {
    pub name: String,
    pub size: u64,
}

/// The most items one offer holds (§8.1).
pub const MAX_ITEMS: usize = 256;

impl Payload {
    /// The plaintext a files body carries: the items' sizes added up. 0 for the other kinds.
    pub fn files_plain(&self) -> u64 {
        match self {
            Payload::Files { items, .. } => items.iter().map(|i| i.size).sum(),
            _ => 0,
        }
    }
}

const T_TEXT: &str = "text";
const T_URL: &str = "url";
const T_SECRET: &str = "secret";
const T_PAIR: &str = "pair";
const T_FILES: &str = "files";
const VIA_HTTP: &str = "http";
/// The `at` entry for `{via: "l2cap"}`: the body moves on the offer's own CoC (§8.6).
pub const AT_L2CAP: &str = "l2cap";
/// Open offers a receiver holds on their CoCs at once (§8.6); the next is ACKed busy.
pub const MAX_OPEN_OFFERS: usize = 4;

impl Payload {
    /// A text or link as `bledropd send` takes it: `url` when the trimmed text is one URL.
    pub fn text_or_url(from: &str, text: &str) -> Result<Payload, ProtocolError> {
        let plain = protocol::Plaintext::new(from, text)?;
        Ok(match plain.link() {
            Some((from, url)) => Payload::Url {
                from: from.into(),
                body: url.into(),
            },
            None => Payload::Text {
                from: from.into(),
                body: text.into(),
            },
        })
    }

    pub fn from(&self) -> &str {
        match self {
            Payload::Text { from, .. }
            | Payload::Url { from, .. }
            | Payload::Secret { from, .. }
            | Payload::Pair { from, .. }
            | Payload::Files { from, .. } => from,
        }
    }

    fn check(&self) -> Result<(), ProtocolError> {
        self.check_with(false)
    }

    fn check_with(&self, decoding: bool) -> Result<(), ProtocolError> {
        if protocol::forbidden_from(self.from()) {
            return Err(err("forbidden character in from"));
        }
        let body = match self {
            Payload::Text { body, .. } => {
                if protocol::forbidden_text(body) {
                    return Err(err("forbidden character in text"));
                }
                body
            }
            Payload::Url { body, .. } => {
                if !protocol::is_url(body) {
                    return Err(err("not an http(s) URL"));
                }
                body
            }
            Payload::Secret { body, .. } => body,
            Payload::Pair { .. } => return Ok(()),
            Payload::Files { items, at, .. } => return check_files(items, at, decoding),
        };
        let chars = body.chars().count();
        if chars == 0 || chars > protocol::MAX_TEXT_CHARS {
            return Err(err("payload empty or too long"));
        }
        Ok(())
    }

    /// Canonical CBOR (RFC 8949 deterministic order).
    pub fn encode(&self) -> Result<Vec<u8>, ProtocolError> {
        self.check()?;
        let text = |s: &str| Value::Text(s.to_string());
        let entries = match self {
            Payload::Text { from, body } => vec![
                ("t", text(T_TEXT)),
                ("from", text(from)),
                ("body", text(body)),
            ],
            Payload::Url { from, body } => vec![
                ("t", text(T_URL)),
                ("from", text(from)),
                ("body", text(body)),
            ],
            Payload::Secret { from, body } => vec![
                ("t", text(T_SECRET)),
                ("from", text(from)),
                ("body", text(body)),
            ],
            Payload::Pair { from, device_id } => {
                vec![
                    ("t", text(T_PAIR)),
                    ("from", text(from)),
                    ("id", Value::Bytes(device_id.to_vec())),
                ]
            }
            Payload::Files { from, items, at } => {
                let items = items
                    .iter()
                    .map(|i| {
                        crate::cbor::canonical_map(vec![
                            ("name", text(&i.name)),
                            ("size", Value::Integer(i.size.into())),
                        ])
                    })
                    .collect();
                let at = at
                    .iter()
                    .map(|url| match url.as_str() {
                        AT_L2CAP => crate::cbor::canonical_map(vec![("via", text(AT_L2CAP))]),
                        _ => crate::cbor::canonical_map(vec![
                            ("via", text(VIA_HTTP)),
                            ("url", text(url)),
                        ]),
                    })
                    .collect();
                vec![
                    ("t", text(T_FILES)),
                    ("from", text(from)),
                    ("items", Value::Array(items)),
                    ("at", Value::Array(at)),
                ]
            }
        };
        Ok(crate::cbor::encode(&crate::cbor::canonical_map(entries)))
    }

    /// Reads a payload. Unknown keys are ignored; a duplicate key is refused. `from` is cut to
    /// 40 characters, as every receiver shows it.
    pub fn decode(bytes: &[u8]) -> Result<Payload, ProtocolError> {
        let entries = match ciborium::from_reader::<Value, _>(bytes) {
            Ok(Value::Map(entries)) => entries,
            Ok(_) => return Err(err("v3 payload must be a map")),
            Err(_) => return Err(err("v3 payload is not CBOR")),
        };
        let (mut t, mut from, mut body, mut id, mut items, mut at) =
            (None, None, None, None, None, None);
        for (k, v) in entries {
            let Value::Text(k) = k else { continue };
            let slot = match k.as_str() {
                "t" => &mut t,
                "from" => &mut from,
                "body" => &mut body,
                "id" => &mut id,
                "items" => &mut items,
                "at" => &mut at,
                _ => continue,
            };
            if slot.replace(v).is_some() {
                return Err(err("duplicate key in v3 payload"));
            }
        }
        let text = |v: Option<Value>| match v {
            Some(Value::Text(s)) => Ok(s),
            _ => Err(err("invalid field types")),
        };
        let t = text(t)?;
        let from: String = text(from)?;
        let payload = match t.as_str() {
            T_TEXT => Payload::Text {
                from,
                body: text(body)?,
            },
            T_URL => Payload::Url {
                from,
                body: text(body)?,
            },
            T_SECRET => Payload::Secret {
                from,
                body: text(body)?,
            },
            T_PAIR => match id {
                Some(Value::Bytes(b)) => Payload::Pair {
                    from,
                    device_id: b
                        .as_slice()
                        .try_into()
                        .map_err(|_| err("device_id must be 16 bytes"))?,
                },
                _ => return Err(err("invalid field types")),
            },
            T_FILES => Payload::Files {
                from,
                items: decode_items(items)?,
                at: decode_at(at)?,
            },
            _ => return Err(err("unsupported message type")),
        };
        payload.check_with(true)?;
        Ok(match payload {
            Payload::Text { from, body } => Payload::Text {
                from: cut(&from),
                body,
            },
            Payload::Url { from, body } => Payload::Url {
                from: cut(&from),
                body,
            },
            Payload::Secret { from, body } => Payload::Secret {
                from: cut(&from),
                body,
            },
            Payload::Pair { from, device_id } => Payload::Pair {
                from: cut(&from),
                device_id,
            },
            Payload::Files { from, items, at } => Payload::Files {
                from: cut(&from),
                items,
                at,
            },
        })
    }
}

/// `decoding`: an offer read may have no location left once the unknown kinds are dropped;
/// `read_msg` answers it `unsupported`. One sent must name a place to fetch from.
fn check_files(items: &[FileItem], at: &[String], decoding: bool) -> Result<(), ProtocolError> {
    if items.is_empty() || items.len() > MAX_ITEMS {
        return Err(err("an offer holds 1 to 256 items"));
    }
    let mut names = std::collections::HashSet::new();
    let mut plain = 0u64;
    for item in items {
        let name = &item.name;
        if name == "." || crate::transfer::bad_item_name(name) || protocol::forbidden_from(name) {
            return Err(err("unsafe item name"));
        }
        if !names.insert(name.as_str()) {
            return Err(err("duplicate item name"));
        }
        plain = plain.checked_add(item.size).ok_or(err("offer too large"))?;
    }
    if plain > crate::v3bulk::MAX_PLAIN {
        return Err(err("offer too large"));
    }
    if at.is_empty() && !decoding {
        return Err(err("no location in the offer"));
    }
    if at
        .iter()
        .any(|url| url != AT_L2CAP && !url.starts_with("http://"))
    {
        return Err(err("an http location must be an http URL"));
    }
    Ok(())
}

fn decode_items(v: Option<Value>) -> Result<Vec<FileItem>, ProtocolError> {
    let Some(Value::Array(list)) = v else {
        return Err(err("invalid field types"));
    };
    if list.len() > MAX_ITEMS {
        return Err(err("an offer holds 1 to 256 items"));
    }
    list.into_iter()
        .map(|item| {
            let Value::Map(entries) = item else {
                return Err(err("invalid field types"));
            };
            let (mut name, mut size) = (None, None);
            for (k, v) in entries {
                let slot = match k.as_text() {
                    Some("name") => &mut name,
                    Some("size") => &mut size,
                    _ => continue,
                };
                if slot.replace(v).is_some() {
                    return Err(err("duplicate key in v3 payload"));
                }
            }
            match (name, size) {
                (Some(Value::Text(name)), Some(Value::Integer(size))) => Ok(FileItem {
                    name,
                    size: u64::try_from(size).map_err(|_| err("invalid field types"))?,
                }),
                _ => Err(err("invalid field types")),
            }
        })
        .collect()
}

/// The offer's `http` URLs, and [`AT_L2CAP`] for `{via: "l2cap"}`. Locations of other kinds
/// are for later senders, and dropped.
fn decode_at(v: Option<Value>) -> Result<Vec<String>, ProtocolError> {
    let Some(Value::Array(list)) = v else {
        return Err(err("invalid field types"));
    };
    let mut out = Vec::new();
    for loc in list {
        let Value::Map(entries) = loc else {
            return Err(err("invalid field types"));
        };
        let (mut via, mut url) = (None, None);
        for (k, v) in entries {
            let slot = match k.as_text() {
                Some("via") => &mut via,
                Some("url") => &mut url,
                _ => continue,
            };
            if slot.replace(v).is_some() {
                return Err(err("duplicate key in v3 payload"));
            }
        }
        match (via, url) {
            (Some(Value::Text(via)), Some(Value::Text(url))) if via == VIA_HTTP => out.push(url),
            (Some(Value::Text(via)), None)
                if via == AT_L2CAP && !out.iter().any(|u| u == AT_L2CAP) =>
            {
                out.push(AT_L2CAP.to_string())
            }
            _ => {}
        }
    }
    Ok(out)
}

fn cut(from: &str) -> String {
    from.chars().take(40).collect()
}

/// MSG body: `mode (1) ‖ hint (8, PAIRED only) ‖ noise_message`.
fn msg_body(mode: Mode, hint: Option<[u8; HINT_LEN]>, noise_message: &[u8]) -> Vec<u8> {
    let mut out = vec![mode as u8];
    if let Some(hint) = hint {
        out.extend_from_slice(&hint);
    }
    out.extend_from_slice(noise_message);
    out
}

// ----------------------------------------------------------- receiver ---

/// A pair record as the receiver needs it to read PAIRED messages.
pub struct PairKey<'a> {
    pub device_id: &'a [u8; DEVICE_ID_LEN],
    pub psk: &'a [u8; PSK_LEN],
}

/// A receiver after HELLO, waiting for MSG.
pub struct ReceiverHello {
    noise: noise::Receiver,
    info: Info,
    /// This receiver fetches over the offer's CoC (§8.6). Without it an `l2cap` location is
    /// dropped as unknown, as a receiver from before §8.6 does.
    l2cap_files: bool,
    /// Over TCP with no good token (§4.1): only PAIRED is taken.
    not_nearby: bool,
}

/// What MSG turned out to be.
pub enum Incoming {
    /// A message to prompt for. Send [`Received::ack`] once it is queued.
    Message(Received),
    /// A pairing request. Show a code, then send [`PairRequest::challenge`], or decline.
    Pair(PairRequest),
    /// Send `record` and close. `why` is for the log.
    Refused {
        status: u8,
        record: Vec<u8>,
        why: &'static str,
    },
}

impl ReceiverHello {
    /// A fresh ephemeral, and HELLO to send. `info` is the INFO value served now: the
    /// prologue binds it, so a sender that read another one fails at the first tag.
    pub fn new(info: Info) -> Result<(ReceiverHello, Vec<u8>), ProtocolError> {
        let noise = noise::Receiver::new();
        let hello = record(HELLO, &noise.hello())?;
        Ok((
            ReceiverHello {
                noise,
                info,
                l2cap_files: false,
                not_nearby: false,
            },
            hello,
        ))
    }

    /// This session runs over TCP without a token read over GATT lately (§4.1): only PAIRED
    /// is taken; ANON and PAIR get REFUSE not_nearby.
    pub fn without_token(mut self) -> Self {
        self.not_nearby = true;
        self
    }

    /// This receiver keeps an offer's CoC open and fetches over it (§8.6).
    pub fn with_l2cap_files(mut self) -> Self {
        self.l2cap_files = true;
        self
    }

    /// Reads MSG. `pairs` is every pair record held; a PAIRED message is tried against
    /// those whose hint matches.
    pub fn read_msg(self, kind: u8, body: &[u8], pairs: &[PairKey<'_>]) -> Incoming {
        let refuse = |status: u8, why: &'static str| Incoming::Refused {
            status,
            record: record(REFUSE, &[status]).expect("one byte fits"),
            why,
        };
        if kind != MSG || body.is_empty() {
            return refuse(UNREADABLE, "expected MSG");
        }
        let Some(mode) = Mode::from_byte(body[0]) else {
            return refuse(UNREADABLE, "unknown mode");
        };
        match mode {
            Mode::Anon | Mode::Pair if self.not_nearby => {
                return refuse(NOT_NEARBY, "unpaired or pairing over TCP with no token")
            }
            Mode::Anon if !self.info.takes_unpaired() => {
                return refuse(UNPAIRED_OFF, "unpaired messages are off")
            }
            Mode::Pair if !self.info.takes_pairing() => {
                return refuse(PAIRING_OFF, "pairing is off")
            }
            _ => {}
        }
        let info = self.info.bound();
        let prepared = match self.noise.prepare(mode, &info) {
            Ok(p) => p,
            Err(_) => return refuse(UNREADABLE, "bad mode"),
        };
        let (session, payload, paired) = if mode == Mode::Paired {
            if body.len() < 1 + HINT_LEN {
                return refuse(UNREADABLE, "MSG too short");
            }
            let (hint, msg) = body[1..].split_at(HINT_LEN);
            let opened = pairs
                .iter()
                .filter(|p| bool::from(prepared.hint(p.psk).ct_eq(hint)))
                .find_map(|p| {
                    prepared
                        .read(Some(p.psk), msg)
                        .ok()
                        .map(|(s, payload)| (s, payload, Some(*p.device_id)))
                });
            match opened {
                Some(o) => o,
                None => return refuse(UNKNOWN_PAIR, "no pair record opens MSG"),
            }
        } else {
            match prepared.read(None, &body[1..]) {
                Ok((s, payload)) => (s, payload, None),
                Err(_) => return refuse(UNREADABLE, "MSG did not open"),
            }
        };
        let mut session = session;
        let payload = match Payload::decode(&payload) {
            Ok(Payload::Files { from, items, at }) if !self.l2cap_files => Payload::Files {
                from,
                items,
                at: at.into_iter().filter(|u| u != AT_L2CAP).collect(),
            },
            Ok(p) => p,
            Err(e) => {
                let record = ack_record(&mut session, UNSUPPORTED, &[]).unwrap_or_default();
                return Incoming::Refused {
                    status: UNSUPPORTED,
                    record,
                    why: e.0,
                };
            }
        };
        match (mode, payload) {
            (Mode::Pair, Payload::Pair { from, device_id }) => Incoming::Pair(PairRequest {
                session,
                from,
                device_id,
                my_id: self.info.device_id,
            }),
            // Unpaired, a secret goes in PAIR_FIN (§5.4): one sent ANON is shown nowhere.
            (Mode::Anon, Payload::Secret { .. }) => {
                let record = ack_record(&mut session, UNSUPPORTED, &[]).unwrap_or_default();
                Incoming::Refused {
                    status: UNSUPPORTED,
                    record,
                    why: "a secret sent unpaired",
                }
            }
            (Mode::Pair, _) | (_, Payload::Pair { .. }) => {
                let record = ack_record(&mut session, UNSUPPORTED, &[]).unwrap_or_default();
                Incoming::Refused {
                    status: UNSUPPORTED,
                    record,
                    why: "pairing payload outside PAIR mode",
                }
            }
            (_, Payload::Files { at, .. }) if at.is_empty() => {
                let record = ack_record(&mut session, UNSUPPORTED, &[]).unwrap_or_default();
                Incoming::Refused {
                    status: UNSUPPORTED,
                    record,
                    why: "no location this receiver can fetch from",
                }
            }
            (_, payload) => Incoming::Message(Received {
                session,
                payload,
                paired,
            }),
        }
    }
}

fn ack_record(session: &mut Session, status: u8, data: &[u8]) -> Result<Vec<u8>, ProtocolError> {
    let sealed = session.seal(&[&[status], data].concat())?;
    record(ACK, &sealed)
}

/// A message read from MSG.
pub struct Received {
    session: Session,
    pub payload: Payload,
    /// The pair record's `device_id`, when it came in PAIRED mode. Only then is the sender
    /// known; `payload.from` is whatever the sender typed.
    pub paired: Option<[u8; DEVICE_ID_LEN]>,
}

impl Received {
    /// The key a files body is sealed under (§8.2).
    pub fn bulk_key(&self) -> [u8; 32] {
        self.session.bulk_key()
    }

    /// The ACK to send once the message is queued, or why it was not.
    pub fn ack(&mut self, status: u8) -> Result<Vec<u8>, ProtocolError> {
        ack_record(&mut self.session, status, &[])
    }
}

/// A pairing request read from MSG.
pub struct PairRequest {
    session: Session,
    pub from: String,
    pub device_id: [u8; DEVICE_ID_LEN],
    my_id: [u8; DEVICE_ID_LEN],
}

impl PairRequest {
    fn ids(&self) -> Ids {
        Ids {
            receiver: self.my_id,
            sender: self.device_id,
        }
    }

    /// PAIR_CHAL for the code shown to the user.
    pub fn challenge(
        mut self,
        code: &[u8; CODE_LEN],
    ) -> Result<(PairChallenged, Vec<u8>), ProtocolError> {
        let h = self.session.handshake_hash();
        let (pairing, chal) = ReceiverPairing::start(code, &h, self.ids())?;
        let sealed = self.session.seal(&chal)?;
        let rec = record(PAIR_CHAL, &sealed)?;
        Ok((
            PairChallenged {
                session: self.session,
                pairing,
                from: self.from,
                device_id: self.device_id,
            },
            rec,
        ))
    }

    /// The ACK that says the user declined.
    pub fn decline(mut self) -> Result<Vec<u8>, ProtocolError> {
        ack_record(&mut self.session, DECLINED, &[])
    }
}

/// A receiver that sent PAIR_CHAL and waits for PAIR_FIN.
pub struct PairChallenged {
    session: Session,
    pairing: ReceiverPairing,
    pub from: String,
    pub device_id: [u8; DEVICE_ID_LEN],
}

impl PairChallenged {
    /// The id a sender resumes this run by on another CoC (§6.1).
    pub fn resume_id(&self) -> [u8; RESUME_ID_LEN] {
        self.session.resume_id()
    }

    /// The ACK that says the user declined after the code was shown: sent before the channel
    /// closes, so the sender says "declined" and not that the channel dropped.
    pub fn decline(mut self) -> Result<Vec<u8>, ProtocolError> {
        ack_record(&mut self.session, DECLINED, &[])
    }
}

/// What PAIR_FIN gave.
pub enum Finished {
    /// Store the record, then send `ack`.
    Paired(NewPair),
    /// Send `record` (ACK mismatch, when the session still works) and store nothing.
    Failed { why: &'static str, record: Vec<u8> },
}

/// A pairing that verified.
pub struct NewPair {
    pub device_id: [u8; DEVICE_ID_LEN],
    /// The name the peer gave when pairing, as the user saw it with the code.
    pub name: String,
    pub psk: [u8; PSK_LEN],
    /// The secret or message sent with the pairing, opened only after `mac_S` verified.
    pub first: Option<Payload>,
    pub ack: Vec<u8>,
}

impl Drop for NewPair {
    fn drop(&mut self) {
        self.psk.zeroize();
    }
}

impl PairChallenged {
    pub fn finish(self, kind: u8, body: &[u8]) -> Finished {
        if kind != PAIR_FIN {
            return Finished::Failed {
                why: "expected PAIR_FIN",
                record: Vec::new(),
            };
        }
        self.resume_finish(kind, body)
            .unwrap_or_else(|_| Finished::Failed {
                why: "PAIR_FIN did not open",
                record: Vec::new(),
            })
    }

    /// PAIR_FIN after RESUME (§6.1). A record that is not a PAIR_FIN under this session's keys
    /// gives the run back untouched: whoever sent it never held the keys, so it spent no guess,
    /// and the run waits on for the sender who does.
    pub fn resume_finish(mut self, kind: u8, body: &[u8]) -> Result<Finished, PairChallenged> {
        let fail = |session: &mut Session, why| Finished::Failed {
            why,
            record: ack_record(session, MISMATCH, &[]).unwrap_or_default(),
        };
        if kind != PAIR_FIN {
            return Err(self);
        }
        let Ok(fin) = self.session.open(body) else {
            return Err(self);
        };
        Ok(self.opened(fin, fail))
    }

    fn opened(
        mut self,
        fin: Vec<u8>,
        fail: impl Fn(&mut Session, &'static str) -> Finished,
    ) -> Finished {
        let paired = match self.pairing.finish(&fin) {
            Ok(p) => p,
            Err(e) => return fail(&mut self.session, e.0),
        };
        let first = if paired.first_payload.is_empty() {
            None
        } else {
            match Payload::decode(&paired.first_payload) {
                // A first payload is a message to show: not a pairing, nor files to fetch.
                Ok(Payload::Pair { .. } | Payload::Files { .. }) | Err(_) => {
                    return fail(&mut self.session, "bad first payload")
                }
                Ok(p) => Some(p),
            }
        };
        let ack = match ack_record(&mut self.session, PAIRED, &paired.mac_r) {
            Ok(a) => a,
            Err(e) => {
                return Finished::Failed {
                    why: e.0,
                    record: Vec::new(),
                }
            }
        };
        Finished::Paired(NewPair {
            device_id: self.device_id,
            name: self.from,
            psk: paired.psk,
            first,
            ack,
        })
    }
}

// ------------------------------------------------------------- sender ---

/// What the receiver answered.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Reply {
    /// An authenticated ACK.
    Ack(u8),
    /// A REFUSE: not authenticated, so only a reason to stop.
    Refused(u8),
}

fn read_reply(session: &mut Session, kind: u8, body: &[u8]) -> Result<(u8, Vec<u8>), Reply> {
    match kind {
        REFUSE => Err(Reply::Refused(body.first().copied().unwrap_or(UNREADABLE))),
        ACK => match session.open(body) {
            Ok(plain) if !plain.is_empty() => Ok((plain[0], plain[1..].to_vec())),
            _ => Err(Reply::Refused(UNREADABLE)),
        },
        _ => Err(Reply::Refused(UNREADABLE)),
    }
}

fn hello_key(kind: u8, body: &[u8]) -> Result<&[u8], ProtocolError> {
    if kind != HELLO {
        return Err(err("expected HELLO"));
    }
    Ok(body)
}

/// A sender that wrote MSG and waits for ACK.
pub struct Sent {
    session: Session,
}

/// Reads HELLO and writes MSG. With `psk` (a pair record for this INFO's `device_id`) the
/// mode is PAIRED, and the sender MUST take it (§5.4); without, ANON.
pub fn send(
    info: &Info,
    hello_kind: u8,
    hello: &[u8],
    psk: Option<&[u8; PSK_LEN]>,
    payload: &Payload,
) -> Result<(Sent, Vec<u8>), ProtocolError> {
    if matches!(payload, Payload::Pair { .. }) {
        return Err(err("a pairing goes through pair()"));
    }
    let mode = if psk.is_some() {
        Mode::Paired
    } else {
        Mode::Anon
    };
    if mode == Mode::Anon && !info.takes_unpaired() {
        return Err(err("this receiver takes only paired devices now"));
    }
    // Unpaired, a secret goes in PAIR_FIN (§5.4, §6), never ANON.
    if mode == Mode::Anon && matches!(payload, Payload::Secret { .. }) {
        return Err(err("a secret to an unpaired receiver goes through pairing"));
    }
    let (session, msg, hint) = noise::respond(
        mode,
        &info.bound(),
        hello_key(hello_kind, hello)?,
        psk,
        &payload.encode()?,
    )?;
    Ok((Sent { session }, record(MSG, &msg_body(mode, hint, &msg))?))
}

impl Sent {
    /// The key to seal a files body under (§8.2).
    pub fn bulk_key(&self) -> [u8; 32] {
        self.session.bulk_key()
    }

    pub fn read_ack(mut self, kind: u8, body: &[u8]) -> Reply {
        match read_reply(&mut self.session, kind, body) {
            Ok((status, _)) => Reply::Ack(status),
            Err(reply) => reply,
        }
    }
}

/// A sender that asked to pair and waits for PAIR_CHAL.
pub struct Pairing {
    session: Session,
    ids: Ids,
}

/// Reads HELLO and writes MSG in PAIR mode.
pub fn pair(
    info: &Info,
    hello_kind: u8,
    hello: &[u8],
    from: &str,
    my_id: [u8; DEVICE_ID_LEN],
) -> Result<(Pairing, Vec<u8>), ProtocolError> {
    if !info.takes_pairing() {
        return Err(err("this receiver is not taking pairing requests now"));
    }
    let payload = Payload::Pair {
        from: from.to_string(),
        device_id: my_id,
    }
    .encode()?;
    let (session, msg, _) = noise::respond(
        Mode::Pair,
        &info.bound(),
        hello_key(hello_kind, hello)?,
        None,
        &payload,
    )?;
    let ids = Ids {
        receiver: info.device_id,
        sender: my_id,
    };
    Ok((
        Pairing { session, ids },
        record(MSG, &msg_body(Mode::Pair, None, &msg))?,
    ))
}

/// After PAIR mode MSG.
pub enum PairStep {
    /// The receiver shows a code. Ask the user for it, then [`Challenged::answer`].
    Challenge(Challenged),
    Declined,
    Refused(u8),
}

impl Pairing {
    pub fn read_challenge(mut self, kind: u8, body: &[u8]) -> PairStep {
        if kind == PAIR_CHAL {
            return match self.session.open(body) {
                Ok(chal) => PairStep::Challenge(Challenged {
                    session: self.session,
                    ids: self.ids,
                    chal,
                }),
                Err(_) => PairStep::Refused(UNREADABLE),
            };
        }
        match read_reply(&mut self.session, kind, body) {
            Ok((DECLINED, _)) => PairStep::Declined,
            Ok((status, _)) => PairStep::Refused(status),
            Err(Reply::Refused(status) | Reply::Ack(status)) => PairStep::Refused(status),
        }
    }
}

/// A sender holding PAIR_CHAL, waiting for the user to type the code.
pub struct Challenged {
    session: Session,
    ids: Ids,
    chal: Vec<u8>,
}

impl Challenged {
    /// PAIR_FIN for the code typed, with an optional first payload (a secret, say).
    pub fn answer(
        mut self,
        code: &[u8; CODE_LEN],
        first: Option<&Payload>,
    ) -> Result<(Answered, Vec<u8>), ProtocolError> {
        let h = self.session.handshake_hash();
        let (pairing, mut fin) = SenderPairing::respond(code, &h, self.ids, &self.chal)?;
        if let Some(first) = first {
            if matches!(first, Payload::Pair { .. } | Payload::Files { .. }) {
                return Err(err("a first payload is a message"));
            }
            fin.extend_from_slice(&first.encode()?);
        }
        let sealed = self.session.seal(&fin)?;
        fin.zeroize();
        Ok((
            Answered {
                session: self.session,
                pairing,
            },
            record(PAIR_FIN, &sealed)?,
        ))
    }
}

/// RESUME for a run, to write before its PAIR_FIN on a new CoC when the first one dropped
/// while the user typed (§6.1). Read the new CoC's HELLO first and drop it: the run goes on
/// under the session it began in.
pub fn resume_record(id: &[u8; RESUME_ID_LEN]) -> Vec<u8> {
    record(RESUME, id).expect("16 bytes fit")
}

/// The run a RESUME names, or None when the record is not one.
pub fn read_resume(kind: u8, body: &[u8]) -> Option<[u8; RESUME_ID_LEN]> {
    (kind == RESUME).then(|| body.try_into().ok()).flatten()
}

/// The REFUSE for a RESUME that names no run waiting here.
pub fn no_run_record() -> Vec<u8> {
    record(REFUSE, &[NO_RUN]).expect("one byte fits")
}

/// A sender that wrote PAIR_FIN and waits for the paired ACK.
pub struct Answered {
    session: Session,
    pairing: SenderPairing,
}

/// The end of a pairing on the sender.
pub enum PairEnd {
    /// Store `{receiver device_id, name, psk}`.
    Paired([u8; PSK_LEN]),
    /// The receiver said the code did not match.
    Mismatch,
    Failed(u8),
}

impl Answered {
    /// RESUME for this run (§6.1).
    pub fn resume_record(&self) -> Vec<u8> {
        resume_record(&self.session.resume_id())
    }

    pub fn read_ack(mut self, kind: u8, body: &[u8]) -> PairEnd {
        match read_reply(&mut self.session, kind, body) {
            Ok((PAIRED, mac_r)) if mac_r.len() == MAC_LEN => match self.pairing.confirm(&mac_r) {
                Ok(psk) => PairEnd::Paired(psk),
                Err(_) => PairEnd::Mismatch,
            },
            Ok((MISMATCH, _)) => PairEnd::Mismatch,
            Ok((status, _)) => PairEnd::Failed(status),
            Err(Reply::Refused(status) | Reply::Ack(status)) => PairEnd::Failed(status),
        }
    }
}

/// Words for a status, for logs and for the sender's user.
pub fn status_name(status: u8) -> &'static str {
    match status {
        QUEUED => "queued",
        UNSUPPORTED => "unsupported",
        TOO_LARGE => "too_large",
        BUSY => "busy",
        DECLINED => "declined",
        PAIRED => "paired",
        MISMATCH => "mismatch",
        UNKNOWN_PAIR => "unknown_pair",
        UNPAIRED_OFF => "unpaired_off",
        PAIRING_OFF => "pairing_off",
        UNREADABLE => "unreadable",
        NO_RUN => "no_run",
        NOT_NEARBY => "not_nearby",
        _ => "unknown",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn info(flags: u8, id: u8) -> Info {
        Info {
            flags,
            psm: 0x0083,
            device_id: [id; 16],
        }
    }

    /// Splits one record the way the other side's [`Records`] would see it.
    fn one(rec: &[u8]) -> (u8, Vec<u8>) {
        let mut r = Records::new();
        r.push(rec);
        let got = r.next_record().unwrap().unwrap();
        assert!(r.next_record().unwrap().is_none());
        got
    }

    #[test]
    fn records_survive_any_split() {
        let a = record(HELLO, &[7; 65]).unwrap();
        let b = record(REFUSE, &[0x10]).unwrap();
        let all = [a.clone(), b.clone()].concat();
        for cut in 0..all.len() {
            let mut r = Records::new();
            r.push(&all[..cut]);
            let mut got = Vec::new();
            while let Some(x) = r.next_record().unwrap() {
                got.push(x);
            }
            r.push(&all[cut..]);
            while let Some(x) = r.next_record().unwrap() {
                got.push(x);
            }
            assert_eq!(got, vec![(HELLO, vec![7; 65]), (REFUSE, vec![0x10])]);
        }
        assert!(record(MSG, &vec![0; MAX_BODY + 1]).is_err());
        let mut r = Records::new();
        r.push(&[MSG, 0x00, 0x40, 0x01]);
        assert!(r.next_record().is_err());
    }

    #[test]
    fn info_round_trips_and_refuses_other_versions() {
        let i = info(FLAG_UNPAIRED | FLAG_PAIRING, 0xab);
        let v = i.encode();
        assert_eq!(&v[..4], &[0x03, 0x03, 0x83, 0x00]);
        assert_eq!(Info::parse(&v).unwrap(), i);
        let mut bad = v;
        bad[0] = 0x02;
        assert!(Info::parse(&bad).is_err());
        assert!(Info::parse(&v[..19]).is_err());
    }

    #[test]
    fn payloads_round_trip_canonically() {
        for p in [
            Payload::Text {
                from: "akyl".into(),
                body: "hello".into(),
            },
            Payload::Url {
                from: "akyl".into(),
                body: "https://example.org/".into(),
            },
            Payload::Secret {
                from: "akyl".into(),
                body: "door 4512".into(),
            },
            Payload::Pair {
                from: "Pixel".into(),
                device_id: [9; 16],
            },
        ] {
            let bytes = p.encode().unwrap();
            assert_eq!(Payload::decode(&bytes).unwrap(), p);
        }
        // Deterministic order sorts the encoded keys: "t" (shortest) before "body" before "from".
        let bytes = Payload::Text {
            from: "a".into(),
            body: "b".into(),
        }
        .encode()
        .unwrap();
        assert_eq!(
            hex::encode(&bytes),
            "a3617464746578746462 6f647961626466726f6d6161".replace(' ', "")
        );
    }

    #[test]
    fn decoding_refuses_duplicates_bad_types_and_bad_text() {
        let dup = [
            0xa3, 0x61, b't', 0x64, b't', b'e', b'x', b't', 0x61, b't', 0x64, b't', b'e', b'x',
            b't', 0x64, b'f', b'r', b'o', b'm', 0x61, b'a',
        ];
        assert!(Payload::decode(&dup).is_err());
        assert!(Payload::decode(&[0x80]).is_err());
        let url = Payload::Url {
            from: "a".into(),
            body: "ftp://x".into(),
        };
        assert!(url.encode().is_err());
        let from = Payload::Text {
            from: "a\u{202e}b".into(),
            body: "x".into(),
        };
        assert!(from.encode().is_err());
    }

    fn files(names: &[&str]) -> Payload {
        Payload::Files {
            from: "akyl".into(),
            items: names
                .iter()
                .enumerate()
                .map(|(i, n)| FileItem {
                    name: (*n).into(),
                    size: i as u64 * 1000,
                })
                .collect(),
            at: vec!["http://192.168.1.27:40123/v3/00112233445566778899aabbccddeeff".into()],
        }
    }

    #[test]
    fn a_files_offer_round_trips_and_drops_unknown_locations() {
        let p = files(&["a.jpg", "Résumé 2026.pdf", "empty"]);
        assert_eq!(Payload::decode(&p.encode().unwrap()).unwrap(), p);
        assert_eq!(p.files_plain(), 3000);
        // A location of a kind this version does not know is dropped; the http one stays.
        let Payload::Files { at, .. } = &p else {
            unreachable!()
        };
        let text = |s: &str| Value::Text(s.into());
        let map = crate::cbor::canonical_map(vec![
            ("t", text("files")),
            ("from", text("akyl")),
            (
                "items",
                Value::Array(vec![crate::cbor::canonical_map(vec![
                    ("name", text("a")),
                    ("size", Value::Integer(1.into())),
                ])]),
            ),
            (
                "at",
                Value::Array(vec![
                    crate::cbor::canonical_map(vec![("via", text("wifi-direct"))]),
                    crate::cbor::canonical_map(vec![("via", text("http")), ("url", text(&at[0]))]),
                ]),
            ),
        ]);
        let Payload::Files { at: got, items, .. } =
            Payload::decode(&crate::cbor::encode(&map)).unwrap()
        else {
            panic!()
        };
        assert_eq!((got, items.len()), (at.clone(), 1));
    }

    #[test]
    fn a_files_offer_with_bad_names_or_no_place_to_fetch_is_refused() {
        for names in [
            &["../x"][..],
            &["a/b"],
            &["."],
            &[""],
            &["a\u{202e}b"],
            &["same", "same"],
            &[],
        ] {
            assert!(files(names).encode().is_err(), "{names:?}");
        }
        let many: Vec<String> = (0..=MAX_ITEMS).map(|i| format!("f{i}")).collect();
        assert!(files(&many.iter().map(String::as_str).collect::<Vec<_>>())
            .encode()
            .is_err());
        let Payload::Files { from, items, .. } = files(&["a"]) else {
            unreachable!()
        };
        assert!(Payload::Files {
            from: from.clone(),
            items: items.clone(),
            at: vec![]
        }
        .encode()
        .is_err());
        assert!(Payload::Files {
            from: from.clone(),
            items: items.clone(),
            at: vec!["https://x/".into()]
        }
        .encode()
        .is_err());
        let huge = vec![
            FileItem {
                name: "a".into(),
                size: u64::MAX,
            },
            FileItem {
                name: "b".into(),
                size: 2,
            },
        ];
        assert!(Payload::Files {
            from,
            items: huge,
            at: vec!["http://10.0.0.1/".into()]
        }
        .encode()
        .is_err());
    }

    #[test]
    fn an_offer_with_no_location_this_receiver_knows_is_answered_unsupported() {
        let i = info(FLAG_UNPAIRED, 1);
        let (r, hello) = ReceiverHello::new(i).unwrap();
        let (_, b) = one(&hello);
        let text = |s: &str| Value::Text(s.into());
        let map = crate::cbor::canonical_map(vec![
            ("t", text("files")),
            ("from", text("later")),
            (
                "items",
                Value::Array(vec![crate::cbor::canonical_map(vec![
                    ("name", text("a")),
                    ("size", Value::Integer(1.into())),
                ])]),
            ),
            (
                "at",
                Value::Array(vec![crate::cbor::canonical_map(vec![(
                    "via",
                    text("l2cap"),
                )])]),
            ),
        ]);
        let (_, msg, _) = noise::respond(
            Mode::Anon,
            &i.encode(),
            &b,
            None,
            &crate::cbor::encode(&map),
        )
        .unwrap();
        let (k, b) = one(&record(MSG, &msg_body(Mode::Anon, None, &msg)).unwrap());
        let Incoming::Refused {
            status,
            record: ack,
            ..
        } = r.read_msg(k, &b, &[])
        else {
            panic!("not refused")
        };
        assert_eq!(status, UNSUPPORTED);
        assert!(
            !ack.is_empty(),
            "an ACK goes back, so the sender can fall back"
        );

        // A receiver that fetches over the CoC (§8.6) queues the same offer.
        let (r, hello) = ReceiverHello::new(i).unwrap();
        let r = r.with_l2cap_files();
        let (_, b) = one(&hello);
        let (_, msg, _) = noise::respond(
            Mode::Anon,
            &i.encode(),
            &b,
            None,
            &crate::cbor::encode(&map),
        )
        .unwrap();
        let (k, b) = one(&record(MSG, &msg_body(Mode::Anon, None, &msg)).unwrap());
        let Incoming::Message(got) = r.read_msg(k, &b, &[]) else {
            panic!("not queued")
        };
        let Payload::Files { at, .. } = got.payload else {
            panic!("not files")
        };
        assert_eq!(at, vec![AT_L2CAP.to_string()]);
    }

    #[test]
    fn an_offer_carries_http_and_l2cap_and_a_receiver_without_l2cap_keeps_the_url() {
        let url = "http://192.168.1.27:40123/v3/00112233445566778899aabbccddeeff".to_string();
        let files = Payload::Files {
            from: "Pixel".into(),
            items: vec![FileItem {
                name: "a.jpg".into(),
                size: 3,
            }],
            at: vec![url.clone(), AT_L2CAP.into()],
        };
        let encoded = files.encode().unwrap();
        assert_eq!(Payload::decode(&encoded).unwrap(), files);
        // Only the CoC is a valid offer too; any other non-http location is not.
        let only = Payload::Files {
            from: "Pixel".into(),
            items: vec![FileItem {
                name: "a".into(),
                size: 1,
            }],
            at: vec![AT_L2CAP.into()],
        };
        assert!(only.encode().is_ok());
        let ftp = Payload::Files {
            from: "Pixel".into(),
            items: vec![FileItem {
                name: "a".into(),
                size: 1,
            }],
            at: vec!["ftp://x/".into()],
        };
        assert!(ftp.encode().is_err());

        let i = info(FLAG_UNPAIRED, 1);
        for l2cap in [false, true] {
            let (r, hello) = ReceiverHello::new(i).unwrap();
            let r = if l2cap { r.with_l2cap_files() } else { r };
            let (_, b) = one(&hello);
            let (_, msg, _) = noise::respond(Mode::Anon, &i.encode(), &b, None, &encoded).unwrap();
            let (k, b) = one(&record(MSG, &msg_body(Mode::Anon, None, &msg)).unwrap());
            let Incoming::Message(got) = r.read_msg(k, &b, &[]) else {
                panic!("not queued")
            };
            let Payload::Files { at, .. } = got.payload else {
                panic!("not files")
            };
            let want = if l2cap {
                vec![url.clone(), AT_L2CAP.into()]
            } else {
                vec![url.clone()]
            };
            assert_eq!(at, want);
        }
    }

    #[test]
    fn both_ends_of_a_paired_files_send_hold_one_bulk_key() {
        let i = info(0, 1);
        let psk = [0x42u8; 32];
        let (r, hello) = ReceiverHello::new(i).unwrap();
        let (k, b) = one(&hello);
        let offer = files(&["a.jpg"]);
        let (sent, msg) = send(&i, k, &b, Some(&psk), &offer).unwrap();
        let (k, b) = one(&msg);
        let Incoming::Message(got) = r.read_msg(k, &b, &pair_keys(&[([2; 16], psk)])) else {
            panic!("not a message")
        };
        assert_eq!(got.payload, offer);
        assert_eq!(got.bulk_key(), sent.bulk_key());
        assert_ne!(got.bulk_key(), [0; 32]);
    }

    fn pair_keys(pairs: &[([u8; 16], [u8; 32])]) -> Vec<PairKey<'_>> {
        pairs
            .iter()
            .map(|(device_id, psk)| PairKey { device_id, psk })
            .collect()
    }

    #[test]
    fn an_anon_send_is_acked() {
        let i = info(FLAG_UNPAIRED, 1);
        let (r, hello) = ReceiverHello::new(i).unwrap();
        let (k, b) = one(&hello);
        let payload = Payload::Url {
            from: "akyl".into(),
            body: "https://example.org/".into(),
        };
        let (sent, msg) = send(&i, k, &b, None, &payload).unwrap();
        let (k, b) = one(&msg);
        let Incoming::Message(mut got) = r.read_msg(k, &b, &[]) else {
            panic!("not a message")
        };
        assert_eq!(got.payload, payload);
        assert_eq!(got.paired, None);
        let (k, b) = one(&got.ack(QUEUED).unwrap());
        assert_eq!(sent.read_ack(k, &b), Reply::Ack(QUEUED));
    }

    #[test]
    fn a_secret_never_goes_anon_and_a_receiver_refuses_one_that_does() {
        let i = info(FLAG_UNPAIRED, 1);
        let (r, hello) = ReceiverHello::new(i).unwrap();
        let (k, b) = one(&hello);
        let secret = Payload::Secret {
            from: "Pixel".into(),
            body: "door 4512".into(),
        };
        assert!(
            send(&i, k, &b, None, &secret).is_err(),
            "the sender will not"
        );
        // A sender that does anyway: refused with an ACK, and nothing to copy.
        let (_, msg, _) =
            noise::respond(Mode::Anon, &i.encode(), &b, None, &secret.encode().unwrap()).unwrap();
        let (k, b) = one(&record(MSG, &msg_body(Mode::Anon, None, &msg)).unwrap());
        let Incoming::Refused {
            status,
            record: ack,
            ..
        } = r.read_msg(k, &b, &[])
        else {
            panic!("not refused")
        };
        assert_eq!(status, UNSUPPORTED);
        assert!(!ack.is_empty());
    }

    #[test]
    fn anon_is_refused_when_unpaired_is_off_and_the_sender_will_not_try() {
        let i = info(0, 1);
        let (r, hello) = ReceiverHello::new(i).unwrap();
        let (k, b) = one(&hello);
        let payload = Payload::Text {
            from: "a".into(),
            body: "b".into(),
        };
        assert!(send(&i, k, &b, None, &payload).is_err());
        // A sender that read INFO with UNPAIRED set, and the receiver cleared it since.
        let (_, msg) = send(&info(FLAG_UNPAIRED, 1), k, &b, None, &payload).unwrap();
        let (k, b) = one(&msg);
        let Incoming::Refused { status, record, .. } = r.read_msg(k, &b, &[]) else {
            panic!()
        };
        assert_eq!(status, UNPAIRED_OFF);
        assert_eq!(one(&record), (REFUSE, vec![UNPAIRED_OFF]));
    }

    #[test]
    fn a_stale_info_fails_at_the_first_tag() {
        let (r, hello) = ReceiverHello::new(info(FLAG_UNPAIRED, 1)).unwrap();
        let (k, b) = one(&hello);
        let other = Info {
            psm: 0x0099,
            ..info(FLAG_UNPAIRED, 1)
        };
        let (_, msg) = send(
            &other,
            k,
            &b,
            None,
            &Payload::Text {
                from: "a".into(),
                body: "b".into(),
            },
        )
        .unwrap();
        let (k, b) = one(&msg);
        assert!(matches!(
            r.read_msg(k, &b, &[]),
            Incoming::Refused {
                status: UNREADABLE,
                ..
            }
        ));
    }

    /// Pairs a sender with id 2 to a receiver with id 1, returns both PSKs.
    fn run_pairing(typed: &[u8; 6], first: Option<&Payload>) -> (Option<NewPair>, PairEnd) {
        let i = info(FLAG_PAIRING, 1);
        let (r, hello) = ReceiverHello::new(i).unwrap();
        let (k, b) = one(&hello);
        let (pairing, msg) = pair(&i, k, &b, "Pixel", [2; 16]).unwrap();
        let (k, b) = one(&msg);
        let Incoming::Pair(req) = r.read_msg(k, &b, &[]) else {
            panic!("not a pairing")
        };
        assert_eq!((req.from.as_str(), req.device_id), ("Pixel", [2; 16]));
        let (waiting, chal) = req.challenge(b"482913").unwrap();
        let (k, b) = one(&chal);
        let PairStep::Challenge(challenged) = pairing.read_challenge(k, &b) else {
            panic!("no challenge")
        };
        let (answered, fin) = challenged.answer(typed, first).unwrap();
        let (k, b) = one(&fin);
        match waiting.finish(k, &b) {
            Finished::Paired(new) => {
                let (k, b) = one(&new.ack);
                let end = answered.read_ack(k, &b);
                (Some(new), end)
            }
            Finished::Failed { record, .. } => {
                let (k, b) = one(&record);
                (None, answered.read_ack(k, &b))
            }
        }
    }

    #[test]
    fn a_pairing_then_a_paired_send() {
        let secret = Payload::Secret {
            from: "Pixel".into(),
            body: "door 4512".into(),
        };
        let (new, end) = run_pairing(b"482913", Some(&secret));
        let new = new.unwrap();
        let PairEnd::Paired(psk) = end else {
            panic!("sender did not pair")
        };
        assert_eq!(psk, new.psk);
        assert_eq!((new.name.as_str(), new.device_id), ("Pixel", [2; 16]));
        assert_eq!(new.first, Some(secret));

        // Later, with UNPAIRED off: PAIRED still goes through, found among other records.
        let i = info(0, 1);
        let held = [([5; 16], [5; 32]), ([2; 16], new.psk)];
        let (r, hello) = ReceiverHello::new(i).unwrap();
        let (k, b) = one(&hello);
        let payload = Payload::Text {
            from: "anything".into(),
            body: "hi".into(),
        };
        let (sent, msg) = send(&i, k, &b, Some(&psk), &payload).unwrap();
        let (k, b) = one(&msg);
        let Incoming::Message(mut got) = r.read_msg(k, &b, &pair_keys(&held)) else {
            panic!()
        };
        assert_eq!(got.paired, Some([2; 16]));
        let (k, b) = one(&got.ack(QUEUED).unwrap());
        assert_eq!(sent.read_ack(k, &b), Reply::Ack(QUEUED));
    }

    #[test]
    fn a_pairing_resumes_on_a_new_coc_and_only_its_own_pair_fin_ends_it() {
        let i = info(FLAG_PAIRING, 1);
        let (r, hello) = ReceiverHello::new(i).unwrap();
        let (k, b) = one(&hello);
        let (pairing, msg) = pair(&i, k, &b, "Pixel", [2; 16]).unwrap();
        let (k, b) = one(&msg);
        let Incoming::Pair(req) = r.read_msg(k, &b, &[]) else {
            panic!()
        };
        let (waiting, chal) = req.challenge(b"482913").unwrap();
        let (k, b) = one(&chal);
        let PairStep::Challenge(challenged) = pairing.read_challenge(k, &b) else {
            panic!()
        };
        // The CoC drops while the user types. The sender answers, and on a new CoC writes
        // RESUME, then the same PAIR_FIN.
        let (answered, fin) = challenged.answer(b"482913", None).unwrap();
        let (k, b) = one(&answered.resume_record());
        let id = read_resume(k, &b).expect("a RESUME");
        assert_eq!(id, waiting.resume_id());
        assert_eq!(read_resume(MSG, &b), None);
        assert_eq!(read_resume(RESUME, &b[1..]), None);

        // Someone without the session's keys names the run: it is given back, no guess spent.
        let (k, fin_body) = one(&fin);
        let mut forged = fin_body.clone();
        forged[10] ^= 1;
        let Err(waiting) = waiting.resume_finish(k, &forged) else {
            panic!("a forged PAIR_FIN ended the run")
        };
        let Err(waiting) = waiting.resume_finish(MSG, &fin_body) else {
            panic!("not a PAIR_FIN, yet it ended the run")
        };
        // The sender's own PAIR_FIN pairs both.
        let Ok(Finished::Paired(new)) = waiting.resume_finish(k, &fin_body) else {
            panic!("did not pair")
        };
        let (k, b) = one(&new.ack);
        let PairEnd::Paired(psk) = answered.read_ack(k, &b) else {
            panic!("sender did not pair")
        };
        assert_eq!(psk, new.psk);

        // A RESUME for a run that is gone is refused, unauthenticated.
        let (k, b) = one(&no_run_record());
        assert_eq!((k, b.as_slice()), (REFUSE, &[NO_RUN][..]));
    }

    #[test]
    fn a_resumed_wrong_code_ends_the_run() {
        let i = info(FLAG_PAIRING, 1);
        let (r, hello) = ReceiverHello::new(i).unwrap();
        let (k, b) = one(&hello);
        let (pairing, msg) = pair(&i, k, &b, "Pixel", [2; 16]).unwrap();
        let (k, b) = one(&msg);
        let Incoming::Pair(req) = r.read_msg(k, &b, &[]) else {
            panic!()
        };
        let (waiting, chal) = req.challenge(b"482913").unwrap();
        let (k, b) = one(&chal);
        let PairStep::Challenge(challenged) = pairing.read_challenge(k, &b) else {
            panic!()
        };
        let (answered, fin) = challenged.answer(b"000000", None).unwrap();
        let (k, b) = one(&fin);
        // One guess per run, on whichever CoC it comes: an opened PAIR_FIN ends it.
        let Ok(Finished::Failed { record, .. }) = waiting.resume_finish(k, &b) else {
            panic!("a wrong code paired")
        };
        let (k, b) = one(&record);
        assert!(matches!(answered.read_ack(k, &b), PairEnd::Mismatch));
    }

    #[test]
    fn a_wrong_code_pairs_nobody_and_says_so() {
        let (new, end) = run_pairing(b"482914", None);
        assert!(new.is_none());
        assert!(matches!(end, PairEnd::Mismatch));
    }

    #[test]
    fn a_decline_after_the_code_is_shown_reaches_the_sender_as_declined() {
        let i = info(FLAG_PAIRING, 1);
        let (r, hello) = ReceiverHello::new(i).unwrap();
        let (k, b) = one(&hello);
        let (pairing, msg) = pair(&i, k, &b, "Pixel", [2; 16]).unwrap();
        let (k, b) = one(&msg);
        let Incoming::Pair(req) = r.read_msg(k, &b, &[]) else {
            panic!()
        };
        let (waiting, chal) = req.challenge(b"482913").unwrap();
        let (k, b) = one(&chal);
        let PairStep::Challenge(challenged) = pairing.read_challenge(k, &b) else {
            panic!()
        };
        // The receiver's user cancels while the sender's user is still typing.
        let declined = waiting.decline().unwrap();
        let (answered, _fin) = challenged.answer(b"482913", None).unwrap();
        let (k, b) = one(&declined);
        assert!(matches!(
            answered.read_ack(k, &b),
            PairEnd::Failed(DECLINED)
        ));
    }

    #[test]
    fn files_are_never_a_pairings_first_payload() {
        let i = info(FLAG_PAIRING, 1);
        let (r, hello) = ReceiverHello::new(i).unwrap();
        let (k, b) = one(&hello);
        let (pairing, msg) = pair(&i, k, &b, "Pixel", [2; 16]).unwrap();
        let (k, b) = one(&msg);
        let Incoming::Pair(req) = r.read_msg(k, &b, &[]) else {
            panic!()
        };
        let (_waiting, chal) = req.challenge(b"482913").unwrap();
        let (k, b) = one(&chal);
        let PairStep::Challenge(challenged) = pairing.read_challenge(k, &b) else {
            panic!()
        };
        assert!(challenged
            .answer(b"482913", Some(&files(&["a.jpg"])))
            .is_err());
    }

    #[test]
    fn a_paired_send_with_an_unknown_psk_is_refused() {
        let i = info(0, 1);
        let (r, hello) = ReceiverHello::new(i).unwrap();
        let (k, b) = one(&hello);
        let payload = Payload::Text {
            from: "a".into(),
            body: "b".into(),
        };
        let (sent, msg) = send(&i, k, &b, Some(&[7; 32]), &payload).unwrap();
        let (k, b) = one(&msg);
        let held = [([2; 16], [8; 32])];
        let Incoming::Refused { status, record, .. } = r.read_msg(k, &b, &pair_keys(&held)) else {
            panic!()
        };
        assert_eq!(status, UNKNOWN_PAIR);
        let (k, b) = one(&record);
        assert_eq!(sent.read_ack(k, &b), Reply::Refused(UNKNOWN_PAIR));
    }

    #[test]
    fn pairing_is_refused_when_off_and_a_decline_reaches_the_sender() {
        let off = info(FLAG_UNPAIRED, 1);
        let (_, hello) = ReceiverHello::new(off).unwrap();
        let (k, b) = one(&hello);
        assert!(pair(&off, k, &b, "Pixel", [2; 16]).is_err());

        let on = info(FLAG_PAIRING, 1);
        let (r, hello) = ReceiverHello::new(on).unwrap();
        let (k, b) = one(&hello);
        let (pairing, msg) = pair(&on, k, &b, "Pixel", [2; 16]).unwrap();
        let (k, b) = one(&msg);
        let Incoming::Pair(req) = r.read_msg(k, &b, &[]) else {
            panic!()
        };
        let (k, b) = one(&req.decline().unwrap());
        assert!(matches!(pairing.read_challenge(k, &b), PairStep::Declined));
    }

    #[test]
    fn a_pair_payload_outside_pair_mode_is_unsupported() {
        let i = info(FLAG_UNPAIRED, 1);
        let (r, hello) = ReceiverHello::new(i).unwrap();
        let (_, b) = one(&hello);
        let payload = Payload::Pair {
            from: "x".into(),
            device_id: [3; 16],
        }
        .encode()
        .unwrap();
        let (_, msg, _) = noise::respond(Mode::Anon, &i.encode(), &b[..], None, &payload).unwrap();
        let body = msg_body(Mode::Anon, None, &msg);
        assert!(matches!(
            r.read_msg(MSG, &body, &[]),
            Incoming::Refused {
                status: UNSUPPORTED,
                ..
            }
        ));
    }

    #[test]
    fn a_lan_block_round_trips_and_keeps_only_private_addresses() {
        use std::net::IpAddr;
        let addrs: Vec<IpAddr> = [
            "192.168.1.27",
            "10.0.0.2",
            "8.8.8.8",
            "fd12::1",
            "2001:db8::1",
            "fe80::1",
            "172.16.0.9",
            "172.32.0.1",
        ]
        .iter()
        .map(|a| a.parse().unwrap())
        .collect();
        let lan = Lan {
            token: [7; TOKEN_LEN],
            port: 41234,
            addrs,
        };
        let i = info(FLAG_UNPAIRED, 1);
        let served = i.serve(Some(&lan));
        assert_eq!(served[1] & FLAG_LAN, FLAG_LAN);
        assert_eq!(Info::parse(&served).unwrap().device_id, i.device_id);
        let got = Lan::parse(&served).unwrap().unwrap();
        assert_eq!((got.token, got.port), ([7; TOKEN_LEN], 41234));
        // Public, global and link-local addresses never go out, and at most 4 do.
        let want: Vec<IpAddr> = ["192.168.1.27", "10.0.0.2", "fd12::1", "172.16.0.9"]
            .iter()
            .map(|a| a.parse().unwrap())
            .collect();
        assert_eq!(got.addrs, want);
        // Without LAN there is no block, and a cut one is refused.
        assert_eq!(Lan::parse(&i.serve(None)).unwrap(), None);
        assert_eq!(i.serve(None).len(), INFO_LEN);
        assert!(Lan::parse(&served[..served.len() - 1]).is_err());
    }

    #[test]
    fn the_handshake_binds_info_without_its_lan_part() {
        // A sender on a cached INFO with LAN and another token, a receiver whose listener is
        // down now: one session all the same (§5.1).
        let lan = Lan {
            token: [9; TOKEN_LEN],
            port: 5000,
            addrs: vec!["192.168.1.2".parse().unwrap()],
        };
        let receiver = info(FLAG_UNPAIRED, 1);
        let cached = Info::parse(&receiver.serve(Some(&lan))).unwrap();
        assert_ne!(cached.encode(), receiver.encode());
        assert_eq!(cached.bound(), receiver.bound());
        let (r, hello) = ReceiverHello::new(receiver).unwrap();
        let (k, b) = one(&hello);
        let payload = Payload::Text {
            from: "a".into(),
            body: "b".into(),
        };
        let (_, msg) = send(&cached, k, &b, None, &payload).unwrap();
        let (k, b) = one(&msg);
        assert!(matches!(r.read_msg(k, &b, &[]), Incoming::Message(_)));
    }

    #[test]
    fn without_a_token_only_paired_gets_through() {
        let i = info(FLAG_UNPAIRED | FLAG_PAIRING, 1);
        let psk = [0x42u8; 32];
        let payload = Payload::Text {
            from: "a".into(),
            body: "b".into(),
        };
        // ANON: not_nearby, and nothing is shown.
        let (r, hello) = ReceiverHello::new(i).unwrap();
        let (k, b) = one(&hello);
        let (_, msg) = send(&i, k, &b, None, &payload).unwrap();
        let (k, b) = one(&msg);
        let Incoming::Refused { status, record, .. } = r.without_token().read_msg(k, &b, &[])
        else {
            panic!("taken")
        };
        assert_eq!(status, NOT_NEARBY);
        assert_eq!(one(&record), (REFUSE, vec![NOT_NEARBY]));
        assert_eq!(status_name(NOT_NEARBY), "not_nearby");
        // PAIR: the same.
        let (r, hello) = ReceiverHello::new(i).unwrap();
        let (k, b) = one(&hello);
        let (_, msg) = pair(&i, k, &b, "phone", [3; 16]).unwrap();
        let (k, b) = one(&msg);
        assert!(matches!(
            r.without_token().read_msg(k, &b, &[]),
            Incoming::Refused {
                status: NOT_NEARBY,
                ..
            }
        ));
        // PAIRED: taken.
        let (r, hello) = ReceiverHello::new(i).unwrap();
        let (k, b) = one(&hello);
        let (_, msg) = send(&i, k, &b, Some(&psk), &payload).unwrap();
        let (k, b) = one(&msg);
        assert!(matches!(
            r.without_token()
                .read_msg(k, &b, &pair_keys(&[([2; 16], psk)])),
            Incoming::Message(_)
        ));
    }

    #[test]
    fn a_preamble_carries_a_token_or_none() {
        let token = new_token().unwrap();
        assert_eq!(read_preamble(&preamble(Some(&token))), Some(Some(token)));
        assert_eq!(read_preamble(&preamble(None)), Some(None));
        let mut bad = preamble(Some(&token));
        bad[0] = b'X';
        assert_eq!(read_preamble(&bad), None);
    }
}
