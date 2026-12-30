//! v3 pairing (SPEC.md §6): a 6-digit code through CPace, plus a fresh
//! ML-KEM-768 key, gives both devices a 32-byte PSK for later PAIRED sessions.
//!
//! CPace is `CPACE-P256_XMD:SHA-256_SSWU_NU_-SHA256` from draft-irtf-cfrg-cpace-21,
//! initiator-responder: the receiver (who shows the code) is A and sends `Y_R`
//! first, in PAIR_CHAL; the sender is B. ADa and ADb are empty.
//!
//! Records (Noise transport plaintexts, fixed layout):
//! - PAIR_CHAL: `Y_R (65) ‖ ek (1184)`
//! - PAIR_FIN:  `Y_S (65) ‖ ct (1088) ‖ mac_S (32) ‖ first payload (optional)`
//! - ACK status=paired: data is `mac_R (32)`

use hkdf::Hkdf;
use hmac::{Hmac, KeyInit, Mac};
use ml_kem::array::Array;
use ml_kem::kem::{Ciphertext, Decapsulate, KeyExport};
use ml_kem::{DecapsulationKey, EncapsulationKey, MlKem768};
use p256::elliptic_curve::sec1::ToSec1Point;
use p256::elliptic_curve::Generate;
use p256::hash2curve::GroupDigest;
use p256::{NistP256, NonZeroScalar, ProjectivePoint, PublicKey};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;
use zeroize::Zeroize;

use crate::protocol::ProtocolError;

pub const CODE_LEN: usize = 6;
pub const DEVICE_ID_LEN: usize = 16;
pub const SHARE_LEN: usize = 65;
pub const MLKEM_CT_LEN: usize = 1088;
pub const MAC_LEN: usize = 32;
pub const PSK_LEN: usize = 32;
/// An ML-KEM-768 public key.
pub const MLKEM_PUBLIC_LEN: usize = 1184;
pub const CHAL_LEN: usize = SHARE_LEN + MLKEM_PUBLIC_LEN;
pub const FIN_LEN: usize = SHARE_LEN + MLKEM_CT_LEN + MAC_LEN;

const DSI: &[u8] = b"CPaceP256_XMD:SHA-256_SSWU_NU_";
const DST: &[u8] = b"CPaceP256_XMD:SHA-256_SSWU_NU__DST";
const DSI_ISK: &[u8] = b"CPaceP256_XMD:SHA-256_SSWU_NU__ISK";
/// SHA-256's input block size, `H.s_in_bytes` in the draft.
const S_IN_BYTES: usize = 64;

const CI_LABEL: &[u8] = b"bledrop v3 pair";
const PSK_INFO: &[u8] = b"bledrop v3 psk";
const CONFIRM_INFO: &[u8] = b"bledrop v3 confirm";

fn err(msg: &'static str) -> ProtocolError {
    ProtocolError(msg)
}

// ---------------------------------------------------------------- CPace ---

/// LEB128 length, then the bytes (draft §6.3 `prepend_len`).
fn prepend_len(out: &mut Vec<u8>, data: &[u8]) {
    let mut len = data.len();
    loop {
        let byte = (len & 0x7f) as u8;
        len >>= 7;
        if len == 0 {
            out.push(byte);
            break;
        }
        out.push(byte | 0x80);
    }
    out.extend_from_slice(data);
}

fn lv_cat(parts: &[&[u8]]) -> Vec<u8> {
    let mut out = Vec::new();
    for part in parts {
        prepend_len(&mut out, part);
    }
    out
}

fn prepended_len(data: &[u8]) -> usize {
    // LEB128 of len(data) plus the data itself, without copying the data.
    let mut n = data.len();
    let mut digits = 1;
    while n >= 0x80 {
        n >>= 7;
        digits += 1;
    }
    digits + data.len()
}

fn generator_string(prs: &[u8], ci: &[u8], sid: &[u8]) -> Vec<u8> {
    let zpad = S_IN_BYTES.saturating_sub(prepended_len(prs) + prepended_len(DSI) + 1);
    lv_cat(&[DSI, prs, &vec![0u8; zpad], ci, sid])
}

