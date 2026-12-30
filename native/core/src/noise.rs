//! The v3 handshake (SPEC.md §5): `Noise_NN_P256_AESGCM_SHA256` for
//! ANON and PAIR, `Noise_NNpsk2_P256_AESGCM_SHA256` for PAIRED.
//!
//! The BLE receiver is the Noise initiator. Its HELLO carries `e` alone, sent
//! before it knows the mode; the first message's payload is empty, and in
//! NNpsk2 its 16-byte tag depends only on public values, so it is never sent
//! and each side computes it. The receiver builds its handshake state when MSG
//! names the mode, using the ephemeral it already sent.
//!
//! P-256 public keys are 65-byte uncompressed SEC1 points; DH output is the
//! 32-byte x-coordinate. AES-GCM nonces are 4 zero bytes and the 64-bit
//! big-endian counter.

use aes_gcm::aead::{Aead, KeyInit, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use p256::ecdh::diffie_hellman;
use p256::elliptic_curve::sec1::ToSec1Point;
use p256::elliptic_curve::Generate;
use p256::{PublicKey, SecretKey};
use sha2::{Digest, Sha256};
use zeroize::Zeroize;

use crate::protocol::ProtocolError;

pub const EPH_LEN: usize = 65;
pub const TAG_LEN: usize = 16;
pub const INFO_LEN: usize = 20;
pub const PSK_LEN: usize = 32;
pub const HINT_LEN: usize = 8;

const NAME_NN: &[u8] = b"Noise_NN_P256_AESGCM_SHA256";
const NAME_NNPSK2: &[u8] = b"Noise_NNpsk2_P256_AESGCM_SHA256";
const PROLOGUE_LABEL: &[u8] = b"bledrop v3";
const BULK_LABEL: &[u8] = b"bledrop v3 bulk";
const RESUME_LABEL: &[u8] = b"bledrop v3 resume";
/// The length of a pairing run's resume id (SPEC.md §6.1).
pub const RESUME_ID_LEN: usize = 16;

fn err(msg: &'static str) -> ProtocolError {
    ProtocolError(msg)
}

/// The `mode` byte of MSG (§4).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mode {
    Anon = 0x00,
    Paired = 0x01,
    Pair = 0x02,
}

impl Mode {
    pub fn from_byte(b: u8) -> Option<Mode> {
        match b {
            0x00 => Some(Mode::Anon),
            0x01 => Some(Mode::Paired),
            0x02 => Some(Mode::Pair),
            _ => None,
        }
    }

    fn name(self) -> &'static [u8] {
        match self {
            Mode::Paired => NAME_NNPSK2,
            Mode::Anon | Mode::Pair => NAME_NN,
        }
    }

    fn has_psk(self) -> bool {
        self == Mode::Paired
    }
}

fn prologue(mode: Mode, info: &[u8; INFO_LEN]) -> Vec<u8> {
    [PROLOGUE_LABEL, &[mode as u8], info].concat()
}

// --------------------------------------------------------- CipherState ---

#[derive(Clone)]
struct CipherState {
    k: Option<[u8; 32]>,
    n: u64,
}

impl Drop for CipherState {
    fn drop(&mut self) {
        if let Some(k) = self.k.as_mut() {
            k.zeroize();
        }
    }
}

impl CipherState {
    fn empty() -> CipherState {
        CipherState { k: None, n: 0 }
    }

    fn keyed(k: [u8; 32]) -> CipherState {
        CipherState { k: Some(k), n: 0 }
    }

    fn nonce(&self) -> [u8; 12] {
        let mut nonce = [0u8; 12];
        nonce[4..].copy_from_slice(&self.n.to_be_bytes());
        nonce
    }

    fn next(&mut self) -> Result<(), ProtocolError> {
        // n = 2^64 - 1 is reserved by Noise; reaching it ends the session.
        if self.n == u64::MAX - 1 {
            return Err(err("Noise nonce exhausted"));
        }
        self.n += 1;
        Ok(())
    }

