//! Linux ATT client on a raw L2CAP socket, for receivers that BlueZ's own
//! GATT client cannot read: an iPhone answers its reads with ATT error 0x0e,
//! and a Mac bonded over classic Bluetooth is never reached over LE at all.
//!
//! The kernel accepts the socket only when it is bound to the ATT channel.
//! bluetoothd shares that channel, so anything that is not the answer to our
//! own request is skipped.

use std::collections::HashMap;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::time::{Duration, Instant};

use crate::l2cap::{self as coc, sockaddr, SockAddrL2, BDADDR_LE_PUBLIC, BDADDR_LE_RANDOM};
use crate::protocol;

const ATT_CID: u16 = 4;
/// The error when a device answers and has no bledrop service.
pub const NO_SERVICE: &str = "no bledrop service";

const ERROR: u8 = 0x01;
const MTU_REQ: u8 = 0x02;
const MTU_RSP: u8 = 0x03;
const READ_BY_TYPE_REQ: u8 = 0x08;
const READ_BY_TYPE_RSP: u8 = 0x09;
const READ_REQ: u8 = 0x0A;
const READ_RSP: u8 = 0x0B;
const READ_BY_GROUP_REQ: u8 = 0x10;
const READ_BY_GROUP_RSP: u8 = 0x11;
const WRITE_REQ: u8 = 0x12;
const WRITE_RSP: u8 = 0x13;
const NOT_FOUND: u8 = 0x0A;
const PRIMARY_SERVICE: u16 = 0x2800;
const CHARACTERISTIC: u16 = 0x2803;
/// The largest PDU this side takes, which is the size of the socket's read buffer.
const MTU: u16 = 512;

/// One ATT bearer: whole PDUs in, whole PDUs out.
pub trait Bearer {
    fn send(&mut self, pdu: &[u8]) -> Result<(), String>;
    fn recv(&mut self) -> Result<Vec<u8>, String>;
}

enum Refused {
    /// The receiver answered with this ATT error code.
    Att(u8),
    Link(String),
}

/// Send one request and wait for its answer, skipping everything meant for bluetoothd.
/// What to send back when the receiver asks this side something.
///
/// A phone or a Mac runs its own GATT client over the same bearer. It drops the
/// link when a request of its own goes unanswered for 30 seconds, so each one
/// gets an answer: this side has no attributes.
fn answer(op: u8, pdu: &[u8]) -> Option<Vec<u8>> {
    const INDICATION: u8 = 0x1D;
    const CONFIRMATION: u8 = 0x1E;
    const COMMAND: u8 = 0x40;
    match op {
        MTU_REQ => Some([&[MTU_RSP][..], &MTU.to_le_bytes()].concat()),
        INDICATION => Some(vec![CONFIRMATION]),
        // Requests have even opcodes. Commands carry the command bit and want no answer.
        op if op % 2 == 0 && op & COMMAND == 0 => {
            let handle = pdu.get(1..3).unwrap_or(&[0, 0]);
            Some(vec![ERROR, op, handle[0], handle[1], NOT_FOUND])
        }
        _ => None,
    }
}

fn request(bearer: &mut impl Bearer, pdu: &[u8], expect: u8) -> Result<Vec<u8>, Refused> {
    bearer.send(pdu).map_err(Refused::Link)?;
    loop {
        let rsp = bearer.recv().map_err(Refused::Link)?;
        match rsp.first() {
            None => return Err(Refused::Link("receiver closed the connection".into())),
            Some(&op) if op == expect => return Ok(rsp),
            Some(&ERROR) if rsp.len() >= 5 && rsp[1] == pdu[0] => return Err(Refused::Att(rsp[4])),
            Some(&op) => {
                if let Some(reply) = answer(op, &rsp) {
                    bearer.send(&reply).map_err(Refused::Link)?;
                }
            }
        }
    }
}

