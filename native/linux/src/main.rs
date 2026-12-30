//! Linux desktop receiver. One process per user session: BlueZ peripheral,
//! status menu, and desktop notifications. Text, URL, version 0x02 secrets,
//! L2CAP BD02 envelopes, and transfer Accept over HTTP. Outbound send covers
//! clipboard secrets, file transfers, and scripted classical text on the same radio.

mod att;
mod battery_guard;
mod code;
mod l2cap;
mod lan;
mod le_timeout;
mod progress;
mod radio;
mod seen;
mod send;
mod transfer;
mod v3link;

use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use futures::StreamExt;
use tokio::sync::{mpsc, oneshot, watch};
use zbus::proxy;
use zbus::zvariant::OwnedObjectPath;

use bledrop_core::protocol;
use bledrop_host::{identity, prompt, strings, write_private};

use crate::identity::Identity;
use crate::prompt::PromptView;

const BUS_NAME: &str = "org.bledrop.Receiver1";
const BUS_PATH: &str = "/org/bledrop/Receiver1";
const PAUSE_SECS: u32 = 15 * 60;

/// The first gate that keeps the receiver from advertising, in this order.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Mode {
    Off,
    Paused,
    Locked,
    Away,
    NoPrompt,
    Advertising,
}

impl Mode {
    fn headline(self, name: &str) -> String {
        let why = match self {
            Mode::Advertising => return tr_with("tray.receivingAs", &[("name", name)]),
            Mode::Off => "tray.off",
            Mode::Paused => "tray.paused",
            Mode::Locked => "tray.locked",
            Mode::Away => "tray.away",
            Mode::NoPrompt => "tray.noPrompt",
        };
        format!("{name} · {}", tr(why))
    }
}

struct State {
    receive: bool,
    login: bool,
    session_active: bool,
    locked: bool,
    can_prompt: bool,
    pause_until: Option<Instant>,
    pause_gen: u64,
    name: String,
    fingerprint: String,
    /// The step a desk send is on. The radio is lent out meanwhile.
    sending: Option<String>,
}

impl State {
    fn paused(&self) -> bool {
        self.pause_until.is_some_and(|t| Instant::now() < t)
    }

    fn mode(&self) -> Mode {
        if !self.receive {
            Mode::Off
        } else if self.paused() {
            Mode::Paused
        } else if self.locked {
            Mode::Locked
        } else if !self.session_active {
            Mode::Away
        } else if !self.can_prompt {
            Mode::NoPrompt
        } else {
            Mode::Advertising
        }
    }

    fn wanted(&self) -> bool {
        self.mode() == Mode::Advertising
    }

    fn status(&self) -> String {
        format!(
            "name={}\nkey={}\nreceive={}\nlogin={}\nlocked={}\nsession={}\ncan_prompt={}\npaused={}\nadvertising={}",
            self.name,
            self.fingerprint,
            self.receive,
            self.login,
            self.locked,
            self.session_active,
            self.can_prompt,
            self.paused(),
            self.wanted()
        ) + &code::status_lines()
    }
}

#[derive(Clone)]
enum Cmd {
    SetReceive(bool),
    SetLogin(bool),
    Pause(u32),
    Resume,
    PauseExpired(u64),
    Quit,
    Session {
        active: bool,
        locked: bool,
    },
    CanPrompt(bool),
    /// The clipboard as text, or as a secret when a password manager marked it.
    SendClipboard,
    SendSecret,
    SendFiles,
    Sending(Option<String>),
    /// Put the status card on screen: what a desktop with no tray has in its place.
    Show,
}

struct ReceiverIface {
    /// The last `State::status` text.
    snap: Arc<Mutex<String>>,
    tx: mpsc::UnboundedSender<Cmd>,
    board: Arc<progress::Board>,
    desk: Arc<Desk>,
}

#[zbus::interface(name = "org.bledrop.Receiver1")]
impl ReceiverIface {
    fn pause(&self, seconds: u32) {
        let _ = self.tx.send(Cmd::Pause(seconds));
    }

    fn resume(&self) {
        let _ = self.tx.send(Cmd::Resume);
    }

    fn show(&self) {
        let _ = self.tx.send(Cmd::Show);
    }

    fn status(&self) -> String {
        let mut text = self.snap.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let extra = self.board.lines();
        if extra.is_empty() {
            return text;
        }
        if !text.is_empty() && !text.ends_with('\n') {
            text.push('\n');
        }
        text.push_str(&extra);
        text
    }

    fn set_receive(&self, on: bool) {
        let _ = self.tx.send(Cmd::SetReceive(on));
    }

    fn set_login(&self, on: bool) {
        let _ = self.tx.send(Cmd::SetLogin(on));
    }

    /// Returns once the text is written, the picker is cancelled, or the send fails.
    async fn send(&self, text: String) -> zbus::fdo::Result<String> {
        self.desk
            .send(&text)
            .await
            .map_err(zbus::fdo::Error::Failed)
    }

    /// Send a version 0x02 `"secret"` to a nearby receiver. L2CAP preferred.
    async fn send_secret(&self, text: String) -> zbus::fdo::Result<String> {
        self.desk
            .send_secret(&text)
            .await
            .map_err(zbus::fdo::Error::Failed)
    }

    /// Send file paths as a version 0x02 `"files"` transfer (HTTP bulk).
    async fn send_files(&self, paths: Vec<String>) -> zbus::fdo::Result<String> {
        let paths: Vec<PathBuf> = paths.into_iter().map(PathBuf::from).collect();
        self.desk
            .send_files(&paths)
            .await
            .map_err(zbus::fdo::Error::Failed)
    }
}

#[proxy(
    interface = "org.bledrop.Receiver1",
    default_service = "org.bledrop.Receiver1",
    default_path = "/org/bledrop/Receiver1"
)]
trait ReceiverClient {
    fn pause(&self, seconds: u32) -> zbus::Result<()>;
    fn resume(&self) -> zbus::Result<()>;
    fn show(&self) -> zbus::Result<()>;
    fn status(&self) -> zbus::Result<String>;
    fn set_receive(&self, on: bool) -> zbus::Result<()>;
    fn set_login(&self, on: bool) -> zbus::Result<()>;
    fn send(&self, text: &str) -> zbus::Result<String>;
    fn send_secret(&self, text: &str) -> zbus::Result<String>;
    fn send_files(&self, paths: Vec<String>) -> zbus::Result<String>;
}

#[proxy(
    interface = "org.freedesktop.Notifications",
    default_service = "org.freedesktop.Notifications",
    default_path = "/org/freedesktop/Notifications"
)]
trait Notifications {
    fn notify(
        &self,
        app_name: &str,
        replaces_id: u32,
        app_icon: &str,
        summary: &str,
        body: &str,
        actions: &[&str],
        hints: std::collections::HashMap<&str, zbus::zvariant::Value<'_>>,
        expire_timeout: i32,
    ) -> zbus::Result<u32>;

    fn close_notification(&self, id: u32) -> zbus::Result<()>;
    fn get_capabilities(&self) -> zbus::Result<Vec<String>>;
    fn get_server_information(&self) -> zbus::Result<(String, String, String, String)>;

    #[zbus(signal)]
    fn action_invoked(id: u32, action_key: &str) -> zbus::Result<()>;

    #[zbus(signal)]
    fn notification_closed(id: u32, reason: u32) -> zbus::Result<()>;
}

#[proxy(
    interface = "org.freedesktop.login1.Manager",
    default_service = "org.freedesktop.login1",
    default_path = "/org/freedesktop/login1"
)]
trait LoginManager {
    fn list_sessions(&self) -> zbus::Result<Vec<(String, u32, String, String, OwnedObjectPath)>>;
}

#[proxy(
    interface = "org.freedesktop.login1.Session",
    default_service = "org.freedesktop.login1"
)]
trait LoginSession {
    #[zbus(property)]
    fn active(&self) -> zbus::Result<bool>;

    #[zbus(property)]
    fn locked_hint(&self) -> zbus::Result<bool>;

    #[zbus(property, name = "Type")]
    fn kind(&self) -> zbus::Result<String>;
}

#[proxy(
    interface = "org.freedesktop.hostname1",
    default_service = "org.freedesktop.hostname1",
    default_path = "/org/freedesktop/hostname1"
)]
trait Hostname1 {
    #[zbus(property)]
    fn pretty_hostname(&self) -> zbus::Result<String>;

    #[zbus(property)]
    fn static_hostname(&self) -> zbus::Result<String>;
}

#[tokio::main]
async fn main() {
    if let Err(e) = dispatch().await {
        eprintln!("bledropd: {e}");
        std::process::exit(1);
    }
}

async fn dispatch() -> Result<(), String> {
    let mut args = std::env::args().skip(1);
    let mut config: Option<PathBuf> = None;
    let mut no_tray = false;
    let mut rest = Vec::new();
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--no-tray" => no_tray = true,
            "--config" => {
                config = Some(PathBuf::from(
                    args.next().ok_or("bledropd: --config needs a path")?,
                ))
            }
            "--help" | "-h" => {
                print_help();
                return Ok(());
            }
            other => rest.push(other.to_string()),
        }
    }
    let dir = identity::config_dir(config.as_deref());
    identity::drop_old_keys(&dir);
    match rest.first().map(String::as_str) {
        None => match run_daemon(&dir, no_tray || omarchy_plugin_exe()).await {
            // Launched again, from an app grid for one: show the one that is running.
            // A unit, or the bar plugin that owns the screen, gets the plain error.
            Err(e)
                if e == ALREADY_RUNNING
                    && !no_tray
                    && !omarchy_plugin_exe()
                    && !started_by_unit() =>
            {
                show_running().await.map_err(|_| e)
            }
            other => other,
        },
        Some("status") => client_or_file(&dir, Client::Status).await,
        Some("resume") => client_or_file(&dir, Client::Resume).await,
        Some("pause") => {
            let seconds = rest.get(1).and_then(|s| s.parse().ok()).unwrap_or(60);
            client_or_file(&dir, Client::Pause(seconds)).await
        }
        Some("receive") => {
            let on = on_off(rest.get(1).map(String::as_str))?;
            client_or_file(&dir, Client::Receive(on)).await
        }
        Some("login") => {
            let on = on_off(rest.get(1).map(String::as_str))?;
            client_or_file(&dir, Client::Login(on)).await
        }
        Some("send") => {
            let args = &rest[1..];
            match args.first().map(String::as_str) {
                Some("--secret") => {
                    let text = if args.len() > 1 {
                        args[1..].join(" ")
                    } else {
                        paste().unwrap_or_default()
                    };
                    println!("{}", send_secret_now(&dir, &text).await?);
                }
                // The clipboard as text, or as a secret when a password manager marked it:
                // the Omarchy panel's Send clipboard.
                Some("--clipboard") => {
                    let text = paste().unwrap_or_default();
                    if clipboard_marked_secret() {
                        println!("{}", send_secret_now(&dir, &text).await?);
                    } else {
                        println!("{}", send_now(&dir, &text).await?);
                    }
                }
                Some("--v3") if args.get(1).map(String::as_str) == Some("--files") => {
                    let paths: Vec<PathBuf> = args[2..].iter().map(PathBuf::from).collect();
                    if paths.is_empty() {
                        return Err("bledropd: send --v3 --files PATH…".into());
                    }
                    println!("{}", v3_now(&dir, V3What::Files(&paths)).await?);
                }
                Some("--v3") => {
                    let secret = args.get(1).map(String::as_str) == Some("--secret");
                    let text = args[if secret { 2 } else { 1 }..].join(" ");
                    if text.is_empty() {
                        return Err("bledropd: send --v3 [--secret] TEXT".into());
                    }
                    println!(
                        "{}",
                        v3_now(
                            &dir,
                            V3What::Text {
                                text: &text,
                                secret
                            }
                        )
                        .await?
                    );
                }
                Some("--files") => {
                    let paths: Vec<PathBuf> = args[1..].iter().map(PathBuf::from).collect();
                    if paths.is_empty() {
                        return Err("bledropd: send --files needs at least one path".into());
                    }
                    println!("{}", send_files_now(&dir, &paths).await?);
                }
                _ => {
                    if args.is_empty() {
                        return Err(
                            "bledropd: send needs text (or use send --clipboard / --secret / --files)"
                                .into(),
                        );
                    }
                    let text = args.join(" ");
                    println!("{}", send_now(&dir, &text).await?);
                }
            }
            Ok(())
        }
        Some("pair") => {
            println!("{}", v3_now(&dir, V3What::Pair).await?);
            Ok(())
        }
        Some("code") => {
            // `bledropd code 123456`, or `bledropd code --cancel`: the Omarchy panel's answer.
            match rest.get(1).map(String::as_str) {
                Some("--cancel") => code::answer(None),
                Some(_) => code::answer(Some(&rest[1..].join(" "))),
                None => Err("bledropd code DIGITS | --cancel".into()),
            }
        }
        Some("pairs") => {
            for p in bledrop_host::pairs::all(&dir.join("pairs.json")) {
                let auto = if p.auto_files {
                    "  (files accepted automatically)"
                } else {
                    ""
                };
                println!("{}  {}{auto}", hex::encode(&p.device_id[..4]), p.name);
            }
            Ok(())
        }
        Some("auto-accept") => {
            const USAGE: &str = "bledropd auto-accept NAME|ID on|off (see bledropd pairs)";
            let which = rest.get(1).ok_or(USAGE)?;
            let on = match rest.get(2).map(String::as_str) {
                Some("on") => true,
                Some("off") => false,
                _ => return Err(USAGE.into()),
            };
            let changed = bledrop_host::pairs::set_auto_files(&dir.join("pairs.json"), which, on)?;
            if changed.is_empty() {
                return Err(format!("bledropd: no pairing matches {which}"));
            }
            for name in changed {
                if on {
                    println!("files from {name} are now saved without asking; links and secrets still ask");
                } else {
                    println!("files from {name} ask first again");
                }
            }
            Ok(())
        }
        Some("unpair") => {
            let which = rest
                .get(1)
                .ok_or("bledropd unpair NAME|ID (see bledropd pairs)")?;
            let gone = bledrop_host::pairs::remove(&dir.join("pairs.json"), which)?;
            if gone.is_empty() {
                return Err(format!("bledropd: no pairing matches {which}"));
            }
            for name in gone {
                println!("unpaired {name}");
            }
            Ok(())
        }
        Some(other) => Err(format!("bledropd: unknown command {other}")),
    }
}

