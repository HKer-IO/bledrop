//! BlueZ GATT peripheral. Advertising runs only while `want` is true.
//! Pairable is cleared for that stretch and restored afterwards.
//! Connectable is forced on for that stretch and restored afterwards.
//! This adapter leaves Connectable false, and phones cannot open a link while it is.
//! An incoming iPhone link is delivered only while this adapter is also scanning.
//! INFO is served only while the v3 CoC listener is actually up.
//! A desk send borrows the adapter as a central. Everything above stays up while it does.

use std::sync::Arc;
use std::time::Duration;

use bluer::adv::Advertisement;
use bluer::gatt::local::{Application, Characteristic, CharacteristicRead, Service};
use bluer::{Adapter, Session, Uuid};
use futures::{FutureExt, StreamExt};
use tokio::sync::{mpsc, oneshot, watch};
use zbus::proxy;
use zbus::zvariant::{OwnedValue, Value};

use crate::protocol;

// SPEC.md section 2 asks for 100 to 250 ms. Unset, BlueZ advertises every 1.28 s, and a
// phone that misses one packet waits a whole interval before it can connect.
const ADV_INTERVAL_MIN: Duration = Duration::from_millis(100);
const ADV_INTERVAL_MAX: Duration = Duration::from_millis(150);

pub struct Gatt {
    pub name: Vec<u8>,
    pub adv_name: String,
    /// The v3 receiver (`SPEC.md`): INFO and its CoC.
    pub v3: Option<(
        Arc<crate::v3link::Shared>,
        mpsc::UnboundedSender<crate::v3link::Event>,
    )>,
}

/// The adapter while a send uses it. The receiver, when it is up, stays on the same adapter.
pub struct Lease {
    pub adapter: Adapter,
}

/// Where the radio delivers the lease.
pub type Borrow = oneshot::Sender<Lease>;

/// Hand the adapter to a send without waiting for it back, so Receive off, a lock or a
/// pause still take this side off air mid-send. The caller allows one send at a time.
fn share(adapter: &Adapter, borrow: Borrow) {
    let _ = borrow.send(Lease {
        adapter: adapter.clone(),
    });
}

/// The adapter to use: the one `BLEDROP_ADAPTER` names, such as `hci1`, on a machine with
/// more than one, and the system's default otherwise.
pub async fn adapter(session: &Session) -> bluer::Result<Adapter> {
    match std::env::var("BLEDROP_ADAPTER")
        .ok()
        .filter(|name| !name.is_empty())
    {
        Some(name) => session.adapter(&name),
        None => session.default_adapter().await,
    }
}

/// Lend while not advertising. A send needs a powered adapter even with Receive off.
async fn lend_idle(borrow: Borrow) {
    let Ok(session) = Session::new().await else {
        return;
    };
    let Ok(adapter) = adapter(&session).await else {
        return;
    };
    if adapter.is_powered().await.unwrap_or(false) {
        share(&adapter, borrow);
    }
}

pub async fn run(
    mut want: watch::Receiver<bool>,
    gatt: Gatt,
    mut borrows: mpsc::UnboundedReceiver<Borrow>,
) {
    loop {
        tokio::select! {
            changed = want.changed() => if changed.is_err() { break },
            Some(borrow) = borrows.recv() => {
                lend_idle(borrow).await;
                continue;
            }
        }
        if !*want.borrow() {
            continue;
        }
        let session = match Session::new().await {
            Ok(s) => s,
            Err(e) => {
                eprintln!("bledropd: Bluetooth session: {e}");
                sleep_unless(&mut want, 3).await;
                continue;
            }
        };
        let adapter = match adapter(&session).await {
            Ok(a) => a,
            Err(e) => {
                eprintln!("bledropd: no Bluetooth adapter: {e}");
                sleep_unless(&mut want, 3).await;
                continue;
            }
        };
        if hold(&adapter, &gatt, &mut want, &mut borrows)
            .await
            .is_err()
        {
            break;
        }
    }
}

async fn sleep_unless(want: &mut watch::Receiver<bool>, secs: u64) {
    tokio::select! {
        r = want.changed() => { let _ = r; }
        _ = tokio::time::sleep(Duration::from_secs(secs)) => {}
    }
}

