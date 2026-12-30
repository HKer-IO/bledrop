# bledrop protocol, version 3

Sends one short message, or a set of files, from one device to a nearby device:
a link, a piece of text, a secret, or files, typically between a phone and a
computer. Bluetooth Low Energy finds the receiver; the message goes over an LE
L2CAP CoC or, when both share one, the local network. No account and no
internet.

Two devices may **pair** once: the receiver shows a 6-digit code and the user
types it on the sender (section 6). Paired devices then send to each other with
mutual authentication and post-quantum secrecy. Unpaired devices may still send
links, text and files, which the receiver shows as from an unpaired device. A
secret only ever goes between paired devices.

Every message is one Noise handshake on the connection, in three flights:
receiver `HELLO`, sender `MSG`, receiver `ACK` (section 5).

Reference implementation: `native/core` (Rust), used by every platform: the
Linux daemon and the Windows app link it directly, the Apple apps through its C
entry point, and Android through JNI.

The key words MUST, MUST NOT, SHOULD, SHOULD NOT, and MAY are used as in
RFC 2119. Text marked informative states no requirements.

Versions 1 and 2 (envelopes `0x01` and `0x02`, ML-DSA, KEY0–KEY3, KEM0–KEM59,
CAPS, INBOX and the TOFU pins) are retired; see section 11. This document
describes version 3 only.

## 1. Roles

| Role | Device | BLE role |
|---|---|---|
| Receiver | Any device whose user can answer a prompt: a desktop app or daemon, or a phone app | Peripheral, GATT server, advertises; Noise initiator |
| Sender | Any device: a phone app or a desktop app | Central, GATT client, scans and connects; Noise responder |

Both roles run on native BLE stacks. There is no browser sender or receiver:
Web Bluetooth runs only in Chrome and Edge and can only be a GATT client.

The receiver is the whole system that advertises and prompts its user. When a
library hands received messages to an application, the application owns the
prompt rules of section 9.

One send, in outline:

1. The sender scans for the service UUID (section 2), connects, and reads INFO
   (section 3), and NAME for a receiver it has no pair record for.
2. It opens the CoC on INFO's PSM, or a TCP connection when INFO offers one
   (section 4.1).
3. The receiver writes `HELLO`; the sender answers `MSG`, which carries the
   payload; the receiver answers `ACK` once the message waits for its user
   (section 5).
4. The receiver asks its user. For files, it fetches the body only after Accept
   (section 8).

A sender MAY skip step 1 for a paired receiver it reached before (section 5.4).

Senders and receivers MUST NOT start BLE pairing, bonding, or a Security
Request, and no attribute requires them. bledrop pairing (section 6) is
application state on both sides; it is not BLE pairing. The link is assumed to
be unencrypted: confidentiality comes from the Noise session.

## 2. Discovery

The receiver MUST advertise with legacy connectable undirected advertising
(ADV_IND). Android scanners report only legacy advertisements by default, so
extended advertising alone does not conform.

The advertisement:

- MUST carry the 128-bit service UUID (section 3) in a Complete or Incomplete
  List of 128-bit Service Class UUIDs (AD type 0x07 or 0x06). The UUID SHOULD
  be in the advertising data. It MAY be in the scan response when the platform
  puts it there.
- SHOULD set the LE General Discoverable flag when the platform allows it.
- MAY carry a Complete or Shortened Local Name of at most 8 ASCII bytes. That
  is what fits in 31 bytes beside the flags (3 bytes), the service UUID
  (18 bytes), and the name's own header (2 bytes). The name is a hint only.
  Some platforms, such as WinRT, cannot set it.

The receiver SHOULD advertise at an interval between 100 and 250 ms on
platforms that have a setting. CoreBluetooth and WinRT have no setting, so the
interval is not a conformance requirement.

The receiver SHOULD keep advertising while a sender is connected when the
platform allows it, and SHOULD resume advertising after a connection ends.

The receiver MUST NOT advertise when no user can answer a prompt, for example
when no user is logged in, no prompt program is available, or its user has
turned receiving off. Otherwise senders report messages as sent that nobody
sees.

An iOS app meets the service UUID rule only while it runs in the foreground.
In the background, iOS moves the service UUID to an area of the advertisement
that only iOS scanners read, and senders on other platforms cannot discover
the receiver. This paragraph is informative.

A sender:

- MUST discover receivers by service UUID, not by name.
- SHOULD scan actively, so that it also sees the scan response.
- MUST NOT depend on any advertised data except the service UUID.
- MUST NOT treat the BLE address as the receiver's identity. The address may
  rotate, and CoreBluetooth hides it. INFO's `device_id` finds a pair record,
  and only the pair's PSK proves who answers (section 5).
- MAY remember which receiver an address was for, for less time than phones
  keep an address (about 15 minutes), to skip connecting to receivers it is
  not sending to.

## 3. GATT service and `INFO`

Service UUID: `b1ed0000-7e57-4c1b-9a3d-5d2c0f1e8a01`

The service is a primary service. A receiver exposes one instance of it, with
exactly one of each characteristic below, and no others are needed:

| Name | UUID | Properties | Value |
|---|---|---|---|
| NAME | `b1ed0002-7e57-4c1b-9a3d-5d2c0f1e8a01` | Read | Receiver display name, UTF-8, at most 20 bytes |
| INFO | `6c6a0001-2c8b-4a8e-9b1e-7a3c5f0d0001` | Read | 20 bytes, or more with `lan`, below |

```
version (1) = 0x03 | flags (1) | psm (2, little-endian) | device_id (16) [| lan]
lan = token (8) | port (2, little-endian) | count (1) | count × address
address = family (1: 0x04 or 0x06) | 4 or 16 bytes
```