fn print_help() {
    eprintln!(
        "\
bledropd [--config DIR] [--no-tray] [command]

  (no command)     run the desktop receiver
  --no-tray        do not add a status-icon; the Omarchy plugin is the bar mark
  status           print receive state
  receive on|off   turn advertising on or off
  login on|off     start at login, per user
  pause [seconds]  stop advertising for a while
  resume           advertise again
  send TEXT             send text or a link to a nearby receiver
  send --clipboard      send the clipboard: a secret if a password manager marked it
  send --secret [text]  send a secret (clipboard if no text); pairs first if need be
  send --files PATH…    offer files; fetched after Accept, over the LAN or Bluetooth
  send --v3 [--secret] TEXT  the same from this process, for scripts:
  send --v3 --files PATH…    BLEDROP_SEND_TO=<id prefix> picks the receiver
  pair                  pair with a nearby v3 receiver; type the code it shows
  pairs                 list the devices paired over v3
  unpair NAME|ID        remove a pairing; that device is a stranger again
  auto-accept NAME|ID on|off  save files from that paired device without asking;
                        links and secrets still ask. Off again after a new pairing"
    );
}

fn on_off(value: Option<&str>) -> Result<bool, String> {
    match value {
        Some("on") => Ok(true),
        Some("off") => Ok(false),
        _ => Err("bledropd: expected on or off".into()),
    }
}

enum Client {
    Status,
    Resume,
    Pause(u32),
    Receive(bool),
    Login(bool),
}

async fn client_or_file(dir: &Path, cmd: Client) -> Result<(), String> {
    if let Ok(conn) = zbus::Connection::session().await {
        if let Ok(proxy) = ReceiverClientProxy::new(&conn).await {
            let owned = proxy.status().await.is_ok();
            if owned {
                match cmd {
                    Client::Status => {
                        println!("{}", proxy.status().await.map_err(|e| e.to_string())?);
                        return Ok(());
                    }
                    Client::Resume => return proxy.resume().await.map_err(|e| e.to_string()),
                    Client::Pause(s) => return proxy.pause(s).await.map_err(|e| e.to_string()),
                    Client::Receive(on) => {
                        return proxy.set_receive(on).await.map_err(|e| e.to_string())
                    }
                    Client::Login(on) => {
                        return proxy.set_login(on).await.map_err(|e| e.to_string())
                    }
                }
            }
        }
    }
    let config = dir.join("desktop.json");
    let (receive, login) = read_config(&config);
    match cmd {
        Client::Status => {
            println!("running=false\nreceive={receive}\nlogin={login}");
            Ok(())
        }
        Client::Receive(on) => write_config(&config, on, login),
        Client::Login(on) => {
            write_config(&config, receive, on)?;
            set_login(on)
        }
        Client::Pause(_) | Client::Resume => Err("bledropd is not running".into()),
    }
}

/// The running receiver owns the radio, so it sends. With none running, this
/// process is the only radio user and sends itself.
async fn send_now(dir: &Path, text: &str) -> Result<String, String> {
    let session = zbus::Connection::session()
        .await
        .map_err(|e| e.to_string())?;
    if let Ok(proxy) = ReceiverClientProxy::new(&session).await {
        if proxy.status().await.is_ok() {
            return proxy.send(text).await.map_err(|e| match e {
                zbus::Error::MethodError(_, Some(detail), _) => detail,
                e => e.to_string(),
            });
        }
    }
    let notes = NotificationsProxy::new(&session)
        .await
        .map_err(|e| e.to_string())?;
    let plain = send::prepare(&notes, &computer_name().await, text).await?;
    let bt = bluer::Session::new().await.map_err(|e| e.to_string())?;
    let adapter = radio::adapter(&bt).await.map_err(|e| e.to_string())?;
    let last = dir.join("send_target");
    send::run(&adapter, &plain, text, &last, &notes, &|step| {
        eprintln!("bledropd: {step}")
    })
    .await
}