fn calculate_generator(
    prs: &[u8],
    ci: &[u8],
    sid: &[u8],
) -> Result<ProjectivePoint, ProtocolError> {
    let gen = generator_string(prs, ci, sid);
    NistP256::encode_from_bytes(&[&gen], &[DST]).map_err(|_| err("CPace generator failed"))
}

fn encode(point: &ProjectivePoint) -> [u8; SHARE_LEN] {
    let mut out = [0u8; SHARE_LEN];
    out.copy_from_slice(point.to_affine().to_sec1_point(false).as_bytes());
    out
}

/// `G.scalar_mult_vfy`: the x-coordinate of `s·Y`, or an error when `Y` is not an
/// uncompressed point on the curve or the product is the identity.
fn scalar_mult_vfy(s: &NonZeroScalar, y: &[u8]) -> Result<[u8; 32], ProtocolError> {
    if y.len() != SHARE_LEN || y[0] != 0x04 {
        return Err(err("CPace share must be an uncompressed P-256 point"));
    }
    let point = PublicKey::from_sec1_bytes(y).map_err(|_| err("CPace share is not on P-256"))?;
    let k = (point.to_projective() * **s).to_affine();
    let encoded = k.to_sec1_point(false);
    let x = encoded
        .x()
        .ok_or(err("CPace shared point is the identity"))?;
    let mut out = [0u8; 32];
    out.copy_from_slice(x);
    Ok(out)
}

/// ISK with `transcript_ir(Ya, "", Yb, "")`.
fn isk(sid: &[u8], k: &[u8; 32], ya: &[u8], ada: &[u8], yb: &[u8], adb: &[u8]) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(lv_cat(&[DSI_ISK, sid, k]));
    h.update(lv_cat(&[ya, ada]));
    h.update(lv_cat(&[yb, adb]));
    h.finalize().into()
}

// -------------------------------------------------------------- pairing ---

/// The two `device_id`s, the receiver's (from INFO) and the sender's (from MSG).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Ids {
    pub receiver: [u8; DEVICE_ID_LEN],
    pub sender: [u8; DEVICE_ID_LEN],
}

impl Ids {
    fn ci(&self) -> Vec<u8> {
        [CI_LABEL, &self.receiver, &self.sender].concat()
    }

    fn psk_info(&self) -> Vec<u8> {
        [PSK_INFO, &self.receiver, &self.sender].concat()
    }
}

/// A fresh code: 6 ASCII digits, uniform over 000000–999999.
pub fn new_code() -> Result<[u8; CODE_LEN], ProtocolError> {
    // 2^32 - (2^32 mod 10^6): drawing below this keeps every code equally likely.
    const LIMIT: u32 = u32::MAX - (u32::MAX % 1_000_000) - 1;
    loop {
        let mut raw = [0u8; 4];
        getrandom::getrandom(&mut raw).map_err(|_| err("no system randomness"))?;
        let n = u32::from_be_bytes(raw);
        if n <= LIMIT {
            return Ok(code_digits(n % 1_000_000));
        }
    }
}

fn code_digits(mut n: u32) -> [u8; CODE_LEN] {
    let mut out = [b'0'; CODE_LEN];
    for slot in out.iter_mut().rev() {
        *slot = b'0' + (n % 10) as u8;
        n /= 10;
    }
    out
}

/// What the user typed, as 6 ASCII digits. Spaces are allowed between digits.
pub fn parse_code(typed: &str) -> Result<[u8; CODE_LEN], ProtocolError> {
    let digits: Vec<u8> = typed.bytes().filter(|b| *b != b' ').collect();
    if digits.len() != CODE_LEN || !digits.iter().all(u8::is_ascii_digit) {
        return Err(err("the code is 6 digits"));
    }
    let mut out = [0u8; CODE_LEN];
    out.copy_from_slice(&digits);
    Ok(out)
}

struct Keys {
    psk: [u8; PSK_LEN],
    confirm: [u8; 32],
}

impl Drop for Keys {
    fn drop(&mut self) {
        self.psk.zeroize();
        self.confirm.zeroize();
    }
}