- `flags` bit 0, UNPAIRED: the receiver accepts messages from unpaired
  devices now. A receiver SHOULD turn it off after 10 minutes unless the user
  chose otherwise.
- `flags` bit 1, PAIRING: the receiver accepts a pairing request now.
- `flags` bit 2, LAN: the receiver takes v3 over TCP on the local network
  now, and `lan` follows `device_id` (section 4.1). Clear, INFO is 20 bytes.
- Other bits are 0, and a sender ignores them, and anything after the parts
  it knows.
- `psm` is the v3 CoC PSM. On iOS it is assigned at publish time, so it can
  only come from this read. 0 means the receiver has no CoC (Windows): it is
  reached over the local network only.
- `device_id` is 16 random bytes made once per install. It is not derived
  from a key and is not secret. It only finds the pair record, and an
  attacker who copies it learns nothing and can do nothing with it.
- `lan`: the listening `port`, at most 4 addresses the receiver can be
  reached at, and `token`. Addresses are private IPv4 (10/8, 172.16/12,
  192.168/16) or unique-local IPv6 (fc00::/7) only: never a global IPv6
  address, which the internet can reach and which may carry a stable
  hardware identifier, and never link-local, whose scope a sender cannot
  know. A sender ignores any other. The `token` admits one TCP connection
  (section 4.1). A receiver makes a fresh token for each GATT connection
  that reads INFO, the same for every read on that connection, so a long read
  in several parts sees one value.

A sender reads INFO, and NAME only for a device it has no pair record for,
then opens the CoC. Nothing else is read. A sender MUST NOT send to a receiver
whose INFO `version` is not `0x03`.

The receiver publishes the CoC with encryption **not** required (for example
CoreBluetooth `publishL2CAPChannel(withEncryption: false)`, Android
`listenUsingInsecureL2capChannel`, or the BlueZ equivalent), and INFO MUST
reflect the live listener: on stacks that cache a characteristic value, it is
served dynamically.

## 4. Records

v3 runs on the LE L2CAP CoC on the PSM from INFO, with no link-layer
encryption, or on TCP over the local network (section 4.1). Both carry the
same records; "the CoC" in the rest of this document means whichever
connection carries them. Each record is:

```
kind (1) | length (3, big-endian) | body (length)
```

A record body is at most 16,384 bytes.

| kind | Name | From | Body |
|---|---|---|---|
| 0x01 | HELLO | receiver | `e_R` (65 bytes, uncompressed P-256) |
| 0x02 | MSG | sender | `mode (1) ‖ hint (8, paired only) ‖ noise_message` |
| 0x03 | ACK | receiver | Noise transport message: `status (1) ‖ data` |
| 0x04 | PAIR_CHAL | receiver | Noise transport message (section 6) |
| 0x05 | PAIR_FIN | sender | Noise transport message (section 6) |
| 0x06 | FETCH | receiver | empty: send the files body now (section 8.6) |
| 0x07 | BULK | sender | 1 to 16 384 bytes of the files body (section 8.6) |
| 0x08 | RESUME | sender | 16-byte run id, in place of MSG: a pairing goes on on this CoC (section 6.1) |
| 0x7f | REFUSE | receiver | `status (1)`, unauthenticated |

`mode` is 0x00 for ANON, 0x01 for PAIRED and 0x02 for PAIR (a pairing request).

A receiver writes HELLO as soon as it accepts a CoC. A side that reads a record
it does not expect, a length over the limit, or a record cut short closes the
CoC.

### 4.1 Over the local network

Bluetooth finds the receiver; the session may then run over TCP. Windows has
no public LE CoC API, but it can advertise, serve GATT and listen on TCP. A
phone's LE link to a stock BlueZ is cut about 5 s in (section 6.1), and a
local network has neither problem, so any receiver MAY offer it.

**Receiver**

- It listens on one TCP port, bound only to the addresses it puts in INFO,
  and sets LAN only while it listens. It accepts connections only from
  private or unique-local source addresses in its own subnets. iOS suspends
  a listener in the background, so an iPhone sets LAN only while Sidepass is
  in the foreground.
- **Not on public networks.** Where the system classes networks, a receiver
  listens only on those it calls private or home (Windows: the Private
  profile, never Public or a domain network unless the user says so). Where
  it does not (Linux, macOS, iOS, Android), it listens only while receiving
  is on, and the token (below) is what keeps strangers on the network from
  reaching a user.
