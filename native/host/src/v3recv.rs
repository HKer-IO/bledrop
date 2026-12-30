//! The v3 receiver (SPEC.md §3–§6): INFO, and one HELLO / MSG / ACK session per
//! channel (a CoC or TCP), or a pairing. Each platform brings its own channels.
//!
//! Each channel runs on its own task. What the user must see goes to the main loop as an
//! [`Event`]; the channel waits only as long as the sender would.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use crate::pairs;
use bledrop_core::pair::{self, DEVICE_ID_LEN};
use bledrop_core::v3::{self, Finished, Incoming, Info, PairKey, Payload, Records};
/// A connection v3 runs on: the LE CoC or, over the local network, TCP (§4.1).
pub trait Conn: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send {}
impl<T: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send> Conn for T {}
pub type Stream = Box<dyn Conn>;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::{mpsc, oneshot};

/// INFO (to be allocated, `SPEC.md` §3).
pub const INFO_UUID: &str = "6c6a0001-2c8b-4a8e-9b1e-7a3c5f0d0001";

/// How long MSG may take after HELLO. A sender writes it at once.
const MSG_WAIT: Duration = Duration::from_secs(10);
/// How long the code stays good: the time to read it and type it on the other device.
const CODE_WAIT: Duration = Duration::from_secs(120);
/// How long the main loop has to queue a message before the ACK says busy.
const QUEUE_WAIT: Duration = Duration::from_secs(2);
const WRITE_WAIT: Duration = Duration::from_secs(5);
/// Time for the last record to leave before the channel closes.
const LINGER: Duration = Duration::from_millis(300);
/// How long a files offer's CoC stays open for the user to decide: the sender's hold
/// (`SPEC.md` §8.6).
const OFFER_HOLD: Duration = Duration::from_secs(90);
/// How long the body may stand still on the CoC, as over HTTP.
const BULK_STALL: Duration = Duration::from_secs(30);

/// What every v3 channel shares.
pub struct Shared {
    pub device_id: [u8; DEVICE_ID_LEN],
    /// The v3 CoC PSM in INFO; 0 where there is no CoC (Windows: TCP only, §4.1).
    pub psm: u16,
    pub pairs_path: PathBuf,
    /// Files offers waiting on their open CoCs (`SPEC.md` §8.6).
    pub open_offers: std::sync::atomic::AtomicUsize,
    /// Pairing runs waiting for PAIR_FIN, by resume id (§6.1): a CoC that opens with RESUME
    /// hands itself to the run, which reads PAIR_FIN and answers on it.
    pub runs: std::sync::Mutex<std::collections::HashMap<RunId, mpsc::UnboundedSender<Resumer>>>,
    /// Runs that ended while their code was still good: the last record each sent, for a
    /// resume whose answer was lost, until the code would have run out.
    pub ended_runs:
        std::sync::Mutex<std::collections::HashMap<RunId, (Vec<u8>, tokio::time::Instant)>>,
    /// The TCP listener's port and addresses, and the tokens INFO gave out (§4.1).
    pub lan: Arc<crate::lan::LanState>,
    /// Peers the user declined lately: declined without asking (§5.4).
    pub declines: Arc<crate::declines::Declines>,
}

pub type RunId = [u8; bledrop_core::noise::RESUME_ID_LEN];

/// A CoC that opened with RESUME for a waiting run, and where to say how it went.
pub struct Resumer {
    stream: Stream,
    link: u64,
    told: oneshot::Sender<String>,
    /// The record after RESUME: the PAIR_FIN it resumes with.
    fin: (u8, Vec<u8>),
}

/// How long after RESUME its PAIR_FIN may take: they are written together.
const RESUME_FIN_WAIT: Duration = Duration::from_secs(3);