/// A v3 send or pairing from the command line. A running receiver pauses meanwhile, so the
/// two do not share the radio.
enum V3What<'a> {
    Text { text: &'a str, secret: bool },
    Files(&'a [PathBuf]),
    Pair,
}

async fn v3_now(dir: &Path, what: V3What<'_>) -> Result<String, String> {
    let session = zbus::Connection::session()
        .await
        .map_err(|e| e.to_string())?;
    let daemon = match ReceiverClientProxy::new(&session).await {
        Ok(proxy) if proxy.status().await.is_ok() => Some(proxy),
        _ => None,
    };
    // A paired send to a receiver on this network needs no radio: it goes before the pause.
    if let V3What::Text { text, secret } = what {
        if let Some(sent) = send::try_direct(
            text,
            secret,
            &computer_name().await,
            &dir.join("send_target"),
        )
        .await
        {
            return sent;
        }
    }
    if let Some(proxy) = &daemon {
        let _ = proxy.pause(180).await;
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
    let notes = NotificationsProxy::new(&session)
        .await
        .map_err(|e| e.to_string())?;
    let bt = bluer::Session::new().await.map_err(|e| e.to_string())?;
    let adapter = radio::adapter(&bt).await.map_err(|e| e.to_string())?;
    let from = computer_name().await;
    let (pairs, device_id) = (dir.join("pairs.json"), dir.join("device_id"));
    let files = send::V3Files {
        pairs: &pairs,
        device_id: &device_id,
    };
    let ask = |name: &str, again: bool| -> Option<String> {
        if again {
            eprintln!("That wasn't the 6-digit code.");
        }
        eprint!("Type the code {name} shows: ");
        let mut line = String::new();
        std::io::stdin().read_line(&mut line).ok()?;
        Some(line.trim().to_string()).filter(|t| !t.is_empty())
    };
    let offered = match what {
        V3What::Files(paths) => Some(send::prepare_files(&notes, &from, paths).await),
        _ => None,
    };
    let job = match (what, &offered) {
        (V3What::Text { text, secret }, _) => Ok(send::V3Job::Send { text, secret }),
        (V3What::Files(_), Some(Ok(payload))) => Ok(send::V3Job::Files { payload }),
        (V3What::Files(_), Some(Err(why))) => Err(why.clone()),
        (V3What::Files(_), None) => unreachable!("prepared above"),
        (V3What::Pair, _) => Ok(send::V3Job::Pair {
            ask_code: &ask,
            secret: None,
        }),
    };
    let result = match job {
        Ok(job) => {
            send::run_v3(
                &adapter,
                job,
                &from,
                files,
                &dir.join("send_target"),
                &notes,
                &|step| eprintln!("bledropd: {step}"),
            )
            .await
        }
        Err(why) => Err(why),
    };
    if let Some(proxy) = &daemon {
        let _ = proxy.resume().await;
    }
    result
}

async fn send_secret_now(dir: &Path, text: &str) -> Result<String, String> {
    let session = zbus::Connection::session()
        .await
        .map_err(|e| e.to_string())?;
    if let Ok(proxy) = ReceiverClientProxy::new(&session).await {
        if proxy.status().await.is_ok() {
            return proxy.send_secret(text).await.map_err(|e| match e {
                zbus::Error::MethodError(_, Some(detail), _) => detail,
                e => e.to_string(),
            });
        }
    }
    let notes = NotificationsProxy::new(&session)
        .await
        .map_err(|e| e.to_string())?;
    let from = computer_name().await;
    send::prepare_secret(&notes, &from, text).await?;
    let bt = bluer::Session::new().await.map_err(|e| e.to_string())?;
    let adapter = radio::adapter(&bt).await.map_err(|e| e.to_string())?;
    let last = dir.join("send_target");
    send::run_secret(&adapter, text, &from, &last, &notes, &|step| {
        eprintln!("bledropd: {step}")
    })
    .await
}

async fn send_files_now(dir: &Path, paths: &[PathBuf]) -> Result<String, String> {
    // Resolved here: the daemon has its own working directory and descriptors.
    let paths = &send::shareable_paths(paths)?;
    let session = zbus::Connection::session()
        .await
        .map_err(|e| e.to_string())?;
    if let Ok(proxy) = ReceiverClientProxy::new(&session).await {
        if proxy.status().await.is_ok() {
            let as_str: Vec<String> = paths
                .iter()
                .map(|p| p.to_string_lossy().into_owned())
                .collect();
            return proxy.send_files(as_str).await.map_err(|e| match e {
                zbus::Error::MethodError(_, Some(detail), _) => detail,
                e => e.to_string(),
            });
        }
    }
    let notes = NotificationsProxy::new(&session)
        .await
        .map_err(|e| e.to_string())?;
    let from = computer_name().await;
    let payload = send::prepare_files(&notes, &from, paths).await?;
    let bt = bluer::Session::new().await.map_err(|e| e.to_string())?;
    let adapter = radio::adapter(&bt).await.map_err(|e| e.to_string())?;
    let last = dir.join("send_target");
    send::run_files(&adapter, &payload, &from, &last, &notes, &|step| {
        eprintln!("bledropd: {step}")
    })
    .await
}

/// Desk send inside the receiver: one at a time, on the radio it borrows.
struct Desk {
    from: String,
    last: PathBuf,
    notes: NotificationsProxy<'static>,
    radio: mpsc::UnboundedSender<radio::Borrow>,
    tx: mpsc::UnboundedSender<Cmd>,
    busy: AtomicBool,
}

impl Desk {
    async fn send(&self, text: &str) -> Result<String, String> {
        let plain = send::prepare(&self.notes, &self.from, text).await?;
        if self.busy.swap(true, Ordering::SeqCst) {
            return Err(tr("send.err.busy"));
        }
        let shown = |step: &str| {
            let _ = self.tx.send(Cmd::Sending(Some(step.to_string())));
        };
        let result = match self.borrow().await {
            Some(lease) => {
                send::run(
                    &lease.adapter,
                    &plain,
                    text,
                    &self.last,
                    &self.notes,
                    &shown,
                )
                .await
            }
            None => {
                let why = send::SendError::Bluetooth.reason();
                tell(&self.notes, &tr("send.failed"), &why).await;
                Err(why)
            }
        };
        let _ = self.tx.send(Cmd::Sending(None));
        self.busy.store(false, Ordering::SeqCst);
        result
    }

    /// Send a secret over v3: PAIRED, or pairing first. Shares the `busy` guard with the
    /// other sends.
    async fn send_secret(&self, text: &str) -> Result<String, String> {
        send::prepare_secret(&self.notes, &self.from, text).await?;
        if self.busy.swap(true, Ordering::SeqCst) {
            return Err(tr("send.err.busy"));
        }
        let shown = |step: &str| {
            let _ = self.tx.send(Cmd::Sending(Some(step.to_string())));
        };
        let result = match self.borrow().await {
            Some(lease) => {
                send::run_secret(
                    &lease.adapter,
                    text,
                    &self.from,
                    &self.last,
                    &self.notes,
                    &shown,
                )
                .await
            }
            None => {
                let why = send::SendError::Bluetooth.reason();
                tell(&self.notes, &tr("send.secret.failed"), &why).await;
                Err(why)
            }
        };
        let _ = self.tx.send(Cmd::Sending(None));
        self.busy.store(false, Ordering::SeqCst);
        result
    }

    /// Offer paths as v3 files (`SPEC.md` §8).
    async fn send_files(&self, paths: &[PathBuf]) -> Result<String, String> {
        let payload = send::prepare_files(&self.notes, &self.from, paths).await?;
        if self.busy.swap(true, Ordering::SeqCst) {
            return Err(tr("send.err.busy"));
        }
        let shown = |step: &str| {
            let _ = self.tx.send(Cmd::Sending(Some(step.to_string())));
        };
        let result = match self.borrow().await {
            Some(lease) => {
                send::run_files(
                    &lease.adapter,
                    &payload,
                    &self.from,
                    &self.last,
                    &self.notes,
                    &shown,
                )
                .await
            }
            None => {
                let why = send::SendError::Bluetooth.reason();
                tell(&self.notes, &tr("send.files.failed"), &why).await;
                Err(why)
            }
        };
        let _ = self.tx.send(Cmd::Sending(None));
        self.busy.store(false, Ordering::SeqCst);
        result
    }

    /// None when the radio has no powered adapter to lend.
    async fn borrow(&self) -> Option<radio::Lease> {
        let (tx, rx) = oneshot::channel();
        self.radio.send(tx).ok()?;
        tokio::time::timeout(Duration::from_secs(10), rx)
            .await
            .ok()?
            .ok()
    }
}

fn omarchy_plugin_exe() -> bool {
    let Ok(exe) = std::env::current_exe() else {
        return false;
    };
    let mut under_omarchy = false;
    for part in exe.components() {
        let std::path::Component::Normal(name) = part else {
            continue;
        };
        if name == "omarchy" {
            under_omarchy = true;
        } else if under_omarchy && name == "plugins" {
            return true;
        }
    }
    false
}

/// The Omarchy plugin folder this daemon belongs to: `BLEDROP_PLUGIN_DIR`, which the
/// plugin's wrapper sets for whichever bledropd it runs, or else the folder above the
/// `bin/` this binary sits in, when that is an Omarchy plugin.
fn omarchy_plugin_root() -> Option<PathBuf> {
    if let Some(dir) = std::env::var_os("BLEDROP_PLUGIN_DIR").filter(|d| !d.is_empty()) {
        return Some(PathBuf::from(dir));
    }
    if !omarchy_plugin_exe() {
        return None;
    }
    plugin_root_of(&exe_for_unit(std::env::current_exe().ok()?))
}

fn plugin_root_of(exe: &Path) -> Option<PathBuf> {
    let bin = exe.parent()?;
    (bin.file_name()? == "bin").then(|| bin.parent().map(Path::to_path_buf))?
}

/// Removing the Omarchy plugin takes its folder away but not this process, which would
/// keep advertising until logout. Quit once the folder has been gone for two checks in a
/// row, so an update that rewrites it in place is not taken for a removal.
fn quit_when_plugin_removed(root: PathBuf, tx: mpsc::UnboundedSender<Cmd>) {
    tokio::spawn(async move {
        let mut misses = 0;
        loop {
            tokio::time::sleep(Duration::from_secs(10)).await;
            misses = if root.join("manifest.json").exists() {
                0
            } else {
                misses + 1
            };
            if misses >= 2 {
                eprintln!(
                    "bledropd: the Omarchy plugin at {} is gone; quitting",
                    root.display()
                );
                let _ = tx.send(Cmd::Quit);
                return;
            }
        }
    });
}

async fn run_daemon(dir: &Path, no_tray: bool) -> Result<(), String> {
    fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    let _lock = lock_file(&dir.join("receive.lock"))?;
    let config_path = dir.join("desktop.json");
    let first_run = !config_path.exists();
    let (receive, login) = read_config(&config_path);
    if first_run {
        write_config(&config_path, false, false)?;
    }
    let name = computer_name().await;
    let id = identity::named(&name);
    let device_id = bledrop_host::pairs::device_id(&dir.join("device_id"))?;
    // What senders name this desk by: the first 8 hex of INFO's `device_id`.
    let shown = hex::encode(&device_id[..4]);
    eprintln!(
        "bledropd: receiving as {} ({}), id {shown}",
        id.name, id.adv_name
    );
    sweep_leftovers();

    let (cmd_tx, mut cmd_rx) = mpsc::unbounded_channel();
    let snap = Arc::new(Mutex::new(String::new()));
    let board = progress::Board::new();
    let session = zbus::Connection::session()
        .await
        .map_err(|e| e.to_string())?;
    let notes = NotificationsProxy::new(&session)
        .await
        .map_err(|e| e.to_string())?;
    let (borrow_tx, borrow_rx) = mpsc::unbounded_channel();
    let desk = Arc::new(Desk {
        from: id.name.clone(),
        last: dir.join("send_target"),
        notes: notes.clone(),
        radio: borrow_tx,
        tx: cmd_tx.clone(),
        busy: AtomicBool::new(false),
    });
    let _bus = zbus::connection::Builder::session()
        .map_err(|e| e.to_string())?
        .name(BUS_NAME)
        .map_err(|e| e.to_string())?
        .serve_at(
            BUS_PATH,
            ReceiverIface {
                snap: snap.clone(),
                tx: cmd_tx.clone(),
                board: board.clone(),
                desk: desk.clone(),
            },
        )
        .map_err(|e| e.to_string())?
        .build()
        .await
        .map_err(|e| e.to_string())?;

    let mut state = State {
        receive: if first_run { false } else { receive },
        login,
        session_active: false,
        locked: false,
        can_prompt: false,
        pause_until: None,
        pause_gen: 0,
        name: id.name.clone(),
        fingerprint: shown.clone(),
        sending: None,
    };

    let (v3_tx, mut v3_rx) = mpsc::unbounded_channel();
    let v3_shared = Arc::new(v3link::Shared {
        device_id,
        psm: v3link::PSM,
        pairs_path: dir.join("pairs.json"),
        open_offers: Default::default(),
        runs: Default::default(),
        ended_runs: Default::default(),
        lan: Default::default(),
        declines: Default::default(),
    });
    eprintln!(
        "bledropd: v3 device {}",
        hex::encode(&v3_shared.device_id[..4])
    );
    let mut pair_cards: std::collections::HashMap<u64, tokio::sync::oneshot::Sender<bool>> =
        Default::default();
    let (want_tx, want_rx) = watch::channel(false);
    let gatt = radio::Gatt {
        name: id.name_bytes.clone(),
        adv_name: id.adv_name.clone(),
        v3: Some((v3_shared.clone(), v3_tx)),
    };
    let radio_task = tokio::spawn(radio::run(want_rx, gatt, borrow_rx));
    tokio::spawn(watch_session(cmd_tx.clone()));
    tokio::spawn(watch_capabilities(notes.clone(), cmd_tx.clone()));
    let (prompt_tx, prompt_rx) = mpsc::unbounded_channel();
    let prompter = Prompter {
        notes: notes.clone(),
        tx: cmd_tx.clone(),
        pairs_path: dir.join("pairs.json"),
        board: board.clone(),
        ignores: Vec::new(),
    };
    tokio::spawn(prompter.run(prompt_rx));

    let tray = (!no_tray).then(|| {
        spawn_tray(
            &id,
            &shown,
            state.mode(),
            state.login,
            cmd_tx.clone(),
            board.clone(),
        )
    });
    publish(&state, &snap, &want_tx, tray.as_ref());

    // Started by hand where nothing draws a tray icon: say that it runs, and offer the
    // switches. A start at login by the unit stays quiet.
    if !first_run && !no_tray && !started_by_unit() && !has_tray_host(&session).await {
        // The card's headline is the state, which the session and the notification
        // server have yet to report.
        let tx = cmd_tx.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_secs(2)).await;
            let _ = tx.send(Cmd::Show);
        });
    }
    // Trayless, the bar plugin that spawned us owns the Receive switch and its ask.
    if first_run && !no_tray {
        // On its own task: the loop below keeps answering `status` while the question is up.
        let (notes, tx) = (notes.clone(), cmd_tx.clone());
        let (name, key) = (id.name.clone(), shown.clone());
        tokio::spawn(async move {
            let lang = language();
            let body = lang.t("firstRun", &[("name", &name), ("key", &key)]);
            let actions = [
                ("default", "action.turnOn"),
                ("on", "action.turnOn"),
                ("later", "action.notNow"),
            ];
            let title = lang.t("firstRun.title", &[]);
            let action = ask(&notes, &title, &body, &labelled(lang, &actions)).await;
            if matches!(action.as_deref(), Some("default" | "on")) {
                let _ = tx.send(Cmd::SetReceive(true));
            }
        });
    }

    if let Some(root) = omarchy_plugin_root() {
        quit_when_plugin_removed(root, cmd_tx.clone());
    }

    loop {
        tokio::select! {
            _ = tokio::signal::ctrl_c() => break,
            cmd = cmd_rx.recv() => {
                let Some(cmd) = cmd else { break };
                if !apply(&mut state, cmd, dir, &cmd_tx, &desk).await {
                    break;
                }
                publish(&state, &snap, &want_tx, tray.as_ref());
            }
            event = v3_rx.recv() => {
                let Some(event) = event else { break };
                match event {
                    v3link::Event::Message { payload, paired, bulk_key, coc, queued, declined } => {
                        if prompt_tx.send(Ask::V3 { payload, paired, bulk_key, coc, declined, arrived: Instant::now() }).is_ok() {
                            let _ = queued.send(());
                        }
                    }
                    v3link::Event::PairCode { link, from, code, decline } => {
                        let (ended_tx, ended_rx) = tokio::sync::oneshot::channel();
                        pair_cards.insert(link, ended_tx);
                        tokio::spawn(show_pair_code(notes.clone(), from, code, decline, ended_rx));
                    }
                    v3link::Event::PairEnded { link, name, paired } => {
                        eprintln!("bledropd: v3 pairing with {name:?} {}", if paired { "done" } else { "failed" });
                        if let Some(card) = pair_cards.remove(&link) {
                            let _ = card.send(paired);
                        }
                    }
                }
            }
        }
    }
    let _ = want_tx.send(false);
    drop(want_tx);
    let _ = radio_task.await;
    Ok(())
}

fn publish(
    state: &State,
    snap: &Mutex<String>,
    want: &watch::Sender<bool>,
    tray: Option<&ksni::Handle<TrayModel>>,
) {
    *snap.lock().unwrap_or_else(|e| e.into_inner()) = state.status();
    // watch::send notifies even when the bool is unchanged, and that tore the
    // GATT server down on every session poll.
    let next = state.wanted();
    if *want.borrow() != next {
        let _ = want.send(next);
    }
    if let Some(handle) = tray {
        handle.update(|tray| {
            tray.mode = state.mode();
            tray.login = state.login;
            tray.sending = state.sending.clone();
        });
    }
}

async fn apply(
    state: &mut State,
    cmd: Cmd,
    dir: &Path,
    tx: &mpsc::UnboundedSender<Cmd>,
    desk: &Arc<Desk>,
) -> bool {
    match cmd {
        Cmd::Quit => return false,
        Cmd::SetReceive(on) => {
            state.receive = on;
            let _ = write_config(&dir.join("desktop.json"), state.receive, state.login);
        }
        Cmd::SetLogin(on) => {
            state.login = on;
            let _ = write_config(&dir.join("desktop.json"), state.receive, state.login);
            if let Err(e) = set_login(on) {
                eprintln!("bledropd: {e}");
            }
        }
        Cmd::Pause(seconds) => {
            if seconds == 0 {
                state.pause_until = None;
            } else {
                state.pause_gen += 1;
                let gen = state.pause_gen;
                state.pause_until = Some(Instant::now() + Duration::from_secs(u64::from(seconds)));
                let tx = tx.clone();
                tokio::spawn(async move {
                    tokio::time::sleep(Duration::from_secs(u64::from(seconds))).await;
                    let _ = tx.send(Cmd::PauseExpired(gen));
                });
            }
        }
        Cmd::Resume => state.pause_until = None,
        Cmd::PauseExpired(gen) => {
            if state.pause_gen == gen {
                state.pause_until = None;
            }
        }
        Cmd::Session { active, locked } => {
            state.session_active = active;
            state.locked = locked;
        }
        Cmd::CanPrompt(ok) => state.can_prompt = ok,
        Cmd::SendClipboard => {
            let desk = desk.clone();
            tokio::spawn(async move {
                let text = paste().unwrap_or_default();
                // A marked clip is never sent as plain text (SPEC.md §7).
                if clipboard_marked_secret() {
                    eprintln!("bledropd: clipboard is marked sensitive; sending it as a secret");
                    let _ = desk.send_secret(&text).await;
                } else {
                    let _ = desk.send(&text).await;
                }
            });
        }
        Cmd::SendSecret => {
            let desk = desk.clone();
            tokio::spawn(async move {
                let _ = desk.send_secret(&paste().unwrap_or_default()).await;
            });
        }
        Cmd::SendFiles => {
            let desk = desk.clone();
            tokio::spawn(async move {
                let Some(paths) = send::pick_files_dialog() else {
                    tell(
                        &desk.notes,
                        &tr("send.files.cant"),
                        &tr("send.files.noPicker"),
                    )
                    .await;
                    return;
                };
                let _ = desk.send_files(&paths).await;
            });
        }
        Cmd::Sending(step) => state.sending = step,
        Cmd::Show => {
            tokio::spawn(show_card(
                desk.notes.clone(),
                tx.clone(),
                state.mode(),
                state.name.clone(),
                state.fingerprint.clone(),
            ));
        }
    }
    true
}