- A connection starts with the sender's preamble, `"BDv3" (4 bytes) ‖ token
  (8)`, within 2 s, or it is closed. Then the records of section 4 follow,
  HELLO first, exactly as on a CoC.
- **The token is what proximity was.** On a CoC the sender was in radio
  range; on TCP, anyone on the network can connect. A token the receiver
  gave out in INFO within the last 60 s, and not used before, admits one
  connection to everything. Any other token, or 8 zero bytes, admits only
  PAIRED MSG and RESUME: what only a device holding a PSK or a run's id can
  use. ANON and PAIR then get REFUSE 0x15 not_nearby, and nothing is shown.
  A token is spent on its connection whether the session succeeds or not.
- **Slots.** It holds at most 4 TCP sessions at once, and at most 1 from
  any one source address that has not shown a good token. A connection with
  a good token always gets a slot: when all 4 are taken it closes the oldest
  one that had none, and only when every slot holds a token does it close the
  newcomer. So strangers on the network who hold slots open cannot keep out
  a sender who is in radio range, which matters most on Windows, which has
  no CoC to fall back to. Every timeout is as on a CoC.

**Sender**

- With LAN set in INFO, a sender on a network SHOULD try TCP before the CoC:
  each address in turn, giving up on each connect after 1 s, and its token.
  A sender with no network, or whose connects all fail, opens the CoC; with
  `psm` 0 it tells the user to join the receiver's network.
- On REFUSE not_nearby it reads INFO again over GATT and retries once with
  the new token.
- **Paired, with no Bluetooth at all:** a sender MAY connect straight to the
  port and addresses it last reached a paired receiver at, with a zero
  token, and send PAIRED (the direct path of section 5.4, over TCP). Any
  failure falls back to the scan.
- **Pairing** MAY start on either carrier and resume on either (section
  6.1): a run is named by its id, not by its connection.
- **Files:** the `l2cap` location of section 8.6 means "the connection that
  carried the offer", TCP included; the name stays for what is deployed. A
  sender reached over TCP has a network, so it SHOULD offer `http` as well.

**What it does not change.** The records, the Noise session and every rule
above are the carrier's business no more than they were on a CoC: a TCP
peer sees and can alter only what a radio attacker could. The token is
plain on the wire, so whoever watches the network can race the sender for
it; that costs one connection's spam, never a key, a message or a guess.
DNS-SD was set aside: it would announce the receiver to the whole network,
where INFO tells only who is near.

## 5. The handshake

### 5.1 Patterns

The BLE receiver is the Noise **initiator**: it speaks first. Names follow the
Noise spec, with P-256 in place of 25519:

- ANON and PAIR: `Noise_NN_P256_AESGCM_SHA256`
  ```
  -> e
  <- e, ee
  ```
- PAIRED: `Noise_NNpsk2_P256_AESGCM_SHA256`
  ```
  -> e
  <- e, ee, psk
  ```

The prologue is `"bledrop v3" ‖ mode ‖ INFO value (20 bytes)`: the first 20
bytes only, with `flags` bit 2 (LAN) cleared, so neither the `lan` block (its
token differs on every GATT connection) nor a listener coming and going
(section 4.1) changes it. Two sides that disagree on the mode or on INFO fail
at the first tag. That rules out downgrades and confusion between modes.
Section 5.4 lists the one fallback the sender may take.

`HELLO` carries `e_R` alone. The receiver does not know the mode until `MSG`
arrives. It then initializes its handshake state with that mode's prologue
and the ephemeral it already sent. This works because everything in the
first message is public:

- `-> e` hashes `e_R` and, in NNpsk2, also runs `MixKey(e_R)`.
- The first message's payload is empty. In NN it adds nothing; in NNpsk2 it
  is a 16-byte tag under a key derived only from public values.
- HELLO leaves that tag out. Each side computes it with `EncryptAndHash("")`
  and goes on as if it had been sent.

Public keys are 65-byte uncompressed SEC1 points and DH output is the 32-byte
x-coordinate, as in snow's `P256`. The implementation is
`native/core/src/noise.rs`; its tests check both roles against snow 0.10.

### 5.2 MSG

The sender reads `HELLO` and initializes with its mode. It writes
`<- e, ee[, psk]` with the payload (section 7) as the handshake payload.

In PAIRED mode, the record carries `hint = HMAC-SHA256(PSK, h)[0..8]`, where
`h` is the handshake hash after the first message, its empty payload
included. The receiver computes the hint for each PSK it holds and tries the
ones that match. A receiver holds a few pairs, so trial costs nothing. The
hint changes every session, so no static identifier of the sender crosses the
air.

### 5.3 ACK

After a valid MSG the handshake is complete. The receiver sends one ACK as a
transport message on its sending cipher, after it has decrypted, validated
and queued the message:

| status | Meaning |
|---|---|
| 0x00 | queued: the user will be asked |
| 0x01 | unsupported: a payload type this receiver does not take |
| 0x02 | too_large |
| 0x03 | busy: the prompt queue is full (section 9) |
| 0x04 | declined: the user declined a pairing, or the receiver declined this peer without asking (section 5.4) |
| 0x05 | paired (pairing only, section 6) |
| 0x06 | mismatch: PAIR_FIN did not verify, so the code typed was not the one shown (pairing only) |

When MSG cannot be opened, the receiver sends a `REFUSE` record instead, with
one of these statuses:

| status | Name | When |
|---|---|---|
| 0x10 | unknown_pair | no hint matched, or no PSK verified |
| 0x11 | unpaired_off | ANON while UNPAIRED is clear |
| 0x12 | pairing_off | PAIR while PAIRING is clear |
| 0x13 | unreadable | MSG did not open: a stale INFO, a damaged record, or not a v3 sender |
| 0x14 | no_run | RESUME named no run here (section 6.1) |
| 0x15 | not_nearby | ANON or PAIR over TCP without a good token (section 4.1) |

REFUSE is not authenticated: a sender shows it, and never acts on it beyond
stopping.

The ACK is the first authenticated proof to a PAIRED sender that its own
device received the message.

### 5.4 Rules

- A sender that holds a pair record for this `device_id` MUST use PAIRED
  mode. On REFUSE unknown_pair, or on any failure, it MUST NOT resend in ANON
  mode by itself. It tells the user "Couldn't verify Laptop — pair again".
- A sender MUST NOT send ANON while INFO has UNPAIRED clear.
- A receiver MUST NOT treat an ANON message as from a paired device, whatever
  its `from` says.
- A sender MUST NOT send a `secret` in ANON mode: unpaired, it goes in
  PAIR_FIN (section 6). A receiver MUST answer an ANON `secret` with ACK
  0x01 unsupported and show nothing: no peer is proven to it, so nothing
  says whose secret it would be copying.
- A receiver SHOULD auto-decline a peer after three declines in ten minutes,
  as AirDrop has since iOS 13.3. The peer is its BLE address and `from`, since
  neither is authenticated.
- Each `e` MUST be fresh, and is erased after the session.
- A sender MAY reach a paired receiver directly: open the CoC to the address
  where it last reached that `device_id`, with the INFO it read then, and
  skip scanning and GATT. MSG is sealed under the PSK, so whoever answers at
  that address reads nothing unless it is the paired receiver. Any failure,
  a changed INFO included, falls back to the scan. This suits receivers with
  a fixed address (desktops); a phone's address rotates.
- A failed or unanswered send MAY be retried on a new CoC. A receiver that
  queued the first copy but whose ACK was lost may then show the message
  twice.

## 6. Pairing

Pairing runs inside an `NN` session with mode PAIR:

```
R→S  HELLO      e_R
S→R  MSG        mode=PAIR, e_S, ee, payload {t: "pair", from, id: device_id_S}
                  receiver shows: "Pixel wants to pair — 482 913  [Decline]"
