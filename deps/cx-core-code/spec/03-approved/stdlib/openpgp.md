# `cx-stdlib/openpgp` — OpenPGP messages, keys and signatures

```cx
[module-meta name=openpgp ring=1 tier=A status=current
  [standard ref='RFC 4880' title='OpenPGP Message Format']
  [standard ref='RFC 6637' title='Elliptic Curve Cryptography (ECC) in OpenPGP']
  [standard ref='RFC 9580' title='OpenPGP (the version 6 key and message formats)']]
```

**Status:** Current — the design of record is the integration record design in cx-home/cx-decisions (branch design/g3-migration)
§11 (approved by the owner 2026-10-22, 1989-g3), its own stream under 1989-q4a; the interop fixture
is generated with gnupg in the devbox (the owner's ruling PGP158-1 = (a), 2026-10-22). Issue
cx-core-code#158, split from cx-private#1989.

Normative reference for the `cx-stdlib/openpgp` sub-package.

---

## §1. Scope

`cx-stdlib/openpgp` reads and writes the OpenPGP message format, so a migration exchanges files
with a vendor that encrypts and signs them with gnupg, Sequoia or any RFC 4880 implementation:

- **Armor** — ASCII armor with its CRC-24 (RFC 4880 §6).
- **Keys** — transferable public and secret keys (§11.1, §11.2): primary key, user ids with their
  self-signatures, subkeys with their binding signatures; fingerprints and key ids (§12.2).
- **Messages** — a literal data packet, optionally compressed (ZIP or ZLIB through `zip.md`'s
  deflate), optionally signed (a one-pass signature and its signature), encrypted as a
  symmetrically encrypted integrity protected data packet (tag 18) with the modification detection
  code (tag 19), its session key carried by one public-key encrypted session key packet (tag 1)
  per recipient.
- **Signatures** — version 4 signatures over binary documents, detached or inline (§5.2).
- **Version 6** (RFC 9580, §9) — v6 keys and signatures, X25519 and Ed25519 keys, SEIPD version 2
  with AEAD, and messages for a passphrase.

It builds on `crypto.md` (RSA, X25519, Ed25519, AES, the hashes) and adds what crypto lacks for
OpenPGP: AES in OpenPGP's CFB mode (§13.9), RSA PKCS #1 v1.5 session-key encryption, ECDH over
Curve25519 with the RFC 6637 KDF and AES key wrap (RFC 3394), and the MDC.

Out of scope: version 3 keys and signatures, the deprecated ciphers (IDEA, TripleDES, CAST5,
Blowfish, Twofish), ElGamal and DSA keys, the symmetrically encrypted data packet without
integrity protection (tag 9) on write, compression with BZip2, key generation (a key comes from
gnupg or the vendor), the web of trust, the cleartext signature framework (RFC 4880 §7), and
encrypting to a passphrase (messages for a passphrase are read, §9).

## §2. Values

- A **message**, a **key ring** and a **signature** are `bytes` (binary OpenPGP) or a `string`
  (ASCII armor); every verb that reads one takes either and tells them apart by the armor header
  line.
- A **key** is a map the verb `keys` answers:

| Key | Value |
|---|---|
| `fingerprint` | the v4 fingerprint, 40 upper-case hex digits (§12.2: SHA-1 over the key packet) |
| `key-id` | its low 64 bits, 16 upper-case hex digits |
| `algorithm` | `:rsa`, `:ecdh-cv25519` or `:eddsa-ed25519` |
| `bits` | the RSA modulus length, or 255 |
| `created` | the key packet's creation time, a UTC datetime |
| `user-ids` | the user id strings with a valid self-signature, in packet order |
| `usage` | the key flags of its self- or binding signature: a sequence of `:certify`, `:sign`, `:encrypt` |
| `subkeys` | a sequence of key maps (no `user-ids`, no `subkeys`) with a valid binding signature |
| `secret` | `true` when the ring carried its secret key material |
| `revoked` | `true` when a key revocation signature (0x20) by the key verifies |
| `packets` | the key's transferable form, `bytes` — what `encrypt` and `verify` read |

A key map holds no secret key material. A **secret key** reaches `decrypt` and `sign` as the
secret key ring itself — `bytes`, an armored `string`, or a `secret` value (`cxdm.md` §12) — and
the verbs never answer it, any part of it, or anything derived from it but the operation's own
result.

**Keys through a handle.** A program does not hold a vendor's private key: the platform consumer
that declares `[transport encryption=:openpgp key-handle=…]` (the sftp and ftp kinds;
the integration record design §3) resolves the handle through the secrets seam (`secrets.md` §3) at its
effect point and hands the `secret` to `decrypt` or `sign` for that one operation. The secret key
never appears in a deployment document, a record or an answer.

## §3. Public function surface

```
[?def armor   scope=public pure   [returns string] ($data::bytes $kind::atom) ...]
[?def dearmor scope=public pure   [returns map]    ($text::string) ...]
[?def keys    scope=public impure [returns any]    ($ring::any) ...]
[?def encrypt scope=public impure [returns any]    ($data::bytes $recipients::any $opts::map {}) ...]
[?def decrypt scope=public impure [returns map]    ($message::any $secret-key::any $opts::map {}) ...]
[?def sign    scope=public impure [returns any]    ($data::bytes $secret-key::any $opts::map {}) ...]
[?def verify  scope=public impure [returns map]    ($data::any $signature::any $keys::any) ...]
```

### §3.1. Armor

`armor` writes `-----BEGIN PGP <KIND>-----`, an empty line, the base64 body in lines of 64
characters, the `=`-prefixed CRC-24 line and `-----END PGP <KIND>-----` (RFC 4880 §6.2), `kind`
one of `:message`, `:public-key` (PUBLIC KEY BLOCK), `:private-key` (PRIVATE KEY BLOCK) and
`:signature`; no header lines. `dearmor` answers `{kind:, headers:, data:}`: the kind atom, the
armor headers as a map in their order, the decoded bytes. A CRC-24 that does not match refuses
`CXER7700`; an armor without the CRC line reads (RFC 9580 §6.1 makes it optional).

### §3.2. `keys`

Reads every transferable key in a ring, in ring order. A user id or a subkey whose self- or binding
signature does not verify is left out of the key, never answered as valid, and so is a subkey of an
algorithm §1 leaves out; a key whose primary key is of one refuses `CXER7701` naming it. A subkey
revoked by a subkey revocation (0x28) that verifies is left out. `usage` and the key's expiry come
from its newest self-signature that verifies (key flags §5.2.3.21, key expiration §5.2.3.6); a
subkey's from its newest binding signature, and a subkey expires no later than its primary key. A
secret key ring's keys answer `secret: true`; reading one needs no passphrase (the public parts are
in clear).