impl Shared {
    /// INFO as served. Unpaired messages and pairing requests are taken whenever this
    /// receiver advertises at all, as v1/v2 messages are today.
    pub fn info(&self) -> Info {
        Info {
            flags: v3::FLAG_UNPAIRED | v3::FLAG_PAIRING,
            psm: self.psm,
            device_id: self.device_id,
        }
    }

    /// INFO's value for a GATT read from `peer`: with the `lan` block, and its token for
    /// that peer, while the TCP listener is up (§3, §4.1).
    pub fn info_value(&self, peer: &str) -> Vec<u8> {
        self.info().serve(self.lan.block_for(peer).as_ref())
    }
}

/// What the user must see.
pub enum Event {
    /// A message to prompt for. `paired` is the pair record's name and `device_id` when it
    /// came PAIRED. Fire `queued` once it is in the prompt queue.
    /// `bulk_key` seals a files body (`SPEC.md` §8.2), for files only. `coc` fetches
    /// it over this channel (§8.6), for an offer with an `l2cap` location.
    Message {
        payload: Payload,
        paired: Option<(String, [u8; DEVICE_ID_LEN])>,
        bulk_key: Option<[u8; 32]>,
        coc: Option<crate::fetch::CocFetch>,
        queued: oneshot::Sender<()>,
        /// For an unpaired message: record it when the user declines (Ignore), so a peer
        /// declined three times in ten minutes is declined without asking (§5.4).
        declined: Option<crate::declines::DeclineNote>,
    },
    /// A pairing request: show `code` until [`Event::PairEnded`] with the same `link`. Fire
    /// `decline` if the user declines.
    PairCode {
        link: u64,
        from: String,
        code: String,
        decline: oneshot::Sender<()>,
    },
    PairEnded {
        link: u64,
        name: String,
        paired: bool,
    },
}

async fn write<S: tokio::io::AsyncWrite + Unpin + ?Sized>(
    stream: &mut S,
    record: &[u8],
) -> Result<(), String> {
    tokio::time::timeout(WRITE_WAIT, stream.write_all(record))
        .await
        .map_err(|_| "write timed out".to_string())?
        .map_err(|e| format!("write: {e}"))
}

/// The next whole record, within `wait`.
/// What [`next_record`] says when no record came in time.
pub const TIMED_OUT: &str = "timed out waiting for a record";
/// What [`next_record`] says when the other side closed between records.
pub const CLOSED: &str = "the other side closed the channel";

pub async fn next_record<S: tokio::io::AsyncRead + Unpin + ?Sized>(
    stream: &mut S,
    records: &mut Records,
    wait: Duration,
) -> Result<(u8, Vec<u8>), String> {
    let deadline = tokio::time::Instant::now() + wait;
    let mut buf = vec![0u8; 4096];
    loop {
        if let Some(rec) = records.next_record().map_err(|e| e.0.to_string())? {
            return Ok(rec);
        }
        let n = tokio::time::timeout_at(deadline, stream.read(&mut buf))
            .await
            .map_err(|_| TIMED_OUT.to_string())?
            .map_err(|e| format!("read: {e}"))?;
        if n == 0 {
            return Err(CLOSED.into());
        }
        records.push(&buf[..n]);
    }
}