R→S  PAIR_CHAL  {Y_R, ek}            Y_R: CPace share; ek: fresh ML-KEM-768 key
                  user types 482 913 on the sender
S→R  PAIR_FIN   {Y_S, ct, mac_S [, first payload]}
R→S  ACK        status=paired, mac_R
```

- **Record bodies**, each a Noise transport plaintext with fixed fields:
  - PAIR_CHAL: `Y_R (65) ‖ ek (1184)`.
  - PAIR_FIN: `Y_S (65) ‖ ct (1088) ‖ mac_S (32) ‖ first payload (optional)`.
  - ACK status=paired: data is `mac_R (32)`.
  - `Y_R` and `Y_S` are uncompressed SEC1 points. A share of any other length
    or form, off the curve, or giving the identity ends the run.
- **Implementation:** `native/core/src/pair.rs`. It passes the CPace draft's
  P-256 vectors (appendix B.5), and `vectors/v3-pair.json` fixes a whole run.
- **The code** is 6 decimal digits from a CSPRNG, shown by the receiver for
  this session only. It is erased after one run, whether the run succeeds or
  fails. An attacker gets one online guess per run: 10^-6.
- **CPace:** `CPACE-P256_XMD:SHA-256_SSWU_NU_-SHA256` (draft-irtf-cfrg-cpace-21),
  initiator-responder with the receiver as A, and ADa and ADb empty.
  - PRS: the 6 ASCII digits.
  - sid: the Noise handshake hash `h` after MSG. This binds the code to this
    session, so a code read from somewhere else grants nothing.
  - CI: `"bledrop v3 pair" ‖ device_id_R ‖ device_id_S`.
  - The result is ISK.
- **ML-KEM-768:** the receiver makes a fresh key pair per pairing. The sender
  encapsulates to `ek`, which gives `ct` and `ss`.
- **The PSK:**
  `HKDF-SHA256(salt = h, ikm = ISK ‖ ss, info = "bledrop v3 psk" ‖ device_id_R ‖ device_id_S)`,
  32 bytes.
- **Key confirmation:**
  - `K_c = HKDF-SHA256(salt = h, ikm = ISK ‖ ss, info = "bledrop v3 confirm")`
  - `mac_S = HMAC(K_c, "S" ‖ h ‖ Y_R ‖ Y_S ‖ ct)`
  - `mac_R = HMAC(K_c, "R" ‖ h ‖ Y_R ‖ Y_S ‖ ct)`
  - The receiver checks `mac_S` before it opens the optional first payload or
    stores anything. The sender checks `mac_R` before it stores anything.
- **Both sides store a pair record:**
  `{peer device_id, peer name as shown at pairing, PSK, created}`.
  - The receiver files it under `device_id_S`, the sender under `device_id_R`
    from INFO.
  - A record is replaced only by a new pairing, and is removed by the user
    from a paired-devices list.
- **The first payload:** when the user pressed "Send secret" to an unpaired
  device, the secret rides in PAIR_FIN under the session cipher. It is
  delivered only after `mac_S` verifies, so the first secret costs one
  session.

The split follows PQXDH and PQ3. Authentication is classical but interactive,
so it cannot be harvested for later. Secrecy of the PSK, and of everything
under it, is post-quantum.

### 6.1 Resuming a run on a new CoC

The user types the code between PAIR_CHAL and PAIR_FIN, which takes far
longer than a link may last: a stock BlueZ cuts an iPhone's link about 5 s
after it opens (its battery plugin asks the phone to pair, and the refusal
ends the link). The run therefore outlives its CoC.

- **Run id:** `HKDF-SHA256(salt = ck, ikm = "", info = "bledrop v3 resume")`,
  16 bytes, where `ck` is the chaining key `Split` uses (as for the bulk key,
  section 8.2). Only the two ends hold `ck`, so nobody else can name a run
  before it is first resumed. RESUME travels in the clear, so after that an
  eavesdropper can name it too, which gets them only what the rest of this
  section allows anyone: a REFUSE, or a copy of a record already sent on air.
- **Receiver:** a run whose CoC closes before PAIR_FIN keeps waiting until
  its code would have run out, with the code still shown. A CoC whose first
  record after HELLO is RESUME hands itself to the run it names; that run
  reads the next record there, which comes with RESUME: a CoC that does not
  send it within a few seconds is refused, and never holds up the run.
  - A record that is not a PAIR_FIN opening under the run's session leaves
    the run waiting, unchanged: whoever sent it never held the keys and spent
    no guess. That CoC gets REFUSE 0x14 no_run.
  - The first PAIR_FIN that opens ends the run, on whichever CoC it came:
    one guess per run, as in section 6.
  - The outcome is recorded before the answer is written, so a RESUME that
    comes while the answer is under way gets the same record.
  - A run that ended keeps the record it ended on (ACK paired, ACK mismatch,
    ACK declined) until its code would have run out. A RESUME for it gets that
    record again after the PAIR_FIN that follows, which is read and not opened
    again: a sender whose answer was lost learns how the run ended.
  - A RESUME for no run here gets REFUSE 0x14 no_run.
- **Sender:** a sender whose CoC drops while the user types, or under PAIR_FIN,
  MAY open a new CoC to the same receiver, read its HELLO and drop it, then
  write RESUME and the same PAIR_FIN record, and read the answer as before.
  Nothing is sealed again: the run goes on under the session it began in.
- **What this does not change:** the code still binds to `sid = h`, which is
  bound to the session, not to a link, so a resumed run is as tightly bound as
  before. A run is resumed by its own PAIR_FIN only, under keys from the
  original `ee`, so resuming adds no guess, no way in for a third party, and
  nothing past the ~2 minutes the code is up anyway.

## 7. Payload

The handshake payload of MSG, and the first payload of PAIR_FIN, is a
canonical CBOR map (RFC 8949 section 4.2.1, deterministic encoding):

| Key | Type | Value |
|---|---|---|
| `t` | text | `"text"`, `"url"`, `"secret"`, `"files"`, or `"pair"` in PAIR mode |
| `from` | text | the sender's display name, chosen by its user (section 7.1) |
| `body` | text | for `text`, `url` and `secret` |
| `id` | bytes | for `pair`: the sender's 16-byte `device_id` |
| `items`, `at` | arrays | for `files`, section 8 |

- **Unknown keys** are ignored, and a duplicate key is rejected.
- **An unknown `t`** gets ACK 0x01 unsupported. A receiver MUST NOT fall back
  to treating it as text.
- **`text`:** non-sensitive text. Copy only. A receiver never inspects a
  `text` payload for links.
- **`url`:** one http(s) URL that passes the URL rule (section 7.2). Copy, and
  Open where an Open allowlist lets it (section 7.2).
- **`secret`:** a `text` that is copy-only, never shown, never logged and
  never stored. Passwords, session tokens, recovery codes and other content
  whose disclosure is the primary harm MUST go as `secret`, never as `text`
  or `url`.
- **`pair`:** only in mode PAIR (section 6); in any other mode, ACK 0x01
  unsupported.
- **The prompt names the sender.** For PAIRED it uses the name in the pair
  record ("From Laptop"), not `from`. For ANON it uses
  `From an unpaired device "Pixel"`.

### 7.1 Text rules

`from` and `body` MUST contain only Unicode scalar values, and MUST NOT
contain the code points in this table:

| Field | Forbidden code points |
|---|---|
| `from` | U+0000 to U+001F, U+007F to U+009F, U+061C, U+200E, U+200F, U+2028, U+2029, U+202A to U+202E, U+2066 to U+2069 |
| `body` of `text` or `secret` | U+0000 to U+0008, U+000B, U+000C, U+000E to U+001F, U+007F to U+009F |
| `body` of `url` | Every code point that the URL rule forbids (section 7.2) |

The `from` rule removes control, line break, and bidirectional formatting
characters, which would let a sender shape the prompt title. A `text` keeps
tab, line feed, and carriage return.

The receiver:

- MUST reject a message whose `from` or `body` breaks these rules, or whose
  `body` is empty or longer than 2000 code points.
- accepts an empty `from`, and shows a placeholder for it.
- truncates `from` to 40 code points, after it checks the whole of `from`.

A sender:

- SHOULD send `url` when the user's input, trimmed of ASCII whitespace,
  passes the URL rule, and `text` otherwise.
- MAY normalize the input before it checks the rule. The WHATWG URL
  serializer, `new URL(input).href` in JavaScript, lowercases the scheme,
  converts an international host to its `xn--` form, and percent-encodes
  non-ASCII characters.
- MUST NOT send a `from` or a `body` that breaks these rules or the URL rule,
  because the receiver refuses the message.
- sends a `secret` as the user copied it, spaces and line ends included.

The implementations also keep `from` and a `text` or `url` body within 4002
bytes of compact JSON, what fit one envelope before v3. A receiver does not
check it. This paragraph is informative.

### 7.2 URL rule and Open allowlists

**URL rule.** The rule is defined by code points, so every implementation
applies the same rule whatever its regex engine. A `url` body:

- MUST start with `http://` or `https://`, in lowercase. `HTTPS://example.com/`
  is not a `url`.
