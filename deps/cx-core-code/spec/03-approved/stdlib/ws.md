# `cx-stdlib/ws` — the WebSocket frame codec: one self-delimiting frame, its masking transform, and the message a sequence of frames makes

```cx
[module-meta name=ws ring=1 tier=A status=current
  [standard ref='RFC 6455' title='The WebSocket Protocol — the frame layout of §5.2, the masking rule of §5.1 and §5.3, the fragmentation rules of §5.4, the control frames of §5.5, the close codes of §7.4.1 and the handshake key derivation of §1.3 and §4.2.2']
  [standard ref='RFC 3629' title='UTF-8, a transformation format of ISO 10646 — the validity a TEXT message is held to and a BINARY one is not']
  [standard ref='RFC 3174' title='US Secure Hash Algorithm 1 (SHA1) — reached through cx-stdlib/crypto §3.8, never reimplemented here']
  [standard ref='RFC 4648' title='The Base16, Base32 and Base64 Data Encodings — reached through cx-stdlib/bytes, never reimplemented here']]
```

**Status:** New. Authored 2026-09-15 for **#1086** under **RULED: INT-17**
(`ledger/rulings_2026_09_15_default_in_campaign_int17.md`, the decision that puts
#1086 in this release) and **INT-19**
(`ledger/rulings_2026_09_15_websocket_stream_placement_int19.md`, the placement
this document sits at). **1430-e**
(`ledger/rulings_2026_09_14_connector_catalog_1430e.md`) is the release line the
consumer sits in. Every decision was recorded before this document existed.

The corpus was written **before the implementation** — `conformance/stdlib/ws.cxd`
was red by construction while §1–§11 were the only thing that fixed a
value (§7). The module row in `conformance/gates.cxd` is `enforced` and this page's
`status` is `current` since the commit that landed `stdlib/ws.cx`
+ `vcx/code/stdlib_ws.v` — the `audit` precedent of #1422, the `connector`
precedent of #1430, the `sync` precedent of #1434, the `graphql` precedent of
#1429 and the `soap` precedent of #1456.

**Placement, stated before the spec rather than discovered after it (OL-15,
RULED: INT-19).** Ring **1** — every def is pure, the module opens nothing, holds
no handle and reads no clock. Namespace `cx-stdlib/ws`, spec
`spec/03-approved/stdlib/ws.md`, corpus `conformance/stdlib/ws.cxd` (`ring=1`),
source `stdlib/ws.cx`, code `vcx/code/stdlib_ws.v`, band `CXER6900–6999`. That
placement is not prose here: it is this module's row in `registry/modules.cxd`,
`status=current` since the code landed, and it is the row INT-19's placement table
decided.

---

## §1. Scope

This module is a **codec**. Octets and values in, octets and values out: it
encodes one RFC 6455 frame, decodes one back together with the octet count it
consumed, decodes a buffer into the frames it carries and the remainder it does
not, applies the masking transform, splits a message into a fragment sequence at
a bound and assembles a sequence back into a message, builds and reads the three
control frames, reads a close frame into its code and its reason, answers a text
message's payload as a string exactly when it is valid UTF-8, and derives the
handshake's `Sec-WebSocket-Accept` from the client's key. It is **PURE** and Ring
1 — no socket, no clock, no capability, no handle.

**The frame is separated from its carriers on purpose**, and the precedent is
this tree's own: [`xap/xsp.md`](https://github.com/cx-home/cx-platform-xsp/blob/main/spec/03-approved/xap/xsp.md) §2 specifies a self-describing,
self-delimiting frame whose two length prefixes let the same frame ride a
byte-stream transport and a message-oriented one unchanged, and specifies it
apart from every carrier that moves it. RFC 6455's frame has the same property
and earns the same treatment: a codec that can be graded from a fixture is a
codec whose every decision is graded, and a decision that needs a live socket to
exercise is a decision nobody grades twice.

### §1.1. Boundaries — what this codec owns, and what it does not

| Owned here | Owned elsewhere |
|---|---|
| The frame: its header, its three length forms, its reserved bits and its opcode set (§2.1) | The connection: dialing, binding, TLS, keep-alive and the fd — [`net`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/net.md), reached through `http` |
| The masking transform and the role rule it enforces (§2.2) | The masking KEY's generation: a nonce is the caller's, and a pure module that minted one would not be pure (§3.1) |
| Fragmentation and assembly, and the bound each is held to (§2.4) | The delivery order: one connection delivers frames in order and that is the carrier's promise, not this module's |
| The three control frames and the close-code set (§2.5) | What a close code MEANS to a caller: the classification into a retry decision is the connector kit's (`connector.md` §3.15.3) |
| The UTF-8 rule a TEXT message is held to (§3.4) | Every other encoding: a BINARY payload is octets and this module reads nothing inside it |
| The `Sec-WebSocket-Accept` derivation (§3.5) | The handshake EXCHANGE — the GET, its four headers, the 101, the subprotocol negotiation, the redirect refusal: [`http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) §3.7 |
| The bounds every decode and every assembly is held to (§5) | The bounds a connection is held to — its duration, its byte budget, its reconnect count: the kit's (`connector.md` §3.15.7) |

**The line, stated once.** This module is the **frame**; `http.md` §3.7 is the
**upgrade and the connection**; `connector.md` §3.15 is the **walk, the
classification and the record**. Three documents, three rings, and no sentence
of one restated in another. A reader who wants to know how many octets follow a
header reads this page; a reader who wants to know whether a `1011` close is
retried reads §3.15.3; a reader who wants to know what `wss://` dials reads
§3.7.

**Why the accept derivation is here and not in `http.md` §3.7.** It is a pure
function of one string — RFC 6455 §4.2.2's concatenation, SHA-1 and base64 — and
`http` is a platform-group module whose every other pure decision is already factored
out this way (§3.4 of that page is its pure introspection half). Putting it here
keeps a digest computation out of a transport spec, lets the whole handshake
DECISION be graded from a fixture (`ws-070`, `http-090`), and follows exactly
the posture `soap.md` §1.1 takes toward `saml`'s canonicalizer: assemble over the
shipped core, implement none of it. `crypto` computes the SHA-1 and `bytes`
computes the base64; **this module is never a second digest and never a second
encoder.**

### §1.2. Invariants

- **W-1 — Purity.** Every def is pure. The same arguments answer the same value
  in every build, at every profile, at every instant. Nothing here reads a
  clock, a socket, an environment or a random source (`ws-072`).
- **W-2 — Symmetry.** What `encode` writes, `decode` reads back equal, plus a
  `consumed` attribute; what `fragment` splits, `assemble` joins. A codec whose
  two directions disagree is a codec whose peers disagree (`ws-020` … `ws-023`,
  `ws-042`).
- **W-3 — One encoding per frame.** The shortest length form that carries the
  payload is the only admitted one. Two encodings of one frame are two content
  addresses, two signatures and two dedup keys for one message (`ws-014`).
- **W-4 — The payload is always unmasked.** `decode` answers the unmasked
  octets and carries the key beside them; `encode` masks when a key is given. A
  caller that had to unmask is a caller that can forget to (`ws-022`).
- **W-5 — Refuse, never tolerate.** An unknown opcode, a set reserved bit, a
  non-minimal length, a fragmented control frame and a role violation are
  REFUSALS. A decoder that tolerated any of them would make the negotiation
  that governs it unenforceable — `xsp.md` §2's posture, for the same reason.
- **W-6 — The UTF-8 rule belongs to the MESSAGE.** A fragment of a text message
  may end mid-sequence and is not invalid; the assembled message is where
  validity is decided (`ws-061`, `ws-062`).
- **W-7 — Absence is not a value.** A close with no body says nothing about why,
  and the reading is `:absent`. `1005` is what an API reports for that and is
  refused on the wire (`ws-010`, `ws-054`).

### §1.3. Named landings — spec'd here, unbuilt elsewhere, each with its consumer

| Landing | Where it lands | Consumer |
|---|---|---|
| The upgrade exchange — client dial and server accept, `ws://`/`wss://`, the 101, the subprotocol negotiation, the redirect refusal | [`http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) §3.7, codes `CXER4552–4561` | `connector.md` §3.15, and any program dialing a feed |
| The `kind=stream` adapter — the resume-token walk, the close-code classification, the `[stream]` audit detail, the AsyncAPI ingest | [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) §3.15 | a connector feature declaring `kind=stream` |
| `crypto:sha1` over a byte string | ships (`crypto.md` §3.8) | §3.5's derivation |
| `bytes:to-base64` / `bytes:from-base64` | ships (`bytes.md`) | §3.5's derivation and its key check |

### §1.4. The consumers, and why this is a module and not code inside `http`

Three consumers exist the moment the code lands, and they do not share a ring:

1. **`http.md` §3.7's client half**, in the platform group, which frames what it sends and
   parses what it reads off a dialed connection.
2. **`http.md` §3.7's server half**, in the platform group, which does the same in the other
   direction and under the opposite masking obligation — the one place where a
   single shared implementation with a `from=` argument is demonstrably cheaper
   than two, because the two differ by exactly one comparison (`ws-002`,
   `ws-003`).
3. **`connector.md` §3.15**, in the platform group, which never touches a frame at all but whose
   corpus expectations are derived from what the frame admits.

A frame codec written **inside** `http` would be a pure decision surface living
in an impure module: every case grading it would need the `net` capability it
does not use, the `embed` profile would carry a WebSocket parser it cannot
reach, and the fourth consumer — a program that reads a captured stream from a
file — would have no way to call it. The `xsp` split and the `soap` split were
both made for this reason and this module is the third instance of the same
decision.

---

## §2. The conceptual model

### §2.1. The frame — self-delimiting, and its three length forms

One frame, network byte order, exactly RFC 6455 §5.2:

```
 bit     field           notes
 0       FIN             1 = the last frame of this message
 1-3     RSV1 RSV2 RSV3  MUST be 0 with no negotiated extension (§5.1 class 3)
 4-7     opcode          0 continuation · 1 text · 2 binary
                         8 close · 9 ping · A pong; every other value refused
 8       MASK            1 = a 4-octet key follows the length
 9-15    payload-len     0-125 the length itself · 126 a u16 follows
                                                  · 127 a u64 follows
 [16]    extended length u16 or u64, big-endian, when payload-len is 126 or 127
 [..]    masking key     4 octets, present exactly when MASK is 1
 [..]    payload         payload-len octets
```

- **The two length prefixes make the frame self-delimiting**, so the same frame
  rides a byte stream (TCP, TLS) and a message-oriented carrier unchanged — the
  property `xsp.md` §2 states for its own frame and the reason `decode` answers
  `consumed` rather than assuming it was handed exactly one frame.
- **The length form is the shortest that carries the payload** (W-3). 126 for a
  five-octet payload decodes to the same value and is refused (`ws-014`).
- **The opcode set is closed and is six atoms** — `:continuation` `:text`
  `:binary` `:close` `:ping` `:pong`. A reserved opcode is `CXER6901` and never a
  seventh atom: whether a reserved opcode is data or control decides how many
  octets follow, so guessing it is guessing the framing (`ws-005`).
- **Opcodes 8–F are CONTROL**, 0–7 are DATA, and the classification is
  structural rather than enumerated — which is why a reserved control opcode and
  a reserved data opcode get the same refusal.

The frame as CX data — decode produces exactly what encode consumes, plus
`consumed`:

```cx
[frame fin=true rsv=0 opcode=:text masked=false key='37fa213d' consumed=11
  [payload 'Hello']]
```

| Attribute | Default | Meaning |
|---|---|---|
| `fin=` | `true` | the last frame of this message |
| `rsv=` | `0` | the three reserved bits as one integer, `0` unless an extension was negotiated |
| `opcode=` | required | one of the six atoms |
| `masked=` | derived | whether the WIRE frame carried a mask. On `encode` it is implied by `key=` and is not written by hand |
| `key=` | absent | the four-octet masking key, hex. Present on a masked frame and on an `encode` that is to mask |
| `consumed=` | — | `decode` only: the frame's total octet count, so the next frame starts at `BYTES[consumed..]` |
| `[payload]` | required | the UNMASKED octets, or the text they decode to. A zero-length payload is a PAYLOAD (`ws-026`) |

### §2.2. The masking transform, and why it is a def rather than a detail

The transform is XOR of the payload with the four-octet key repeating, and it is
its own inverse (`ws-030`). It is exposed as `mask` rather than hidden inside
`encode` and `decode` for three reasons, each of which is a case:

1. **It is the property most worth stating.** An involution graded on its own is
   an involution a later optimization cannot quietly break.
2. **The role rule is separable from it.** RFC 6455 §5.1 makes masking a CLIENT
   obligation; `from=` names who SENT the frame being decoded, and an unmasked
   client frame or a masked server frame is `CXER6904` (`ws-002`, `ws-003`). The
   rule is about the sender, so the code is one code in both directions.
3. **The key is an ARGUMENT and is never generated here** (W-1). A pure module
   that minted a nonce would not be pure. An all-zero key is a legal key that
   masks nothing and is admitted rather than judged: whether a nonce has enough
   entropy is the caller's question (`ws-032`). A key that is not four octets is
   `CXER6904` — a shorter one changes the repeat period and a longer one is
   silently truncated, and both are ways for two peers to compute a different
   payload from one frame (`ws-033`).

### §2.3. A buffer of frames, and the remainder

`decode-all` reads a BUFFER, because a byte-stream carrier has no message
boundaries and a stream read ends mid-frame most of the time. It answers a
`[frames]` element whose children are the parsed frames in order, with the
trailing octets it could not complete as a `[remainder bytes=N]` child
(`ws-027`, `ws-028`):

```cx
[frames
  [frame opcode=:text fin=true consumed=7 [payload 'Hello']]
  [remainder bytes=4]]
```

**A remainder is not a truncation.** The same four octets are `CXER6902` when
they are all there is (`decode`, `ws-015`) and a remainder when more is coming
(`decode-all`). The distinction is the caller's knowledge of its own read, and
the two verbs are how the caller states it.

### §2.4. Fragmentation — one message, a sequence of frames, one shape

RFC 6455 §5.4. A message is one frame with FIN set, or a sequence: the FIRST
frame carries the message's opcode and FIN clear, every later one carries
`:continuation`, and the LAST carries FIN set.

| Rule | Refusal | Graded by |
|---|---|---|
| A continuation with nothing before it | `CXER6906` | `ws-011` |
| A DATA frame arriving inside a fragmented message | `CXER6906` | `ws-012` |
| A CONTROL frame arriving inside a fragmented message | **admitted** — it does not join the message | `ws-044` |
| A message over the assembly byte bound | `CXER6910` | `ws-013` |
| A message over the fragment-count bound | `CXER6906` | `ws-082` |

**Control frames interleave and data frames do not**, and the asymmetry is the
whole point: a peer that had to wait for a 9 GB message before answering a Ping
would be declared dead by its own partner, while two messages interleaved on one
connection have no field that says which fragment belongs to which.

**`fragment` of a message under the bound yields ONE frame with FIN set**
(`ws-046`) — not one frame plus an empty terminator, which is the shape a naive
splitter produces and which every reader then has to tolerate forever.

### §2.5. The control frames, and the close code as a value

Three control frames, each at most 125 octets of payload — which is why the
control form needs no extended length field at all. A control payload over 125
octets, or a control frame with FIN clear, is `CXER6905` (`ws-007`, `ws-008`,
`ws-081`).

| Frame | Built by | Read by | Property |
|---|---|---|---|
| Ping | `control :ping $data` | `decode` | `ws-050` |
| Pong | `control :pong $data` | `decode` | carries the Ping's application data UNCHANGED (RFC 6455 §5.5.3), which is what makes a heartbeat measurable rather than merely present — a peer answering a constant could be answering a Ping it never received (`ws-051`) |
| Close | `close $code $reason` | `close-of` | the body is empty, or two octets of code optionally followed by a UTF-8 reason (`ws-052`, `ws-053`) |

**The close body's readings**, and every one of them is a case:

- **empty** → `[close code=:absent]`. The peer said nothing about why (W-7,
  `ws-054`).
- **one octet** → `CXER6908`. Half a code is how one peer closes with a status
  the other invented (`ws-009`).
- **a code outside the admitted set** → `CXER6908`. The admitted set is RFC 6455
  §7.4.1's seven that may be SENT — `1000` `1001` `1002` `1003` `1007` `1008`
  `1009` `1010` `1011` — plus the private range `3000–4999`. `1005` and `1006`
  are what an API reports and are refused on the wire, because a codec admitting
  `1005` makes "the peer said nothing" and "the peer said 1005"
  indistinguishable to everything above it (`ws-010`, `ws-055`).
- **a reason that is not UTF-8** → `CXER6908`, the CLOSE code and not the text
  one: the frame is malformed, not the message (`ws-056`).

### §2.6. What this codec deliberately does NOT model

| Not here | Why, and where |
|---|---|
| The connection's state machine — opening, open, closing, closed | it is a property of a socket, and the socket is `http.md` §3.7's. A pure codec that modelled it would be modelling something it cannot observe |
| Extensions (`permessage-deflate` and the rest) | they are negotiated in the handshake, which is `http.md` §3.7's, and RSV1 set with none negotiated is `CXER6909` here. An extension that lands negotiates there and sets `rsv=` here; nothing in this page changes |
| Subprotocols | a subprotocol names a MESSAGE grammar, not a frame one. The negotiation is `http.md` §3.7's and the grammar is the caller's |
| The heartbeat CADENCE | how often a Ping is sent is a policy, not a frame. The gateway declares it (`connector.md` §3.15.1) and the connection enforces it (`http.md` §3.7) |
| Replay, dedup and ordering | one connection delivers in order and that is the carrier's promise. Dedup across connections is the resume token's, and the resume token is the kit's (`connector.md` §3.15.2) |

---

## §3. Semantics

### §3.1. Determinism, purity and the ring

Every def is **Ring 1 and pure** (W-1). There is no `$now`, no handle, no
capability and no I/O anywhere in this surface, which is what makes every case in
`ws.cxd` hermetic and gradeable at the `embed` profile. The two things a
WebSocket implementation usually needs from its environment — a masking nonce and
a clock — are **arguments** here or are not this module's at all: the key is
given (§2.2) and there is no clock because nothing in a frame is timed.

### §3.2. Parse and emit — the canonical form, and its idempotence

`decode ∘ encode` is the identity on the frame's attributes and payload, and
`encode ∘ decode` is the identity on the octets (W-2, W-3). The second half is
what W-3 buys: because exactly one length form is admitted, a frame that decodes
has exactly one re-encoding, so a content address taken over the frame is stable.
A codec admitting two encodings would have to say which one it emits and would
still read both, which is one canonical form in the emit direction and none in
the read direction.

### §3.3. `consumed` is the reader's contract

`decode` answers `consumed` — the frame's total octet count — and a reader takes
the next frame at `BYTES[consumed..]` (`ws-020`). This is `xsp.md` §2's property
and it is stated here rather than cited because the arithmetic differs: this
frame's header is 2, 4, 8, 10, 14 or 16 octets depending on the length form and
the mask bit, where xsp's is `17 + P`.

### §3.4. The UTF-8 rule is the MESSAGE's

A TEXT message's payload is UTF-8 (RFC 3629); a BINARY message's is octets and
this module reads nothing inside it (`ws-029`). The rule is stated at the
MESSAGE and not at the frame, and both halves of that are load-bearing:

- A multi-octet sequence may be **split across fragments**, so a fragment can be
  invalid UTF-8 on its own while the message is valid. Validating per frame
  would refuse a conforming peer, which is worse than the attack it would catch
  (`ws-061`).
- Two fragments each of which could BEGIN a valid sequence can join into one
  that is not, so the refusal has to happen at the assembly — never earlier, and
  never not at all (`ws-062`).

A lone surrogate (`ed a0 80`) is a well-FORMED three-octet sequence encoding a
code point UTF-8 does not admit, and it is refused with the same code as any
other invalid text: accepting it would produce a string half this tree's
consumers cannot re-encode (`ws-063`).

### §3.5. The accept derivation — one value, computed once

RFC 6455 §4.2.2: the `Sec-WebSocket-Accept` is
`base64(sha1(key ‖ "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))`, where `key` is the
client's `Sec-WebSocket-Key` header value as sent. The GUID is the standard's
constant and is stated here once.

A key that is not a base64-encoded sixteen-octet nonce is `CXER6911` rather than
hashed anyway (`ws-071`): a server that accepted any string would be a server
whose handshake proves the peer read the response, not that it speaks the
protocol — which is the cross-protocol request forgery the key exists to make
impossible.

**The derivation is all of the handshake that lives here.** Whether the accept
MATCHES, what the response status was, which subprotocol was selected and
whether a redirect was refused are `http.md` §3.7's, and each is a case in
`conformance/platform/http.cxd`.

### §3.6. Refusal, never repair

Every refusal in §6 is an `[err …]` on the failure channel with the frame
unconsumed. Nothing here truncates, clamps, re-encodes or "fixes" a frame:
a codec that repaired a malformed frame would be a codec whose peers disagree
about what was sent, and every attack in §5.1 is a frame somebody wanted repaired
rather than refused.

---

## §4. The public function surface

### §4.1. The eleven defs

```
[?def encode      scope=public pure [returns bytes]   ($frame::element $opts::map {}) ...]
[?def decode      scope=public pure [returns element] ($bytes::bytes $opts::map {}) ...]
[?def decode-all  scope=public pure [returns element] ($bytes::bytes $opts::map {}) ...]
[?def mask        scope=public pure [returns bytes]   ($payload::bytes $key::bytes) ...]
[?def fragment    scope=public pure [returns element] ($message::element $bound::int $opts::map {}) ...]
[?def assemble    scope=public pure [returns element] ($frames::element $opts::map {}) ...]
[?def control     scope=public pure [returns element] ($kind $data {}) ...]
[?def close       scope=public pure [returns element] ($code::int $reason::string '') ...]
[?def close-of    scope=public pure [returns element] ($frame::element) ...]
[?def text-of     scope=public pure [returns string]  ($message::element) ...]
[?def accept      scope=public pure [returns string]  ($key::string) ...]
```

| Def | Answers | Refuses |
|---|---|---|
| `encode` | the wire octets of one `[frame]`, masked when `key=` is present | `CXER6901` `CXER6903` `CXER6904` `CXER6905` |
| `decode` | one `[frame … consumed=]`, payload unmasked | `CXER6900` `CXER6901` `CXER6902` `CXER6903` `CXER6904` `CXER6905` `CXER6909` |
| `decode-all` | a `[frames]` of what the buffer carries, plus a `[remainder]` for what it does not | every `decode` refusal, at the frame that raised it |
| `mask` | the payload XORed with the repeating key — its own inverse | `CXER6904` on a key that is not four octets |
| `fragment` | a `[frames]` splitting one message at the bound, FIN on the last only | `CXER6906` on the fragment-count bound |
| `assemble` | one `[message opcode= [payload]]` from a frame sequence | `CXER6906` `CXER6910` |
| `control` | a `[frame]` of `:ping`, `:pong` or `:close` | `CXER6901` on another kind, `CXER6905` on a payload over 125 |
| `close` | the close `[frame]` for a code and a reason | `CXER6908` on a code outside the admitted set |
| `close-of` | `[close code= reason=]`, `code=:absent` for an empty body | `CXER6908` |
| `text-of` | the message's payload as a string | `CXER6907` |
| `accept` | the `Sec-WebSocket-Accept` for a client key | `CXER6911` |

### §4.2. Ring, purity, capability and effects of every def

| Def | Ring | Purity | Capability | Effects |
|---|---|---|---|---|
| all eleven | 1 | pure | **none, on any profile** | none |

There is no second row and there will not be one. A def here that needed a
capability would be a def that belongs in `http.md` §3.7.

### §4.3. The `opts` every def takes

Only the bounds, and every one of them may be **lowered** by a caller and not
raised above §5's ceiling:

| Key | Default | Read by |
|---|---|---|
| `max-payload-bytes` | 16 MiB | `encode`, `decode`, `decode-all` |
| `max-message-bytes` | 64 MiB | `assemble` |
| `max-fragments` | 1024 | `fragment`, `assemble` |
| `max-frames` | 4096 | `decode-all` |
| `from` | absent | `decode`, `decode-all` — `:client` or `:server`, naming who SENT the frame, which is what turns the masking rule on. Absent, the role rule is not applied and the frame's own `masked=` is reported |
| `rsv-negotiated` | `0` | `decode`, `decode-all` — the reserved bits an extension negotiated in the handshake. Any OTHER bit is `CXER6909` |

The options key set is closed: a key not in this table's row for the def ("Read by") is refused by name with `cx-err:CXER0100` (README §4.1; cx-private#1812, case `ws-083`; RULED: GAPS-1).

**`from` is absent by default and that is deliberate.** A program reading a
captured stream from a file knows neither role, and a codec that guessed would
refuse half of every capture. `http.md` §3.7 always passes it, which is where the
rule actually has a peer to hold to it.

### §4.4. Verbs deliberately absent

| Not shipped | Why |
|---|---|
| `connect`, `send`, `receive`, `close-connection` | the connection is `http.md` §3.7's. A codec with a `connect` is not a codec |
| `generate-key` | a nonce is not pure (W-1). `http.md` §3.7 mints it, where a random source is already reachable |
| `verify-accept` | the comparison needs the key the CLIENT sent, which only the connection holds. `accept` is the pure half and `http:ws-confirm` is the comparison (`http-093`) |
| `sha1`, `base64` | `crypto` and `bytes` ship both. This module is never a second digest and never a second encoder (§1.1) |
| `ping-interval`, `heartbeat` | a cadence is a policy. The gateway declares it (`connector.md` §3.15.1) |
| a streaming/incremental decoder | `decode-all` plus `[remainder]` is the incremental contract, expressed as a value rather than as a handle. A handle here would be state in a pure module |

---

## §5. Bounds, and the attack surface the corpus carries

Every bound is a ceiling a caller may lower and may not raise. A value outside
its bound is a refusal naming the bound, never a truncation and never a clamp.

| Bound | Ceiling | Refusal |
|---|---|---|
| payload octets, one frame | 16 MiB | `CXER6903` |
| payload octets, one CONTROL frame | 125 (RFC 6455 §5.5) | `CXER6905` |
| payload octets, one assembled message | 64 MiB | `CXER6910` |
| fragments per message | 1024 | `CXER6906` |
| frames per `decode-all` buffer | 4096 | `CXER6903` at the frame that exceeds it |
| masking key octets | exactly 4 | `CXER6904` |
| close reason octets | 123 (125 less the two code octets) | `CXER6905` |
| declared length vs buffer length | the buffer | `CXER6902` |

**Three bounds, three different denials, and none of them catches the others.**
The frame bound catches one huge frame; the message bound catches an unbounded
message delivered one legal fragment at a time (`ws-013`); the fragment-count
bound catches a message delivered as a million one-octet pieces, which is beneath
every byte bound and is still an attack because the cost is per frame
(`ws-082`).

### §5.1. The fifteen attack classes the corpus grades

| # | The class | Refusal | Graded by |
|---|---|---|---|
| 1 | **A payload over the bound** — a header declaring 256 MiB, checked against the DECLARED length before the buffer is read | `CXER6903` | `ws-001` |
| 2 | **A role violation** — an unmasked client frame, which is what lets a hostile page steer an intermediary's cache; a masked server frame | `CXER6904` | `ws-002`, `ws-003` |
| 3 | **A reserved bit with no negotiated extension** — tolerating it makes the negotiation unenforceable | `CXER6909` | `ws-004` |
| 4 | **An unassigned opcode** — guessing whether it is data or control is guessing the framing | `CXER6901` | `ws-005` |
| 5 | **Invalid UTF-8 in a text frame** | `CXER6907` | `ws-006` |
| 6 | **A fragmented control frame** — a liveness frame that arrives in pieces is one that can be withheld halfway | `CXER6905` | `ws-007` |
| 7 | **A control payload over 125 octets** — the control form carries no extended length field | `CXER6905` | `ws-008` |
| 8 | **A close body of one octet** — half a code is a status the peer never sent | `CXER6908` | `ws-009` |
| 9 | **A close code outside the admitted set** — `1005` on the wire makes "said nothing" and "said 1005" indistinguishable | `CXER6908` | `ws-010` |
| 10 | **A continuation with no start** — a message whose type nobody stated, and defaulting it chooses the UTF-8 rule on the sender's behalf | `CXER6906` | `ws-011` |
| 11 | **A data frame inside a fragmented message** — two interleaved messages have no field saying which fragment is whose | `CXER6906` | `ws-012` |
| 12 | **An assembled message over the bound** — every fragment beneath the frame bound, their sum over the message bound | `CXER6910` | `ws-013` |
| 13 | **A non-minimal length form** — two encodings of one frame are two content addresses, two signatures and two dedup keys | `CXER6900` | `ws-014` |
| 14 | **A buffer shorter than the frame declares** | `CXER6902` | `ws-015` |
| 15 | **A fragment count over the bound** — beneath every byte bound, and still a denial because the cost is per frame | `CXER6906` | `ws-082` |

---

## §6. Error codes

Band **`CXER6900–CXER6999`**, registered in
[`governance.md`](../process/governance.md) §9.6 with this spec — the `audit`
precedent of #1422, the `connector` precedent of #1430 and the `soap` precedent
of #1456, because every code below is asserted by a conformance case that exists
before the implementation and that gate reads the corpus. Allocated:
`6900–6911`. Reserved: `6912–6999`.

Blame is **two-handed** here and not three: the module is pure and holds no
deployment state, so every code is either the **peer's** (a frame this codec will
not read) or a **refusal on policy** (a bound).

| Code | Symbolic | Raised when |
|---|---|---|
| `CXER6900` | `E_WS_FRAME_INVALID` | a frame that does not decode for a reason no narrower code names — a non-minimal length form above all (§2.1, W-3) |
| `CXER6901` | `E_WS_OPCODE` | an opcode outside RFC 6455's assigned six, in either direction |
| `CXER6902` | `E_WS_TRUNCATED` | the buffer is shorter than the frame's header declares. `decode-all` reports the same octets as a `[remainder]` instead (§2.3) |
| `CXER6903` | `E_WS_LENGTH` | a payload over the declared bound, a 64-bit length with the high bit set, or a buffer over the frame-count bound |
| `CXER6904` | `E_WS_MASK` | the role rule — an unmasked client frame or a masked server frame — or a masking key that is not four octets |
| `CXER6905` | `E_WS_CONTROL_INVALID` | a control frame with FIN clear, or with a payload over 125 octets |
| `CXER6906` | `E_WS_FRAGMENT` | a continuation with no start; a data frame inside a fragmented message; a fragment count over the bound |
| `CXER6907` | `E_WS_TEXT_INVALID` | a text message whose assembled payload is not valid UTF-8, a lone surrogate included |
| `CXER6908` | `E_WS_CLOSE_INVALID` | a close body of one octet; a close code outside the admitted set; a close reason that is not UTF-8 |
| `CXER6909` | `E_WS_RESERVED_BITS` | a reserved bit set that no negotiated extension claimed. Its own code because an operator reading "frame invalid" for a missing extension negotiation looks in the wrong place |
| `CXER6910` | `E_WS_MESSAGE_BOUND` | an assembled message over the message byte bound — the bound the per-frame one does not catch |
| `CXER6911` | `E_WS_HANDSHAKE_KEY` | a `Sec-WebSocket-Key` that is not a base64-encoded sixteen-octet nonce (§3.5) |

**Why this band.** `CXER6700–6799` and `CXER6800–6899` are `sftp`'s and
`ftp`'s (#1457, #1458). They were claimed on an unmerged branch when this band
was chosen, so `6900` was taken by **stepping over** them — the treatment
`connector` gave `mailbox`'s `6100–6199` in #1430 — and #1457 has since landed,
which makes `6900` the next free hundred-block on its own. A band scan across
`spec/`, `registry/` and `conformance/` on 2026-09-15 returned nothing at or
above `6900` on either tree.

Codes this module does NOT define, because another module already owns them:
`CXER45xx` (every http refusal, the `4552–4561` upgrade block included),
`CXER37xx` (`crypto`'s, propagated unchanged from the SHA-1), `CXER44xx`
(`bytes`'), and `CXER63xx` (every connector-kit refusal). None of them is
re-coded here.

---

## §7. Conformance

`conformance/stdlib/ws.cxd`, `[test-suite name=ws ring=1]`. Case ids `ws-NNN`;
the families below are the sections they grade, and the ATTACK family comes
first in the file because it was written first.

| Family | Section | Cases |
|---|---|---|
| the fifteen attack classes | §5.1 | `ws-001 … 015` |
| the frame, and its three length forms | §2.1, §2.3 | `ws-020 … 029` |
| the masking transform | §2.2 | `ws-030 … 034` |
| fragmentation and assembly | §2.4 | `ws-040 … 046` |
| the control frames and the close codes | §2.5 | `ws-050 … 056` |
| the UTF-8 rule | §3.4 | `ws-060 … 063` |
| the accept derivation | §3.5 | `ws-070 … 072` |
| the bounds at their edges | §5 | `ws-080 … 082` |

**Every expectation is derived from one in-tree fixture the corpus states
once**, and every octet string in it is RFC 6455 §5.7's or §1.3's own worked
example — so a reader checks the file against the standard rather than against
its author. Two directions are graded separately and deliberately: a codec
graded only by its own round trip agrees with itself (`ws-021`, `ws-023`,
`ws-031`, `ws-043`, `ws-050`, `ws-052`, `ws-070`).

**While the module was unimplemented** the suite was `advisory` in
`conformance/gates.cxd` and every case was red by construction; the red list WAS
the implementation worklist. The module row is `enforced` since the commit that
landed the code, together with this page's `status` and this module's
`registry/modules.cxd` row, both `current`.

**No live lane, and none is owed.** Every decision this module makes is a
function of its arguments, so there is no case here that needs a socket. The
behavioral coverage a live WebSocket needs belongs to `http.md` §3.7's surface
and lands with it.

---

## §8. Capabilities

**None, on any profile, for any def.** This module opens nothing, reads nothing
and writes nothing. It is available at the `embed` profile in full, which is the
second reason the accept derivation lives here: a build with no `net` pack can
still verify a captured handshake.

---

## §9. Integration map — what `ws` owes each module, and what it refuses

| Module / spec | What this codec uses | What it must NOT do |
|---|---|---|
| [`crypto`](crypto.md) | `sha1` over a byte string, for §3.5 | implement a digest, or reach a key of any kind |
| [`bytes`](bytes.md) | `to-base64`, `from-base64`, `concat`, `slice`, `to-hex` | implement an encoding |
| [`http`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) | **nothing** — the dependency runs the other way | dial, bind, or know that a connection exists (§1.1) |
| [`connector`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) | **nothing** — the dependency runs the other way | classify a close code into a retry decision, or know what a resume token is (§2.6) |
| [`xap/xsp.md`](https://github.com/cx-home/cx-platform-xsp/blob/main/spec/03-approved/xap/xsp.md) | **nothing** — a precedent, not a dependency | share a frame, a band or a line of code. Two frame codecs for two protocols is correct; one generic one would be neither |
| [`composition.md`](https://github.com/cx-home/cx-platform-xap/blob/main/spec/03-approved/platform/composition.md) | seam **S-37** `http` → `ws` | add a seam of its own — this module reaches nothing |

---

## §10. Decisions, collected

### §10.1. Decisions already ruled, and where each is normative here

| Id | What it ruled | Where it is normative in this document |
|---|---|---|
| **INT-17** | the default for an open issue is IN the running campaign; #1086 is named in cluster 5 | the Status block: this module exists in this release rather than in a backlog |
| **INT-19** | the frame codec is a pure Ring 1 module `ws` at `cx-stdlib/ws`, band `CXER6900–6999`; the upgrade is `http.md` §3.7; `kind=stream` is `connector.md` §3.15 | the Placement block, §1.1's line, §6's band, §9's seam |
| **1430-e** | `kind=stream` is "WebSocket and SSE over http", inside `connector` | §1.3's named landings and §1.4's third consumer |
| **1430-d** | the kit's engine never sees a transport's bytes | why §2.6 refuses to classify a close code: that is the adapter's declaration, not the codec's |
| **#363 item 4(a)** | `xsp` is a frame codec specified apart from its carriers | §1's precedent, and §1.4's argument for a module rather than code inside `http` |
| **S-2** | a corpus written before the implementation is the worklist | §7 |
| **OL-15** | placement is decided before the spec | the Placement block |

### §10.2. The questions this document had to answer, the answer taken, and the trigger

| # | Question | Answer | Trigger for revisiting |
|---|---|---|---|
| 1 | Does the accept derivation live here or in `http.md` §3.7? | **Here.** It is a pure function of one string, and putting it here keeps a digest out of a transport spec and lets the whole handshake decision be graded from a fixture (§1.1) | a second consumer needing a different derivation — there is none, the GUID is a constant of the standard |
| 2 | Is the UTF-8 rule per frame or per message? | **Per message.** Per frame refuses a conforming peer that split a sequence, which is worse than the attack it catches (§3.4) | none foreseen; RFC 3629 does not move |
| 3 | Is `from=` required on `decode`? | **No, absent by default.** A program reading a capture knows neither role; `http.md` §3.7 always passes it (§4.3) | a consumer that must refuse an unroled decode — it would pass `from=` instead |
| 4 | One generic frame codec shared with `xsp`? | **No.** Two protocols, two frame layouts, two bands; a generic one would serve neither and would couple two release lines (§9) | none |
| 5 | Does this module model the connection state machine? | **No.** It cannot observe it (§2.6) | none — a pure module that modelled it would be modelling a guess |
| 6 | Does `mask` belong in the public surface? | **Yes.** The involution is the property most worth grading, and the role rule is separable from the transform (§2.2) | none |

### §10.3. What this document does NOT change, and flags instead

| Observed | Not changed here | Where it belongs |
|---|---|---|
| `http.md` line 73 lists "WebSocket upgrade" as out of scope v1, line 893's matrix marks WebSocket ❌, and line 957 reserves `CXER4552–4589` for it | those three places plus the new §3.7 are trued by **#1086's own edit to `http.md`**, in the same landing as this page | `http.md` §1, §7, §8, §3.7 |
| `connector.md` §1.1's kind table and §15 row 41 name `kind=stream` as specified by its own issue | trued by **#1461's edit to `connector.md`**, in the same landing | `connector.md` §1.1, §2.1, §3.15, §15 |
| `crypto.md` §3.8's SHA-1 roster is reachable and unchanged | nothing here asks it to move | — |

---

## §11. Completeness checklist

| # | What a WebSocket frame codec owes | This document | Graded by |
|---|---|---|---|
| 1 | The frame header, every field | §2.1 | `ws-020 … 026` |
| 2 | All three length forms, each at its smallest requiring payload | §2.1 | `ws-024`, `ws-025` |
| 3 | The non-minimal-length refusal | §2.1, W-3 | `ws-014` |
| 4 | The opcode set, closed, with the reserved refusal | §2.1 | `ws-005` |
| 5 | The reserved-bit refusal, and what negotiating one does | §2.1, §4.3 | `ws-004` |
| 6 | The masking transform, and that it is an involution | §2.2 | `ws-030 … 032` |
| 7 | The role rule, in both directions | §2.2 | `ws-002`, `ws-003` |
| 8 | The key-length refusal | §2.2 | `ws-033` |
| 9 | A buffer of frames, and the remainder that is not a truncation | §2.3 | `ws-027`, `ws-028`, `ws-015` |
| 10 | Fragmentation's shape: FIN, the opcode, the continuation | §2.4 | `ws-040 … 042`, `ws-046` |
| 11 | Control frames interleaving, data frames not | §2.4 | `ws-044`, `ws-012` |
| 12 | The three control frames, built and read | §2.5 | `ws-050 … 053` |
| 13 | The close-code set, the absent reading, and the refusals | §2.5, W-7 | `ws-009`, `ws-010`, `ws-054 … 056` |
| 14 | The UTF-8 rule at the message, in both of its edge cases | §3.4 | `ws-060 … 063` |
| 15 | The accept derivation and its key refusal | §3.5 | `ws-070`, `ws-071` |
| 16 | Purity, stated as a graded property | §3.1, W-1 | `ws-072` |
| 17 | Three independent bounds, each at its boundary | §5 | `ws-001`, `ws-013`, `ws-080 … 082` |
| 18 | A band registered before first use | §6 | `make cxer-registry-gate` |
| 19 | A placement row before the spec | the Placement block | `make placement-gate` |
| 20 | A seam before the dependency | §9, S-37 | `make check-composition-seams` |

**Nothing on this list is unanswered**, and every row names the section that
answers it and the case that grades it.

---

**End of `cx-stdlib/ws` §1–§11.**
