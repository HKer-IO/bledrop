//! Keeps bluetoothd's battery read from stalling a phone's GATT reads.
//!
//! BlueZ's battery plugin reads a connecting device's Battery Level as soon as it knows where
//! it is. An iPhone answers that only over an encrypted link, so bluetoothd asks it to pair.
//! While it does, the kernel refuses bluetoothd's ATT writes, and the answer to whatever the
//! phone had asked at that moment is lost (`bt_att_chan_write() write failed: Transport
//! endpoint is not connected` in its debug log). The phone waits on that answer, its GATT
//! reads stall, and bluetoothd hangs up two seconds later because the pairing failed.
//!
//! bluetoothd keeps a device's GATT database while the device object lives, so on every
//! connection after the first the read goes out half a second in, while the phone is still
//! reading. Removing an unpaired device with a Battery Service once it disconnects throws that
//! database away: on its next connection bluetoothd discovers the phone's services first, and
//! the read comes about 2.5 s in, after the phone's reads. Measured on akyl (BlueZ 5.88):
//! first sends from an iPhone 12 of 12, against about 3 in 4 without it.
//!
//! No call a user may make stops the read itself: `Device1.DisconnectProfile` only reaches
//! profiles that connect, which the battery plugin does not, and the admin policy plugin that
//! could refuse it needs root. Paired devices are never removed: they are the user's own
//! keyboards and mice, and a phone sending to bledrop never pairs (SPEC section 1).
//!
//! Removing only moves the read later, and a link a phone holds open (v3 pairing, files over
//! the CoC) is still cut about 5 s in. What stops it is `[GATT] Client = false` in bluetoothd's
//! `main.conf` (root): bluetoothd then reads no services of a device that connected to it, while
//! links it opens itself, to keyboards and headphones, keep their battery level. With that set,
//! there is nothing to guard, and bledropd says so; without it, bledropd says how once.

use std::collections::HashMap;

use futures::StreamExt;
use zbus::zvariant::{OwnedObjectPath, OwnedValue};
use zbus::{Connection, MatchRule, MessageStream};

const BATTERY_SERVICE: &str = "0000180f-0000-1000-8000-00805f9b34fb";

/// Watches disconnections while it lives. Held for as long as bledropd is registered.
pub struct Guard(tokio::task::JoinHandle<()>);

impl Guard {
    pub fn spawn() -> Self {
        Guard(tokio::spawn(async {
            match std::fs::read_to_string(MAIN_CONF) {
                Ok(conf) if gatt_client_off(&conf) => {
                    eprintln!("bledropd: bluetoothd reads no services of phones that connect ([GATT] Client = false): no battery read to guard");
                }
                _ => {
                    eprintln!(
                        "bledropd: bluetoothd reads a connecting phone's battery and cuts its link a few seconds in; \
                         set [GATT] Client = false in {MAIN_CONF} to stop it (README: iPhones and BlueZ's battery plugin)"
                    );
                    run().await
                }
            }
        }))
    }
}

/// bluetoothd's own configuration: `ConfigurationDirectory=bluetooth` in its unit.
const MAIN_CONF: &str = "/etc/bluetooth/main.conf";

/// Whether `main.conf` turns bluetoothd's GATT client off for links others open (`[GATT]
/// Client`, read as GLib reads a boolean: `false` or `0`; anything else leaves it on).
fn gatt_client_off(conf: &str) -> bool {
    let mut section = "";
    let mut off = false;
    for line in conf.lines().map(str::trim) {
        if line.starts_with('#') || line.is_empty() {
            continue;
        }
        if let Some(name) = line.strip_prefix('[').and_then(|l| l.strip_suffix(']')) {
            section = name;
            continue;
        }
        if section != "GATT" {
            continue;
        }
        if let Some((key, value)) = line.split_once('=') {
            if key.trim() == "Client" {
                // The last one wins, as in GLib.
                off = matches!(value.trim(), "false" | "0");
            }
        }
    }
    off
}

impl Drop for Guard {
    fn drop(&mut self) {
        self.0.abort();
    }
}

async fn run() {
    if let Err(e) = watch().await {
        eprintln!("bledropd: battery guard stopped: {e}");
    }
}

