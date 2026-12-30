//! Sidepass for Windows: a v3 receiver (`SPEC.md`). Windows can advertise and serve
//! GATT but has no LE CoC, so Bluetooth only finds it (INFO with `psm` 0 and a `lan` block)
//! and every session runs over the local network (§4.1), on networks Windows calls Private.
//!
//! The sessions, pairing and the TCP listener are `bledrop_host::v3recv` and
//! `bledrop_host::lan`, shared with Linux. This crate brings the GATT service, the address
//! scan, and the prompts.

#[cfg(not(windows))]
fn main() {
    eprintln!(
        "sidepass: this is the Windows receiver; build it with --target x86_64-pc-windows-gnu"
    );
    std::process::exit(1);
}

#[cfg(windows)]
mod gatt;
#[cfg(windows)]
mod net;
#[cfg(windows)]
mod ui;

#[cfg(windows)]
#[tokio::main]
async fn main() {
    if let Err(e) = run().await {
        eprintln!("sidepass: {e}");
        ui::tell("Sidepass", &format!("Sidepass could not start: {e}"));
        std::process::exit(1);
    }
}

#[cfg(windows)]
async fn run() -> Result<(), String> {
    use std::sync::Arc;

    use bledrop_host::{identity, lan, pairs, v3recv};

    let args: Vec<String> = std::env::args().collect();
    let flag = |name: &str| {
        args.iter()
            .position(|a| a == name)
            .and_then(|i| args.get(i + 1))
            .cloned()
    };
    let dir = identity::config_dir(flag("--config").as_deref().map(std::path::Path::new));
    std::fs::create_dir_all(&dir).map_err(|e| format!("cannot create {}: {e}", dir.display()))?;
    identity::drop_old_keys(&dir);
    let name = flag("--name")
        .or_else(|| std::env::var("COMPUTERNAME").ok())
        .unwrap_or_else(|| "Windows PC".into());
    let id = identity::named(&name);
    let shared = Arc::new(v3recv::Shared {
        device_id: pairs::device_id(&dir.join("device_id"))?,
        psm: 0,
        pairs_path: dir.join("pairs.json"),
        open_offers: Default::default(),
        runs: Default::default(),
        ended_runs: Default::default(),
        lan: Default::default(),
        declines: Default::default(),
    });
    eprintln!(
        "sidepass: receiving as {} (id {})",
        id.name,
        hex::encode(&shared.device_id[..4])
    );

    let (events_tx, mut events) = tokio::sync::mpsc::unbounded_channel();
    let _lan = lan::spawn(shared.clone(), events_tx.clone(), net::private_addresses);
    let values = gatt::Values {
        name: id.name_bytes.clone(),
    };
    {
        let shared = shared.clone();
        std::thread::Builder::new()
            .name("sidepass-gatt".into())
            .spawn(move || gatt::serve(values, shared))
            .map_err(|e| e.to_string())?;
    }

    let pairs_path = shared.pairs_path.clone();
    let mut pair_cards: std::collections::HashMap<u64, ui::PairCard> = Default::default();
    while let Some(event) = events.recv().await {
        match event {
            v3recv::Event::Message {
                payload,
                paired,
                bulk_key,
                coc,
                queued,
                declined,
            } => {
                // Queued once a prompt will show it: the ACK says so to the sender.
                let _ = queued.send(());
                ui::message(payload, paired, bulk_key, coc, declined, pairs_path.clone());
            }
            v3recv::Event::PairCode {
                link,
                from,
                code,
                decline,
            } => {
                pair_cards.insert(link, ui::PairCard::show(link, &from, &code, decline));
            }
            v3recv::Event::PairEnded { link, name, paired } => {
                eprintln!(
                    "sidepass: pairing with {name:?} {}",
                    if paired { "done" } else { "failed" }
                );
                if let Some(card) = pair_cards.remove(&link) {
                    card.end(&name, paired);
                }
            }
        }
    }
    Ok(())
}
