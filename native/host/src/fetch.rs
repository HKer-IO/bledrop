//! Fetching a v3 files body after Accept, over HTTP or the offer's CoC, and storing it.

use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Component, Path, PathBuf};

use bledrop_core::protocol::ProtocolError;
use bledrop_core::transfer::{bad_item_name, classify_bulk_http_url, BulkUrlDecision};

/// Asks the offer's CoC for the body (`SPEC.md` §8.6). Fired with a sender, the
/// channel writes FETCH and passes on each BULK record's bytes, in order; it drops the sender
/// when the CoC closes. Dropped unfired, the CoC closes with nothing fetched.
pub type CocFetch = tokio::sync::oneshot::Sender<tokio::sync::mpsc::Sender<Vec<u8>>>;

/// Fetches a v3 files body (`SPEC.md` §8.4) straight into `dest_dir`: from the first
/// of `at`'s URLs that the address policy passes, then, if none gave a byte, over `coc`
/// (§8.6). Only after Accept. Nothing gets its own name unless every chunk opened.
pub async fn v3_files<F>(
    items: &[bledrop_core::v3::FileItem],
    at: &[String],
    bulk_key: [u8; 32],
    dest_dir: &Path,
    coc: Option<CocFetch>,
    mut progress: F,
) -> Result<Vec<PathBuf>, ProtocolError>
where
    F: FnMut(u64, u64) + Send,
{
    let url = at
        .iter()
        .filter(|url| url.starts_with("http://"))
        .find(|url| classify_bulk_http_url(url) == BulkUrlDecision::LocalConfirm);
    let mut refused = ProtocolError("bulk URL refused by address policy");
    if let Some(url) = url {
        let mut staged = StagedFiles::v3(items, bulk_key, dest_dir)?;
        let mut began = false;
        // Short: when the sender's network cannot be reached, the CoC still can (§8.6).
        let got = http_stream(
            url,
            staged.total,
            V3_CONNECT_WAIT,
            &mut progress,
            &mut |chunk| {
                began |= !chunk.is_empty();
                staged.write(chunk)
            },
        )
        .await;
        match got {
            Ok(()) => return staged.finish(),
            Err(e) if began || coc.is_none() => return Err(e),
            Err(e) => refused = e,
        }
    }
    let Some(coc) = coc else { return Err(refused) };
    let mut staged = StagedFiles::v3(items, bulk_key, dest_dir)?;
    let (tx, mut rx) = tokio::sync::mpsc::channel(8);
    coc.send(tx)
        .map_err(|_| ProtocolError("the offer's channel closed"))?;
    let mut done = 0u64;
    while let Some(piece) = rx.recv().await {
        staged.write(&piece)?;
        done += piece.len() as u64;
        progress(done, staged.total);
    }
    staged.finish()
}

/// One file of a transfer on its way to disk, under a temporary name.
struct Staging {
    file: fs::File,
    written: u64,
}

/// A v3 files body (`SPEC.md` §8.3) being opened into temporary files beside where
/// they will live.
///
/// A chunk's tag proves only that chunk, and the last one says the body ended there. The
/// temporary files become the real ones only in [`StagedFiles::finish`], once every chunk has
/// opened and the last one closed the body. Dropped before that, they are removed.
pub struct StagedFiles {
    opener: Option<bledrop_core::v3bulk::Opener>,
    items: Vec<bledrop_core::v3::FileItem>,
    /// The sealed body's length: no more is taken.
    total: u64,
    dest_dir: PathBuf,
    body_len: u64,
    /// One temporary path per item started, in item order.
    temps: Vec<PathBuf>,
    current: Option<Staging>,
    plain: Vec<u8>,
}