- MUST NOT contain U+0000 to U+0020, U+007F or any higher code point, or any of
  the ASCII characters `"`, `<`, `>`, `\`, `^`, `` ` ``, `{`, `|`, and `}`. The
  code points left are the ones RFC 3986 allows in a URI.
- MUST have an authority that is not empty and contains no `@`. The authority
  is the part after `//` up to the first `/`, `?`, or `#`, or to the end of the
  body.

**Standard Open allowlist.** A receiver MUST offer Open only when all of the
following hold. Otherwise it offers Copy and Ignore only (the body may still
be a valid `url` for copying):

- The body starts with `https://` (not `http://`).
- The authority's host is a DNS name that contains at least one `.` (for
  example `example.com`), is not an IPv4 or IPv6 literal, and is not
  `localhost` or a name ending in `.localhost` or `.local`.
- The host has no `%`, no empty label (so no trailing `.`), and a last label
  that is not a number (decimal, or hex with `0x`). A browser reads `127.1`,
  `0x7f.1` and `127.0.0.1.` as loopback, and decodes a percent-encoded host.
- The host is not in a loopback, link-local, private, or shared (CGNAT)
  address range when written as an IP. Names are not resolved before this
  check; the rule is on the authority string only.
- The site line (the authority) is at most 64 characters, as in section 9.

**Trusted-sender Open allowlist.** A link from a PAIRED sender MAY instead be
checked against this list. A receiver that uses it MUST offer Open only when
all of the following hold:

- The body starts with `https://` or `http://`.
- The host is a DNS name or an IP literal. A DNS name MAY be a single label
  (`nas`) and MAY end in `.local`. It MUST NOT be `localhost` or end in
  `.localhost`. A host whose last label is a number, such as `2130706433`,
  `0x7f.1` or `127.1`, is read by browsers as an IPv4 address: it MUST be a
  plain dotted quad with no leading zeros, or Open is not offered. A host with
  a percent sign is not offered Open.
