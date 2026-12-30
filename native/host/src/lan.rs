//! v3 over the local network (`SPEC.md` §4.1): a TCP listener on this machine's
//! private addresses, the tokens INFO gives out over GATT, and the slots that keep strangers
//! on the network from crowding out a sender in radio range.

use std::collections::HashMap;
use std::net::{IpAddr, SocketAddr};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bledrop_core::lan_gate::{LanGate, Slot, PREAMBLE_WAIT};
use bledrop_core::v3::{Lan, PREAMBLE_LEN};
use tokio::io::AsyncReadExt;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, oneshot};

use crate::v3recv::{Event, Shared};

/// How often the addresses are looked at again, for a DHCP lease or a network change.
const RESCAN: Duration = Duration::from_secs(30);

/// The listener's port and addresses while it is up, and who it lets in: the core's
/// [`LanGate`], the same policy every receiver uses.
#[derive(Default)]
pub struct LanState {
    gate: LanGate,
    /// The port last listened on, tried first again so kept INFO stays right.
    last_port: Mutex<u16>,
}

impl LanState {
    /// INFO's `lan` block for a read from `peer`, with its token; None while not listening.
    pub fn block_for(&self, peer: &str) -> Option<Lan> {
        self.gate.block_for(peer)
    }
}

/// Stops the listener when dropped, and takes LAN out of INFO.
pub struct LanGuard {
    task: tokio::task::JoinHandle<()>,
    shared: Arc<Shared>,
}

impl Drop for LanGuard {
    fn drop(&mut self) {
        self.task.abort();
        self.shared.lan.gate.stopped();
    }
}

/// Listens while the guard lives, following this machine's addresses as they change.
/// `addresses` lists this machine's private addresses and their prefixes, best first: the
/// platform's own (Linux: getifaddrs; Windows: adapters on a Private network).
pub fn spawn(
    shared: Arc<Shared>,
    events: mpsc::UnboundedSender<Event>,
    addresses: fn() -> Vec<(IpAddr, u8)>,
) -> LanGuard {
    let task = tokio::spawn(run(shared.clone(), events, addresses));
    LanGuard { task, shared }
}

async fn run(
    shared: Arc<Shared>,
    events: mpsc::UnboundedSender<Event>,
    addresses: fn() -> Vec<(IpAddr, u8)>,
) {
    let slots = Arc::new(Cancels::default());
    loop {
        let nets = addresses();
        // The port last used first, so INFO a sender kept stays right; any other if taken.
        // Kept across restarts too (beside the pair records), so a sender's kept INFO stays right.
        let port_file = shared.pairs_path.with_file_name("lan_port");
        let mut port = *shared.lan.last_port.lock().unwrap();
        if port == 0 {
            port = std::fs::read_to_string(&port_file)
                .ok()
                .and_then(|s| s.trim().parse().ok())
                .unwrap_or(0);
        }
        let mut listeners = Vec::new();
        for (ip, _) in &nets {
            // One port on every address: the first bind picks it, the rest follow it.
            let mut bound = TcpListener::bind(SocketAddr::new(*ip, port)).await;
            if bound.is_err() && listeners.is_empty() && port != 0 {
                bound = TcpListener::bind(SocketAddr::new(*ip, 0)).await;
            }
            match bound {
                Ok(l) => {
                    port = l.local_addr().map(|a| a.port()).unwrap_or(port);
                    listeners.push(l);
                }
                Err(e) => eprintln!("bledropd: v3 tcp: cannot listen on {ip}:{port}: {e}"),
            }
        }
        let listening: Vec<(IpAddr, u8)> = nets
            .iter()
            .filter(|(ip, _)| {
                listeners
                    .iter()
                    .any(|l| l.local_addr().is_ok_and(|a| a.ip() == *ip))
            })
            .cloned()
            .collect();
        shared.lan.gate.listening(port, listening.clone());
        if !listening.is_empty() {
            let mut last = shared.lan.last_port.lock().unwrap();
            if *last != port {
                let _ = std::fs::write(&port_file, port.to_string());
            }
            *last = port;
        }
        if listening.is_empty() {
            eprintln!("bledropd: v3 tcp: no private address to listen on; Bluetooth only");
        } else {
            let shown: Vec<String> = listening.iter().map(|(ip, _)| ip.to_string()).collect();
            eprintln!(
                "bledropd: v3 tcp listening on port {port} at {}",
                shown.join(", ")
            );
        }
        // Owned here: when this task is aborted (the guard dropped) the set goes with it, and
        // aborts every listener and session it holds.
        let mut accepting = tokio::task::JoinSet::new();
        for l in listeners {
            accepting.spawn(accept(l, shared.clone(), events.clone(), slots.clone()));
        }
        // Look again later; rebind only when the addresses changed.
        loop {
            tokio::time::sleep(RESCAN).await;
            if addresses() != nets {
                break;
            }
        }
        // Wait for the old listeners to be gone before binding their port again.
        accepting.shutdown().await;
        eprintln!("bledropd: v3 tcp: addresses changed; listening again");
    }
}

