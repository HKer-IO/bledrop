# Security

bledrop moves passwords, links and files between devices, so its security problems
are taken seriously. Thank you for reporting them privately.

## Reporting a vulnerability

Use GitHub's private reporting: the repository's **Security** tab, then **Report a
vulnerability** ([direct link](https://github.com/zerg000000/bledrop/security/advisories/new)).
Please do not open a public issue, pull request or discussion for it.

Include what you can:

- what an attacker can do, and what they need (radio range, the same Wi-Fi, a paired
  device, physical access)
- the platforms and versions or commits affected
- steps or code to reproduce it

What to expect: an answer within 7 days, a fix or a plan within 90 days, and credit in
the advisory and the changelog unless you would rather not. This is a small project
run by volunteers; if a report needs more time, we will say so and why.

## Supported versions

There are no numbered releases with long-term support yet. Fixes go to `main` and to
the next build of each app.

## What counts

In scope, for example:

- reading or changing a paired send without the pair's key
- getting a receiver to open, copy, save or fetch anything before the user accepts
- sending a secret without pairing, or making a pairing succeed without the code
- making a receiver fetch from a host name or a public address (SPEC §8.7)
- file names that escape `~/Downloads` or overwrite a file
- a secret, a message body or a key showing up in a log, a notification or a backup
- crashes or hangs in a receiver caused by data from the air or the network
- a mismatch between an implementation and what [`SPEC.md`](SPEC.md) requires

Not vulnerabilities, because the protocol states them as limits (SPEC §10, "Not
provided"):

- unpaired sends being readable or forgeable by an active attacker in radio range
- metadata: the timing and size of sends, the receiver's name and key on the air, and
  its local addresses when it offers the local network
- denial of service by someone in radio range (jamming, holding connections, filling
  the prompt queue with unpaired sends)
- a compromised paired device

If you think one of those limits is wrong, or could be lifted, an ordinary issue is
the right place.

## The cryptography

All of it is in the Rust core ([`native/core`](native/core)) and specified in
[`SPEC.md`](SPEC.md): a Noise handshake (`NN`, or `NNpsk2` for a paired device) over
P-256, CPace for pairing with a 6-digit code, ML-KEM for post-quantum secrecy of the
pair key, and AES-GCM for the files body. It uses RustCrypto crates and checks the
Noise patterns against `snow`.

No independent audit has been done yet. If you can review the core or the spec,
please get in touch through a private report or an issue.

Dependencies are checked against the RustSec advisory database on every pull request
(`deny.toml`).