A key is **valid** at a time when it is not revoked and not expired. `encrypt` and `sign` use only
keys valid now; a signing subkey also needs the primary-key binding signature (0x19) its binding
embeds (§5.2.1). `verify` reads each primary key given, and each subkey bound with a signing flag
and its back-signature.

### §3.3. `encrypt`

`encrypt` answers the message for every recipient — `recipients` a key map, a key ring, or a
sequence of either; each recipient's encryption key is its newest valid subkey whose `usage` holds
`:encrypt` (else the primary key, when its own usage holds it; else `CXER7702`).

| opt | default | meaning |
|---|---|---|
| `cipher` | `:aes256` | `:aes128`, `:aes192` or `:aes256` |
| `compress` | `:none` | `:none`, `:zip` (RFC 1951) or `:zlib` (RFC 1950) |
| `filename` | `""` | the literal packet's file name |
| `sign-with` | absent | a secret key ring: the message is signed inside the encryption (a one-pass signature packet, the literal packet, the signature) |
| `passphrase` | absent | the passphrase of `sign-with`'s key (a string or a `secret`) |
| `hash` | `:sha256` | the signature hash: `:sha256`, `:sha384`, `:sha512` |
| `armor` | `false` | answer an armored string |

The session key and the CFB prefix are drawn fresh from the system's cryptographic random source
on every call, so `encrypt` is impure, for the reason `aead-encrypt` is. The literal packet's date
is 0 (RFC 4880 §5.9 allows it) so the plaintext carries no clock. The options key set is closed
(`CXER7705` on any other key or value).