/// One v3 session on `stream` from `peer` (its Bluetooth or IP address). `near`: the sender
/// was in radio range lately, on a CoC, or over TCP with a token it read over GATT; without
/// it only PAIRED is taken (§4.1).
pub async fn session(
    mut stream: Stream,
    shared: &Shared,
    events: &mpsc::UnboundedSender<Event>,
    link: u64,
    peer: &str,
    near: bool,
) -> Result<String, String> {
    let (hello_state, hello) =
        v3::ReceiverHello::new(shared.info()).map_err(|e| e.0.to_string())?;
    let hello_state = hello_state.with_l2cap_files();
    let hello_state = if near {
        hello_state
    } else {
        hello_state.without_token()
    };
    write(&mut stream, &hello).await?;
    let mut records = Records::new();
    let (kind, body) = next_record(&mut stream, &mut records, MSG_WAIT).await?;
    if let Some(id) = v3::read_resume(kind, &body) {
        return resume(stream, records, shared, link, id).await;
    }
    let held = pairs::all(&shared.pairs_path);
    let keys: Vec<PairKey<'_>> = held
        .iter()
        .map(|p| PairKey {
            device_id: &p.device_id,
            psk: &p.psk,
        })
        .collect();
    let what = match hello_state.read_msg(kind, &body, &keys) {
        Incoming::Refused {
            status,
            record,
            why,
        } => {
            if !record.is_empty() {
                write(&mut stream, &record).await?;
            }
            format!("refused {} ({why})", v3::status_name(status))
        }
        Incoming::Message(mut received) => {
            let paired = received
                .paired
                .and_then(|id| held.iter().find(|p| p.device_id == id))
                .map(|p| (p.name.clone(), p.device_id));
            let kind = kind_of(&received.payload);
            let who = paired
                .as_ref()
                .map_or("anon".into(), |(n, _)| format!("paired {n:?}"));
            let bulk_key =
                matches!(received.payload, Payload::Files { .. }).then(|| received.bulk_key());
            let over_coc = matches!(&received.payload, Payload::Files { at, .. } if at.iter().any(|u| u == v3::AT_L2CAP));
            let body_len = match &received.payload {
                Payload::Files { items, .. } => {
                    bledrop_core::v3bulk::body_len(items.iter().map(|i| i.size).sum())
                }
                _ => 0,
            };
            // The CoC stays open while the offer waits: at most MAX_OPEN_OFFERS at once.
            let open_offer = over_coc.then(|| OpenOffer::claim(&shared.open_offers));
            let (coc, asked) = match open_offer {
                Some(Some(_)) => {
                    let (fire, asked) = oneshot::channel();
                    (Some(fire), Some(asked))
                }
                _ => (None, None),
            };
            let from = from_of(&received.payload).to_string();
            let status = if paired.is_none() && shared.declines.blocked(peer, &from) {
                eprintln!("bledropd: v3 channel {link}: {from:?} at {peer} declined three times lately: declined without asking");
                v3::DECLINED
            } else if matches!(open_offer, Some(None)) {
                v3::BUSY
            } else {
                let declined = paired.is_none().then(|| {
                    crate::declines::DeclineNote::new(shared.declines.clone(), peer, &from)
                });
                queue(
                    events,
                    received.payload.clone(),
                    paired,
                    bulk_key,
                    coc,
                    declined,
                )
                .await
            };
            write(
                &mut stream,
                &received.ack(status).map_err(|e| e.0.to_string())?,
            )
            .await?;
            let what = format!("{kind} {} ({who})", v3::status_name(status));
            match asked {
                Some(asked) if status == v3::QUEUED => format!(
                    "{what}; {}",
                    serve_fetch(&mut stream, &mut records, asked, body_len).await
                ),
                _ => what,
            }
        }
        Incoming::Pair(request) if shared.declines.blocked(peer, &request.from) => {
            let from = request.from.clone();
            write(
                &mut stream,
                &request.decline().map_err(|e| e.0.to_string())?,
            )
            .await?;
            format!("pairing from {from:?} at {peer} declined without asking: declined three times lately")
        }
        Incoming::Pair(request) => {
            pairing(
                &mut stream,
                &mut records,
                shared,
                events,
                link,
                peer,
                request,
            )
            .await?
        }
    };
    tokio::time::sleep(LINGER).await;
    Ok(what)
}

fn from_of(payload: &Payload) -> &str {
    match payload {
        Payload::Text { from, .. }
        | Payload::Url { from, .. }
        | Payload::Secret { from, .. }
        | Payload::Files { from, .. } => from,
        Payload::Pair { from, .. } => from,
    }
}

