//! Prompts as Windows message boxes, each on its own thread: a message (Open / Copy / Ignore),
//! a files offer (Save / Ignore), and the pairing code (Cancel declines).

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

use bledrop_core::protocol;
use bledrop_core::v3::Payload;
use bledrop_host::{fetch, prompt};
use windows::core::{HSTRING, PCWSTR};
use windows::Win32::Foundation::{HANDLE, HWND, LPARAM, WPARAM};
use windows::Win32::System::DataExchange::{
    CloseClipboard, EmptyClipboard, OpenClipboard, RegisterClipboardFormatW, SetClipboardData,
};
use windows::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
use windows::Win32::System::Ole::CF_UNICODETEXT;
use windows::Win32::UI::Shell::ShellExecuteW;
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DestroyWindow, FindWindowW, MessageBoxW, PostMessageW, HWND_MESSAGE, IDCANCEL,
    IDNO, IDYES, MB_ICONINFORMATION, MB_OKCANCEL, MB_SETFOREGROUND, MB_TOPMOST, MB_YESNO,
    MB_YESNOCANCEL, MESSAGEBOX_RESULT, MESSAGEBOX_STYLE, SW_SHOWNORMAL, WINDOW_EX_STYLE,
    WINDOW_STYLE, WM_CLOSE,
};

/// How long a files offer's sender keeps serving it (`SPEC.md` §8.4).
const FILES_HOLD: std::time::Duration = std::time::Duration::from_secs(90);

fn ask(title: &str, text: &str, style: MESSAGEBOX_STYLE) -> MESSAGEBOX_RESULT {
    unsafe {
        MessageBoxW(
            None,
            &HSTRING::from(text),
            &HSTRING::from(title),
            style | MB_TOPMOST | MB_SETFOREGROUND | MB_ICONINFORMATION,
        )
    }
}

/// A note with OK only.
pub fn tell(title: &str, text: &str) {
    ask(title, text, MESSAGEBOX_STYLE(0));
}

/// Shows a message or a files offer on its own thread.
pub fn message(
    payload: Payload,
    paired: Option<(String, [u8; 16])>,
    bulk_key: Option<[u8; 32]>,
    coc: Option<fetch::CocFetch>,
    declined: Option<bledrop_host::declines::DeclineNote>,
    pairs_path: PathBuf,
) {
    let arrived = std::time::Instant::now();
    let rt = tokio::runtime::Handle::current();
    std::thread::spawn(move || {
        let id = paired.as_ref().map(|(_, id)| hex::encode(&id[..4]));
        let (kind, from, body) = match payload {
            Payload::Text { from, body } => (protocol::TYPE_TEXT, from, body),
            Payload::Url { from, body } => (protocol::TYPE_URL, from, body),
            Payload::Secret { from, body } => (protocol::TYPE_SECRET, from, body),
            Payload::Files { from, items, at } => {
                let Some(key) = bulk_key else { return };
                return files(
                    &rt,
                    paired,
                    id,
                    from,
                    items,
                    at,
                    key,
                    coc,
                    declined,
                    &pairs_path,
                    arrived,
                );
            }
            Payload::Pair { .. } => return,
        };
        let sender = paired.as_ref().map_or(from, |(name, _)| name.clone());
        let unpaired = paired.is_none();
        let msg = protocol::Message {
            sender,
            kind: kind.to_string(),
            body,
        };
        let view = prompt::model(&msg, id.as_deref());
        // The title already says whether the sender is paired.
        let title = view.title.clone();
        let shown = view.body();
        // Open only where the shared model allows it (`SPEC.md` §7): an http link from an
        // unpaired sender, a local address or a site too long to show is copied, not opened,
        // as on every other platform. The body has already said "Can't open here".
        let choice = if kind == protocol::TYPE_URL && view.open {
            match ask(
                &title,
                &format!("{shown}\n\nYes: Open    No: Copy    Cancel: Ignore"),
                MB_YESNOCANCEL,
            ) {
                IDYES => "open",
                IDNO => "copy",
                _ => "ignore",
            }
        } else {
            match ask(
                &title,
                &format!("{shown}\n\nYes: Copy    No: Ignore"),
                MB_YESNO,
            ) {
                IDYES => "copy",
                _ => "ignore",
            }
        };
        eprintln!(
            "sidepass: user chose {choice} (v3 {kind}, paired={})",
            !unpaired
        );
        match choice {
            "open" if view.open => open_url(&msg.body),
            "copy" => copy(&msg.body, kind == protocol::TYPE_SECRET),
            _ => {
                if let Some(note) = &declined {
                    note.record();
                }
            }
        }
    });
}

