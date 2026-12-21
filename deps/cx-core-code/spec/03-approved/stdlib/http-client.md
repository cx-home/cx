# `cx-stdlib/http-client` — the HTTP/1.1 client and message codec (Ring 1)

```cx
[module-meta name=http-client ring=1 tier=B status=current
  [standard ref='RFC 9110' title='HTTP Semantics']
  [standard ref='RFC 9112' title='HTTP/1.1']
  [standard ref='WHATWG HTML §9.2' title='Server-Sent Events']]
```

**Status:** Current — created under RULED: 1427-e
(`ledger/rulings_2026_09_12_ring_legible_tree_1427.md`, the #1427 ring-legible
tree). The surface is not new: every verb below shipped as part of the
combined `http` module and moved here unchanged.

Catalog and surface page for the **Ring-1 half of HTTP**. The per-verb
normative text is [`../platform/http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) — one wire, one
specification — and the sections of it that are normative for this module are
named in §2.

---

## §1. Why this module exists

`http` **serves**, so by the membership test
([`../core/cx_partition.md`](https://github.com/cx-home/cx-decisions/blob/main/spec/03-approved/core/cx_partition.md) §10) the module lives in
the platform group. Its client verbs and its message codec do not serve: they are the half
the `embed` profile packs on its own (`-d cx_no_pack_http_client`), the half
`cx-stdlib/saml`'s metadata fetch composes, and the half a program that only
**calls** an endpoint needs. 1427-e's rule — *a module lives in the ring of its
highest verb, and a pure half a Ring-1 consumer needs becomes its own Ring-1
module* — makes that half a module, so that a Ring-1 program never has to
import a serving namespace to parse a response.

The split is a **name**, not a change of behavior. The verbs, their arities,
their natives (`vcx/code/stdlib_http_notd_cx_no_pack_http_client.v`), their
error codes and their bytes on the wire are what they were; `[?def]`s moved
between two files of one source.

A program whose import line named the combined module and called only client
verbs reads, after `cx --migrate-namespace registry/modules.cxd`,

```cx
[?lib 'cx-stdlib/http-client' as=http]
[$http:get 'http://example.com/']
```

— the migration **inserts the alias**, so every call site stays
byte-identical: a module's NAME is its call-site prefix and its PATH is not.
(This page spells no pre-cutover import, deliberately: the migration tool
rewrites that token wherever it appears, including inside a document that only
meant to quote it, so the tree stays a fixed point of its own cutover.)

A program that uses **both** halves imports both, the client one aliased:

```cx
[?lib 'cx-platform/http']
[?lib 'cx-stdlib/http-client' as=http-client]
```

`cx-platform/http` re-exports nothing from this module — a handler reads a
request and builds a response through `http-client`.

## §2. Normative text

This module's semantics are the corresponding sections of
[`../platform/http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md), which remain normative verbatim
for the verbs listed in §3:

| Concern | Normative section |
|---|---|
| Handles, ownership, concurrency | §2.1 |
| `[request]` / `[response]` schema | §2.2 |
| http moves octets; the body-kind rule | §2.3 |
| A non-2xx status is a VALUE, not a fault | §2.4 |
| Absence vs present-empty | §2.5 |
| Client scheme dispatch over `net` | §2.6 |
| Client construction | §3.1 |
| One-shot verbs | §3.2 |
| Connection reuse | §3.3 |
| Message introspection (pure) | §3.4 |
| SSE — the CLIENT read side | §3.6 (`sse-connect`, `sse-events`, `source-open`, `last-event-id`); `sse-state` and the frame rules of a drained receive are this module's §3.5 |
| Deny-by-default, bodies bounded, redirects, content decoding, timeouts, header hygiene, TLS/ALPN, handle quotas | §4.1–§4.8 |
| Capability integration | §5 |
| Error codes | §8 |

The two halves are one wire and share **one error band**,
`CXER4525–CXER4543` (`E_HTTP_*`), allocated to and owned by the http spec
(governance §9.6). This module introduces **no capability of its own**: every
network effect point is gated on `net`, and under the deny-by-default empty
set raises `cx-err:CXER0271`.