- An IP literal MUST NOT be loopback (`127.0.0.0/8`, `::1`), unspecified
  (`0.0.0.0/8`, `::`), multicast, limited broadcast, or a cloud metadata
  address (`169.254.169.254`, `fd00:ec2::254`), IPv4-mapped forms included.
  Private, link-local, shared (`100.64.0.0/10`), unique-local (`fc00::/7`)
  and public literals are allowed.
- The site line (the authority) is at most 64 characters, as in section 9.

Loopback stays refused because on the receiver it names the receiver itself:
a sender cannot mean a service on its own device, and the receiver's local
services are what a stolen pair key would aim at. A link that passes the
standard allowlist is unchanged by trust, except in its title (section 9).

## 8. Files

A file send is one MSG like any other: the offer rides in the handshake
payload, the receiver ACKs it, asks the user, and only after Accept fetches
the body from the sender, over the local network or on the same CoC (section
8.6). There is no second handshake, no signature and no per-file hash: the
session already authenticates both the offer and the key that seals the body.

### 8.1 The offer

The payload (section 7) has `t: "files"` and, in place of `body`:

| Key | Type | Value |
|---|---|---|
| `items` | array of maps | 1 to 256 items, each `{name: text, size: uint}` |
| `at` | array of maps | where to fetch the body: `{via: "http", url: text}`, or `{via: "l2cap"}` for this CoC (section 8.6) |

