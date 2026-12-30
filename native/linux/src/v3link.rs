//! The v3 receiver's CoC (SPEC.md §4): its own PSM beside the v1/v2 one. The
//! sessions themselves are `bledrop_host::v3recv`, shared with the Windows app.

use std::sync::Arc;

pub use bledrop_host::v3recv::*;
use tokio::sync::mpsc;

use crate::l2cap::{self, ListenGuard};

/// The v3 CoC PSM: the next unprivileged LE PSM after the v1/v2 one.
pub const PSM: u16 = 0x83;

/// Listens on [`PSM`]. Dropping the guard stops it.
pub fn spawn(
    shared: Arc<Shared>,
    events: mpsc::UnboundedSender<Event>,
) -> Result<ListenGuard, String> {
    let next = std::sync::atomic::AtomicU64::new(1);
    l2cap::spawn_accept(PSM, move |stream, peer| {
        let link = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        eprintln!("bledropd: v3 channel {link} from {peer}");
        let (shared, events) = (shared.clone(), events.clone());
        tokio::spawn(async move {
            match session(
                Box::new(stream),
                &shared,
                &events,
                link,
                &peer.to_string(),
                true,
            )
            .await
            {
                Ok(what) => eprintln!("bledropd: v3 channel {link}: {what}"),
                Err(e) => eprintln!("bledropd: v3 channel {link} ended: {e}"),
            }
        });
    })
}