A response body shorter than its declared framing — fewer bytes than its
`Content-Length`, a chunked body with no terminating zero-size chunk, or a
`Content-Length` that is not a number — is `cx-err:CXER4536`
(`E_HTTP_PROTOCOL`), never a `[response]`; a body with no framing ends at EOF
(cx-core-code#331).

## §3. Function surface

Twenty-four public verbs, all of them previously the combined `http` module's.
Purity and arity are unchanged; see §2 for each one's normative text.

### §3.1. Client construction (pure at construction)

| Fn | Signature | Returns | Purity |
|---|---|---|---|
| `client` | `($opts::map {})` | `element` | impure |
| `close` | `($handle::element)` | `null` | impure |

`close` is idempotent and accepts any http handle — a client, and (for a
program that holds one) a server or an exchange, since the underlying
primitive is one.

### §3.2. One-shot verbs (URL-first; trailing `$opts::map {}` defaulted)

| Fn | Signature | Returns | Purity |
|---|---|---|---|
| `get` | `($url::string $opts::map {})` | `element` | impure |
| `post` | `($url::string $body $opts::map {})` | `element` | impure |
| `put` | `($url::string $body $opts::map {})` | `element` | impure |
| `del` | `($url::string $opts::map {})` | `element` | impure |
| `patch` | `($url::string $body $opts::map {})` | `element` | impure |
| `head` | `($url::string $opts::map {})` | `element` | impure |
| `options` | `($url::string $opts::map {})` | `element` | impure |
| `request` | `($method::string $url::string $opts::map {})` | `element` | impure |

The options key set is closed: a key not in `http.md`'s table for the verb —
§3.1's for `client`; §3.1's plus `content-type`, `query` and the top-level
`verify`/`ca` TLS shorthand for the one-shot verbs, plus `body` for `request`;
§3.6's for `sse-connect` and §3.7's for `ws-connect`, each plus the parent
client keys; `subprotocols` for `ws-handshake` and `subprotocols`/`extensions`
for `ws-confirm` — is
refused by name with `cx-err:CXER0100` before the `net` guard (README §4.1;
cx-private#1812, case `http-107`; RULED: GAPS-1). The `headers` value is the
caller's own pass-through header map, so its keys stay open. The `tls` value is
net's `tls::map`, not the caller's map, so README §4.1 closes it to net.md
§3.6's keys (`verify`, `server-name`, `ca`, `cert`, `key`,
`require-client-cert`, `alpn`, `alpn-required`, `min-version`, `pin`): a
misspelled key such as `pins:` would otherwise turn pinning off in silence.
`proxy` is the proxy URL as a string, or `null`; any other value would read as
"no proxy" and dial the target direct. Each is refused by name with
`cx-err:CXER0100` before the `net` guard (STREAM-1, cx-private#1826; cases
`http-108-1826-tls-unknown-key-refused`, `http-109-1826-proxy-not-a-string-refused`).

A response that is not complete when the connection is reset, or when a TLS
connection closes with no close_notify, is `cx-err:CXER4508`, never a
`response`; the request is not sent again (cx-core-code#332).

### §3.3. Connection reuse

| Fn | Signature | Returns | Purity |
|---|---|---|---|
| `send` | `($client::element $req::element)` | `element` | impure |

### §3.4. Message introspection — the CODEC (pure, capability-free)

| Fn | Signature | Returns | Purity |
|---|---|---|---|
| `status` | `($resp::element)` | `int` | pure |
| `ok` | `($resp::element)` | `bool` | pure |
| `header` | `($msg::element $name::string)` | `element` | pure |
| `headers` | `($msg::element)` | `[sequence element]` | pure |
| `headers-named` | `($msg::element $name::string)` | `[sequence element]` | pure |
| `has-body` | `($msg::element)` | `bool` | pure |
| `body-bytes` | `($msg::element)` | `bytes` | pure |
| `body-bytes-wire` | `($msg::element)` | `bytes` | pure |
| `body-text` | `($msg::element)` | `string` | pure |

These nine are the reason the module exists as a Ring-1 name: they operate on
a materialized, homoiconic `[request]` / `[response]` literal, produce real
output under the **empty** capability set, and are what a server handler in
`cx-platform/http` composes as well.

### §3.5. SSE — the client read side

| Fn | Signature | Returns | Purity |
|---|---|---|---|
| `sse-connect` | `($url::string $opts::map {})` | `element` | impure |
| `sse-events` | `($source::element)` | `[iterator element]` | impure |
| `source-open` | `($source::element)` | `bool` | pure |
| `last-event-id` | `($source::element)` | `element` | pure |
| `sse-state` | `($source::element)` | `element` | impure |

**Reading a source's live state (`sse-state`).** `[$http-client:sse-state $src]` answers
`[sse-state open=<bool> heartbeats=<n> last-event-id=<id>]` from the source's connection; the
`[sse-source]` element's own `open=` is fixed at connect. `open` is false once the peer closed the
stream and every buffered byte has been read, or when the handle is closed or unknown.
`heartbeats` counts the comment-only frames (`: …`) consumed since connect. `last-event-id` is the
id of the last event delivered, or the source's resume id before any, and is absent when there is
none. It needs no capability (it reads no wire), and it is impure (two reads may differ). After a
`[?receive from=$src max=N deadline=ms]` that answered no event, a reader tells three ends apart:
the stream closed cleanly (`open=false`), only heartbeats arrived (`heartbeats` moved), or nothing
arrived (`heartbeats` unmoved: a silent connection).

**A frame cut by a deadline or by the end of the stream.** A receive or a walk delivers an
`[event]` only for a frame that ended with its blank line. When the read deadline lapses inside a
frame, the lines read so far stay on the source and the next read finishes that frame; when the
stream ends inside a frame, the partial frame is discarded, as the event-stream format prescribes
for an incomplete event. Neither is ever delivered as a complete event.

**A head or a stream cut short.** A response head that ends before its blank line — the
connection closed or reset inside it — is `cx-err:CXER4526` from `sse-connect` and `ws-connect`,
never an `[sse-source]` or a connection. An event stream cut by a reset (or a TLS close with no
close_notify) with `reconnect: false` delivers the whole events read and then ends in an error
(`cx-err:CXER4508`), never in the clean end a closed stream gives (cx-core-code#333).

The server **push** side (`sse`, `send-event`, `sse-publish`, `heartbeat`,
`stream-open`) is `cx-platform/http`; the two sides share one `[event]`
framing codec, and that symmetry is pinned by `vcx/tests/http_sse_test.v`.

### §3.5a. WebSocket client — bounded receive and live state

The `ws-*` verbs are http.md §3.7's. This module adds, for a reader that drains a held-open
connection in batches (cx-home/cx-core-code#148, RULED: STREAM-1):

| Fn | Signature | Returns | Purity |
|---|---|---|---|
| `ws-state` | `($conn::element)` | `element` | impure |

**`[?receive from=$conn max=N deadline=ms]` over a `[ws-conn]`** answers up to N whole messages
(`[message opcode=…]`, as `ws-messages` yields them); `deadline` bounds the whole batch and expiry
answers what arrived. A frame is read only once it is whole, so a deadline that lapses inside a
frame, or inside a fragmented message, loses nothing: the next receive finishes it. Pings are
answered and pongs consumed; a Close ends the batch.

**`[$http-client:ws-state $conn]`** answers `[ws-state open=<bool> close=<code> heartbeats=<n>]` off
the live connection. `open` is false once the peer's Close arrived or the handle closed; `close`
is the peer's Close code (`1005` for a Close that carried none) and is absent before any;
`heartbeats` counts the pings and pongs consumed since connect. After a drain that answered no
message, a reader tells a Close (`open=false`, `close` the code to classify), a heartbeat-only
window (`heartbeats` moved) and a silent connection (unmoved) apart. It needs no capability.

## §4. Composition and layering

```
cx-platform/net (L4 sockets/TLS)
    ├── cx-stdlib/http-client (L7 client + message codec)   ← this module, Ring 1
    └── cx-platform/http      (L7 server + SSE push)          the platform group
```

A Ring-1 module may import this one; `ring-import-gate` enforces that no
Ring-1 code reaches `vcx/platform`, and the client natives are in `vcx/code`
where that rule expects them.

## §5. Profiles

`http-client` is a **pack**: `-d cx_no_pack_http_client` builds a binary
without it, and `vcx/tests/runners/profile_gate/profile_gate.v` probes that its
module surface is then absent rather than capability-denied. The `embed`
profile excludes it; the `cli` profile ships it.

## §6. Conformance fixtures

[`../../../conformance/stdlib/http-client.cxd`](../../../conformance/stdlib/http-client.cxd)
— the 49 cases that were `conformance/platform/http.cxd`'s `ring=1`-tagged
cases before 1427-e. They **moved**, and their ids are still `http-0NN`, so
every citation of them in [`../platform/http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) §10 and
in `conformance/stdlib/SPEC-FINDINGS.md` still resolves: an id is a name, not a
location. The suite header is `ring=1`, which is also what its directory says
(RULED: 1427-c).

## §7. Cross-references

- [`../platform/http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) — the normative HTTP text, both halves.
- [`../platform/net.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/net.md) — the L4 transport underneath.
- [`README.md`](README.md) — the Ring-1 catalog.
- [`../platform/README.md`](https://github.com/cx-home/cx-platform-xap/blob/main/spec/03-approved/platform/README.md) — the platform-group catalog.
- [`../core/cx_partition.md`](https://github.com/cx-home/cx-decisions/blob/main/spec/03-approved/core/cx_partition.md) §10 — the membership test that put this half in Ring 1.