/// A UUID as ATT sends it, least significant byte first.
fn uuid_text(raw: &[u8]) -> Result<String, String> {
    let hex: String = raw.iter().rev().map(|b| format!("{b:02x}")).collect();
    match raw.len() {
        2 => Ok(format!("0000{hex}-0000-1000-8000-00805f9b34fb")),
        16 => Ok(format!(
            "{}-{}-{}-{}-{}",
            &hex[..8],
            &hex[8..12],
            &hex[12..16],
            &hex[16..20],
            &hex[20..]
        )),
        _ => Err("receiver sent a UUID of unknown length".into()),
    }
}

fn u16_at(bytes: &[u8], at: usize) -> u16 {
    u16::from_le_bytes([bytes[at], bytes[at + 1]])
}

/// Walk one "read by type" listing from `start` to `end`. `each` gets every record and returns the handle to continue after.
fn walk(
    bearer: &mut impl Bearer,
    op: (u8, u8),
    kind: u16,
    mut start: u16,
    end: u16,
    min: usize,
    what: &str,
    mut each: impl FnMut(&[u8]) -> Result<u16, String>,
) -> Result<(), String> {
    while start <= end {
        let mut pdu = vec![op.0];
        for field in [start, end, kind] {
            pdu.extend(field.to_le_bytes());
        }
        let rsp = match request(bearer, &pdu, op.1) {
            Ok(rsp) => rsp,
            Err(Refused::Att(NOT_FOUND)) => break,
            Err(Refused::Att(code)) => {
                return Err(format!(
                    "receiver rejected {what} discovery (ATT error {code:#04x})"
                ))
            }
            Err(Refused::Link(e)) => return Err(e),
        };
        let length = *rsp.get(1).unwrap_or(&0) as usize;
        if length < min || (rsp.len() - 2) % length != 0 || rsp.len() == 2 {
            return Err(format!("receiver sent a broken {what} list"));
        }
        let mut last = start;
        for record in rsp[2..].chunks(length) {
            last = each(record)?;
        }
        if last < start || last == u16::MAX {
            break;
        }
        start = last + 1;
    }
    Ok(())
}

/// Value handles of the bledrop characteristics, by UUID.
pub fn discover(bearer: &mut impl Bearer) -> Result<HashMap<String, u16>, String> {
    // At the default MTU of 23 a listing carries one 128-bit characteristic per round trip.
    // A Mac serves about seventy, which took seven seconds. A receiver that refuses stays at 23.
    if let Err(Refused::Link(e)) = request(
        bearer,
        &[&[MTU_REQ][..], &MTU.to_le_bytes()].concat(),
        MTU_RSP,
    ) {
        return Err(e);
    }
    let mut service = None;
    let mut seen = Vec::new();
    walk(
        bearer,
        (READ_BY_GROUP_REQ, READ_BY_GROUP_RSP),
        PRIMARY_SERVICE,
        1,
        u16::MAX,
        6,
        "service",
        |record| {
            let (begin, end) = (u16_at(record, 0), u16_at(record, 2));
            if uuid_text(&record[4..])? == protocol::SERVICE_UUID {
                service = Some((begin, end));
                seen.push((begin, end));
            }
            Ok(end)
        },
    )?;
    // A Mac or an iPhone keeps a quit app's service for a while; the newest is the last.
    if seen.len() > 1 {
        eprintln!(
            "bledrop: {} Sidepass services at {seen:?}; using the last",
            seen.len()
        );
    }
    let (begin, end) = service.ok_or(NO_SERVICE)?;
    let mut handles = HashMap::new();
    walk(
        bearer,
        (READ_BY_TYPE_REQ, READ_BY_TYPE_RSP),
        CHARACTERISTIC,
        begin,
        end,
        7,
        "characteristic",
        |record| {
            handles.insert(uuid_text(&record[5..])?, u16_at(record, 3));
            Ok(u16_at(record, 0))
        },
    )?;
    // NAME only: a v3 receiver serves NAME and INFO, nothing else (`SPEC.md` §3), and
    // one without INFO is told apart by the caller, as a receiver that needs an update.
    if !handles.contains_key(protocol::NAME_UUID) {
        return Err("bledrop service is incomplete".into());
    }
    Ok(handles)
}

