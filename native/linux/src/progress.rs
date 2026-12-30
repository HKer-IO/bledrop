//! Live transfer rows for `bledropd status`.
//!
//! One line per transfer still moving bytes:
//! `xfer=<id>|fetching|<done>|<total>|<from>|<kind>|<count>|<label>`
//! `kind` is `secret`, `files`, or empty.
//! `count` is the number of files. `label` is the single file name.
//! The Omarchy widget words these rows itself. `summaries` is the tray's.

use std::sync::{Arc, Mutex};

struct Row {
    id: u64,
    done: u64,
    total: u64,
    meta: Meta,
}

#[derive(Clone, Default)]
pub struct Meta {
    pub from: String,
    pub kind: String,
    pub count: u64,
    pub label: String,
}

struct Inner {
    next: u64,
    rows: Vec<Row>,
}

pub struct Board {
    inner: Mutex<Inner>,
}

/// Removes its row when dropped, including on an early return.
pub struct Track {
    board: Arc<Board>,
    id: u64,
}

impl Board {
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            inner: Mutex::new(Inner {
                next: 1,
                rows: Vec::new(),
            }),
        })
    }

    /// A row for a fetch after Accept.
    pub fn open_fetch(self: &Arc<Self>, total: u64, meta: Meta) -> Track {
        let meta = Meta {
            from: clean(&meta.from, 40),
            kind: clean(&meta.kind, 16),
            count: meta.count,
            label: clean(&meta.label, 80),
        };
        let mut inner = self.lock();
        let id = inner.next;
        inner.next = inner.next.saturating_add(1);
        inner.rows.push(Row {
            id,
            done: 0,
            total,
            meta,
        });
        Track {
            board: Arc::clone(self),
            id,
        }
    }

    pub fn lines(&self) -> String {
        let inner = self.lock();
        inner
            .rows
            .iter()
            .map(|row| {
                format!(
                    "xfer={}|{}|{}|{}|{}|{}|{}|{}",
                    row.id,
                    "fetching",
                    row.done,
                    row.total,
                    row.meta.from,
                    row.meta.kind,
                    row.meta.count,
                    row.meta.label
                )
            })
            .collect::<Vec<_>>()
            .join("\n")
    }

    /// `shot.jpg 42%`, one per row.
    pub fn summaries(&self) -> Vec<String> {
        let inner = self.lock();
        inner
            .rows
            .iter()
            .map(|row| {
                let meta = &row.meta;
                let title = if meta.kind == "secret" {
                    crate::tr("progress.secret")
                } else if meta.kind == "files" && meta.count > 1 {
                    crate::tr_with("progress.files", &[("count", &meta.count.to_string())])
                } else if !meta.label.is_empty() {
                    meta.label.clone()
                } else {
                    crate::tr("progress.transfer")
                };
                let percent = if row.total == 0 {
                    0
                } else {
                    row.done.min(row.total) * 100 / row.total
                };
                format!("{title} {percent}%")
            })
            .collect()
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }
}

impl Track {
    pub fn set(&self, done: u64) {
        let mut inner = self.board.lock();
        if let Some(row) = inner.rows.iter_mut().find(|row| row.id == self.id) {
            row.done = done;
        }
    }
}

impl Drop for Track {
    fn drop(&mut self) {
        self.board.lock().rows.retain(|row| row.id != self.id);
    }
}

fn clean(value: &str, max: usize) -> String {
    value
        .chars()
        .filter(|c| {
            let u = *c as u32;
            u >= 32 && u != 127 && *c != '|' && *c != '<' && *c != '>' && *c != '&' && *c != '='
        })
        .take(max)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn meta(from: &str, kind: &str, count: u64, label: &str) -> Meta {
        Meta {
            from: from.into(),
            kind: kind.into(),
            count,
            label: label.into(),
        }
    }

    #[test]
    fn a_fetch_is_one_row_until_it_ends() {
        let board = Board::new();
        let track = board.open_fetch(80, meta("Pixel|<b>", "files", 1, "shot.jpg"));
        track.set(25);
        assert_eq!(
            board.lines(),
            "xfer=1|fetching|25|80|Pixelb|files|1|shot.jpg"
        );
        drop(track);
        assert!(board.lines().is_empty());
    }

    #[test]
    fn summaries_name_each_row_with_its_percent() {
        let board = Board::new();
        let file = board.open_fetch(200, meta("Pixel", "files", 1, "shot.jpg"));
        file.set(50);
        let _secret = board.open_fetch(10, meta("Mac", "secret", 0, ""));
        let _many = board.open_fetch(0, meta("Mac", "files", 3, ""));
        let other = board.open_fetch(40, meta("Mac", "", 0, ""));
        other.set(30);
        assert_eq!(
            board.summaries(),
            vec!["shot.jpg 25%", "Secret 0%", "3 files 0%", "Transfer 75%"]
        );
        drop(file);
        assert_eq!(board.summaries().len(), 3);
    }
}