async fn watch() -> zbus::Result<()> {
    let conn = Connection::system().await?;
    let changed = MatchRule::builder()
        .msg_type(zbus::message::Type::Signal)
        .sender("org.bluez")?
        .interface("org.freedesktop.DBus.Properties")?
        .member("PropertiesChanged")?
        .arg(0, "org.bluez.Device1")?
        .build();
    let mut signals = MessageStream::for_match_rule(changed, &conn, None).await?;
    while let Some(msg) = signals.next().await {
        let Ok(msg) = msg else { continue };
        let Some(path) = msg
            .header()
            .path()
            .map(|p| OwnedObjectPath::from(p.to_owned()))
        else {
            continue;
        };
        let Ok((_, props, _)) = msg
            .body()
            .deserialize::<(String, HashMap<String, OwnedValue>, Vec<String>)>()
        else {
            continue;
        };
        let disconnected =
            props.get("Connected").and_then(|v| bool::try_from(v).ok()) == Some(false);
        if disconnected {
            tokio::spawn(forget(conn.clone(), path));
        }
    }
    Ok(())
}

/// Removes an unpaired device that has a Battery Service from BlueZ, and with it the GATT
/// database bluetoothd keeps for it. Its next connection then starts with no battery read
/// queued: bluetoothd discovers the device's services first.
async fn forget(conn: Connection, path: OwnedObjectPath) {
    if paired(&conn, &path).await != Some(false) || !has_battery(&conn, &path).await {
        return;
    }
    // Removing a connected device disconnects it: the phone may already be back.
    if connected(&conn, &path).await != Some(false) {
        return;
    }
    let Some((adapter, _)) = path.as_str().rsplit_once('/') else {
        return;
    };
    let Ok(adapter) = zbus::zvariant::ObjectPath::try_from(adapter) else {
        return;
    };
    match conn
        .call_method(
            Some("org.bluez"),
            &adapter,
            Some("org.bluez.Adapter1"),
            "RemoveDevice",
            &(&path,),
        )
        .await
    {
        Ok(_) => eprintln!(
            "bledropd: forgot {} so bluetoothd does not read its battery on the next connection",
            path.as_str().rsplit('/').next().unwrap_or("")
        ),
        Err(e) => eprintln!("bledropd: could not forget {}: {e}", path.as_str()),
    }
}

async fn has_battery(conn: &Connection, path: &OwnedObjectPath) -> bool {
    let Ok(reply) = conn
        .call_method(
            Some("org.bluez"),
            path,
            Some("org.freedesktop.DBus.Properties"),
            "Get",
            &("org.bluez.Device1", "UUIDs"),
        )
        .await
    else {
        return false;
    };
    let Ok(value) = reply.body().deserialize::<OwnedValue>() else {
        return false;
    };
    let Ok(uuids) = Vec::<String>::try_from(value) else {
        return false;
    };
    uuids
        .iter()
        .any(|u| u.eq_ignore_ascii_case(BATTERY_SERVICE))
}

async fn connected(conn: &Connection, path: &OwnedObjectPath) -> Option<bool> {
    let reply = conn
        .call_method(
            Some("org.bluez"),
            path,
            Some("org.freedesktop.DBus.Properties"),
            "Get",
            &("org.bluez.Device1", "Connected"),
        )
        .await
        .ok()?;
    let value: OwnedValue = reply.body().deserialize().ok()?;
    bool::try_from(&value).ok()
}

/// Whether BlueZ has the device as Paired or Bonded. None when that cannot be read.
async fn paired(conn: &Connection, path: &OwnedObjectPath) -> Option<bool> {
    let mut any = false;
    for name in ["Paired", "Bonded"] {
        let reply = conn
            .call_method(
                Some("org.bluez"),
                path,
                Some("org.freedesktop.DBus.Properties"),
                "Get",
                &("org.bluez.Device1", name),
            )
            .await
            .ok()?;
        let value: OwnedValue = reply.body().deserialize().ok()?;
        any |= bool::try_from(&value).ok()?;
    }
    Some(any)
}

#[cfg(test)]
mod tests {
    use super::gatt_client_off;

    #[test]
    fn only_client_false_in_the_gatt_section_turns_the_client_off() {
        assert!(!gatt_client_off(""));
        assert!(!gatt_client_off("[GATT]\n#Client = false\n"));
        assert!(!gatt_client_off("[General]\nClient = false\n[GATT]\n"));
        assert!(!gatt_client_off("[GATT]\nClient = true\n"));
        assert!(gatt_client_off(
            "[General]\nName = akyl\n[GATT]\n#Client = true\nClient = false\n[Policy]\n"
        ));
        assert!(gatt_client_off("[GATT]\nClient=0\n"));
        assert!(!gatt_client_off("[GATT]\nClient = false\nClient = true\n"));
    }
}