/// What the prompter is asked: a v3 message.
enum Ask {
    V3 {
        payload: bledrop_core::v3::Payload,
        paired: Option<(String, [u8; 16])>,
        bulk_key: Option<[u8; 32]>,
        coc: Option<bledrop_host::fetch::CocFetch>,
        declined: Option<bledrop_host::declines::DeclineNote>,
        arrived: Instant,
    },
}

/// The code of a pairing request (`SPEC.md` §6), up until the pairing ends.
/// Cancel declines. A card that closes does not: a shell in Do Not Disturb, or with a
/// window fullscreen, closes it as it arrives (Omarchy's does, as "dismissed"), and the
/// code is then in its history. The pairing waits for the code or its own timeout. The end
/// is told on its own card.
async fn show_pair_code(
    notes: NotificationsProxy<'static>,
    from: String,
    code: String,
    decline: tokio::sync::oneshot::Sender<()>,
    ended: tokio::sync::oneshot::Receiver<bool>,
) {
    let lang = language();
    let name = prompt::escape_markup(&from);
    let title = lang.t("pair.title", &[("name", &from)]);
    let body = lang.t("pair.body", &[("name", &name), ("code", &code)]);
    let actions = labelled(lang, &[("cancel", "action.cancel")]);
    let (Ok(mut invoked), Ok(mut closed)) = (
        notes.receive_action_invoked().await,
        notes.receive_notification_closed().await,
    ) else {
        let _ = decline.send(());
        return;
    };
    let actions: Vec<&str> = actions.iter().map(String::as_str).collect();
    let Ok(id) = notes
        .notify(
            APP_NAME,
            0,
            app_icon(),
            &title,
            &body,
            &actions,
            staying(picture()),
            0,
        )
        .await
    else {
        let _ = decline.send(());
        return;
    };
    let mut ended = ended;
    let paired = loop {
        tokio::select! {
            result = &mut ended => break result.unwrap_or(false),
            Some(sig) = invoked.next() => {
                if sig.args().is_ok_and(|a| a.id == id) {
                    let _ = decline.send(());
                    let _ = notes.close_notification(id).await;
                    return;
                }
            }
            Some(sig) = closed.next() => {
                if let Ok(a) = sig.args() {
                    if a.id == id {
                        eprintln!("bledropd: pairing card closed (reason {}); the pairing still waits", a.reason);
                    }
                }
            }
        }
    };
    let _ = notes.close_notification(id).await;
    let key = if paired { "pair.done" } else { "pair.failed" };
    tell(
        &notes,
        &lang.t(&format!("{key}.title"), &[("name", &from)]),
        &lang.t(&format!("{key}.body"), &[]),
    )
    .await;
}

/// Answers prompts one at a time, off the receive loop. Awaiting one there
/// stalls later envelopes and commands until it closes.
struct Prompter {
    notes: NotificationsProxy<'static>,
    tx: mpsc::UnboundedSender<Cmd>,
    /// v3 pair records: whose files are accepted with no prompt.
    pairs_path: PathBuf,
    board: Arc<progress::Board>,
    /// When the last prompts were ignored.
    ignores: Vec<Instant>,
}

impl Prompter {
    async fn run(mut self, mut prompts: mpsc::UnboundedReceiver<Ask>) {
        while let Some(ask) = prompts.recv().await {
            match ask {
                Ask::V3 {
                    payload,
                    paired,
                    bulk_key,
                    coc,
                    declined,
                    arrived,
                } => {
                    self.on_v3(payload, paired, bulk_key, coc, declined, arrived)
                        .await
                }
            }
        }
    }

    /// A v3 message (`SPEC.md` §7). PAIRED: named by the pair record, and a link
    /// may take the trusted-sender allowlist. ANON: shown as unverified, as v1 is.
    async fn on_v3(
        &mut self,
        payload: bledrop_core::v3::Payload,
        paired: Option<(String, [u8; 16])>,
        bulk_key: Option<[u8; 32]>,
        coc: Option<bledrop_host::fetch::CocFetch>,
        declined: Option<bledrop_host::declines::DeclineNote>,
        arrived: Instant,
    ) {
        use bledrop_core::v3::Payload;
        if let (Payload::Files { from, items, at }, Some(key)) = (&payload, bulk_key) {
            return self
                .on_v3_files(from, items, at, key, coc, paired, declined, arrived)
                .await;
        }
        let (kind, from, body) = match payload {
            Payload::Text { from, body } => (protocol::TYPE_TEXT, from, body),
            Payload::Url { from, body } => (protocol::TYPE_URL, from, body),
            Payload::Secret { from, body } => (protocol::TYPE_SECRET, from, body),
            Payload::Pair { .. } | Payload::Files { .. } => return,
        };
        let sender = paired.as_ref().map_or(from, |(name, _)| name.clone());
        let msg = protocol::Message {
            sender,
            kind: kind.to_string(),
            body,
        };
        let id = paired.as_ref().map(|(_, id)| hex::encode(&id[..4]));
        let lang = language();
        let view = prompt::model_in(lang, &msg, id.as_deref());
        let choice = prompt_user(&self.notes, lang, &view, false).await;
        eprintln!(
            "bledropd: user chose {choice} (v3 {kind}, paired={})",
            paired.is_some()
        );
        match choice {
            "copy" => {
                copy_text(&msg.body, kind == protocol::TYPE_SECRET);
            }
            "open" if kind == protocol::TYPE_URL && view.open_explicit => {
                open_trusted_url(&msg.body)
            }
            "open" if kind == protocol::TYPE_URL => open_url(&msg.body),
            "ignore" => {
                if let Some(note) = &declined {
                    note.record();
                }
                self.note_ignore().await
            }
            _ => {}
        }
    }

    /// A v3 files offer (`SPEC.md` §8): asked like a v2 transfer, fetched only after
    /// Accept, from a private address only, and named only once every chunk has opened.
    async fn on_v3_files(
        &mut self,
        from: &str,
        items: &[bledrop_core::v3::FileItem],
        at: &[String],
        key: [u8; 32],
        coc: Option<bledrop_host::fetch::CocFetch>,
        paired: Option<(String, [u8; 16])>,
        declined: Option<bledrop_host::declines::DeclineNote>,
        arrived: Instant,
    ) {
        // The sender serves for 90 s (SPEC.md §8.4). An offer that waited behind other
        // prompts past that has nothing left to fetch, so it is not shown.
        if arrived.elapsed() > V3_FILES_HOLD {
            eprintln!(
                "bledropd: v3 files offer from {from:?} waited {}s; not shown",
                arrived.elapsed().as_secs()
            );
            return;
        }
        let sender = paired
            .as_ref()
            .map_or(from.to_string(), |(name, _)| name.clone());
        let plain: u64 = items.iter().map(|i| i.size).sum();
        let listed: Vec<transfer::TransferItem> = items
            .iter()
            .map(|i| transfer::TransferItem {
                name: i.name.clone(),
                size: i.size,
                sha256: None,
            })
            .collect();
        let locs: Vec<transfer::TransferLocation> = at
            .iter()
            .map(|url| match url.as_str() {
                bledrop_core::v3::AT_L2CAP => transfer::TransferLocation {
                    via: "l2cap".into(),
                    url: None,
                    note: None,
                },
                _ => transfer::TransferLocation {
                    via: "http".into(),
                    url: Some(url.clone()),
                    note: None,
                },
            })
            .collect();
        let summary = transfer::offer_summary("files", None, Some(&listed), &locs, plain);
        let msg = protocol::Message {
            sender: sender.clone(),
            kind: protocol::TYPE_TRANSFER.to_string(),
            body: summary,
        };
        let id = paired.as_ref().map(|(_, id)| hex::encode(&id[..4]));
        let lang = language();
        let view = prompt::model_in(lang, &msg, id.as_deref());
        // Auto-accept (SPEC.md §8.5): only an offer that came over a pair's key, from
        // a pair the user turned it on for.
        let auto = paired.as_ref().is_some_and(|(_, id)| {
            bledrop_host::pairs::get(&self.pairs_path, id).is_some_and(|p| p.auto_files)
        });
        let action = if auto {
            Some("accept".to_string())
        } else {
            let body = prompt::escape_markup(&view.body());
            ask(
                &self.notes,
                &view.title,
                &body,
                &labelled(lang, transfer_actions(false)),
            )
            .await
        };
        let accepted = transfer_accepted(action.as_deref(), false);
        let how = if auto {
            "auto-accept"
        } else if accepted {
            "accept"
        } else {
            "ignore"
        };
        eprintln!(
            "bledropd: user chose {how} (v3 files, {} items, paired={})",
            items.len(),
            paired.is_some()
        );
        if !accepted {
            if action.as_deref() == Some("ignore") {
                if let Some(note) = &declined {
                    note.record();
                }
                self.note_ignore().await;
            }
            return;
        }
        if arrived.elapsed() > V3_FILES_HOLD {
            tell(
                &self.notes,
                &lang.t("fetchFailed", &[]),
                &lang.t("fetch.err.expired", &[]),
            )
            .await;
            return;
        }
        let dest = downloads_dir();
        let meta = progress::Meta {
            from: sender,
            kind: "files".into(),
            count: items.len() as u64,
            label: if let [only] = items {
                only.name.clone()
            } else {
                String::new()
            },
        };
        let track = self
            .board
            .open_fetch(bledrop_core::v3bulk::body_len(plain), meta);
        // On its own task: the next prompt does not wait for a long fetch.
        let (notes, items, at) = (self.notes.clone(), items.to_vec(), at.to_vec());
        tokio::spawn(async move {
            let fetched = bledrop_host::fetch::v3_files(&items, &at, key, &dest, coc, |done, _| {
                track.set(done)
            })
            .await;
            drop(track);
            v3_files_done(&notes, lang, fetched, dest).await;
        });
    }
}

/// How long a v3 files offer can still be fetched after it arrived: the sender's 90 s hold,
/// less a margin for the fetch to begin.
const V3_FILES_HOLD: Duration = Duration::from_secs(85);

/// Says how a v3 files fetch ended.
async fn v3_files_done(
    notes: &NotificationsProxy<'static>,
    lang: &'static strings::Lang,
    fetched: Result<Vec<PathBuf>, protocol::ProtocolError>,
    dest: PathBuf,
) {
    {
        match fetched {
            Ok(paths) => {
                for p in &paths {
                    eprintln!("bledropd: transfer wrote {}", p.display());
                }
                let (notes, title) = (notes.clone(), lang.tn("saved", paths.len(), &[]));
                tokio::spawn(async move {
                    let actions =
                        labelled(lang, &[("default", "action.open"), ("open", "action.open")]);
                    if ask(&notes, &title, "", &actions).await.is_some() {
                        open_folder(&dest);
                    }
                });
            }
            Err(e) => {
                eprintln!("bledropd: v3 files fetch failed: {}", e.0);
                tell(
                    notes,
                    &lang.t("fetchFailed", &[]),
                    &lang.t(fetch_reason(&e), &[]),
                )
                .await;
            }
        }
    }
}

impl Prompter {
    /// A third Ignore within 30 seconds offers a pause.
    async fn note_ignore(&mut self) {
        let now = Instant::now();
        self.ignores
            .retain(|t| now.duration_since(*t) < Duration::from_secs(30));
        self.ignores.push(now);
        if self.ignores.len() < 3 {
            return;
        }
        self.ignores.clear();
        let lang = language();
        if ask(
            &self.notes,
            &lang.t("pause.ask", &[]),
            "",
            &labelled(
                lang,
                &[("default", "action.pause"), ("pause", "action.pause")],
            ),
        )
        .await
        .is_some()
        {
            let _ = self.tx.send(Cmd::Pause(PAUSE_SECS));
        }
    }
}