#[allow(clippy::too_many_arguments)]
fn files(
    rt: &tokio::runtime::Handle,
    paired: Option<(String, [u8; 16])>,
    _id: Option<String>,
    from: String,
    items: Vec<bledrop_core::v3::FileItem>,
    at: Vec<String>,
    key: [u8; 32],
    coc: Option<fetch::CocFetch>,
    declined: Option<bledrop_host::declines::DeclineNote>,
    pairs_path: &std::path::Path,
    arrived: std::time::Instant,
) {
    let sender = paired.as_ref().map_or(from, |(name, _)| name.clone());
    let total: u64 = items.iter().map(|i| i.size).sum();
    let names: Vec<String> = items
        .iter()
        .take(5)
        .map(|i| format!("  {} ({})", i.name, size(i.size)))
        .collect();
    let more = if items.len() > 5 {
        format!("\n  and {} more", items.len() - 5)
    } else {
        String::new()
    };
    // Auto-accept (§8.5): only an offer over a pair's key, from a pair the user turned it on for.
    let auto = paired.as_ref().is_some_and(|(_, id)| {
        bledrop_host::pairs::get(pairs_path, id).is_some_and(|p| p.auto_files)
    });
    let accepted = auto || {
        let who = if paired.is_some() {
            format!("\"{sender}\"")
        } else {
            format!("an unpaired device \"{sender}\"")
        };
        let text = format!(
            "{who} wants to send {} file{} ({}):\n\n{}{more}\n\nSave them to Downloads?",
            items.len(),
            if items.len() == 1 { "" } else { "s" },
            size(total),
            names.join("\n")
        );
        ask("Sidepass: files", &text, MB_YESNO) == IDYES
    };
    eprintln!(
        "sidepass: user chose {} (v3 files, {} items, paired={})",
        if accepted { "save" } else { "ignore" },
        items.len(),
        paired.is_some()
    );
    if !accepted {
        if let Some(note) = &declined {
            note.record();
        }
        return;
    }
    if arrived.elapsed() > FILES_HOLD {
        tell(
            "Sidepass",
            "The sender stopped offering these files. Ask them to send again.",
        );
        return;
    }
    let dest = downloads_dir();
    let fetched = rt.block_on(fetch::v3_files(&items, &at, key, &dest, coc, |_, _| {}));
    match fetched {
        Ok(paths) => {
            eprintln!(
                "sidepass: saved {} files to {}",
                paths.len(),
                dest.display()
            );
            tell(
                "Sidepass",
                &format!(
                    "Saved {} file{} to {}",
                    paths.len(),
                    if paths.len() == 1 { "" } else { "s" },
                    dest.display()
                ),
            );
        }
        Err(e) => {
            eprintln!("sidepass: files fetch failed: {}", e.0);
            tell("Sidepass", &format!("Could not get the files: {}", e.0));
        }
    }
}

fn size(bytes: u64) -> String {
    match bytes {
        b if b >= 1 << 30 => format!("{:.1} GB", b as f64 / (1u64 << 30) as f64),
        b if b >= 1 << 20 => format!("{:.1} MB", b as f64 / (1u64 << 20) as f64),
        b if b >= 1 << 10 => format!("{:.0} KB", b as f64 / 1024.0),
        b => format!("{b} bytes"),
    }
}

/// The user's Downloads, wherever it was moved (OneDrive, another drive).
fn downloads_dir() -> PathBuf {
    unsafe {
        use windows::Win32::UI::Shell::{
            FOLDERID_Downloads, SHGetKnownFolderPath, KF_FLAG_DEFAULT,
        };
        if let Ok(path) = SHGetKnownFolderPath(&FOLDERID_Downloads, KF_FLAG_DEFAULT, None) {
            let dir = path.to_string().ok().map(PathBuf::from);
            windows::Win32::System::Com::CoTaskMemFree(Some(path.0 as *const _));
            if let Some(dir) = dir {
                return dir;
            }
        }
    }
    std::env::var_os("USERPROFILE")
        .map(PathBuf::from)
        .unwrap_or_else(std::env::temp_dir)
        .join("Downloads")
}

/// Opens http and https links only.
fn open_url(url: &str) {
    let lower = url.to_ascii_lowercase();
    if !(lower.starts_with("https://") || lower.starts_with("http://")) {
        eprintln!("sidepass: not opening a link that is not http(s)");
        return;
    }
    unsafe {
        ShellExecuteW(
            None,
            &HSTRING::from("open"),
            &HSTRING::from(url),
            PCWSTR::null(),
            PCWSTR::null(),
            SW_SHOWNORMAL,
        );
    }
}