Session-key encryption (§5.1): RSA with EME-PKCS1-v1_5 over the algorithm octet, the session key
and its two-octet checksum; ECDH over Curve25519 per RFC 6637 §8 — an ephemeral X25519 key, the
shared point through the KDF of §7 with SHA-256 and AES-128 key wrap (the KDF parameters the
recipient key names).

### §3.4. `decrypt`

`decrypt` answers `{data:, filename:, signatures:}` — the literal data, its file name, and for a
signed message the one-pass signatures' results as `verify` answers them, checked against the keys
of `opts.verify-with` (a key or a ring; absent: each signature answers `verified: false` with its
issuer key id). `opts.passphrase` unlocks a protected secret key (S2K iterated and salted, §3.7.1.3,
with the SHA-1 or the two-octet checksum). `opts.max-bytes` (an int from 1 to 1 GiB, default 1 GiB)
bounds the plaintext: literal data longer than it refuses `CXER7700`, and so does a compressed
packet that inflates past it and 64 KiB of packet framing (the literal packet's header and the
signatures around the data), as §5 says. A caller that knows how large a file may be passes that bound, so a
small message cannot answer gigabytes. The connector's `[transport encryption=:openpgp]` passes its
transfer bound (cx-platform-connector `connector.md` §3.13.10).

The message must be integrity protected: a tag 9 packet, a tag 18 packet without its MDC, and an
MDC that does not match all refuse `CXER7703` **with nothing decrypted answered**. Only secret keys
the message names are unlocked. So do a
session key that does not decrypt, a checksum that does not match and a recipient packet for no
key of the ring: one code, one message, for every failure after the packets parse — an error that
tells them apart is a decryption oracle (crypto.md §3.8's rule for `rsa-decrypt`). A wrong
passphrase refuses `CXER7704`. A message for none of the ring's keys refuses `CXER7702` naming the
recipient key ids it carries (they are public). Once the MDC has verified the plaintext, a packet in
it that does not read is the message's own defect and refuses with its code (`CXER7700`,
`CXER7701`): no oracle is left to protect. With `verify-with`, every signature in the message must
verify with its keys, else `CXER7706` — never `verified: false`.

### §3.5. `sign` and `verify`

`sign` answers a version 4 signature of type 0x00 (a binary document) over `data`, made with the
newest valid signing-capable key of the ring (none: `CXER7702`): `opts.detached` (default `true`)
answers the signature packet, `false` a signed message (one-pass signature, literal packet,
signature). `opts.hash`, `opts.armor`, `opts.passphrase` and `opts.filename` (the signed message's
literal packet) as §3.3; the signature carries a signature creation time subpacket
and an issuer fingerprint subpacket, hashed, so `sign` reads the clock and is impure.

`verify` reads a detached signature over `data`, or a signed message as `data` with `signature`
`null`, against `keys` (a key, a ring or a sequence of them). Fail-closed, crypto.md §3.6's
contract: it answers `{verified: true, fingerprint:, key-id:, created:, hash:}` or refuses
`CXER7706` — a signature that does not verify, by a key not given, of a type other than 0x00 or
0x01, made after the key expired, past its own expiration (§5.2.3.10), carrying a critical
subpacket this reader does not know (§5.2.3.1), or with a hash not in §4's set; never `false`.

## §4. Algorithms

