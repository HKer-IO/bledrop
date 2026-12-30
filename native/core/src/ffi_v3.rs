//! v3 sender ops for the bindings (`SPEC.md`). A session is a state machine, so it
//! lives here under a handle; each op takes the next record the radio read and gives the
//! next record to write. A record read comes in as `kind` and hex `record` (its body); a
//! record to write goes out whole, as hex `record`.

use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use serde_json::{json, Map, Value};

use crate::pair::{self, DEVICE_ID_LEN};
use crate::v3::{self, Info, PairEnd, PairStep, Payload, Reply};

type Args = Map<String, Value>;

enum State {
    Sent(v3::Sent),
    Pairing(v3::Pairing),
    Challenged(v3::Challenged),
    Answered(v3::Answered),
    Hello(v3::ReceiverHello),
    Received(v3::Received),
    PairRequest(v3::PairRequest),
    PairChallenged(v3::PairChallenged),
}

/// A payload as `{t, from, body}`.
fn payload_json(p: &Payload) -> Value {
    match p {
        Payload::Text { from, body } => json!({"t": "text", "from": from, "body": body}),
        Payload::Url { from, body } => json!({"t": "url", "from": from, "body": body}),
        Payload::Secret { from, body } => json!({"t": "secret", "from": from, "body": body}),
        Payload::Pair { from, device_id } => {
            json!({"t": "pair", "from": from, "id": hex::encode(device_id)})
        }
        Payload::Files { from, items, at } => json!({
            "t": "files", "from": from, "at": at,
            "items": items.iter().map(|i| json!({"name": i.name, "size": i.size})).collect::<Vec<_>>(),
        }),
    }
}

/// `pairs: [{device_id, psk}]`, every pair record the receiver holds.
fn pair_keys(a: &Args) -> Result<Vec<([u8; DEVICE_ID_LEN], [u8; 32])>, String> {
    let Some(list) = a.get("pairs").and_then(Value::as_array) else {
        return Ok(Vec::new());
    };
    list.iter()
        .map(|p| {
            let p = p.as_object().ok_or("a pair is not an object")?;
            Ok((
                fixed::<DEVICE_ID_LEN>(p, "device_id")?,
                fixed::<32>(p, "psk")?,
            ))
        })
        .collect()
}

/// A session no op has touched for this long is dropped: the longest wait in a session is
/// the user typing a code (120 s). A channel that ends early, or a peer that opens one and
/// never writes, leaves its session behind, and this is what frees it.
const SESSION_TTL: Duration = Duration::from_secs(300);
/// At most this many sessions are kept; past it the oldest goes, so a peer opening channels
/// over and over cannot grow the table.
const MAX_SESSIONS: usize = 64;

type Table = HashMap<u64, (Instant, State)>;

static SESSIONS: Mutex<Option<(u64, Table)>> = Mutex::new(None);

fn keep(state: State) -> u64 {
    keep_at(state, Instant::now())
}

fn keep_at(state: State, now: Instant) -> u64 {
    let mut guard = SESSIONS.lock().unwrap_or_else(|p| p.into_inner());
    let (next, table) = guard.get_or_insert_with(|| (1, HashMap::new()));
    table.retain(|_, (at, _)| now.saturating_duration_since(*at) < SESSION_TTL);
    while table.len() >= MAX_SESSIONS {
        let Some(oldest) = table
            .iter()
            .min_by_key(|(id, (at, _))| (*at, **id))
            .map(|(id, _)| *id)
        else {
            break;
        };
        table.remove(&oldest);
    }
    let id = *next;
    *next += 1;
    table.insert(id, (now, state));
    id
}

fn take(a: &Args) -> Result<State, String> {
    let id = a
        .get("session")
        .and_then(Value::as_u64)
        .ok_or("missing session")?;
    let mut guard = SESSIONS.lock().unwrap_or_else(|p| p.into_inner());
    match guard.as_mut().and_then(|(_, t)| t.remove(&id)) {
        Some((at, state)) if at.elapsed() < SESSION_TTL => Ok(state),
        _ => Err("no such session".to_string()),
    }
}

fn text<'a>(a: &'a Args, name: &str) -> Result<&'a str, String> {
    a.get(name)
        .and_then(Value::as_str)
        .ok_or_else(|| format!("missing text argument {name}"))
}