- `name` is one path component: not empty, not `.`, no `/`, `\`, NUL or `..`,
  and none of the code points `from` may not hold (section 7.1), so no C0 or
  bidi controls. Names are unique within the offer. The receiver reduces each
  name to one path component again before any write.
- `size` is the item's length in bytes. The sum of the sizes, `P`, is the
  plaintext the body carries; it MUST be at most 2^40.
- The whole MSG fits one record (16 KiB), which bounds the names.
- `url` follows section 8.7: an `http` URL whose host is a private IP literal.
  Its path MUST hold at least 128 random bits (`/v3/<32 hex digits>`): it is
  the only thing that lets a GET through, so no token travels beside it. A
  receiver ignores locations it does not know, and ACKs `unsupported` when
  none is left.
- Both modes may offer files. ANON offers are named
  `From an unpaired device "Pixel"`, as for text.

A sender SHOULD repair names before it offers them (replace path separators
and hidden characters, number repeats) rather than send what the sharing app
called them: a receiver refuses the whole offer over one bad name.

### 8.2 The bulk key

Both sides derive, once MSG is read or written,

    bulk_key = HKDF-SHA256(salt = ck, ikm = "", info = "bledrop v3 bulk", L = 32)

where `ck` is the chaining key after the last `MixKey` of the handshake, the
one `Split` uses. Nothing else is keyed with it.

### 8.3 The body

The plaintext is the items' bytes, in `items` order, with nothing between
them. It is cut into chunks of 65 536 bytes; the last chunk may be shorter,
and when `P` is 0 there is one empty chunk. So there are
`n = max(1, ceil(P / 65536))` chunks, and the body is `P + 16 n` bytes.

Chunk `i` (from 0) is sealed with AES-256-GCM under `bulk_key`:

- nonce: 4 zero bytes, then `i` as a 64-bit big-endian integer;
- associated data: one byte, `0x01` for the last chunk and `0x00` otherwise;
- the 16-byte tag follows the chunk's ciphertext.

The body is the sealed chunks, end to end. The receiver opens each chunk as
it arrives and stops at the first that fails; the flag on the last chunk
catches a body cut short at a chunk boundary. `vectors/v3-files.json` fixes
the format.

### 8.4 Fetch, accept, and the sender's hold

- The receiver ACKs `queued` once the offer is in the prompt queue (or
  `too_large`, when `P` is over what it will take or has room for), and
  closes the channel unless it keeps it for section 8.6. A receiver that does
  not take files ACKs `unsupported`.
- Accept is the user's, unless they turned on auto-accept for the sender's
  pair (section 8.5). Until then the receiver MUST NOT fetch; on Ignore or a
  timeout it MUST NOT fetch at all.
- After Accept the receiver makes one `GET` of `url` under section 8.7. It
  writes each item under a temporary name and gives the items their names
  only once the last chunk has opened. On any failure it removes what it
  wrote. Each `size` is a cap: a body longer than `P + 16 n` bytes fails.
- The sender serves the body **once**: the first GET gets it, every later
  request is refused. Sealing reads the files as it serves them, so a file
  that changed between two serves would put two plaintexts under one key and
  nonce. A file whose size no longer matches the offer ends the serve.
- The sender holds the offer for 90 s. A GET that reads the whole body means
  the user accepted; a hold that runs out with no GET means not accepted or
  declined, and the sender stops serving. A decline is not told: the
  receiver has no channel left to tell it on, and nothing was sent.
- The receiver does not show an offer that waited behind other prompts past
  the sender's hold, and says "ask them to send again" for an Accept that
  comes after it: there is nothing left to fetch.
- The hold's end and the one GET are one choice: a GET that began before it
  is served to the end, and none after it is.

### 8.5 Auto-accept from a paired device

- A pair record MAY carry `"auto_files": true`. The receiver then fetches a
  files offer from that pair with no prompt, as if the user had tapped
  Accept, and says when the files are saved.
- It is per pair and off by default. Only the user turns it on, on the
  device that keeps the record, and a new pairing with the same peer
  replaces the record with it off.
- It applies only to `t:"files"` that arrived over the pair's own key
  (PAIRED, section 5.1). An ANON offer still asks, whatever the name it shows.
- Links, text and secrets always ask, so no paired device can open a page or
  set the clipboard unseen.
- Everything else in section 8.4 holds: the receiver still ACKs
  `too_large` when it has no room, still writes under temporary names, and
  still drops an offer past the sender's hold.

### 8.6 Over Bluetooth

A sender with no local network to serve from, or a receiver that cannot
reach it, moves the body on the CoC that carried the offer.

- The location `{via: "l2cap"}` has no `url`: it means "this CoC". A sender
  MAY add it to any offer, and SHOULD when it has no LAN address. An offer
  MUST hold at least one location.
- A receiver that knows `l2cap` keeps the CoC open after ACK `queued`, for as
  long as the offer waits for the user, at most the sender's hold. A receiver
  that does not know it drops the location and closes the CoC after the ACK;
  with no location left it ACKs `unsupported`.
- A receiver holding 4 open offers ACKs `busy` to the next.
- After Accept, a receiver with an `http` location SHOULD try it first,
  giving up on connect after at most 3 s. If no body byte came, and the CoC is
  still open, it writes FETCH. Decline, Ignore and a fetch done over HTTP close
  the CoC.
- On FETCH the sender writes the body (section 8.3) as BULK records, in order.
  The receiver knows the body's length (section 8.3) and closes the CoC once it
  has all of it. The sender then waits for that close, at most 10 s, before
  closing its end: a close of its own can drop what is still on its way. A
  sender that is no longer serving the body closes the CoC instead of
  writing. The body is served once over either carrier: after FETCH the URL
  is refused, and after a GET a FETCH is answered by closing.
- The sender waits at most its hold (90 s) for FETCH, then closes.
- BULK records carry no authentication of their own: the body's chunks do
  (section 8.3), and the receiver opens each as it arrives and stops at the
  first that fails. FETCH is not authenticated either. Whoever can write on
  the link can send it, which spends the one serve on bytes only the receiver
  can open: no more than dropping the link, which they could do anyway.
- Over Bluetooth the body moves at what the CoC carries, far below a local
  network; the receiver shows its progress as for HTTP.

### 8.7 Address policy

For each `http` location:

- The scheme MUST be `http`. Userinfo MUST be absent.
- The host MUST be an IP literal. A receiver MUST refuse a host name and MUST
  NOT resolve one: a body comes from the nearby sender's own address, and a
  name would let anyone in radio range point the receiver at a server of
  their choosing.
- The literal MUST be private, link-local, unique-local, or shared address
  space (`100.64.0.0/10`, RFC 6598) unicast. Every other address MUST be
  refused: public, loopback, unspecified, multicast, and cloud metadata
  (including `169.254.169.254` and `fd00:ec2::254`), IPv4-mapped forms
  included.
- No `3xx` redirects. No cookies or stored credentials.

`vectors/bulk-url.json` lists which URLs a receiver fetches from, and every
platform that fetches checks them.

## 9. Receiver behaviour

1. Open and validate the message (sections 5 and 7). On any failure, answer
   as section 5.3 says and show nothing.
2. Queue the message for the user. The receiver MUST bound the number of
   messages that wait for its user and MUST answer `busy` beyond the bound.
   It SHOULD hold at most 3 unanswered messages, counting the one on screen.
3. Prompt the user with the sender's name, the message type, and a preview.
   For `text`, offer to ignore or copy. For `url`, offer to ignore, copy, or
   open. For `secret`, offer to ignore or copy only (never open). For
   `files`, offer to ignore or accept. For a pairing, show the code and
   offer to decline.
4. Treat an unanswered prompt as ignored. The receiver SHOULD time out a
   prompt after at most 60 seconds.

The prompt:

- MUST name the sender as section 7 says: by its pair record when PAIRED, and
  as an unpaired device with the name it chose, for example
  `From an unpaired device "Pixel"`, when ANON.
- MUST make ignore the response to a key press, to a dismissal and to a
  timeout, so that a key press meant for another window does not accept the
  message. It SHOULD NOT take keyboard focus from the window the user is
  typing in. A pointer click on the prompt itself MAY take the message where
  the platform's notifications work that way.
- for `url`, MUST show the authority (section 7.2) in full and on its own
  line, apart from any truncated preview.
- for `url` from a PAIRED sender, MAY title the prompt as a trusted link.
  When the link passes only the trusted-sender allowlist, the prompt MUST say
  why it differs: `Not encrypted (http)` for `http://`, and `On your local
  network` for a private, link-local, shared or unique-local IP literal, a
  single-label name or a `.local` name. Both lines when both hold.
- for such a link, Open MUST be an explicit control. A pointer click on the
  prompt body MUST NOT open it (it MAY copy it). A click on the body of a link
  that passes the standard allowlist may still open it.
- for `text`, MUST show that the preview is truncated when it is shorter than
  the payload, and SHOULD show the total length and the number of lines. It
  SHOULD show bidirectional formatting characters and zero-width characters in
  the preview as visible markers.
- for `secret`, MUST NOT show any of the payload, in the prompt or after it,
  and MUST NOT write it to a log. It SHOULD show the payload's length in
  characters in place of a preview. Its title MUST mark it as a secret, and it
  MUST NOT offer Open.
- for `files`, MUST show each `name` and `size`. It need not show the URL or
  that Accept fetches from the local network, which section 8.7 makes true of
  every `http` location.
- MUST escape `from` and the payload before it passes them to an API that
  interprets markup, such as a Linux notification body or HTML.

`vectors/prompt-v1.json` fixes the prompt's fields for a set of messages, and
the desktop prompts and the Apple apps check them.

A failure while the receiver handles one message MUST NOT stop the receiver.
The rule covers decryption, validation, the prompt, and the chosen action. The
receiver drops or logs that message and keeps receiving.

The receiver SHOULD limit how often it prompts, so that a device in range
cannot keep a prompt on screen (see also the auto-decline of section 5.4).

The receiver MUST NOT run an action before its user accepts it, except for
the auto-accept of section 8.5. The rule holds for every current and future
type. Anyone in radio range can send while UNPAIRED is set.

The payload is untrusted input. A receiver MUST NOT interpolate it into a shell
command or script. It passes the payload as an argument or on standard input.

## 10. Security properties

**Provided:**
- **Pairing:** an active attacker has one online guess per run (10^-6).
  Protection extends to method confusion and session splicing (sid = Noise
  `h`).
- **Paired sends:**
  - post-quantum confidentiality and sender authentication through the PSK;
  - receiver authentication (only the paired receiver can open MSG or tag an
    ACK);
  - replay protection and classical forward secrecy through the fresh `e_R`;
  - no static sender identifier on the air;
  - no rename spoofing (names come from the pair record).
- **Files:** consent before any fetch, and no SSRF (section 8.7).
- **Over the local network (section 4.1):** the same as on a CoC, and an
  unpaired message or a pairing request still needs someone in radio range
  in the last minute: a token read over GATT. Paired sends need only the PSK,
  as they always did.

**Not provided:**
- **Unpaired sends:** classical only, and unauthenticated in both directions.
  Anyone in radio range can read an ANON message off the air with an active
  attack, and anyone can send one under any name while UNPAIRED is set.
  Sensitive content goes through pairing, which is why a `secret` never goes
  ANON.
- **Key-compromise impersonation:** a thief holding one device's PSK can pose
  as the other device to it.
- **Theft plus a future quantum computer:** recorded paired traffic can be
  read by someone who steals a PSK and has a quantum computer, because forward
  secrecy rests on P-256 ephemerals. A PSK ratchet per session would fix that.
  It is left out because of desync risk.
- **A quantum attacker active during the pairing itself** can break CPace's
  group.
- **A compromised paired device** can put a link one tap from Open.
- **Metadata:** the timing and size of sends, INFO and NAME. With LAN set,
  INFO also tells anyone in radio range the receiver's local addresses and
  port.
- **A watcher on the local network** can take a token off the wire before
  the sender uses it, and send one unpaired message or pairing request with
  it.
- **Sender unlinkability over TCP.** On Bluetooth a phone's address rotates
  and nothing static goes on the air. Over TCP the sender's IP address and
  Wi-Fi MAC are on the network; phones pick a random MAC per network but keep
  it there, so whoever watches that network can tell one phone's sends apart
  from another's, and when each was made and how large. Contents stay
  sealed. A sender that cares uses the CoC.
- **Anyone on the network reaches the listener's parser,** not only who is
  in radio range: the preamble and, with a zero token, HELLO, MSG and RESUME
  for paired senders. The receivers that listen are memory-safe (Rust,
  Swift, Kotlin), the preamble is read within 2 s or the connection closes,
  and what an attacker gets there is a REFUSE.
- **Denial of service** by anyone in radio range: jamming, holding
  connections, filling the prompt queue while UNPAIRED is set.

## 11. Versioning

INFO's first byte is the protocol version, `0x03`. A sender MUST NOT send to
a receiver whose INFO has another version, or that has no INFO: that is a
receiver from before v3, and v3 cannot reach it.

Versions 1 and 2 put an envelope on GATT `INBOX` (or a `BD02` record on a
CoC), encrypted to a static P-256 key read from KEY0–KEY3, with ML-KEM-768 and
ML-DSA-65 for secrets and transfers, and trust as Trust On First Use pins of
those keys. They are retired, and so are their characteristics and records:
INBOX, KEY0–KEY3, CAPS, KEM0–KEM59, `BDKM`, `BD02`, `BDBK`, `BDOK`, `BDOP`.
Their last description is in this file's history. Pins from them are not
converted into pairs: they rest on a 32-bit fingerprint that could be ground
offline. Devices that trusted each other before v3 pair again.

Within version 3:

- A sender ignores INFO flag bits it does not know, and bytes after the parts
  it knows (section 3).
- A receiver ignores payload keys it does not know and `at` locations it does
  not know, and answers a payload type it does not know with ACK
  `unsupported` (section 7).
- A new record kind, flag or payload type MUST be one that an implementation
  of this document can ignore or refuse without harm. Anything that cannot be
  ignored needs a new version.

## 12. Test vectors

| File | Fixes | Checked by |
|---|---|---|
| `vectors/v3-pair.json` | one whole pairing run (section 6) | the Rust core |
| `vectors/v3-files.json` | the files body (section 8.3) | the Rust core, Swift, Kotlin |
| `vectors/bulk-url.json` | the address policy (section 8.7) | the Rust core, Swift, Kotlin |
| `vectors/prompt-v1.json` | the prompt's fields (section 9) | the desktop prompt, Swift |

The Noise patterns are checked against snow 0.10 in `native/core/src/noise.rs`
(section 5.1), and CPace against the draft's own vectors.

## 13. Open questions

1. **Windows with no shared network** (a phone on cellular, a guest network
   that keeps clients apart). Windows has GATT and advertising but no LE CoC,
   so it runs v3 over the local network (section 4.1) only. v3 records over
   two GATT characteristics would cover it, at about 15 ATT operations a
   message; left out until the need shows.
2. **Windows sending to an iPhone in the background:** the iPhone listens only
   in the foreground, and Windows has no CoC to reach it by.
3. **PSK ratchet.** Should one come once the pair records are proven
   (section 10)?
4. **Discovery** is most of the wait. The direct path of section 5.4 removes
   it for a paired desktop; phones that rotate their address still need the
   scan, and the first send to a phone at a new address still connects to
   every receiver heard. Measurements are in `docs/platform-support.md`. This item is
   informative.