| | Read | Write |
|---|---|---|
| Public key | RSA (1, 2, 3), ECDH Curve25519 (18), EdDSA Ed25519 (22), X25519 (25), Ed25519 (27) | the same |
| Symmetric | AES-128, AES-192, AES-256 (7, 8, 9) | the same, `:aes256` by default |
| Hash | SHA-256, SHA-384, SHA-512 (8, 9, 10); SHA-1 only inside the MDC, the v4 fingerprint and the S2K (its hash and its checksum, as gnupg writes a protected key) | SHA-256 by default |
| S2K | iterated and salted (type 3), Argon2 (type 4); any other refuses `CXER7701` | — |
| AEAD | EAX (1), OCB (2), GCM (3) | OCB |
| ECDH KDF | version 1 with SHA-256, SHA-384 or SHA-512 and AES key wrap; any other refuses | the recipient key's |
| Compression | none, ZIP, ZLIB (0, 1, 2) | the same, none by default |
| Packets | 1, 2, 3, 4, 5, 6, 7, 8, 11, 13, 14, 17 (read and skipped), 18, 19, 21 (skipped) | 1, 2, 4, 6, 8, 11, 14, 18, 19 |

A packet of a tag not in the read set refuses `CXER7701` naming it, except the marker (10), trust
(12) and the private/experimental tags (60–63), which are skipped (§5.10, §5.11), and the
symmetrically encrypted data packet (9), which `decrypt` refuses as §3.4 says (`CXER7703`). Both packet
header formats read (§4.2); the writer uses the new format.

## §5. Determinism and safety

- `armor` and `dearmor` are pure. `keys`, `verify` and `decrypt` judge a key's expiry and a
  signature's (§5.2.3.6, §5.2.3.10) against the clock, so they are impure (§8). `encrypt`'s and
  `sign`'s answers differ call to call (the session key, the CFB prefix, the signature time);
  everything else in them is fixed by the inputs.
- `decrypt` answers no plaintext until the MDC is checked, so a modified message never answers a
  prefix of its data.