fn kind_of(payload: &Payload) -> &'static str {
    match payload {
        Payload::Text { .. } => "text",
        Payload::Url { .. } => "url",
        Payload::Secret { .. } => "secret",
        Payload::Pair { .. } => "pair",
        Payload::Files { .. } => "files",
    }
}

/// One files offer holding its CoC open; dropping it frees the place.
struct OpenOffer<'a>(&'a std::sync::atomic::AtomicUsize);

impl<'a> OpenOffer<'a> {
    fn claim(open: &'a std::sync::atomic::AtomicUsize) -> Option<Self> {
        use std::sync::atomic::Ordering;
        if open.fetch_add(1, Ordering::AcqRel) >= v3::MAX_OPEN_OFFERS {
            open.fetch_sub(1, Ordering::AcqRel);
            return None;
        }
        Some(OpenOffer(open))
    }
}

impl Drop for OpenOffer<'_> {
    fn drop(&mut self) {
        self.0.fetch_sub(1, std::sync::atomic::Ordering::AcqRel);
    }
}

/// Keeps a queued files offer's CoC open until the user decides (`SPEC.md` §8.6).
/// A fetch asked of it writes FETCH and passes the BULK records on until all `total` bytes
/// came, then closes. Anything else (Decline, Ignore, a fetch over HTTP, the hold running
/// out) closes it.
async fn serve_fetch(
    stream: &mut Stream,
    records: &mut Records,
    asked: oneshot::Receiver<mpsc::Sender<Vec<u8>>>,
    total: u64,
) -> String {
    let body = match tokio::time::timeout(OFFER_HOLD, asked).await {
        Ok(Ok(body)) => body,
        Ok(Err(_)) => return "closed with no fetch".into(),
        Err(_) => return "held past the hold; closed".into(),
    };
    let fetch = match v3::record(v3::FETCH, &[]) {
        Ok(fetch) => fetch,
        Err(e) => return e.0.to_string(),
    };
    if let Err(e) = write(stream, &fetch).await {
        return format!("FETCH not sent: {e}");
    }
    let started = std::time::Instant::now();
    let mut got = 0u64;
    loop {
        match next_record(stream, records, BULK_STALL).await {
            Ok((v3::BULK, piece)) => {
                got += piece.len() as u64;
                if got > total {
                    return format!("more than the body's {total} bytes; stopped");
                }
                if body.send(piece).await.is_err() {
                    return format!("fetch stopped after {got} bytes");
                }
                if got == total {
                    // All of it: this close is what the sender waits for.
                    let ms = started.elapsed().as_millis().max(1);
                    return format!(
                        "fetched {got} bytes over the CoC in {ms} ms ({} KB/s)",
                        got as u128 / ms
                    );
                }
            }
            Ok((kind, _)) => {
                return format!("record {kind:#04x} in the body; stopped after {got} bytes")
            }
            Err(e) => return format!("fetch cut after {got} of {total} bytes: {e}"),
        }
    }
}

/// Hands a message to the main loop. QUEUED once it is in the prompt queue, BUSY otherwise.
async fn queue(
    events: &mpsc::UnboundedSender<Event>,
    payload: Payload,
    paired: Option<(String, [u8; DEVICE_ID_LEN])>,
    bulk_key: Option<[u8; 32]>,
    coc: Option<crate::fetch::CocFetch>,
    declined: Option<crate::declines::DeclineNote>,
) -> u8 {
    let (queued, was_queued) = oneshot::channel();
    if events
        .send(Event::Message {
            payload,
            paired,
            bulk_key,
            coc,
            queued,
            declined,
        })
        .is_err()
    {
        return v3::BUSY;
    }
    match tokio::time::timeout(QUEUE_WAIT, was_queued).await {
        Ok(Ok(())) => v3::QUEUED,
        _ => v3::BUSY,
    }
}