async fn hold(
    adapter: &Adapter,
    gatt: &Gatt,
    want: &mut watch::Receiver<bool>,
    borrows: &mut mpsc::UnboundedReceiver<Borrow>,
) -> Result<(), ()> {
    let mut saved_pairable = None;
    let mut saved_connectable = None;
    // Both are set again after bluetoothd restarts: it comes back with its own defaults.
    let mut pairable_off = false;
    let mut connectable_on = false;
    while *want.borrow() {
        let powered = adapter.is_powered().await.unwrap_or(false);
        if !powered {
            eprintln!("bledropd: waiting for a powered Bluetooth adapter");
            sleep_unless(want, 3).await;
            continue;
        }
        if !pairable_off {
            if saved_pairable.is_none() {
                saved_pairable = adapter.is_pairable().await.ok();
            }
            match adapter.set_pairable(false).await {
                Ok(()) => pairable_off = true,
                Err(e) => eprintln!("bledropd: could not clear Pairable: {e}"),
            }
        }
        if !connectable_on {
            let previous = read_connectable(adapter.name()).await;
            match set_connectable(adapter.name(), true).await {
                Ok(()) => {
                    // If the pre-read failed, restore false: this adapter defaults off
                    // and leaving Connectable on is worse than flipping it back off.
                    saved_connectable = previous.or(Some(false));
                    connectable_on = true;
                    eprintln!("bledropd: adapter connectable");
                }
                Err(e) => eprintln!("bledropd: could not set Connectable: {e}"),
            }
        }

        // This adapter delivers an incoming iPhone link only while a scan is
        // running. Stopping that scan drops the link, so it stays up for the
        // whole session. The D-Bus connection is what holds the scan.
        let scan = start_scan(adapter.name()).await;
        if let Err(e) = &scan {
            eprintln!("bledropd: LE scan failed: {e}");
        }

        // INFO only while its channel is up: never publish a PSM that is not served.
        let (info, v3_listener) = match &gatt.v3 {
            Some((shared, events)) => match crate::v3link::spawn(shared.clone(), events.clone()) {
                Ok(guard) => {
                    eprintln!("bledropd: v3 listening on PSM {}", crate::v3link::PSM);
                    // And over the local network, for as long as the CoC (§4.1).
                    let lan = crate::lan::spawn(shared.clone(), events.clone());
                    (Some(shared.clone()), Some((guard, lan)))
                }
                Err(e) => {
                    eprintln!("bledropd: v3 listen error {e}; no INFO");
                    (None, None)
                }
            },
            None => (None, None),
        };
        let service = service(gatt, info);
        let app = Application {
            services: vec![service],
            ..Default::default()
        };
        let served = match adapter.serve_gatt_application(app).await {
            Ok(h) => h,
            Err(e) => {
                eprintln!("bledropd: GATT registration failed: {e}");
                sleep_unless(want, 3).await;
                continue;
            }
        };
        let adv = Advertisement {
            service_uuids: [Uuid::parse_str(protocol::SERVICE_UUID).expect("service uuid")]
                .into_iter()
                .collect(),
            discoverable: Some(true),
            local_name: Some(gatt.adv_name.clone()),
            min_interval: Some(ADV_INTERVAL_MIN),
            max_interval: Some(ADV_INTERVAL_MAX),
            ..Default::default()
        };
        let advertised = match adapter.advertise(adv).await {
            Ok(h) => h,
            Err(e) => {
                drop(served);
                eprintln!("bledropd: advertisement failed: {e}");
                sleep_unless(want, 3).await;
                continue;
            }
        };
        eprintln!("bledropd: registered with BlueZ");
        // Stopped with the rest when this registration ends.
        let _battery_guard = crate::battery_guard::Guard::spawn();
        crate::le_timeout::advise();
        // A bluetoothd that exits takes the advertisement, the GATT application and the scan
        // with it, and a new one knows none of them. Register all of it again then.
        let mut restarted = bluez_restarted().await;
        // Stay up until receive is turned off or the watch sender is dropped. Scan and
        // L2CAP live as long as this. A send shares the adapter: it scans and connects
        // out as a central while this side keeps advertising and serving, so a phone
        // can still reach this desk during a send or while its picker waits.
        loop {
            tokio::select! {
                changed = want.changed() => {
                    if changed.is_err() {
                        drop(advertised);
                        drop(served);
                        restore(adapter, saved_pairable, saved_connectable).await;
                        return Err(());
                    }
                    break;
                }
                Some(borrow) = borrows.recv() => share(adapter, borrow),
                () = &mut restarted => {
                    eprintln!("bledropd: bluetoothd restarted; registering again");
                    pairable_off = false;
                    connectable_on = false;
                    break;
                }
            }
        }
        drop(scan);
        drop(v3_listener);
        drop(advertised);
        drop(served);
        if !*want.borrow() {
            break;
        }
    }
    restore(adapter, saved_pairable, saved_connectable).await;
    Ok(())
}

/// Resolves when `org.bluez` changes owner: bluetoothd exited or a new one started. Never
/// resolves when the bus cannot be watched.
async fn bluez_restarted() -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>> {
    let changes = async {
        let conn = zbus::Connection::system().await.ok()?;
        let dbus = zbus::fdo::DBusProxy::new(&conn).await.ok()?;
        let changes = dbus
            .receive_name_owner_changed_with_args(&[(0, "org.bluez")])
            .await
            .ok()?;
        Some((conn, changes))
    }
    .await;
    match changes {
        Some((conn, mut changes)) => Box::pin(async move {
            let _conn = conn;
            changes.next().await;
        }),
        None => {
            eprintln!(
                "bledropd: cannot watch bluetoothd; a restart needs Receive turned off and on"
            );
            Box::pin(std::future::pending())
        }
    }
}