fn bytes(a: &Args, name: &str) -> Result<Vec<u8>, String> {
    hex::decode(text(a, name)?).map_err(|_| format!("argument {name} is not hex"))
}

fn fixed<const N: usize>(a: &Args, name: &str) -> Result<[u8; N], String> {
    bytes(a, name)?
        .try_into()
        .map_err(|_| format!("argument {name} must be {N} bytes"))
}

fn kind(a: &Args) -> Result<u8, String> {
    a.get("kind")
        .and_then(Value::as_u64)
        .and_then(|k| u8::try_from(k).ok())
        .ok_or_else(|| "missing kind".to_string())
}

fn info(a: &Args) -> Result<Info, String> {
    Info::parse(&bytes(a, "info")?).map_err(|e| e.0.to_string())
}

/// `{t, from, body}`, or `{t: "files", from, items: [{name, size}], at: [url]}`, as a payload.
fn payload(a: &Args) -> Result<Payload, String> {
    if text(a, "t")? == "files" {
        let items = a
            .get("items")
            .and_then(Value::as_array)
            .ok_or("missing items")?;
        let items = items
            .iter()
            .map(|i| {
                let name = i
                    .get("name")
                    .and_then(Value::as_str)
                    .ok_or("an item has no name")?;
                let size = i
                    .get("size")
                    .and_then(Value::as_u64)
                    .ok_or("an item has no size")?;
                Ok(v3::FileItem {
                    name: name.into(),
                    size,
                })
            })
            .collect::<Result<Vec<_>, String>>()?;
        let at = a.get("at").and_then(Value::as_array).ok_or("missing at")?;
        let at = at
            .iter()
            .map(|u| {
                u.as_str()
                    .map(String::from)
                    .ok_or("a location is not a URL")
            })
            .collect::<Result<_, _>>()?;
        return Ok(Payload::Files {
            from: text(a, "from")?.into(),
            items,
            at,
        });
    }
    let (from, body) = (text(a, "from")?.to_string(), text(a, "body")?.to_string());
    Ok(match text(a, "t")? {
        "text" => Payload::Text { from, body },
        "url" => Payload::Url { from, body },
        "secret" => Payload::Secret { from, body },
        "auto" => Payload::text_or_url(&from, &body).map_err(|e| e.0.to_string())?,
        other => return Err(format!("unknown payload type {other}")),
    })
}

/// The process's one gate for TCP sessions (§4.1).
fn gate() -> &'static crate::lan_gate::LanGate {
    static GATE: std::sync::OnceLock<crate::lan_gate::LanGate> = std::sync::OnceLock::new();
    GATE.get_or_init(Default::default)
}

