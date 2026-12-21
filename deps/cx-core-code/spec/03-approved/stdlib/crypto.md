# `cx-stdlib/crypto` — security primitives

```cx
[module-meta name=crypto ring=1 tier=A status=current
  [standard ref='RFC 2104' title='HMAC']
  [standard ref='RFC 5869' title='HKDF']
  [standard ref='BLAKE3' title='keyed hash']
  [standard ref='RFC 8032' title='Ed25519']
  [standard ref='RFC 7748' title='X25519']
  [standard ref='RFC 8017' title='RSA PKCS#1']
  [standard ref='FIPS 186' title='ECDSA']
  [standard ref='RFC 9106' title='Argon2']
  [standard ref='RFC 7519' title='JWT']]
```

**Status:** Current

Normative reference for the `cx-stdlib/crypto` sub-package.

---

## §1. Scope

`cx-stdlib/crypto` provides operations involving a **key, a secret, or authentication**. It is the security sibling of [`cx-stdlib/hash`](hash.md), which provides content fingerprinting of public data.

> **Does it involve a key, a secret, or authentication? → `cx-stdlib/crypto`. Is it just a fingerprint of public data? → `cx-stdlib/hash`.**

HMAC lives here even though it uses SHA-256 underneath: HMAC is keyed and its purpose is authentication, not content addressing.

The module ships with:

- **HMAC** (RFC 2104) over SHA-256 / SHA-384 / SHA-512, single-shot and streaming.
- **keyed-BLAKE3** — BLAKE3 in 32-byte-key MAC mode.
- **HKDF** (RFC 5869) — extract / expand / one-shot, SHA-256 default + SHA-512 variant.
- **Constant-time MAC verification.**
- **AEAD** — AES-256-GCM and ChaCha20-Poly1305.
- **Asymmetric** — Ed25519 signatures, X25519 key exchange, and RSA (PKCS#1 v1.5 + PSS) / ECDSA (P-256, P-384, P-521) signing and verification.
- **Password hashing** — Argon2id, PHC-string encoded.
- **XML-DSig signing** — `xml-sign` (§3.11), the signer [`cx-stdlib/saml`](saml.md)'s emitters call: **enveloped** by default, **detached** when `opts.references` names the nodes (§3.11.1, RULED: 1502-a), which is the shape WS-Security needs.
- **XML-DSig verification** — `xml-verify` (§3.12), the signer's twin: one signature in the shapes `xml-sign` writes, enveloped or detached, under the caller's keys (RULED: 1502-b).

**Scheduled: `xml-sign` — enveloped XML-DSig signature *production* (RULED: 1394-b).** Enveloped signatures over exclusive canonicalization — the canonicalization [`saml`](saml.md) §5's verifier already implements — with RSA-SHA256 and ECDSA-SHA256 and `KeyInfo` by reference, built on the §3.8 primitives and adding no crypto of its own. It lands as phase 2 of #1394 with its own corpus first, and it is what lets a service provider sign an `AuthnRequest`, a `LogoutRequest` and its own metadata, and lets the in-tree identity provider mint live assertions so the SAML accept path is graded over the wire ([`sso.md`](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) §9.4). SHA-1 is not reachable from it in any form: the signer names the two algorithms above and no others, and `saml`'s `opts.allow-sha1` (RULED: 1410-a) is a *verify*-side opt-in that has no signing counterpart. The **detached** mode (RULED: 1502-a) is one option on this same signer and lands before [`soap`](soap.md)'s code phase, because WS-Security places the `Signature` in a `wsse:Security` header and references the `Body` from there: one signer, one canonicalizer, one roster — never a second signer.

The four generating surfaces (`aead-encrypt`, `ed25519-keypair`, `x25519-keypair`, `password-hash`) draw fresh randomness from [`cx-stdlib/random`](random.md)'s `[$random:crypto-bytes]` and are declared `impure`. Every other function is `pure`.

## §2. Conceptual model

### §2.1. Keys, messages, MACs — all `bytes`

Keys, messages, MACs, salts, IKM, PRK, info, OKM, signatures, and ciphertexts are all CXDM `bytes`. Convert hex/base64 inputs via [`cx-stdlib/bytes`](bytes.md) before passing in.

### §2.2. MAC = Message Authentication Code

A MAC proves a message was produced by a holder of the secret key. Compute `mac = hmac-sha256(key, msg)`, transmit `(msg, mac)`, and verify in **constant time** with `hmac-verify`. Plain `=` byte-by-byte comparison short-circuits and leaks timing.

### §2.3. HKDF — derive many keys from one secret

HKDF (RFC 5869) turns one high-entropy-but-not-uniform secret into one or more uniformly-random fixed-length subkeys, each bound to an `info` context label:

- `prk = hkdf-extract(salt, ikm)` concentrates entropy into a fixed-length PRK.
- `okm = hkdf-expand(prk, info, length)` stretches PRK into `length` bytes, domain-separated by `info`.
- `hkdf(ikm, salt, info, length)` does both. Distinct `info` values produce independent subkeys from the same `ikm`.

### §2.4. Purity

Single-shot HMAC / HKDF / keyed-BLAKE3 and all `verify` functions are `pure`. The streaming HMAC hasher is observably pure: `hmac-update` returns a new hasher; the input is unchanged.

The four generating surfaces (`aead-encrypt`, `ed25519-keypair`, `x25519-keypair`, `password-hash`) are `impure` — they consume `[$random:crypto-bytes]`. This is the sole impurity in the module; the crypto-random source is `cx-stdlib/random` and is never duplicated here.

## §3. Public function surface

### §3.1. HMAC — single-shot

```
[?def hmac-sha256 scope=public pure [returns bytes] ($key::bytes $msg::bytes) ...]
[?def hmac-sha384 scope=public pure [returns bytes] ($key::bytes $msg::bytes) ...]
[?def hmac-sha512 scope=public pure [returns bytes] ($key::bytes $msg::bytes) ...]
```

RFC 2104 / FIPS 198-1. Output 32 / 48 / 64 bytes. `key` may be any length.

The digest is baked into the name for single-shot calls where the digest is known at the call site; the streaming path (§3.2) and HKDF (§3.4) follow the same named-per-digest convention.

### §3.2. HMAC — streaming

```
[?def hmac-new      scope=public pure [returns element] ($algo::string $key::bytes) ...]
[?def hmac-update   scope=public pure [returns element] ($h::element $chunk::bytes) ...]
[?def hmac-finalize scope=public pure [returns bytes]   ($h::element) ...]
```

`algo` is one of `"sha256"` / `"sha384"` / `"sha512"`. The hasher value is immutable. Streaming produces the same MAC as the single-shot function over concatenated chunks.

```cx
[?let [= $h0  [$crypto:hmac-new "sha256" $key]]
      [= $h1  [$crypto:hmac-update $h0 $chunk1]]
      [= $h2  [$crypto:hmac-update $h1 $chunk2]]
      [= $mac [$crypto:hmac-finalize $h2]]
  $mac]
```

### §3.3. keyed-BLAKE3

```
[?def blake3-keyed      scope=public pure [returns bytes] ($key::bytes $msg::bytes) ...]
[?def blake3-mac-verify scope=public pure [returns bool]  ($key::bytes $msg::bytes $expected::bytes) ...]
```

`blake3-keyed` requires `key` exactly 32 bytes (else `CXER3700`); output 32 bytes. `blake3-mac-verify` follows the §3.6 verify contract.

### §3.4. HKDF

```
[?def hkdf-extract scope=public pure [returns bytes] ($salt::bytes $ikm::bytes) ...]
[?def hkdf-expand  scope=public pure [returns bytes] ($prk::bytes $info::bytes $length::int) ...]
[?def hkdf         scope=public pure [returns bytes] ($ikm::bytes $salt::bytes $info::bytes $length::int) ...]
[?def hkdf-extract-sha512 scope=public pure [returns bytes] ($salt::bytes $ikm::bytes) ...]
[?def hkdf-expand-sha512  scope=public pure [returns bytes] ($prk::bytes $info::bytes $length::int) ...]
[?def hkdf-sha512         scope=public pure [returns bytes] ($ikm::bytes $salt::bytes $info::bytes $length::int) ...]
```

RFC 5869. The bare names are SHA-256 based; the `-sha512` variants `hkdf-sha512` / `hkdf-extract-sha512` / `hkdf-expand-sha512` carry identical shapes over SHA-512 (so `hkdf-extract-sha512` yields a 64-byte PRK). Empty `salt` is permitted (defaults to HashLen zero bytes). `length` MUST satisfy `0 < length <= 255 * HashLen`; otherwise raises `CXER3703 E_CRYPTO_LENGTH_INVALID` (`crypto-021`, `crypto-022`, `crypto-023`). The one-shot identity holds: `hkdf(ikm, salt, info, length) == hkdf-expand(hkdf-extract(salt, ikm), info, length)`.

### §3.6. Verification contract — fail-closed, `true`-or-raise

```
[?def hmac-verify scope=public pure [returns bool] ($algo::string $key::bytes $msg::bytes $expected::bytes) ...]
```

`hmac-verify` recomputes the HMAC and compares in **constant time**. The whole verify family shares one contract: returns `true` on success, raises on failure, **never returns `false`**. Failure codes:

| Function | Failure code |
|---|---|
| `hmac-verify` | `CXER3701 E_CRYPTO_MAC_VERIFY_FAILED` |
| `blake3-mac-verify` | `CXER3701 E_CRYPTO_MAC_VERIFY_FAILED` |
| `ed25519-verify` | `CXER3705 E_CRYPTO_SIGNATURE_INVALID` |
| `password-verify` | `CXER3706 E_CRYPTO_PASSWORD_VERIFY_FAILED` |
| `aead-decrypt` (auth check) | `CXER3704 E_CRYPTO_AEAD_AUTH_FAILED` |

Plain `=` comparison short-circuits and leaks timing — use the named verify functions, or compute the MAC and compare with the constant-time `[$hash:equals]`.

To branch on a boolean: wrap in `[?fallback]` (e.g. `[?fallback [$crypto:hmac-verify ...] false]`), or compute the MAC manually and compare with `[$hash:equals]`.

### §3.7. AEAD — authenticated encryption with associated data

```
[?def aead-encrypt scope=public impure [returns element] ($algo::string $key::bytes $plaintext::bytes $aad::bytes) ...]
[?def aead-decrypt scope=public pure   [returns bytes]   ($algo::string $key::bytes $aead::element $aad::bytes) ...]
[?def cbc-encrypt  scope=public impure [returns element] ($algo::string $key::bytes $plaintext::bytes $opts::map {}) ...]
[?def cbc-decrypt  scope=public pure   [returns bytes]   ($algo::string $key::bytes $iv::bytes $ciphertext::bytes $opts::map {}) ...]
```

AES-GCM and ChaCha20-Poly1305. `algo` is `"aes-128-gcm"`, `"aes-192-gcm"`, `"aes-256-gcm"` or `"chacha20-poly1305"`; otherwise `CXER3700`. **The identifier carries the key length** — 16, 24 or 32 bytes for the AES family, 32 for ChaCha20 — and a key of another length is `CXER3700` rather than a quietly different cipher. (128 and 192 came in with XML Encryption, RULED: 1400-a; the block cipher always took all three lengths, so the old 32-byte-only rule was a gate and not a primitive.)

`aead-encrypt` is the impurity exception: it generates a fresh 12-byte nonce internally via `[$random:crypto-bytes]` per call (nonce reuse is catastrophic for GCM — generating internally makes reuse-by-mistake structurally impossible). Result element:

```
[aead algo=<string> ciphertext=<bytes> nonce=<bytes> tag=<bytes>]
```

`tag` is 16 bytes; `ciphertext` is same length as plaintext; `aad` may be empty.

`aead-decrypt` verifies the tag in constant time **before returning any plaintext**. Authentication failure raises `CXER3704`. Wrong-length `nonce` or `tag` raises `CXER3707 E_CRYPTO_NONCE_INVALID`.

#### AES-CBC — confidentiality only (RULED: 1400-a)

`cbc-encrypt` / `cbc-decrypt` exist because XML Encryption needs them and JWE will: `algo` is `"aes-128-cbc"`, `"aes-192-cbc"` or `"aes-256-cbc"`, and `opts.padding` is `"pkcs7"` (default) or `"none"`. Result element:

```
[cbc algo=<string> iv=<bytes> ciphertext=<bytes>]
```

`cbc-encrypt` generates the 16-byte IV internally and is therefore **impure**, for exactly the reason `aead-encrypt` generates its nonce: a caller-supplied IV is the reuse footgun, and CBC with a repeated IV leaks the first differing block. `cbc-decrypt` takes the IV as a parameter because the wire hands it over.

**CBC CARRIES NO INTEGRITY.** This pair encrypts and decrypts; it does not authenticate. A caller that acts on `cbc-decrypt`'s output without a signature or a MAC over the ciphertext has built a padding oracle, and `CXER3720` is the oracle's voice. Reach for `aead-*` unless an external format forces CBC on you; `saml`'s use is safe only because the decrypted assertion must still carry a verifying signature ([saml.md](saml.md) §6.1). A PKCS#7 padding failure raises **`CXER3720 E_CRYPTO_DECRYPT_FAILED`**; a ciphertext that is not a whole number of blocks is `CXER3703`; a wrong-length IV is `CXER3707`.

### §3.8. Asymmetric — Ed25519, X25519, RSA, ECDSA

```
[?def ed25519-keypair      scope=public impure [returns element] () ...]
[?def ed25519-sign         scope=public pure   [returns bytes]   ($private-key::bytes $msg::bytes) ...]
[?def ed25519-verify       scope=public pure   [returns bool]    ($public-key::bytes $msg::bytes $sig::bytes) ...]
[?def x25519-keypair       scope=public impure [returns element] () ...]
[?def x25519-shared-secret scope=public pure   [returns bytes]   ($private-key::bytes $peer-public-key::bytes) ...]
[?def ecdh-shared-secret   scope=public pure   [returns bytes]   ($private-key::element $peer-public-key::element) ...]
[?def rsa-verify           scope=public pure   [returns bool]    ($public-key::element $msg::bytes $sig::bytes $opts::map {}) ...]
[?def ecdsa-verify         scope=public pure   [returns bool]    ($public-key::element $msg::bytes $sig::bytes $opts::map {}) ...]
[?def rsa-sign             scope=public pure   [returns bytes]   ($private-key::element $msg::bytes $opts::map {}) ...]
[?def ecdsa-sign           scope=public pure   [returns bytes]   ($private-key::element $msg::bytes $opts::map {}) ...]
[?def rsa-encrypt          scope=public impure [returns bytes]   ($public-key::element $plaintext::bytes $opts::map {}) ...]
[?def rsa-decrypt          scope=public pure   [returns bytes]   ($private-key::element $ciphertext::bytes $opts::map {}) ...]
```

Keypair element:

```
[keypair public=<bytes> private=<bytes>]
```

Ed25519 (RFC 8032): `public` 32 bytes, `private` 32-byte seed. X25519 (RFC 7748): both 32 bytes.

`ed25519-sign` is deterministic per RFC 8032 (nonce derived from key+msg). Wrong key length raises `CXER3700`. `ed25519-verify` follows the §3.6 contract; malformed key or signature raises `CXER3705`. `x25519-shared-secret` returns the 32-byte shared secret — the natural `ikm` for `hkdf`. Its private key is a key input, so a `[?secret]` one is consumed, and the shared secret computed from a secret key is itself secret (cxdm.md §12.3), emitted as `‹redacted›` (`crypto-155`); `hkdf`'s `ikm` reads the same way, so a derivation chain started from a secret stays secret. `ecdh-shared-secret` is ECDH on P-256, P-384 or P-521: an `[ec-private-key crv= [d …]]` and the peer's `[ec-public-key crv= [x …] [y …]]` on the same curve answer the shared point's x-coordinate, the curve's size in bytes (SEC 1 §3.3.1; RFC 8291's `ecdh_secret`). The peer point is validated before any arithmetic — coordinates below the field prime, on the curve, not the identity — and refused `CXER3700` (`E_CRYPTO_POINT_INVALID`) otherwise; a `[?secret]` private key answers a secret, as `x25519-shared-secret`'s does (cx-core-code#125; RULED: STREAM-1).

**`rsa-verify`** (RSASSA-PKCS1-v1_5, RFC 8017 §8.2, and RSASSA-PSS, RFC 8017 §8.1) and **`ecdsa-verify`** (ECDSA, FIPS 186 / SEC1) are the public-key verification primitives backing the JWT `RS*` / `PS*` / `ES*` families (§3.10). Both follow the §3.6 contract (`true`-or-raise), are pure, and raise `CXER3705` on an invalid signature / `CXER3700` on a malformed key or unsupported `hash` / `curve` / `scheme`. Their public keys are elements carrying big-endian `bytes` (the JWKS material, §3.10):

```
[rsa-public-key n=<bytes> e=<bytes>]                 ; modulus + exponent
[ec-public-key crv="P-256" x=<bytes> y=<bytes>]      ; affine curve point
```

- `rsa-verify` `opts.hash` ∈ `{"sha256","sha384","sha512"}` (default `"sha256"`) and `opts.scheme` ∈ `{"pkcs1-v1_5","pss"}` (default `"pkcs1-v1_5"`) together select the JOSE family: `RS256`/`RS384`/`RS512` are PKCS#1 v1.5, `PS256`/`PS384`/`PS512` are PSS (RULED: J-1 — ledger/rulings_2026_08_28_jose_completeness_1093.md, #1093). The PSS parameters are the JOSE profile and are **not** caller-tunable (RFC 7518 §3.5): MGF1 over the same hash, salt length = hash length, trailer `0xBC`. A modulus < 2048 bits is the caller's policy to reject; the primitive verifies whatever key it is handed.
- `ecdsa-verify` `opts` `curve` (default `"P-256"`) + `hash` (default `"sha256"`) cover `ES256` / `ES384` / `ES512` over P-256 / P-384 / P-521 (RULED: J-2). The signature is the **JOSE fixed-width raw `r‖s`** (RFC 7518 §3.4 — 64 bytes for P-256, 96 for P-384, **132 for P-521**, whose coordinates are 66 bytes each), **not** ASN.1/DER.

#### Signing — caller-supplied private key material

`rsa-sign` and `ecdsa-sign` complete the JWS families above so a client can authenticate to a token endpoint with `private_key_jwt` (§3.10). **This module signs with key material it is handed; it does not generate, store, or rotate keys** (RULED: J-3). It reads one wire form of a key into these elements — `private-key-from-pem`, below — because that is the form a service account is issued its key in (cx-platform-connector#34; owner 2026-10-21, G-1 (a)); reading bytes into a value is codec work, not lifecycle. Key *lifecycle* is a platform concern, not a codec one, and a JWK with private members is the form an enterprise deployment already holds a client-authentication key in — because that is what the IdP registration flow speaks.

```
[rsa-private-key n=<bytes> e=<bytes> d=<bytes> p=<bytes> q=<bytes> dp=<bytes> dq=<bytes> qi=<bytes>]
[ec-private-key crv="P-256" x=<bytes> y=<bytes> d=<bytes>]
```

`p` / `q` / `dp` / `dq` / `qi` are **optional**: present, signing takes the CRT path; absent, it computes `m^d mod n` directly. Both produce the identical signature, so this is a speed choice and never a semantic one. A private key whose public half disagrees with the private half, or whose `d` is out of range, raises `CXER3700`.

- `rsa-sign` takes the same `hash` / `scheme` opts as `rsa-verify`. It is `pure`: PKCS#1 v1.5 is deterministic by construction, and the PSS salt is derived from `(d, msg)` by HMAC-DRBG rather than drawn fresh, so a signature is a pure function of its inputs. (A verifier cannot tell the difference — PSS verification recovers the salt from the signature.)
- `ecdsa-sign` takes the same `curve` / `hash` opts as `ecdsa-verify` and emits the JOSE fixed-width raw `r‖s`. **Its per-signature `k` is deterministic, RFC 6979** (RULED: J-3): a random `k` would make the verb impure and, far worse, would put catastrophic private-key disclosure one RNG mistake away — the same reasoning §3.7 uses to generate AEAD nonces internally instead of accepting them. Every JOSE verifier accepts the result, because a signature is just `(r, s)`.

Both signing verbs are therefore `pure`, which is what lets the conformance corpus pin exact signature bytes.

#### `private-key-from-pem` — the issued form of a private key

```
[?def private-key-from-pem scope=public pure [returns element] ($pem) ...]
```

Reads the first PEM block of `$pem` (a string, or bytes holding the text) into `[rsa-private-key n e d p q dp dq qi]` or `[ec-private-key crv x y d]`, by label: `PRIVATE KEY` (PKCS#8, RFC 5958 — RSA, or EC over P-256 / P-384 / P-521), `RSA PRIVATE KEY` (PKCS#1, RFC 8017 A.1.2, two-prime) and `EC PRIVATE KEY` (SEC 1, RFC 5915; `x`/`y` when the key carries its public point, which the signer does not need). An encrypted key (`ENCRYPTED PRIVATE KEY`, or a block with `Proc-Type: 4,ENCRYPTED`), a public key or certificate block, an unsupported algorithm or curve, and malformed DER are each `CXER3700`, with a message naming what was wrong and never echoing key material. Pure: the text in is the key out.

#### RSA key transport — encryption, not signing (RULED: 1400-a)

`rsa-encrypt` / `rsa-decrypt` move a **symmetric content key** under an RSA key pair, which is what XML Encryption needs and what JWE's `RSA-OAEP` family will need. They take the public / private key elements above, and three `opts`:

| opt | default | meaning |
|---|---|---|
| `scheme` | `"oaep"` | `"oaep"` (RFC 8017 §7.1) or `"pkcs1-v1_5"` (§7.2) |
| `hash` | `"sha1"` | the OAEP label hash — `sha1`, `sha256`, `sha384`, `sha512` |
| `mgf1-hash` | = `hash` | the MGF1 hash, separate because `xmlenc11#rsa-oaep` can name it separately |
| `label` | empty | OAEP `L` / XML-Enc `OAEPparams` |
| `expected-length` | `32` | `pkcs1-v1_5` **decrypt** only — see below |

The options key set is closed: a key not in this table (and, for `rsa-encrypt`, `expected-length`) is refused by name with `cx-err:CXER0100` (README §4.1; cx-private#1812, case `crypto-156`; RULED: GAPS-1).

**The default `hash` is `sha1` on purpose.** `xmlenc#rsa-oaep-mgf1p`, the identifier every named IdP uses, *means* SHA-1, and inside OAEP the hash fixes a label and drives MGF1 — neither a collision-sensitive use. This is the one place in this module SHA-1 is reachable: `crypto_digest_info`, which the signature paths gate on, still has no `sha1` row.

`rsa-encrypt` is **impure**: the OAEP seed and the v1.5 padding octets are drawn fresh, for the same reason `aead-encrypt` draws its nonce — a deterministic RSA encryption of a 32-byte content key is a dictionary attack. It raises `CXER3703` when the plaintext does not fit the modulus under the chosen padding, and `CXER3700` on a malformed key or an unknown scheme / hash.

**`rsa-decrypt` under `"pkcs1-v1_5"` NEVER reports a padding failure (`crypto-114`).** That is not an omission; it is the whole reason the arm is offered. A padding oracle is the Bleichenbacher / ROBOT class, and an error *value* is an oracle as surely as a timing difference is. Every failure arm — a ciphertext of the wrong length, a representative out of range, a malformed block, a message whose length is not `opts.expected-length` — answers a **deterministic pseudo-random plaintext** of `expected-length`, derived by HMAC from the private exponent and the ciphertext (RFC 8017's implicit rejection, the shape TLS 1.2 mandates). Two different bad ciphertexts give two different answers; the same bad ciphertext twice gives the same one, so a retry teaches nothing either. The caller learns the truth only downstream, under a MAC or a signature — which is exactly where the attacker learns nothing. `expected-length` is enforced rather than advisory, because an answer whose *length* varies is an oracle too.

Under `"oaep"`, a decode failure is `CXER3720 E_CRYPTO_DECRYPT_FAILED` — OAEP's own construction makes the oracle harmless, and an honest refusal is more useful than a random answer. The decode accumulates its verdict (leading octet, label hash, padding shape) into one boolean rather than returning early.

### §3.9. Password hashing — Argon2id

```
[?def password-hash   scope=public impure [returns string] ($password::bytes $cost::element) ...]
[?def password-verify scope=public pure   [returns bool]   ($password::bytes $encoded::string) ...]
```

`password-hash` generates a fresh salt per call and returns a self-describing PHC-string format value:

```
$argon2id$v=19$m=65536,t=3,p=4$<base64-salt>$<base64-hash>
```

`cost` element:

```
[argon2-cost memory-kib=65536 iterations=3 parallelism=4]
```

Malformed cost raises `CXER3700`. `password-verify` follows the §3.6 contract; unparseable PHC string raises `CXER3706`.

### §3.10. JWT / JWKS — verification, and client-authentication signing

Verification of tokens an external IdP (OIDC) already minted, plus the one minting case a relying party genuinely needs: the **client-authentication assertion** it signs with its own key (`private_key_jwt`). This surface still does not run OAuth/OIDC flows, manage refresh tokens, or do discovery — those are the IdP's job and the application's integration layer. Built on the §3.8 primitives; adds no crypto of its own.

```
[?def jwt-verify  scope=public pure   [returns element] ($token::string $key::element $now::datetime $opts::map {}) ...]
[?def jwt-sign    scope=public pure   [returns string]  ($claims::map $key::element $opts::map {}) ...]
[?def jwks-fetch  scope=public impure [returns element] ($jwks-uri::string $opts::map {}) ...]
[?def jwks-parse  scope=public pure   [returns element] ($json-text::string) ...]
[?def claim       scope=public pure   [returns element] ($claims::element $name::string) ...]
[?def jwk-by-kid  scope=public pure   [returns element] ($jwks::element $kid::string) ...]
[?def certificate-key scope=public pure [returns element] ($cert) ...]
[?def certificate-validity scope=public pure [returns map] ($cert) ...]
```

**`certificate-key` — an X.509 certificate becomes a public-key element (normative — RULED: 1287-Q1).** A JWKS and an X.509 certificate are two wire forms of the *same* material, so the certificate reader sits beside `jwks-parse`. `certificate-key` accepts DER `bytes`, a PEM `-----BEGIN CERTIFICATE-----` block, or the bare base64 DER an IdP's `<ds:X509Certificate>` element carries, and answers `[rsa-public-key n= e=]` (`rsaEncryption`) or `[ec-public-key crv= x= y=]` (`id-ecPublicKey` over P-256 / P-384 / P-521) — the same elements `rsa-verify` / `ecdsa-verify` / `jwt-verify` already read (§3.8, §3.9). Malformed DER, an unsupported algorithm OID, an unsupported curve, or a compressed EC point → `CXER3700` (`E_CRYPTO_KEY_INVALID`).

It reads **SubjectPublicKeyInfo and nothing else**: no chain building, **no validity-window check**, no revocation check, no name or key-usage constraint check. Those are deployment policy over metadata trust, not codec work — and a verb that performed *some* of them would read as if it performed all of them. The contract is exactly "give me the key inside these certificate bytes"; deciding to trust the certificate happened when someone configured it. This does not weaken crypto's J-3 posture ("crypto does not import keys"), which is about key *lifecycle* — generation, storage, rotation — not about reading a wire form the caller already trusts.

`cx-stdlib/saml` verifies against the key elements only; a caller composes the two, which is where "I chose to trust this certificate" belongs (**RULED: 1287-Q2** — `saml:verify` does **not** also accept a certificate; no dual shapes for one key):

```cx
[$saml:verify $response [$crypto:certificate-key $idp-cert]]
```

**`certificate-validity` — the window, reported and never enforced (normative — RULED: 1402-a).** `certificate-validity` accepts the same three wire forms and answers the map `{not-before: <datetime>, not-after: <datetime>}`, read from TBSCertificate's `Validity` (RFC 5280 §4.1.2.5 — `UTCTime` with the 50-year pivot, or `GeneralizedTime`) by the same bounds-checked DER walk, and refusing with the same `CXER3700` on a truncated or unreadable certificate. It exists because `cx-stdlib/saml`'s `metadata` verb reports each published key's window, and an administrator importing an IdP's metadata is the one party who can act on an expiry (`saml.md` §3.1, §9; RULED: 1410-b). It **reports**; it never decides — no comparison against a clock happens here, and this verb reads no clock. That does not soften the 1287-Q1 contract (*"a verb that did SOME of them would read as if it did all of them"*): the contract holds because each verb does exactly one named thing, and `certificate-key` still does exactly its one. Chain building, revocation, and name / key-usage constraints remain out for the reason 1287-Q1 gave.

**A whole-token verification is a VALUE, not the §3.6 one-bit raise.** A raw signature check (`rsa-verify`/`ecdsa-verify`/`ed25519-verify`) is `true`-or-raise; `jwt-verify` answers the composite "is this token currently valid for this audience?" on the four-channel model ([`code.md`](../core/code.md) §9.1.2): success → a present `[claims …]` value (registered claims as attributes, full decoded payload reachable); any verification failure → an `[err]` carrying a specific §5 code. It **never** returns `false` and never returns unverified claims (fail-closed). Verified result and key-set shapes:

```cx
[claims iss="…" sub="…" aud="…" exp=… nbf=… iat=… jti="…"
  [payload [#{ …full decoded JSON claim-set… }#]]]
[jwks [jwk kid="…" kty="RSA" alg="RS256" n="<b64url>" e="AQAB"]
      [jwk kid="…" kty="EC"  crv="P-256" alg="ES256" x="<b64url>" y="<b64url>"]
      [jwk kid="…" kty="OKP" crv="Ed25519" alg="EdDSA" x="<b64url>"]]
```

**Supported algorithms: `RS256` (default), `RS384`, `RS512`, `PS256`, `PS384`, `PS512`, `ES256`, `ES384`, `ES512`, `EdDSA`.** `RS*` → `rsa-verify` (`scheme: "pkcs1-v1_5"`), `PS*` → `rsa-verify` (`scheme: "pss"`), `ES*` → `ecdsa-verify` over P-256/P-384/P-521, `EdDSA` → `ed25519-verify`. **`alg:"none"` is always rejected** (`CXER3713`) — the JWT downgrade attack.

**`HS256` and the rest of the HS\* family are permanently refused** (`CXER3713`), and this is a decision, not a gap (RULED: J-4 — ledger/rulings_2026_08_28_jose_completeness_1093.md, #1093). A shared-secret JWS is exactly the material of the classic alg-confusion downgrade — `RS256` → `HS256`, using the RSA public key as the MAC key — and this surface exists to verify tokens an *external* IdP minted, so an IdP that signs with `HS*` is handing the same symmetric secret to every relying party. A caller who genuinely holds a shared secret has `hmac-verify` (§3.6); the refusal message names it. **J-4 is untouched by [`oidc.md`](oidc.md) §3.4's `client_secret_jwt` (RULED: 1409-a):** that method signs a *client assertion* the relying party sends to a token endpoint it already shares a secret with, over a private path inside `cx-stdlib/oidc` that reaches §3.1's HMAC primitive directly — `jwt-sign`'s supported set does not gain `HS256`, `jwt-verify`'s allow-list does not either, and nothing this surface verifies may be `HS*`.

`jwt-verify` checks, fail-closed, in order: (1) **structural** — three b64url segments, header+payload JSON decode, and any `require`d claim present, else `CXER3709`; (2) **algorithm** — header `alg` ∈ the caller's `expected-alg` allow-list (default: all supported algorithms; the token can't pick its own algorithm — alg-confusion guard), else `CXER3713`; (3) **key resolution** — header `kid` selects the `[jwk]` (no/ambiguous match → `CXER3714`); the resolved key's `kty` must match the chosen `alg` (`RSA` ↔ `RS*`|`PS*`, `EC`/`P-256` ↔ `ES256`, `EC`/`P-384` ↔ `ES384`, `EC`/`P-521` ↔ `ES512`, `OKP` ↔ `EdDSA`), else `CXER3719`; (4) **signature** over the reconstructed signing input, constant-time, mismatch → `CXER3710`; (5) **temporal** — `exp`/`nbf` with caller `leeway` (default `0s`), → `CXER3711`/`CXER3712`; (6) **issuer/audience** — if `expected-iss`/`expected-aud` supplied, must match/contain, else `CXER3715`. `[claims]` returns only after **all** pass.

`jwt-verify` is **pure** — `now` is passed in (no clock read), so identical inputs give identical results. `opts`: `expected-alg` (allow-list), `expected-iss`, `expected-aud`, `leeway` (`0s`), `require` (`("exp")`).

**`jwt-sign`** (RULED: J-3) builds the JOSE header — `alg` from `opts.alg` (default `"RS256"`), `typ` from `opts.typ` (default `"JWT"`; an empty one is `CXER3718`), and `kid` when `opts.kid` is supplied or the key element carries one — b64url-encodes header and claims, signs the reconstructed signing input with the §3.8 signing primitive the `alg` selects, and returns the compact serialization. `$key` is an `[rsa-private-key …]`, an `[ec-private-key …]`, or an Ed25519 private key; a key inconsistent with `alg` raises `CXER3719`, an unsupported or `"none"` `alg` raises `CXER3713`, and a malformed key raises `CXER3700`.

`opts.typ` exists because RFC 8725 §3.11's **explicit typing** is a property of the *token type*, not of JOSE: a profile that registers its own media type asks for it by name, and [`oidc.md`](oidc.md) §3.3's back-channel logout token — `typ: "logout+jwt"`, which `verify-logout-token` enforces — is the live consumer. A verifier that enforces a type cannot be exercised by a signer that can only ever write one.

`jwt-sign` is **pure** and reads no clock: `iat` / `exp` / `jti` are ordinary members of the caller's `$claims` map, passed in exactly like `now` is passed to `jwt-verify`. It mints only what it is given — it does not invent claims, and it does not know what an OIDC token endpoint wants. `jwt-sign` → `jwt-verify` round-trips for every supported algorithm.

`jwks-fetch` GETs the JWKS over [`cx-platform/http`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md), requires the **`net`** capability (§7), and returns a parsed `[jwks]`; a non-2xx / transport fault / non-JWKS body → `CXER3716` (carrying the underlying http/net `[err]` child). Its `$opts` is the `transport` map of [`oidc.md`](oidc.md) §3.1 (RULED: 1396-a) — `{transport: {tls: {…}, proxy: …, timeout: …}}` — so a key rotation re-fetch goes through the deployment's proxy and trust anchor rather than past them; when the transport names a proxy, both the proxy host and the JWKS host must be within the `net` grant and the proxy is checked first. A 429/503 carrying `Retry-After` is the same `CXER3716` with a `retry-after=<seconds>` attribute; the verb never sleeps.

> **Implementation tier.** `jwks-fetch`'s live GET **works**: it issues a real request through the `cx-platform/http` client, which in turn dials over the `cx-platform/net` TCP core (`https://` over the mbedTLS layer, verified against the OS trust store). Measured 2026-08-28 against a local listener — a granted fetch returns the parsed `[jwks]` and `jwk-by-kid` selects from it. The `net`-denial path (`CXER0271` under an empty capability set) is enforced, and so is the deny-set guard: a bare `--allow-net` does **not** reach loopback or a private range, which needs a scoped literal-IP or `localhost` grant ([`net.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/net.md) §4.5) — a caller pointing `jwks-fetch` at an internal IdP must scope the grant to it.
>
> An earlier revision of this paragraph said the live GET was deferred behind a synthetic transport. That was true when it was written and is not true now; it was corrected 2026-08-28 (#1093) after the claim was tested rather than re-read.
>
> **The granted fetch is graded by a step, not by the corpus (RULED: 1405-a §3).** An earlier revision of this paragraph promised a granted-fetch *conformance case* once `cx-stdlib/oidc` brought a served stub. That case is not coming, and the promise is withdrawn here rather than left standing: [`oidc.md`](oidc.md) §8 rules the networked verbs out of the corpus on purpose, because serving a stub inside a fixture means a blocking accept in a second thread under `-gc e` — the stop-the-world hazard tracked on #973 — and a corpus that cannot run offline is not a corpus. The live GET is graded instead by `make test-sso-interop-lane`, whose `jwks` row fetches the key set from the in-tree identity provider over a real socket as its own networked path, and whose rotation rows drive `cx-stdlib/oidc`'s one bounded re-fetch ([`oidc.md`](oidc.md) §5.1) across a provider that publishes two successive key sets. **Rotation and caching are not this module's**, either: `jwks-fetch` is a verb that GETs once and parses, it remembers nothing between calls, and the decision of *when* to re-read a key set belongs to the caller that holds the provider value — `cx-stdlib/oidc` §5.1 for an OIDC deployment. Nothing security-critical rests on any of it: the **offline `jwks-parse` → `jwt-verify`** seam (fetch-once / verify-many) is fully implemented, pure, and cross-validated against OpenSSL vectors.

`jwks-parse` (pure) parses already-fetched JWKS JSON; a malformed document or a `[jwk]` whose `alg` is inconsistent with its `kty`/`crv` → `CXER3717`. `claim` reads a claim from a verified `[claims]` (absent → the absence channel, not `null`, not error; non-`[claims]` arg → `CXER3718`); `jwk-by-kid` selects a `[jwk]` by `kid` (no match → absence). This fetch-once / verify-many seam keeps verification fully offline and pure.

### §3.11. `xml-sign` — the enveloped XML-DSig signer (RULED: 1394-b)

```
[?def xml-sign scope=public pure [returns string] ($xml::string $key::element $opts::map {}) ...]
```

`xml-sign` inserts one enveloped `<ds:Signature>` into an XML document, over the element `opts.id` names, and answers the document. It exists because the SSO deployment surface cannot be completed without a signer: a signed `AuthnRequest` and `LogoutRequest` (which Ping and every federation deployment require, and which is what lets SP metadata say `AuthnRequestsSigned="true"` truthfully), signed SP metadata, and — decisive for grading — an in-tree identity provider that mints live, correctly-dated assertions, so the interop step grades the SAML **accept** path over the wire instead of against a stale fixture.

**It lives here, and [`saml.md`](saml.md) S-6 still holds.** The SAML module is a verify core and produces no signature. What signs is a `crypto` primitive, on exactly the footing of `rsa-sign` and `jwt-sign`: it is handed key material, it writes octets, it holds no state and owns no protocol. `saml`'s emitters are its consumer, and the call is wired: [`saml.md`](saml.md) §3.1 and §3.3 take `opts.sign` — the SP's signing key — build the document they always built, and hand it here with the element's `ID`. The in-tree identity provider (`scripts/sso_interop/idp.cx`) is the other consumer: what an IdP mints is a document plus a call to this verb, which is why no IdP-side verb was needed in `saml` to close [sso.md](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) §9.4.

**It does not reimplement exclusive C14N.** `xml-sign` reads the octets with the same strict XML reader the verifier uses ([`saml.md`](saml.md) §2.1) and canonicalizes with the same exclusive canonicalizer (§5) — the functions themselves, not a second copy. A second implementation of C14N would be a second opinion about what was signed, and disagreement between the two is the defect class XML-DSig is notorious for.

**The answer is the caller's octets with one signature spliced in, and nothing else moves.** Comments, processing instructions, attribute order, self-closed tags and every byte of insignificant whitespace outside the insertion point come back unchanged. A signer that re-rendered its input would hand back a document merely *equivalent* to the one it was given, and the far side reads octets, not equivalence classes. (Two normalizations the reader performs before the signer sees anything do survive into the answer, because they are the document the reader read: a UTF-8 byte-order mark is dropped, and XML 1.0 §2.11 line ends are folded to LF.)

| `opts` | default | meaning |
|---|---|---|
| `id` | — **required**, unless `references` is given | the `ID` attribute of the element to sign; the `Reference` is `URI="#<id>"`. Enveloped mode only |
| `references` | — | a **list** of reference ids, which selects the **detached** mode (§3.11.1): one `Reference URI="#<id>"` per id, in list order, and the `Signature` is answered standalone |
| `key-info` | `:none` | `:none`, `:x509` (publishes `certificate`) or `:key-name` (publishes `key-name`) |
| `certificate` | — | `:x509` only: the certificate, PEM or bare base64 DER |
| `key-name` | — | `:key-name` only: the name |
| `inclusive-ns` | — | an exclusive-C14N `InclusiveNamespaces` `PrefixList` (`#default` for the default namespace) |
| `after` | schema order | the local name of the child the signature follows; `""` places it first. Enveloped mode only |
| `digest` | `"sha256"` | `"sha256"`, `"sha384"` or `"sha512"` |

The options key set is closed: a key not in this table is refused by name with `cx-err:CXER3721` (README §4.1; cx-private#1812, case `crypto-156`; RULED: GAPS-1).

**What it writes, exactly.** `CanonicalizationMethod` is `http://www.w3.org/2001/10/xml-exc-c14n#`. The one `Reference` carries two `Transform`s and no others — `#enveloped-signature` then exclusive C14N — because that is the only transform pair `saml`'s verifier admits (§5 there), and a signer that wrote a transform the verifier refuses would be writing for nobody. `DigestMethod` follows `digest`. `SignatureMethod` is chosen **from the key**: an `[rsa-private-key …]` signs `xmldsig-more#rsa-sha256` (RSA PKCS#1 v1.5, the SAML default every named identity provider reads — never PSS, which is a signature nobody asked for in a form half the field cannot verify), an `[ec-private-key …]` signs `xmldsig-more#ecdsa-sha256` over the key's own curve, and the `SignatureValue` is the raw fixed-width `r‖s` XML-DSig prescribes (RFC 4050), the same encoding this module speaks for JOSE and never ASN.1/DER. When `inclusive-ns` is given, the `InclusiveNamespaces` element is written on the `CanonicalizationMethod` and on the exclusive-C14N `Transform` alike: one option, both canonicalizations, because a `PrefixList` that applied to only one of them would be a trap. `SignedInfo` repeats its own `xmlns:ds` deliberately — that makes the element standalone-parseable, so an `xmllint --exc-c14n` oracle canonicalizing it as a fragment reaches the octets this module reaches in document context.

**Where the signature goes is schema order, stated rather than guessed.** After `Issuer` for the SAML protocol messages and the assertion — `{…:protocol}AuthnRequest`, `LogoutRequest`, `LogoutResponse`, `Response` and `{…:assertion}Assertion` — matched on the **expanded** name, because a `<Response>` in some other vocabulary is not a SAML `Response`. `Issuer` is optional in each of those schemas and the signature still precedes `Extensions` without one, so an absent `Issuer` places the signature first. First child for `{…:metadata}EntityDescriptor` and `EntitiesDescriptor`, which is what signed SP metadata needs. For anything else `opts.after` names the preceding sibling, and a document whose schema this module does not know and whose `after` is absent is refused rather than signed somewhere plausible: schema order is what makes a document readable by the far side, and a signer that guesses produces documents an identity provider rejects for reasons nobody can see.

**What it looks like.** Signing `<samlp:AuthnRequest … ID="_a1"><saml:Issuer>https://sp.example</saml:Issuer></samlp:AuthnRequest>` with `{id: "_a1", key-info: :none}` and an `[rsa-private-key …]` answers the request unchanged with this one element inserted immediately after `Issuer` (line breaks shown for reading only — the answer carries none, because whitespace inside `SignedInfo` is signed content):

```xml
<ds:Signature xmlns:ds="http://www.w3.org/2000/09/xmldsig#">
  <ds:SignedInfo xmlns:ds="http://www.w3.org/2000/09/xmldsig#">
    <ds:CanonicalizationMethod Algorithm="http://www.w3.org/2001/10/xml-exc-c14n#"></ds:CanonicalizationMethod>
    <ds:SignatureMethod Algorithm="http://www.w3.org/2001/04/xmldsig-more#rsa-sha256"></ds:SignatureMethod>
    <ds:Reference URI="#_a1">
      <ds:Transforms>
        <ds:Transform Algorithm="http://www.w3.org/2000/09/xmldsig#enveloped-signature"></ds:Transform>
        <ds:Transform Algorithm="http://www.w3.org/2001/10/xml-exc-c14n#"></ds:Transform>
      </ds:Transforms>
      <ds:DigestMethod Algorithm="http://www.w3.org/2001/04/xmlenc#sha256"></ds:DigestMethod>
      <ds:DigestValue>+EF1Fod6wq2hbSlljmoKW8WohxktvOETjRC8Z99ONSg=</ds:DigestValue>
    </ds:Reference>
  </ds:SignedInfo>
  <ds:SignatureValue>bvjdeguzpld3o+Rw8Le7kxP3FMa4wMY0kotbou6YvkdVejRo…</ds:SignatureValue>
</ds:Signature>
```

Every element is written with an explicit end tag rather than self-closed, because that is what exclusive C14N produces and a signer whose emitted octets differ from its canonical octets invites the reader to compare the wrong two things. `KeyInfo`, when `key-info` asks for one, follows `SignatureValue` — the order XML-DSig fixes.

**What it is not, stated as ownership.** By default it signs **one** `Reference`, over one element, **enveloped**. An **enveloping** signature, `Object` / `Manifest` / `SignatureProperties`, an `XPath` or XSLT transform, and a counter-signature are all absent because `saml`'s verify core admits none of them (§5 there), and a signer writing for a verifier that refuses the result is writing for nobody. A **detached** signature over one or more `Reference`s is no longer absent: §3.11.1 adds it as an option, because WS-Security's consumer exists and is named ([`soap.md`](soap.md) §1.3), and because the alternative was a second signer. It does not **verify** — that is `saml:verify` and `rsa-verify` / `ecdsa-verify`. It does not build, fetch, validate or expire a certificate: `key-info: :x509` publishes exactly the octets the caller configured, and whether that certificate is trusted or still in its window is `certificate-key` / `certificate-validity` and the deployment's business. It does not encrypt: XML Encryption is `saml`'s (§1.1 there, RULED: 1400-a), and a deployment that signs *and* encrypts signs first, then encrypts the signed element — the order the SAML profile fixes, and the only one a verifier that decrypts before it verifies can read. It does not choose the document: `opts.id` names the element, and if the caller pointed at the wrong one, the wrong one is signed, correctly.

**`xml-sign` is `pure` and needs no capability.** It reads no clock and draws no entropy: RSA PKCS#1 v1.5 is deterministic by construction and ECDSA's per-signature `k` is RFC 6979 (§3.8, RULED: J-3). Signing the same document with the same key twice therefore produces **byte-identical** octets — which is what lets the conformance corpus pin exact bytes, and what makes a deployment's own signed request reproducible in its own tests.

**SHA-1 has no signing counterpart, and that is a decision.** [`saml.md`](saml.md) §6 gave SHA-1 a per-deployment **verify**-side opt-in (RULED: 1410-a) because ADFS tenants still emit it in the field and the only other remedy is on the customer's side of the engagement. Minting a *new* SHA-1 signature is a choice nobody has to make, so `digest: "sha1"` is `CXER3700` and the roster contains no SHA-1 row at all. The enforcement is structural, as it is everywhere else in this module: `crypto_digest_info`, which this path gates on like every other signature path, still has no `sha1` row.

Refusals. The caller's own errors — a `opts.id` no element carries, an `id` **two** elements carry (the duplicate-`ID` wrapping shape, refused here as it is on the verify side), a document that is not well-formed, a `key-info` that is none of the three, `:x509` with no readable `certificate`, `:key-name` with no `key-name`, an `after` no child carries, and a schema whose signature position this module does not know — are **`CXER3721 E_XML_SIGN_ARG_INVALID`**. A key that is neither an `[rsa-private-key …]` nor an `[ec-private-key …]`, a malformed one of either, and a `digest` off the roster stay **`CXER3700`**, the code every other malformed-key path in this module answers. The detached mode's own refusals are §3.11.1's and carry the same two codes: no new code is minted for it, because `CXER3721` already means *the caller's `$opts` describe a document this verb cannot sign*, which is what every one of them says.

### §3.11.1. The detached mode (RULED: 1502-a)

`opts.references` — a **list** of reference ids — selects a **detached** signature, and its absence leaves §3.11 exactly as it was: the enveloped default is unchanged, `opts.id` still names the one element, and the answer is still the caller's document with one `ds:Signature` spliced in. The two modes are one signer. The reader, the exclusive canonicalizer, the digest roster, the `SignatureMethod` chosen from the key, the `KeyInfo` shapes and the `SignatureValue` encoding are the same functions and the same table; what differs is the `Reference` list, the transform each `Reference` carries, and where the answer goes.

**The `Signature` is answered standalone, and the caller places it.** With `references`, `xml-sign` answers a `<ds:Signature …>…</ds:Signature>` element and nothing else — not the document, which comes back to the caller unchanged because it was never rewritten. That is what WS-Security needs: the `Signature` belongs in a `wsse:Security` header the signer did not build and must not invent, and the caller — [`soap.md`](soap.md) §4.1's `sign`, the one consumer — knows where its own header goes. A signer that chose the placement would be writing a protocol, and this verb owns no protocol.

**One `Reference URI="#<id>"` per referenced node, in list order.** The order is the caller's, preserved exactly: `Reference` order is signed content, and a signer that sorted the list would produce a signature whose `SignedInfo` the caller cannot predict. Each `Reference` carries **one** `Transform`, exclusive C14N (`http://www.w3.org/2001/10/xml-exc-c14n#`), and **no `#enveloped-signature` transform** — there is nothing to envelop, and a transform removing a signature that is not in the document is a transform that describes a document nobody has.

**A referenced id is an `ID`, an `Id` or an `id` attribute**, matched on the attribute's **local name** and in no other way, so `wsu:Id` — which is how WS-Security labels a `Body` and a `Timestamp` — resolves without this module learning the WS-Security vocabulary, and a SAML `ID` resolves as it always did. Exactly one node must carry each id: zero and two are the same refusal, for the same reason they are in enveloped mode.

**The algorithms, the digest and `KeyInfo` are §3.11's, unchanged** — RSA-SHA256 and ECDSA-SHA256 chosen from the key, `digest` over `"sha256"` / `"sha384"` / `"sha512"`, `KeyInfo` `:none` / `:x509` / `:key-name` by reference, and **SHA-1 unreachable**, structurally, by the same missing `crypto_digest_info` row. A detached signature is not a second roster.

**`SignedInfo` is canonicalized as a standalone fragment**, which is well-defined because it repeats its own `xmlns:ds` — the property §3.11 already relies on for its `xmllint --exc-c14n` oracle. It has to be: the signer has not seen the document the caller will place the `Signature` into, and canonicalizing against a context it was never shown would be inventing one. The consequence is stated rather than discovered: `inclusive-ns`, in detached mode, writes its `InclusiveNamespaces` `PrefixList` on each `Reference`'s exclusive-C14N `Transform` — where the signer *does* see the context, because the referenced nodes are in the document it was handed — and **not** on the `CanonicalizationMethod`, whose `PrefixList` would name prefixes whose in-scope declarations depend on a placement the signer never saw. This is also what every WS-Security deployment writes, for the same reason.

**Byte-determinism is §3.11's and survives.** The same document, the same ids in the same order and the same key produce the same octets, so the corpus pins them: `crypto-141` pins the SHA-256 of the whole standalone `Signature` over a `soap:Body` by `wsu:Id`, and `crypto-142` pins it for a `Body` and a `Timestamp` together.

Refusals, all **`CXER3721 E_XML_SIGN_ARG_INVALID`**, because every one of them is a statement about the caller's own `$opts` and the caller's own document:

| the refusal | why it is one |
|---|---|
| `references` naming an id **no node carries** | the same refusal as `opts.id` naming no element; signing a different node is how the wrong thing gets signed |
| `references` naming an id **two nodes carry** | the duplicate-id wrapping shape, refused on the verify side ([`saml.md`](saml.md) §4.3) and refused here |
| `references` naming the **same id twice** | two `Reference`s over one node is an ambiguity, and [`soap.md`](soap.md) I-5 refuses ambiguities rather than resolving them |
| `references` that is **empty** | a `SignedInfo` with no `Reference` signs nothing; a signature over nothing is not a signature |
| a referenced node that **is a `ds:Signature`** | signing a signature is a counter-signature, which §3.11 does not write, and in a `Security` header it is the shape a wrapping attack wears |
| `id` or `after` **given alongside** `references` | both are placement options for a mode that places nothing; honoring one silently would be a signature the caller did not ask for |

**What the detached mode still is not.** It does not place the `Signature`, dereference a `URI` that is not a same-document `#id`, write a `wsse:Security` header, or learn a `wsu` namespace: WS-Security is [`soap.md`](soap.md)'s, and what lands here is one option on one signer.


### §3.12. `xml-verify` — the signer's twin (RULED: 1502-b)

```
[?def xml-verify scope=public pure [returns element] ($xml::string $key::any $opts::map {}) ...]
```

`xml-verify` verifies **one** XML-DSig signature in the shapes `xml-sign` writes (§3.11, §3.11.1) and answers `[xml-verified mode=enveloped|detached [reference id=…] …]` — the mode, and the ids the signature covers in `SignedInfo` order — or refuses `CXER3722 E_XML_VERIFY_FAILED` naming what failed. It is the signer's twin and lives beside it because any XML consumer needs it — a signed SOAP response's `wsse:Security` header ([`soap.md`](soap.md)), signed metadata, an `xml` codec flow — and none of them is SAML. [`saml.md`](saml.md)'s verifier is not widened: it refuses a detached `Reference` by design (S-3) and keeps its own position rules.

**One reader, one canonicalizer, one roster.** It reads the octets with the strict reader `xml-sign` and the SAML verify core read and canonicalizes with the same exclusive canonicalizer — the functions themselves, so the signer and the verifier cannot hold two opinions about what was signed. `CanonicalizationMethod` and every `Reference`'s canonicalization are exclusive C14N; `SignatureMethod` is RSA PKCS#1 v1.5 or ECDSA over SHA-256/384/512 — the two algorithms `xml-sign` writes, so RSA-PSS is refused here though `saml` admits it; `DigestMethod` is SHA-256/384/512. **SHA-1 is unreachable**, in the `SignatureMethod` and in every `DigestMethod`, with no opt-in: `saml`'s per-deployment opt-in (RULED: 1410-a) answers a field condition of SAML identity providers and is not carried here.

**The two shapes, read off the `Reference`s.** *Enveloped*: exactly one `Reference`, its transforms exactly `#enveloped-signature` then exclusive C14N, naming the element the signature is a child of — a signature that names another element is refused, because the verified node would not be the node the signature sits in. *Detached*: one or more `Reference`s, each with exactly one transform, exclusive C14N, each `URI="#id"` resolved to exactly one node by an `ID`, `Id` or `id` attribute matched on its local name (so `wsu:Id` resolves), never a `ds:Signature`, never the same id twice. A `SignedInfo` mixing the two shapes is refused.

**Where the signature is.** Without `opts.signature`, the document carries exactly one `ds:Signature` — zero is refused, and two are an ambiguity refused rather than resolved — and its `SignedInfo` is canonicalized in document context. `opts.signature` is a standalone `<ds:Signature …>` string, the answer of `xml-sign`'s detached mode held apart from the document; its `SignedInfo` is canonicalized as the standalone fragment the signer canonicalized, and its `Reference`s resolve in `$xml`. An enveloped signature handed as `opts.signature` is refused: it is verified where it stands.

**Trust is the caller's key, never the document's.** `$key` is an `[rsa-public-key …]`, an `[ec-public-key …]`, a `[jwk …]`, a `[jwks …]`, or a sequence of them (a rotation roster); each key of the `SignatureMethod`'s family is tried and the first that verifies answers. The signature's `KeyInfo` — a `KeyName`, an `X509Certificate` — is never consulted to choose or build a key: a document cannot introduce the key that verifies it. A malformed key, or none, is `CXER3700`.

**The wrapped-signature attack is refused by construction.** A `Reference` id that two nodes carry — an attacker's copy of the signed `Body` beside the real one — is refused as the duplicate-id shape, as `xml-sign` and `saml` refuse it, so the node that was verified cannot differ from the node a consumer reads by that id. A caller that consumes particular nodes names them in `opts.references` (a list of ids) and each must be among the covered ids, or the call refuses.

| `opts` | meaning |
|---|---|
| `signature` | a standalone `<ds:Signature>` string (detached); absent: the one signature in the document |
| `references` | ids the caller consumes; each must be covered by the signature |

The options key set is closed: another key is refused by name with `CXER3722`. `xml-verify` is `pure`: it reads no clock and draws no entropy.

Refusals, all **`CXER3722 E_XML_VERIFY_FAILED`** unless the key is at fault (`CXER3700`): a document or `opts.signature` that is not well-formed; no signature, or two; a `SignedInfo` without exactly one `CanonicalizationMethod`, `SignatureMethod`, or with no `Reference`; a canonicalization, transform list, signature or digest algorithm off the roster (SHA-1 included); a `Reference` with a `URI` that is not `#id`, an id no node carries, an id two nodes carry, the same id twice, an id naming a `ds:Signature`; an enveloped `Reference` naming another element than the signature's parent; a `DigestValue` that does not match the canonical node; a `SignatureValue` that verifies under none of the keys; an `opts.references` id the signature does not cover. Cases `crypto-157`…`crypto-167`.

## §4. Edge cases

- **Empty message** — `hmac-sha256(key, b"")` matches the NIST/RFC empty-message vector. `hkdf` with empty `info` is well-defined.
- **Empty HKDF salt** — `hkdf-extract(b"", ikm)` uses HashLen zero bytes per RFC 5869 §2.2.
- **BLAKE3 key length** — `blake3-keyed` with key ≠ 32 bytes raises `CXER3700`. HMAC keys may be any length.
- **HKDF length out of range** — `length <= 0` or `length > 255 * HashLen` raises `CXER3703`.
- **Unknown algo** — `hmac-new` / `hmac-verify` outside `{"sha256","sha384","sha512"}`, AEAD outside `{"aes-128-gcm","aes-192-gcm","aes-256-gcm","chacha20-poly1305"}`, or `cbc-encrypt` / `cbc-decrypt` outside `{"aes-128-cbc","aes-192-cbc","aes-256-cbc"}`, raises `CXER3700`.
- **AEAD tamper** — any flipped byte in `ciphertext` / `tag` / `nonce`, or mismatched `aad`, raises `CXER3704` and returns no plaintext.
- **AEAD / CBC / asymmetric key length** — the algorithm identifier carries the length, and a key of any other length raises `CXER3700`: 16/24/32 bytes for the AES families, 32 for ChaCha20 and for the Ed25519/X25519 keys. Wrong-length nonce/tag on `aead-decrypt`, or a wrong-length IV on `cbc-decrypt`, raises `CXER3707`.
- **Per-call freshness** — `aead-encrypt`, `cbc-encrypt`, `rsa-encrypt`, `ed25519-keypair`, `x25519-keypair`, `password-hash` return different results on identical arguments (CSPRNG). For the three encryption verbs that is the point: a reused CBC IV leaks block equality, and a deterministic RSA encryption of a 32-byte content key is a dictionary attack.
- **CBC padding** — `cbc-decrypt` under `"pkcs7"` raises `CXER3720` when the last octet is 0 or longer than the block, or the pad octets disagree; under `"none"` the plaintext is returned whole and the caller owns the padding. A ciphertext that is not a whole number of blocks is `CXER3703`.
- **RSA plaintext too long** — `rsa-encrypt` raises `CXER3703` when the plaintext does not fit the modulus under the chosen padding (`k - 2*hLen - 2` for OAEP, `k - 11` for v1.5).
- **v1.5 decrypt never fails** — `rsa-decrypt` under `"pkcs1-v1_5"` raises nothing on a bad padding: it answers a deterministic pseudo-random plaintext of `opts.expected-length` (§3.8). Two different bad ciphertexts therefore answer two different plaintexts, and neither is distinguishable from a good one.
- **Malformed PHC** — `password-verify` raises `CXER3706`.

## §5. Error codes

| Code | Mnemonic | Raised by |
|---|---|---|
| `CXER3700` | `E_CRYPTO_KEY_INVALID` | wrong key length; unknown `algo`; malformed `argon2-cost`; malformed public/private-key element; unsupported `hash` / `curve` / `scheme` |
| `CXER3701` | `E_CRYPTO_MAC_VERIFY_FAILED` | `hmac-verify` / `blake3-mac-verify` on mismatch |
| `CXER3703` | `E_CRYPTO_LENGTH_INVALID` | `hkdf-expand` / `hkdf` length out of range |
| `CXER3704` | `E_CRYPTO_AEAD_AUTH_FAILED` | `aead-decrypt` on auth failure |
| `CXER3705` | `E_CRYPTO_SIGNATURE_INVALID` | `ed25519-verify` / `rsa-verify` / `ecdsa-verify` on invalid signature |
| `CXER3706` | `E_CRYPTO_PASSWORD_VERIFY_FAILED` | `password-verify` on wrong password or malformed PHC |
| `CXER3707` | `E_CRYPTO_NONCE_INVALID` | `aead-decrypt` on wrong-length `nonce` / `tag` |
| `CXER3709` | `E_JWT_MALFORMED` | not three b64url segments; header/payload decode fails; a `require`d claim absent (§3.10) |
| `CXER3710` | `E_JWT_SIGNATURE_INVALID` | `jwt-verify` signature does not verify against the resolved key |
| `CXER3711` | `E_JWT_EXPIRED` | `exp` is in the past beyond `leeway` |
| `CXER3712` | `E_JWT_NOT_YET_VALID` | `nbf` is in the future beyond `leeway` |
| `CXER3713` | `E_JWT_ALG_UNSUPPORTED` | header `alg` is `"none"`, absent, or not in `expected-alg`; the `HS*` family (permanently refused, RULED: J-4); a `jwt-sign` `alg` outside the supported set |
| `CXER3714` | `E_JWT_KEY_NOT_FOUND` | no JWKS `[jwk]` matches the header `kid` (or `kid` ambiguous/absent against a multi-key set) |
| `CXER3715` | `E_JWT_CLAIM_MISMATCH` | token `iss` ≠ `expected-iss`, or `aud` does not contain `expected-aud` |
| `CXER3716` | `E_JWKS_FETCH_FAILED` | `jwks-fetch` got a non-2xx / transport fault / non-JWKS body (carries the http/net `[err]` child) |
| `CXER3717` | `E_JWKS_INVALID` | `jwks-parse` (or a fetched body) is not a well-formed JWKS, or a `[jwk]` `alg` is inconsistent with its `kty`/`crv` |
| `CXER3718` | `E_JWT_ARG_INVALID` | `claim` on a non-`[claims]` value; `jwt-verify` `$key` is none of a `[jwk]`/`[jwks]`/Ed25519 key / `[rsa-public-key]` / `[ec-public-key]`; a `jwt-sign` `opts.typ` that is empty |
| `CXER3719` | `E_JWT_KEY_ALG_MISMATCH` | resolved key's `kty` inconsistent with the chosen `alg` (RS256 header vs EC/Ed25519 key, etc.); `jwt-sign` handed a key the `alg` cannot use |
| `CXER3720` | `E_CRYPTO_DECRYPT_FAILED` | `cbc-decrypt` on a PKCS#7 padding failure; `rsa-decrypt` on an OAEP decode failure. **Never** raised by the `pkcs1-v1_5` arm — see §3.8 — and never by a GCM tag failure, which stays `CXER3704` |
| `CXER3721` | `E_XML_SIGN_ARG_INVALID` | `xml-sign` (§3.11): `opts.id` names no element or two, a document that is not well-formed, an unknown `key-info`, `:x509` with no readable `certificate`, `:key-name` with no `key-name`, an `after` no child carries, or a schema whose signature position is not known. The CALLER's own error, always — this verb is handed a document the caller built and a placement the caller chose. A key or `digest` this verb cannot use is `CXER3700` |
| `CXER3722` | `E_XML_VERIFY_FAILED` | `xml-verify` (§3.12): the document or the signature is malformed or ambiguous, an algorithm or transform is off the roster (SHA-1 included), a `Reference` resolves to no node, two nodes or a signature, an enveloped `Reference` names another element than the signature's parent, a digest or the signature does not verify, an `opts.references` id is not covered, an unknown option |

Every other `crypto` options map is closed the same way: a key the verb's paragraph does not name — `padding` for `cbc-encrypt` / `cbc-decrypt`; `hash`, `scheme` for `rsa-verify` / `rsa-sign`; `curve`, `hash` for `ecdsa-verify` / `ecdsa-sign`; `expected-alg`, `expected-iss`, `expected-aud`, `leeway`, `require` for `jwt-verify`; `alg`, `kid`, `typ` for `jwt-sign`; `transport` for `jwks-fetch` — is refused by name with `cx-err:CXER0100` (README §4.1; cx-private#1812, case `crypto-156`; RULED: GAPS-1). The `$claims` map `jwt-sign` signs is data, not options, and stays open.

`CXER3702` is reserved (formerly `E_CRYPTO_NOT_IMPLEMENTED`; not reused). `CXER3708` is reserved (JWT/JWKS sub-block header). The `rsa-verify` / `ecdsa-verify` / `rsa-sign` / `ecdsa-sign` primitives take **no** new code — they join the §3.6 verify family (`CXER3705`/`CXER3700`). `certificate-key` takes no new code either: a malformed certificate, an unsupported algorithm OID, an unsupported curve and a compressed point are all `CXER3700` (`E_CRYPTO_KEY_INVALID`), the code every other malformed-key path in this module answers. `certificate-validity` takes none either, for the same reason and by the same walk: a truncated certificate, or a `Validity` this reader cannot decode, is `CXER3700`.

## §6. Conformance fixtures

Under `conformance/stdlib/crypto.cxd`:

- **NIST HMAC vectors** — `hmac-sha256` / `hmac-sha384` / `hmac-sha512` reproduce NIST CAVP / RFC 4231.
- **Streaming = single-shot** — `hmac-new → update* → finalize` matches single-shot over concatenated chunks.
- **RFC 5869 HKDF vectors** — `hkdf-extract` / `hkdf-expand` / `hkdf` reproduce Appendix A cases 1–3 plus the SHA-512 variant.
- **HKDF one-shot identity** holds for arbitrary inputs.
- **OpenSSL 3.6.2 encryption vectors** (RULED: 1400-a) — `rsa-decrypt` reads an
  `openssl pkeyutl -encrypt` ciphertext under OAEP-SHA1, OAEP-SHA256 and
  `pkcs1-v1_5`; `cbc-decrypt` reads an `openssl enc -aes-{128,192,256}-cbc`
  ciphertext; the encrypting halves reproduce the same octets. Refusals: a
  wrong OAEP hash and a tampered ciphertext are `CXER3720`, a bad PKCS#7
  padding is `CXER3720`, a wrong key length is `CXER3700`.
- **The implicit-rejection property** — two different malformed `pkcs1-v1_5`
  ciphertexts yield two DIFFERENT non-error plaintexts of `expected-length`,
  and the same one twice yields the same plaintext. A case that only checked
  "no error" would pass against a constant, which is a different oracle.
- **NIST SP 800-38D GCM known answers** at 128, 192 and 256 bits, in
  `vcx/code/stdlib_crypto_xmlenc_test.v`: `openssl enc` refuses AEAD ciphers,
  so the key-length widening is graded against the published vectors rather
  than against a round trip with itself.
- **BLAKE3 keyed vectors** — 35 official keyed-mode vectors.
- **Constant-time verify** — correct MAC returns `true`; a MAC differing at first byte and last byte both raise `CXER3701` with timing within tolerance.
- **Wrong BLAKE3 key length** raises `CXER3700`.
- **HKDF length bounds** — `length == 0` and `length > 255·HashLen` both raise `CXER3703`.
- **Unknown algo** raises `CXER3700` for HMAC and AEAD.
- **Webhook verification** — `hmac-verify("sha256", secret, raw-body, expected)` succeeds for matching MAC, raises `CXER3701` for tampered body.
- **AEAD round-trip** — both AES-256-GCM and ChaCha20-Poly1305 round-trip; result carries `algo`, `ciphertext`, `nonce` (12 bytes), `tag` (16 bytes).
- **AEAD nonce freshness** — two identical-input encrypts produce different `nonce` and `ciphertext`.
- **AEAD tamper** — any flipped byte of `ciphertext` / `tag` / `nonce`, or different `aad`, raises `CXER3704`; wrong-length nonce/tag raises `CXER3707`.
- **Ed25519 RFC 8032 vectors** — `ed25519-sign` reproduces §7.1; flipped-byte signature raises `CXER3705`.
- **Ed25519 keypair round-trip** — `ed25519-verify(kp.public, msg, ed25519-sign(kp.private, msg))` is `true`.
- **X25519 RFC 7748 vectors** — `x25519-shared-secret` reproduces §5.2 / §6.1; Diffie-Hellman agreement holds across two fresh keypairs.
- **Argon2id PHC round-trip** — `password-verify(pw, password-hash(pw, cost))` returns `true`; wrong password raises `CXER3706`; output parses as `$argon2id$v=19$m=...,t=...,p=...$<salt>$<hash>`; two calls produce different encoded strings.
- **`rsa-verify` (RFC 7518/8017)** — RS256/RS384/RS512 valid-signature vectors verify `true`; a flipped signature byte and a wrong key each raise `CXER3705`; an unsupported `hash` raises `CXER3700`.
- **`rsa-verify` PSS (RFC 8017 §8.1)** — an OpenSSL-produced PS256 signature verifies under `scheme: "pss"`; the SAME signature is REFUSED under the default `pkcs1-v1_5`, and an OpenSSL PKCS#1 signature is refused under `pss` — the scheme is a real discriminator in both directions, not a label (`crypto-093`, `crypto-094`). An unsupported `scheme` raises `CXER3700`.
- **`ecdsa-verify` (RFC 7518 §3.4)** — ES256 (P-256/SHA-256, 64-byte `r‖s`), ES384 (P-384/SHA-384, 96-byte) and ES512 (P-521/SHA-512, **132**-byte) vectors verify `true`; flipped-byte / wrong-key / off-curve-point each raise `CXER3705`; a DER-encoded signature does **not** verify; a signature of the wrong fixed width for its curve raises `CXER3705`.
- **`rsa-sign` / `ecdsa-sign` determinism** — signing the same message with the same key twice produces byte-identical signatures (PKCS#1 v1.5 by construction, PSS by the derived salt, ECDSA by RFC 6979). This is the property that lets the fixtures pin exact bytes at all.
- **RFC 6979 vectors** — `ecdsa-sign` reproduces the deterministic `(r, s)` of RFC 6979 §A.2.5 (P-256/SHA-256) byte-exact for both published messages, and derives the RFC's own public point from its private scalar. P-384/P-521 are cross-checked against OpenSSL instead of against an RFC vector: OpenSSL's ES384/ES512 signatures verify here, and the ladder lands on the public points OpenSSL derived from the same private scalars.
- **Sign → verify round-trip, every algorithm** — for each of RS256/RS384/RS512, PS256/PS384/PS512, ES256/ES384/ES512, EdDSA: `rsa-verify`/`ecdsa-verify`/`ed25519-verify` accepts what the matching sign verb produced, and rejects it after one flipped byte.
- **`private-key-from-pem`** — one RSA key in its PKCS#8 and PKCS#1 armors reads to one element whose `n` / `d` are OpenSSL's own output for that key; one P-256 key in PKCS#8 and SEC 1 reads to one element whose `x` / `y` / `d` are `openssl ec -text`'s, and an ES256 token it signs verifies under the public half; an encrypted key and a public-key block are each `CXER3700`.
- **RSA CRT equivalence** — an `[rsa-private-key …]` carrying `p`/`q`/`dp`/`dq`/`qi` and the same key with those members removed produce the identical signature; a private key whose members are mutually inconsistent raises `CXER3700`.
- **`jwt-verify` (hermetic, `now` pinned)** — RS256/PS256/ES256/ES384/ES512/EdDSA tokens verify to `[claims]`; `alg:"none"`, an `HS256` token, an `alg` outside `expected-alg`, a tampered signature, an expired `exp` (and within-`leeway` pass), a future `nbf`, a wrong `iss`/`aud`, a missing `kid`, and a key whose `kty` mismatches `alg` each raise the matching `CXER371x` code; a `require`d-claim-absent token raises `CXER3709`.
- **`jwt-sign` → `jwt-verify` round-trip** — a token signed for each supported `alg` verifies against the matching public JWK and yields the claims that went in; `alg: "none"` and `alg: "HS256"` each raise `CXER3713` at SIGN time, not just at verify; a key inconsistent with `alg` raises `CXER3719`.
- **`jwt-sign` is a client assertion, not a session** — a `private_key_jwt` shaped claim-set (`iss` = `sub` = client-id, `aud` = token endpoint, `jti`, `exp`) signs and verifies; `jwt-sign` reads no clock, so the fixture pins the exact compact serialization.
- **`xml-sign` (§3.11, RULED: 1394-b)** — a signed `AuthnRequest` is pinned **byte-exact** against an oracle minted outside this tree before the signer existed (`xmllint --exc-c14n` for both canonicalizations, `openssl dgst -sha256` for the digest and `-sign` for the signature), and the OpenSSL-minted `SignatureValue` is pinned verbatim beside it. The other direction: `cx-stdlib/saml`'s verify core accepts what this signer produced, and a document tampered with after signing is `CXER5403`. Also pinned: the ECDSA arm round-trips and names `ecdsa-sha256`; both families are deterministic (two signatures over identical inputs are the same octets); `key-info` three ways; an element that is **not** the document element; an `InclusiveNamespaces` `PrefixList` honored by both sides (a verifier that ignored it would compute a different digest and refuse, so acceptance is the proof); and the refusals — an `id` naming no element and an `id` naming two, a key that is neither RSA nor ECDSA, `digest: "sha1"`, `:x509` with no certificate, a document that is not well formed, and an `after` no child carries.
  ECDSA is **not** minted by OpenSSL — OpenSSL draws a random `k` and this module derives it by RFC 6979 — so its arm is graded by verification in both directions instead: `saml:verify` accepts it in the corpus, and `openssl dgst -sha256 -verify` accepts it in `vcx/code/stdlib_crypto_xmlsign_test.v`, which is also where an OpenSSL-minted RSA signature is checked against this module's own.
- **`jwks-parse`** — a mixed RSA/EC/OKP JWKS parses to `[jwks]`; `jwk-by-kid` selects by `kid` (absence on no match); an inconsistent `alg`/`kty` raises `CXER3717`.

## §7. Capabilities

Effectful functions in `cx-stdlib/crypto` run under deny-by-default capabilities ([`spec/03-approved/core/security.md`](../core/security.md) §2): the effect point checks the active set and raises `cx-err:CXER0271` (E_CAP_DENIED, naming the missing capability and resource) when the grant is absent. Pure functions (in-memory transforms, parsing, formatting) require no capability.

The `random` capability is required wherever the function sources fresh OS entropy — the four `impure` surfaces: `password-hash` generates a random salt, `aead-encrypt` generates a nonce when one is not supplied by the caller, and `ed25519-keypair` / `x25519-keypair` sample fresh private-key material. Key generation is entropy consumption and is therefore capability-gated under deny-by-default — a trusted runtime never lets unprivileged code mint keys. All keyed primitives that operate purely over caller-provided material — HMAC, HKDF, keyed-BLAKE3, `constant-time-verify`, and the keyed signing/verification primitives — are pure and require no capability.

| Capability | Functions |
|---|---|
| `random` | `password-hash` (salt generation), `aead-encrypt` (nonce generation when internally generated), `cbc-encrypt` (IV generation), `rsa-encrypt` (OAEP seed / v1.5 padding), `ed25519-keypair` (private-key generation), `x25519-keypair` (private-key generation) |
| `net` | `jwks-fetch` (GET the JWKS document over `cx-platform/http`; the URI host:port is the gated resource — `CXER0271` on denial). Introduces no new capability; the same `net` grant http uses. |
| (none) | HMAC, HKDF, keyed-BLAKE3, `constant-time-verify`, all keyed primitives over caller-provided material, and the **pure** JWT surface (`jwt-verify`, `jwks-parse`, `claim`, `jwk-by-kid`, `rsa-verify`, `ecdsa-verify`, `certificate-key`, `certificate-validity`), plus `cbc-decrypt`, `rsa-decrypt` and `xml-sign` (§3.11 — it reads no clock and draws no entropy: PKCS#1 v1.5 is deterministic and ECDSA's `k` is RFC 6979) |

## §8. Cross-references

- [`spec/03-approved/stdlib/hash.md`](hash.md) — content-fingerprinting sibling; D1 boundary rule lives there as well.
- [`spec/03-approved/stdlib/random.md`](random.md) — the crypto-random source (`[$random:crypto-bytes]`) consumed by the four `impure` surfaces.
- [`spec/03-approved/stdlib/bytes.md`](bytes.md) — hex / base64-url encoding for key and MAC transport.
- [`spec/03-approved/stdlib/saml.md`](saml.md) — the verify core whose XML reader and exclusive canonicalizer `xml-sign` (§3.11) calls, and whose emitters call `xml-sign`. XML Signature Syntax and Processing 1.1 (RFC 3275), Exclusive XML Canonicalization 1.0, RFC 4050 (ECDSA in XML-DSig), RFC 6979 (deterministic ECDSA).
- Algorithm support is implementation-internal; see §2 above for the supported primitive set. Bindings do not probe for individual crypto primitives via `cx_features` capability bits.
- RFC 2104 (HMAC), RFC 4231 (HMAC test vectors), RFC 5869 (HKDF), RFC 7748 (X25519), RFC 8032 (Ed25519), RFC 9106 (Argon2).
- JWT/JWKS (§3.10): RFC 7515 (JWS), RFC 7517 (JWK/JWKS), RFC 7518 (JWA — §3.3 RSA, §3.4 ECDSA), RFC 7519 (JWT), RFC 8017 (RSA PKCS#1), RFC 8037 (EdDSA JOSE), FIPS 186 / SEC1 (ECDSA), RFC 5280 (X.509 / SubjectPublicKeyInfo — `certificate-key`, RULED: 1287-Q1). JWKS fetch transport: [`cx-platform/http`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md); JSON parse: [`cx-stdlib/json`](json.md). The consumer mapping verified claims → a session principal is `cx-platform/session` (XAP).