    fn encrypt(&mut self, ad: &[u8], plain: &[u8]) -> Result<Vec<u8>, ProtocolError> {
        let Some(k) = self.k else {
            return Ok(plain.to_vec());
        };
        let out = Aes256Gcm::new(&k.into())
            .encrypt(
                Nonce::from_slice(&self.nonce()),
                Payload {
                    msg: plain,
                    aad: ad,
                },
            )
            .map_err(|_| err("encrypt failed"))?;
        self.next()?;
        Ok(out)
    }

    fn decrypt(&mut self, ad: &[u8], ct: &[u8]) -> Result<Vec<u8>, ProtocolError> {
        let Some(k) = self.k else {
            return Ok(ct.to_vec());
        };
        let out = Aes256Gcm::new(&k.into())
            .decrypt(
                Nonce::from_slice(&self.nonce()),
                Payload { msg: ct, aad: ad },
            )
            .map_err(|_| err("decrypt failed"))?;
        self.next()?;
        Ok(out)
    }
}

// ------------------------------------------------------ SymmetricState ---

#[derive(Clone)]
struct SymmetricState {
    ck: [u8; 32],
    h: [u8; 32],
    cs: CipherState,
}

impl Drop for SymmetricState {
    fn drop(&mut self) {
        self.ck.zeroize();
    }
}

/// Noise `HKDF(ck, ikm, n)`, which is RFC 5869 with salt `ck` and empty info.
fn noise_hkdf<const N: usize>(ck: &[u8; 32], ikm: &[u8]) -> [[u8; 32]; N] {
    let mut okm = vec![0u8; 32 * N];
    Hkdf::<Sha256>::new(Some(ck), ikm)
        .expand(&[], &mut okm)
        .expect("at most 96 bytes");
    let mut out = [[0u8; 32]; N];
    for (i, chunk) in okm.chunks(32).enumerate() {
        out[i].copy_from_slice(chunk);
    }
    okm.zeroize();
    out
}

impl SymmetricState {
    fn new(name: &[u8]) -> SymmetricState {
        let mut h = [0u8; 32];
        if name.len() <= 32 {
            h[..name.len()].copy_from_slice(name);
        } else {
            h = Sha256::digest(name).into();
        }
        SymmetricState {
            ck: h,
            h,
            cs: CipherState::empty(),
        }
    }

    fn mix_hash(&mut self, data: &[u8]) {
        let mut d = Sha256::new();
        d.update(self.h);
        d.update(data);
        self.h = d.finalize().into();
    }

    fn mix_key(&mut self, ikm: &[u8]) {
        let [ck, k] = noise_hkdf::<2>(&self.ck, ikm);
        self.ck = ck;
        self.cs = CipherState::keyed(k);
    }

    fn mix_key_and_hash(&mut self, ikm: &[u8]) {
        let [ck, temp_h, k] = noise_hkdf::<3>(&self.ck, ikm);
        self.ck = ck;
        self.mix_hash(&temp_h);
        self.cs = CipherState::keyed(k);
    }

    fn encrypt_and_hash(&mut self, plain: &[u8]) -> Result<Vec<u8>, ProtocolError> {
        let h = self.h;
        let ct = self.cs.encrypt(&h, plain)?;
        self.mix_hash(&ct);
        Ok(ct)
    }

    fn decrypt_and_hash(&mut self, ct: &[u8]) -> Result<Vec<u8>, ProtocolError> {
        let h = self.h;
        let plain = self.cs.decrypt(&h, ct)?;
        self.mix_hash(ct);
        Ok(plain)
    }

    /// The files' bulk key (SPEC.md §8.2): RFC 5869 with salt `ck`, from the
    /// chaining key `Split` uses.
    fn bulk_key(&self) -> [u8; 32] {
        let mut out = [0u8; 32];
        Hkdf::<Sha256>::new(Some(&self.ck), &[])
            .expand(BULK_LABEL, &mut out)
            .expect("32 bytes");
        out
    }

    /// The id a pairing run is resumed by (SPEC.md §6.1): RFC 5869 with salt `ck`,
    /// as the bulk key. Only the two ends hold `ck`, so nobody else can name the run.
    fn resume_id(&self) -> [u8; RESUME_ID_LEN] {
        let mut out = [0u8; RESUME_ID_LEN];
        Hkdf::<Sha256>::new(Some(&self.ck), &[])
            .expand(RESUME_LABEL, &mut out)
            .expect("16 bytes");
        out
    }