async fn accept(
    listener: TcpListener,
    shared: Arc<Shared>,
    events: mpsc::UnboundedSender<Event>,
    slots: Arc<Cancels>,
) {
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
    // Sessions live in this set, so they end with the listener.
    let mut sessions = tokio::task::JoinSet::new();
    loop {
        while sessions.try_join_next().is_some() {}
        let (stream, from) = match listener.accept().await {
            Ok(accepted) => accepted,
            Err(e) => {
                // Out of descriptors, say: wait rather than spin.
                eprintln!("bledropd: v3 tcp: accept: {e}");
                tokio::time::sleep(Duration::from_millis(500)).await;
                continue;
            }
        };
        let Some(ticket) = shared.lan.gate.arrive(from.ip()) else {
            eprintln!("bledropd: v3 tcp: refused {from}: not on a local subnet, or too many owe a preamble");
            continue;
        };
        let link = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let (shared, events, slots) = (shared.clone(), events.clone(), slots.clone());
        sessions.spawn(async move {
            let _ = stream.set_nodelay(true);
            let Some((stream, bytes)) = preamble(stream).await else {
                shared.lan.gate.gone(ticket);
                return;
            };
            let Some(admitted) = shared.lan.gate.admit(ticket, &bytes) else {
                eprintln!("bledropd: v3 tcp {link} from {from}: no slot, or no preamble");
                return;
            };
            let (id, near) = (admitted.slot, admitted.near);
            if let Some(old) = admitted.evict {
                slots.cancel(old);
            }
            let mut cancelled = slots.hold(id);
            eprintln!("bledropd: v3 tcp {link} from {from} ({})", if near { "token" } else { "no token: paired only" });
            let peer = from.ip().to_string();
            let said = tokio::select! {
                said = crate::v3recv::session(Box::new(stream), &shared, &events, link, &peer, near) => Some(said),
                _ = &mut cancelled => None,
            };
            slots.forget(id);
            shared.lan.gate.free(id);
            match said {
                Some(Ok(what)) => eprintln!("bledropd: v3 tcp {link}: {what}"),
                Some(Err(e)) => eprintln!("bledropd: v3 tcp {link} ended: {e}"),
                None => eprintln!("bledropd: v3 tcp {link}: closed for a sender with a token"),
            }
        });
    }
}

/// The preamble's bytes, within [`PREAMBLE_WAIT`]; the gate reads them.
async fn preamble(mut stream: TcpStream) -> Option<(TcpStream, [u8; PREAMBLE_LEN])> {
    let mut buf = [0u8; PREAMBLE_LEN];
    tokio::time::timeout(PREAMBLE_WAIT, stream.read_exact(&mut buf))
        .await
        .ok()?
        .ok()?;
    Some((stream, buf))
}

/// How to close each session the gate let in, when it evicts one for a sender with a token.
#[derive(Default)]
struct Cancels {
    held: Mutex<HashMap<Slot, oneshot::Sender<()>>>,
}

impl Cancels {
    fn hold(&self, slot: Slot) -> oneshot::Receiver<()> {
        let (cancel, cancelled) = oneshot::channel();
        self.held.lock().unwrap().insert(slot, cancel);
        cancelled
    }

    fn cancel(&self, slot: Slot) {
        if let Some(cancel) = self.held.lock().unwrap().remove(&slot) {
            let _ = cancel.send(());
        }
    }

    fn forget(&self, slot: Slot) {
        self.held.lock().unwrap().remove(&slot);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_block_while_not_listening_and_one_per_reader_after() {
        let lan = LanState::default();
        assert!(lan.block_for("AA").is_none());
        lan.gate
            .listening(4000, vec![("192.168.1.27".parse().unwrap(), 24)]);
        let a = lan.block_for("AA").unwrap();
        assert_eq!(lan.block_for("AA").unwrap().token, a.token);
        assert_ne!(lan.block_for("BB").unwrap().token, a.token);
    }
}
