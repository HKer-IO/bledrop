//! Says whether bluetoothd's LE supervision timeout is long enough to reach a Mac.
//!
//! The supervision timeout is how long a link may go without a packet before either side calls
//! it dead. BlueZ's default is 420 ms (`[LE] ConnectionSupervisionTimeout`, in 10 ms units,
//! default 42). A MacBook shares its radio with Wi-Fi and its own Bluetooth scans, and in
//! akyl's trace (btmon and the Mac's bluetoothd, 2026-12-26) it missed that many events on
//! links akyl opened: both sides logged a connection timeout mid-GATT, and sends to the Mac
//! failed or took 30-40 s for minutes at a time, while iPhone -> Mac went in 1 s. With 4 s,
//! inside the 2-6 s Apple's accessory guidelines ask for, six of six sends went in 2.5-4 s
//! (paired) and 13.6-15.3 s (with no pairs), with no link timeout.
//!
//! Since every receiver listens on the local network, a send on a shared network needs
//! Bluetooth for at most one GATT read, and none to a paired receiver reached there before:
//! on BlueZ's default, akyl sent to the Mac five of five, the iPhone (in front) three of
//! three, and the iPad and Seeker over the CoC (2026-12-26). The setting still helps where
//! the session runs over Bluetooth, with no shared network.
//!
//! The setting is bluetoothd's and needs root, so bledropd only reads it and says how to set
//! it. It applies to links bluetoothd and the kernel open: the GATT reads and the CoC both.
//! What it reads is `main.conf`, not the kernel: the kernel keeps the last value bluetoothd
//! gave it through a restart, so a line emptied out leaves the old value until it is set to
//! 42 or the machine restarts.

/// bluetoothd's own configuration, as in `battery_guard`.
const MAIN_CONF: &str = "/etc/bluetooth/main.conf";

/// BlueZ's default, in ms, when `main.conf` leaves it unset.
const BLUEZ_DEFAULT_MS: u32 = 420;

/// Below this a Mac's link drops in akyl's trace; Apple asks for at least 2 s.
const ENOUGH_MS: u32 = 2000;

/// Logs the timeout in use, and how to raise it when it is short.
pub fn advise() {
    let ms = std::fs::read_to_string(MAIN_CONF)
        .ok()
        .and_then(|c| supervision_timeout_ms(&c))
        .unwrap_or(BLUEZ_DEFAULT_MS);
    if ms >= ENOUGH_MS {
        eprintln!("bledropd: LE supervision timeout {ms} ms");
    } else {
        eprintln!(
            "bledropd: LE supervision timeout {ms} ms: fine on a network shared with the receiver; \
             with none, links to a busy Mac can drop (README: Sending to a Mac)"
        );
    }
}

/// `[LE] ConnectionSupervisionTimeout` from `main.conf`, in ms. None when it is unset or not a
/// number, which leaves BlueZ's default. The last one wins, as in GLib.
fn supervision_timeout_ms(conf: &str) -> Option<u32> {
    let mut section = "";
    let mut found = None;
    for line in conf.lines().map(str::trim) {
        if line.starts_with('#') || line.is_empty() {
            continue;
        }
        if let Some(name) = line.strip_prefix('[').and_then(|l| l.strip_suffix(']')) {
            section = name;
            continue;
        }
        if section != "LE" {
            continue;
        }
        if let Some((key, value)) = line.split_once('=') {
            if key.trim() == "ConnectionSupervisionTimeout" {
                found = value.trim().parse::<u32>().ok().map(|units| units * 10);
            }
        }
    }
    found
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_the_le_timeout_in_ms() {
        let conf = "[General]\nName = akyl\n\n[LE]\n#MinConnectionInterval=\nConnectionSupervisionTimeout=400\n";
        assert_eq!(supervision_timeout_ms(conf), Some(4000));
    }

    #[test]
    fn unset_commented_elsewhere_or_bad_leaves_the_default() {
        assert_eq!(
            supervision_timeout_ms("[LE]\n#ConnectionSupervisionTimeout=\n"),
            None
        );
        assert_eq!(
            supervision_timeout_ms("[BREDR]\nConnectionSupervisionTimeout=400\n"),
            None
        );
        assert_eq!(
            supervision_timeout_ms("[LE]\nConnectionSupervisionTimeout=four\n"),
            None
        );
    }
}