/// The v3 ops, or None when `op` is not one of them.
pub(crate) fn run(op: &str, a: &Args) -> Option<Result<Value, String>> {
    let e = |err: crate::protocol::ProtocolError| err.0.to_string();
    let result = (|| -> Result<Value, String> {
        Ok(match op {
            "v3_info" => {
                let i = info(a)?;
                // `lan.preamble` opens a TCP connection with this read's token; a paired sender
                // on a cached INFO opens with `preamble_paired` (no token), §4.1.
                let lan = v3::Lan::parse(&bytes(a, "info")?).map_err(e)?.map(|l| {
                    json!({"port": l.port, "addrs": l.addrs.iter().map(|a| a.to_string()).collect::<Vec<_>>(),
                           "preamble": hex::encode(v3::preamble(Some(&l.token)))})
                });
                json!({"flags": i.flags, "psm": i.psm, "device_id": hex::encode(i.device_id),
                       "unpaired": i.takes_unpaired(), "pairing": i.takes_pairing(),
                       "lan": lan, "preamble_paired": hex::encode(v3::preamble(None))})
            }
            // Whether a files offer can go over v3 at all (§8.1): names, count, size, and room in
            // one MSG. A sender checks before trying v3, and sends any other over v1/v2.
            "v3_check_files" => {
                let offer = payload(a)?;
                let encoded = offer.encode().map_err(e)?;
                // MSG adds the mode, hint, ephemeral and tag to the payload.
                if encoded.len() + 1 + 8 + 65 + 16 > v3::MAX_BODY {
                    return Err("the offer does not fit one message".into());
                }
                Value::Bool(true)
            }
            "v3_new_device_id" => json!(hex::encode(v3::new_device_id().map_err(e)?)),
            "v3_send" => {
                let psk = match a.get("psk") {
                    None | Some(Value::Null) => None,
                    Some(_) => Some(fixed::<32>(a, "psk")?),
                };
                let payload = payload(a)?;
                let (sent, msg) = v3::send(
                    &info(a)?,
                    kind(a)?,
                    &bytes(a, "record")?,
                    psk.as_ref(),
                    &payload,
                )
                .map_err(e)?;
                // A files body is sealed under this key (SPEC.md §8.2), once the ACK says queued.
                let bulk =
                    matches!(payload, Payload::Files { .. }).then(|| hex::encode(sent.bulk_key()));
                json!({"session": keep(State::Sent(sent)), "record": hex::encode(msg), "bulk_key": bulk})
            }
            "v3_read_ack" => {
                let State::Sent(sent) = take(a)? else {
                    return Err("session is not a send".into());
                };
                match sent.read_ack(kind(a)?, &bytes(a, "record")?) {
                    Reply::Ack(status) => json!({"ack": status, "status": v3::status_name(status)}),
                    Reply::Refused(status) => {
                        json!({"refused": status, "status": v3::status_name(status)})
                    }
                }
            }
            "v3_pair" => {
                let my_id = fixed::<DEVICE_ID_LEN>(a, "device_id")?;
                let (pairing, msg) = v3::pair(
                    &info(a)?,
                    kind(a)?,
                    &bytes(a, "record")?,
                    text(a, "from")?,
                    my_id,
                )
                .map_err(e)?;
                json!({"session": keep(State::Pairing(pairing)), "record": hex::encode(msg)})
            }
            "v3_pair_challenge" => {
                let State::Pairing(pairing) = take(a)? else {
                    return Err("session is not a pairing".into());
                };
                match pairing.read_challenge(kind(a)?, &bytes(a, "record")?) {
                    PairStep::Challenge(c) => {
                        json!({"step": "challenge", "session": keep(State::Challenged(c))})
                    }
                    PairStep::Declined => json!({"step": "declined"}),
                    PairStep::Refused(status) => {
                        json!({"step": "refused", "status": v3::status_name(status)})
                    }
                }
            }
            "v3_pair_answer" => {
                // The arguments first: a mistyped code leaves the session, to be answered again.
                let code = pair::parse_code(text(a, "code")?).map_err(e)?;
                let first = match a.get("first") {
                    Some(Value::Object(first)) => Some(payload(first)?),
                    _ => None,
                };
                let State::Challenged(c) = take(a)? else {
                    return Err("session has no challenge".into());
                };
                let (answered, fin) = c.answer(&code, first.as_ref()).map_err(e)?;
                // `resume`: written before PAIR_FIN again on a new CoC, should this one have
                // dropped while the user typed (SPEC.md §6.1).
                let resume = answered.resume_record();
                json!({"session": keep(State::Answered(answered)), "record": hex::encode(fin), "resume": hex::encode(resume)})
            }
            "v3_pair_end" => {
                let State::Answered(answered) = take(a)? else {
                    return Err("session is not answered".into());
                };
                match answered.read_ack(kind(a)?, &bytes(a, "record")?) {
                    PairEnd::Paired(psk) => json!({"end": "paired", "psk": hex::encode(psk)}),
                    PairEnd::Mismatch => json!({"end": "mismatch"}),
                    PairEnd::Failed(status) => {
                        json!({"end": "failed", "status": v3::status_name(status)})
                    }
                }
            }
            "v3_recv_hello" => {
                let (hello, record) = v3::ReceiverHello::new(info(a)?).map_err(e)?;
                // `"l2cap": true`: this receiver fetches files over the offer's CoC (§8.6).
                let hello = if a.get("l2cap").and_then(Value::as_bool) == Some(true) {
                    hello.with_l2cap_files()
                } else {
                    hello
                };
                // `"near": false`: over TCP without a good token (§4.1), only PAIRED is taken.
                let hello = if a.get("near").and_then(Value::as_bool) == Some(false) {
                    hello.without_token()
                } else {
                    hello
                };
                json!({"session": keep(State::Hello(hello)), "record": hex::encode(record)})
            }
            "v3_recv_msg" => {
                let State::Hello(hello) = take(a)? else {
                    return Err("session is not a receiver's HELLO".into());
                };
                let held = pair_keys(a)?;
                let keys: Vec<v3::PairKey<'_>> = held
                    .iter()
                    .map(|(device_id, psk)| v3::PairKey { device_id, psk })
                    .collect();
                match hello.read_msg(kind(a)?, &bytes(a, "record")?, &keys) {
                    v3::Incoming::Message(received) => {
                        let mut out = payload_json(&received.payload);
                        out["incoming"] = json!("message");
                        out["paired"] = received
                            .paired
                            .map_or(Value::Null, |id| json!(hex::encode(id)));
                        if matches!(received.payload, Payload::Files { .. }) {
                            out["bulk_key"] = json!(hex::encode(received.bulk_key()));
                        }
                        out["session"] = json!(keep(State::Received(received)));
                        out
                    }
                    v3::Incoming::Pair(request) => json!({
                        "incoming": "pair", "from": request.from, "device_id": hex::encode(request.device_id),
                        "session": keep(State::PairRequest(request)),
                    }),
                    v3::Incoming::Refused {
                        status,
                        record,
                        why,
                    } => json!({
                        "incoming": "refused", "status": v3::status_name(status), "why": why, "record": hex::encode(record),
                    }),
                }
            }
            "v3_recv_ack" => {
                let State::Received(mut received) = take(a)? else {
                    return Err("session is not a message".into());
                };
                let status = a
                    .get("status")
                    .and_then(Value::as_u64)
                    .and_then(|s| u8::try_from(s).ok())
                    .ok_or("missing status")?;
                json!({"record": hex::encode(received.ack(status).map_err(e)?)})
            }
            "v3_new_code" => {
                json!({"code": String::from_utf8_lossy(&pair::new_code().map_err(e)?)})
            }
            "v3_recv_challenge" => {
                let code = pair::parse_code(text(a, "code")?).map_err(e)?;
                let State::PairRequest(request) = take(a)? else {
                    return Err("session is not a pairing request".into());
                };
                let (waiting, record) = request.challenge(&code).map_err(e)?;
                json!({"session": keep(State::PairChallenged(waiting)), "record": hex::encode(record)})
            }
            "v3_recv_decline" => {
                // Before the code is shown, or after it.
                let record = match take(a)? {
                    State::PairRequest(request) => request.decline().map_err(e)?,
                    State::PairChallenged(waiting) => waiting.decline().map_err(e)?,
                    _ => return Err("session is not a pairing".into()),
                };
                json!({"record": hex::encode(record)})
            }
            "v3_recv_finish" => {
                let State::PairChallenged(waiting) = take(a)? else {
                    return Err("session has no challenge out".into());
                };
                match waiting.finish(kind(a)?, &bytes(a, "record")?) {
                    v3::Finished::Paired(new) => json!({
                        "end": "paired", "device_id": hex::encode(new.device_id), "name": new.name,
                        "psk": hex::encode(new.psk), "ack": hex::encode(&new.ack),
                        "first": new.first.as_ref().map_or(Value::Null, payload_json),
                    }),
                    v3::Finished::Failed { why, record } => {
                        json!({"end": "failed", "why": why, "record": hex::encode(record)})
                    }
                }
            }
            // The receiver's own listener over the local network (§4.1, `lan_gate`): the
            // platform accepts and pumps bytes, and asks the gate who gets in.
            "v3_lan_listening" => {
                let nets = a
                    .get("nets")
                    .and_then(Value::as_array)
                    .ok_or("missing nets")?;
                let nets = nets
                    .iter()
                    .map(|n| {
                        let addr = n
                            .get("addr")
                            .and_then(Value::as_str)
                            .and_then(|s| s.parse().ok())
                            .ok_or("a net has no address")?;
                        let prefix = n
                            .get("prefix")
                            .and_then(Value::as_u64)
                            .and_then(|p| u8::try_from(p).ok())
                            .ok_or("a net has no prefix")?;
                        Ok((addr, prefix))
                    })
                    .collect::<Result<Vec<_>, String>>()?;
                let port = a
                    .get("port")
                    .and_then(Value::as_u64)
                    .and_then(|p| u16::try_from(p).ok())
                    .ok_or("missing port")?;
                gate().listening(port, nets);
                json!({"listening": gate().is_listening()})
            }
            // Which of `addrs` a receiver may listen on (§4.1): private IPv4 and unique-local
            // IPv6 only, so a platform binds nothing the internet can reach.
            "v3_lan_private" => {
                let addrs = a
                    .get("addrs")
                    .and_then(Value::as_array)
                    .ok_or("missing addrs")?;
                let kept: Vec<&str> = addrs
                    .iter()
                    .filter_map(Value::as_str)
                    .filter(|s| {
                        s.parse::<std::net::IpAddr>()
                            .is_ok_and(|ip| v3::is_lan_address(&ip))
                    })
                    .collect();
                json!({"addrs": kept})
            }
            "v3_lan_stopped" => {
                gate().stopped();
                Value::Null
            }
            // INFO for one GATT read by `peer`: with LAN and a fresh token while listening.
            "v3_lan_info" => {
                json!({"info": hex::encode(gate().info_for(&info(a)?, text(a, "peer")?))})
            }
            "v3_lan_arrive" => {
                let source: std::net::IpAddr = text(a, "source")?
                    .parse()
                    .map_err(|_| "source is not an address")?;
                match gate().arrive(source) {
                    Some(t) => json!({"ticket": t.0}),
                    None => json!({"refused": true}),
                }
            }
            "v3_lan_gone" => {
                gate().gone(crate::lan_gate::Ticket(
                    a.get("ticket")
                        .and_then(Value::as_u64)
                        .ok_or("missing ticket")?,
                ));
                Value::Null
            }
            "v3_lan_admit" => {
                let ticket = crate::lan_gate::Ticket(
                    a.get("ticket")
                        .and_then(Value::as_u64)
                        .ok_or("missing ticket")?,
                );
                match gate().admit(ticket, &bytes(a, "preamble")?) {
                    Some(ad) => {
                        json!({"slot": ad.slot.0, "near": ad.near, "evict": ad.evict.map(|s| s.0)})
                    }
                    None => json!({"refused": true}),
                }
            }
            "v3_lan_free" => {
                gate().free(crate::lan_gate::Slot(
                    a.get("slot")
                        .and_then(Value::as_u64)
                        .ok_or("missing slot")?,
                ));
                Value::Null
            }
            "v3_drop" => {
                let _ = take(a);
                Value::Null
            }
            _ => return Err(String::new()),
        })
    })();
    match result {
        Err(msg) if msg.is_empty() => None,
        other => Some(other),
    }
}