async fn pairing(
    stream: &mut Stream,
    records: &mut Records,
    shared: &Shared,
    events: &mpsc::UnboundedSender<Event>,
    link: u64,
    peer: &str,
    request: v3::PairRequest,
) -> Result<String, String> {
    let from = request.from.clone();
    let mut code = pair::new_code().map_err(|e| e.0.to_string())?;
    let (waiting, chal) = request.challenge(&code).map_err(|e| e.0.to_string())?;
    let shown = format!(
        "{} {}",
        std::str::from_utf8(&code[..3]).unwrap_or(""),
        std::str::from_utf8(&code[3..]).unwrap_or("")
    );
    use zeroize::Zeroize;
    code.zeroize();
    write(stream, &chal).await?;
    let (decline, declined) = oneshot::channel();
    let _ = events.send(Event::PairCode {
        link,
        from: from.clone(),
        code: shown,
        decline,
    });
    let ended = |paired: bool| {
        let _ = events.send(Event::PairEnded {
            link,
            name: from.clone(),
            paired,
        });
    };
    // Only a fired decline counts: a dropped sender leaves the code up.
    let declined = async {
        if declined.await.is_err() {
            std::future::pending::<()>().await;
        }
    };
    tokio::pin!(declined);
    // The run waits for PAIR_FIN on this CoC, or, should it drop while the user types, on a
    // new one that opens with RESUME (`SPEC.md` §6.1). An iPhone's link to a stock
    // BlueZ is cut about 5 s in, well before anyone has typed six digits.
    let id = waiting.resume_id();
    let (resumes_tx, mut resumes) = mpsc::unbounded_channel::<Resumer>();
    shared.runs.lock().unwrap().insert(id, resumes_tx);
    let deadline = tokio::time::Instant::now() + CODE_WAIT;
    let mut waiting = Some(waiting);
    let mut own_open = true;
    // How the run ended, the record that says so, and the resumed CoC it came on (None: this one).
    let (said, last, on) = loop {
        tokio::select! {
            fin = next_record(stream, records, deadline - tokio::time::Instant::now()), if own_open => match fin {
                Ok((kind, body)) => {
                    let finished = waiting.take().expect("waiting until it ends").finish(kind, &body);
                    let (said, record) = finish(shared, events, &from, &ended, finished).await;
                    break (said, record, None);
                }
                Err(e) if e == TIMED_OUT => break (Err(format!("pairing with {from:?}: {e}")), Vec::new(), None),
                Err(e) => {
                    own_open = false;
                    eprintln!("bledropd: v3 channel {link}: pairing with {from:?}: {e}; the code stays up for a resume");
                }
            },
            () = tokio::time::sleep_until(deadline), if !own_open => {
                break (Err(format!("pairing with {from:?}: the code ran out")), Vec::new(), None);
            }
            () = &mut declined => {
                // Cancel on the code card: the sender hears "declined", not a dropped channel,
                // here or on the CoC it resumes on.
                let record = waiting.take().expect("waiting until it ends").decline().unwrap_or_default();
                shared.declines.record(peer, &from);
                ended(false);
                break (Err(format!("pairing with {from:?}: declined")), record, None);
            }
            Some(resumer) = resumes.recv() => {
                // Its PAIR_FIN was read before it came here, so a CoC that stalls holds up nothing.
                let run = waiting.take().expect("waiting until it ends");
                let (kind, body) = (resumer.fin.0, resumer.fin.1.clone());
                match run.resume_finish(kind, &body) {
                    Ok(finished) => {
                        eprintln!("bledropd: v3 channel {link}: pairing resumed on channel {}", resumer.link);
                        let (said, record) = finish(shared, events, &from, &ended, finished).await;
                        break (said, record, Some(resumer));
                    }
                    Err(run) => {
                        // Not this run's PAIR_FIN: whoever sent it lacks the keys and spent
                        // no guess. The run waits on.
                        waiting = Some(run);
                        answer(resumer, &v3::no_run_record(), format!("RESUME for channel {link}'s pairing without its PAIR_FIN"));
                    }
                }
            }
        }
    };
    // How it ended is public before anything is written, so a resume that comes while the
    // answer is under way (or lost) gets the same record.
    if waiting.is_some() {
        ended(false);
    }
    shared.runs.lock().unwrap().remove(&id);
    if !last.is_empty() {
        let mut gone = shared.ended_runs.lock().unwrap();
        let now = tokio::time::Instant::now();
        gone.retain(|_, (_, until)| *until > now);
        gone.insert(id, (last.clone(), deadline));
    }
    let what = match &said {
        Ok(s) => s.clone(),
        Err(e) => e.clone(),
    };
    let refusal = v3::no_run_record();
    let reply = if last.is_empty() { &refusal } else { &last };
    match on {
        Some(resumer) => answer(
            resumer,
            reply,
            format!("resumed channel {link}'s pairing: {what}"),
        ),
        None if own_open && !last.is_empty() => {
            let _ = write(stream, &last).await;
        }
        None => {}
    }
    // Resumes queued behind the end; once closed, later ones go by `ended_runs`.
    resumes.close();
    while let Ok(late) = resumes.try_recv() {
        answer(
            late,
            reply,
            format!("channel {link}'s pairing had ended: {what}"),
        );
    }
    said
}