pub fn read(bearer: &mut impl Bearer, handle: u16) -> Result<Vec<u8>, String> {
    let pdu = [&[READ_REQ][..], &handle.to_le_bytes()].concat();
    match request(bearer, &pdu, READ_RSP) {
        Ok(rsp) => Ok(rsp[1..].to_vec()),
        Err(Refused::Att(code)) => Err(format!("receiver rejected a read (ATT error {code:#04x})")),
        Err(Refused::Link(e)) => Err(e),
    }
}

pub fn write(bearer: &mut impl Bearer, handle: u16, value: &[u8]) -> Result<(), String> {
    let pdu = [&[WRITE_REQ][..], &handle.to_le_bytes(), value].concat();
    match request(bearer, &pdu, WRITE_RSP) {
        Ok(_) => Ok(()),
        Err(Refused::Att(code)) => {
            Err(format!("receiver rejected a write (ATT error {code:#04x})"))
        }
        Err(Refused::Link(e)) => Err(e),
    }
}

struct Socket(OwnedFd);

impl Bearer for Socket {
    fn send(&mut self, pdu: &[u8]) -> Result<(), String> {
        let n = unsafe { libc::write(self.0.as_raw_fd(), pdu.as_ptr().cast(), pdu.len()) };
        if n == pdu.len() as isize {
            Ok(())
        } else {
            Err(format!("write failed: {}", io::Error::last_os_error()))
        }
    }

    fn recv(&mut self) -> Result<Vec<u8>, String> {
        let mut buf = vec![0u8; MTU as usize];
        let n = unsafe { libc::read(self.0.as_raw_fd(), buf.as_mut_ptr().cast(), buf.len()) };
        if n < 0 {
            let e = io::Error::last_os_error();
            let timed_out = matches!(
                e.kind(),
                io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
            );
            return Err(if timed_out {
                "timed out waiting for the receiver".into()
            } else {
                format!("read failed: {e}")
            });
        }
        buf.truncate(n as usize);
        Ok(buf)
    }
}

fn open_socket(
    local: [u8; 6],
    remote: [u8; 6],
    random: bool,
    wait: Duration,
) -> io::Result<Socket> {
    let check = |rc: libc::c_int| {
        if rc < 0 {
            Err(io::Error::last_os_error())
        } else {
            Ok(rc)
        }
    };
    let fd = unsafe {
        OwnedFd::from_raw_fd(check(libc::socket(
            libc::AF_BLUETOOTH,
            libc::SOCK_SEQPACKET | libc::SOCK_CLOEXEC,
            0,
        ))?)
    };
    let set = |level, name, value: &[u8]| {
        check(unsafe {
            libc::setsockopt(
                fd.as_raw_fd(),
                level,
                name,
                value.as_ptr().cast(),
                value.len() as libc::socklen_t,
            )
        })
    };
    // Low security, so the link does not ask the receiver to pair.
    set(
        coc::SOL_BLUETOOTH,
        coc::BT_SECURITY,
        &[coc::BT_SECURITY_LOW, 0],
    )?;
    let wait = libc::timeval {
        tv_sec: wait.as_secs() as libc::time_t,
        tv_usec: wait.subsec_micros() as libc::suseconds_t,
    };
    let wait = unsafe {
        std::slice::from_raw_parts(
            (&wait as *const libc::timeval).cast::<u8>(),
            std::mem::size_of::<libc::timeval>(),
        )
    };
    set(libc::SOL_SOCKET, libc::SO_RCVTIMEO, wait)?;
    set(libc::SOL_SOCKET, libc::SO_SNDTIMEO, wait)?;
    let len = std::mem::size_of::<SockAddrL2>() as libc::socklen_t;
    let mut local = sockaddr(0, local, BDADDR_LE_PUBLIC);
    local.cid = ATT_CID.to_le();
    check(unsafe { libc::bind(fd.as_raw_fd(), (&local as *const SockAddrL2).cast(), len) })?;
    let mut remote = sockaddr(
        0,
        remote,
        if random {
            BDADDR_LE_RANDOM
        } else {
            BDADDR_LE_PUBLIC
        },
    );
    remote.cid = ATT_CID.to_le();
    check(unsafe { libc::connect(fd.as_raw_fd(), (&remote as *const SockAddrL2).cast(), len) })?;
    Ok(Socket(fd))
}