#[cfg(test)]
mod tests {
    use crate::ffi::call;
    use crate::v3::{self, Finished, Incoming, Info, ReceiverHello};
    use serde_json::{json, Value};

    fn ask(request: Value) -> Value {
        let reply: Value = serde_json::from_str(&call(&request.to_string())).unwrap();
        reply
            .get("ok")
            .cloned()
            .unwrap_or_else(|| panic!("{reply}"))
    }

    fn split(record_hex: &Value) -> (u8, Vec<u8>) {
        let rec = hex::decode(record_hex.as_str().unwrap()).unwrap();
        let mut r = v3::Records::new();
        r.push(&rec);
        r.next_record().unwrap().unwrap()
    }

    #[test]
    fn a_receiver_binding_lets_in_over_tcp_through_the_gate() {
        let base = Info {
            flags: v3::FLAG_UNPAIRED | v3::FLAG_PAIRING,
            psm: 192,
            device_id: [3; 16],
        };
        let base_hex = hex::encode(base.encode());
        assert_eq!(
            ask(
                json!({"op": "v3_lan_listening", "port": 4100, "nets": [{"addr": "10.9.8.7", "prefix": 24}]})
            )["listening"],
            true
        );
        // A GATT read gets INFO with LAN and a token; a sender reads its preamble from it.
        let served = ask(json!({"op": "v3_lan_info", "info": base_hex, "peer": "central-1"}))
            ["info"]
            .clone();
        let read = ask(json!({"op": "v3_info", "info": served}));
        assert_eq!(read["lan"]["addrs"], json!(["10.9.8.7"]));
        let preamble = read["lan"]["preamble"].clone();
        // Its connection gets in as near; a second without a token from elsewhere, paired only.
        let t = ask(json!({"op": "v3_lan_arrive", "source": "10.9.8.50"}))["ticket"].clone();
        let near = ask(json!({"op": "v3_lan_admit", "ticket": t, "preamble": preamble}));
        assert_eq!(
            (near["near"].clone(), near["evict"].clone()),
            (json!(true), Value::Null)
        );
        let t = ask(json!({"op": "v3_lan_arrive", "source": "10.9.8.51"}))["ticket"].clone();
        let far =
            ask(json!({"op": "v3_lan_admit", "ticket": t, "preamble": read["preamble_paired"]}));
        assert_eq!(far["near"], false);
        // That session refuses an unpaired message as not_nearby.
        let hello = ask(json!({"op": "v3_recv_hello", "info": base_hex, "near": false}));
        let (k, b) = split(&hello["record"]);
        let sent = ask(
            json!({"op": "v3_send", "info": base_hex, "kind": k, "record": hex::encode(b), "t": "text", "from": "x", "body": "hi"}),
        );
        let (k, b) = split(&sent["record"]);
        let got = ask(
            json!({"op": "v3_recv_msg", "session": hello["session"], "kind": k, "record": hex::encode(b), "pairs": []}),
        );
        assert_eq!(
            (got["incoming"].clone(), got["status"].clone()),
            (json!("refused"), json!("not_nearby"))
        );
        ask(json!({"op": "v3_lan_free", "slot": near["slot"]}));
        ask(json!({"op": "v3_lan_free", "slot": far["slot"]}));
        let kept = ask(
            json!({"op": "v3_lan_private", "addrs": ["192.168.1.114", "2a0d:3341::9", "fd78:7a52::1", "8.8.8.8"]}),
        );
        assert_eq!(kept["addrs"], json!(["192.168.1.114", "fd78:7a52::1"]));
        // Another subnet is closed at once; stopped, INFO has no LAN.
        assert_eq!(
            ask(json!({"op": "v3_lan_arrive", "source": "10.9.9.1"}))["refused"],
            true
        );
        ask(json!({"op": "v3_lan_stopped"}));
        assert_eq!(
            ask(json!({"op": "v3_lan_info", "info": base_hex, "peer": "central-1"}))["info"],
            json!(base_hex)
        );
    }

