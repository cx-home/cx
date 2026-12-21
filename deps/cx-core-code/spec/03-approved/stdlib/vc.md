# `cx-stdlib/vc` — verifiable credentials

```cx
[module-meta name=vc ring=1 tier=D status=current
  [standard ref='W3C VC Data Model 2.0' title='Verifiable Credentials']]
```

**Status:** Current (owner ruling 2026-07-12, #363 item 2(a) — graduated from Approved; same catalog-linkage lag as [`did`](did.md)). Tier D — trust. **Ring 1 since RULED: RS-14** ([`ledger/rulings_2026_09_22_repo_split_followups.md`](../../../ledger/rulings_2026_09_22_repo_split_followups.md)): issuing, verifying and presenting a credential is signature arithmetic that holds offline; recording a revocation is a journal append and is [`vc-revocation.md`](https://github.com/cx-home/cx-platform-identity/blob/main/spec/03-approved/platform/vc-revocation.md).

Normative reference for the `cx-stdlib/vc` module: **issue, verify and present verifiable credentials**. Per [xap.md](https://github.com/cx-home/cx-platform-xap/blob/main/spec/03-approved/xap/xap.md) **R9**, a verifiable credential **is** a *portable, signed, attenuating [§22.2](https://github.com/cx-home/cx-platform-xap/blob/main/spec/03-approved/xap/xap.md) delegation* — the decentralized way to carry authority between DIDs without a shared central IdP. `vc` is the authority-carrying counterpart to [`did`](did.md) (identity).

---

## §1. Scope & role

The trust split:

| Concern | Module | Object |
|---|---|---|
| **who** you are | [`did`](did.md) | a DID (a principal, §22.1) |
| **what** you may do | **`vc`** | a signed delegation a DID issues to a DID |
| **enforcement** | [`authz`](authz.md) | the one PEP (§22.3) — **unchanged** |

A VC is **not a new trust primitive** (R9). The authority it carries is exactly a [§22.2](https://github.com/cx-home/cx-platform-xap/blob/main/spec/03-approved/xap/xap.md) `[delegation …]`: scoped, **attenuating** (cannot grant more than the issuer holds), time-bounded, revocable, tracing to a principal (N-TRUST-1). The VC is the *transport* — a signed, portable envelope that lets a delegation cross a trust domain and be verified offline against the issuer's DID, with no callback to the issuer.

> **Terminology — "capability" vs "feature".** In this doc (and the trust model generally) a **capability** is the §22.2 security primitive: a *granted right* to emit certain intents / read certain slices. A VC's `[delegation]` grants capabilities in exactly this sense. This is **distinct** from a **feature** — the composition *unit* a XAP is built from (the word that superseded "capability" as the unit term). A capability is a right; a feature is a unit. The two never mean the same thing here.

## §2. Credential shape

```cx
[vc id="urn:uuid:…"
  [issuer "did:key:z6Mk…"]              # the DID that signed this credential
  [subject "did:key:z6Mk…"]            # the DID the credential is about (the holder)
  [issued-at 2026-06-16T12:00:00Z]
  [expires   2026-06-16T13:00:00Z]
  [claim
    [delegation d-recon-77             # the §22.2 authority being conveyed
      [tenant acme]
      [from [principal "did:key:z6Mk…issuer"]] [to [principal "did:key:z6Mk…subject"]]
      [capabilities [refund-duplicate]]
      [over /orders] [attenuates d-dana-ops] [revocable true]]]
  [proof type=Ed25519Signature2020
    [verification-method "did:key:z6Mk…issuer#z6Mk…issuer"]
    [signature "z<base58btc>"]]]        # Ed25519 sig over the canonical credential-sans-proof
```

The `claim` carries a verbatim §22.2 `[delegation …]`. `from`/`to` principals are DIDs; the PEP consumes the delegation inside a *verified* VC identically to a locally-issued one — so DID/VC changes the *authority basis transport*, not the enforcement (R9).

## §3. Surface

```cx
[?lib 'cx-stdlib/vc']

# ── issue ──────────────────────────────────────────────────────────────────
# Sign a credential conveying `claim` (a §22.2 [delegation …]) from `issuer-did`
# to `subject-did`. The issuer's 32-byte Ed25519 seed signs the canonical
# credential-sans-proof. Deterministic given inputs ⇒ pure.
[?def issue   scope=public pure   [returns element]
  ($issuer-did::string $issuer-key::bytes $subject-did::string $claim::element $opts::map {})
  [$vc-issue $issuer-did $issuer-key $subject-did $claim $opts]]

# ── verify ─────────────────────────────────────────────────────────────────
# Verify signature + validity window + non-revocation. Returns a
# [vc-verification status=… …] report (never throws on an invalid VC).
#   status ∈ valid | bad-signature | expired | not-yet-valid | revoked |
#            malformed | unsupported-suite
# `now` anchors the validity-window check. `opts.revoked` is the set of revoked
# VC ids (a fold of revoke events — §5); offline-clean for a did:key issuer.
[?def verify  scope=public pure   [returns element] ($vc::element $now::datetime $opts::map {})
  [$vc-verify $vc $now $opts]]

# valid — convenience boolean over verify.
#
# Spelled `valid`, NOT `valid?`: the lexicon does not admit `?` inside an
# identifier, so a `?`-suffixed name has no qualified call form at all
# ([$vc:valid? …] is a parse error) and the surface would exist only in
# this document (RULED: 739-1a).
[?def valid   scope=public pure   [returns bool]    ($vc::element $now::datetime $opts::map {})
  [$vc-valid $vc $now $opts]]

# ── present ────────────────────────────────────────────────────────────────
# Package a VC for transport to a verifier, optionally binding it to a holder
# proof over a verifier-supplied challenge (proof-of-possession). v1 returns a
# [vp …] wrapper; without a holder key it is a passthrough envelope.
[?def present scope=public pure   [returns element] ($vc::element $opts::map {})
  [$vc-present $vc $opts]]

# revoke / revoked-set are NOT here: a revocation is an append to a journal
# and a fold over one, which is cx-platform/vc-revocation (RULED: RS-14).
# `verify` is TOLD the revoked set through opts.revoked — it never asks.
```

The options key set is closed: `issue` takes `id`, `issued-at`, `expires`; `verify` and `valid` take `revoked`; `present` takes no key in v1 (its holder binding is not built, and a key handed to it would be dropped silently). Any other key is refused by name with `cx-err:CXER0100` (README §4.1; cx-private#1812, case `vc-020`; RULED: GAPS-1).

## §4. Canonicalization & proof

The signed bytes are `render_canonical(credential-without-the-proof-child)` (the lossless, deterministic CX canonical form — [core/canonical.md](https://github.com/cx-home/cx-core-data/blob/main/spec/03-approved/core/canonical.md)). `issue` removes any existing `proof`, canonicalizes, signs with `[$crypto:ed25519-sign]`, and attaches the `[proof …]` with the signature base58btc-encoded (`z`-multibase). `verify` reconstructs the identical bytes (strip `proof`, canonicalize), recovers the issuer's Ed25519 key from `verification-method`/`issuer` via [`did`](did.md) (`key-of` for did:key; `resolve` for did:web), and checks the signature with `[$crypto:ed25519-verify]`. Proof type: `Ed25519Signature2020`.

**Suite enforcement (crypto-agility, stream 19 L36 / #702):** `verify` READS
`proof type=` and gates it against the signature-suite registry
([hash.md](hash.md) registry doctrine) **before touching any signature
byte**. An unknown, reserved-unimplemented, or **absent** suite tag is
`status=unsupported-suite` — never a default-suite attempt: a stripped tag
over a still-valid signature is the downgrade attack the gate exists to
detect (the signature covers the proof-stripped preimage, so tag removal
does not invalidate it). The W3C `Ed25519Signature2020` / `ed25519-2020`
spellings map to the registry key `ed25519`; no other spelling is aliased.

## §5. Revocation (decision #3) — the fold is elsewhere

A VC is offline-verifiable, so revoking a *still-unexpired* VC is the
cert-revocation problem. The model is unchanged and its two halves now sit on
either side of the ring line (RULED: RS-14):

- **recording** a revocation appends a `[revoke vc-id=… at=…]` **event** to a
  journal — revocation is *data in the log*, not mutable state. That is an
  effect that outlives the process and is seen by a second party, so it is
  [`vc-revocation.md`](https://github.com/cx-home/cx-platform-identity/blob/main/spec/03-approved/platform/vc-revocation.md): `revoke` and
  `revoked-set`, above the rings.
- **enforcing** it is this module's, and takes the fold as DATA: `verify`
  rejects any VC whose id is in `opts.revoked` (status `revoked`). Nothing here
  reaches a journal, which is why the whole module is Ring 1 and why an
  air-gapped verifier works exactly as a connected one does — it is told what is
  revoked rather than asking.

The (3a) / (3b) staging, and what fleet-wide propagation costs, are stated in
[`vc-revocation.md`](https://github.com/cx-home/cx-platform-identity/blob/main/spec/03-approved/platform/vc-revocation.md) §3.

## §6. Trust integration (R9)

- VC ⇄ §22.2 delegation: the `claim` is a verbatim `[delegation …]`; **attenuation is preserved** — a holder re-issuing (chained VC, `attenuates`) cannot widen capabilities.
- The **PEP is unchanged** (§22.3): on an incoming intent, the bus consumes the delegation from a *verified, unrevoked, unexpired* VC exactly as a local grant; authority still traces to a principal (N-TRUST-1).
- **did:web issuer** ⇒ the caller resolves first, through [`did-web.md`](https://github.com/cx-home/cx-platform-identity/blob/main/spec/03-approved/platform/did-web.md) (net); **did:key issuer** ⇒ fully offline (the marine/at-sea path). `verify` itself never dials in either case.

## §7. Purity & effects

| Function | Purity | Effect |
|---|---|---|
| `issue`, `verify`, `valid`, `present` | **pure** | none (Ed25519 sign/verify are deterministic; did:key resolution is offline). A did:web *issuer* requires the caller to resolve first, through [`did-web.md`](https://github.com/cx-home/cx-platform-identity/blob/main/spec/03-approved/platform/did-web.md). |

The module has no impure verb at all: `revoke` / `revoked-set` are
[`vc-revocation.md`](https://github.com/cx-home/cx-platform-identity/blob/main/spec/03-approved/platform/vc-revocation.md)'s.

## §8. Errors / statuses

`verify` returns a status rather than throwing: `valid` · `bad-signature` · `expired` · `not-yet-valid` · `revoked` · `malformed`. `issue` errors: `CXER-VC-KEY-INVALID` (seed not 32 bytes), `CXER-VC-CLAIM-INVALID` (claim is not a `[delegation …]`).

**Valid-time note (stream 8, bitemporal.md L115).** `issued-at`/`expires` — and
the `expired`/`not-yet-valid` statuses they drive — are a **valid-time window**:
a per-module instance of the reserved half-open vocabulary
([`journal.md`](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md) §2.9). The spellings predate the vocabulary and
keep their shipped names; the semantics (from-inclusive, to-exclusive validity
against a decision instant) are the same concept.

## §9. Cross-references

- [xap.md](https://github.com/cx-home/cx-platform-xap/blob/main/spec/03-approved/xap/xap.md) §22.2 (delegation), §22.3 (PEP), §28.2 R9, §28.3 D5.
- [did.md](did.md) — the issuer/subject identifiers + key recovery.
- [stdlib/crypto.md](crypto.md) — Ed25519 sign/verify.
- [platform/journal.md](https://github.com/cx-home/cx-platform-store/blob/main/spec/03-approved/platform/journal.md) — the revoke-event log.
- [platform/authz.md](authz.md) — the PEP that consumes the delegation.
- **Erasure legal holds (stream 20, #692):** the journal's `[legal-hold]`
  claim (journal.md §2.11; a detached-Ed25519-signed Lane-2 claim value on
  the reserved `cx:legal-hold` stream) proves possession of its `key=` by
  signature over the claim's strict canonical text sans `[sig]` — binding
  that key to the named `[signer]` identity is THIS spec's domain, exactly
  the §4 recovery model (did:key `key-of` / did:web `resolve`): a hold
  whose signer the deployment cannot bind through the credential model
  carries no more authority than its raw key possession, and the
  `erase-subject` precondition treats it accordingly.
- Issue #26 (foundational did + vc); #31 (XSP / revocation propagation transport).

## §10. Integration map — what `vc` owes each module, and what it refuses

[`composition.md`](https://github.com/cx-home/cx-platform-xap/blob/main/spec/03-approved/platform/composition.md) §2 states no seam for this module; a seam is
added there first.