/// Writes `record` on a resumed CoC, lets it leave, and tells that CoC's task `said`.
fn answer(mut resumer: Resumer, record: &[u8], said: String) {
    let record = record.to_vec();
    tokio::spawn(async move {
        let _ = write(&mut resumer.stream, &record).await;
        let _ = resumer.told.send(said);
        tokio::time::sleep(LINGER).await;
        drop(resumer.stream);
    });
}

/// What PAIR_FIN gave, kept and told: the outcome to log, and the record to answer with.
async fn finish(
    shared: &Shared,
    events: &mpsc::UnboundedSender<Event>,
    from: &str,
    ended: &impl Fn(bool),
    finished: Finished,
) -> (Result<String, String>, Vec<u8>) {
    match finished {
        Finished::Paired(new) => {
            let record = pairs::Pair {
                device_id: new.device_id,
                name: new.name.clone(),
                psk: new.psk,
                created: pairs::now(),
                auto_files: false,
            };
            if let Err(e) = pairs::put(&shared.pairs_path, &record) {
                ended(false);
                return (Err(format!("could not store the pairing: {e}")), Vec::new());
            }
            ended(true);
            if let Some(first) = new.first.clone() {
                queue(
                    events,
                    first,
                    Some((new.name.clone(), new.device_id)),
                    None,
                    None,
                    None,
                )
                .await;
            }
            (
                Ok(format!(
                    "paired with {:?} ({})",
                    new.name,
                    hex::encode(&new.device_id[..4])
                )),
                new.ack.clone(),
            )
        }
        Finished::Failed { why, record } => {
            ended(false);
            // Ok, so the channel lingers and MISMATCH reaches the sender before it closes.
            (Ok(format!("pairing with {from:?} failed: {why}")), record)
        }
    }
}