/// Moves `temp` to `wanted`, or to the first of "name (1).ext", "name (2).ext", … that is
/// free, and returns where it went. Never replaces a file: the name is claimed with a hard
/// link, which fails when it exists, also when another writer took it a moment ago.
fn place_new(temp: &Path, wanted: &Path) -> Result<PathBuf, ProtocolError> {
    let name = wanted
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or(ProtocolError("could not write file"))?;
    for n in 0..10_000u32 {
        let target = if n == 0 {
            wanted.to_path_buf()
        } else {
            wanted.with_file_name(numbered(name, n))
        };
        match fs::hard_link(temp, &target) {
            Ok(()) => {
                let _ = fs::remove_file(temp);
                return Ok(target);
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            // A file system without hard links: a rename, only to a name nothing has.
            Err(_) if target.symlink_metadata().is_err() => {
                fs::rename(temp, &target).map_err(|_| ProtocolError("could not write file"))?;
                return Ok(target);
            }
            Err(_) => continue,
        }
    }
    Err(ProtocolError("could not write file"))
}

/// "photo (1).jpg" for "photo.jpg"; "notes (1)" for "notes" and ".bashrc (1)" for ".bashrc".
fn numbered(name: &str, n: u32) -> String {
    match name.rfind('.') {
        Some(dot) if dot > 0 => format!("{} ({n}){}", &name[..dot], &name[dot..]),
        _ => format!("{name} ({n})"),
    }
}

impl StagedFiles {
    /// A v3 files body (`SPEC.md` §8) for `items`, sealed under `bulk_key`.
    pub fn v3(
        items: &[bledrop_core::v3::FileItem],
        bulk_key: [u8; 32],
        dest_dir: &Path,
    ) -> Result<Self, ProtocolError> {
        let items = items.to_vec();
        // The core refuses separators and "..". This also refuses what only this platform
        // reads as a path, such as a Windows drive prefix, before any write.
        if items.is_empty()
            || items.iter().any(|item| {
                item.name == "." || bad_item_name(&item.name) || !is_plain_file_name(&item.name)
            })
        {
            return Err(ProtocolError("unsafe item name"));
        }
        let plain = items
            .iter()
            .try_fold(0u64, |sum, i| sum.checked_add(i.size))
            .ok_or(ProtocolError("offer too large"))?;
        let opener = bledrop_core::v3bulk::Opener::new(bulk_key, plain)?;
        fs::create_dir_all(dest_dir).map_err(|_| ProtocolError("could not create dest_dir"))?;
        Ok(StagedFiles {
            opener: Some(opener),
            items,
            total: bledrop_core::v3bulk::body_len(plain),
            dest_dir: dest_dir.to_path_buf(),
            body_len: 0,
            temps: Vec::new(),
            current: None,
            plain: Vec::new(),
        })
    }

    /// Takes the next piece of the sealed body.
    pub fn write(&mut self, body: &[u8]) -> Result<(), ProtocolError> {
        self.body_len += body.len() as u64;
        if self.body_len > self.total {
            return Err(ProtocolError("bulk exceeds total cap"));
        }
        let mut plain = std::mem::take(&mut self.plain);
        plain.clear();
        self.opener
            .as_mut()
            .ok_or(ProtocolError("bulk already finished"))?
            .update(body, &mut plain)?;
        let stored = self.store(&plain);
        self.plain = plain;
        stored
    }

    fn store(&mut self, mut plain: &[u8]) -> Result<(), ProtocolError> {
        const FAILED: ProtocolError = ProtocolError("could not write file");
        loop {
            // Start the next item, and finish one that is complete: an empty file is both at once.
            if self.current.is_none() {
                if self.temps.len() == self.items.len() {
                    break;
                }
                let mut nonce = [0u8; 8];
                getrandom::getrandom(&mut nonce).map_err(|_| FAILED)?;
                let tmp = self
                    .dest_dir
                    .join(format!(".bledrop-tmp-{}", hex::encode(nonce)));
                let file = staged_file().open(&tmp).map_err(|_| FAILED)?;
                self.temps.push(tmp);
                self.current = Some(Staging { file, written: 0 });
            }
            let item = &self.items[self.temps.len() - 1];
            let staging = self.current.as_mut().expect("set above");
            let take = (item.size - staging.written).min(plain.len() as u64) as usize;
            staging.file.write_all(&plain[..take]).map_err(|_| FAILED)?;
            staging.written += take as u64;
            plain = &plain[take..];
            if staging.written < item.size {
                return Ok(());
            }
            self.current
                .take()
                .expect("set above")
                .file
                .sync_all()
                .map_err(|_| FAILED)?;
        }
        if plain.is_empty() {
            Ok(())
        } else {
            Err(ProtocolError("files plaintext length mismatch"))
        }
    }

    /// Checks the whole body, then gives every file its own name. Returns their paths.
    pub fn finish(mut self) -> Result<Vec<PathBuf>, ProtocolError> {
        self.opener
            .take()
            .ok_or(ProtocolError("bulk already finished"))?
            .finish()?;
        if self.body_len != self.total {
            return Err(ProtocolError("bulk length mismatch"));
        }
        // Items of no bytes at the end have had nothing to start them yet.
        self.store(&[])?;
        if self.current.is_some() || self.temps.len() != self.items.len() {
            return Err(ProtocolError("files plaintext length mismatch"));
        }
        let paths: Vec<PathBuf> = self
            .items
            .iter()
            .map(|item| self.dest_dir.join(&item.name))
            .collect();
        if paths.iter().any(|path| {
            path.symlink_metadata()
                .map(|m| m.file_type().is_symlink())
                .unwrap_or(false)
        }) {
            return Err(ProtocolError("refusing symlink destination"));
        }
        // A file already there keeps its name: this one takes the next free "name (n).ext".
        let mut placed = Vec::with_capacity(paths.len());
        for (i, path) in paths.iter().enumerate() {
            placed.push(place_new(&self.temps[i], path)?);
        }
        self.temps.clear();
        Ok(placed)
    }
}

impl Drop for StagedFiles {
    fn drop(&mut self) {
        self.current = None;
        for tmp in &self.temps {
            let _ = fs::remove_file(tmp);
        }
    }
}

/// Whether joining `name` to a folder stays in that folder on this platform.
pub fn is_plain_file_name(name: &str) -> bool {
    let mut parts = Path::new(name).components();
    matches!((parts.next(), parts.next()), (Some(Component::Normal(only)), None) if only == name)
        && !(cfg!(windows) && !is_windows_file_name(name))
}

/// Whether Windows saves `name` as a plain file in the folder: no `:` (a drive or an
/// alternate data stream), none of `<>"|?*` or control characters, no device name (`CON`,
/// `nul.txt`, `COM1`), and no dot or space at the end, which Windows strips. Checked on every
/// platform, used on Windows.
pub fn is_windows_file_name(name: &str) -> bool {
    const DEVICES: [&str; 6] = ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"];
    if name.is_empty()
        || name.ends_with(['.', ' '])
        || name
            .chars()
            .any(|c| c.is_control() || ":<>\"|?*\\/".contains(c))
    {
        return false;
    }
    // `CON.txt` and `con .tar.gz` name the device too: what comes before the first dot counts.
    let stem = name
        .split('.')
        .next()
        .unwrap_or("")
        .trim_end_matches(' ')
        .to_ascii_uppercase();
    // COM1–COM9 and LPT1–LPT9, and the superscript ¹ ² ³ Windows counts too.
    let numbered = |prefix: &str| {
        stem.strip_prefix(prefix).is_some_and(|n| {
            let mut chars = n.chars();
            matches!(
                (chars.next(), chars.next()),
                (Some('1'..='9' | '¹' | '²' | '³'), None)
            )
        })
    };
    !(DEVICES.contains(&stem.as_str()) || numbered("COM") || numbered("LPT"))
}

/// A new file only this user may read, never created through a symlink.
fn staged_file() -> OpenOptions {
    let mut options = crate::private_file();
    options.create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(O_NOFOLLOW);
    }
    options
}

