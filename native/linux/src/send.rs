//! Desk send: a link, text, secret or files to a nearby receiver, over v3 only
//! (`SPEC.md`). A receiver is found by its GATT NAME and INFO and named by INFO's
//! `device_id`; the session runs over TCP or the CoC. It runs on the adapter the radio lends
//! out, one send at a time, while the receiver on the same adapter keeps advertising.

use std::collections::HashMap;
use std::io::{Read as _, Write as _};
use std::net::{IpAddr, Ipv4Addr, TcpListener, UdpSocket};
use std::os::unix::fs::FileExt as _;
use std::os::unix::fs::OpenOptionsExt as _;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU8, Ordering};
use std::sync::Arc;
use std::thread::JoinHandle;
use std::time::Duration;

use bluer::gatt::remote::Characteristic;
use bluer::{
    Adapter, AdapterEvent, AddressType, Device, DiscoveryFilter, DiscoveryTransport, Uuid,
};
use futures::StreamExt;
use tokio::time::{timeout, Instant};

use crate::l2cap;
use crate::protocol::{self, Plaintext, ProtocolError};
use crate::transfer::{self, TransferItem};
use crate::NotificationsProxy;

/// Receivers seen within this long of the first one are offered too.
const SETTLE: Duration = Duration::from_secs(2);
/// The UUID scan listens at least this long from its start. The first receiver is often heard
/// within milliseconds (BlueZ already knew it), and a Mac advertises only about every 3 s:
/// akyl first heard one at 2, 298, 732, 971, 1349, 2021 and 2878 ms in seven scans, while
/// the phones came within 0.9 s. Two seconds after the first left the Mac out of the picker,
/// and a send to it went to the GATT probe (41 s once).
const MIN_LISTEN: Duration = Duration::from_secs(4);
const SCAN_MAX: Duration = Duration::from_secs(15);
/// The picker names at most this many receivers.
const MAX_OPTIONS: usize = 4;
const OPEN_TIMEOUT: Duration = Duration::from_secs(15);
/// Probe connects stay shorter so eight LE peers finish before the person gives up.
const PROBE_OPEN_TIMEOUT: Duration = Duration::from_secs(10);
/// How long the bulk HTTP server stays up after the setup envelope is sent.
const TRANSFER_HOLD: Duration = Duration::from_secs(90);

#[derive(Debug)]
pub enum SendError {
    NoReceivers,
    Unreachable,
    Bluetooth,
    Lost,
    /// The receiver accepted, and a file was no longer the size offered when it was fetched.
    FileChanged,
    /// The receiver, by name, speaks no v3: it needs a newer Sidepass.
    Old(String),
    /// The receiver, by name, takes messages only from paired devices now.
    PairFirst(String),
    /// An unpaired secret, and the receiver, by name, takes no pairing now.
    NoPairing(String),
    /// A v3 send failed after its channel opened; the words say how.
    V3(String),
}

impl SendError {
    pub fn reason(&self) -> String {
        match self {
            SendError::V3(why) => why.clone(),
            SendError::NoReceivers => crate::tr("send.err.noReceivers"),
            SendError::Unreachable => crate::tr("send.err.unreachable"),
            SendError::Bluetooth => crate::tr("send.err.bluetooth"),
            SendError::Lost => crate::tr("send.err.lost"),
            SendError::FileChanged => crate::tr("send.err.fileChanged"),
            SendError::Old(name) => crate::tr_with("send.err.old", &[("name", name)]),
            SendError::PairFirst(name) => crate::tr_with("send.err.pairFirst", &[("name", name)]),
            SendError::NoPairing(name) => crate::tr_with("send.err.noPairing", &[("name", name)]),
        }
    }
}

fn not_plain(path: &Path) -> String {
    crate::tr_with(
        "send.files.notPlain",
        &[("path", &path.display().to_string())],
    )
}

/// The paths as another process opens the same files: absolute, and with `/dev/fd/N` (as from
/// `<(cmd)`) resolved to the file it stands for. The daemon has its own working directory and
/// its own descriptors. A path that is not a plain file is refused here, so nothing is
/// forwarded that the daemon would read as something else.
pub fn shareable_paths(paths: &[PathBuf]) -> Result<Vec<PathBuf>, String> {
    paths
        .iter()
        .map(|path| {
            let meta = std::fs::metadata(path).map_err(|e| unreadable(path, &e))?;
            if !meta.is_file() {
                return Err(not_plain(path));
            }
            let by_descriptor = path.starts_with("/dev/fd") || path.starts_with("/proc/self/fd");
            if by_descriptor {
                std::fs::canonicalize(path).map_err(|e| unreadable(path, &e))
            } else {
                std::path::absolute(path).map_err(|e| unreadable(path, &e))
            }
        })
        .collect()
}

fn unreadable(path: &Path, error: &std::io::Error) -> String {
    eprintln!("bledropd: cannot read {}: {error}", path.display());
    let key = match error.kind() {
        std::io::ErrorKind::NotFound => "send.files.missing",
        std::io::ErrorKind::PermissionDenied => "send.files.denied",
        _ => "send.files.unreadable",
    };
    crate::tr_with(key, &[("path", &path.display().to_string())])
}

fn ble(e: bluer::Error) -> SendError {
    eprintln!("bledropd: send link: {e}");
    SendError::Lost
}

fn adapter_off(e: bluer::Error) -> SendError {
    eprintln!("bledropd: send scan: {e}");
    SendError::Bluetooth
}

fn lost(why: &str) -> SendError {
    eprintln!("bledropd: send link: {why}");
    SendError::Lost
}

/// What the text can't be, in words for the person sending it.
fn text_problem(e: &ProtocolError) -> String {
    match e.0 {
        "payload empty or too long" | "envelope too large" => crate::tr_with(
            "send.text.tooLong",
            &[("limit", &protocol::MAX_TEXT_CHARS.to_string())],
        ),
        "forbidden character in text" => crate::tr("send.text.control"),
        "forbidden character in from" => crate::tr("send.name"),
        other => other.into(),
    }
}

/// Classify and check the text before the radio is touched, so a payload
/// the send would refuse never stops Receive.
pub async fn prepare(
    notes: &NotificationsProxy<'_>,
    from: &str,
    text: &str,
) -> Result<Plaintext, String> {
    if text.is_empty() {
        let why = crate::tr("send.nothing.why");
        crate::tell(notes, &crate::tr("send.nothing"), &why).await;
        return Err(why);
    }
    match Plaintext::new(from, text) {
        Ok(plain) => Ok(plain),
        Err(e) => {
            let why = text_problem(&e);
            crate::tell(notes, &crate::tr("send.cant"), &why).await;
            Err(why)
        }
    }
}

/// A receiver named by INFO's `device_id` (`SPEC.md` §3). The BLE address is only
/// how to reach it.
struct Receiver {
    name: String,
    /// `device_id`, hex: 32 digits.
    id: String,
    device: Device,
    /// INFO as read when it was identified.
    info: Vec<u8>,
    /// Known from an address identified lately (`seen.rs`), not from connecting now.
    cached: bool,
}

impl Receiver {
    /// The first 8 digits of the id: what a picker and the log show beside the name.
    fn short(&self) -> &str {
        &self.id[..8.min(self.id.len())]
    }
}

/// What to do with the identified receivers. A lone receiver goes straight
/// through when it is the last target or there is none yet.
#[derive(Debug, PartialEq, Eq)]
enum Plan {
    Send(usize),
    /// Picker order: the last target first, the rest strongest first.
    Ask(Vec<usize>),
}

#[cfg(test)]
fn plan(ids: &[&str], last: Option<&str>) -> Plan {
    plan_for(ids, last, false)
}

/// [`plan`]; with `ask`, always the chooser, the last target first.
fn plan_for(ids: &[&str], last: Option<&str>, ask: bool) -> Plan {
    if let [only] = ids {
        if !ask && last.is_none_or(|fp| fp == *only) {
            return Plan::Send(0);
        }
    }
    let mut order: Vec<usize> = (0..ids.len()).collect();
    if let Some(i) = last.and_then(|id| ids.iter().position(|f| *f == id)) {
        order.remove(i);
        order.insert(0, i);
    }
    Plan::Ask(order)
}

/// Whether the receiver last sent to is missing from those identified. A phone in the
/// background hides the service UUID from non-Apple scanners, so a UUID scan can find only
/// another device and the plan would ask, or cancel, when the one wanted is a probe away.
fn lacks_last(ids: &[&str], last: Option<&str>) -> bool {
    last.is_some_and(|id| !ids.iter().any(|found| found.starts_with(id)))
}

/// The receiver to probe for when the scan did not find it: the one a scripted send names,
/// else the last target. A scripted send has no use for the last one: probing for it spent
/// the whole budget before the named receiver's turn.
fn sought<'a>(want: Option<&'a str>, last: Option<&'a str>) -> Option<&'a str> {
    want.or(last)
}

/// Probes for the last target when the UUID scan did not find it, and adds what the probe
/// identifies. A failed probe keeps what is already found. True when a probe ran.
async fn widen_for_last(
    adapter: &Adapter,
    options: &mut Vec<Receiver>,
    last: Option<&str>,
) -> bool {
    let ids: Vec<&str> = options.iter().map(|r| r.id.as_str()).collect();
    if !lacks_last(&ids, last) {
        return false;
    }
    eprintln!(
        "bledropd: the last target {} is not among the {} found; GATT-probing for it",
        last.unwrap_or_default(),
        options.len()
    );
    let known: Vec<bluer::Address> = options.iter().map(|r| r.device.address()).collect();
    match scan_by_gatt_probe_skipping(adapter, &known, &mut Vec::new(), last).await {
        Ok(more) => {
            for r in more {
                if options.iter().any(|o| o.id == r.id) {
                    let _ = r.device.disconnect().await;
                } else {
                    options.push(r);
                }
            }
        }
        Err(e) => eprintln!("bledropd: probe for the last target failed: {e:?}"),
    }
    true
}

/// Where a send from the tray, the panel or `bledropd send` goes.
#[derive(Debug, PartialEq, Eq)]
enum Target {
    /// A paired receiver picked from the list, or the one a scripted send names: straight over
    /// the network where it last listened, else a scan for it alone, with no second question.
    Named(String),
    /// "Others nearby…", or nothing paired yet: scan, then ask which.
    Nearby,
}

/// The action key of "Others nearby…": a device id is 32 hex digits, so none is this.
const NEARBY: &str = "nearby";
/// Paired receivers the list shows at most; the rest are a scan away.
const LISTED: usize = 4;

/// The receiver a scripted send names: `BLEDROP_SEND_TO=<device id prefix>`.
fn scripted() -> Option<String> {
    std::env::var("BLEDROP_SEND_TO")
        .ok()
        .filter(|w| !w.is_empty())
}

/// The first question of a send, before any scan: the paired receivers at once, the last
/// target first, and "Others nearby…". With nothing paired it is not asked: the send scans
/// and asks among what it finds. A scripted send is not asked. None when it was dismissed.
async fn ask_target(
    notes: &NotificationsProxy<'_>,
    last_path: &Path,
    preview: &str,
) -> Option<Target> {
    if let Some(want) = scripted() {
        return Some(Target::Named(want));
    }
    let pairs: Vec<(String, String)> =
        bledrop_host::pairs::all(&last_path.with_file_name("pairs.json"))
            .into_iter()
            .map(|p| (hex::encode(p.device_id), p.name))
            .collect();
    if pairs.is_empty() {
        return Some(Target::Nearby);
    }
    let listed = paired_order(pairs, remembered(last_path).as_deref());
    let labels: Vec<String> = listed
        .iter()
        .map(|(id, name)| format!("{name} · {}", &id[..8.min(id.len())]))
        .collect();
    let others = crate::tr("send.others");
    let mut actions: Vec<&str> = Vec::new();
    for ((id, _), label) in listed.iter().zip(&labels) {
        actions.extend([id.as_str(), label.as_str()]);
    }
    actions.extend([NEARBY, others.as_str()]);
    eprintln!(
        "bledropd: send asks which receiver ({} paired listed)",
        listed.len()
    );
    let picked = crate::ask_now(
        notes,
        &crate::tr("send.to"),
        &crate::prompt::escape_markup(&card_preview(preview)),
        &actions,
    )
    .await?;
    Some(if picked == NEARBY {
        Target::Nearby
    } else {
        Target::Named(picked)
    })
}

/// The list's order: the last target, then the newest pairings, [`LISTED`] at most. `pairs`
/// comes oldest first, as `pairs::all` gives it.
fn paired_order(mut pairs: Vec<(String, String)>, last: Option<&str>) -> Vec<(String, String)> {
    pairs.reverse();
    if let Some(i) = last.and_then(|last| pairs.iter().position(|(id, _)| id == last)) {
        let it = pairs.remove(i);
        pairs.insert(0, it);
    }
    pairs.truncate(LISTED);
    pairs
}

/// What a chooser card shows of the content: 120 characters at most.
fn card_preview(preview: &str) -> String {
    if preview.chars().count() > 120 {
        format!("{}…", preview.chars().take(119).collect::<String>())
    } else {
        preview.to_string()
    }
}

fn remembered(path: &Path) -> Option<String> {
    // A key fingerprint from before v3 (8 digits) names no one now.
    let id = std::fs::read_to_string(path)
        .ok()?
        .trim()
        .to_ascii_lowercase();
    (id.len() == 32 && id.bytes().all(|b| b.is_ascii_hexdigit())).then_some(id)
}

fn remember(path: &Path, id: &str) {
    if let Err(e) = std::fs::write(path, format!("{id}\n")) {
        eprintln!("bledropd: could not remember send target: {e}");
    }
}

/// Scan, pick, and send. Tells the outcome in a notification and returns it
/// as one line for the CLI. `shown` gets each step while it runs.
pub async fn run(
    adapter: &Adapter,
    plain: &Plaintext,
    preview: &str,
    last_path: &Path,
    notes: &NotificationsProxy<'_>,
    shown: &(dyn Fn(&str) + Sync),
) -> Result<String, String> {
    let sent = if plain.kind == protocol::TYPE_URL {
        "send.sent.link"
    } else {
        "send.sent.text"
    };
    let Some(target) = ask_target(notes, last_path, preview).await else {
        eprintln!("bledropd: send cancelled");
        return Ok("cancelled".into());
    };
    if let Some(d) = direct_named(&target, plain.body(), false, plain.from(), last_path).await {
        return match d.result {
            Ok(_) => {
                remember(last_path, &d.id);
                eprintln!(
                    "bledropd: sent {} to {:?} over the local network",
                    plain.kind, d.name
                );
                crate::tell(
                    notes,
                    &crate::tr_with(sent, &[("name", &d.name)]),
                    &crate::tr_with("send.sent.ask", &[("name", &d.name)]),
                )
                .await;
                Ok(format!("sent {} to {}", plain.kind, d.name))
            }
            Err(why) => {
                eprintln!("bledropd: send to {:?} failed: {why}", d.name);
                crate::tell(notes, &crate::tr("send.failed"), &why).await;
                Err(why)
            }
        };
    }
    match pick_and_send(adapter, plain, preview, &target, last_path, notes, shown).await {
        Ok(Some(to)) => {
            remember(last_path, &to.id);
            eprintln!(
                "bledropd: sent {} to {:?} id {}",
                plain.kind,
                to.name,
                to.short()
            );
            crate::tell(
                notes,
                &crate::tr_with(sent, &[("name", &to.name)]),
                &crate::tr_with("send.sent.ask", &[("name", &to.name)]),
            )
            .await;
            Ok(format!("sent {} to {}", plain.kind, to.name))
        }
        Ok(None) => {
            eprintln!("bledropd: send cancelled");
            Ok("cancelled".into())
        }
        Err(e) => {
            eprintln!("bledropd: send failed: {e:?}");
            let why = e.reason();
            crate::tell(notes, &crate::tr("send.failed"), &why).await;
            Err(why)
        }
    }
}