/// A CoC that opened with RESUME (§6.1): its PAIR_FIN handed to the waiting run, or answered
/// with the record its run ended on, or refused.
async fn resume(
    mut stream: Stream,
    mut records: Records,
    shared: &Shared,
    link: u64,
    id: RunId,
) -> Result<String, String> {
    // RESUME and PAIR_FIN leave the sender together: a CoC slower than this holds up nobody.
    let fin = match next_record(&mut stream, &mut records, RESUME_FIN_WAIT).await {
        Ok(fin) => fin,
        Err(e) => {
            let _ = write(&mut stream, &v3::no_run_record()).await;
            tokio::time::sleep(LINGER).await;
            return Err(format!("RESUME without PAIR_FIN: {e}"));
        }
    };
    let run = shared.runs.lock().unwrap().get(&id).cloned();
    let (told, said) = oneshot::channel();
    let mut resumer = Resumer {
        stream,
        link,
        told,
        fin,
    };
    if let Some(run) = run {
        match run.send(resumer) {
            Ok(()) => {
                return said
                    .await
                    .map_err(|_| "the run ended before it answered".to_string())
            }
            // It ended as this came: what it ended on is in `ended_runs` by now.
            Err(back) => resumer = back.0,
        }
    }
    let gone = {
        let now = tokio::time::Instant::now();
        let mut gone = shared.ended_runs.lock().unwrap();
        gone.retain(|_, (_, until)| *until > now);
        gone.get(&id).map(|(record, _)| record.clone())
    };
    let mut stream = resumer.stream;
    let Some(record) = gone else {
        write(&mut stream, &v3::no_run_record()).await?;
        tokio::time::sleep(LINGER).await;
        return Ok("refused a RESUME for no run".into());
    };
    // The run ended and its answer may never have arrived: the same record again (the
    // PAIR_FIN with it is not opened again).
    write(&mut stream, &record).await?;
    tokio::time::sleep(LINGER).await;
    Ok("answered a RESUME with the record its run ended on".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use bledrop_core::v3::PairStep;
    use tokio::io::AsyncWriteExt;

    fn shared() -> Arc<Shared> {
        Arc::new(Shared {
            device_id: [7; DEVICE_ID_LEN],
            psm: 0x83,
            pairs_path: std::env::temp_dir()
                .join(format!("bledrop-declines-{}.json", std::process::id())),
            open_offers: Default::default(),
            runs: Default::default(),
            ended_runs: Default::default(),
            lan: Default::default(),
            declines: Default::default(),
        })
    }

    /// A pairing request from `from` to a receiver session on a pipe, from `peer`: the step its
    /// challenge read gives, and the events the receiver raised.
    async fn ask_to_pair(
        shared: Arc<Shared>,
        peer: &'static str,
        from: &str,
    ) -> (PairStep, Vec<Event>) {
        let (mut sender, receiver) = tokio::io::duplex(64 * 1024);
        let (tx, mut rx) = mpsc::unbounded_channel();
        let run = {
            let shared = shared.clone();
            tokio::spawn(
                async move { session(Box::new(receiver), &shared, &tx, 1, peer, true).await },
            )
        };
        let mut records = Records::new();
        let (kind, hello) = next_record(&mut sender, &mut records, Duration::from_secs(2))
            .await
            .unwrap();
        let (pairing, msg) =
            v3::pair(&shared.info(), kind, &hello, from, [9; DEVICE_ID_LEN]).unwrap();
        sender.write_all(&msg).await.unwrap();
        let (kind, body) = next_record(&mut sender, &mut records, Duration::from_secs(2))
            .await
            .unwrap();
        let step = pairing.read_challenge(kind, &body);
        drop(sender);
        let _ = tokio::time::timeout(Duration::from_secs(1), run).await;
        let mut events = Vec::new();
        while let Ok(event) = rx.try_recv() {
            events.push(event);
        }
        (step, events)
    }

    #[tokio::test]
    async fn a_peer_declined_three_times_lately_is_declined_with_no_code_shown() {
        let shared = shared();
        for _ in 0..3 {
            shared.declines.record("AA:BB", "Pixel");
        }
        let (step, events) = ask_to_pair(shared.clone(), "AA:BB", "Pixel").await;
        assert!(matches!(step, PairStep::Declined));
        assert!(events.is_empty());

        // Another device, or another name, still gets its code.
        let (step, events) = ask_to_pair(shared, "CC:DD", "Pixel").await;
        assert!(matches!(step, PairStep::Challenge(_)));
        assert!(matches!(events.first(), Some(Event::PairCode { .. })));
    }
}