/// Removes what a daemon killed in the middle of a transfer left behind: sealed copies of
/// files it was sending, and staged pieces of files it was receiving. Both can be gigabytes,
/// and nothing else ever looks at them. Only names this program makes are touched.
fn sweep_leftovers() {
    let cache = std::env::var_os("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".cache")))
        .map(|dir| dir.join("bledrop"));
    let places = [
        (cache, "outgoing-", ".sealed"),
        (Some(downloads_dir()), ".bledrop-tmp-", ""),
    ];
    for (dir, prefix, suffix) in places {
        let Some(entries) = dir.and_then(|dir| std::fs::read_dir(dir).ok()) else {
            continue;
        };
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(name) = name.to_str() else { continue };
            if name.starts_with(prefix)
                && name.ends_with(suffix)
                && entry.file_type().map(|t| t.is_file()).unwrap_or(false)
            {
                eprintln!("bledropd: removing leftover {name}");
                let _ = std::fs::remove_file(entry.path());
            }
        }
    }
}

/// Where received files go: the desktop's Downloads folder (`XDG_DOWNLOAD_DIR` in
/// `user-dirs.dirs`, which a desktop may rename or move, in French `Téléchargements`), else
/// `~/Downloads`, as AirDrop and Quick Share use the system's Downloads. The fetch creates it
/// when missing.
fn downloads_dir() -> PathBuf {
    let Some(home) = std::env::var_os("HOME").map(PathBuf::from) else {
        return PathBuf::from("Downloads");
    };
    let config = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .unwrap_or_else(|| home.join(".config"));
    std::fs::read_to_string(config.join("user-dirs.dirs"))
        .ok()
        .and_then(|dirs| xdg_download_dir(&dirs, &home))
        .unwrap_or_else(|| home.join("Downloads"))
}

/// `XDG_DOWNLOAD_DIR` from a `user-dirs.dirs` file: `"$HOME/…"` or an absolute path, quoted.
/// None when it is missing, malformed, or set to the home folder itself, which `xdg-user-dirs`
/// uses to mean the folder is turned off: files would then land loose in the home folder.
fn xdg_download_dir(dirs: &str, home: &Path) -> Option<PathBuf> {
    let value = dirs
        .lines()
        .map(str::trim)
        .filter(|l| !l.starts_with('#'))
        .find_map(|line| {
            let rest = line
                .strip_prefix("XDG_DOWNLOAD_DIR")?
                .trim_start()
                .strip_prefix('=')?
                .trim();
            rest.strip_prefix('"')?.strip_suffix('"')
        })?;
    let path = match value.strip_prefix("$HOME") {
        Some("") => return None,
        Some(rel) => home.join(rel.strip_prefix('/')?),
        None if value.starts_with('/') => PathBuf::from(value),
        None => return None,
    };
    (path != home && !path.as_os_str().is_empty()).then_some(path)
}

/// A string of the catalog in the current language.
pub(crate) fn tr(key: &str) -> String {
    language().t(key, &[])
}

pub(crate) fn tr_with(key: &str, args: &[(&str, &str)]) -> String {
    language().t(key, args)
}

pub(crate) fn tr_count(key: &str, count: usize, args: &[(&str, &str)]) -> String {
    language().tn(key, count, args)
}

/// Tests state what they expect in English, whatever machine runs them.
#[cfg(test)]
fn language() -> &'static strings::Lang {
    strings::english()
}

/// The language to speak now. Omarchy keeps its choice in a file and changes it live, so
/// it is read each time; elsewhere the locale of the environment decides.
#[cfg(not(test))]
fn language() -> &'static strings::Lang {
    let omarchy = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".config")))
        .map(|dir| dir.join("omarchy"))
        .filter(|dir| dir.is_dir());
    let file = omarchy
        .as_ref()
        .and_then(|dir| fs::read_to_string(dir.join("language")).ok());
    let locale = ["LC_ALL", "LC_MESSAGES", "LANG"]
        .iter()
        .filter_map(|name| std::env::var(name).ok())
        .find(|value| !value.is_empty());
    strings::lang(&strings::choose(
        omarchy.is_some(),
        file.as_deref(),
        locale.as_deref(),
    ))
}

/// Notification actions as the server takes them: each key, then its label in `lang`.
fn labelled(lang: &strings::Lang, actions: &[(&'static str, &'static str)]) -> Vec<String> {
    actions
        .iter()
        .flat_map(|(key, label)| [key.to_string(), lang.t(label, &[])])
        .collect()
}

/// An outcome with no actions, shown for the server's default time.
async fn tell(notes: &NotificationsProxy<'_>, summary: &str, body: &str) {
    let _ = notes
        .notify(
            APP_NAME,
            0,
            app_icon(),
            summary,
            &prompt::escape_markup(body),
            &[],
            picture(),
            -1,
        )
        .await;
}

/// What a click on the notification does: open a link that passed the Open rule, and copy
/// anything else. Closing it ignores the message. The buttons name the same answers, so a
/// link shows Copy and Open and nobody has to guess which one the click is.
///
/// With `changed`, the sender's key is not the pinned one and taking the message replaces
/// the pin. That is never a click on the card: it takes the Copy button.
async fn prompt_user(
    notes: &NotificationsProxy<'_>,
    lang: &strings::Lang,
    view: &PromptView,
    changed: bool,
) -> &'static str {
    let opens = Opens::of(view);
    let actions = prompt_actions(opens, changed);
    let body = prompt::escape_markup(&view.body());
    let action = ask(notes, &view.title, &body, &labelled(lang, actions)).await;
    prompt_choice(action.as_deref(), opens, changed)
}

/// The catalog key of why a fetch failed, from what the core said. What the core says is
/// for the log. Anything not listed is data that did not check out.
fn fetch_reason(e: &protocol::ProtocolError) -> &'static str {
    match e.0 {
        "HTTP fetch failed"
        | "HTTP status not 200"
        | "HTTP redirect refused"
        | "l2cap bulk reader required"
        | "no http or l2cap location in offer" => "fetch.err.unreachable",
        "could not write file" | "could not create dest_dir" | "refusing symlink destination" => {
            "fetch.err.save"
        }
        _ => "fetch.err.damaged",
    }
}

/// An action key with the catalog key of its label.
type Actions = &'static [(&'static str, &'static str)];

/// Whether and how a prompt opens its link.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Opens {
    No,
    /// A click on the card opens it.
    OnClick,
    /// Only the Open button does: the link opens only because its sender is trusted
    /// (`SPEC.md` §9). A click on the card copies it.
    OnButton,
}

impl Opens {
    fn of(view: &PromptView) -> Opens {
        match (view.open, view.open_explicit) {
            (false, _) => Opens::No,
            (true, false) => Opens::OnClick,
            (true, true) => Opens::OnButton,
        }
    }
}

/// The actions of a text, link or secret prompt.
fn prompt_actions(opens: Opens, changed: bool) -> Actions {
    match (changed, opens) {
        (true, _) => &[("ignore", "action.ignore"), ("copy", "action.copy")],
        (false, Opens::OnClick) => &[
            ("default", "action.open"),
            ("copy", "action.copy"),
            ("open", "action.open"),
        ],
        (false, Opens::OnButton) => &[
            ("default", "action.copy"),
            ("copy", "action.copy"),
            ("open", "action.open"),
        ],
        (false, Opens::No) => &[("default", "action.copy"), ("copy", "action.copy")],
    }
}

/// What the user chose. Anything but an action of this prompt, a close included, ignores.
/// A changed key has no default action, so a server that reports one anyway is not obeyed.
fn prompt_choice(action: Option<&str>, opens: Opens, changed: bool) -> &'static str {
    match action {
        Some("copy") => "copy",
        Some("default") if changed => "ignore",
        Some("open") if opens != Opens::No => "open",
        Some("default") if opens == Opens::OnClick => "open",
        Some("default") => "copy",
        _ => "ignore",
    }
}

/// Whether the user took the transfer. As [prompt_choice]: a changed key takes the button.
fn transfer_accepted(action: Option<&str>, changed: bool) -> bool {
    match action {
        Some("accept") => true,
        Some("default") => !changed,
        _ => false,
    }
}

/// The actions of a transfer prompt. A changed key takes the Accept button.
fn transfer_actions(changed: bool) -> Actions {
    if changed {
        &[("ignore", "action.ignore"), ("accept", "action.accept")]
    } else {
        &[("default", "action.accept"), ("accept", "action.accept")]
    }
}

/// The name of the installed icon and of the desktop entry, `bledrop.desktop`.
const APP_ID: &str = "bledrop";
/// What the app is called where a user reads it. bledrop is the protocol and the project.
const APP_NAME: &str = "Sidepass";

/// What tells a server whose notification this is. `desktop-entry` gives GNOME and Plasma
/// the app's name and icon from the installed entry. The Omarchy plugin is not installed
/// that way, so it names the picture's file.
fn picture() -> std::collections::HashMap<&'static str, zbus::zvariant::Value<'static>> {
    let mut hints = std::collections::HashMap::new();
    match plugin_picture() {
        Some(path) => hints.insert("image-path", zbus::zvariant::Value::from(path)),
        None => hints.insert("desktop-entry", zbus::zvariant::Value::from(APP_ID)),
    };
    hints
}

/// `hints` for a card that must stay until it is answered or this daemon closes it: a pairing
/// code the user copies by hand, or a prompt. Critical urgency, since some servers close any
/// other card whatever `expire_timeout` asks (Omarchy's shell: after 8 s, at most 30 s), and a
/// prompt closed that way reads as an ignore. Each caller closes its own card in time.
fn staying(
    mut hints: std::collections::HashMap<&'static str, zbus::zvariant::Value<'static>>,
) -> std::collections::HashMap<&'static str, zbus::zvariant::Value<'static>> {
    hints.insert("urgency", zbus::zvariant::Value::U8(2));
    hints
}

/// The picture the Omarchy plugin hands over. Nothing is installed by name there.
fn plugin_picture() -> Option<String> {
    std::env::var("BLEDROP_ICON")
        .ok()
        .filter(|path| path.starts_with('/'))
}

/// The themed icon of a notification: the installed mark, or under the plugin the
/// theme's Bluetooth icon, as before the mark was installed anywhere.
fn app_icon() -> &'static str {
    if plugin_picture().is_some() {
        "network-bluetooth"
    } else {
        APP_ID
    }
}

/// Servers that draw the `default` action as a button of its own. There a second action
/// with the same label would show the same button twice.
fn draws_default(server: &str) -> bool {
    matches!(server, "Xfce Notify Daemon")
}

/// `actions` without the ones that repeat the default's label, for [draws_default].
fn without_repeats<'a>(actions: &[&'a str]) -> Vec<&'a str> {
    let pairs: Vec<(&str, &str)> = actions
        .chunks_exact(2)
        .map(|pair| (pair[0], pair[1]))
        .collect();
    let default = pairs
        .iter()
        .find(|(key, _)| *key == "default")
        .map(|(_, label)| *label);
    pairs
        .into_iter()
        .filter(|(key, label)| *key == "default" || Some(*label) != default)
        .flat_map(|(key, label)| [key, label])
        .collect()
}

/// Whether a click on the card itself answers it. Where the server draws the default
/// action as a button, a click on the card only dismisses.
async fn card_click_answers(notes: &NotificationsProxy<'_>) -> bool {
    match notes.get_server_information().await {
        Ok((server, ..)) => !draws_default(&server),
        Err(_) => true,
    }
}

async fn ask(
    notes: &NotificationsProxy<'_>,
    summary: &str,
    body: &str,
    actions: &[impl AsRef<str>],
) -> Option<String> {
    ask_as(notes, APP_NAME, summary, body, actions).await
}

/// A question about something the user has just asked for, such as which receiver a send
/// goes to: it must reach them even while the desktop is quiet. Omarchy's shell closes
/// every card as it arrives under Do Not Disturb or a fullscreen window, and the closed
/// card would be taken for no; it lets through its own action cards, which
/// `omarchy-notification-send` names `omarchy-action`, so under the plugin these go by
/// that name. A message someone else sends still waits for quiet to end ([`ask`]).
pub(crate) async fn ask_now(
    notes: &NotificationsProxy<'_>,
    summary: &str,
    body: &str,
    actions: &[impl AsRef<str>],
) -> Option<String> {
    let app = if omarchy_plugin_exe() {
        OMARCHY_ACTION
    } else {
        APP_NAME
    };
    ask_as(notes, app, summary, body, actions).await
}

/// The app name Omarchy's shell shows through Do Not Disturb.
const OMARCHY_ACTION: &str = "omarchy-action";