/// Connect over LE and find the bledrop characteristics. Retries while an
/// earlier connection to the same device is still going down. The caller
/// keeps a scan running: a connect issued while the controller is idle times out.
const REFUSALS_RETRIED: u32 = 3;

fn open_blocking(
    local: [u8; 6],
    remote: [u8; 6],
    random: bool,
    wait: Duration,
) -> Result<(Socket, HashMap<String, u16>), String> {
    let deadline = Instant::now() + wait;
    let mut refusals = 0;
    loop {
        let left = deadline
            .saturating_duration_since(Instant::now())
            .max(Duration::from_millis(200));
        match open_socket(local, remote, random, left) {
            Ok(mut socket) => {
                let handles = discover(&mut socket)?;
                return Ok((socket, handles));
            }
            Err(e) if e.raw_os_error() == Some(libc::EBUSY) && Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(300))
            }
            // A Mac that is busy refuses one connect and takes the next.
            Err(e)
                if e.raw_os_error() == Some(libc::ECONNREFUSED)
                    && refusals < REFUSALS_RETRIED
                    && Instant::now() < deadline =>
            {
                refusals += 1;
                std::thread::sleep(Duration::from_secs(1));
            }
            Err(e)
                if matches!(
                    e.raw_os_error(),
                    Some(libc::ETIMEDOUT | libc::EHOSTDOWN | libc::EHOSTUNREACH | libc::EAGAIN)
                ) =>
            {
                return Err("timed out connecting to the receiver".into());
            }
            Err(e) => return Err(format!("could not connect over LE: {e}")),
        }
    }
}

/// A receiver reached over the raw ATT socket. Blocking calls. Run them off the async runtime.
pub struct Link {
    socket: Socket,
    handles: HashMap<String, u16>,
}

/// `local` and `remote` read left to right as printed.
pub fn open(local: [u8; 6], remote: [u8; 6], random: bool, wait: Duration) -> Result<Link, String> {
    let (socket, handles) = open_blocking(local, remote, random, wait)?;
    Ok(Link { socket, handles })
}

impl Link {
    pub fn has(&self, uuid: &str) -> bool {
        self.handles.contains_key(&uuid.to_ascii_lowercase())
    }

    fn handle(&self, uuid: &str) -> Result<u16, String> {
        self.handles
            .get(&uuid.to_ascii_lowercase())
            .copied()
            .ok_or(format!("receiver has no characteristic {uuid}"))
    }

    pub fn read(&mut self, uuid: &str) -> Result<Vec<u8>, String> {
        let handle = self.handle(uuid)?;
        read(&mut self.socket, handle)
    }