#[cfg(target_os = "linux")]
const O_NOFOLLOW: i32 = 0x20000;
#[cfg(all(unix, not(target_os = "linux")))]
const O_NOFOLLOW: i32 = 0x100;

/// How long a v3 fetch may take to reach the sender before the CoC is tried (§8.6).
pub const V3_CONNECT_WAIT: std::time::Duration = std::time::Duration::from_secs(3);

/// GETs `url` and hands the body to `sink` as it arrives. At most `total_hint` bytes.
async fn http_stream<F>(
    url: &str,
    total_hint: u64,
    connect: std::time::Duration,
    progress: &mut F,
    sink: &mut (dyn FnMut(&[u8]) -> Result<(), ProtocolError> + Send),
) -> Result<(), ProtocolError>
where
    F: FnMut(u64, u64),
{
    // No limit on the whole fetch: a large transfer takes as long as it takes. The
    // limits are on reaching the sender and on how long the body may stand still.
    let client = reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(connect)
        .read_timeout(std::time::Duration::from_secs(30))
        .build()
        .map_err(|_| ProtocolError("HTTP fetch failed"))?;
    let resp = client
        .get(url)
        .header("Connection", "close")
        .send()
        .await
        .map_err(|_| ProtocolError("HTTP fetch failed"))?;
    if resp.status().is_redirection() {
        return Err(ProtocolError("HTTP redirect refused"));
    }
    if resp.status() != reqwest::StatusCode::OK {
        return Err(ProtocolError("HTTP status not 200"));
    }
    // SPEC §8.7: `total` is a cap — refuse before buffering excess.
    if let Some(cl) = resp.content_length() {
        if cl > total_hint {
            return Err(ProtocolError("bulk exceeds total cap"));
        }
    }
    let progress_total = resp.content_length().unwrap_or(total_hint);
    progress(0, progress_total);
    let mut resp = resp;
    let mut done = 0u64;
    loop {
        let chunk = resp
            .chunk()
            .await
            .map_err(|_| ProtocolError("HTTP fetch failed"))?;
        let Some(chunk) = chunk else { break };
        done += chunk.len() as u64;
        if done > total_hint {
            return Err(ProtocolError("bulk exceeds total cap"));
        }
        sink(&chunk)?;
        progress(done, progress_total);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn v3_body(key: [u8; 32], plain: &[u8]) -> Vec<u8> {
        let mut s = bledrop_core::v3bulk::Sealer::new(key, plain.len() as u64).unwrap();
        let mut out = Vec::new();
        s.update(plain, &mut out).unwrap();
        s.finish(&mut out).unwrap();
        out
    }

    #[test]
    fn a_file_already_there_keeps_its_name_and_the_new_one_is_numbered() {
        use bledrop_core::v3::FileItem;
        let key = [9u8; 32];
        let dir = fresh_dir("no-clobber");
        fs::write(dir.join("photo.jpg"), b"old").unwrap();
        fs::write(dir.join("notes"), b"old").unwrap();
        let items = [
            FileItem {
                name: "photo.jpg".into(),
                size: 3,
            },
            FileItem {
                name: "notes".into(),
                size: 2,
            },
        ];
        for round in 1..=2 {
            let mut staged = StagedFiles::v3(&items, key, &dir).unwrap();
            staged.write(&v3_body(key, b"newhi")).unwrap();
            let paths = staged.finish().unwrap();
            assert_eq!(
                paths,
                vec![
                    dir.join(format!("photo ({round}).jpg")),
                    dir.join(format!("notes ({round})"))
                ]
            );
        }
        assert_eq!(fs::read(dir.join("photo.jpg")).unwrap(), b"old");
        assert_eq!(fs::read(dir.join("notes")).unwrap(), b"old");
        assert_eq!(fs::read(dir.join("photo (2).jpg")).unwrap(), b"new");
        assert_eq!(fs::read(dir.join("notes (1)")).unwrap(), b"hi");
        // Only the placed files: no temporary is left behind.
        assert_eq!(fs::read_dir(&dir).unwrap().count(), 6);
        assert_eq!(numbered(".bashrc", 1), ".bashrc (1)");
    }

    /// Serves `body` as the offer's CoC would: in 16 KiB BULK pieces, once FETCH is asked.
    fn coc(body: Vec<u8>) -> (CocFetch, tokio::task::JoinHandle<bool>) {
        let (fire, asked) = tokio::sync::oneshot::channel::<tokio::sync::mpsc::Sender<Vec<u8>>>();
        let served = tokio::spawn(async move {
            let Ok(tx) = asked.await else { return false };
            for piece in body.chunks(16_384) {
                tx.send(piece.to_vec()).await.unwrap();
            }
            true
        });
        (fire, served)
    }

    #[tokio::test]
    async fn a_v3_body_comes_over_the_coc_when_the_url_cannot_be_reached() {
        use bledrop_core::v3::FileItem;
        let key = [7u8; 32];
        let a: Vec<u8> = (0..200_000u32).map(|i| (i * 7) as u8).collect();
        let items = [FileItem {
            name: "a.bin".into(),
            size: a.len() as u64,
        }];
        // A URL this receiver will not fetch (loopback fails the address policy).
        let dead = "http://127.0.0.1:9/v3/00".to_string();
        let dir = fresh_dir("v3-coc");
        let (fire, served) = coc(v3_body(key, &a));
        let mut seen = 0;
        let paths = v3_files(
            &items,
            &[dead, bledrop_core::v3::AT_L2CAP.into()],
            key,
            &dir,
            Some(fire),
            |d, _| seen = d,
        )
        .await
        .unwrap();
        assert!(served.await.unwrap(), "FETCH was asked");
        assert_eq!(paths, vec![dir.join("a.bin")]);
        assert_eq!(fs::read(dir.join("a.bin")).unwrap(), a);
        assert_eq!(seen, bledrop_core::v3bulk::body_len(a.len() as u64));

        // Only the CoC, cut short: an error, and nothing is left under any name.
        let dir = fresh_dir("v3-coc-cut");
        let body = v3_body(key, &a);
        let (fire, _) = coc(body[..70_000].to_vec());
        assert!(v3_files(
            &items,
            &[bledrop_core::v3::AT_L2CAP.into()],
            key,
            &dir,
            Some(fire),
            |_, _| {}
        )
        .await
        .is_err());
        assert_eq!(fs::read_dir(&dir).unwrap().count(), 0);

        // No CoC and no URL to reach: an error, and FETCH is never asked.
        let dir = fresh_dir("v3-coc-none");
        assert!(v3_files(
            &items,
            &[bledrop_core::v3::AT_L2CAP.into()],
            key,
            &dir,
            None,
            |_, _| {}
        )
        .await
        .is_err());
    }

    #[test]
    fn a_v3_body_lands_as_files_only_when_every_chunk_opened() {
        use bledrop_core::v3::FileItem;
        let key = [9u8; 32];
        let a: Vec<u8> = (0..100_000u32).map(|i| i as u8).collect();
        let items = [
            FileItem {
                name: "a.bin".into(),
                size: a.len() as u64,
            },
            FileItem {
                name: "empty".into(),
                size: 0,
            },
            FileItem {
                name: "b.txt".into(),
                size: 3,
            },
        ];
        let plain = [a.as_slice(), b"xyz"].concat();
        let body = v3_body(key, &plain);

        let dir = fresh_dir("v3-ok");
        let mut staged = StagedFiles::v3(&items, key, &dir).unwrap();
        for piece in body.chunks(7000) {
            staged.write(piece).unwrap();
        }
        let paths = staged.finish().unwrap();
        assert_eq!(paths.len(), 3);
        assert_eq!(fs::read(dir.join("a.bin")).unwrap(), a);
        assert_eq!(fs::read(dir.join("empty")).unwrap(), b"");
        assert_eq!(fs::read(dir.join("b.txt")).unwrap(), b"xyz");

        // Cut short at the end of the first chunk: nothing is left, under any name.
        let dir = fresh_dir("v3-cut");
        let mut staged = StagedFiles::v3(&items, key, &dir).unwrap();
        staged.write(&body[..65_536 + 16]).unwrap();
        assert!(staged.finish().is_err());
        assert_eq!(fs::read_dir(&dir).unwrap().count(), 0);

        // Another key: the first chunk fails, and nothing is left.
        let dir = fresh_dir("v3-key");
        let mut staged = StagedFiles::v3(&items, [8u8; 32], &dir).unwrap();
        assert!(staged.write(&body).is_err());
        drop(staged);
        assert_eq!(fs::read_dir(&dir).unwrap().count(), 0);

        assert!(StagedFiles::v3(
            &[FileItem {
                name: "../x".into(),
                size: 1
            }],
            key,
            &dir
        )
        .is_err());
    }

    fn fresh_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("bledrop-staged-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn names_in(dir: &Path) -> Vec<String> {
        let mut names: Vec<String> = fs::read_dir(dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().into_string().unwrap())
            .collect();
        names.sort();
        names
    }

    /// A v3 body's every cut, and every way it can fail, leave the sealed files or nothing.
    #[test]
    fn a_v3_stream_of_any_cut_lands_and_a_bad_one_leaves_nothing() {
        use bledrop_core::v3::FileItem;
        let key = [3u8; 32];
        let big: Vec<u8> = (0..200_003u32).map(|i| (i * 7 + i / 3) as u8).collect();
        let items = [
            FileItem {
                name: "a.txt".into(),
                size: 5,
            },
            FileItem {
                name: "empty.bin".into(),
                size: 0,
            },
            FileItem {
                name: "big.bin".into(),
                size: big.len() as u64,
            },
            FileItem {
                name: "last".into(),
                size: 0,
            },
        ];
        let body = v3_body(key, &[b"hello".as_slice(), &big].concat());
        let stage =
            |body: &[u8], piece: usize, dir: &Path| -> Result<Vec<PathBuf>, ProtocolError> {
                let mut staged = StagedFiles::v3(&items, key, dir)?;
                for part in body.chunks(piece) {
                    staged.write(part)?;
                }
                staged.finish()
            };
        for piece in [1000, 4096, 65_552, 1 << 20] {
            let dir = fresh_dir(&format!("v3-ok{piece}"));
            assert_eq!(stage(&body, piece, &dir).unwrap().len(), 4);
            assert_eq!(fs::read(dir.join("a.txt")).unwrap(), b"hello");
            assert_eq!(fs::read(dir.join("big.bin")).unwrap(), big);
            assert_eq!(
                names_in(&dir),
                ["a.txt", "big.bin", "empty.bin", "last"],
                "no temporary file stays"
            );
            let _ = fs::remove_dir_all(&dir);
        }
        let dir = fresh_dir("v3-bad");
        let mut flipped = body.clone();
        flipped[70_000] ^= 1;
        assert!(stage(&flipped, 999, &dir).is_err());
        assert_eq!(
            stage(&[&body[..], &[0]].concat(), 999, &dir).unwrap_err().0,
            "bulk exceeds total cap"
        );
        // Abandoned partway, as when the connection drops.
        let mut half = StagedFiles::v3(&items, key, &dir).unwrap();
        half.write(&body[..80_000]).unwrap();
        drop(half);
        assert!(
            names_in(&dir).is_empty(),
            "left behind: {:?}",
            names_in(&dir)
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn only_a_plain_name_is_a_file_name() {
        // A name the platform reads as a path is refused. Windows reads a drive prefix as one.
        assert!(
            is_plain_file_name("a.txt")
                && !is_plain_file_name("../a.txt")
                && !is_plain_file_name("/a.txt")
        );
        assert_eq!(is_plain_file_name("C:evil.txt"), !cfg!(windows));
        for ok in [
            "a.txt",
            "CONSOLE.txt",
            "icon.png",
            "COM0",
            "COM10.log",
            ".hidden",
            "notes. final.md",
        ] {
            assert!(is_windows_file_name(ok), "{ok}");
        }
        for bad in [
            "COM¹",
            "lpt³.txt",
            "CONIN$",
            "conout$.log",
            "CON",
            "con.txt",
            "Nul.tar.gz",
            "aux ",
            "com1",
            "LPT9.doc",
            "prn .txt",
            "a.",
            "a ",
            "a:b",
            "a?b",
            "a|b",
            "a\u{7}",
        ] {
            assert!(!is_windows_file_name(bad), "{bad}");
        }
    }

    /// One HTTP reply on loopback. `http_stream` is below the address policy, so loopback reaches it.
    async fn reply_with(reply: Vec<u8>) -> String {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut request = [0u8; 2048];
            let _ = stream.read(&mut request).await;
            let _ = stream.write_all(&reply).await;
            let _ = stream.shutdown().await;
        });
        format!("http://127.0.0.1:{port}/b/transfer")
    }

    #[tokio::test]
    async fn the_fetch_stops_at_the_offered_size_and_follows_no_redirect() {
        let sized = |n: usize| {
            [
                format!("HTTP/1.1 200 OK\r\nContent-Length: {n}\r\n\r\n").into_bytes(),
                vec![7u8; n],
            ]
            .concat()
        };
        let unsized_ = |n: usize| {
            [
                b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n".to_vec(),
                vec![7u8; n],
            ]
            .concat()
        };
        let get = |reply: Vec<u8>| async move {
            let mut body = Vec::new();
            let url = reply_with(reply).await;
            http_stream(&url, 100, V3_CONNECT_WAIT, &mut |_, _| {}, &mut |chunk| {
                body.extend_from_slice(chunk);
                Ok(())
            })
            .await
            .map(|()| body.len())
            .map_err(|e| e.0)
        };
        assert_eq!(get(sized(100)).await, Ok(100));
        assert_eq!(get(unsized_(100)).await, Ok(100));
        assert_eq!(get(sized(101)).await, Err("bulk exceeds total cap"));
        assert_eq!(get(unsized_(101)).await, Err("bulk exceeds total cap"));
        assert_eq!(get(b"HTTP/1.1 302 Found\r\nLocation: http://192.168.1.9/x\r\nContent-Length: 0\r\n\r\n".to_vec()).await, Err("HTTP redirect refused"));
        assert_eq!(
            get(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".to_vec()).await,
            Err("HTTP status not 200")
        );
    }
}