- A `secret` key ring is read for one operation; the verbs keep nothing between calls.
- Inputs are bounded: a packet whose stated length runs past its input refuses `CXER7700`; a
  compressed packet that inflates past 1 GiB (or past `decrypt`'s `max-bytes:`) refuses `CXER7700`
  as it inflates, never after (the zip.md bound), and compressed packets nest at most 8 deep.

## §6. Errors

Band `CXER7700–CXER7709` is allocated to `cx-stdlib/openpgp` (governance.md §9.6).

| Code | Name | Trigger |
|---|---|---|
| `CXER7700` | `E_OPENPGP_MALFORMED` | input that does not read as OpenPGP: armor (a CRC that does not match, a missing end line), a packet header or body that does not parse, a length past the input, an inflate past the bound |
| `CXER7701` | `E_OPENPGP_UNSUPPORTED` | a version, algorithm, packet tag or S2K type §1 and §4 leave out, named |
| `CXER7702` | `E_OPENPGP_NO_KEY` | `encrypt` with a recipient that has no encryption-capable key; `decrypt` with a ring that holds none of the message's recipient keys (their key ids named); `sign` with no signing-capable secret key |
| `CXER7703` | `E_OPENPGP_DECRYPT_FAILED` | every decryption failure after the packets parse — no integrity protection, an MDC or session-key checksum that does not match, a session key that does not decrypt — one code and one message |
| `CXER7704` | `E_OPENPGP_BAD_PASSPHRASE` | a protected secret key the passphrase does not unlock, or no passphrase for one |
| `CXER7705` | `E_OPENPGP_OPTION` | an options key a verb does not take, or a value of the wrong kind |
| `CXER7706` | `E_OPENPGP_BAD_SIGNATURE` | `verify` (and `decrypt`'s `verify-with`) — a signature that does not verify, by no given key, of another type, after the key's expiry, with a hash §4 leaves out |

7707–7709 reserved. Reused: `CXER0100` for an argument of the wrong kind.

## §7. Conformance

`conformance/stdlib/openpgp.cxd` pins:

- **Armor:** the CRC-24 of known inputs, round trips of each kind, a corrupt CRC refusing.
- **Interop (v4), generated with gnupg** (PGP158-1 (a); the generating script and gnupg's version
  are in `fixtures/openpgp/README.md`): an RSA-3072 key and a Curve25519 key (Ed25519 primary,
  cv25519 subkey), public and secret rings, a passphrase-protected secret ring; files gnupg
  encrypted to each key, signed and unsigned, compressed and not, decrypting to the recorded
  plaintext and verifying; detached signatures gnupg made, verifying; and the module's own
  `encrypt`/`sign` output, which gnupg decrypted and verified when the fixture was made (its
  transcript recorded beside it), decrypting and verifying here.
- **Refusals:** a flipped ciphertext byte, a removed MDC, a tag 9 packet, a wrong key, a wrong
  passphrase, an expired key's signature, an unsupported algorithm — each its code.
- **Version 6:** RFC 9580 Appendix A's sample keys and messages (§9).

## §8. Capabilities

Each verb's capability is checked at the verb, before any input is read, and refused `CXER0271`:

| Verb | Capability | Why |
|---|---|---|
| `armor`, `dearmor` | none | pure |
| `keys`, `verify`, `decrypt` | `clock` | a key's and a signature's expiry are judged against the clock |
| `encrypt` | `random`, `clock` | the session key and the CFB prefix are drawn fresh; the recipients' keys are chosen by their expiry |
| `sign` | `clock`, and `random` for a version 6 key | the signature's creation time; a v6 signature's salt is drawn fresh, and charged where it is drawn |

File and network access is the caller's (`io`, the sftp and ftp kinds).

## §9. Version 6 (RFC 9580)

The module reads and writes RFC 9580's version 6 formats beside RFC 4880's:

- **Keys.** v6 key packets (the four-octet material count, the SHA-256 fingerprint of 0x9B, the
  four-octet length and the body; the key id its high 64 bits), and X25519 and Ed25519 keys
  (algorithms 25 and 27, 32 raw octets) in v4 and v6 packets. A v6 secret key in clear carries no
  checksum; a protected one may use AEAD (usage 253: the KEK by HKDF-SHA256 from the S2K key, the
  packet-type octet and the public key packet the additional data) and the Argon2 S2K (type 4,
  §3.7.1.4).
- **Signatures.** v6 signatures (four-octet subpacket counts, the salt of the hash's size hashed
  first, the v6 trailer), Ed25519 signatures as 64 raw octets; a v6 key signs only v6 signatures
  and a v4 key v4.
- **Messages.** A v6 PKESK (no cipher octet; the recipient named by key version and fingerprint, or
  anonymous) goes with a version 2 SEIPD: the message key and IV by HKDF-SHA256 from the session
  key and the packet's salt, chunks of 2^(c+6) octets each with its tag, and a final tag over the
  total length; EAX (16-octet nonce), OCB (RFC 7253, 15-octet) and GCM (12-octet). X25519 session
  keys follow §5.1.6 (HKDF over the ephemeral key, the recipient key and the shared secret, AES-128
  key wrap of the bare key). Every chunk's tag and the final tag are checked before any plaintext
  is answered; a failure is `CXER7703` as §3.4 says. The padding packet (21) is skipped.
- **Passphrases.** `decrypt` with `secret-key` null reads a message for a passphrase: a v4 SKESK
  (with a v1 SEIPD) or a v6 SKESK (AEAD-wrapped session key, with a v2 SEIPD), `opts.passphrase`
  the passphrase (none: `CXER7704`).
- **Writing.** `encrypt` to a v6 recipient key writes a v6 PKESK per recipient and an OCB SEIPD v2
  (64 KiB chunks, a fresh salt); to v4 keys alone, v3 PKESKs and a v1 SEIPD as gnupg reads them.
  `sign` with a v6 key writes v6 signatures (and a v6 one-pass signature inline).

The vectors are RFC 9580 Appendix A (A.1–A.5, A.7–A.12), read from `fixtures/openpgp/rfc9580.txt`.

## §10. Cross-references

- [`crypto.md`](crypto.md) — RSA, X25519, Ed25519, AES, the hashes; the fail-closed verification
  contract and the decryption-oracle rule.
- [`zip.md`](zip.md) — deflate and its bound.
- `secrets.md` §3 (cx-platform-secrets) — the resolve seam a platform consumer reads a key through.
- the integration record design in cx-home/cx-decisions (branch design/g3-migration) §3, §11 — the transport row and this
  module's scope.