    fn split(&self) -> (CipherState, CipherState) {
        let [k1, k2] = noise_hkdf::<2>(&self.ck, &[]);
        (CipherState::keyed(k1), CipherState::keyed(k2))
    }
}

fn public(key: &SecretKey) -> [u8; EPH_LEN] {
    let mut out = [0u8; EPH_LEN];
    out.copy_from_slice(key.public_key().to_sec1_point(false).as_bytes());
    out
}

fn dh(key: &SecretKey, peer: &[u8]) -> Result<[u8; 32], ProtocolError> {
    if peer.len() != EPH_LEN || peer[0] != 0x04 {
        return Err(err("ephemeral must be an uncompressed P-256 point"));
    }
    let peer = PublicKey::from_sec1_bytes(peer).map_err(|_| err("ephemeral is not on P-256"))?;
    let shared = diffie_hellman(key.to_nonzero_scalar(), peer.as_affine());
    let mut out = [0u8; 32];
    out.copy_from_slice(shared.raw_secret_bytes());
    Ok(out)
}

/// The state both sides reach after the first message `-> e` with its empty
/// payload: initialize, prologue, `e` (and `MixKey(e)` in psk modes), the
/// empty payload. Returns the state and the payload ciphertext (empty, or the
/// 16-byte tag in NNpsk2), which the wire leaves out.
fn after_first(
    mode: Mode,
    info: &[u8; INFO_LEN],
    e_r: &[u8; EPH_LEN],
) -> Result<(SymmetricState, Vec<u8>), ProtocolError> {
    let mut ss = SymmetricState::new(mode.name());
    ss.mix_hash(&prologue(mode, info));
    ss.mix_hash(e_r);
    if mode.has_psk() {
        ss.mix_key(e_r);
    }
    let tag = ss.encrypt_and_hash(&[])?;
    Ok((ss, tag))
}

fn hint(psk: &[u8; PSK_LEN], h: &[u8; 32]) -> [u8; HINT_LEN] {
    let mut m = <Hmac<Sha256> as KeyInit>::new_from_slice(psk).expect("HMAC takes any key");
    m.update(h);
    let full = m.finalize().into_bytes();
    let mut out = [0u8; HINT_LEN];
    out.copy_from_slice(&full[..HINT_LEN]);
    out
}

fn check_psk(mode: Mode, psk: Option<&[u8; PSK_LEN]>) -> Result<(), ProtocolError> {
    if mode.has_psk() != psk.is_some() {
        return Err(err("PAIRED takes a PSK and only PAIRED does"));
    }
    Ok(())
}

// ------------------------------------------------------------- session ---

/// A finished handshake: transport ciphers and the handshake hash `h`.
pub struct Session {
    send: CipherState,
    recv: CipherState,
    h: [u8; 32],
    bulk: [u8; 32],
    resume: [u8; RESUME_ID_LEN],
}

impl Drop for Session {
    fn drop(&mut self) {
        self.bulk.zeroize();
    }
}

impl Session {
    /// The key that seals a files body (§8.2).
    pub fn bulk_key(&self) -> [u8; 32] {
        self.bulk
    }

    /// The id a pairing run on this session is resumed by (§6.1).
    pub fn resume_id(&self) -> [u8; RESUME_ID_LEN] {
        self.resume
    }

    /// The handshake hash after MSG: pairing's `sid` (§6).
    pub fn handshake_hash(&self) -> [u8; 32] {
        self.h
    }

    /// A transport message (ACK, PAIR_CHAL, PAIR_FIN), with empty AD.
    pub fn seal(&mut self, plain: &[u8]) -> Result<Vec<u8>, ProtocolError> {
        self.send.encrypt(&[], plain)
    }

    pub fn open(&mut self, ct: &[u8]) -> Result<Vec<u8>, ProtocolError> {
        self.recv.decrypt(&[], ct)
    }
}