    #[test]
    fn info_tells_a_binding_how_to_reach_the_receiver_over_tcp() {
        let info = Info {
            flags: v3::FLAG_UNPAIRED,
            psm: 0,
            device_id: [1; 16],
        };
        let lan = v3::Lan {
            token: [5; 8],
            port: 4100,
            addrs: vec!["192.168.1.27".parse().unwrap()],
        };
        let got = ask(json!({"op": "v3_info", "info": hex::encode(info.serve(Some(&lan)))}));
        assert_eq!(got["psm"], 0);
        assert_eq!(got["lan"]["port"], 4100);
        assert_eq!(got["lan"]["addrs"], json!(["192.168.1.27"]));
        assert_eq!(
            got["lan"]["preamble"],
            hex::encode(v3::preamble(Some(&[5; 8])))
        );
        assert_eq!(got["preamble_paired"], hex::encode(v3::preamble(None)));
        let plain = ask(json!({"op": "v3_info", "info": hex::encode(info.encode())}));
        assert_eq!(plain["lan"], Value::Null);
    }

    #[test]
    fn a_binding_pairs_then_sends_paired() {
        let info = Info {
            flags: v3::FLAG_UNPAIRED | v3::FLAG_PAIRING,
            psm: 0x83,
            device_id: [1; 16],
        };
        let info_hex = hex::encode(info.encode());
        assert_eq!(ask(json!({"op": "v3_info", "info": info_hex}))["psm"], 0x83);

        let (r, hello) = ReceiverHello::new(info).unwrap();
        let (_, hello) = split(&json!(hex::encode(hello)));
        let out = ask(
            json!({"op": "v3_pair", "info": info_hex, "kind": 1, "record": hex::encode(&hello),
                             "from": "Seeker", "device_id": hex::encode([2u8; 16])}),
        );
        let (k, b) = split(&out["record"]);
        let Incoming::Pair(req) = r.read_msg(k, &b, &[]) else {
            panic!()
        };
        let (waiting, chal) = req.challenge(b"123456").unwrap();
        let (k, b) = split(&json!(hex::encode(chal)));
        let step = ask(
            json!({"op": "v3_pair_challenge", "session": out["session"], "kind": k, "record": hex::encode(b)}),
        );
        assert_eq!(step["step"], "challenge");
        // A mistyped code is an error, and the session waits for the right one.
        let typo: Value = serde_json::from_str(&call(
            &json!({"op": "v3_pair_answer", "session": step["session"], "code": "12345"})
                .to_string(),
        ))
        .unwrap();
        assert_eq!(typo["err"], "the code is 6 digits");
        let fin = ask(
            json!({"op": "v3_pair_answer", "session": step["session"], "code": "123 456",
                             "first": {"t": "secret", "from": "Seeker", "body": "door 4512"}}),
        );
        let (k, b) = split(&fin["resume"]);
        assert_eq!(v3::read_resume(k, &b), Some(waiting.resume_id()));
        let (k, b) = split(&fin["record"]);
        let Finished::Paired(new) = waiting.finish(k, &b) else {
            panic!()
        };
        assert_eq!(
            new.first,
            Some(v3::Payload::Secret {
                from: "Seeker".into(),
                body: "door 4512".into()
            })
        );
        let (k, b) = split(&json!(hex::encode(&new.ack)));
        let end = ask(
            json!({"op": "v3_pair_end", "session": fin["session"], "kind": k, "record": hex::encode(b)}),
        );
        assert_eq!(end["end"], "paired");
        assert_eq!(end["psk"], hex::encode(new.psk));

        let (r, hello) = ReceiverHello::new(info).unwrap();
        let (_, hello) = split(&json!(hex::encode(hello)));
        let out = ask(
            json!({"op": "v3_send", "info": info_hex, "kind": 1, "record": hex::encode(&hello),
                             "psk": end["psk"], "t": "auto", "from": "Seeker", "body": "https://example.org/"}),
        );
        let (k, b) = split(&out["record"]);
        let keys = [v3::PairKey {
            device_id: &new.device_id,
            psk: &new.psk,
        }];
        let Incoming::Message(mut got) = r.read_msg(k, &b, &keys) else {
            panic!()
        };
        assert_eq!(got.paired, Some([2; 16]));
        assert_eq!(
            got.payload,
            v3::Payload::Url {
                from: "Seeker".into(),
                body: "https://example.org/".into()
            }
        );
        let (k, b) = split(&json!(hex::encode(got.ack(v3::QUEUED).unwrap())));
        let ack = ask(
            json!({"op": "v3_read_ack", "session": out["session"], "kind": k, "record": hex::encode(b)}),
        );
        assert_eq!(ack["status"], "queued");
        assert!(serde_json::from_str::<Value>(&call(
            &json!({"op": "v3_read_ack", "session": out["session"], "kind": 3, "record": ""})
                .to_string()
        ))
        .unwrap()
        .get("err")
        .is_some());
    }

