# `cx-platform/did-web` — resolving a `did:web`

```cx
[module-meta name=did-web ring=2 tier=D status=current
  [standard ref='W3C did:web Method Specification' title='did:web']]
```

**Status:** Current (RULED: RS-14, [`ledger/rulings_2026_09_22_repo_split_followups.md`](../../../ledger/rulings_2026_09_22_repo_split_followups.md)). Tier D — trust.

Normative reference for the `cx-platform/did-web` module: the ONE DID verb that
dials. Every other method `cx-stdlib/did` supports is self-describing and
resolves from the identifier itself, which is why that module is Ring 1; a
`did:web` is org/domain-anchored and its document has to be FETCHED, so the
verb is a socket and belongs above the rings by the membership test
([`cx_partition.md`](../core/cx_partition.md) §10). Splitting it out is what
keeps a Ring-1 module from carrying a verb that resolves only when the platform
module happens to be linked — the `io:watch` misfiling RS-5 corrected.

---

## §1. Scope

One verb. This module resolves a `did:web` and nothing else: a `did:key` or
`did:peer` presented here is refused with `CXER-DID-MALFORMED` naming
`[$did:resolve]`, so the two modules never both answer for one input.
Everything about what a DID IS, what a DID Document looks like and how
proof-of-control is verified is [`did.md`](../stdlib/did.md)'s, unchanged.

## §2. Surface

The body bottoms out in the `did-web-resolve` native primitive (see
`vcx/platform/stdlib_did_web.v`).

```cx
[?lib 'cx-platform/did-web']

# Fetch and validate the DID Document of a did:web. Net-gated on the domain.
[?def resolve scope=public impure [returns element] ($did::string $opts::map {})
  [$did-web-resolve $did $opts]]
```

The answer is the same `[did-document …]` shape [`did.md`](../stdlib/did.md) §4
states, carrying `resolved-via=web`, the validated `[id …]` and the parsed
`[source …]` document a caller reads verification methods from.

## §3. Resolution

`resolve` of a `did:web` maps the identifier to a URL and GETs it over [`cx-platform/http`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md):

| DID | URL |
|---|---|
| `did:web:example.com` | `https://example.com/.well-known/did.json` |
| `did:web:example.com:agents:radar` | `https://example.com/agents/radar/did.json` |

- **TLS required**; net capability is gated on the domain (the existing `net`/`http` capability surface — §4.5 SSRF guard applies).
- `opts` may carry `timeout`, `http-client`, and a `trust-domains` allow-list (the [§22.10](../xap/xap.md) honor-list of domains a tenant accepts), and no other key: an unknown key refuses `CXER0100` by name (an options map's key set is closed). `trust-domains` is a sequence of domain strings, compared case-insensitively with the DID's authority (host, and `:port` when the DID percent-encodes one); it is checked **before any fetch**, and a DID outside it refuses `CXER-DID-RESOLVE-FAILED` naming the domain — an untrusted domain is never dialled. `http-client` is a map of the http client's own request options, forwarded verbatim (its closed key set applies); `timeout` is forwarded as the request's `timeout` and wins over one inside `http-client` (RULED: STREAM-1; cases did-web-004, -005, -006; cx-platform-identity#2).
- The fetched document MUST declare `id == <the DID>` or resolution fails (`CXER-DID-DOC-MISMATCH`).
- Failing to REACH the document is a different failure and carries a different
  code (#740): a non-2xx status or no response is `CXER-DID-RESOLVE-FAILED`,
  and a fetch that fails with its own typed err — a denied `net` capability
  (`CXER0271`), a transport error — propagates that err unchanged, because it
  already names the thing to fix. `CXER-DID-DOC-MISMATCH` is reserved for a
  document that WAS fetched and disagrees with its own DID.
- **Caching (resolve-once, verify-many):** a resolver MAY TTL-cache a resolved
  `did:web` document (keyed by DID), so repeated `verify-control` / key lookups
  for the same DID need not re-fetch within the TTL. The cache is an
  availability/latency optimization only — it never changes the trust decision
  (the cached verification key is still checked against a fresh challenge), and
  a short TTL bounds staleness given `did:web` has no revocation ledger
  (*authority* revocation is expressed via short-lived credentials, not
  document edits; *identity* lifecycle — routine key rotation via overlap
  documents, deactivation via tombstone — does edit the document and acts
  forward-only, N-IDENT-3; [identity model](../xap/xap_identity_model.md)
  §6.3–§6.5). The
  TTL is implementation-configured; `did:key` is offline and never cached. The
  store service tier uses such a cache (shared with its OIDC JWKS cache).

## §4. Purity & effects

| Function | Purity | Effect |
|---|---|---|
| `resolve` | **impure** | net (an HTTPS GET of the `did.json`, capability-gated on the domain) |

This module is the whole of `did`'s network surface. A program that never
imports it never reaches a socket through a DID.

## §5. Errors

| Code | When |
|---|---|
| `CXER-DID-MALFORMED` | the argument is not a DID at all, or is a DID of another method — the message names `[$did:resolve]` for the self-describing methods |
| `CXER-DID-DOC-MISMATCH` | the resolved document `id` ≠ the requested DID — the document WAS fetched and is wrong about itself |
| `CXER-DID-RESOLVE-FAILED` | the document could not be fetched at all: a non-2xx status, or no response |
| (propagated) | a fetch that fails with its own typed err — a denied `net` capability (`CXER0271`), a transport error — propagates THAT err unchanged, since it already names what to fix (#740) |

The codes are `did`'s own band: this module answers for one method of the same
surface, so it does not mint a second vocabulary for the same failures.
[`did.md`](../stdlib/did.md) §8 carries the rest of the table, including
`CXER-DID-WEB-ELSEWHERE` — the refusal `[$did:resolve]` gives a `did:web`,
which names this module.

## §6. Cross-references

- [did.md](../stdlib/did.md) — the Ring-1 module: what a DID is, the document shape, proof-of-control.
- [http.md](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) — the client this resolver GETs through, and the capability that gates it.
- [xap_identity_model.md](../xap/xap_identity_model.md) §6.3–§6.5 — key rotation and deactivation, which are document edits and act forward-only.
- Issue #26 (foundational `did` + `vc` libraries); #740 (the reach-vs-wrong split these codes carry).

## §7. Integration map — what `did-web` owes each module, and what it refuses

[`composition.md`](composition.md) §2 states no seam for this module; a seam is
added there first.