async fn ask_as(
    notes: &NotificationsProxy<'_>,
    app: &str,
    summary: &str,
    body: &str,
    actions: &[impl AsRef<str>],
) -> Option<String> {
    let mut actions: Vec<&str> = actions.iter().map(AsRef::as_ref).collect();
    if !card_click_answers(notes).await {
        actions = without_repeats(&actions);
    }
    let actions = actions.as_slice();
    let mut invoked = notes.receive_action_invoked().await.ok()?;
    let mut closed = notes.receive_notification_closed().await.ok()?;
    let id = notes
        .notify(
            app,
            0,
            app_icon(),
            summary,
            body,
            actions,
            staying(picture()),
            prompt::TIMEOUT_SECS * 1000,
        )
        .await
        .ok()?;
    let answer = tokio::time::timeout(
        Duration::from_secs(prompt::TIMEOUT_SECS as u64 + 5),
        async {
            loop {
                // A server closes the notification right after it reports the click. The
                // click is looked at first, so that close is not taken for an ignore.
                tokio::select! {
                    biased;
                    Some(sig) = invoked.next() => {
                        if let Ok(args) = sig.args() {
                            if args.id == id {
                                let _ = notes.close_notification(id).await;
                                return Some(args.action_key.to_string());
                            }
                        }
                    }
                    Some(sig) = closed.next() => {
                        if let Ok(args) = sig.args() {
                            if args.id == id {
                                return None;
                            }
                        }
                    }
                }
            }
        },
    )
    .await;
    if answer.is_err() {
        // Unanswered in time. Left alone it would sit in the server's list with dead buttons.
        let _ = notes.close_notification(id).await;
    }
    answer.ok().flatten()
}

async fn watch_capabilities(notes: NotificationsProxy<'_>, tx: mpsc::UnboundedSender<Cmd>) {
    loop {
        let ok = notes
            .get_capabilities()
            .await
            .map(|caps| caps.iter().any(|c| c == "actions"))
            .unwrap_or(false);
        if !ok {
            eprintln!("bledropd: notification server has no actions; not advertising");
        }
        if tx.send(Cmd::CanPrompt(ok)).is_err() {
            break;
        }
        tokio::time::sleep(Duration::from_secs(15)).await;
    }
}

/// Omarchy / Hyprland often leave logind LockedHint=false while the screen is
/// locked. Event socket `lock>>` / `unlock>>` fills that gap.
static HYPR_LOCKED: AtomicBool = AtomicBool::new(false);

async fn watch_session(tx: mpsc::UnboundedSender<Cmd>) {
    let opened = async {
        let conn = zbus::Connection::system().await?;
        let mgr = LoginManagerProxy::new(&conn).await?;
        zbus::Result::Ok((conn, mgr))
    };
    let (conn, mgr) = match opened.await {
        Ok(pair) => pair,
        Err(e) => {
            eprintln!("bledropd: logind unavailable ({e})");
            let _ = tx.send(Cmd::Session {
                active: false,
                locked: true,
            });
            return;
        }
    };
    tokio::spawn(watch_hyprland_lock(tx.clone()));
    let uid = nix::unistd::Uid::current().as_raw();
    loop {
        let (active, mut locked) = session_flags(&mgr, &conn, uid).await;
        if HYPR_LOCKED.load(Ordering::Relaxed) {
            locked = true;
        }
        if tx.send(Cmd::Session { active, locked }).is_err() {
            break;
        }
        tokio::time::sleep(Duration::from_secs(2)).await;
    }
}

/// Subscribe to Hyprland lock state (SPEC §10 / desk Mode).
///
/// Omarchy's ext-session-lock path often never emits socket2 `lock>>` /
/// `unlock>>`, so we also poll `omarchy-hyprland-session-locked` (hyprctl
/// monitors `solitaryBlockedBy` contains LOCK).
async fn watch_hyprland_lock(tx: mpsc::UnboundedSender<Cmd>) {
    tokio::spawn(poll_omarchy_session_lock(tx.clone()));
    let Some(sig) = std::env::var_os("HYPRLAND_INSTANCE_SIGNATURE") else {
        return;
    };
    let runtime = std::env::var_os("XDG_RUNTIME_DIR").unwrap_or_else(|| "/run/user/1000".into());
    let path = PathBuf::from(runtime)
        .join("hypr")
        .join(sig)
        .join(".socket2.sock");
    loop {
        match tokio::net::UnixStream::connect(&path).await {
            Ok(stream) => {
                eprintln!(
                    "bledropd: watching Hyprland lock events at {}",
                    path.display()
                );
                if watch_hyprland_stream(stream, &tx).await.is_err() {
                    // Do not clear HYPR_LOCKED — the poller may still see LOCK.
                }
            }
            Err(e) => {
                // Not Hyprland, or signature stale — retry quietly.
                if std::env::var_os("BLEDROP_DEBUG_HYPR").is_some() {
                    eprintln!("bledropd: Hyprland socket {}: {e}", path.display());
                }
            }
        }
        tokio::time::sleep(Duration::from_secs(5)).await;
    }
}

/// Exit 0 from `omarchy-hyprland-session-locked` means the compositor holds an
/// ext-session-lock (Omarchy lock screen). Exit 1 is unlocked. Exit 2 is
/// undetermined — Omarchy treats that as unlocked (helper docs). Missing
/// binary → fall back to `hyprctl -j monitors` looking for LOCK.
fn omarchy_session_locked_now() -> Option<bool> {
    // Harness / recovery: Hyprland can leave LOCK stuck in solitaryBlockedBy
    // after a dead lock client; Omarchy then refuses shell restart.
    if std::env::var_os("BLEDROP_IGNORE_LOCK").is_some() {
        return Some(false);
    }
    if let Ok(status) = Command::new("omarchy-hyprland-session-locked").status() {
        if let Some(code) = status.code() {
            return match code {
                0 => Some(true),
                // 1 unlocked; 2 undetermined → unlocked per omarchy helper.
                1 | 2 => Some(false),
                _ => None,
            };
        }
    }
    let output = Command::new("hyprctl")
        .args(["-j", "monitors"])
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let json = String::from_utf8_lossy(&output.stdout);
    // Match the omarchy helper: any monitor with LOCK in solitaryBlockedBy.
    Some(json.contains("\"LOCK\""))
}

async fn poll_omarchy_session_lock(tx: mpsc::UnboundedSender<Cmd>) {
    let mut last: Option<bool> = None;
    loop {
        if let Some(locked) = omarchy_session_locked_now() {
            if last != Some(locked) {
                if last.is_some() || locked {
                    eprintln!(
                        "bledropd: Omarchy session lock {}",
                        if locked { "on" } else { "off" }
                    );
                }
                last = Some(locked);
                HYPR_LOCKED.store(locked, Ordering::Relaxed);
                let _ = tx.send(Cmd::Session {
                    active: true,
                    locked,
                });
            }
        }
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
}

/// Hyprland socket2 lines look like `lock>>` / `unlock>>` (optional payload).
fn hyprland_lock_event(line: &str) -> Option<bool> {
    match line.split(">>").next().unwrap_or("") {
        "lock" => Some(true),
        "unlock" => Some(false),
        _ => None,
    }
}

async fn watch_hyprland_stream(
    stream: tokio::net::UnixStream,
    tx: &mpsc::UnboundedSender<Cmd>,
) -> io::Result<()> {
    use tokio::io::{AsyncBufReadExt, BufReader};
    let mut lines = BufReader::new(stream).lines();
    while let Some(line) = lines.next_line().await? {
        let Some(locked) = hyprland_lock_event(&line) else {
            continue;
        };
        HYPR_LOCKED.store(locked, Ordering::Relaxed);
        let _ = tx.send(Cmd::Session {
            active: true,
            locked,
        });
    }
    Ok(())
}

async fn session_flags(
    mgr: &LoginManagerProxy<'_>,
    conn: &zbus::Connection,
    uid: u32,
) -> (bool, bool) {
    let sessions = match mgr.list_sessions().await {
        Ok(s) => s,
        Err(_) => return (false, true),
    };
    let mut saw = false;
    let mut active = false;
    let mut locked = false;
    for (_id, user, _name, _seat, path) in sessions {
        if user != uid {
            continue;
        }
        let Ok(proxy) = LoginSessionProxy::builder(conn)
            .path(path)
            .unwrap()
            .build()
            .await
        else {
            continue;
        };
        let kind = proxy.kind().await.unwrap_or_default();
        if kind != "wayland" && kind != "x11" {
            continue;
        }
        saw = true;
        if proxy.active().await.unwrap_or(false) {
            active = true;
            locked = proxy.locked_hint().await.unwrap_or(false);
            break;
        }
    }
    if !saw {
        (false, true)
    } else {
        (active, locked)
    }
}

async fn computer_name() -> String {
    if let Ok(conn) = zbus::Connection::system().await {
        if let Ok(host) = Hostname1Proxy::new(&conn).await {
            if let Ok(pretty) = host.pretty_hostname().await {
                if !pretty.is_empty() {
                    return pretty;
                }
            }
            if let Ok(name) = host.static_hostname().await {
                if !name.is_empty() {
                    return name;
                }
            }
        }
    }
    fs::read_to_string("/proc/sys/kernel/hostname")
        .unwrap_or_else(|_| "Linux".into())
        .trim()
        .to_string()
}

fn read_config(path: &Path) -> (bool, bool) {
    let Ok(text) = fs::read_to_string(path) else {
        return (false, false);
    };
    let Ok(v) = serde_json::from_str::<serde_json::Value>(&text) else {
        return (false, false);
    };
    (
        v.get("receive").and_then(|x| x.as_bool()).unwrap_or(false),
        v.get("login").and_then(|x| x.as_bool()).unwrap_or(false),
    )
}

fn write_config(path: &Path, receive: bool, login: bool) -> Result<(), String> {
    let body = format!("{{\"receive\":{receive},\"login\":{login}}}\n");
    write_private(path, body.as_bytes())
}

const ALREADY_RUNNING: &str = "already running";

/// Whether systemd started this very process. Anything launched from a desktop that is
/// itself a unit inherits INVOCATION_ID, so that variable cannot tell.
fn started_by_unit() -> bool {
    std::env::var("SYSTEMD_EXEC_PID").is_ok_and(|pid| pid == std::process::id().to_string())
}

async fn show_running() -> zbus::Result<()> {
    let conn = zbus::Connection::session().await?;
    ReceiverClientProxy::new(&conn).await?.show().await
}

/// Whether the desktop draws tray icons. Stock GNOME does not.
async fn has_tray_host(session: &zbus::Connection) -> bool {
    let Ok(bus) = zbus::fdo::DBusProxy::new(session).await else {
        return false;
    };
    let Ok(name) = zbus::names::BusName::try_from("org.kde.StatusNotifierWatcher") else {
        return false;
    };
    bus.name_has_owner(name).await.unwrap_or(false)
}

/// The state and the switches of the tray menu as a notification, for a desktop that
/// draws no tray icon. A click does what the state calls for: turn on, or resume.
async fn show_card(
    notes: NotificationsProxy<'static>,
    tx: mpsc::UnboundedSender<Cmd>,
    mode: Mode,
    name: String,
    key: String,
) {
    let lang = language();
    let actions: Actions = match mode {
        Mode::Off => &[("default", "card.turnOn"), ("on", "card.turnOn")],
        Mode::Paused => &[
            ("default", "tray.resume"),
            ("resume", "tray.resume"),
            ("off", "card.turnOff"),
        ],
        _ => &[("pause", "tray.pause"), ("off", "card.turnOff")],
    };
    let body = lang.t("tray.key", &[("key", &key)]);
    let action = ask(
        &notes,
        &mode.headline(&name),
        &body,
        &labelled(lang, actions),
    )
    .await;
    let cmd = match (action.as_deref(), mode) {
        (Some("on"), _) | (Some("default"), Mode::Off) => Cmd::SetReceive(true),
        (Some("resume"), _) | (Some("default"), Mode::Paused) => Cmd::Resume,
        (Some("off"), _) => Cmd::SetReceive(false),
        (Some("pause"), _) => Cmd::Pause(PAUSE_SECS),
        _ => return,
    };
    let _ = tx.send(cmd);
}

fn lock_file(path: &Path) -> Result<nix::fcntl::Flock<std::fs::File>, String> {
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .mode(0o600)
        .open(path)
        .map_err(|e| e.to_string())?;
    nix::fcntl::Flock::lock(file, nix::fcntl::FlockArg::LockExclusiveNonblock).map_err(
        |(_, err)| {
            if err == nix::errno::Errno::EWOULDBLOCK {
                ALREADY_RUNNING.into()
            } else {
                err.to_string()
            }
        },
    )
}

/// Path recorded in the user unit. Linux appends " (deleted)" to
/// `/proc/self/exe` after the file is replaced, and an unquoted space
/// becomes a second ExecStart argument.
fn exe_for_unit(mut path: PathBuf) -> PathBuf {
    let stripped = path
        .file_name()
        .and_then(|s| s.to_str())
        .and_then(|name| name.strip_suffix(" (deleted)"))
        .map(str::to_string);
    if let Some(stripped) = stripped {
        path.set_file_name(stripped);
    }
    path
}

fn set_login(on: bool) -> Result<(), String> {
    let exe = exe_for_unit(std::env::current_exe().map_err(|e| e.to_string())?);
    let dir = identity::config_home().join("systemd/user");
    fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let unit = dir.join("bledrop.service");
    let body = format!(
        "[Unit]\nDescription=bledrop receiver\nPartOf=graphical-session.target\nAfter=graphical-session.target\n\n[Service]\nExecStart=\"{}\"\nRestart=on-failure\nRestartSec=5\n\n[Install]\nWantedBy=graphical-session.target\n",
        exe.display()
    );
    fs::write(&unit, body).map_err(|e| e.to_string())?;
    let reload = Command::new("systemctl")
        .args(["--user", "daemon-reload"])
        .status()
        .map_err(|e| e.to_string())?;
    if !reload.success() {
        return Err("systemctl --user daemon-reload failed".into());
    }
    // Xfce never reaches graphical-session.target, seen on Xfce 4.20, so there the unit
    // is not pulled in. Every desktop runs the autostart entries, and this one starts
    // the same unit, which does nothing where the target already started it.
    let autostart = identity::config_home().join("autostart");
    let entry = autostart.join("bledrop-login.desktop");
    if on {
        fs::create_dir_all(&autostart).map_err(|e| e.to_string())?;
        fs::write(
            &entry,
            "[Desktop Entry]\nType=Application\nName=Sidepass\nExec=systemctl --user start bledrop.service\nNoDisplay=true\n",
        )
        .map_err(|e| e.to_string())?;
    } else {
        let _ = fs::remove_file(&entry);
    }
    let action = if on { "enable" } else { "disable" };
    let status = Command::new("systemctl")
        .args(["--user", action, "bledrop.service"])
        .status()
        .map_err(|e| e.to_string())?;
    if status.success() {
        Ok(())
    } else {
        Err(format!("systemctl --user {action} bledrop.service failed"))
    }
}

/// Puts `text` on the clipboard. A `secret` is marked sensitive, which is the hint a
/// password manager sets: a clipboard history, Omarchy's included, then keeps no copy of it.
/// A wl-copy too old to know the mark copies without it, and xclip has no such mark.
fn copy_text(text: &str, secret: bool) -> bool {
    let marked: &[&str] = &["wl-copy", "--sensitive"];
    let plain: &[&[&str]] = &[&["wl-copy"], &["xclip", "-selection", "clipboard"]];
    let candidates = secret
        .then_some(marked)
        .into_iter()
        .chain(plain.iter().copied());
    for cmd in candidates {
        if !on_path(cmd[0]) {
            continue;
        }
        let mut launch = Command::new(cmd[0]);
        launch.args(&cmd[1..]).stdin(std::process::Stdio::piped());
        apply_gui_env(&mut launch);
        let mut child = match launch.spawn() {
            Ok(c) => c,
            Err(_) => continue,
        };
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(text.as_bytes());
        }
        if child.wait().is_ok_and(|status| status.success()) {
            return true;
        }
    }
    eprintln!("bledropd: no wl-copy or xclip, or neither worked; message not copied");
    false
}