    #[test]
    fn a_binding_sends_and_reads_a_files_offer_with_its_bulk_key() {
        let info = Info {
            flags: v3::FLAG_UNPAIRED,
            psm: 0x83,
            device_id: [1; 16],
        };
        let info_hex = hex::encode(info.encode());
        let hello = ask(json!({"op": "v3_recv_hello", "info": info_hex}));
        let (k, b) = split(&hello["record"]);
        let items = json!([{"name": "a.jpg", "size": 70000}, {"name": "b.txt", "size": 0}]);
        let at = json!(["http://192.168.1.2:4000/v3/00112233445566778899aabbccddeeff"]);
        let out = ask(
            json!({"op": "v3_send", "info": info_hex, "kind": k, "record": hex::encode(b),
                             "t": "files", "from": "Mac", "items": items, "at": at}),
        );
        let (k, b) = split(&out["record"]);
        let got = ask(
            json!({"op": "v3_recv_msg", "session": hello["session"], "kind": k, "record": hex::encode(b)}),
        );
        assert_eq!(
            (got["t"].as_str(), &got["items"], &got["at"]),
            (Some("files"), &items, &at)
        );
        assert_eq!(got["bulk_key"], out["bulk_key"]);
        assert_eq!(out["bulk_key"].as_str().map(str::len), Some(64));
        assert_eq!(
            ask(
                json!({"op": "v3_check_files", "t": "files", "from": "Mac", "items": items, "at": at})
            ),
            json!(true)
        );
        let bad: Value = serde_json::from_str(&call(
            &json!({"op": "v3_check_files", "t": "files", "from": "Mac",
            "items": [{"name": "v1..2.pdf", "size": 1}], "at": at})
            .to_string(),
        ))
        .unwrap();
        assert!(bad.get("err").is_some());
        let many: Vec<Value> = (0..250)
            .map(|i| json!({"name": format!("{i:0>70}"), "size": 1}))
            .collect();
        let big: Value = serde_json::from_str(&call(
            &json!({"op": "v3_check_files", "t": "files", "from": "Mac", "items": many, "at": at})
                .to_string(),
        ))
        .unwrap();
        assert_eq!(big["err"], "the offer does not fit one message");
        // Text sends carry no bulk key.
        let hello = ask(json!({"op": "v3_recv_hello", "info": info_hex}));
        let (k, b) = split(&hello["record"]);
        let out = ask(
            json!({"op": "v3_send", "info": info_hex, "kind": k, "record": hex::encode(b), "t": "text", "from": "Mac", "body": "hi"}),
        );
        assert!(out["bulk_key"].is_null());
    }