/// Copies `text`. A secret is kept out of clipboard history and cloud clipboard.
fn copy(text: &str, secret: bool) {
    let wide: Vec<u16> = text.encode_utf16().chain(std::iter::once(0)).collect();
    unsafe {
        // An owner window: with none, EmptyClipboard leaves the clipboard ownerless and
        // SetClipboardData may fail. A message-only one, never shown.
        let owner = CreateWindowExW(
            WINDOW_EX_STYLE(0),
            &HSTRING::from("STATIC"),
            &HSTRING::from("Sidepass clipboard"),
            WINDOW_STYLE(0),
            0,
            0,
            0,
            0,
            Some(HWND_MESSAGE),
            None,
            None,
            None,
        )
        .ok();
        if OpenClipboard(owner).is_err() {
            eprintln!("sidepass: clipboard busy; not copied");
            if let Some(owner) = owner {
                let _ = DestroyWindow(owner);
            }
            return;
        }
        let _ = EmptyClipboard();
        if let Ok(mem) = GlobalAlloc(GMEM_MOVEABLE, wide.len() * 2) {
            let ptr = GlobalLock(mem) as *mut u16;
            if !ptr.is_null() {
                std::ptr::copy_nonoverlapping(wide.as_ptr(), ptr, wide.len());
                let _ = GlobalUnlock(mem);
                let _ = SetClipboardData(CF_UNICODETEXT.0 as u32, Some(HANDLE(mem.0)));
            }
        }
        if secret {
            for name in [
                "ExcludeClipboardContentFromMonitorProcessing",
                "CanIncludeInClipboardHistory",
                "CanUploadToCloudClipboard",
            ] {
                let format = RegisterClipboardFormatW(&HSTRING::from(name));
                if format == 0 {
                    continue;
                }
                // A DWORD 0 for the two "Can…" formats; any data for the exclusion one.
                if let Ok(mem) = GlobalAlloc(GMEM_MOVEABLE, 4) {
                    let ptr = GlobalLock(mem) as *mut u32;
                    if !ptr.is_null() {
                        *ptr = 0;
                        let _ = GlobalUnlock(mem);
                        let _ = SetClipboardData(format, Some(HANDLE(mem.0)));
                    }
                }
            }
        }
        let _ = CloseClipboard();
        if let Some(owner) = owner {
            let _ = DestroyWindow(owner);
        }
    }
}

/// The pairing code on screen until the pairing ends. Cancel declines it.
pub struct PairCard {
    title: String,
    ended: Arc<AtomicBool>,
}

impl PairCard {
    pub fn show(
        link: u64,
        from: &str,
        code: &str,
        decline: tokio::sync::oneshot::Sender<()>,
    ) -> PairCard {
        let title = format!("Sidepass pairing ({link})");
        let ended = Arc::new(AtomicBool::new(false));
        let text = format!(
            "\"{from}\" wants to pair with this PC.\n\nType this code on that device:\n\n        {code}\n\nCancel declines. Only pair with a device you are holding."
        );
        let (t, e) = (title.clone(), ended.clone());
        std::thread::spawn(move || {
            // Already over before the box could be shown: no box.
            if e.load(Ordering::SeqCst) {
                return;
            }
            let answer = ask(&t, &text, MB_OKCANCEL);
            // Closed by `end` (the pairing finished): no decline.
            if answer == IDCANCEL && !e.load(Ordering::SeqCst) {
                eprintln!("sidepass: pairing declined");
                let _ = decline.send(());
            }
        });
        PairCard { title, ended }
    }

    /// Takes the code down and says how it went.
    pub fn end(self, name: &str, paired: bool) {
        self.ended.store(true, Ordering::SeqCst);
        let text = if paired {
            format!("Paired with \"{name}\".")
        } else {
            format!("Pairing with \"{name}\" did not finish.")
        };
        let title = self.title;
        std::thread::spawn(move || {
            // The card's thread may not have made its box yet (a pairing that ended at once):
            // look for it a while, so it is never left up.
            for _ in 0..30 {
                let closed = unsafe {
                    match FindWindowW(PCWSTR::null(), &HSTRING::from(title.as_str())) {
                        Ok(hwnd) if hwnd != HWND::default() => {
                            PostMessageW(Some(hwnd), WM_CLOSE, WPARAM(0), LPARAM(0)).is_ok()
                        }
                        _ => false,
                    }
                };
                if closed {
                    break;
                }
                std::thread::sleep(std::time::Duration::from_millis(100));
            }
            tell("Sidepass", &text);
        });
    }
}