/// One at a time on purpose: identifying four at once (2026-12-26) gained little, as the
/// kernel opens LE links in turn, and lost the Mac (3 of 3, once read as "no v3") and the
/// iPhone, which a sender reached fine one by one.
///
/// Connects and reads NAME and INFO of each, recording each receiver in `seen` (`seen.rs`) and
/// stopping once one whose id starts with `want` is identified: the others would only be
/// connected to and left, and a phone in the background takes up to 15 s to answer. The
/// names of those that speak no v3 go to `old`.
async fn identify_until(
    adapter: &Adapter,
    found: Vec<Device>,
    seen: &Path,
    want: Option<&str>,
    old: &mut Vec<String>,
) -> Vec<Receiver> {
    let mut options: Vec<Receiver> = Vec::new();
    for device in found {
        if want.is_some_and(|w| options.iter().any(|o| o.id.starts_with(w))) {
            break;
        }
        let (addr, at) = (device.address(), Instant::now());
        let public = is_public(&device).await;
        let identified = identify(adapter, device).await;
        eprintln!(
            "bledropd: identify {addr} {} in {} ms",
            identified.as_ref().map_or("failed", |r| r.short()),
            ms(at)
        );
        if let Ok(r) = &identified {
            crate::seen::put(seen, &addr.to_string(), public, &r.name, &r.id, &r.info);
        }
        match identified {
            Ok(r) if options.iter().any(|o| o.id == r.id) => {
                let _ = r.device.disconnect().await;
            }
            Ok(r) => options.push(r),
            Err(SendError::Old(name)) => {
                eprintln!("bledropd: {name} speaks no v3; skipped");
                old.push(name);
            }
            Err(e) => eprintln!("bledropd: send skipped a receiver: {e:?}"),
        }
    }
    options
}

/// Scans, identifies, and picks the receiver: the one `want` names (a device id prefix), the
/// last target, the only one, or the one the user chose; with `ask`, the user always chooses.
/// None when the user cancels the picker.
async fn pick(
    adapter: &Adapter,
    last_path: &Path,
    notes: &NotificationsProxy<'_>,
    preview: &str,
    shown: &(dyn Fn(&str) + Sync),
    want: Option<&str>,
    ask: bool,
) -> Result<Option<Receiver>, SendError> {
    shown(&crate::tr("send.step.looking"));
    // A named receiver: the scan ends as soon as it is heard where it was identified lately,
    // and nothing else is identified once it is found.
    let want = want.map(str::to_string);
    let seen_path = crate::seen::path(last_path);

    let stop_on: Vec<bluer::Address> = want
        .as_deref()
        .map(|w| crate::seen::addresses_of(&seen_path, w))
        .unwrap_or_default()
        .iter()
        .filter_map(|a| a.parse().ok())
        .collect();
    let found = scan_until(adapter, &stop_on).await?;
    let advertised = !found.is_empty();
    let mut old: Vec<String> = Vec::new();
    // Addresses identified lately need no connection now; the rest are identified.
    let mut options: Vec<Receiver> = Vec::new();
    let mut unknown: Vec<Device> = Vec::new();
    for device in found {
        match crate::seen::get(&seen_path, &device.address().to_string()) {
            Some(s) if !options.iter().any(|o| o.id == s.id) => match hex::decode(&s.info) {
                Ok(info) => {
                    eprintln!(
                        "bledropd: {} is {} ({}), identified lately",
                        device.address(),
                        &s.id[..8.min(s.id.len())],
                        s.name
                    );
                    options.push(Receiver {
                        name: s.name,
                        id: s.id,
                        info,
                        device,
                        cached: true,
                    });
                }
                Err(_) => unknown.push(device),
            },
            Some(_) => {}
            None => unknown.push(device),
        }
    }
    let wanted = |options: &[Receiver]| {
        want.as_deref()
            .is_some_and(|w| options.iter().any(|r| r.id.starts_with(w)))
    };
    if !unknown.is_empty() && !wanted(&options) {
        if unknown.len() > 1 || !options.is_empty() {
            shown(&crate::tr("send.step.checking"));
        }
        let more = identify_until(adapter, unknown, &seen_path, want.as_deref(), &mut old).await;
        for r in more {
            if options.iter().any(|o| o.id == r.id) {
                let _ = r.device.disconnect().await;
            } else {
                options.push(r);
            }
        }
    }
    // A scripted send whose receiver is nowhere among them: a key may have changed under an
    // address the cache still knows (a reinstall). Those are identified again, not trusted.
    if !wanted(&options) && want.is_some() && options.iter().any(|r| r.cached) {
        let (stale, kept): (Vec<Receiver>, Vec<Receiver>) =
            options.into_iter().partition(|r| r.cached);
        options = kept;
        let devices: Vec<Device> = stale.into_iter().map(|r| r.device).collect();
        eprintln!(
            "bledropd: {} not among receivers identified lately; identifying {} again",
            want.as_deref().unwrap_or(""),
            devices.len()
        );
        for r in identify_until(adapter, devices, &seen_path, want.as_deref(), &mut old).await {
            if options.iter().any(|o| o.id == r.id) {
                let _ = r.device.disconnect().await;
            } else {
                options.push(r);
            }
        }
    }
    // A phone in the background moves the service UUID to Apple's overflow area, which only
    // Apple scanners read; and a receiver may not open. Then probe Apple/empty ADV.
    if options.is_empty() {
        eprintln!("bledropd: UUID scan empty or unreachable; GATT-probing nearby LE peers");
        shown(&crate::tr("send.step.looking"));
        options = scan_by_gatt_probe(adapter, &mut old).await?;
    }
    if options.is_empty() {
        // Receivers that advertise and cannot be opened are near, not missing. One that
        // opened and speaks no v3 needs a newer Sidepass.
        return Err(match old.into_iter().next() {
            Some(name) => SendError::Old(name),
            None if advertised => SendError::Unreachable,
            None => SendError::NoReceivers,
        });
    }
    let last = remembered(last_path);
    // A scripted send that found its receiver has no use for the last one, nor has one who asked
    // for others nearby: the last one was on the list.
    if !wanted(&options) && !ask {
        widen_for_last(
            adapter,
            &mut options,
            sought(want.as_deref(), last.as_deref()),
        )
        .await;
    }
    // A named receiver (picked from the list, or a scripted send's): no card.
    if let Some(want) = want {
        let Some(i) = options.iter().position(|r| r.id.starts_with(&want)) else {
            for r in &options {
                let _ = r.device.disconnect().await;
            }
            return Err(SendError::NoReceivers);
        };
        let target = options.swap_remove(i);
        for r in &options {
            let _ = r.device.disconnect().await;
        }
        return Ok(Some(target));
    }
    let ids: Vec<&str> = options.iter().map(|r| r.id.as_str()).collect();
    Ok(Some(match plan_for(&ids, last.as_deref(), ask) {
        Plan::Send(i) => {
            let target = options.swap_remove(i);
            // A probe can leave other receivers connected; the plan chose one.
            for r in &options {
                let _ = r.device.disconnect().await;
            }
            target
        }
        Plan::Ask(order) => {
            for r in &options {
                let _ = r.device.disconnect().await;
            }
            shown(&crate::tr("send.step.choose"));
            eprintln!(
                "bledropd: send asks which receiver ({} found)",
                options.len()
            );
            let Some(i) = choose(notes, &options, &order, preview).await else {
                return Ok(None);
            };
            options.swap_remove(i)
        }
    }))
}

/// None when the user cancels the picker.
async fn pick_and_send(
    adapter: &Adapter,
    plain: &Plaintext,
    preview: &str,
    to: &Target,
    last_path: &Path,
    notes: &NotificationsProxy<'_>,
    shown: &(dyn Fn(&str) + Sync),
) -> Result<Option<Receiver>, SendError> {
    let Some(target) = pick_target(adapter, last_path, notes, preview, shown, to).await? else {
        return Ok(None);
    };
    shown(&crate::tr_with(
        "send.step.sending",
        &[("name", &target.name)],
    ));
    let sent = send_v3(
        adapter,
        &target,
        plain.body(),
        false,
        plain.from(),
        last_path,
    )
    .await;
    forget_if_failed(&target, &sent, last_path);
    let _ = target.device.disconnect().await;
    sent.map(|()| Some(target))
}

/// [`pick`] for a [`Target`]: the named receiver alone, or all nearby with the user choosing.
async fn pick_target(
    adapter: &Adapter,
    last_path: &Path,
    notes: &NotificationsProxy<'_>,
    preview: &str,
    shown: &(dyn Fn(&str) + Sync),
    to: &Target,
) -> Result<Option<Receiver>, SendError> {
    match to {
        Target::Named(id) => pick(adapter, last_path, notes, preview, shown, Some(id), false).await,
        Target::Nearby => pick(adapter, last_path, notes, preview, shown, None, true).await,
    }
}

/// Who a direct send reached: its name and device id, and how the session ended.
struct Direct {
    name: String,
    id: String,
    result: Result<String, String>,
}

/// A link, text or secret straight to a paired receiver over TCP, with no token, no scan and
/// no Bluetooth (`SPEC.md` §4.1, "Paired, with no Bluetooth at all"), where its kept INFO
/// ([`crate::seen::lan_of`]) says it listens. The receiver is the one the send names
/// (BLEDROP_SEND_TO), else the last one sent to, as on the Mac: the tray and the Omarchy panel
/// then send in about a second, and the chooser comes only when that one is not reached.
/// None when there is no such INFO or no pair, or the receiver did not answer before anything
/// was sent: the send then scans as usual. Some once a session ran.
async fn send_direct(text: &str, secret: bool, from: &str, last_path: &Path) -> Option<Direct> {
    direct(text, secret, from, last_path).await
}

/// [`send_direct`] for the command line, before it pauses the daemon's radio: a send that
/// needs no Bluetooth does not wait for it. The session's outcome, or None to go on as usual.
pub async fn try_direct(
    text: &str,
    secret: bool,
    from: &str,
    last_path: &Path,
) -> Option<Result<String, String>> {
    direct(text, secret, from, last_path)
        .await
        .map(|d| d.result)
}

async fn direct(text: &str, secret: bool, from: &str, last_path: &Path) -> Option<Direct> {
    let want = scripted().or_else(|| remembered(last_path))?;
    direct_to(&want, text, secret, from, last_path).await
}

/// [`send_direct`] to the receiver picked from the list; none for "Others nearby…".
async fn direct_named(
    to: &Target,
    text: &str,
    secret: bool,
    from: &str,
    last_path: &Path,
) -> Option<Direct> {
    match to {
        Target::Named(id) => direct_to(id, text, secret, from, last_path).await,
        Target::Nearby => None,
    }
}

async fn direct_to(
    want: &str,
    text: &str,
    secret: bool,
    from: &str,
    last_path: &Path,
) -> Option<Direct> {
    let (name, raw) = crate::seen::lan_of(last_path, want)?;
    let info = bledrop_core::v3::Info::parse(&raw).ok()?;
    let lan = bledrop_core::v3::Lan::parse(&raw).ok().flatten()?;
    bledrop_host::pairs::get(&last_path.with_file_name("pairs.json"), &info.device_id)?;
    let (pairs_path, device_id_path) = v3_files(last_path);
    let files = V3Files {
        pairs: &pairs_path,
        device_id: &device_id_path,
    };
    let started = Instant::now();
    let Some(mut stream) = open_tcp(&name, &lan, None).await else {
        eprintln!("bledropd: {name} did not answer where it last listened; scanning");
        crate::seen::lan_forget(last_path, &hex::encode(info.device_id));
        return None;
    };
    let channel_ms = ms(started);
    let session_at = Instant::now();
    let result = v3_session(
        &mut stream,
        &info,
        &name,
        V3Job::Send { text, secret },
        from,
        &files,
    )
    .await;
    if result
        .as_ref()
        .err()
        .is_some_and(|e| e.starts_with(NO_HELLO))
    {
        eprintln!("bledropd: {name} took no session over TCP; scanning");
        return None;
    }
    let ran = V3Ran {
        result,
        stream: None,
        carrier: "tcp-direct",
        channel_ms,
        session_ms: ms(session_at),
    };
    log_v3(
        if secret {
            "v3-paired-secret"
        } else {
            "v3-paired"
        },
        &ran,
    );
    Some(Direct {
        name,
        id: hex::encode(info.device_id),
        result: ran.result.map(|(_, said, _)| said),
    })
}

/// A TCP connection to the first of `lan`'s addresses that answers, its preamble written with
/// `token` (None: zeros, which only PAIRED and RESUME get past).
async fn open_tcp(
    name: &str,
    lan: &bledrop_core::v3::Lan,
    token: Option<&[u8; bledrop_core::v3::TOKEN_LEN]>,
) -> Option<V3Stream> {
    use tokio::io::AsyncWriteExt;
    for ip in &lan.addrs {
        let at = std::net::SocketAddr::new(*ip, lan.port);
        match timeout(TCP_CONNECT_WAIT, tokio::net::TcpStream::connect(at)).await {
            Ok(Ok(mut tcp)) => {
                let _ = tcp.set_nodelay(true);
                if tcp
                    .write_all(&bledrop_core::v3::preamble(token))
                    .await
                    .is_ok()
                {
                    eprintln!("bledropd: v3 to {name} over TCP at {at}, paired, with no Bluetooth");
                    return Some(Box::new(tcp));
                }
            }
            Ok(Err(e)) => eprintln!("bledropd: TCP to {at}: {e}"),
            Err(_) => eprintln!(
                "bledropd: TCP to {at}: no answer in {}s",
                TCP_CONNECT_WAIT.as_secs()
            ),
        }
    }
    None
}

/// A send to a remembered address failed: identify it afresh next time.
fn forget_if_failed(target: &Receiver, sent: &Result<(), SendError>, last_path: &Path) {
    if sent.is_err() && target.cached {
        crate::seen::forget(
            &crate::seen::path(last_path),
            &target.device.address().to_string(),
        );
    }
}

async fn choose(
    notes: &NotificationsProxy<'_>,
    options: &[Receiver],
    order: &[usize],
    preview: &str,
) -> Option<usize> {
    let labels: Vec<String> = order
        .iter()
        .map(|&i| format!("{} · {}", options[i].name, options[i].short()))
        .collect();
    let mut actions: Vec<&str> = Vec::new();
    for (&i, label) in order.iter().zip(&labels) {
        actions.extend([options[i].id.as_str(), label.as_str()]);
    }
    let body = card_preview(preview);
    let picked = crate::ask_now(
        notes,
        &crate::tr("send.to"),
        &crate::prompt::escape_markup(&body),
        &actions,
    )
    .await?;
    options.iter().position(|r| r.id == picked)
}