    pub fn write(&mut self, uuid: &str, value: &[u8]) -> Result<(), String> {
        let handle = self.handle(uuid)?;
        write(&mut self.socket, handle, value)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A receiver with other services around the bledrop one, answering from a handle table.
    struct Scripted {
        values: HashMap<u16, Vec<u8>>,
        queue: Vec<Vec<u8>>,
        written: Vec<(u16, Vec<u8>)>,
        /// The MTU this receiver answers with, or none when it refuses the exchange.
        mtu: Option<u16>,
        asked: Vec<u8>,
        /// The characteristics listed, when not [`characteristics`].
        only: Option<Vec<(u16, u16, &'static str)>>,
    }

    fn uuid_bytes(uuid: &str) -> Vec<u8> {
        let hex: String = uuid.chars().filter(|c| *c != '-').collect();
        (0..16)
            .rev()
            .map(|i| u8::from_str_radix(&hex[i * 2..i * 2 + 2], 16).unwrap())
            .collect()
    }

    fn characteristics() -> Vec<(u16, u16, &'static str)> {
        let uuids = [
            protocol::NAME_UUID,
            crate::v3recv::INFO_UUID,
            "6c6a0099-2c8b-4a8e-9b1e-7a3c5f0d0001",
        ]
        .into_iter();
        uuids
            .enumerate()
            .map(|(i, uuid)| (0x21 + 2 * i as u16, 0x22 + 2 * i as u16, uuid))
            .collect()
    }

    impl Bearer for Scripted {
        fn send(&mut self, pdu: &[u8]) -> Result<(), String> {
            let error = |code: u8| vec![ERROR, pdu[0], pdu[1], pdu[2], code];
            // bluetoothd shares the bearer, so something unrelated always arrives first.
            self.queue.push(vec![0x1B, 0x05, 0x00, 0xAA]);
            self.queue.push(vec![ERROR, 0x52, 0, 0, 0x0E]);
            self.asked.push(pdu[0]);
            let answer = match pdu[0] {
                MTU_REQ => match self.mtu {
                    Some(mtu) => [&[MTU_RSP][..], &mtu.to_le_bytes()].concat(),
                    None => error(0x06),
                },
                READ_BY_GROUP_REQ => match u16_at(pdu, 1) {
                    1 => vec![READ_BY_GROUP_RSP, 6, 1, 0, 0x0F, 0, 0x00, 0x18],
                    0x10 => [
                        vec![READ_BY_GROUP_RSP, 20, 0x20, 0, 0x40, 0],
                        uuid_bytes(protocol::SERVICE_UUID),
                    ]
                    .concat(),
                    0x41 => vec![READ_BY_GROUP_RSP, 6, 0x41, 0, 0x50, 0, 0x0F, 0x18],
                    _ => error(NOT_FOUND),
                },
                READ_BY_TYPE_REQ => {
                    let from = u16_at(pdu, 1);
                    // Two declarations at a time, to exercise the continuation.
                    let listed = self.only.clone().unwrap_or_else(characteristics);
                    let page: Vec<u8> = listed
                        .into_iter()
                        .filter(|c| c.0 >= from)
                        .take(2)
                        .flat_map(|(decl, value, uuid)| {
                            [
                                decl.to_le_bytes().to_vec(),
                                vec![0x02],
                                value.to_le_bytes().to_vec(),
                                uuid_bytes(uuid),
                            ]
                            .concat()
                        })
                        .collect();
                    if page.is_empty() {
                        error(NOT_FOUND)
                    } else {
                        [vec![READ_BY_TYPE_RSP, 21], page].concat()
                    }
                }
                READ_REQ => match self.values.get(&u16_at(pdu, 1)) {
                    Some(value) => [vec![READ_RSP], value.clone()].concat(),
                    None => error(0x0E),
                },
                WRITE_REQ => {
                    self.written.push((u16_at(pdu, 1), pdu[3..].to_vec()));
                    vec![WRITE_RSP]
                }
                _ => error(0x06),
            };
            self.queue.push(answer);
            Ok(())
        }

        fn recv(&mut self) -> Result<Vec<u8>, String> {
            if self.queue.is_empty() {
                Err("timed out waiting for the receiver".into())
            } else {
                Ok(self.queue.remove(0))
            }
        }
    }

    #[test]
    fn discovery_reads_and_writes_against_a_scripted_receiver() {
        let handle_of = |uuid: &str| {
            characteristics()
                .into_iter()
                .find(|c| c.2 == uuid)
                .unwrap()
                .1
        };
        let mut receiver = Scripted {
            values: HashMap::from([(handle_of(protocol::NAME_UUID), b"Desk".to_vec())]),
            queue: Vec::new(),
            written: Vec::new(),
            mtu: Some(185),
            asked: Vec::new(),
            only: None,
        };
        let handles = discover(&mut receiver).unwrap();
        assert_eq!(handles.len(), 3);
        // The MTU is asked for before anything is listed, so the listings come in large pages.
        assert_eq!(receiver.asked[0], MTU_REQ);
        for (_, value, uuid) in characteristics() {
            assert_eq!(handles[uuid], value, "{uuid}");
        }
        assert_eq!(
            read(&mut receiver, handles[protocol::NAME_UUID]).unwrap(),
            b"Desk"
        );
        let info = crate::v3recv::INFO_UUID;
        assert_eq!(
            read(&mut receiver, handles[info]).unwrap_err(),
            "receiver rejected a read (ATT error 0x0e)"
        );
        write(&mut receiver, handles[info], &[1, 2, 3]).unwrap();
        assert_eq!(receiver.written, [(handle_of(info), vec![1, 2, 3])]);
        assert_eq!(
            uuid_text(&[0x00, 0x18]).unwrap(),
            "00001800-0000-1000-8000-00805f9b34fb"
        );
        assert!(uuid_text(&[1, 2, 3]).is_err());
    }

    #[test]
    fn a_receiver_with_only_name_and_info_is_discovered() {
        let uuids = [protocol::NAME_UUID, crate::v3recv::INFO_UUID];
        let listed: Vec<(u16, u16, &str)> = uuids
            .into_iter()
            .enumerate()
            .map(|(i, uuid)| (0x21 + 2 * i as u16, 0x22 + 2 * i as u16, uuid))
            .collect();
        let mut receiver = Scripted {
            values: HashMap::new(),
            queue: Vec::new(),
            written: Vec::new(),
            mtu: Some(185),
            asked: Vec::new(),
            only: None,
        };
        receiver.only = Some(listed);
        let handles = discover(&mut receiver).unwrap();
        assert_eq!(handles.len(), 2);
        assert_eq!(handles[crate::v3recv::INFO_UUID], 0x24);
    }

    #[test]
    fn a_receiver_with_no_name_is_incomplete() {
        let mut receiver = Scripted {
            values: HashMap::new(),
            queue: Vec::new(),
            written: Vec::new(),
            mtu: Some(185),
            asked: Vec::new(),
            only: None,
        };
        receiver.only = Some(vec![(0x21, 0x22, crate::v3recv::INFO_UUID)]);
        assert_eq!(
            discover(&mut receiver).unwrap_err(),
            "bledrop service is incomplete"
        );
    }

    #[test]
    fn a_receiver_that_refuses_a_larger_mtu_is_still_discovered() {
        let mut receiver = Scripted {
            values: HashMap::new(),
            queue: Vec::new(),
            written: Vec::new(),
            mtu: None,
            asked: Vec::new(),
            only: None,
        };
        assert_eq!(discover(&mut receiver).unwrap().len(), 3);
    }

    #[test]
    fn the_receivers_own_requests_get_an_answer() {
        assert_eq!(
            answer(0x02, &[0x02, 0x00, 0x02]),
            Some(vec![0x03, 0x00, 0x02])
        );
        assert_eq!(
            answer(0x10, &[0x10, 0x01, 0x00, 0xFF, 0xFF, 0x00, 0x28]),
            Some(vec![ERROR, 0x10, 0x01, 0x00, NOT_FOUND])
        );
        assert_eq!(
            answer(0x0A, &[0x0A]),
            Some(vec![ERROR, 0x0A, 0, 0, NOT_FOUND])
        );
        assert_eq!(answer(0x1D, &[0x1D, 0x05, 0x00]), Some(vec![0x1E]));
        // A notification, a write command, and a stray response want nothing back.
        assert_eq!(answer(0x1B, &[0x1B, 0x05, 0x00]), None);
        assert_eq!(answer(0x52, &[0x52, 0x05, 0x00]), None);
        assert_eq!(answer(0x0B, &[0x0B]), None);
    }
}