    #[test]
    fn a_session_left_too_long_is_dropped() {
        let info = Info {
            flags: v3::FLAG_UNPAIRED,
            psm: 0x83,
            device_id: [7; 16],
        };
        let (hello, _) = ReceiverHello::new(info).unwrap();
        let Some(then) = std::time::Instant::now().checked_sub(super::SESSION_TTL) else {
            return;
        };
        let id = super::keep_at(super::State::Hello(hello), then);
        let reply: Value = serde_json::from_str(&call(
            &json!({"op": "v3_recv_msg", "session": id, "kind": 2, "record": ""}).to_string(),
        ))
        .unwrap();
        assert_eq!(reply["err"], "no such session");
    }

    #[test]
    fn a_binding_receives_a_pairing_and_a_paired_message() {
        let info = Info {
            flags: v3::FLAG_PAIRING,
            psm: 0x83,
            device_id: [1; 16],
        };
        let info_hex = hex::encode(info.encode());
        let hello = ask(json!({"op": "v3_recv_hello", "info": info_hex}));
        let (k, b) = split(&hello["record"]);
        let (pairing, msg) = v3::pair(&info, k, &b, "akyl", [2; 16]).unwrap();
        let (k, b) = split(&json!(hex::encode(msg)));
        let got = ask(
            json!({"op": "v3_recv_msg", "session": hello["session"], "kind": k, "record": hex::encode(b)}),
        );
        assert_eq!(
            (got["incoming"].as_str(), got["from"].as_str()),
            (Some("pair"), Some("akyl"))
        );
        let code = ask(json!({"op": "v3_new_code"}))["code"]
            .as_str()
            .unwrap()
            .to_string();
        let chal = ask(json!({"op": "v3_recv_challenge", "session": got["session"], "code": code}));
        let (k, b) = split(&chal["record"]);
        let v3::PairStep::Challenge(c) = pairing.read_challenge(k, &b) else {
            panic!()
        };
        let (answered, fin) = c.answer(code.as_bytes().try_into().unwrap(), None).unwrap();
        let (k, b) = split(&json!(hex::encode(fin)));
        let end = ask(
            json!({"op": "v3_recv_finish", "session": chal["session"], "kind": k, "record": hex::encode(b)}),
        );
        assert_eq!(end["end"], "paired");
        let (k, b) = split(&end["ack"]);
        let v3::PairEnd::Paired(psk) = answered.read_ack(k, &b) else {
            panic!()
        };
        assert_eq!(hex::encode(psk), end["psk"].as_str().unwrap());

        let hello = ask(json!({"op": "v3_recv_hello", "info": info_hex}));
        let (k, b) = split(&hello["record"]);
        let payload = v3::Payload::Secret {
            from: "x".into(),
            body: "door".into(),
        };
        let (sent, msg) = v3::send(&info, k, &b, Some(&psk), &payload).unwrap();
        let (k, b) = split(&json!(hex::encode(msg)));
        let pairs = json!([{"device_id": hex::encode([2u8; 16]), "psk": end["psk"]}]);
        let got = ask(
            json!({"op": "v3_recv_msg", "session": hello["session"], "kind": k, "record": hex::encode(b), "pairs": pairs}),
        );
        assert_eq!(
            (got["t"].as_str(), got["paired"].as_str()),
            (Some("secret"), Some(hex::encode([2u8; 16]).as_str()))
        );
        let ack = ask(json!({"op": "v3_recv_ack", "session": got["session"], "status": 0}));
        let (k, b) = split(&ack["record"]);
        assert_eq!(sent.read_ack(k, &b), v3::Reply::Ack(v3::QUEUED));
    }
}