fn keys(h: &[u8; 32], ids: &Ids, isk: &[u8; 32], ss: &[u8]) -> Keys {
    let mut ikm = [isk.as_slice(), ss].concat();
    let hk = Hkdf::<Sha256>::new(Some(h), &ikm);
    ikm.zeroize();
    let mut psk = [0u8; PSK_LEN];
    let mut confirm = [0u8; 32];
    hk.expand(&ids.psk_info(), &mut psk)
        .expect("32 bytes fits HKDF");
    hk.expand(CONFIRM_INFO, &mut confirm)
        .expect("32 bytes fits HKDF");
    Keys { psk, confirm }
}

fn mac(
    confirm: &[u8; 32],
    role: u8,
    h: &[u8; 32],
    y_r: &[u8],
    y_s: &[u8],
    ct: &[u8],
) -> [u8; MAC_LEN] {
    let mut m = <Hmac<Sha256> as KeyInit>::new_from_slice(confirm).expect("HMAC takes any key");
    m.update(&[role]);
    m.update(h);
    m.update(y_r);
    m.update(y_s);
    m.update(ct);
    m.finalize().into_bytes().into()
}

/// The receiver's half: it showed `code`, sent PAIR_CHAL, and waits for PAIR_FIN.
pub struct ReceiverPairing {
    y: NonZeroScalar,
    y_r: [u8; SHARE_LEN],
    dk: DecapsulationKey<MlKem768>,
    sid: [u8; 32],
    ids: Ids,
}

/// What a finished pairing gives the receiver.
pub struct ReceiverPaired {
    pub psk: [u8; PSK_LEN],
    /// The ACK data for status `paired`.
    pub mac_r: [u8; MAC_LEN],
    /// The first payload that rode in PAIR_FIN, if any. Open it only now, after
    /// `mac_S` has verified.
    pub first_payload: Vec<u8>,
}

impl Drop for ReceiverPaired {
    fn drop(&mut self) {
        self.psk.zeroize();
    }
}

impl ReceiverPairing {
    /// Starts a pairing after MSG mode=PAIR. `h` is the Noise handshake hash after
    /// MSG. Returns the state and the PAIR_CHAL body.
    pub fn start(
        code: &[u8; CODE_LEN],
        h: &[u8; 32],
        ids: Ids,
    ) -> Result<(Self, Vec<u8>), ProtocolError> {
        let mut kem_seed = [0u8; 64];
        getrandom::getrandom(&mut kem_seed).map_err(|_| err("no system randomness"))?;
        let started = Self::start_with(code, h, ids, NonZeroScalar::generate(), &kem_seed);
        kem_seed.zeroize();
        started
    }

    fn start_with(
        code: &[u8; CODE_LEN],
        h: &[u8; 32],
        ids: Ids,
        y: NonZeroScalar,
        kem_seed: &[u8; 64],
    ) -> Result<(Self, Vec<u8>), ProtocolError> {
        let g = calculate_generator(code, &ids.ci(), h)?;
        let y_r = encode(&(g * *y));
        let dk = DecapsulationKey::<MlKem768>::from_seed((*kem_seed).into());
        let ek = dk.encapsulation_key().to_bytes();
        let chal = [y_r.as_slice(), ek.as_slice()].concat();
        Ok((
            ReceiverPairing {
                y,
                y_r,
                dk,
                sid: *h,
                ids,
            },
            chal,
        ))
    }

    /// Checks PAIR_FIN. Any error means a wrong code or a forged record; the
    /// receiver erases the code and stores nothing.
    pub fn finish(self, fin: &[u8]) -> Result<ReceiverPaired, ProtocolError> {
        if fin.len() < FIN_LEN {
            return Err(err("PAIR_FIN is too short"));
        }
        let (y_s, rest) = fin.split_at(SHARE_LEN);
        let (ct, rest) = rest.split_at(MLKEM_CT_LEN);
        let (mac_s, first_payload) = rest.split_at(MAC_LEN);
        let mut k = scalar_mult_vfy(&self.y, y_s)?;
        let mut shared = isk(&self.sid, &k, &self.y_r, &[], y_s, &[]);
        k.zeroize();
        let kem_ct = Ciphertext::<MlKem768>::try_from(ct)
            .map_err(|_| err("PAIR_FIN has a bad ML-KEM ciphertext"))?;
        let ss = self.dk.decapsulate(&kem_ct);
        let keys = keys(&self.sid, &self.ids, &shared, ss.as_slice());
        shared.zeroize();
        let want = mac(&keys.confirm, b'S', &self.sid, &self.y_r, y_s, ct);
        if !bool::from(want.ct_eq(mac_s)) {
            return Err(err("pairing did not verify"));
        }
        Ok(ReceiverPaired {
            psk: keys.psk,
            mac_r: mac(&keys.confirm, b'R', &self.sid, &self.y_r, y_s, ct),
            first_payload: first_payload.to_vec(),
        })
    }
}