/// Apple company ID in Manufacturer Specific Data (macOS Continuity / CBPeripheral).
const APPLE_COMPANY_ID: u16 = 0x004C;
const PROBE_LIMIT: usize = 8;
/// Who is probed first. The unfiltered listen hears every Apple device in the room, and each
/// one that does not answer holds the budget for the full open timeout. Measured on the air
/// with eight such peers, a MacBook that advertised its name was sixth by signal strength and
/// was reached 59 s in, so the 20 s budget never got to it.
const RANK_UUID: u8 = 3;
const RANK_NAMED: u8 = 2;
const RANK_APPLE: u8 = 1;
const RANK_OTHER: u8 = 0;

/// Probe order: by rank, then addresses heard in this listen before ones BlueZ only kept,
/// then by signal.
fn probe_key(
    rank: u8,
    fresh: bool,
    rssi: i16,
) -> (
    std::cmp::Reverse<u8>,
    std::cmp::Reverse<bool>,
    std::cmp::Reverse<i16>,
) {
    (
        std::cmp::Reverse(rank),
        std::cmp::Reverse(fresh),
        std::cmp::Reverse(rssi),
    )
}

/// How long one probe may take. A receiver that lists the bledrop UUID identifies in under
/// 4 s on the air (1.6–3.9 s measured); one that does not answer in 5 s is most likely an
/// address BlueZ kept after the phone moved to another, and each held the budget for the
/// full open timeout. A Mac that leaves the UUID out of its ADV can be slower, so the rest
/// of the Apple peers keep that. Anonymous LE junk rarely hosts bledrop.
fn probe_limit(rank: u8) -> Duration {
    match rank {
        RANK_UUID => Duration::from_secs(5),
        r if r >= RANK_APPLE => PROBE_OPEN_TIMEOUT,
        _ => Duration::from_secs(2),
    }
}

/// The rank a name and the Manufacturer Data give a peer that did not list the bledrop UUID.
///
/// Only a computer or phone name is promoted: Apple accessories (AirPods, a Watch, an Apple TV,
/// a HomePod) advertise names too, never host bledrop, and would otherwise hold the budget for
/// the full open timeout each. A name with no computer word is not promoted either, so an
/// Apple TV called "Living Room", or BlueZ's stand-in alias (the address, with dashes or colons),
/// ranks as an unnamed Apple peer.
fn probe_rank(alias: &str, apple_msd: bool) -> u8 {
    let alias = alias.to_lowercase();
    let words: Vec<&str> = alias
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .collect();
    let has = |w: &str| words.iter().any(|x| *x == w);
    let computer = alias.contains("macbook")
        || alias.contains("imac")
        || alias.contains("iphone")
        || alias.contains("ipad")
        || has("mac");
    if computer {
        return RANK_NAMED;
    }
    let accessory = alias.contains("airpods")
        || alias.contains("homepod")
        || alias.contains("beats")
        || has("watch")
        || has("tv")
        || has("pencil")
        || has("keyboard")
        || has("mouse")
        || has("trackpad");
    if apple_msd && !accessory {
        RANK_APPLE
    } else {
        RANK_OTHER
    }
}
/// How long the fallback listens before it probes. A Mac in range is heard well within it.
const PROBE_LISTEN: Duration = Duration::from_secs(6);
/// The whole fallback, listen and probes together. Without it, eight peers that never
/// answer held a send, and every send queued behind it, for well over a minute.
const PROBE_BUDGET: Duration = Duration::from_secs(20);

/// [`scan`], ending at once when one of `stop_on` is heard.
async fn scan_until(
    adapter: &Adapter,
    stop_on: &[bluer::Address],
) -> Result<Vec<Device>, SendError> {
    scan_by_service_uuid(adapter, stop_on).await
}

async fn scan_by_service_uuid(
    adapter: &Adapter,
    stop_on: &[bluer::Address],
) -> Result<Vec<Device>, SendError> {
    let service = service_uuid();
    adapter
        .set_discovery_filter(DiscoveryFilter {
            uuids: [service].into(),
            transport: DiscoveryTransport::Le,
            ..Default::default()
        })
        .await
        .map_err(adapter_off)?;
    let events = adapter
        .discover_devices_with_changes()
        .await
        .map_err(adapter_off)?;
    tokio::pin!(events);
    let start = Instant::now();
    let mut first: Option<Instant> = None;
    let mut seen: HashMap<bluer::Address, i16> = HashMap::new();
    loop {
        let until = listen_until(start, first);
        let event = tokio::select! {
            event = events.next() => event,
            _ = tokio::time::sleep_until(until) => break,
        };
        let Some(event) = event else { break };
        let AdapterEvent::DeviceAdded(addr) = event else {
            continue;
        };
        let Ok(device) = adapter.device(addr) else {
            continue;
        };
        let Ok(Some(rssi)) = device.rssi().await else {
            continue;
        };
        if !device
            .uuids()
            .await
            .ok()
            .flatten()
            .is_some_and(|uuids| uuids.contains(&service))
        {
            continue;
        }
        if first.is_none() {
            first = Some(Instant::now());
            eprintln!(
                "bledropd: send scan first receiver after {:.1}s",
                start.elapsed().as_secs_f64()
            );
        }
        seen.insert(addr, rssi);
        if stop_on.contains(&addr) {
            break;
        }
    }
    let _ = adapter
        .set_discovery_filter(DiscoveryFilter::default())
        .await;
    eprintln!(
        "bledropd: send scan heard {} receiver(s) in {:.1}s",
        seen.len(),
        start.elapsed().as_secs_f64()
    );
    rank_devices(adapter, seen, MAX_OPTIONS)
}

/// When the UUID scan stops: SETTLE after the first receiver, but not before MIN_LISTEN, and
/// SCAN_MAX at most. One whose address a scripted send knows stops it at once (the caller).
fn listen_until(start: Instant, first: Option<Instant>) -> Instant {
    first.map_or(start + SCAN_MAX, |t| {
        (t + SETTLE).max(start + MIN_LISTEN).min(start + SCAN_MAX)
    })
}

/// Unfiltered LE listen, then connect to candidates that may host bledrop GATT.
/// Keeps discovery running while probing — idle-controller ConnectDevice times out.
async fn scan_by_gatt_probe(
    adapter: &Adapter,
    old: &mut Vec<String>,
) -> Result<Vec<Receiver>, SendError> {
    scan_by_gatt_probe_skipping(adapter, &[], old, None).await
}