/// The BLE receiver, which is the Noise initiator.
pub struct Receiver {
    e: SecretKey,
    e_pub: [u8; EPH_LEN],
}

impl Receiver {
    /// A fresh ephemeral. Send `hello()` as HELLO.
    pub fn new() -> Receiver {
        let e = SecretKey::generate();
        let e_pub = public(&e);
        Receiver { e, e_pub }
    }

    pub fn hello(&self) -> [u8; EPH_LEN] {
        self.e_pub
    }

    /// The state for the mode MSG named. For PAIRED, try `hint` with each PSK
    /// held, then `read` with those that match.
    pub fn prepare(
        &self,
        mode: Mode,
        info: &[u8; INFO_LEN],
    ) -> Result<Prepared<'_>, ProtocolError> {
        let (ss, _) = after_first(mode, info, &self.e_pub)?;
        Ok(Prepared {
            receiver: self,
            mode,
            ss,
        })
    }
}

impl Default for Receiver {
    fn default() -> Self {
        Receiver::new()
    }
}

/// A receiver's handshake state after HELLO, for one mode.
pub struct Prepared<'a> {
    receiver: &'a Receiver,
    mode: Mode,
    ss: SymmetricState,
}

impl Prepared<'_> {
    /// The 8-byte hint a sender holding `psk` puts in MSG.
    pub fn hint(&self, psk: &[u8; PSK_LEN]) -> [u8; HINT_LEN] {
        hint(psk, &self.ss.h)
    }

    /// Reads the Noise message of MSG (`e, ee[, psk]` and the payload).
    /// Leaves this state untouched, so the next PSK can be tried.
    pub fn read(
        &self,
        psk: Option<&[u8; PSK_LEN]>,
        msg: &[u8],
    ) -> Result<(Session, Vec<u8>), ProtocolError> {
        check_psk(self.mode, psk)?;
        if msg.len() < EPH_LEN + TAG_LEN {
            return Err(err("MSG is too short"));
        }
        let mut ss = self.ss.clone();
        let (e_s, ct) = msg.split_at(EPH_LEN);
        ss.mix_hash(e_s);
        if self.mode.has_psk() {
            ss.mix_key(e_s);
        }
        let mut shared = dh(&self.receiver.e, e_s)?;
        ss.mix_key(&shared);
        shared.zeroize();
        if let Some(psk) = psk {
            ss.mix_key_and_hash(psk);
        }
        let payload = ss.decrypt_and_hash(ct)?;
        let (c1, c2) = ss.split();
        Ok((
            Session {
                send: c1,
                recv: c2,
                h: ss.h,
                bulk: ss.bulk_key(),
                resume: ss.resume_id(),
            },
            payload,
        ))
    }
}

/// What [`respond`] gives the sender: the session, the Noise message of MSG,
/// and in PAIRED mode the hint that goes before it.
pub type Responded = (Session, Vec<u8>, Option<[u8; HINT_LEN]>);

/// The BLE sender, which is the Noise responder: it reads HELLO and writes MSG
/// in one step. Returns the session, the Noise message of MSG, and in PAIRED
/// mode the hint that goes before it.
pub fn respond(
    mode: Mode,
    info: &[u8; INFO_LEN],
    hello: &[u8],
    psk: Option<&[u8; PSK_LEN]>,
    payload: &[u8],
) -> Result<Responded, ProtocolError> {
    respond_with(mode, info, hello, psk, payload, SecretKey::generate())
}