/// Whether the clipboard holds a clip a password manager marked: the `x-kde-passwordManagerHint`
/// type, which `wl-copy --sensitive` and KeePassXC set and Omarchy's clipboard history skips.
/// Reads only the types. X11 has no such mark.
fn clipboard_marked_secret() -> bool {
    if !on_path("wl-paste") {
        return false;
    }
    Command::new("wl-paste")
        .arg("--list-types")
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()
        .is_ok_and(|out| {
            out.status.success() && marked_secret(&String::from_utf8_lossy(&out.stdout))
        })
}

/// Whether `types`, one MIME type a line as `wl-paste --list-types` gives them, carry the mark.
fn marked_secret(types: &str) -> bool {
    types
        .lines()
        .any(|t| t.trim() == "x-kde-passwordManagerHint")
}

/// The clipboard as text, without the newline wl-paste would add.
fn paste() -> Option<String> {
    let candidates: &[&[&str]] = &[
        &["wl-paste", "--no-newline", "--type", "text"],
        &["xclip", "-o", "-selection", "clipboard"],
    ];
    for cmd in candidates {
        if !on_path(cmd[0]) {
            continue;
        }
        let Ok(out) = Command::new(cmd[0])
            .args(&cmd[1..])
            .stdin(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .output()
        else {
            continue;
        };
        return out
            .status
            .success()
            .then(|| String::from_utf8_lossy(&out.stdout).into_owned());
    }
    None
}

fn open_url(url: &str) {
    if !protocol::is_openable_url(url) {
        eprintln!("bledropd: Open refused (not an https URL bledrop may open)");
        return;
    }
    xdg_open(url.as_ref());
}

/// Opens a link from a trusted sender: the trusted-sender allowlist (`SPEC.md` §7.2).
fn open_trusted_url(url: &str) {
    if protocol::trusted_open(url).is_none() {
        eprintln!("bledropd: Open refused (not a URL a trusted sender's link may open)");
        return;
    }
    xdg_open(url.as_ref());
}

/// Shows the folder files were saved to in the desktop's file manager.
fn open_folder(dir: &Path) {
    xdg_open(dir.as_os_str());
}

fn xdg_open(what: &std::ffi::OsStr) {
    if !on_path("xdg-open") {
        eprintln!("bledropd: Open failed (xdg-open not on PATH)");
        return;
    }
    let mut cmd = Command::new("xdg-open");
    cmd.arg(what)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null());
    apply_gui_env(&mut cmd);
    if let Err(e) = cmd.spawn() {
        eprintln!("bledropd: Open failed to start xdg-open ({e})");
    }
}

/// Prefer the compositor when this process was started without one (ssh deploy).
fn apply_gui_env(cmd: &mut Command) {
    if std::env::var_os("WAYLAND_DISPLAY").is_none() {
        if let Ok(runtime) = std::env::var("XDG_RUNTIME_DIR") {
            for name in ["wayland-1", "wayland-0"] {
                if std::path::Path::new(&runtime).join(name).exists() {
                    cmd.env("WAYLAND_DISPLAY", name);
                    break;
                }
            }
        }
    }
    if std::env::var_os("DISPLAY").is_none() && std::path::Path::new("/tmp/.X11-unix/X0").exists() {
        cmd.env("DISPLAY", ":0");
    }
}

fn on_path(name: &str) -> bool {
    let Some(path) = std::env::var_os("PATH") else {
        return false;
    };
    std::env::split_paths(&path).any(|dir| dir.join(name).is_file())
}

struct TrayModel {
    tx: mpsc::UnboundedSender<Cmd>,
    name: String,
    fingerprint: String,
    mode: Mode,
    login: bool,
    sending: Option<String>,
    board: Arc<progress::Board>,
}

fn tray_note(label: String) -> ksni::MenuItem<TrayModel> {
    ksni::MenuItem::Standard(ksni::menu::StandardItem {
        label,
        enabled: false,
        ..Default::default()
    })
}

fn tray_send(label: &str, cmd: Cmd) -> ksni::MenuItem<TrayModel> {
    ksni::MenuItem::Standard(ksni::menu::StandardItem {
        label: label.into(),
        activate: Box::new(move |this: &mut TrayModel| {
            let _ = this.tx.send(cmd.clone());
        }),
        ..Default::default()
    })
}

impl ksni::Tray for TrayModel {
    fn id(&self) -> String {
        "bledrop".into()
    }

    fn title(&self) -> String {
        APP_NAME.into()
    }

    /// The shared mark, and the struck one whenever a phone cannot reach this PC now.
    fn icon_name(&self) -> String {
        if self.mode == Mode::Advertising {
            "bledrop-symbolic"
        } else {
            "bledrop-off-symbolic"
        }
        .into()
    }

    fn tool_tip(&self) -> ksni::ToolTip {
        ksni::ToolTip {
            title: self.mode.headline(&self.name),
            description: tr_with("tray.key", &[("key", &self.fingerprint)]),
            ..Default::default()
        }
    }