async fn restore(adapter: &Adapter, pairable: Option<bool>, connectable: Option<bool>) {
    if let Some(value) = pairable {
        if let Err(e) = adapter.set_pairable(value).await {
            eprintln!("bledropd: could not restore Pairable: {e}");
        }
    }
    if let Some(value) = connectable {
        if let Err(e) = set_connectable(adapter.name(), value).await {
            eprintln!("bledropd: could not restore Connectable: {e}");
        }
    }
}

/// Start an LE scan. The returned connection is what holds it.
async fn start_scan(adapter: &str) -> Result<zbus::Connection, String> {
    let conn = zbus::Connection::system()
        .await
        .map_err(|e| e.to_string())?;
    let path = format!("/org/bluez/{adapter}");
    let proxy = AdapterScanProxy::builder(&conn)
        .path(path)
        .map_err(|e| e.to_string())?
        .build()
        .await
        .map_err(|e| e.to_string())?;
    let mut filter = std::collections::HashMap::new();
    filter.insert("Transport", Value::from("le"));
    proxy
        .set_discovery_filter(filter)
        .await
        .map_err(|e| e.to_string())?;
    proxy.start_discovery().await.map_err(|e| e.to_string())?;
    eprintln!("bledropd: LE scan on");
    Ok(conn)
}

#[proxy(interface = "org.bluez.Adapter1", default_service = "org.bluez")]
trait AdapterScan {
    fn set_discovery_filter(
        &self,
        filter: std::collections::HashMap<&str, Value<'_>>,
    ) -> zbus::Result<()>;
    fn start_discovery(&self) -> zbus::Result<()>;
}

#[proxy(
    interface = "org.freedesktop.DBus.Properties",
    default_service = "org.bluez"
)]
trait AdapterProperties {
    fn get(&self, interface_name: &str, property_name: &str) -> zbus::Result<OwnedValue>;
    fn set(&self, interface_name: &str, property_name: &str, value: &Value<'_>)
        -> zbus::Result<()>;
}

async fn adapter_properties(name: &str) -> zbus::Result<AdapterPropertiesProxy<'static>> {
    let conn = zbus::Connection::system().await?;
    AdapterPropertiesProxy::builder(&conn)
        .path(format!("/org/bluez/{name}"))?
        .build()
        .await
}

async fn read_connectable(name: &str) -> Option<bool> {
    let proxy = adapter_properties(name).await.ok()?;
    let value = proxy.get("org.bluez.Adapter1", "Connectable").await.ok()?;
    bool::try_from(value).ok()
}

async fn set_connectable(name: &str, on: bool) -> Result<(), String> {
    let proxy = adapter_properties(name).await.map_err(|e| e.to_string())?;
    proxy
        .set("org.bluez.Adapter1", "Connectable", &Value::from(on))
        .await
        .map_err(|e| e.to_string())
}

/// NAME and INFO (`SPEC.md` §3): all a v3 sender reads.
fn service(gatt: &Gatt, info: Option<Arc<crate::v3link::Shared>>) -> Service {
    let mut characteristics = vec![read_char(protocol::NAME_UUID, "name", gatt.name.clone())];
    if let Some(shared) = info {
        characteristics.push(info_char(shared));
    }
    Service {
        uuid: Uuid::parse_str(protocol::SERVICE_UUID).expect("service uuid"),
        primary: true,
        characteristics,
        ..Default::default()
    }
}

/// INFO, made for each read: its `lan` block carries a token for the peer reading (§3).
fn info_char(shared: Arc<crate::v3link::Shared>) -> Characteristic {
    Characteristic {
        uuid: Uuid::parse_str(crate::v3link::INFO_UUID).expect("uuid"),
        read: Some(CharacteristicRead {
            read: true,
            fun: Box::new(move |req| {
                let shared = shared.clone();
                async move {
                    let peer = req.device_address.to_string();
                    if req.offset == 0 {
                        eprintln!("bledropd: gatt read info from {peer}");
                    }
                    Ok(slice_value(&shared.info_value(&peer), req.offset))
                }
                .boxed()
            }),
            ..Default::default()
        }),
        ..Default::default()
    }
}

fn read_char(uuid: &str, label: &'static str, value: Vec<u8>) -> Characteristic {
    Characteristic {
        uuid: Uuid::parse_str(uuid).expect("uuid"),
        read: Some(CharacteristicRead {
            read: true,
            fun: Box::new(move |req| {
                let value = value.clone();
                async move {
                    eprintln!("bledropd: gatt read {label} from {}", req.device_address);
                    Ok(slice_value(&value, req.offset))
                }
                .boxed()
            }),
            ..Default::default()
        }),
        ..Default::default()
    }
}

fn slice_value(value: &[u8], offset: u16) -> Vec<u8> {
    let off = offset as usize;
    if off >= value.len() {
        Vec::new()
    } else {
        value[off..].to_vec()
    }
}