/// The sender's half after it wrote PAIR_FIN: it waits for ACK status=paired.
pub struct SenderPairing {
    psk: [u8; PSK_LEN],
    mac_r: [u8; MAC_LEN],
}

impl Drop for SenderPairing {
    fn drop(&mut self) {
        self.psk.zeroize();
    }
}

impl SenderPairing {
    /// Answers PAIR_CHAL with the code the user typed. Returns the state and the
    /// PAIR_FIN body without a first payload (append one to it if there is one).
    pub fn respond(
        code: &[u8; CODE_LEN],
        h: &[u8; 32],
        ids: Ids,
        chal: &[u8],
    ) -> Result<(Self, Vec<u8>), ProtocolError> {
        let mut m = [0u8; 32];
        getrandom::getrandom(&mut m).map_err(|_| err("no system randomness"))?;
        let responded = Self::respond_with(code, h, ids, chal, NonZeroScalar::generate(), &m);
        m.zeroize();
        responded
    }

    fn respond_with(
        code: &[u8; CODE_LEN],
        h: &[u8; 32],
        ids: Ids,
        chal: &[u8],
        y: NonZeroScalar,
        kem_m: &[u8; 32],
    ) -> Result<(Self, Vec<u8>), ProtocolError> {
        if chal.len() != CHAL_LEN {
            return Err(err("PAIR_CHAL has the wrong length"));
        }
        let (y_r, ek_bytes) = chal.split_at(SHARE_LEN);
        let g = calculate_generator(code, &ids.ci(), h)?;
        let y_s = encode(&(g * *y));
        let mut k = scalar_mult_vfy(&y, y_r)?;
        let mut shared = isk(h, &k, y_r, &[], &y_s, &[]);
        k.zeroize();
        let ek_array =
            Array::try_from(ek_bytes).map_err(|_| err("PAIR_CHAL has a bad ML-KEM key"))?;
        let ek = EncapsulationKey::<MlKem768>::new(&ek_array)
            .map_err(|_| err("PAIR_CHAL has a bad ML-KEM key"))?;
        let (ct, ss) = ek.encapsulate_deterministic(&(*kem_m).into());
        let keys = keys(h, &ids, &shared, ss.as_slice());
        shared.zeroize();
        let mac_s = mac(&keys.confirm, b'S', h, y_r, &y_s, ct.as_slice());
        let mac_r = mac(&keys.confirm, b'R', h, y_r, &y_s, ct.as_slice());
        let fin = [y_s.as_slice(), ct.as_slice(), &mac_s].concat();
        Ok((
            SenderPairing {
                psk: keys.psk,
                mac_r,
            },
            fin,
        ))
    }