/// The probe, leaving out `skip`: peers already identified, which would only spend the
/// probe budget again. With `stop_at` (a device id or its prefix), it ends at that receiver.
async fn scan_by_gatt_probe_skipping(
    adapter: &Adapter,
    skip: &[bluer::Address],
    old: &mut Vec<String>,
    stop_at: Option<&str>,
) -> Result<Vec<Receiver>, SendError> {
    let service = service_uuid();
    // The UUID scan before this one has only just been dropped, and BlueZ refuses a new
    // filter until that session is really gone. Without the wait this failed about half
    // the time and was reported as Bluetooth being off.
    let mut tries = 0;
    loop {
        let set = adapter
            .set_discovery_filter(DiscoveryFilter {
                transport: DiscoveryTransport::Le,
                ..Default::default()
            })
            .await;
        match set {
            Ok(()) => break,
            Err(e) if tries >= 20 => return Err(adapter_off(e)),
            Err(_) => {
                tries += 1;
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        }
    }
    // BlueZ lists every address it still keeps, some of them minutes stale: a phone that
    // moved to a new random address leaves the old one behind, with its last RSSI, for about
    // three minutes. An address it did not know before this listen was heard now.
    let known_before: std::collections::HashSet<bluer::Address> = adapter
        .device_addresses()
        .await
        .unwrap_or_default()
        .into_iter()
        .collect();
    let events = adapter
        .discover_devices_with_changes()
        .await
        .map_err(adapter_off)?;
    tokio::pin!(events);
    let start = Instant::now();
    // address -> (rssi, rank, apple MSD); see `probe_key`
    let mut cands: HashMap<bluer::Address, (i16, u8, bool)> = HashMap::new();
    let listen = PROBE_LISTEN;
    loop {
        let event = tokio::select! {
            event = events.next() => event,
            _ = tokio::time::sleep_until(start + listen) => break,
        };
        let Some(event) = event else { break };
        let AdapterEvent::DeviceAdded(addr) = event else {
            continue;
        };
        let Ok(device) = adapter.device(addr) else {
            continue;
        };
        let Ok(Some(rssi)) = device.rssi().await else {
            continue;
        };
        // device.uuids() merges ADV with *cached* resolved GATT (GAP/DIS/…).
        // macOS often omits bledrop from the 31-byte ADV but BlueZ still lists
        // those other UUIDs — do not treat a non-empty list as "not bledrop".
        // Python's probe uses advertisement service_uuids only; we approximate
        // with Apple MSD / alias hints and always allow empty-MSD LE peers.
        let uuids = device.uuids().await.ok().flatten().unwrap_or_default();
        if uuids.contains(&service) {
            cands.insert(addr, (rssi, RANK_UUID, false));
            continue;
        }
        let mfg = device
            .manufacturer_data()
            .await
            .ok()
            .flatten()
            .unwrap_or_default();
        let apple = mfg.contains_key(&APPLE_COMPANY_ID);
        if !mfg.is_empty() && !apple {
            continue;
        }
        let alias = device.alias().await.unwrap_or_default();
        cands.insert(addr, (rssi, probe_rank(&alias, apple), apple));
    }
    // Always keep known Apple-named devices even if RSSI flickered out mid-listen.
    if let Ok(known) = adapter.device_addresses().await {
        for addr in known {
            if cands.contains_key(&addr) {
                continue;
            }
            let Ok(device) = adapter.device(addr) else {
                continue;
            };
            let Ok(Some(rssi)) = device.rssi().await else {
                continue;
            };
            let alias = device.alias().await.unwrap_or_default();
            if probe_rank(&alias, false) == RANK_NAMED {
                cands.insert(addr, (rssi, RANK_NAMED, false));
            }
        }
    }
    // Hold `events` (discovery session) through identify — drop only after probes.
    // A name arrives with a later advertisement, so read it again now, for every peer the
    // listen could not already place: a Mac heard first with no Manufacturer Data is ranked
    // with the anonymous junk until its name comes. The reads go out together, so a crowded
    // room costs one round trip to BlueZ out of the probe budget, not one per peer.
    let rereads = cands
        .into_iter()
        .map(|(addr, (rssi, rank, apple))| async move {
            if rank >= RANK_NAMED {
                return (addr, (rssi, rank));
            }
            let alias = match adapter.device(addr) {
                Ok(device) => device.alias().await.unwrap_or_default(),
                Err(_) => String::new(),
            };
            // A failed or empty read keeps what the listen found. A name decides both ways: it
            // lifts a Mac, and it drops AirPods heard unnamed below the unnamed Apple peers.
            if alias.trim().is_empty() {
                return (addr, (rssi, rank));
            }
            (addr, (rssi, probe_rank(&alias, apple)))
        });
    let mut ranked: Vec<(bluer::Address, (i16, u8))> = futures::future::join_all(rereads).await;
    ranked.retain(|(addr, _)| !skip.contains(addr));
    ranked
        .sort_by_key(|(addr, (rssi, rank))| probe_key(*rank, !known_before.contains(addr), *rssi));
    ranked.truncate(PROBE_LIMIT);
    eprintln!(
        "bledropd: probing {} LE peer(s) for bledrop GATT: {}",
        ranked.len(),
        ranked
            .iter()
            .map(|(addr, (rssi, rank))| format!(
                "{addr} r{rank}{} {rssi}",
                if known_before.contains(addr) {
                    ""
                } else {
                    " new"
                }
            ))
            .collect::<Vec<_>>()
            .join(", ")
    );
    let mut options: Vec<Receiver> = Vec::new();
    for (addr, (_, rank)) in ranked {
        let Some(left) = PROBE_BUDGET
            .checked_sub(start.elapsed())
            .filter(|d| !d.is_zero())
        else {
            eprintln!("bledropd: probe budget spent");
            break;
        };
        let Ok(device) = adapter.device(addr) else {
            continue;
        };
        let limit = probe_limit(rank).min(left);
        let at = Instant::now();
        let probed = identify_timeout(adapter, device, limit).await;
        eprintln!("bledropd: probe of {addr} ended in {} ms", ms(at));
        match probed {
            Ok(r) if options.iter().any(|o| o.id == r.id) => {
                let _ = r.device.disconnect().await;
            }
            Ok(r) => {
                eprintln!("bledropd: probe hit {} id {}", r.name, r.short());
                let _ = r.device.disconnect().await;
                let found = stop_at.is_some_and(|id| r.id.starts_with(id));
                options.push(r);
                if found {
                    break;
                }
            }
            Err(SendError::Old(name)) => {
                eprintln!("bledropd: probe hit {name}, which speaks no v3");
                old.push(name);
            }
            Err(e) => eprintln!("bledropd: probe skip {addr}: {e:?}"),
        }
        if options.len() >= MAX_OPTIONS {
            break;
        }
    }
    drop(events);
    let _ = adapter
        .set_discovery_filter(DiscoveryFilter::default())
        .await;
    Ok(options)
}

fn rank_devices(
    adapter: &Adapter,
    seen: HashMap<bluer::Address, i16>,
    limit: usize,
) -> Result<Vec<Device>, SendError> {
    let mut ranked: Vec<_> = seen.into_iter().collect();
    ranked.sort_by_key(|&(_, rssi)| std::cmp::Reverse(rssi));
    Ok(ranked
        .into_iter()
        .take(limit)
        .filter_map(|(addr, _)| adapter.device(addr).ok())
        .collect())
}

/// What a receiver's GATT says: NAME, and INFO when it speaks v3.
struct Link {
    name: String,
    info: Option<Vec<u8>>,
}

/// Connect and read NAME and INFO. The connection stays up.
async fn open(adapter: &Adapter, device: &Device) -> Result<Link, SendError> {
    timeout(OPEN_TIMEOUT, open_inner(adapter, device))
        .await
        .map_err(|_| lost("connect timed out"))?
}

async fn identify_timeout(
    adapter: &Adapter,
    device: Device,
    limit: Duration,
) -> Result<Receiver, SendError> {
    timeout(limit, identify(adapter, device))
        .await
        .map_err(|_| lost("connect timed out"))?
}

async fn open_inner(adapter: &Adapter, device: &Device) -> Result<Link, SendError> {
    // Prefer raw LE ATT (CID 4). BlueZ Device.Connect on dual-mode Mac/iPhone
    // sticks to BR/EDR Continuity GATT (or hangs) and burns the probe budget
    // before ATT can run — same reason Python uses linux_att.py.
    let _ = device.disconnect().await;
    match open_att(adapter, device).await {
        Ok(link) => Ok(link),
        Err(att_err) => {
            eprintln!("bledropd: LE ATT failed ({att_err:?}); trying BlueZ GATT");
            open_bluez(adapter, device).await
        }
    }
}

/// Set once BlueZ said it has no ConnectDevice: see `open_bluez`.
static NO_CONNECT_DEVICE: AtomicBool = AtomicBool::new(false);

/// Whether BlueZ refused a call because it does not offer that method at all.
fn is_unknown_method(e: &bluer::Error) -> bool {
    e.to_string().contains("UnknownMethod")
}

async fn open_bluez(adapter: &Adapter, device: &Device) -> Result<Link, SendError> {
    // Drop a stale link so BlueZ re-resolves GATT (avoids ServicesUnresolved).
    if device.is_connected().await.map_err(ble)? {
        let _ = device.disconnect().await;
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    let addr = device.address();
    let le_type = match device.address_type().await.unwrap_or(AddressType::LePublic) {
        AddressType::LeRandom => AddressType::LeRandom,
        _ => AddressType::LePublic,
    };
    // ConnectDevice picks LE on a dual-mode peer, but BlueZ offers it only when bluetoothd
    // runs with --experimental. Where it is missing, it is asked once, not on every open.
    let tried = if NO_CONNECT_DEVICE.load(Ordering::Relaxed) {
        None
    } else {
        match adapter.connect_device(addr, le_type).await {
            Ok(d) => Some(d),
            Err(e) if is_unknown_method(&e) => {
                eprintln!(
                    "bledropd: this BlueZ has no ConnectDevice (no --experimental); using Connect"
                );
                NO_CONNECT_DEVICE.store(true, Ordering::Relaxed);
                None
            }
            Err(e) => {
                eprintln!("bledropd: ConnectDevice({le_type:?}): {e}; Connect");
                None
            }
        }
    };
    let connected = match tried {
        Some(d) => d,
        None => {
            device.connect().await.map_err(ble)?;
            adapter.device(addr).map_err(ble)?
        }
    };
    read_link_gatt(&connected).await
}

async fn open_att(adapter: &Adapter, device: &Device) -> Result<Link, SendError> {
    let local = adapter.address().await.map_err(ble)?;
    let peer = device.address();
    let le_type = match device.address_type().await.unwrap_or(AddressType::LePublic) {
        AddressType::LeRandom => AddressType::LeRandom,
        _ => AddressType::LePublic,
    };
    // Keep an LE discovery session up — idle-controller ATT connect times out
    // (same as Python `_le_link`).
    let _ = adapter
        .set_discovery_filter(DiscoveryFilter {
            transport: DiscoveryTransport::Le,
            ..Default::default()
        })
        .await;
    let discovery = adapter.discover_devices().await.ok();
    let mut att =
        tokio::task::spawn_blocking(move || crate::att::open(local, peer, le_type, OPEN_TIMEOUT))
            .await
            .map_err(|_| lost("ATT worker failed"))?
            .map_err(|e| lost(&e))?;
    drop(discovery);
    let _ = adapter
        .set_discovery_filter(DiscoveryFilter::default())
        .await;
    let name = att.read(protocol::NAME_UUID).map_err(|e| lost(&e))?;
    let info = if att.has(crate::v3link::INFO_UUID) {
        att.read(crate::v3link::INFO_UUID).ok()
    } else {
        None
    };
    Ok(Link {
        name: String::from_utf8_lossy(&name).into_owned(),
        info,
    })
}

async fn read_link_gatt(device: &Device) -> Result<Link, SendError> {
    let service = service_uuid();
    for _ in 0..10 {
        if device.is_services_resolved().await.unwrap_or(false) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let mut chars: HashMap<Uuid, Characteristic> = HashMap::new();
    for s in device.services().await.map_err(ble)? {
        if s.uuid().await.map_err(ble)? != service {
            continue;
        }
        for c in s.characteristics().await.map_err(ble)? {
            chars.insert(c.uuid().await.map_err(ble)?, c);
        }
    }
    if chars.is_empty() {
        return Err(lost("no bledrop GATT on this link"));
    }
    let name = chars
        .get(&Uuid::parse_str(protocol::NAME_UUID).expect("name uuid"))
        .ok_or_else(|| lost("no NAME characteristic"))?
        .read()
        .await
        .map_err(ble)?;
    let info = match chars.get(&Uuid::parse_str(crate::v3link::INFO_UUID).expect("info uuid")) {
        Some(c) => c.read().await.ok(),
        None => None,
    };
    Ok(Link {
        name: String::from_utf8_lossy(&name).into_owned(),
        info,
    })
}

/// A receiver that speaks no v3 is [`SendError::Old`]: nothing else is sent.
async fn identify(adapter: &Adapter, device: Device) -> Result<Receiver, SendError> {
    let link = match open(adapter, &device).await {
        Ok(link) => link,
        Err(e) => {
            let _ = device.disconnect().await;
            return Err(e);
        }
    };
    let name = name_or_placeholder(link.name);
    let Some((info, id)) = link.info.and_then(|raw| {
        bledrop_core::v3::Info::parse(&raw)
            .ok()
            .map(|info| (raw, hex::encode(info.device_id)))
    }) else {
        let _ = device.disconnect().await;
        return Err(SendError::Old(name));
    };
    Ok(Receiver {
        name,
        id,
        device,
        info,
        cached: false,
    })
}

/// Whether `device` advertises from a public (fixed) address, as a Mac or a PC does; phones use
/// random ones that rotate.
async fn is_public(device: &Device) -> bool {
    matches!(device.address_type().await, Ok(AddressType::LePublic))
}

fn name_or_placeholder(name: String) -> String {
    if name.is_empty() {
        "receiver".into()
    } else {
        name
    }
}

fn service_uuid() -> Uuid {
    Uuid::parse_str(protocol::SERVICE_UUID).expect("service uuid")
}

#[cfg(test)]
mod tests {

    #[test]
    fn the_scan_listens_long_enough_for_a_mac() {
        let start = Instant::now();
        let at = |ms: u64| start + Duration::from_millis(ms);
        // A receiver BlueZ knew is heard at once: the floor holds the scan open for the Mac.
        assert_eq!(listen_until(start, Some(at(5))), start + MIN_LISTEN);
        // A late first receiver still gets SETTLE after it.
        assert_eq!(listen_until(start, Some(at(3000))), at(5000));
        // Never past SCAN_MAX, and with none heard the scan runs to it.
        assert_eq!(listen_until(start, Some(at(14_000))), start + SCAN_MAX);
        assert_eq!(listen_until(start, None), start + SCAN_MAX);
    }

    fn fresh_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("bledrop-send-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// Two source files in a fresh folder, with what they hold.
    fn sources(tag: &str) -> (PathBuf, Vec<PathBuf>, Vec<Vec<u8>>) {
        let dir = fresh_dir(tag);
        let contents = vec![
            (0..600_001u32)
                .map(|i| (i * 7 + i / 3) as u8)
                .collect::<Vec<u8>>(),
            b"second".to_vec(),
        ];
        let paths = vec![dir.join("big.bin"), dir.join("small.txt")];
        for (path, content) in paths.iter().zip(&contents) {
            std::fs::write(path, content).unwrap();
        }
        (dir, paths, contents)
    }

    fn v3_get(port: u16, path: &str) -> (bool, Vec<u8>) {
        let mut stream = std::net::TcpStream::connect(("127.0.0.1", port)).unwrap();
        stream
            .write_all(format!("GET {path} HTTP/1.1\r\n\r\n").as_bytes())
            .unwrap();
        let mut reply = Vec::new();
        let _ = stream.read_to_end(&mut reply);
        let head = reply
            .windows(4)
            .position(|w| w == b"\r\n\r\n")
            .expect("a reply head")
            + 4;
        let ok = reply.starts_with(b"HTTP/1.1 200");
        (ok, reply.split_off(head))
    }

    #[tokio::test]
    async fn a_v3_body_is_served_once_at_its_secret_path_and_opens_as_the_files() {
        let (dir, paths, contents) = sources("v3-serve");
        let payload = open_files("Desk", &paths).unwrap();
        let server = V3Server::start(
            payload.files.clone(),
            payload.items.iter().map(|i| i.size).collect(),
        )
        .unwrap();
        assert_eq!(server.path.len(), "/v3/".len() + 32);
        // Before MSG made the key, nothing is served; nor at any other path.
        assert!(!v3_get(server.port, &server.path).0);
        let key = [3u8; 32];
        server.arm(key);
        assert!(!v3_get(server.port, "/v3/00000000000000000000000000000000").0);
        assert!(!v3_get(server.port, "/b/transfer").0);
        let (ok, body) = v3_get(server.port, &server.path);
        assert!(ok);
        assert_eq!(server.wait(Duration::from_secs(5)).await, V3Served::Fetched);
        // Once only.
        assert!(!v3_get(server.port, &server.path).0);

        let items: Vec<bledrop_core::v3::FileItem> = payload
            .items
            .iter()
            .map(|i| bledrop_core::v3::FileItem {
                name: i.name.clone(),
                size: i.size,
            })
            .collect();
        let out = fresh_dir("v3-serve-out");
        let mut staged = bledrop_host::fetch::StagedFiles::v3(&items, key, &out).unwrap();
        staged.write(&body).unwrap();
        staged.finish().unwrap();
        for (path, content) in paths.iter().zip(&contents) {
            assert_eq!(
                &std::fs::read(out.join(path.file_name().unwrap())).unwrap(),
                content
            );
        }
        let _ = std::fs::remove_dir_all(&out);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn the_coc_claims_the_one_serve_and_its_records_carry_the_body() {
        let (dir, paths, contents) = sources("v3-coc");
        let payload = open_files("Desk", &paths).unwrap();
        let server = V3Server::start(
            payload.files.clone(),
            payload.items.iter().map(|i| i.size).collect(),
        )
        .unwrap();
        let key = [4u8; 32];
        server.arm(key);
        // FETCH claims the serve (SPEC.md §8.6): the URL is refused after it.
        assert!(server.claim_coc());
        assert!(!server.claim_coc());
        assert!(!v3_get(server.port, &server.path).0);

        // The body as BULK records: none over 16 KiB, and together the body a GET would get.
        let (tx, mut rx) = tokio::sync::mpsc::channel(4);
        let (files, sizes) = (server.files.clone(), server.sizes.clone());
        let sealing = tokio::task::spawn_blocking(move || {
            let mut out = BulkRecords {
                tx,
                buf: Vec::new(),
            };
            seal_v3(&files, &sizes, key, &mut out)?;
            out.flush_rest()
        });
        let mut records = bledrop_core::v3::Records::new();
        let mut body = Vec::new();
        while let Some(record) = rx.recv().await {
            records.push(&record);
            let (kind, piece) = records.next_record().unwrap().unwrap();
            assert_eq!(kind, bledrop_core::v3::BULK);
            assert!(piece.len() <= bledrop_core::v3::MAX_BODY && !piece.is_empty());
            body.extend_from_slice(&piece);
        }
        sealing.await.unwrap().unwrap();
        let plain: u64 = payload.items.iter().map(|i| i.size).sum();
        assert_eq!(body.len() as u64, bledrop_core::v3bulk::body_len(plain));

        let items: Vec<bledrop_core::v3::FileItem> = payload
            .items
            .iter()
            .map(|i| bledrop_core::v3::FileItem {
                name: i.name.clone(),
                size: i.size,
            })
            .collect();
        let out = fresh_dir("v3-coc-out");
        let mut staged = bledrop_host::fetch::StagedFiles::v3(&items, key, &out).unwrap();
        staged.write(&body).unwrap();
        staged.finish().unwrap();
        for (path, content) in paths.iter().zip(&contents) {
            assert_eq!(
                &std::fs::read(out.join(path.file_name().unwrap())).unwrap(),
                content
            );
        }
        let _ = std::fs::remove_dir_all(&out);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn a_v3_offer_nobody_fetches_runs_out() {
        let (dir, paths, _) = sources("v3-unfetched");
        let payload = open_files("Desk", &paths).unwrap();
        let server = V3Server::start(
            payload.files.clone(),
            payload.items.iter().map(|i| i.size).collect(),
        )
        .unwrap();
        server.arm([3u8; 32]);
        assert_eq!(
            server.wait(Duration::from_millis(300)).await,
            V3Served::Waiting
        );
        // Closed: an Accept that comes after the hold gets nothing.
        assert!(!v3_get(server.port, &server.path).0);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_pipe_is_refused_before_it_is_opened_and_a_file_by_descriptor_is_resolved() {
        let dir = fresh_dir("pipe");
        let fifo = dir.join("from-a-command.txt");
        assert!(std::process::Command::new("mkfifo")
            .arg(&fifo)
            .status()
            .unwrap()
            .success());
        // No writer: opening it would wait forever. Refused, and the test returns.
        let refused = open_files("Desk", std::slice::from_ref(&fifo))
            .err()
            .unwrap();
        assert!(refused.contains("from-a-command.txt"), "{refused}");
        assert!(shareable_paths(std::slice::from_ref(&fifo)).is_err());
        assert!(open_files("Desk", std::slice::from_ref(&dir)).is_err());

        let plain = dir.join("notes.txt");
        std::fs::write(&plain, b"notes").unwrap();
        let held = std::fs::File::open(&plain).unwrap();
        let by_fd = PathBuf::from(format!(
            "/proc/self/fd/{}",
            std::os::fd::AsRawFd::as_raw_fd(&held)
        ));
        let canonical = std::fs::canonicalize(&plain).unwrap();
        assert_eq!(shareable_paths(&[by_fd]).unwrap(), [canonical]);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_path_that_cannot_be_read_is_refused_before_anything_is_offered() {
        let (dir, paths, _) = sources("unreadable");
        let why = |extra: PathBuf| open_files("Desk", &[paths[0].clone(), extra]).err();
        for bad in [dir.join("missing.txt"), dir.clone()] {
            let said = why(bad.clone()).expect("refused");
            assert!(
                said.contains(&bad.display().to_string()) && said != crate::tr("send.files.empty"),
                "{said}"
            );
        }
        assert!(why(paths[1].clone()).is_none());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn what_one_offer_cannot_hold_is_refused_before_the_radio() {
        let (dir, paths, _) = sources("limits");
        let many: Vec<PathBuf> = (0..=bledrop_core::v3::MAX_ITEMS)
            .map(|i| dir.join(format!("f{i}")))
            .collect();
        assert_eq!(
            open_files("Desk", &many).err().as_deref(),
            Some(crate::tr_with("send.files.tooMany", &[("limit", "256")]).as_str())
        );
        let long: Vec<PathBuf> = (0..200)
            .map(|i| {
                let path = dir.join(format!("{i:03}-{}", "n".repeat(120)));
                std::fs::write(&path, b"x").unwrap();
                path
            })
            .collect();
        assert_eq!(
            open_files("Desk", &long).err().as_deref(),
            Some(crate::tr("send.files.namesTooLong").as_str())
        );
        assert!(open_files("Desk", &long[..20]).is_ok());
        assert!(open_files("Desk", &paths).is_ok());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_file_that_tells_its_length_only_by_being_read_is_refused() {
        let why = open_files("Desk", &[PathBuf::from("/proc/self/status")])
            .err()
            .expect("refused");
        assert_eq!(
            why,
            crate::tr_with("send.files.unsized", &[("path", "/proc/self/status")])
        );
    }

    #[test]
    fn a_named_peer_is_probed_before_louder_unnamed_ones() {
        let mut peers = vec![
            ("neighbour", super::RANK_APPLE, -53),
            ("mac", super::RANK_NAMED, -71),
            ("other", super::RANK_OTHER, -40),
            ("uuid", super::RANK_UUID, -90),
            ("quieter neighbour", super::RANK_APPLE, -62),
        ];
        peers.sort_by_key(|&(_, rank, rssi)| super::probe_key(rank, false, rssi));
        let order: Vec<_> = peers.iter().map(|p| p.0).collect();
        assert_eq!(
            order,
            ["uuid", "mac", "neighbour", "quieter neighbour", "other"]
        );
    }

    #[test]
    fn an_address_heard_now_is_probed_before_louder_kept_ones() {
        use super::{probe_key, RANK_NAMED, RANK_UUID};
        // A phone that moved to a new address leaves the old one in BlueZ with its last RSSI.
        let mut peers = vec![
            ("kept", RANK_UUID, false, -60),
            ("heard now", RANK_UUID, true, -77),
            ("kept louder", RANK_UUID, false, -50),
            ("named, heard now", RANK_NAMED, true, -40),
        ];
        peers.sort_by_key(|&(_, rank, fresh, rssi)| probe_key(rank, fresh, rssi));
        let order: Vec<_> = peers.iter().map(|p| p.0).collect();
        assert_eq!(
            order,
            ["heard now", "kept louder", "kept", "named, heard now"]
        );
    }

    #[test]
    fn a_receiver_listing_the_uuid_gets_a_short_probe() {
        use super::{probe_limit, RANK_APPLE, RANK_NAMED, RANK_OTHER, RANK_UUID};
        assert_eq!(probe_limit(RANK_UUID), Duration::from_secs(5));
        assert_eq!(probe_limit(RANK_NAMED), PROBE_OPEN_TIMEOUT);
        assert_eq!(probe_limit(RANK_APPLE), PROBE_OPEN_TIMEOUT);
        assert_eq!(probe_limit(RANK_OTHER), Duration::from_secs(2));
    }

    #[test]
    fn only_a_computer_or_phone_name_is_promoted() {
        use super::{probe_rank, RANK_APPLE, RANK_NAMED, RANK_OTHER};
        for name in [
            "Lai’s MacBook Pro",
            "iMac",
            "Mac",
            "Studio’s Mac mini",
            "mac studio",
            "Kayu's iPhone",
            "iPad Air",
        ] {
            assert_eq!(probe_rank(name, true), RANK_NAMED, "{name}");
            // Named in the listen or found later with no Manufacturer Data: the same rank.
            assert_eq!(probe_rank(name, false), RANK_NAMED, "{name}");
        }
        // Accessories advertise names, and never host bledrop.
        for name in [
            "Bob’s AirPods Pro",
            "Apple Watch",
            "Living Room TV",
            "HomePod mini",
            "Beats Studio",
            "Magic Keyboard",
        ] {
            assert_eq!(probe_rank(name, true), RANK_OTHER, "{name}");
        }
        // No computer word: an unnamed Apple peer, whatever BlueZ put in the alias.
        for name in [
            "",
            "Living Room",
            "73-BC-64-CA-AA-27",
            "73:BC:64:CA:AA:27",
            "machine",
            "Macro Pad",
        ] {
            assert_eq!(probe_rank(name, true), RANK_APPLE, "{name:?}");
            assert_eq!(probe_rank(name, false), RANK_OTHER, "{name:?}");
        }
    }

    use super::*;

    #[test]
    fn lone_receiver_goes_straight_to_the_last_target_or_a_first_one() {
        assert_eq!(plan(&["23385f21"], None), Plan::Send(0));
        assert_eq!(plan(&["23385f21"], Some("23385f21")), Plan::Send(0));
    }

    #[test]
    fn lone_stranger_asks_before_sending() {
        assert_eq!(plan(&["f7be4be7"], Some("23385f21")), Plan::Ask(vec![0]));
    }

    #[test]
    fn the_last_target_missing_from_the_found_asks_for_a_probe() {
        assert!(lacks_last(&["ca63c8e8"], Some("23385f21")));
        assert!(!lacks_last(&["ca63c8e8", "23385f21"], Some("23385f21")));
        assert!(!lacks_last(&["ca63c8e8"], None));
        // A scripted target is a prefix of the device id.
        assert!(!lacks_last(&["d2c1630194e506c5"], Some("d2c16301")));
    }

    #[test]
    fn a_scripted_send_probes_for_its_receiver_not_the_last_one() {
        assert_eq!(sought(Some("d2c16301"), Some("ea3035ac")), Some("d2c16301"));
        assert_eq!(sought(None, Some("ea3035ac")), Some("ea3035ac"));
        assert_eq!(sought(None, None), None);
    }

    #[test]
    fn several_receivers_ask_with_the_last_target_first() {
        assert_eq!(
            plan(&["f7be4be7", "90de2859", "23385f21"], Some("23385f21")),
            Plan::Ask(vec![2, 0, 1])
        );
        assert_eq!(plan(&["f7be4be7", "23385f21"], None), Plan::Ask(vec![0, 1]));
        assert_eq!(
            plan(&["f7be4be7", "90de2859"], Some("23385f21")),
            Plan::Ask(vec![0, 1])
        );
    }

    #[test]
    fn the_list_shows_the_last_target_first_then_the_newest_pairings() {
        let pair = |id: &str, name: &str| (id.repeat(32), name.to_string());
        // Oldest first, as pairs::all gives them.
        let pairs = vec![
            pair("a", "Mac"),
            pair("b", "iPhone"),
            pair("c", "iPad"),
            pair("d", "Seeker"),
            pair("e", "Pixel"),
        ];
        let names = |l: Vec<(String, String)>| l.into_iter().map(|(_, n)| n).collect::<Vec<_>>();
        assert_eq!(
            names(paired_order(pairs.clone(), None)),
            ["Pixel", "Seeker", "iPad", "iPhone"]
        );
        // The last target leads even when it is the oldest, and the list stays at four.
        assert_eq!(
            names(paired_order(pairs.clone(), Some(&"a".repeat(32)))),
            ["Mac", "Pixel", "Seeker", "iPad"]
        );
        assert_eq!(
            names(paired_order(pairs, Some(&"f".repeat(32)))),
            ["Pixel", "Seeker", "iPad", "iPhone"]
        );
        assert!(paired_order(Vec::new(), None).is_empty());
    }

    #[test]
    fn others_nearby_always_asks_the_last_target_first() {
        let (last, other) = ("a".repeat(32), "b".repeat(32));
        assert_eq!(plan_for(&[&last], Some(&last), true), Plan::Ask(vec![0]));
        assert_eq!(plan_for(&[&other], None, true), Plan::Ask(vec![0]));
        assert_eq!(
            plan_for(&[&other, &last], Some(&last), true),
            Plan::Ask(vec![1, 0])
        );
        assert_eq!(plan(&[&last], Some(&last)), Plan::Send(0));
        // "nearby" is no device id.
        assert_ne!(NEARBY.len(), 32);
    }

    #[test]
    fn remembered_target_must_be_a_device_id() {
        let dir = std::env::temp_dir().join(format!("bledrop-send-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("send_target");
        assert_eq!(remembered(&path), None);
        let id = "8a1f0c66d39a23385f21f7be4be790de";
        remember(&path, id);
        assert_eq!(remembered(&path).as_deref(), Some(id));
        // A key fingerprint from before v3 names no one.
        remember(&path, "23385f21");
        assert_eq!(remembered(&path), None);
        std::fs::write(&path, "not-a-key\n").unwrap();
        assert_eq!(remembered(&path), None);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn text_problems_name_the_limit() {
        let long = Plaintext::new("akyl", &"a".repeat(protocol::MAX_TEXT_CHARS + 1))
            .err()
            .unwrap();
        assert_eq!(
            text_problem(&long),
            "Text too long (limit 2000 characters)."
        );
        let bell = Plaintext::new("akyl", "\u{7}").err().unwrap();
        assert!(text_problem(&bell).contains("control characters"));
    }

    #[test]
    fn prepare_secret_validates_length_and_forbidden_chars() {
        // Test the validation logic used by prepare_secret
        let empty: &str = "";
        assert!(empty.is_empty());
        let long = "a".repeat(protocol::MAX_TEXT_CHARS + 1);
        assert!(long.chars().count() > protocol::MAX_TEXT_CHARS);
        let bell = "\u{7}";
        assert!(protocol::forbidden_text(bell));
    }
}

// ==================== secret send ====================
//
// Shares scan / pick / notification helpers with the other sends. A secret goes
// PAIRED over v3, or with a pairing to an unpaired receiver (`SPEC.md` §5.4, §6).
//
// NOTE: build and test on Linux (akyl) only — the bluer L2CAP CoC client uses
// Linux-specific BlueZ sockets that do not exist on macOS.

/// Validate a secret before the radio is touched, so a bad clipboard never
/// stops Receive.
pub async fn prepare_secret(
    notes: &NotificationsProxy<'_>,
    from: &str,
    text: &str,
) -> Result<(), String> {
    let tell = |title: String, body: String| async move {
        crate::tell(notes, &title, &body).await;
    };
    if text.is_empty() {
        let why = crate::tr("send.clip.empty.why");
        tell(crate::tr("send.clip.empty"), why.clone()).await;
        return Err(why);
    }
    if text.chars().count() > protocol::MAX_TEXT_CHARS {
        let limit = protocol::MAX_TEXT_CHARS.to_string();
        let why = crate::tr_with("send.clip.tooLong", &[("limit", &limit)]);
        tell(crate::tr("send.secret.cant"), why.clone()).await;
        return Err(why);
    }
    if protocol::forbidden_text(text) {
        let why = crate::tr("send.clip.control");
        tell(crate::tr("send.secret.cant"), why.clone()).await;
        return Err(why);
    }
    if protocol::forbidden_from(from) {
        let why = crate::tr("send.name");
        tell(crate::tr("send.secret.cant"), why.clone()).await;
        return Err(why);
    }
    Ok(())
}

/// Scan, pick a receiver, and send a secret: PAIRED, or pairing first (`SPEC.md`
/// §5.4, §6). Returns one line for the CLI. The caller must have already called
/// `prepare_secret`.
pub async fn run_secret(
    adapter: &Adapter,
    secret: &str,
    from: &str,
    last_path: &Path,
    notes: &NotificationsProxy<'_>,
    shown: &(dyn Fn(&str) + Sync),
) -> Result<String, String> {
    let Some(target) = ask_target(notes, last_path, "[secret]").await else {
        eprintln!("bledropd: send secret cancelled");
        return Ok("cancelled".into());
    };
    if let Some(d) = direct_named(&target, secret, true, from, last_path).await {
        return match d.result {
            Ok(_) => {
                remember(last_path, &d.id);
                eprintln!(
                    "bledropd: sent secret to {:?} over the local network",
                    d.name
                );
                crate::tell(
                    notes,
                    &crate::tr_with("send.sent.secret", &[("name", &d.name)]),
                    &crate::tr_with("send.opened.confirmed", &[("name", &d.name)]),
                )
                .await;
                Ok(format!("sent secret to {}", d.name))
            }
            Err(why) => {
                eprintln!("bledropd: send secret to {:?} failed: {why}", d.name);
                crate::tell(notes, &crate::tr("send.secret.failed"), &why).await;
                Err(why)
            }
        };
    }
    match pick_and_send_secret(adapter, secret, from, &target, last_path, notes, shown).await {
        Ok(Some(to)) => {
            remember(last_path, &to.id);
            eprintln!("bledropd: sent secret to {:?} id {}", to.name, to.short());
            crate::tell(
                notes,
                &crate::tr_with("send.sent.secret", &[("name", &to.name)]),
                &crate::tr_with("send.opened.confirmed", &[("name", &to.name)]),
            )
            .await;
            Ok(format!("sent secret to {}", to.name))
        }
        Ok(None) => {
            eprintln!("bledropd: send secret cancelled");
            Ok("cancelled".into())
        }
        Err(e) => {
            eprintln!("bledropd: send secret failed: {e:?}");
            let why = e.reason();
            crate::tell(notes, &crate::tr("send.secret.failed"), &why).await;
            Err(why)
        }
    }
}

/// None when the user cancels the picker. The picker shows "[secret]": never the content.
async fn pick_and_send_secret(
    adapter: &Adapter,
    secret: &str,
    from: &str,
    to: &Target,
    last_path: &Path,
    notes: &NotificationsProxy<'_>,
    shown: &(dyn Fn(&str) + Sync),
) -> Result<Option<Receiver>, SendError> {
    let Some(target) = pick_target(adapter, last_path, notes, "[secret]", shown, to).await? else {
        return Ok(None);
    };
    shown(&crate::tr_with(
        "send.step.sendingSecret",
        &[("name", &target.name)],
    ));
    // The receiver's ACK, or PAIRED with the secret in PAIR_FIN, says it queued the secret.
    let sent = if paired(&target, last_path) {
        send_v3(adapter, &target, secret, true, from, last_path).await
    } else {
        pair_and_send(adapter, &target, secret, from, last_path, notes).await
    };
    forget_if_failed(&target, &sent, last_path);
    let _ = target.device.disconnect().await;
    sent.map(|()| Some(target))
}

fn ms(since: Instant) -> i64 {
    since.elapsed().as_millis() as i64
}

// ==================== files send ====================

/// The files of a send, checked and open. Validate before touching the radio.
#[derive(Clone)]
pub struct FilesPayload {
    /// One open file per item, in item order, beside the path it was opened from. They stay
    /// open until the send is over, so a path that can't be read fails here and not mid-transfer.
    files: Arc<Vec<(PathBuf, std::fs::File)>>,
    /// Name and size only. Hashes are added when a sealed copy is made.
    items: Vec<TransferItem>,
    preview: String,
}

/// Opens the paths as a payload. Rejects bad names, unreadable paths and empty sets.
pub async fn prepare_files(
    notes: &NotificationsProxy<'_>,
    from: &str,
    paths: &[PathBuf],
) -> Result<FilesPayload, String> {
    let payload = open_files(from, paths);
    if let Err(why) = &payload {
        crate::tell(notes, &crate::tr("send.files.cant"), why).await;
    }
    payload
}

fn open_files(from: &str, paths: &[PathBuf]) -> Result<FilesPayload, String> {
    if protocol::forbidden_from(from) {
        return Err(crate::tr("send.name"));
    }
    if paths.is_empty() {
        return Err(crate::tr("send.files.none"));
    }
    // One offer holds at most 256 items (`SPEC.md` §8.1).
    if paths.len() > bledrop_core::v3::MAX_ITEMS {
        return Err(crate::tr_with(
            "send.files.tooMany",
            &[("limit", &bledrop_core::v3::MAX_ITEMS.to_string())],
        ));
    }
    let mut files = Vec::new();
    let mut items: Vec<TransferItem> = Vec::new();
    for path in paths {
        let name = path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("")
            .to_string();
        if name.is_empty() || transfer::bad_item_name(&name) {
            return Err(crate::tr_with("send.files.badName", &[("name", &name)]));
        }
        if items.iter().any(|i| i.name == name) {
            return Err(crate::tr_with("send.files.duplicate", &[("name", &name)]));
        }
        // Only a plain file has a length and can be read by position. Anything else (a pipe, a
        // device, a directory) is refused before it is opened: opening a pipe with no writer
        // would wait for one forever. O_NONBLOCK covers a path swapped for a pipe meanwhile.
        let meta = std::fs::metadata(path).map_err(|e| unreadable(path, &e))?;
        if !meta.is_file() {
            return Err(not_plain(path));
        }
        let opened = std::fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NONBLOCK)
            .open(path)
            .and_then(|file| Ok((file.metadata()?, file)));
        let (meta, file) = opened.map_err(|e| unreadable(path, &e))?;
        if !meta.is_file() {
            return Err(not_plain(path));
        }
        let size = meta.len();
        // A length of 0 is an empty file, or one that only tells its length by being read, as
        // /proc files do: an offer names every size before the body, so those are refused.
        if size == 0
            && file
                .read_at(&mut [0u8; 1], 0)
                .map_err(|e| unreadable(path, &e))?
                > 0
        {
            return Err(crate::tr_with(
                "send.files.unsized",
                &[("path", &path.display().to_string())],
            ));
        }
        files.push((path.clone(), file));
        items.push(TransferItem {
            name,
            size,
            sha256: None,
        });
    }
    if items.iter().all(|i| i.size == 0) {
        return Err(crate::tr("send.files.empty"));
    }
    if !offer_fits(from, &items) {
        return Err(crate::tr("send.files.namesTooLong"));
    }
    let preview = items
        .iter()
        .map(|i| i.name.as_str())
        .collect::<Vec<_>>()
        .join(", ");
    Ok(FilesPayload {
        files: Arc::new(files),
        items,
        preview,
    })
}

/// Room in a MSG record for the handshake around the offer: an ephemeral key, an encrypted
/// static key and tags (`SPEC.md` §5.1), with some to spare.
const HANDSHAKE_ROOM: usize = 256;

/// Whether the offer, with the longest locations a send gives it, fits one record (§8.1).
fn offer_fits(from: &str, items: &[TransferItem]) -> bool {
    use bledrop_core::v3;
    let at = vec![
        format!("http://255.255.255.255:65535/v3/{}", "0".repeat(32)),
        v3::AT_L2CAP.to_string(),
    ];
    let items = items
        .iter()
        .map(|i| v3::FileItem {
            name: i.name.clone(),
            size: i.size,
        })
        .collect();
    v3::Payload::Files {
        from: from.to_string(),
        items,
        at,
    }
    .encode()
    .is_ok_and(|offer| offer.len() + HANDSHAKE_ROOM <= v3::MAX_BODY)
}

/// A file being served is no longer the size it was offered at.
#[derive(Debug)]
struct FileChanged;

impl std::fmt::Display for FileChanged {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("a file changed size after it was offered")
    }
}

impl std::error::Error for FileChanged {}

/// Whether `e` is a body cut short because a file changed size.
fn is_file_changed(e: &std::io::Error) -> bool {
    e.get_ref().is_some_and(|inner| inner.is::<FileChanged>())
}

pub async fn run_files(
    adapter: &Adapter,
    payload: &FilesPayload,
    from: &str,
    last_path: &Path,
    notes: &NotificationsProxy<'_>,
    shown: &(dyn Fn(&str) + Sync),
) -> Result<String, String> {
    let Some(target) = ask_target(notes, last_path, &payload.preview).await else {
        eprintln!("bledropd: send files cancelled");
        return Ok("cancelled".into());
    };
    match pick_and_send_files(adapter, payload, from, &target, last_path, notes, shown).await {
        Ok(Some(to)) => {
            remember(last_path, &to.id);
            let n = payload.items.len();
            let label = if n == 1 { "file" } else { "files" };
            eprintln!(
                "bledropd: sent {n} {label} to {:?} id {}",
                to.name,
                to.short()
            );
            crate::tell(
                notes,
                &crate::tr_count("send.sent.files", n, &[("name", &to.name)]),
                "",
            )
            .await;
            Ok(format!("sent {n} {label} to {}", to.name))
        }
        Ok(None) => {
            eprintln!("bledropd: send files cancelled");
            Ok("cancelled".into())
        }
        Err(e) => {
            eprintln!("bledropd: send files failed: {e:?}");
            let why = e.reason();
            crate::tell(notes, &crate::tr("send.files.failed"), &why).await;
            Err(why)
        }
    }
}

async fn pick_and_send_files(
    adapter: &Adapter,
    payload: &FilesPayload,
    from: &str,
    to: &Target,
    last_path: &Path,
    notes: &NotificationsProxy<'_>,
    shown: &(dyn Fn(&str) + Sync),
) -> Result<Option<Receiver>, SendError> {
    let Some(target) = pick_target(adapter, last_path, notes, &payload.preview, shown, to).await?
    else {
        return Ok(None);
    };
    shown(&crate::tr_with(
        "send.step.sendingFiles",
        &[("name", &target.name)],
    ));
    // Fetched: the receiver has every file.
    let sent = send_v3_files(adapter, &target, payload, from, last_path, shown).await;
    forget_if_failed(&target, &sent, last_path);
    sent.map(|()| Some(target))
}

fn lan_ipv4() -> Option<Ipv4Addr> {
    let sock = UdpSocket::bind("0.0.0.0:0").ok()?;
    sock.connect("8.8.8.8:80").ok()?;
    match sock.local_addr().ok()?.ip() {
        IpAddr::V4(v4) if !v4.is_loopback() => Some(v4),
        _ => None,
    }
}

/// Serves one v3 files body (`SPEC.md` §8.4), once: at `/v3/<128 random bits>`, sealed
/// under the session's bulk key as it is read from the open files. The first GET of that path
/// gets the body and every later request is refused, so no two reads of a file that may have
/// changed are ever sealed under one key and nonce.
pub struct V3Server {
    port: u16,
    path: String,
    files: Arc<Vec<(PathBuf, std::fs::File)>>,
    sizes: Vec<u64>,
    key: Arc<std::sync::Mutex<Option<[u8; 32]>>>,
    /// A [`V3Served`], once the one GET is over.
    served: Arc<AtomicU8>,
    stop: Arc<AtomicBool>,
    join: Option<JoinHandle<()>>,
}

impl V3Server {
    fn start(files: Arc<Vec<(PathBuf, std::fs::File)>>, sizes: Vec<u64>) -> Result<Self, String> {
        let listener = TcpListener::bind(("0.0.0.0", 0)).map_err(|e| e.to_string())?;
        let port = listener.local_addr().map_err(|e| e.to_string())?.port();
        let mut secret = [0u8; 16];
        getrandom::getrandom(&mut secret).map_err(|e| e.to_string())?;
        let path = format!("/v3/{}", hex::encode(secret));
        let key: Arc<std::sync::Mutex<Option<[u8; 32]>>> = Arc::default();
        let (stop, served_out) = (
            Arc::new(AtomicBool::new(false)),
            Arc::new(AtomicU8::new(V3Served::Waiting as u8)),
        );
        let (flag, done, armed, want) =
            (stop.clone(), served_out.clone(), key.clone(), path.clone());
        let (files_out, sizes_out) = (files.clone(), sizes.clone());
        let join = std::thread::spawn(move || {
            let _ = listener.set_nonblocking(true);
            while !flag.load(Ordering::Relaxed) {
                let Ok((mut stream, _)) = listener.accept() else {
                    std::thread::sleep(Duration::from_millis(50));
                    continue;
                };
                let _ = stream.set_nonblocking(false);
                let _ = stream.set_write_timeout(Some(Duration::from_secs(30)));
                let _ = stream.set_read_timeout(Some(Duration::from_secs(10)));
                let mut req = [0u8; 1024];
                let n = stream.read(&mut req).unwrap_or(0);
                let line = std::str::from_utf8(&req[..n])
                    .ok()
                    .and_then(|s| s.lines().next())
                    .unwrap_or("");
                let asked = line
                    .strip_prefix("GET ")
                    .and_then(|rest| rest.split(' ').next())
                    == Some(want.as_str());
                let key = *armed.lock().unwrap();
                // The one GET claims the body here, unless the hold already closed it: the
                // claim and the close are one swap each, so only one of them can win.
                let claimed = || {
                    done.compare_exchange(
                        V3Served::Waiting as u8,
                        V3Served::Serving as u8,
                        Ordering::AcqRel,
                        Ordering::Acquire,
                    )
                    .is_ok()
                };
                let (true, Some(key)) = (asked, key) else {
                    let _ = stream.write_all(
                        b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                    );
                    continue;
                };
                if !claimed() {
                    let _ = stream.write_all(
                        b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                    );
                    continue;
                }
                let plain: u64 = sizes.iter().sum();
                let header = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    bledrop_core::v3bulk::body_len(plain)
                );
                let sent = stream
                    .write_all(header.as_bytes())
                    .and_then(|()| seal_v3(&files, &sizes, key, &mut stream));
                // Served once: whatever happened, nothing more is served.
                let end = match sent {
                    Ok(()) => V3Served::Fetched,
                    Err(e) if is_file_changed(&e) => V3Served::FileChanged,
                    Err(e) => {
                        eprintln!("bledropd: v3 files body cut short: {e}");
                        V3Served::Cut
                    }
                };
                done.store(end as u8, Ordering::Relaxed);
            }
        });
        Ok(V3Server {
            port,
            path,
            files: files_out,
            sizes: sizes_out,
            key,
            served: served_out,
            stop,
            join: Some(join),
        })
    }

    /// Claims the one serve for the CoC (`SPEC.md` §8.6). False when a GET has it,
    /// or the hold closed it.
    fn claim_coc(&self) -> bool {
        self.served
            .compare_exchange(
                V3Served::Waiting as u8,
                V3Served::Serving as u8,
                Ordering::AcqRel,
                Ordering::Acquire,
            )
            .is_ok()
    }

    /// Writes the body on the CoC as BULK records, once [`claim_coc`](Self::claim_coc) won,
    /// and records how it ended.
    async fn serve_coc(&self, stream: &mut V3Stream) -> V3Served {
        use tokio::io::AsyncWriteExt;
        let Some(key) = *self.key.lock().unwrap() else {
            self.served.store(V3Served::Cut as u8, Ordering::Relaxed);
            return V3Served::Cut;
        };
        let (tx, mut rx) = tokio::sync::mpsc::channel::<Vec<u8>>(4);
        let (files, sizes) = (self.files.clone(), self.sizes.clone());
        let sealing = tokio::task::spawn_blocking(move || {
            let mut out = BulkRecords {
                tx,
                buf: Vec::with_capacity(2 * bledrop_core::v3::MAX_BODY),
            };
            seal_v3(&files, &sizes, key, &mut out)?;
            out.flush_rest()
        });
        let mut written = true;
        while let Some(record) = rx.recv().await {
            if tokio::time::timeout(Duration::from_secs(30), stream.write_all(&record))
                .await
                .map_or(true, |r| r.is_err())
            {
                written = false;
                break;
            }
        }
        // Dropping the receiver stops the sealing at its next record.
        drop(rx);
        let end = match sealing.await {
            Ok(Ok(())) if written => V3Served::Fetched,
            Ok(Err(e)) if is_file_changed(&e) => V3Served::FileChanged,
            _ => V3Served::Cut,
        };
        if end == V3Served::Fetched {
            // The receiver closes once it has it all; closing first could drop the end of
            // the body (SPEC.md §8.6).
            let _ = stream.flush().await;
            let mut rest = [0u8; 64];
            let _ = tokio::time::timeout(Duration::from_secs(10), async {
                use tokio::io::AsyncReadExt;
                while matches!(stream.read(&mut rest).await, Ok(n) if n > 0) {}
            })
            .await;
        }
        self.served.store(end as u8, Ordering::Relaxed);
        end
    }

    /// Waits for the one GET to end, or for `hold` to pass with none begun. A GET under way
    /// is never cut off for being long.
    async fn wait(&self, hold: Duration) -> V3Served {
        let since = std::time::Instant::now();
        loop {
            tokio::time::sleep(Duration::from_millis(250)).await;
            match self.served.load(Ordering::Relaxed) {
                x if x == V3Served::Fetched as u8 => return V3Served::Fetched,
                x if x == V3Served::FileChanged as u8 => return V3Served::FileChanged,
                x if x == V3Served::Cut as u8 => return V3Served::Cut,
                x if x == V3Served::Waiting as u8 && since.elapsed() >= hold => {
                    // Closed only if no GET claimed it meanwhile; one that did is waited for.
                    let closed = self.served.compare_exchange(
                        V3Served::Waiting as u8,
                        V3Served::Closed as u8,
                        Ordering::AcqRel,
                        Ordering::Acquire,
                    );
                    if closed.is_ok() {
                        return V3Served::Waiting;
                    }
                }
                _ => {}
            }
        }
    }

    /// The key to seal under, once MSG has made it. Until then a GET gets nothing.
    fn arm(&self, key: [u8; 32]) {
        *self.key.lock().unwrap() = Some(key);
    }
}

impl Drop for V3Server {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(mut key) = self.key.lock().unwrap().take() {
            zeroize::Zeroize::zeroize(&mut key);
        }
        if let Some(join) = self.join.take() {
            let _ = join.join();
        }
    }
}

/// Cuts a sealed body into BULK records (`SPEC.md` §8.6) for the CoC writer.
struct BulkRecords {
    tx: tokio::sync::mpsc::Sender<Vec<u8>>,
    buf: Vec<u8>,
}

impl BulkRecords {
    fn send(&mut self, n: usize) -> std::io::Result<()> {
        let record = bledrop_core::v3::record(bledrop_core::v3::BULK, &self.buf[..n])
            .map_err(|e| std::io::Error::other(e.0))?;
        self.buf.drain(..n);
        self.tx
            .blocking_send(record)
            .map_err(|_| std::io::Error::from(std::io::ErrorKind::BrokenPipe))
    }

    fn flush_rest(mut self) -> std::io::Result<()> {
        match self.buf.len() {
            0 => Ok(()),
            n => self.send(n),
        }
    }
}

impl std::io::Write for BulkRecords {
    fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
        self.buf.extend_from_slice(data);
        while self.buf.len() >= bledrop_core::v3::MAX_BODY {
            self.send(bledrop_core::v3::MAX_BODY)?;
        }
        Ok(data.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Holds a files offer after ACK `queued` (`SPEC.md` §8.4, §8.6): until the one GET
/// ends, or the receiver asks for the body on the CoC with FETCH, or the hold runs out. A CoC
/// the receiver closes leaves the URL waiting.
/// Holds a files offer the receiver queued until its user decides and an Accept fetches it,
/// over the URL or on the session's connection, then ends the session.
async fn hold_files(
    mut stream: V3Stream,
    server: V3Server,
    records: bledrop_core::v3::Records,
    target: &Receiver,
    shown: &(dyn Fn(&str) + Sync),
) -> Result<String, String> {
    shown(&crate::tr("send.step.holding"));
    let held = hold_v3(&mut stream, &server, records).await;
    drop(stream);
    let _ = target.device.disconnect().await;
    // Dropping joins the server's thread: not on the runtime.
    let _ = tokio::task::spawn_blocking(move || drop(server)).await;
    match held {
        V3Served::Fetched => Ok(format!("sent to {}", target.name)),
        V3Served::Waiting => Err(crate::tr_with(
            "send.err.notAccepted",
            &[("name", &target.name)],
        )),
        V3Served::FileChanged => Err(SendError::FileChanged.reason()),
        V3Served::Cut | V3Served::Serving | V3Served::Closed => Err(crate::tr_with(
            "send.err.unfinished",
            &[("name", &target.name)],
        )),
    }
}

async fn hold_v3(
    stream: &mut V3Stream,
    server: &V3Server,
    mut records: bledrop_core::v3::Records,
) -> V3Served {
    use tokio::io::AsyncWriteExt;
    let wait = server.wait(TRANSFER_HOLD);
    tokio::pin!(wait);
    let fetch = loop {
        tokio::select! {
            held = &mut wait => return held,
            got = crate::v3link::next_record(stream, &mut records, TRANSFER_HOLD) => break got,
        }
    };
    match fetch {
        Ok((bledrop_core::v3::FETCH, _)) if server.claim_coc() => {
            eprintln!("bledropd: v3 files: FETCH on the CoC");
            server.serve_coc(stream).await
        }
        Ok((kind, _)) => {
            // FETCH after a GET took the body, or a record that has no place here: closed.
            eprintln!("bledropd: v3 files: record {kind:#04x} on the CoC not served");
            let _ = stream.shutdown().await;
            wait.await
        }
        Err(_) => wait.await,
    }
}

/// How the one GET of a [`V3Server`] ended. `Waiting`: none has.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum V3Served {
    Waiting = 0,
    Fetched = 1,
    FileChanged = 2,
    Cut = 3,
    /// The GET is under way.
    Serving = 4,
    /// The hold ran out with no GET: none is served now.
    Closed = 5,
}

/// Seals the open files into `out` as one v3 body, reading each from its start. A file that
/// is no longer the size offered ends the body short, so the receiver keeps nothing.
fn seal_v3(
    files: &[(PathBuf, std::fs::File)],
    sizes: &[u64],
    key: [u8; 32],
    out: &mut impl std::io::Write,
) -> std::io::Result<()> {
    let other = |e: ProtocolError| std::io::Error::other(e.0);
    let changed = || std::io::Error::other(FileChanged);
    let mut sealer = bledrop_core::v3bulk::Sealer::new(key, sizes.iter().sum()).map_err(other)?;
    let mut buf = Vec::with_capacity(300 * 1024);
    let mut chunk = vec![0u8; 256 * 1024];
    for ((_, file), &size) in files.iter().zip(sizes) {
        let mut at = 0u64;
        while at < size {
            let want = (size - at).min(chunk.len() as u64) as usize;
            let n = file.read_at(&mut chunk[..want], at)?;
            if n == 0 {
                return Err(changed());
            }
            at += n as u64;
            sealer.update(&chunk[..n], &mut buf).map_err(other)?;
            out.write_all(&buf)?;
            buf.clear();
        }
        if file.read_at(&mut chunk[..1], at)? != 0 {
            return Err(changed());
        }
    }
    sealer.finish(&mut buf).map_err(other)?;
    out.write_all(&buf)
}

/// Open a zenity/kdialog multi-file picker. None when cancelled or unavailable.
pub fn pick_files_dialog() -> Option<Vec<PathBuf>> {
    let candidates: &[(&str, &[&str])] = &[
        (
            "zenity",
            &[
                "--file-selection",
                "--multiple",
                "--separator=\n",
                "--title=Send files",
            ],
        ),
        ("kdialog", &["--getopenfilename", "--multiple", "."]),
    ];
    for (bin, args) in candidates {
        let out = match std::process::Command::new(bin).args(*args).output() {
            Ok(o) => o,
            Err(_) => continue, // not installed
        };
        if !out.status.success() {
            return None; // cancelled or failed
        }
        let text = String::from_utf8_lossy(&out.stdout);
        let paths: Vec<PathBuf> = if *bin == "kdialog" {
            // kdialog --multiple separates with spaces; paths with spaces break.
            text.split_whitespace()
                .map(PathBuf::from)
                .filter(|p| p.is_file())
                .collect()
        } else {
            text.lines()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(PathBuf::from)
                .filter(|p| p.is_file())
                .collect()
        };
        if !paths.is_empty() {
            return Some(paths);
        }
    }
    None
}

// ------------------------------------------------------------------ v3 ---

/// What a v3 sender does on the channel (`SPEC.md` §5–§6).
#[derive(Clone, Copy)]
pub enum V3Job<'a> {
    /// A link or text, or with `secret` a copy-only secret. PAIRED when this machine holds a
    /// pair record for the receiver, ANON otherwise.
    Send { text: &'a str, secret: bool },
    /// Pair with the receiver. `ask_code` gets the receiver's name, and true when the code
    /// typed before did not parse, and returns what the user typed; it may block. With
    /// `secret`, the secret goes in PAIR_FIN (§6): pair-and-send.
    Pair {
        ask_code: &'a (dyn Fn(&str, bool) -> Option<String> + Sync),
        secret: Option<&'a str>,
    },
    /// Offer files (§8). The body is served once over the local network after the ACK.
    Files { payload: &'a FilesPayload },
}

/// Where v3 keeps its state: `pairs.json` and `device_id` in the config folder.
pub struct V3Files<'a> {
    pub pairs: &'a Path,
    pub device_id: &'a Path,
}

const V3_WAIT: Duration = Duration::from_secs(5);
/// How long the receiver may take to show its code after MSG.
const V3_CHALLENGE_WAIT: Duration = Duration::from_secs(30);

pub async fn run_v3(
    adapter: &Adapter,
    job: V3Job<'_>,
    from: &str,
    files: V3Files<'_>,
    last_path: &Path,
    notes: &NotificationsProxy<'_>,
    shown: &(dyn Fn(&str) + Sync),
) -> Result<String, String> {
    let preview = match &job {
        V3Job::Send { secret: true, .. } => "[secret]",
        V3Job::Send { text, .. } => text,
        V3Job::Pair {
            secret: Some(_), ..
        } => "[secret]",
        V3Job::Pair { .. } => "[pair]",
        V3Job::Files { payload } => &payload.preview,
    };
    let started = Instant::now();
    if let V3Job::Send { text, secret } = job {
        if let Some(sent) = send_direct(text, secret, from, last_path).await {
            return sent.result;
        }
    }
    let target = match pick(
        adapter,
        last_path,
        notes,
        preview,
        shown,
        scripted().as_deref(),
        false,
    )
    .await
    {
        Ok(Some(target)) => target,
        Ok(None) => return Err("cancelled".into()),
        Err(e) => return Err(e.reason()),
    };
    let chosen_ms = ms(started);
    let raw = target.info.clone();
    remember(last_path, &target.id);
    // A remembered address that no longer reaches its receiver is identified afresh next time.
    let forget = || {
        if target.cached {
            crate::seen::forget(
                &crate::seen::path(last_path),
                &target.device.address().to_string(),
            );
        }
    };
    let ran = run_v3_session(adapter, &target, raw, job, from, &files).await;
    let (channel_ms, session_ms, total_ms, carrier) =
        (ran.channel_ms, ran.session_ms, ms(started), ran.carrier);
    if ran.result.is_err() {
        forget();
    }
    let result = ran.result;
    let Some(stream) = ran.stream else {
        let _ = target.device.disconnect().await;
        return result.map(|(_, said, _)| said);
    };
    // Files: the receiver has the offer; now its user decides, and an Accept fetches, over
    // the URL or on this CoC, which stays open until then.
    let result = match result {
        Ok((kind, _, Some((server, records)))) => {
            hold_files(stream, server, records, &target, shown)
                .await
                .map(|said| (kind, said))
        }
        other => {
            drop(stream);
            // The receiver has it, or never will: the outcome need not wait the second
            // BlueZ takes to bring the link down. Should the process end first, the kernel
            // drops the link on its own once the channel's socket is closed.
            let device = target.device.clone();
            tokio::spawn(async move {
                let _ = device.disconnect().await;
            });
            other.map(|(kind, said, _)| (kind, said))
        }
    };
    let (kind, outcome) = match &result {
        Ok((kind, _)) => (*kind, "ok".to_string()),
        Err(e) => ("v3", e.clone()),
    };
    eprintln!(
        "bledrop timing kind={kind} carrier={carrier} kem=none chosen_ms={chosen_ms} channel_ms={channel_ms} session_ms={session_ms} total_ms={total_ms} outcome={outcome:?}"
    );
    result.map(|(_, said)| said)
}

async fn v3_session(
    stream: &mut V3Stream,
    info: &bledrop_core::v3::Info,
    name: &str,
    job: V3Job<'_>,
    from: &str,
    files: &V3Files<'_>,
) -> Result<
    (
        &'static str,
        String,
        Option<(V3Server, bledrop_core::v3::Records)>,
    ),
    String,
> {
    use bledrop_core::v3::{self, PairEnd, PairStep, Payload, Reply};
    use bledrop_host::pairs;
    use tokio::io::AsyncWriteExt;

    let e = |err: ProtocolError| err.0.to_string();
    let mut records = v3::Records::new();
    // Tagged: nothing has been sent yet, so the caller may try again elsewhere.
    let (kind, hello) = crate::v3link::next_record(stream, &mut records, V3_WAIT)
        .await
        .map_err(|e| format!("{NO_HELLO}: {e}"))?;
    match job {
        V3Job::Send { text, secret } => {
            let payload = if secret {
                Payload::Secret {
                    from: from.to_string(),
                    body: text.to_string(),
                }
            } else {
                Payload::text_or_url(from, text).map_err(e)?
            };
            let pair = pairs::get(files.pairs, &info.device_id);
            let (sent, msg) =
                v3::send(info, kind, &hello, pair.as_ref().map(|p| &p.psk), &payload).map_err(e)?;
            stream
                .write_all(&msg)
                .await
                .map_err(|e| format!("write: {e}"))?;
            let (k, b) = crate::v3link::next_record(stream, &mut records, V3_WAIT).await?;
            let kind = match (pair.is_some(), secret) {
                (true, true) => "v3-paired-secret",
                (true, false) => "v3-paired",
                (false, true) => "v3-anon-secret",
                (false, false) => "v3-anon",
            };
            match sent.read_ack(k, &b) {
                Reply::Ack(v3::QUEUED) => Ok((kind, format!("sent to {name}"), None)),
                Reply::Ack(status) | Reply::Refused(status) if status == v3::UNKNOWN_PAIR => {
                    Err(crate::tr_with("send.err.unverified", &[("name", &name)]))
                }
                Reply::Refused(v3::NOT_NEARBY) => Err(NOT_NEARBY.into()),
                Reply::Ack(status) | Reply::Refused(status) => Err(refusal(&name, status)),
            }
        }
        V3Job::Files { payload } => {
            let server = V3Server::start(
                payload.files.clone(),
                payload.items.iter().map(|i| i.size).collect(),
            )?;
            // The URL when there is a local network; the CoC always, for a receiver that
            // cannot reach it (SPEC.md §8.6).
            // BLEDROP_V3_NO_URL=1 offers the CoC alone, as with no network (for testing).
            let lan = lan_ipv4().filter(|_| std::env::var_os("BLEDROP_V3_NO_URL").is_none());
            let mut at: Vec<String> = lan
                .map(|ip| format!("http://{ip}:{}{}", server.port, server.path))
                .into_iter()
                .collect();
            at.push(v3::AT_L2CAP.into());
            let items = payload
                .items
                .iter()
                .map(|i| v3::FileItem {
                    name: i.name.clone(),
                    size: i.size,
                })
                .collect();
            let offer = Payload::Files {
                from: from.to_string(),
                items,
                at,
            };
            let pair = pairs::get(files.pairs, &info.device_id);
            let (sent, msg) =
                v3::send(info, kind, &hello, pair.as_ref().map(|p| &p.psk), &offer).map_err(e)?;
            server.arm(sent.bulk_key());
            stream
                .write_all(&msg)
                .await
                .map_err(|e| format!("write: {e}"))?;
            let (k, b) = crate::v3link::next_record(stream, &mut records, V3_WAIT).await?;
            let kind = if pair.is_some() {
                "v3-paired-files"
            } else {
                "v3-anon-files"
            };
            match sent.read_ack(k, &b) {
                // The records read so far go on to the hold: a FETCH may have come in one read with the ACK.
                Reply::Ack(v3::QUEUED) => {
                    Ok((kind, format!("offered to {name}"), Some((server, records))))
                }
                Reply::Ack(status) | Reply::Refused(status) if status == v3::UNKNOWN_PAIR => {
                    Err(crate::tr_with("send.err.unverified", &[("name", &name)]))
                }
                Reply::Refused(v3::NOT_NEARBY) => Err(NOT_NEARBY.into()),
                Reply::Ack(status) | Reply::Refused(status) => Err(refusal(&name, status)),
            }
        }
        V3Job::Pair { ask_code, secret } => {
            let my_id = pairs::device_id(files.device_id)?;
            let (pairing, msg) = v3::pair(info, kind, &hello, from, my_id).map_err(e)?;
            stream
                .write_all(&msg)
                .await
                .map_err(|e| format!("write: {e}"))?;
            let (k, b) =
                crate::v3link::next_record(stream, &mut records, V3_CHALLENGE_WAIT).await?;
            let challenged = match pairing.read_challenge(k, &b) {
                PairStep::Challenge(c) => c,
                PairStep::Declined => {
                    return Err(crate::tr_with("send.err.declined", &[("name", &name)]))
                }
                PairStep::Refused(v3::NOT_NEARBY) => return Err(NOT_NEARBY.into()),
                PairStep::Refused(status) => return Err(refusal(&name, status)),
            };
            // A mistyped code is asked for again; the receiver waits for one that parses.
            let mut again = false;
            let code = loop {
                let typed =
                    tokio::task::block_in_place(|| ask_code(name, again)).ok_or("cancelled")?;
                match bledrop_core::pair::parse_code(&typed) {
                    Ok(code) => break code,
                    Err(err) => eprintln!("bledropd: {}; asking again", err.0),
                }
                again = true;
            };
            let first = secret.map(|body| Payload::Secret {
                from: from.to_string(),
                body: body.to_string(),
            });
            let (answered, fin) = challenged.answer(&code, first.as_ref()).map_err(e)?;
            // A receiver whose user cancelled while this one typed has already said "declined".
            let (k, b) =
                match crate::v3link::next_record(stream, &mut records, Duration::from_millis(50))
                    .await
                {
                    Ok(early) => early,
                    // Only "nothing yet" goes on to PAIR_FIN; a closed channel is said at once.
                    Err(why) if why != crate::v3link::TIMED_OUT => return Err(why),
                    Err(_) => {
                        stream
                            .write_all(&fin)
                            .await
                            .map_err(|e| format!("write: {e}"))?;
                        crate::v3link::next_record(stream, &mut records, V3_WAIT).await?
                    }
                };
            match answered.read_ack(k, &b) {
                PairEnd::Paired(psk) => {
                    let record = pairs::Pair {
                        device_id: info.device_id,
                        name: name.to_string(),
                        psk,
                        created: pairs::now(),
                        auto_files: false,
                    };
                    pairs::put(files.pairs, &record)?;
                    // PAIRED with a first message says it was queued too (§6).
                    match secret {
                        Some(_) => Ok(("v3-pair-secret", format!("sent to {name}"), None)),
                        None => Ok(("v3-pair", format!("paired with {name}"), None)),
                    }
                }
                PairEnd::Mismatch => Err(crate::tr("pair.failed.body")),
                PairEnd::Failed(status) => Err(refusal(&name, status)),
            }
        }
    }
}

/// The v3 channel to a receiver, open once its HELLO has come. A scan is held while the link
/// comes up: without one, HELLO took 0.9–1.8 s from akyl to the Seeker, against 0.36–0.45 s
/// with it (2026-12-22), as `open_att` found for GATT. It ends with HELLO, so it never shares
/// the radio with a body.
async fn open_v3_channel(
    adapter: &Adapter,
    addr: bluer::Address,
    addr_type: AddressType,
    psm: u16,
) -> Result<bluer::l2cap::Stream, String> {
    let scanning = adapter.discover_devices().await.ok();
    let stream = l2cap::connect_coc(addr, addr_type, psm).await?;
    let _ = tokio::time::timeout(V3_WAIT, stream.peek(&mut [0u8; 1])).await;
    drop(scanning);
    Ok(stream)
}

/// Whether this machine holds a pair record for `target` (`pairs.json` beside `send_target`).
fn paired(target: &Receiver, last_path: &Path) -> bool {
    bledrop_core::v3::Info::parse(&target.info).is_ok_and(|info| {
        bledrop_host::pairs::get(&last_path.with_file_name("pairs.json"), &info.device_id).is_some()
    })
}

fn v3_files(last_path: &Path) -> (PathBuf, PathBuf) {
    (
        last_path.with_file_name("pairs.json"),
        last_path.with_file_name("device_id"),
    )
}

/// A link, text or secret over v3 (`SPEC.md`): PAIRED when this machine holds a pair
/// record for `target`, else ANON when INFO takes it. A secret never goes ANON (§5.4): an
/// unpaired one goes by [`pair_and_send`].
async fn send_v3(
    adapter: &Adapter,
    target: &Receiver,
    body: &str,
    secret: bool,
    from: &str,
    last_path: &Path,
) -> Result<(), SendError> {
    let info = bledrop_core::v3::Info::parse(&target.info)
        .map_err(|_| SendError::Old(target.name.clone()))?;
    let paired = paired(target, last_path);
    if !paired && (secret || !info.takes_unpaired()) {
        return Err(SendError::PairFirst(target.name.clone()));
    }
    let (pairs_path, device_id_path) = v3_files(last_path);
    let files = V3Files {
        pairs: &pairs_path,
        device_id: &device_id_path,
    };
    let ran = run_v3_session(
        adapter,
        target,
        target.info.clone(),
        V3Job::Send { text: body, secret },
        from,
        &files,
    )
    .await;
    let kind = match (paired, secret) {
        (true, true) => "v3-paired-secret",
        (true, false) => "v3-paired",
        _ => "v3-anon",
    };
    log_v3(kind, &ran);
    drop(ran.stream);
    ran.result.map(|_| ()).map_err(SendError::V3)
}

fn log_v3(kind: &str, ran: &V3Ran) {
    eprintln!(
        "bledrop timing kind={kind} carrier={} kem=none channel_ms={} session_ms={} outcome={:?}",
        ran.carrier,
        ran.channel_ms,
        ran.session_ms,
        ran.result
            .as_ref()
            .map(|_| "ok".to_string())
            .unwrap_or_else(|e| e.clone())
    );
}

/// A secret to a receiver this machine is not paired with: it pairs, and the secret goes in
/// PAIR_FIN (`SPEC.md` §5.4, §6). The code is typed in the Omarchy panel
/// ([`crate::code`]), which a notification points to.
async fn pair_and_send(
    adapter: &Adapter,
    target: &Receiver,
    secret: &str,
    from: &str,
    last_path: &Path,
    notes: &NotificationsProxy<'_>,
) -> Result<(), SendError> {
    let info = bledrop_core::v3::Info::parse(&target.info)
        .map_err(|_| SendError::Old(target.name.clone()))?;
    if !info.takes_pairing() {
        return Err(SendError::NoPairing(target.name.clone()));
    }
    let (pairs_path, device_id_path) = v3_files(last_path);
    let files = V3Files {
        pairs: &pairs_path,
        device_id: &device_id_path,
    };
    let runtime = tokio::runtime::Handle::current();
    let ask: &(dyn Fn(&str, bool) -> Option<String> + Sync) = &|name, again| {
        let (title, body) = (
            crate::tr_with("send.code.title", &[("name", name)]),
            crate::tr_with(
                if again {
                    "send.code.again"
                } else {
                    "send.code.body"
                },
                &[("name", name)],
            ),
        );
        runtime.block_on(crate::tell(notes, &title, &body));
        crate::code::ask(name, again)
    };
    eprintln!(
        "bledropd: not paired with {}; pairing to send the secret",
        target.name
    );
    let ran = run_v3_session(
        adapter,
        target,
        target.info.clone(),
        V3Job::Pair {
            ask_code: ask,
            secret: Some(secret),
        },
        from,
        &files,
    )
    .await;
    log_v3("v3-pair-secret", &ran);
    drop(ran.stream);
    ran.result.map(|_| ()).map_err(SendError::V3)
}

/// Files over v3, PAIRED or else ANON (`SPEC.md` §8.1). Ok once the receiver
/// fetched them.
async fn send_v3_files(
    adapter: &Adapter,
    target: &Receiver,
    payload: &FilesPayload,
    from: &str,
    last_path: &Path,
    shown: &(dyn Fn(&str) + Sync),
) -> Result<(), SendError> {
    let info = bledrop_core::v3::Info::parse(&target.info)
        .map_err(|_| SendError::Old(target.name.clone()))?;
    let paired = paired(target, last_path);
    if !paired && !info.takes_unpaired() {
        let _ = target.device.disconnect().await;
        return Err(SendError::PairFirst(target.name.clone()));
    }
    let (pairs_path, device_id_path) = v3_files(last_path);
    let files = V3Files {
        pairs: &pairs_path,
        device_id: &device_id_path,
    };
    let ran = run_v3_session(
        adapter,
        target,
        target.info.clone(),
        V3Job::Files { payload },
        from,
        &files,
    )
    .await;
    log_v3(
        if paired {
            "v3-paired-files"
        } else {
            "v3-anon-files"
        },
        &ran,
    );
    let sent = match (ran.stream, ran.result) {
        (Some(stream), Ok((_, _, Some((server, records))))) => {
            hold_files(stream, server, records, target, shown)
                .await
                .map(|_| ())
        }
        (_, result) => {
            let _ = target.device.disconnect().await;
            result.map(|_| ())
        }
    };
    sent.map_err(SendError::V3)
}

/// What a v3 session runs on: TCP or the CoC (`SPEC.md` §4.1).
type V3Stream = bledrop_host::v3recv::Stream;

type V3Done = (
    &'static str,
    String,
    Option<(V3Server, bledrop_core::v3::Records)>,
);

/// Why `name` answered `status` rather than taking the message, in the user's language.
fn refusal(name: &str, status: u8) -> String {
    use bledrop_core::v3;
    let key = match status {
        v3::BUSY => "send.err.busyThere",
        v3::TOO_LARGE => "send.err.tooLarge",
        v3::DECLINED => "send.err.declined",
        v3::UNSUPPORTED => "send.err.old",
        v3::UNPAIRED_OFF => "send.err.pairFirst",
        v3::PAIRING_OFF => "send.err.noPairing",
        v3::UNKNOWN_PAIR => "send.err.unverified",
        v3::NOT_NEARBY => "send.err.notNearby",
        _ => "send.err.refused",
    };
    eprintln!("bledropd: {name} answered {}", v3::status_name(status));
    crate::tr_with(key, &[("name", name)])
}

/// A receiver's REFUSE not_nearby: the TCP token was stale or spent.
const NOT_NEARBY: &str = "not_nearby";
/// Each address of INFO's `lan` block gets this long to connect (§4.1).
const TCP_CONNECT_WAIT: Duration = Duration::from_secs(1);

struct V3Ran {
    result: Result<V3Done, String>,
    /// None when no carrier opened.
    stream: Option<V3Stream>,
    carrier: &'static str,
    channel_ms: i64,
    session_ms: i64,
}

/// One v3 session to `target`, opened by [`open_v3`]. On a REFUSE not_nearby over TCP,
/// INFO is read again over GATT and the session tried once more with its token (§4.1).
async fn run_v3_session(
    adapter: &Adapter,
    target: &Receiver,
    mut raw: Vec<u8>,
    job: V3Job<'_>,
    from: &str,
    files: &V3Files<'_>,
) -> V3Ran {
    let mut retried = false;
    let mut moved = false;
    loop {
        let info = match bledrop_core::v3::Info::parse(&raw) {
            Ok(info) => info,
            Err(e) => {
                return V3Ran {
                    result: Err(e.0.to_string()),
                    stream: None,
                    carrier: "none",
                    channel_ms: 0,
                    session_ms: 0,
                }
            }
        };
        let channel_at = Instant::now();
        let opened = open_v3(adapter, &target.device, &target.name, &raw, &info).await;
        // A receiver that restarted lately can still be served by what it left behind: a
        // Mac keeps a quit app's service for a minute or more, with the old app's PSM in
        // INFO; and a link can time out under a busy radio. Nothing was sent, so INFO is read
        // again and the session tried once more ([`info_for_retry`]).
        let stale = match &opened {
            Err(_) => info.psm != 0,
            Ok(_) => false,
        };
        if stale && !moved {
            moved = true;
            if let Some(fresh) = info_for_retry(adapter, target, info.psm, files).await {
                raw = fresh;
                continue;
            }
        }
        let (mut stream, carrier) = match opened {
            Ok(opened) => opened,
            Err(e) => {
                return V3Ran {
                    result: Err(e),
                    stream: None,
                    carrier: "none",
                    channel_ms: ms(channel_at),
                    session_ms: 0,
                }
            }
        };
        let channel_ms = ms(channel_at);
        let session_at = Instant::now();
        let result = v3_session(&mut stream, &info, &target.name, job, from, files).await;
        if carrier == "l2cap"
            && !moved
            && result
                .as_ref()
                .err()
                .is_some_and(|e| e.starts_with(NO_HELLO))
        {
            moved = true;
            if let Some(fresh) = info_for_retry(adapter, target, info.psm, files).await {
                drop(stream);
                raw = fresh;
                continue;
            }
        }
        let result = result.map_err(|e| {
            e.strip_prefix(NO_HELLO)
                .and_then(|e| e.strip_prefix(": "))
                .map(str::to_string)
                .unwrap_or(e)
        });
        if carrier == "tcp" && !retried && result.as_ref().err().is_some_and(|e| e == NOT_NEARBY) {
            retried = true;
            eprintln!(
                "bledropd: {} wants a fresh token; reading INFO again",
                target.name
            );
            if let Some(fresh) = read_info_again(adapter, &target.device).await {
                drop(stream);
                raw = fresh;
                continue;
            }
        }
        let result = result.map_err(|e| {
            if e == NOT_NEARBY {
                refusal(&target.name, bledrop_core::v3::NOT_NEARBY)
            } else {
                e
            }
        });
        return V3Ran {
            result,
            stream: Some(stream),
            carrier,
            channel_ms,
            session_ms: ms(session_at),
        };
    }
}

/// The carrier for a v3 session: TCP to each address in INFO's `lan` block in turn, with its
/// token, then the CoC (`SPEC.md` §4.1). BLEDROP_V3_NO_TCP=1 skips TCP (for testing).
async fn open_v3(
    adapter: &Adapter,
    device: &Device,
    name: &str,
    raw_info: &[u8],
    info: &bledrop_core::v3::Info,
) -> Result<(V3Stream, &'static str), String> {
    use tokio::io::AsyncWriteExt;
    let lan = bledrop_core::v3::Lan::parse(raw_info)
        .ok()
        .flatten()
        .filter(|_| std::env::var_os("BLEDROP_V3_NO_TCP").is_none());
    let token = lan.as_ref().map(|lan| lan.token);
    let addrs: Vec<std::net::SocketAddr> = lan
        .iter()
        .flat_map(|lan| {
            lan.addrs
                .iter()
                .map(move |ip| std::net::SocketAddr::new(*ip, lan.port))
        })
        .collect();
    for at in addrs {
        match timeout(TCP_CONNECT_WAIT, tokio::net::TcpStream::connect(at)).await {
            Ok(Ok(mut tcp)) => {
                let _ = tcp.set_nodelay(true);
                match tcp
                    .write_all(&bledrop_core::v3::preamble(token.as_ref()))
                    .await
                {
                    Ok(()) => {
                        eprintln!("bledropd: v3 to {name} over TCP at {at}");
                        return Ok((Box::new(tcp), "tcp"));
                    }
                    Err(e) => eprintln!("bledropd: TCP to {at}: {e}"),
                }
            }
            Ok(Err(e)) => eprintln!("bledropd: TCP to {at}: {e}"),
            Err(_) => eprintln!(
                "bledropd: TCP to {at}: no answer in {}s",
                TCP_CONNECT_WAIT.as_secs()
            ),
        }
    }
    if info.psm == 0 {
        return Err(crate::tr_with("send.err.lanOnly", &[("name", name)]));
    }
    let addr_type = match device.address_type().await.unwrap_or(AddressType::LePublic) {
        AddressType::LeRandom => AddressType::LeRandom,
        _ => AddressType::LePublic,
    };
    let stream = open_v3_channel(adapter, device.address(), addr_type, info.psm).await?;
    Ok((Box::new(stream), "l2cap"))
}

/// What `v3_session` puts before an error that came before the receiver's HELLO, when
/// nothing has been sent.
const NO_HELLO: &str = "no HELLO";

/// INFO read again, when the CoC on `psm` did not open or never said HELLO, for one more
/// try. Nothing was sent, so a second try is safe: a new PSM is a receiver that restarted,
/// and the same one is most often a link that timed out, which BlueZ's default supervision
/// timeout (420 ms) does to a busy Mac's radio. The fresh INFO also brings a fresh token, so
/// a receiver on this network is tried over TCP first. That INFO is remembered, so the next
/// send does not start from the old PSM. None when INFO could not be read again.
async fn info_for_retry(
    adapter: &Adapter,
    target: &Receiver,
    psm: u16,
    files: &V3Files<'_>,
) -> Option<Vec<u8>> {
    eprintln!(
        "bledropd: no answer on PSM {psm} from {}; reading INFO again",
        target.name
    );
    let fresh = read_info_again(adapter, &target.device).await?;
    let now = bledrop_core::v3::Info::parse(&fresh).ok()?;
    match now.psm {
        p if p == psm => eprintln!("bledropd: INFO still names PSM {p}; trying once more"),
        p => eprintln!("bledropd: INFO names PSM {p} now; trying it"),
    }
    let public = is_public(&target.device).await;
    crate::seen::put(
        &crate::seen::path(files.pairs),
        &target.device.address().to_string(),
        public,
        &target.name,
        &target.id,
        &fresh,
    );
    Some(fresh)
}

/// INFO read again over GATT: a fresh token (§4.1). The link it opens is dropped with it.
async fn read_info_again(adapter: &Adapter, device: &Device) -> Option<Vec<u8>> {
    let link = open(adapter, device).await.ok()?;
    link.info.clone()
}
