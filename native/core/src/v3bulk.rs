//! The body of a v3 files send (SPEC.md §8.3): the items' bytes end to end,
//! cut into 64 KiB chunks, each sealed with AES-256-GCM under the session's bulk key.
//! Chunk `i` has nonce `0^32 ‖ i (u64 BE)` and one byte of associated data, 1 on the
//! last chunk and 0 on the others.
//!
//! Both sides work a piece at a time, so a body never has to fit in memory.

use aes_gcm::aead::{Aead, KeyInit, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use zeroize::Zeroize;

use crate::protocol::ProtocolError;

pub const CHUNK: usize = 65_536;
pub const TAG: usize = 16;
/// The most plaintext an offer may carry (§8.1).
pub const MAX_PLAIN: u64 = 1 << 40;

fn err(msg: &'static str) -> ProtocolError {
    ProtocolError(msg)
}

/// How many chunks carry `plain` bytes: at least one, so an empty body still has a tag.
pub fn chunks(plain: u64) -> u64 {
    plain.div_ceil(CHUNK as u64).max(1)
}

/// The sealed body's length for `plain` bytes of items.
pub fn body_len(plain: u64) -> u64 {
    plain + TAG as u64 * chunks(plain)
}

fn nonce(index: u64) -> [u8; 12] {
    let mut n = [0u8; 12];
    n[4..].copy_from_slice(&index.to_be_bytes());
    n
}

/// Seals chunk `index`. `last` is whether it ends the body.
pub fn seal_chunk(key: &[u8; 32], index: u64, last: bool, plain: &[u8]) -> Vec<u8> {
    Aes256Gcm::new(key.into())
        .encrypt(
            Nonce::from_slice(&nonce(index)),
            Payload {
                msg: plain,
                aad: &[last as u8],
            },
        )
        .expect("a chunk is far below GCM's limit")
}

/// Opens chunk `index`, tag included.
pub fn open_chunk(
    key: &[u8; 32],
    index: u64,
    last: bool,
    sealed: &[u8],
) -> Result<Vec<u8>, ProtocolError> {
    Aes256Gcm::new(key.into())
        .decrypt(
            Nonce::from_slice(&nonce(index)),
            Payload {
                msg: sealed,
                aad: &[last as u8],
            },
        )
        .map_err(|_| err("v3 bulk chunk did not open"))
}

/// Seals a body from plaintext pieces of any size. The pieces must add up to `plain`.
pub struct Sealer {
    key: [u8; 32],
    plain: u64,
    index: u64,
    taken: u64,
    held: Vec<u8>,
}

impl Sealer {
    pub fn new(key: [u8; 32], plain: u64) -> Result<Sealer, ProtocolError> {
        if plain > MAX_PLAIN {
            return Err(err("v3 bulk too large"));
        }
        Ok(Sealer {
            key,
            plain,
            index: 0,
            taken: 0,
            held: Vec::with_capacity(CHUNK),
        })
    }

    /// Takes plaintext and appends whatever whole chunks it completes to `sealed`.
    pub fn update(&mut self, mut piece: &[u8], sealed: &mut Vec<u8>) -> Result<(), ProtocolError> {
        self.taken += piece.len() as u64;
        if self.taken > self.plain {
            return Err(err("v3 bulk longer than offered"));
        }
        while !piece.is_empty() {
            let take = (CHUNK - self.held.len()).min(piece.len());
            self.held.extend_from_slice(&piece[..take]);
            piece = &piece[take..];
            // A full chunk is sealed now unless it is the last one, which `finish` seals.
            if self.held.len() == CHUNK && self.taken - (piece.len() as u64) < self.plain {
                self.seal(false, sealed);
            }
        }
        Ok(())
    }

    /// Seals the last chunk. Fails when the pieces fell short of `plain`.
    pub fn finish(mut self, sealed: &mut Vec<u8>) -> Result<(), ProtocolError> {
        if self.taken != self.plain {
            return Err(err("v3 bulk shorter than offered"));
        }
        self.seal(true, sealed);
        Ok(())
    }

    fn seal(&mut self, last: bool, sealed: &mut Vec<u8>) {
        sealed.extend_from_slice(&seal_chunk(&self.key, self.index, last, &self.held));
        self.held.zeroize();
        self.held.clear();
        self.index += 1;
    }
}

impl Drop for Sealer {
    fn drop(&mut self) {
        self.key.zeroize();
        self.held.zeroize();
    }
}

/// Opens a body from sealed pieces of any size, for an offer of `plain` bytes. Every
/// chunk is checked as it completes; [`Opener::finish`] says whether the body was whole.
pub struct Opener {
    key: [u8; 32],
    count: u64,
    plain: u64,
    index: u64,
    held: Vec<u8>,
}

impl Opener {
    pub fn new(key: [u8; 32], plain: u64) -> Result<Opener, ProtocolError> {
        if plain > MAX_PLAIN {
            return Err(err("v3 bulk too large"));
        }
        Ok(Opener {
            key,
            count: chunks(plain),
            plain,
            index: 0,
            held: Vec::with_capacity(CHUNK + TAG),
        })
    }

    /// Plaintext bytes chunk `index` holds.
    fn chunk_plain(&self, index: u64) -> usize {
        if index + 1 < self.count {
            CHUNK
        } else {
            (self.plain - (self.count - 1) * CHUNK as u64) as usize
        }
    }

    /// Takes sealed bytes and appends the plaintext of each chunk they complete.
    pub fn update(&mut self, mut piece: &[u8], plain: &mut Vec<u8>) -> Result<(), ProtocolError> {
        while !piece.is_empty() {
            if self.index == self.count {
                return Err(err("v3 bulk longer than offered"));
            }
            let want = self.chunk_plain(self.index) + TAG;
            let take = (want - self.held.len()).min(piece.len());
            self.held.extend_from_slice(&piece[..take]);
            piece = &piece[take..];
            if self.held.len() == want {
                let last = self.index + 1 == self.count;
                plain.extend_from_slice(&open_chunk(&self.key, self.index, last, &self.held)?);
                self.held.clear();
                self.index += 1;
            }
        }
        Ok(())
    }

    /// Whether every chunk arrived and opened.
    pub fn finish(self) -> Result<(), ProtocolError> {
        if self.index != self.count {
            return Err(err("v3 bulk cut short"));
        }
        Ok(())
    }
}

impl Drop for Opener {
    fn drop(&mut self) {
        self.key.zeroize();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const KEY: [u8; 32] = [7; 32];

    fn seal_all(plain: &[u8], piece: usize) -> Vec<u8> {
        let mut s = Sealer::new(KEY, plain.len() as u64).unwrap();
        let mut out = Vec::new();
        for p in plain.chunks(piece.max(1)) {
            s.update(p, &mut out).unwrap();
        }
        s.finish(&mut out).unwrap();
        out
    }

    fn open_all(body: &[u8], plain: u64, piece: usize) -> Result<Vec<u8>, ProtocolError> {
        let mut o = Opener::new(KEY, plain)?;
        let mut out = Vec::new();
        for p in body.chunks(piece.max(1)) {
            o.update(p, &mut out)?;
        }
        o.finish()?;
        Ok(out)
    }

    #[test]
    fn bodies_of_every_edge_size_round_trip_in_any_pieces() {
        for len in [0, 1, CHUNK - 1, CHUNK, CHUNK + 1, 3 * CHUNK, 3 * CHUNK + 17] {
            let plain: Vec<u8> = (0..len).map(|i| (i * 31 % 251) as u8).collect();
            for piece in [1000, CHUNK, 7 * CHUNK] {
                let body = seal_all(&plain, piece);
                assert_eq!(body.len() as u64, body_len(len as u64), "len {len}");
                for opened_in in [999, CHUNK + TAG, body.len()] {
                    assert_eq!(
                        open_all(&body, len as u64, opened_in).unwrap(),
                        plain,
                        "len {len}"
                    );
                }
            }
        }
    }

    #[test]
    fn a_body_cut_at_a_chunk_edge_or_reordered_or_flipped_fails() {
        let plain = vec![5u8; 2 * CHUNK + 10];
        let body = seal_all(&plain, CHUNK);
        let one = CHUNK + TAG;
        // Cut after two whole chunks: the second was not sealed as last.
        assert_eq!(
            open_all(&body[..2 * one], 2 * CHUNK as u64, one)
                .unwrap_err()
                .0,
            "v3 bulk chunk did not open"
        );
        // Offered three chunks, sent two.
        assert_eq!(
            open_all(&body[..2 * one], plain.len() as u64, one)
                .unwrap_err()
                .0,
            "v3 bulk cut short"
        );
        let swapped = [&body[one..2 * one], &body[..one], &body[2 * one..]].concat();
        assert!(open_all(&swapped, plain.len() as u64, one).is_err());
        let mut flipped = body.clone();
        flipped[5] ^= 1;
        assert!(open_all(&flipped, plain.len() as u64, one).is_err());
        assert_eq!(
            open_all(&[body.clone(), vec![0]].concat(), plain.len() as u64, one)
                .unwrap_err()
                .0,
            "v3 bulk longer than offered"
        );
    }

    const VECTOR: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../../vectors/v3-files.json");

    /// The vector's plaintext: byte `i` is `i mod 251`.
    fn pattern(len: usize) -> Vec<u8> {
        (0..len).map(|i| (i % 251) as u8).collect()
    }

    fn vector() -> serde_json::Value {
        use sha2::{Digest, Sha256};
        let key: [u8; 32] = core::array::from_fn(|i| i as u8);
        let cases: Vec<serde_json::Value> = [0usize, 5, CHUNK, CHUNK + 5]
            .iter()
            .map(|&len| {
                let mut s = Sealer::new(key, len as u64).unwrap();
                let mut body = Vec::new();
                s.update(&pattern(len), &mut body).unwrap();
                s.finish(&mut body).unwrap();
                let mut case = serde_json::json!({
                    "plain_len": len, "body_len": body.len(), "body_sha256": hex::encode(Sha256::digest(&body)),
                    "last_tag": hex::encode(&body[body.len() - TAG..]),
                });
                if body.len() <= 64 {
                    case["body"] = hex::encode(&body).into();
                }
                case
            })
            .collect();
        serde_json::json!({
            "description": "v3 files body (SPEC.md §8.3): 64 KiB chunks, AES-256-GCM, nonce 0^32 || u64 BE index, AD 0x01 on the last chunk else 0x00. Plaintext byte i is i mod 251.",
            "bulk_key": hex::encode(key),
            "chunk": CHUNK,
            "cases": cases,
        })
    }

    #[test]
    #[ignore = "writes vectors/v3-files.json"]
    fn write_files_vector() {
        std::fs::write(
            VECTOR,
            serde_json::to_string_pretty(&vector()).unwrap() + "\n",
        )
        .unwrap();
    }

    #[test]
    fn files_vector_reproduces() {
        let raw = std::fs::read_to_string(VECTOR).expect("vectors/v3-files.json");
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(&raw).unwrap(),
            vector()
        );
    }

    #[test]
    fn the_sealer_holds_the_offered_length() {
        let mut s = Sealer::new(KEY, 3).unwrap();
        let mut out = Vec::new();
        assert!(s.update(b"abcd", &mut out).is_err());
        let s = Sealer::new(KEY, 3).unwrap();
        assert!(s.finish(&mut out).is_err());
        assert!(Sealer::new(KEY, MAX_PLAIN + 1).is_err());
    }
}