    /// Checks the ACK's `mac_R` and returns the PSK to store.
    pub fn confirm(self, mac_r: &[u8]) -> Result<[u8; PSK_LEN], ProtocolError> {
        if !bool::from(self.mac_r.ct_eq(mac_r)) {
            return Err(err("pairing did not verify"));
        }
        Ok(self.psk)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use p256::elliptic_curve::PrimeField;
    use p256::Scalar;

    fn unhex(s: &str) -> Vec<u8> {
        hex::decode(s.replace([' ', '\n'], "")).unwrap()
    }

    fn scalar(s: &str) -> NonZeroScalar {
        let bytes: [u8; 32] = unhex(s).try_into().unwrap();
        NonZeroScalar::new(Scalar::from_repr(bytes.into()).unwrap()).unwrap()
    }

    #[test]
    fn lengths_follow_leb128() {
        assert_eq!(
            lv_cat(&[b"1234", b"5", b"", b"678"]),
            unhex("043132333401350003363738")
        );
        let mut out = Vec::new();
        prepend_len(&mut out, &[0u8; 128]);
        assert_eq!(&out[..2], &[0x80, 0x01]);
        assert_eq!(prepended_len(&[0u8; 128]), 130);
        assert_eq!(prepended_len(b""), 1);
    }

    /// draft-irtf-cfrg-cpace-21 appendix B.5 (P-256, SHA-256).
    #[test]
    fn cpace_matches_the_draft_vectors() {
        let prs = b"Password";
        let ci = unhex("0b415f696e69746961746f720b425f726573706f6e646572");
        let sid = unhex("34b36454cab2e7842c389f7d88ecb7df");
        let gen = generator_string(prs, &ci, &sid);
        assert_eq!(gen.len(), 106);
        assert_eq!(
            hex::encode(&gen),
            format!(
                "1e{}0850617373776f726417{}18{}10{}",
                hex::encode(DSI),
                "00".repeat(23),
                hex::encode(&ci),
                hex::encode(&sid)
            )
        );
        let g = calculate_generator(prs, &ci, &sid).unwrap();
        assert_eq!(
            hex::encode(encode(&g)),
            "0439bff2b051701594d3e9c7e93be9213af15db42214dfc4f7ee929a6697f774d7ba5fb289b982399e4acd281a988bf058ea7ff6d7ff34fdb72157bb464ff4af87"
        );
        let ya = scalar("37574cfbf1b95ff6a8e2d7be462d4d01e6dde2618f34f4de9df869b24f532c5d");
        let yb = scalar("e5672fc9eb4e721f41d80181ec4c9fd9886668acc48024d33c82bb102aecba52");
        let share_a = encode(&(g * *ya));
        let share_b = encode(&(g * *yb));
        assert_eq!(
            hex::encode(share_a),
            "04cf55f0a53a1b4c43002e1be8171f42737cf20b7cd6177b901ef962c2e2d486b2f738263c6da5aa902fe185ae2cda587df8d27a16fc19c32a7b31aab097919736"
        );
        assert_eq!(
            hex::encode(share_b),
            "046f538f9b8eb4e628bcace0fbba7d36fea44e98334d233c22101a2f28eb3afc1a61b2bd14c0f11b222b5ea34df7756d104e2b5da09c9e8ffa330c150f47e84cef"
        );
        let k_a = scalar_mult_vfy(&ya, &share_b).unwrap();
        let k_b = scalar_mult_vfy(&yb, &share_a).unwrap();
        assert_eq!(k_a, k_b);
        assert_eq!(
            hex::encode(k_a),
            "9dd152b687ded1e071cc0625bd1ffff4c4ccd7d77cb4987c7d1e4ecb3a0db812"
        );
        assert_eq!(
            hex::encode(isk(&sid, &k_a, &share_a, b"ADa", &share_b, b"ADb")),
            "d67704f1c69b85736f273e73198a79fe5e4f60cb405e32f708e0aff5fdb5f9db"
        );
    }

    #[test]
    fn a_share_off_the_curve_or_compressed_is_refused() {
        let y = scalar("37574cfbf1b95ff6a8e2d7be462d4d01e6dde2618f34f4de9df869b24f532c5d");
        let mut bad = [0u8; SHARE_LEN];
        bad[0] = 0x04;
        bad[64] = 1;
        assert!(scalar_mult_vfy(&y, &bad).is_err());
        let g = calculate_generator(b"1", b"", b"").unwrap();
        let compressed = g.to_affine().to_sec1_point(true);
        assert!(scalar_mult_vfy(&y, compressed.as_bytes()).is_err());
        assert!(scalar_mult_vfy(&y, &[0u8]).is_err());
    }

    fn ids() -> Ids {
        Ids {
            receiver: [0x11; DEVICE_ID_LEN],
            sender: [0x22; DEVICE_ID_LEN],
        }
    }

    #[test]
    fn the_same_code_pairs_and_both_keep_one_psk() {
        let code = new_code().unwrap();
        let h = [7u8; 32];
        let (receiver, chal) = ReceiverPairing::start(&code, &h, ids()).unwrap();
        assert_eq!(chal.len(), CHAL_LEN);
        let (sender, mut fin) = SenderPairing::respond(&code, &h, ids(), &chal).unwrap();
        assert_eq!(fin.len(), FIN_LEN);
        fin.extend_from_slice(b"first secret");
        let paired = receiver.finish(&fin).unwrap();
        assert_eq!(paired.first_payload, b"first secret");
        let psk = sender.confirm(&paired.mac_r).unwrap();
        assert_eq!(psk, paired.psk);
    }

    #[test]
    fn a_wrong_code_another_session_or_swapped_ids_does_not_pair() {
        let code = *b"482913";
        let h = [7u8; 32];
        let cases: [(&[u8; CODE_LEN], [u8; 32], Ids); 3] = [
            (b"482914", h, ids()),
            (&code, [8u8; 32], ids()),
            (
                &code,
                h,
                Ids {
                    receiver: ids().sender,
                    sender: ids().receiver,
                },
            ),
        ];
        for (typed, sender_h, sender_ids) in cases {
            let (receiver, chal) = ReceiverPairing::start(&code, &h, ids()).unwrap();
            let (sender, fin) =
                SenderPairing::respond(typed, &sender_h, sender_ids, &chal).unwrap();
            assert!(receiver.finish(&fin).is_err());
            assert!(sender.confirm(&[0u8; MAC_LEN]).is_err());
        }
    }

    #[test]
    fn a_tampered_fin_does_not_pair() {
        let code = *b"000417";
        let h = [3u8; 32];
        for at in [0usize, 1, SHARE_LEN + 5, FIN_LEN - 1] {
            let (receiver, chal) = ReceiverPairing::start(&code, &h, ids()).unwrap();
            let (_, mut fin) = SenderPairing::respond(&code, &h, ids(), &chal).unwrap();
            fin[at] ^= 1;
            assert!(receiver.finish(&fin).is_err(), "flip at {at}");
        }
    }

    #[test]
    fn codes_are_six_digits_and_typing_allows_spaces() {
        for _ in 0..200 {
            let code = new_code().unwrap();
            assert!(code.iter().all(u8::is_ascii_digit));
        }
        assert_eq!(code_digits(417), *b"000417");
        assert_eq!(parse_code("482 913").unwrap(), *b"482913");
        assert!(parse_code("48291").is_err());
        assert!(parse_code("48291a").is_err());
    }

    /// The whole §6 flow on top of the handshake: PAIR session, code, PSK, then a PAIRED
    /// send that only the paired pair can open.
    #[test]
    fn a_pairing_over_noise_gives_a_psk_that_opens_paired_sessions() {
        use crate::noise::{self, Mode, Receiver};
        let info = [
            0x03, 0x02, 0x81, 0x00, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11,
            0x11, 0x11, 0x11, 0x11, 0x11, 0x11,
        ];

        // HELLO, then MSG mode=PAIR carrying the sender's device_id.
        let receiver = Receiver::new();
        let (mut s_sess, msg, _) =
            noise::respond(Mode::Pair, &info, &receiver.hello(), None, &ids().sender).unwrap();
        let (mut r_sess, payload) = receiver
            .prepare(Mode::Pair, &info)
            .unwrap()
            .read(None, &msg)
            .unwrap();
        assert_eq!(payload, ids().sender);
        let h = r_sess.handshake_hash();

        // The receiver shows the code; the user types it on the sender.
        let code = new_code().unwrap();
        let (pairing_r, chal) = ReceiverPairing::start(&code, &h, ids()).unwrap();
        let chal_record = r_sess.seal(&chal).unwrap();
        let chal = s_sess.open(&chal_record).unwrap();
        let typed = parse_code(std::str::from_utf8(&code).unwrap()).unwrap();
        let (pairing_s, mut fin) =
            SenderPairing::respond(&typed, &s_sess.handshake_hash(), ids(), &chal).unwrap();
        fin.extend_from_slice(b"door code 4512");
        let fin_record = s_sess.seal(&fin).unwrap();
        let paired = pairing_r
            .finish(&r_sess.open(&fin_record).unwrap())
            .unwrap();
        assert_eq!(paired.first_payload, b"door code 4512");
        let ack = r_sess
            .seal(&[[0x05].as_slice(), &paired.mac_r].concat())
            .unwrap();
        let ack = s_sess.open(&ack).unwrap();
        assert_eq!(ack[0], 0x05);
        let sender_psk = pairing_s.confirm(&ack[1..]).unwrap();

        // Next send: PAIRED with the stored PSK, found by its hint.
        let receiver = Receiver::new();
        let (_, msg, hint) = noise::respond(
            Mode::Paired,
            &info,
            &receiver.hello(),
            Some(&sender_psk),
            b"next",
        )
        .unwrap();
        let prepared = receiver.prepare(Mode::Paired, &info).unwrap();
        assert_eq!(hint, Some(prepared.hint(&paired.psk)));
        let (_, payload) = prepared.read(Some(&paired.psk), &msg).unwrap();
        assert_eq!(payload, b"next");
    }

    /// Fixed inputs so other implementations can check byte for byte.
    fn vector_run() -> (Vec<u8>, Vec<u8>, [u8; PSK_LEN], [u8; MAC_LEN]) {
        let code = *b"482913";
        let h: [u8; 32] = Sha256::digest(b"bledrop v3 pair vector h").into();
        let y_r = scalar("37574cfbf1b95ff6a8e2d7be462d4d01e6dde2618f34f4de9df869b24f532c5d");
        let y_s = scalar("e5672fc9eb4e721f41d80181ec4c9fd9886668acc48024d33c82bb102aecba52");
        let kem_seed = [0x5a; 64];
        let kem_m = [0xa5; 32];
        let (receiver, chal) =
            ReceiverPairing::start_with(&code, &h, ids(), y_r, &kem_seed).unwrap();
        let (sender, fin) =
            SenderPairing::respond_with(&code, &h, ids(), &chal, y_s, &kem_m).unwrap();
        let paired = receiver.finish(&fin).unwrap();
        let psk = sender.confirm(&paired.mac_r).unwrap();
        assert_eq!(psk, paired.psk);
        (chal, fin, psk, paired.mac_r)
    }

    const VECTOR: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../../vectors/v3-pair.json");

    #[test]
    #[ignore = "writes vectors/v3-pair.json"]
    fn write_pair_vector() {
        let (chal, fin, psk, mac_r) = vector_run();
        let h = hex::encode(Sha256::digest(b"bledrop v3 pair vector h"));
        let json = serde_json::json!({
            "description": "v3 pairing (SPEC.md §6): CPace P-256 + ML-KEM-768 → PSK",
            "code": "482913",
            "h": h,
            "device_id_receiver": hex::encode(ids().receiver),
            "device_id_sender": hex::encode(ids().sender),
            "cpace_scalar_receiver": "37574cfbf1b95ff6a8e2d7be462d4d01e6dde2618f34f4de9df869b24f532c5d",
            "cpace_scalar_sender": "e5672fc9eb4e721f41d80181ec4c9fd9886668acc48024d33c82bb102aecba52",
            "mlkem_seed_receiver": hex::encode([0x5a; 64]),
            "mlkem_m_sender": hex::encode([0xa5; 32]),
            "pair_chal": hex::encode(chal),
            "pair_fin": hex::encode(fin),
            "mac_r": hex::encode(mac_r),
            "psk": hex::encode(psk),
        });
        std::fs::write(VECTOR, serde_json::to_string_pretty(&json).unwrap() + "\n").unwrap();
    }

    #[test]
    fn pair_vector_reproduces() {
        let raw = std::fs::read_to_string(VECTOR).expect("vectors/v3-pair.json");
        let v: serde_json::Value = serde_json::from_str(&raw).unwrap();
        let (chal, fin, psk, mac_r) = vector_run();
        assert_eq!(v["pair_chal"], hex::encode(chal));
        assert_eq!(v["pair_fin"], hex::encode(fin));
        assert_eq!(v["psk"], hex::encode(psk));
        assert_eq!(v["mac_r"], hex::encode(mac_r));
    }
}