fn respond_with(
    mode: Mode,
    info: &[u8; INFO_LEN],
    hello: &[u8],
    psk: Option<&[u8; PSK_LEN]>,
    payload: &[u8],
    e: SecretKey,
) -> Result<Responded, ProtocolError> {
    check_psk(mode, psk)?;
    let e_r: &[u8; EPH_LEN] = hello
        .try_into()
        .map_err(|_| err("HELLO must be 65 bytes"))?;
    let (mut ss, _) = after_first(mode, info, e_r)?;
    let hint = psk.map(|psk| hint(psk, &ss.h));
    let e_pub = public(&e);
    ss.mix_hash(&e_pub);
    if mode.has_psk() {
        ss.mix_key(&e_pub);
    }
    let mut shared = dh(&e, e_r)?;
    ss.mix_key(&shared);
    shared.zeroize();
    if let Some(psk) = psk {
        ss.mix_key_and_hash(psk);
    }
    let ct = ss.encrypt_and_hash(payload)?;
    let (c1, c2) = ss.split();
    let msg = [e_pub.as_slice(), &ct].concat();
    Ok((
        Session {
            send: c2,
            recv: c1,
            h: ss.h,
            bulk: ss.bulk_key(),
            resume: ss.resume_id(),
        },
        msg,
        hint,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    const INFO: [u8; INFO_LEN] = [
        3, 1, 0x81, 0, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9,
    ];
    const PSK: [u8; PSK_LEN] = [0x42; PSK_LEN];

    fn psk_for(mode: Mode) -> Option<&'static [u8; PSK_LEN]> {
        mode.has_psk().then_some(&PSK)
    }

    #[test]
    fn each_mode_round_trips_and_both_sides_agree() {
        for mode in [Mode::Anon, Mode::Paired, Mode::Pair] {
            let receiver = Receiver::new();
            let (mut s_sess, msg, hint) =
                respond(mode, &INFO, &receiver.hello(), psk_for(mode), b"hi").unwrap();
            let prepared = receiver.prepare(mode, &INFO).unwrap();
            assert_eq!(hint, psk_for(mode).map(|p| prepared.hint(p)));
            let (mut r_sess, payload) = prepared.read(psk_for(mode), &msg).unwrap();
            assert_eq!(payload, b"hi");
            assert_eq!(s_sess.bulk_key(), r_sess.bulk_key());
            assert_eq!(s_sess.resume_id(), r_sess.resume_id());
            assert_ne!(&s_sess.resume_id()[..], &s_sess.bulk_key()[..16]);
            assert_eq!(r_sess.handshake_hash(), s_sess.handshake_hash());
            let ack = r_sess.seal(&[0x00]).unwrap();
            assert_eq!(s_sess.open(&ack).unwrap(), [0x00]);
            let fin = s_sess.seal(b"fin").unwrap();
            assert_eq!(r_sess.open(&fin).unwrap(), b"fin");
        }
    }

    #[test]
    fn a_wrong_psk_mode_or_info_fails_at_the_first_tag() {
        let receiver = Receiver::new();
        let (_, msg, _) =
            respond(Mode::Paired, &INFO, &receiver.hello(), Some(&PSK), b"x").unwrap();
        let prepared = receiver.prepare(Mode::Paired, &INFO).unwrap();
        assert!(prepared.read(Some(&[0x43; PSK_LEN]), &msg).is_err());
        assert!(
            prepared.read(Some(&PSK), &msg).is_ok(),
            "a failed try leaves the state usable"
        );

        let (_, msg, _) = respond(Mode::Anon, &INFO, &receiver.hello(), None, b"x").unwrap();
        assert!(receiver
            .prepare(Mode::Pair, &INFO)
            .unwrap()
            .read(None, &msg)
            .is_err());
        let mut other = INFO;
        other[2] = 0x82;
        assert!(receiver
            .prepare(Mode::Anon, &other)
            .unwrap()
            .read(None, &msg)
            .is_err());
        assert!(receiver
            .prepare(Mode::Anon, &INFO)
            .unwrap()
            .read(None, &msg)
            .is_ok());
    }

    #[test]
    fn the_hint_differs_per_session_and_per_psk() {
        let a = Receiver::new()
            .prepare(Mode::Paired, &INFO)
            .unwrap()
            .hint(&PSK);
        let b = Receiver::new()
            .prepare(Mode::Paired, &INFO)
            .unwrap()
            .hint(&PSK);
        assert_ne!(a, b);
        let r = Receiver::new();
        let p = r.prepare(Mode::Paired, &INFO).unwrap();
        assert_ne!(p.hint(&PSK), p.hint(&[0x43; PSK_LEN]));
    }

    #[test]
    fn a_psk_only_goes_with_paired_and_bad_points_are_refused() {
        let receiver = Receiver::new();
        assert!(respond(Mode::Anon, &INFO, &receiver.hello(), Some(&PSK), b"").is_err());
        assert!(respond(Mode::Paired, &INFO, &receiver.hello(), None, b"").is_err());
        let mut bad = receiver.hello();
        bad[64] ^= 1;
        assert!(respond(Mode::Anon, &INFO, &bad, None, b"").is_err());
        assert!(respond(Mode::Anon, &INFO, &bad[..33], None, b"").is_err());
    }

    #[test]
    fn a_tampered_msg_fails() {
        let receiver = Receiver::new();
        let (_, msg, _) = respond(Mode::Anon, &INFO, &receiver.hello(), None, b"payload").unwrap();
        for at in [0usize, 10, EPH_LEN, msg.len() - 1] {
            let mut bad = msg.clone();
            bad[at] ^= 1;
            assert!(
                receiver
                    .prepare(Mode::Anon, &INFO)
                    .unwrap()
                    .read(None, &bad)
                    .is_err(),
                "flip at {at}"
            );
        }
    }

    // --- cross-checks against snow, an independent Noise implementation ---

    fn snow_builder(mode: Mode) -> snow::Builder<'static> {
        let name = std::str::from_utf8(mode.name()).unwrap();
        let mut b = snow::Builder::new(name.parse().unwrap());
        if mode.has_psk() {
            b = b.psk(2, &PSK).unwrap();
        }
        b
    }

    #[test]
    fn our_sender_talks_to_a_snow_receiver() {
        for mode in [Mode::Anon, Mode::Paired] {
            let p = prologue(mode, &INFO);
            let mut snow_r = snow_builder(mode)
                .prologue(&p)
                .unwrap()
                .build_initiator()
                .unwrap();
            let mut buf = [0u8; 1024];
            let n = snow_r.write_message(&[], &mut buf).unwrap();
            let expected_first = if mode.has_psk() {
                EPH_LEN + TAG_LEN
            } else {
                EPH_LEN
            };
            assert_eq!(n, expected_first);
            let (mut ours, msg, _) =
                respond(mode, &INFO, &buf[..EPH_LEN], psk_for(mode), b"secret").unwrap();
            let mut out = [0u8; 1024];
            let n = snow_r.read_message(&msg, &mut out).unwrap();
            assert_eq!(&out[..n], b"secret");
            assert_eq!(snow_r.get_handshake_hash(), ours.handshake_hash());
            let mut snow_t = snow_r.into_transport_mode().unwrap();
            let n = snow_t.write_message(&[0x05], &mut buf).unwrap();
            assert_eq!(ours.open(&buf[..n]).unwrap(), [0x05]);
            let fin = ours.seal(b"fin").unwrap();
            let n = snow_t.read_message(&fin, &mut out).unwrap();
            assert_eq!(&out[..n], b"fin");
        }
    }

    #[test]
    fn a_snow_sender_talks_to_our_receiver() {
        for mode in [Mode::Anon, Mode::Paired] {
            let p = prologue(mode, &INFO);
            let mut snow_s = snow_builder(mode)
                .prologue(&p)
                .unwrap()
                .build_responder()
                .unwrap();
            let receiver = Receiver::new();
            let (_, tag) = after_first(mode, &INFO, &receiver.hello()).unwrap();
            let first = [receiver.hello().as_slice(), &tag].concat();
            let mut out = [0u8; 1024];
            assert_eq!(snow_s.read_message(&first, &mut out).unwrap(), 0);
            let mut msg = [0u8; 1024];
            let n = snow_s.write_message(b"from snow", &mut msg).unwrap();
            let (mut ours, payload) = receiver
                .prepare(mode, &INFO)
                .unwrap()
                .read(psk_for(mode), &msg[..n])
                .unwrap();
            assert_eq!(payload, b"from snow");
            assert_eq!(snow_s.get_handshake_hash(), ours.handshake_hash());
            let mut snow_t = snow_s.into_transport_mode().unwrap();
            let ack = ours.seal(&[0x00, 1, 2]).unwrap();
            let n = snow_t.read_message(&ack, &mut out).unwrap();
            assert_eq!(&out[..n], &[0x00, 1, 2]);
        }
    }
}