    fn menu(&self) -> Vec<ksni::MenuItem<Self>> {
        let headline = match &self.sending {
            Some(step) => step.clone(),
            None => self.mode.headline(&self.name),
        };
        let mut items = vec![
            tray_note(headline),
            tray_note(tr_with("tray.key", &[("key", &self.fingerprint)])),
        ];
        items.extend(self.board.summaries().into_iter().map(tray_note));
        items.push(ksni::MenuItem::Separator);
        items.push(ksni::MenuItem::Checkmark(ksni::menu::CheckmarkItem {
            label: tr("tray.receive"),
            checked: self.mode != Mode::Off,
            activate: Box::new(|this| {
                let _ = this.tx.send(Cmd::SetReceive(this.mode == Mode::Off));
            }),
            ..Default::default()
        }));
        match self.mode {
            Mode::Paused => items.push(tray_send(&tr("tray.resume"), Cmd::Resume)),
            Mode::Advertising => items.push(tray_send(&tr("tray.pause"), Cmd::Pause(PAUSE_SECS))),
            _ => {}
        }
        items.push(ksni::MenuItem::Checkmark(ksni::menu::CheckmarkItem {
            label: tr("tray.login"),
            checked: self.login,
            activate: Box::new(|this| {
                let _ = this.tx.send(Cmd::SetLogin(!this.login));
            }),
            ..Default::default()
        }));
        items.push(ksni::MenuItem::Standard(ksni::menu::StandardItem {
            label: tr("tray.sendClipboard"),
            enabled: self.sending.is_none(),
            activate: Box::new(|this: &mut TrayModel| {
                let _ = this.tx.send(Cmd::SendClipboard);
            }),
            ..Default::default()
        }));
        items.push(ksni::MenuItem::Standard(ksni::menu::StandardItem {
            label: tr("tray.sendSecret"),
            enabled: self.sending.is_none(),
            activate: Box::new(|this: &mut TrayModel| {
                let _ = this.tx.send(Cmd::SendSecret);
            }),
            ..Default::default()
        }));
        items.push(ksni::MenuItem::Standard(ksni::menu::StandardItem {
            label: tr("tray.sendFiles"),
            enabled: self.sending.is_none(),
            activate: Box::new(|this: &mut TrayModel| {
                let _ = this.tx.send(Cmd::SendFiles);
            }),
            ..Default::default()
        }));
        items.push(ksni::MenuItem::Separator);
        items.push(tray_send(&tr("tray.quit"), Cmd::Quit));
        items
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn downloads_follow_the_desktops_folder() {
        let home = Path::new("/home/akyl");
        let dirs = "# written by xdg-user-dirs-update\nXDG_DESKTOP_DIR=\"$HOME/Desktop\"\nXDG_DOWNLOAD_DIR=\"$HOME/Téléchargements\"\n";
        assert_eq!(
            xdg_download_dir(dirs, home),
            Some(PathBuf::from("/home/akyl/Téléchargements"))
        );
        assert_eq!(
            xdg_download_dir("XDG_DOWNLOAD_DIR=\"/data/in\"", home),
            Some(PathBuf::from("/data/in"))
        );
    }

    #[test]
    fn a_missing_or_turned_off_download_folder_falls_back() {
        let home = Path::new("/home/akyl");
        // Turned off: set to the home folder itself.
        assert_eq!(xdg_download_dir("XDG_DOWNLOAD_DIR=\"$HOME\"", home), None);
        assert_eq!(xdg_download_dir("XDG_DOWNLOAD_DIR=\"$HOME/\"", home), None);
        assert_eq!(
            xdg_download_dir("XDG_DESKTOP_DIR=\"$HOME/Desktop\"", home),
            None
        );
        assert_eq!(
            xdg_download_dir("#XDG_DOWNLOAD_DIR=\"$HOME/Old\"", home),
            None
        );
        // Not a form the spec allows: unquoted, or relative.
        assert_eq!(
            xdg_download_dir("XDG_DOWNLOAD_DIR=$HOME/Downloads", home),
            None
        );
        assert_eq!(
            xdg_download_dir("XDG_DOWNLOAD_DIR=\"Downloads\"", home),
            None
        );
    }

    #[test]
    fn pairing_and_prompt_cards_stay_until_answered() {
        let hints = staying(picture());
        assert_eq!(hints.get("urgency"), Some(&zbus::zvariant::Value::U8(2)));
        assert!(hints.contains_key("image-path") || hints.contains_key("desktop-entry"));
    }

    #[test]
    fn a_server_that_draws_the_default_shows_each_answer_once() {
        let link = ["default", "Open", "copy", "Copy", "open", "Open"];
        assert_eq!(without_repeats(&link), ["default", "Open", "copy", "Copy"]);
        assert_eq!(
            without_repeats(&["default", "Copy", "copy", "Copy"]),
            ["default", "Copy"]
        );
        let changed = ["ignore", "Ignore", "copy", "Copy"];
        assert_eq!(without_repeats(&changed), changed);
        assert!(draws_default("Xfce Notify Daemon") && !draws_default("gnome-shell"));
    }

    #[test]
    fn a_click_does_the_default_and_a_close_ignores() {
        let en = strings::english();
        let link = prompt_actions(Opens::OnClick, false);
        assert_eq!(
            labelled(en, link),
            ["default", "Open", "copy", "Copy", "open", "Open"]
        );
        assert_eq!(
            prompt_choice(Some("default"), Opens::OnClick, false),
            "open"
        );
        assert_eq!(prompt_choice(Some("open"), Opens::OnClick, false), "open");
        assert_eq!(prompt_choice(Some("open"), Opens::No, false), "ignore");
        assert_eq!(prompt_choice(Some("copy"), Opens::OnClick, false), "copy");

        // A link that opens only because its sender is trusted takes the Open button.
        let trusted = prompt_actions(Opens::OnButton, false);
        assert_eq!(
            labelled(en, trusted),
            ["default", "Copy", "copy", "Copy", "open", "Open"]
        );
        assert_eq!(
            prompt_choice(Some("default"), Opens::OnButton, false),
            "copy"
        );
        assert_eq!(prompt_choice(Some("open"), Opens::OnButton, false), "open");

        let text = prompt_actions(Opens::No, false);
        assert_eq!(labelled(en, text), ["default", "Copy", "copy", "Copy"]);
        assert_eq!(prompt_choice(Some("default"), Opens::No, false), "copy");
        assert_eq!(prompt_choice(Some("copy"), Opens::No, false), "copy");

        for open in [Opens::OnClick, Opens::OnButton, Opens::No] {
            assert_eq!(prompt_choice(None, open, false), "ignore");
            assert_eq!(prompt_choice(Some("ignore"), open, false), "ignore");
        }
        assert!(
            transfer_accepted(Some("default"), false) && transfer_accepted(Some("accept"), false)
        );
        assert!(!transfer_accepted(None, false) && !transfer_accepted(Some("ignore"), false));
        assert_eq!(
            labelled(en, transfer_actions(false)),
            ["default", "Accept", "accept", "Accept"]
        );
        // Another language changes the labels and never the keys the choice is read from.
        let ja = strings::lang("ja");
        assert_eq!(
            labelled(ja, link),
            ["default", "開く", "copy", "コピー", "open", "開く"]
        );
    }

    #[test]
    fn a_failed_fetch_is_told_in_the_users_words() {
        let en = strings::english();
        let told = |why| en.t(fetch_reason(&protocol::ProtocolError(why)), &[]);
        assert_eq!(told("HTTP fetch failed"), "Couldn't reach the sender.");
        assert_eq!(told("could not write file"), "Couldn't save the files.");
        assert_eq!(
            told("bulk authentication failed"),
            "Arrived damaged. Nothing was kept."
        );
        assert_eq!(
            told("anything the core may say later"),
            "Arrived damaged. Nothing was kept."
        );
    }

    #[test]
    fn a_changed_key_is_never_taken_by_a_click_on_the_card() {
        for open in [Opens::OnClick, Opens::OnButton, Opens::No] {
            let actions = prompt_actions(open, true);
            assert!(!actions.iter().any(|(key, _)| *key == "default"));
            // A server that reports a click the prompt did not offer is not obeyed.
            assert_eq!(prompt_choice(Some("default"), open, true), "ignore");
            assert_eq!(prompt_choice(Some("copy"), open, true), "copy");
        }
        assert!(
            !transfer_accepted(Some("default"), true) && transfer_accepted(Some("accept"), true)
        );
        let actions = transfer_actions(true);
        assert!(!actions.iter().any(|(key, _)| *key == "default"));
        assert!(actions.iter().any(|(key, _)| *key == "accept"));
    }

    #[test]
    fn plugin_root_is_the_folder_above_bin() {
        assert_eq!(
            plugin_root_of(Path::new(
                "/home/u/.config/omarchy/plugins/p/bin/bledropd.x86_64"
            )),
            Some(PathBuf::from("/home/u/.config/omarchy/plugins/p"))
        );
        assert_eq!(plugin_root_of(Path::new("/opt/bledropd")), None);
    }

    #[test]
    fn unit_path_drops_deleted_suffix() {
        let path = exe_for_unit(PathBuf::from(
            "/home/akyl/.config/omarchy/plugins/org.bledrop.receiver/bin/bledropd (deleted)",
        ));
        assert_eq!(
            path,
            PathBuf::from("/home/akyl/.config/omarchy/plugins/org.bledrop.receiver/bin/bledropd")
        );
        let plain = exe_for_unit(PathBuf::from("/usr/bin/bledropd"));
        assert_eq!(plain, PathBuf::from("/usr/bin/bledropd"));
    }

    #[test]
    fn status_lists_every_key_in_order() {
        let mut state = live_state();
        state.login = true;
        assert_eq!(
            state.status(),
            "name=akyl\nkey=68f53e51\nreceive=true\nlogin=true\nlocked=false\nsession=true\ncan_prompt=true\npaused=false\nadvertising=true"
        );
    }

    #[test]
    fn config_round_trips_and_bad_files_read_as_off() {
        let dir = std::env::temp_dir().join(format!("bledrop-config-{}", std::process::id()));
        let path = dir.join("desktop.json");
        assert_eq!(read_config(&path), (false, false));
        write_config(&path, true, false).unwrap();
        assert_eq!(
            fs::read_to_string(&path).unwrap(),
            "{\"receive\":true,\"login\":false}\n"
        );
        assert_eq!(read_config(&path), (true, false));
        write_config(&path, false, true).unwrap();
        assert_eq!(read_config(&path), (false, true));
        assert!(!dir.join("desktop.json.tmp").exists());
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        fs::write(&path, "{\"receive\":\"yes\",\"login\":1}").unwrap();
        assert_eq!(read_config(&path), (false, false));
        fs::write(&path, "{\"receive\":tr").unwrap();
        assert_eq!(read_config(&path), (false, false));
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn on_off_takes_only_those_words() {
        assert_eq!(on_off(Some("on")), Ok(true));
        assert_eq!(on_off(Some("off")), Ok(false));
        for bad in [None, Some("ON"), Some("1"), Some("")] {
            assert_eq!(on_off(bad), Err("bledropd: expected on or off".to_string()));
        }
    }

    fn live_state() -> State {
        State {
            receive: true,
            login: false,
            session_active: true,
            locked: false,
            can_prompt: true,
            pause_until: None,
            pause_gen: 0,
            name: "akyl".into(),
            fingerprint: "68f53e51".into(),
            sending: None,
        }
    }

    #[test]
    fn mode_names_the_first_gate_that_stops_advertising() {
        let mut state = live_state();
        assert_eq!(state.mode(), Mode::Advertising);
        assert!(state.status().ends_with("paused=false\nadvertising=true"));
        state.can_prompt = false;
        assert_eq!(state.mode(), Mode::NoPrompt);
        state.session_active = false;
        assert_eq!(state.mode(), Mode::Away);
        state.locked = true;
        assert_eq!(state.mode(), Mode::Locked);
        state.pause_until = Some(Instant::now() + Duration::from_secs(60));
        assert_eq!(state.mode(), Mode::Paused);
        assert!(state.status().ends_with("paused=true\nadvertising=false"));
        state.receive = false;
        assert_eq!(state.mode(), Mode::Off);
    }

    #[test]
    fn hyprland_socket2_lock_lines_toggle_locked() {
        assert_eq!(hyprland_lock_event("lock>>"), Some(true));
        assert_eq!(hyprland_lock_event("unlock>>"), Some(false));
        assert_eq!(hyprland_lock_event("lock>>0"), Some(true));
        assert_eq!(hyprland_lock_event("activewindow>>foo,bar"), None);
        assert_eq!(hyprland_lock_event(""), None);
    }

    fn tray(mode: Mode) -> (TrayModel, mpsc::UnboundedReceiver<Cmd>) {
        let (tx, rx) = mpsc::unbounded_channel();
        let model = TrayModel {
            tx,
            name: "akyl".into(),
            fingerprint: "68f53e51".into(),
            mode,
            login: false,
            sending: None,
            board: progress::Board::new(),
        };
        (model, rx)
    }

    fn labels(model: &TrayModel) -> Vec<String> {
        use ksni::Tray;
        model
            .menu()
            .into_iter()
            .filter_map(|item| match item {
                ksni::MenuItem::Standard(item) => Some(item.label),
                ksni::MenuItem::Checkmark(item) => Some(item.label),
                _ => None,
            })
            .collect()
    }

    fn click(model: &mut TrayModel, label: &str) -> bool {
        use ksni::Tray;
        for item in model.menu() {
            let activate = match item {
                ksni::MenuItem::Standard(item) if item.label == label => item.activate,
                ksni::MenuItem::Checkmark(item) if item.label == label => item.activate,
                _ => continue,
            };
            activate(model);
            return true;
        }
        false
    }

    #[test]
    fn tray_offers_resume_only_while_paused() {
        let (mut paused, mut rx) = tray(Mode::Paused);
        assert_eq!(labels(&paused)[..2], ["akyl · Paused", "Key 68f53e51"]);
        assert!(!click(&mut paused, "Pause for 15 minutes"));
        assert!(click(&mut paused, "Resume"));
        assert!(matches!(rx.try_recv(), Ok(Cmd::Resume)));

        let (mut live, mut rx) = tray(Mode::Advertising);
        assert_eq!(labels(&live)[0], "Receiving as akyl");
        assert!(!click(&mut live, "Resume"));
        assert!(click(&mut live, "Pause for 15 minutes"));
        assert!(matches!(rx.try_recv(), Ok(Cmd::Pause(PAUSE_SECS))));

        let (locked, _) = tray(Mode::Locked);
        let shown = labels(&locked);
        assert_eq!(shown[0], "akyl · Screen is locked");
        assert!(!shown
            .iter()
            .any(|l| l == "Resume" || l.starts_with("Pause")));
    }

    #[test]
    fn tray_receive_switch_follows_mode() {
        let (mut off, mut rx) = tray(Mode::Off);
        assert_eq!(labels(&off)[0], "akyl · Receiving is off");
        assert!(click(&mut off, "Receive"));
        assert!(matches!(rx.try_recv(), Ok(Cmd::SetReceive(true))));

        let (mut away, mut rx) = tray(Mode::Away);
        assert!(click(&mut away, "Receive"));
        assert!(matches!(rx.try_recv(), Ok(Cmd::SetReceive(false))));
    }

    #[test]
    fn a_send_leaves_the_receiver_on_air_in_status() {
        let mut state = live_state();
        state.sending = Some("Sending to Mac…".into());
        assert_eq!(state.mode(), Mode::Advertising);
        assert!(state.wanted());
        assert!(state.status().ends_with("paused=false\nadvertising=true"));
    }

    #[test]
    fn a_password_managers_mark_makes_the_clipboard_a_secret() {
        assert!(marked_secret(
            "text/plain;charset=utf-8\nx-kde-passwordManagerHint\nTEXT\n"
        ));
        assert!(!marked_secret("text/plain;charset=utf-8\nUTF8_STRING\n"));
        assert!(!marked_secret(""));
    }

    #[test]
    fn tray_sends_the_clipboard() {
        let (mut live, mut rx) = tray(Mode::Off);
        assert!(click(&mut live, "Send clipboard…"));
        assert!(matches!(rx.try_recv(), Ok(Cmd::SendClipboard)));
    }

    #[test]
    fn tray_sends_a_secret_once_at_a_time() {
        use ksni::Tray;
        let (mut live, mut rx) = tray(Mode::Off);
        assert!(click(&mut live, "Send clipboard as secret…"));
        assert!(matches!(rx.try_recv(), Ok(Cmd::SendSecret)));

        live.sending = Some("Looking for receivers…".into());
        assert_eq!(labels(&live)[0], "Looking for receivers…");
        let item = live.menu().into_iter().find_map(|item| match item {
            ksni::MenuItem::Standard(item) if item.label == "Send clipboard as secret…" => {
                Some(item)
            }
            _ => None,
        });
        assert!(!item.unwrap().enabled);
    }

    #[test]
    fn tray_lists_transfers_under_the_key() {
        let (live, _) = tray(Mode::Advertising);
        let row = live.board.open_fetch(
            200,
            progress::Meta {
                from: "Pixel".into(),
                kind: "files".into(),
                count: 1,
                label: "shot.jpg".into(),
            },
        );
        row.set(50);
        assert_eq!(labels(&live)[2], "shot.jpg 25%");
        drop(row);
        assert_eq!(labels(&live)[2], "Receive");
    }
}

fn spawn_tray(
    id: &Identity,
    shown: &str,
    mode: Mode,
    login: bool,
    tx: mpsc::UnboundedSender<Cmd>,
    board: Arc<progress::Board>,
) -> ksni::Handle<TrayModel> {
    let service = ksni::TrayService::new(TrayModel {
        tx,
        name: id.name.clone(),
        fingerprint: shown.to_string(),
        mode,
        login,
        sending: None,
        board,
    });
    let handle = service.handle();
    service.spawn();
    handle
}
