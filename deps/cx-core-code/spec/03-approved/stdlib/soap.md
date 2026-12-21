# `cx-stdlib/soap` — the SOAP client codec: one envelope for two versions, one reading of two fault vocabularies, and a signature whose SCOPE is the thing that matters

```cx
[module-meta name=soap ring=1 tier=A status=current
  [standard ref='SOAP 1.1' title='Simple Object Access Protocol 1.1 (W3C Note, 2000) — the envelope, the unqualified fault children and the HTTP binding that answers 500 for a fault']
  [standard ref='SOAP 1.2' title='SOAP Version 1.2 Part 1: Messaging Framework (W3C Recommendation) — the structured Code/Subcode fault, the role model and the closed set of five fault codes']
  [standard ref='WSDL 1.1' title='Web Services Description Language 1.1 (W3C Note, 2000) — the declarative description this kind ingests, with the soap and soap12 binding extensions']
  [standard ref='WS-Addressing 1.0' title='Web Services Addressing 1.0 — Core and SOAP Binding (W3C Recommendation): To, Action, MessageID, RelatesTo, ReplyTo']
  [standard ref='WS-Security 1.1' title='OASIS Web Services Security: SOAP Message Security, the UsernameToken Profile and the X.509 Certificate Token Profile — the Security header, the Timestamp, the UsernameToken and the BinarySecurityToken']
  [standard ref='XML-DSig' title='XML Signature Syntax and Processing (RFC 3275) and Exclusive XML Canonicalization 1.0 — reached through cx-stdlib/saml §5 and §6 and cx-stdlib/crypto §3.8, never reimplemented here']]
```

**Status:** New. Authored 2026-09-15 for **#1456** under **RULED: 1430-c**,
**1430-d** and **1430-g**
(`ledger/rulings_2026_09_14_connector_transports_1430c.md`,
`ledger/rulings_2026_09_14_connector_ingest_1430g.md`), with **1430-e**
(`ledger/rulings_2026_09_14_connector_catalog_1430e.md`) as the release line it
sits in. Every decision was recorded before this document existed.

The corpus was written **before the implementation** — `conformance/stdlib/soap.cxd`
was red by construction while §1–§11 were the only thing that fixed a
value (§7). The module row in `conformance/gates.cxd` is `enforced` and this
page's `status` is `current` since the commit that landed
`stdlib/soap.cx` + `vcx/code/stdlib_soap.v` — the `audit` precedent of #1422,
the `connector` precedent of #1430, the `sync` precedent of #1434 and the
`graphql` precedent of #1429.

**Placement, stated before the spec rather than discovered after it (OL-15).**
Ring **1** — every def is pure, the module opens nothing and holds no handle.
Namespace `cx-stdlib/soap`, spec `spec/03-approved/stdlib/soap.md`, corpus
`conformance/stdlib/soap.cxd` (`ring=1`), source `stdlib/soap.cx`, code
`vcx/code/stdlib_soap.v`, band `CXER6600–6699`. That placement is not prose
here: it is this module's row in `registry/modules.cxd`, `status=current` since
the code landed, and it is the row 1430-c's placement table decided.

---

## §1. Scope

This module is a **codec**. Octets and values in, octets and values out: it
builds a SOAP envelope, reads one back, makes ONE canonical reading of the two
versions' faults, builds and reads the WS-Addressing header block, builds and
reads WS-Security's four members, verifies the signature over the `Body` and
answers the verified `Body`, and reads a WSDL. It is the **client** half and
nothing else.

### §1.1. Boundaries — what this codec owns, and what it does not

| This module owns | Whose it is otherwise |
|---|---|
| the **envelope** of both versions, read into one representation — `Header`, `Body`, the version, and the targeting facts of each header block | the octets are `http`'s; the sending is `http`'s |
| the **fault**, made one canonical `[err]` out of two vocabularies: the normalized code, the vendor's subcode verbatim, the reason and the detail | mapping that code onto a retry class is the connector kit's (`connector.md` §3.12.3) |
| the **WS-Addressing** header block, built and read, and the one `Action` a call has | routing on that action is the far side's |
| **WS-Security**'s four members — `Timestamp`, `UsernameToken` (plain and digest), `BinarySecurityToken`, and the `Security` block that carries them | resolving a password, a key or a certificate from a handle is the kit's (`connector.md` §4.2); the nonce, the instants and the key are arguments |
| the signature's **assembly and its SCOPE** — one detached `Reference` over the `Body`, the admitted transform, the verified node | the **cryptography**: the strict reader is `saml.md` §2.1's, the exclusive canonicalizer `saml.md` §5's, the signature and digest roster `saml.md` §6's over `crypto.md` §3.8's primitives |
| the **WSDL**, read into a `[service]` a program can walk | turning that service into a connector package skeleton is the kit's ingest (`connector.md` §3.12.9) |
| **bounds** on every document this module reads, measured before the work they bound | a budget, a window and a wait are the kit's (`connector.md` §3.4) |
| the **SOAP server half** — serving an endpoint, dispatching an operation, minting a `Fault` for an inbound message | **nobody's, this release.** §1.3 names it as a landing rather than leaving it a silence |

**No transport, ever.** This module never opens a socket, reads a clock, holds
a handle or requires a capability. A SOAP call is an HTTP POST, and the HTTP —
**TLS included** — is `cx-platform/http`'s, reached through the connector kit's
`kind=soap` adapter (`connector.md` §3.12) or by a caller that does it itself.
That boundary is what makes every decision here gradeable from a fixture with
no listener.

**Never a second signer, and never a second XML reader.** The two places an XML
security stack goes wrong are a second canonicalizer and a second reader, and
this module has neither. It assembles WS-Security's **detached** reference over
the shipped core and computes nothing itself. §1.3 names the one thing that
core does not write today.

**No vendor's connector.** This document names no downstream consumer, no
vendor and no product (1085-e). The first consumer is the `kind=soap` adapter,
and that is the whole of what is said about it.

### §1.2. Invariants

| # | Invariant | Why it may not move |
|---|---|---|
| **I-1** | **An envelope is an ELEMENT TREE.** Octets are an input to `parse` and an output of `emit`, and are an envelope at no other moment | a codec whose intermediate form is a string is a codec whose callers concatenate XML, which is the injection class this module is here to remove |
| **I-2** | **The two versions are ONE representation.** Only `version=` differs, and it differs only where the fault vocabulary and the transport binding do | a caller that branched on the version in its own code would be writing the version check this module exists to hold once (`soap-020`, `soap-021`) |
| **I-3** | **Every def is PURE and Ring 1**: no socket, no clock, no capability, no handle, no entropy, no ambient state. Every answer is a function of the arguments | it is why the whole corpus is hermetic and graded at every profile, the `embed` profile included. A nonce, a `Created` instant and `$now` are therefore ARGUMENTS (`soap-051`, `soap-055`) |
| **I-4** | **A NAME is an expanded name, never a prefix.** Every match — the envelope, the fault's children, a header block, a `wsu:Id` — is on the namespace URI and the local name | a reading that matched a prefix is a reading a document controls, and it is the first half of every wrapping attack (`soap-022`) |
| **I-5** | **AMBIGUITY IS A REFUSAL, never a choice.** Two `Body` elements, two `Security` blocks for one role, two `Action` headers, two nodes with one `wsu:Id`, two `Reference`s, two password forms | every rule for resolving an ambiguity is a rule an attacker can aim at, and the one an implementation picks is rarely the one its peer picks (`soap-005`, `soap-011`, `soap-012`, `soap-013`, `soap-044`, `soap-067`) |
| **I-6** | **`verify` answers THE VERIFIED BODY, never a boolean beside a document.** There is no "valid" that a caller can read next to a node nobody checked | `saml.md` §4.1's invariant, reused rather than re-argued. The whole signature-wrapping family exists in the gap between "the signature verified" and "this is what it verified" (`soap-003`, `soap-004`, `soap-064`) |
| **I-7** | **SCOPE is a separate question from CRYPTOGRAPHY, and it has its own code.** `CXER6612` is "the signature does not cover the Body"; `CXER6611` is "the signature does not verify" | conflating them is how a wrapping attack is reported as a key problem and an operator rotates a key that was never the issue |
| **I-8** | **A bound is measured BEFORE the work it bounds, and a refusal names the bound.** Never a truncation, never a clamp | an unauthenticated endpoint is reachable by anyone who can reach the host (`saml.md` §2.1's reasoning, one protocol over), and the cheapest bound — the octet count — costs one comparison rather than a tree |
| **I-9** | **This module READS a fault and classifies none.** It answers the normalized code, the subcode and the reason; retryability, waiting, the budget and the record are the connector kit's | a second retry loop is the defect CK-8 refused, and a codec is where one would be written next |

### §1.3. Named landings — spec'd here, unbuilt elsewhere, each with its consumer

| The landing | Where it lands | Its consumer |
|---|---|---|
| `stdlib/soap.cx` + `vcx/code/stdlib_soap.v` — the sixteen defs | this module's own code commit; the gates row flips with it | the `kind=soap` adapter (`connector.md` §3.12) |
| **a DETACHED `Reference` in the shipped signer — LANDED with #1502 (RULED: 1502-a)** | `crypto.md` **§3.11.1**: `opts.references` names the referenced node ids, the `ds:Signature` is answered **standalone** for the caller to place, one `Reference URI="#<id>"` per node in list order with exclusive C14N as the only transform and no enveloped transform, a `wsu:Id` resolving on the attribute's local name, the same two algorithms and no SHA-1. One signer, one canonicalizer, one roster | this module's `sign` (§4.1), which places the answered element in the `Security` header. **The verify direction needs the same and no more**, because `verify` here reads the reference itself and hands the canonical octets and the key to `crypto`. `sign`'s own code path lands with this module's code commit; the corpus grades the refusals it decides from the document alone (`soap-061`, `soap-062`) until it does |
| **the SOAP server half** — serving an endpoint, dispatching an operation, minting a `Fault` | not this release | named so the absence is a landing and not a gap |
| **MTOM / XOP attachments** — a binary part carried beside the envelope | not specified here. `parse` reads one envelope; a multipart body is a framing question and framing is not this module's (§1.1) | named so a multipart response is a refusal an author can read, not a silent misparse |
| **WS-SecurityPolicy** — a policy document declaring which of §2.5's members a service requires | not specified here. The `kind=soap` gateway DECLARES the same facts (`connector.md` §3.12.1), which is where an operator can see them | a future decision, with its own consumer |
| **XML Encryption of the Body** — `xenc:EncryptedData` in place of the `Body`'s child | not this release. `saml.md` §6.1 already holds the decryption roster for its own profile, so the landing is an assembly and not an algorithm | named so an encrypted envelope refuses rather than parsing to an opaque blob |
| **signing a header as well as the Body** — a second `Reference` | refused today (`CXER6612`, `soap-067`). It is a decision with its own consumer, and the consumer does not exist yet | named so the refusal is a line somebody drew |

### §1.4. The consumers, and why this is a module and not code inside each connector

Two consumers, today and named: the connector kit's `kind=soap` adapter, which
is the reason 1430-c pulled this module into the release; and the kit's
**ingest** (`connector.md` §3.12.9), which turns a WSDL into a connector
package skeleton at build time and needs exactly this module's `wsdl` reader.

Written inside a connector instead, the envelope, the fault normalization and —
decisively — the signature's scope check would be written once per connector.
That is the divergence 1430-d was written against; for this protocol it is also
the difference between one audited implementation of the wrapping refusals and
N unaudited ones.

---

## §2. The conceptual model

### §2.1. The envelope — one representation for two versions

`parse` answers an `[envelope version=…]` carrying at most one `[header]` and
exactly one `[body]`. The version is the **expanded name** of the document
element (I-4): `http://schemas.xmlsoap.org/soap/envelope/` is `:1.1` and
`http://www.w3.org/2003/05/soap-envelope` is `:1.2`. Both namespaces in one
document is `CXER6602` (`soap-010`).

```cx
[envelope version=:1.1
  [header
    [addressing to='https://orders.example.test/OrderService' action='urn:orders:ListOrders'
                message-id='urn:uuid:11111111-2222-3333-4444-555555555555'
                reply-to='http://www.w3.org/2005/08/addressing/anonymous']
    [security must-understand=true
      [timestamp created='2026-09-14T10:00:00Z' expires='2026-09-14T10:05:00Z']]]
  [body
    [element name=ListOrders ns='urn:orders'
      [element name=pageSize ns='urn:orders' '2']]]]
```

An envelope that is an element tree is an envelope a CX program can **read**: a
walker asks which operation the body carries without a second parser, and the
kit's ingest names a verb from a WSDL operation without a regular expression
over text (`connector.md` §3.12.9).

### §2.2. An XML element, carried

Every XML element this module reads is carried as
`[element name=<local> ns=<namespace URI> …]`, its attributes as
`[attribute name= ns= value=]` children and its text as string items. The tag
is `element` and the name is an attribute, because a CXDM element name cannot
hold a namespace and a representation that put the local name in the tag would
lose exactly the fact I-4 rests on. A header block this module does not know is
carried the same way, with its two targeting facts — `must-understand=` and
`role=` — read from whichever version's spelling the document used
(`soap-025`, `soap-026`).

### §2.3. The fault — two vocabularies, one reading

`fault` answers an `[err code=cx-err:CXER6605 …]`:

```cx
[err code=cx-err:CXER6605 soap-code=:sender subcode='' reason='unknown order'
     node='' role=''
  [detail [element name=orderId ns='urn:orders' 'o-9']]]
```

- **`soap-code=`** is one of five atoms — `:sender`, `:receiver`,
  `:must-understand`, `:version-mismatch`, `:data-encoding-unknown` — and 1.1's
  four codes normalize onto them. `soap:Server` is **`:receiver`**, which is
  the one pair a reader gets backwards (`soap-032`).
- **`subcode=`** is the vendor's own, carried **verbatim** as an expanded name
  (`'urn:orders ServerBusy'`), because it is what the kit's classification
  table keys a retryable failure on and a module that normalized it would have
  to know every vendor (`soap-031`).
- **`reason=`** is 1.1's `faultstring` or the 1.2 `Reason/Text` for
  `opts.lang`, the first `Text` being the fallback — stated rather than left to
  document order (`soap-036`).
- **`[detail]`** is carried as an **element** and never stringified: it is the
  vendor's own vocabulary and the only part of a fault an author can act on.

**SOAP 1.1's fault children are UNQUALIFIED.** `faultcode`, `faultstring` and
`detail` are in no namespace at all, and a reader that looked for them in the
envelope namespace reports a malformed fault for a perfectly ordinary one
(`soap-030`).

A `Fault` that is not the `Body`'s only child is `CXER6606` (`soap-008`); a
`Fault` with no code, or a 1.2 `Code/Value` outside the closed five, is
`CXER6606` (`soap-037`, `soap-038`).

### §2.4. WS-Addressing — and the one action a call has

A SOAP call carries its action **twice**: the `wsa:Action` header and the
transport's own `SOAPAction` header (1.1) or `Content-Type` `action` parameter
(1.2). `action` answers **the** action, and two spellings that disagree are
`CXER6607` (`soap-043`) — a gateway dispatches on the transport header and the
service dispatches on the envelope, so a document carrying two is one that two
hops read as two different calls.

`MessageID` must be an absolute IRI, because it is what `RelatesTo` correlates
against and what the kit's audit record carries as the cross-hop correlation
(`connector.md` §3.12.4). A value that is not one, and CR, LF or NUL in one, is
`CXER6607` — the header-injection class read at this module's layer
(`soap-045`).

### §2.5. WS-Security — four members, and what each one costs

| Member | What it is | What the caller supplies | The cost, stated |
|---|---|---|---|
| `Timestamp` | `Created` and `Expires` | both instants | a window is what bounds a replay index; §5 caps it at five minutes and `timestamp-check` takes `$now` as an argument (`soap-054`, `soap-055`) |
| `UsernameToken`, `:plain` | a `PasswordText` | the username and the password | **the password is on the wire.** It is safe under TLS and under nothing else, and this sentence is here rather than in a security note nobody reads (`soap-050`) |
| `UsernameToken`, `:digest` | a `PasswordDigest`, a `Nonce` and a `Created` | the username, the password, **the nonce and the created instant** | the built token carries **no password** (`soap-053`). The nonce and the instant are arguments because this module has no entropy and no clock (I-3); asking for a digest without them is `CXER6609` (`soap-051`) |
| `BinarySecurityToken` | the X.509 certificate the signature's key is published with | the certificate, PEM or bare base64 DER | the two profile URIs are fixed, not chosen; the armor is stripped the way `saml.md` §3.1 strips a `KeyDescriptor`'s (`soap-058`) |

**The digest is SHA-1, and that is the profile, not a choice this module makes.**
The UsernameToken profile defines `PasswordDigest` as
`Base64(SHA-1(nonce ‖ created ‖ password))` over the **decoded** nonce — a
digest over the base64 text is the classic interop failure and every receiver
computes it over the bytes (`soap-052`). This is **not** a signature over signed
content, so `saml.md` §6's SHA-1 refusal does not extend to it, exactly as
§6.1 there says of SHA-1 inside OAEP. The enforcement is structural and not
documentary: `crypto`'s `crypto_digest_info` — which every signature path gates
on — still has **no `sha1` row**, and this digest reaches SHA-1 through a
separate, single-caller entry point that no signature path can reach. Minting a
SHA-1 **signature** stays `CXER3700` here as everywhere (`soap-062`).

**The nonce is reported, and the dedup index is the kit's.** A replayed
envelope is a valid envelope; what makes it stale is its own window
(`timestamp-check`) and, beneath that, a receiver that remembers nonces. This
module holds no state, so it answers the nonce and the instant and decides
nothing — the same split §3.6 of `connector.md` draws everywhere else: **the
adapter reports, the core decides.**

One `Security` block per **role** and no more; two for one role is `CXER6608`
(`soap-012`). Its children are ordered by the profile — the timestamp and the
token precede the signature that covers them — which is what makes the emitted
octets deterministic and therefore content-addressable (`soap-059`).

### §2.6. The signature — the scope is the thing

A WS-Security signature is **detached**: `ds:Signature` sits inside the
`Security` header and its one `Reference` names the `Body`'s `wsu:Id`, with
**exclusive C14N as the only transform** and no `#enveloped-signature`. That
one structural difference from `saml`'s enveloped signature is §1.3's landing.

`verify` answers **the verified `Body`** (I-6) and refuses otherwise. The four
refusals it owns are all about the document and not the cryptography, and they
are checked **before** any digest is computed:

| The document says | Refusal |
|---|---|
| the `Reference` names a node that is not the `Body` | `CXER6612` (`soap-003`, `soap-004`) |
| two nodes carry the `wsu:Id` the `Reference` names | `CXER6612` (`soap-005`) |
| there is no `Reference`, or there are two | `CXER6612` (`soap-063`, `soap-067`) |
| a transform outside exclusive C14N — inclusive C14N, XPath, XSLT, `#STR-Transform` | `CXER6613` (`soap-006`, `soap-065`, `soap-066`) |

Only then does the canonical octet stream go to `crypto`, and a digest or a
signature that does not match is `CXER6611`. An envelope with no signature at
all is `CXER6611` and never an empty verdict: "verified nothing" must not look
like "verified" (`soap-064`).

`sign` checks the document before it touches the key, which is why every `sign`
refusal is the same refusal for every key and why the corpus needs none
(`soap-061`).

### §2.7. The WSDL — the description this kind ingests

`wsdl` answers a `[service name= [port …] [operation …]]`. A port carries its
`version=` (from the **binding** namespace, not the WSDL version — a WSDL 1.1
document describing a SOAP 1.2 service is the ordinary case, `soap-072`) and
its `style=`; an operation carries its `name=`, its `action=` and its `input=`
and `output=` message names as expanded names (`soap-070`, `soap-071`).

`wsdl:import` is **refused** (`CXER6614`, `soap-014`): it names a location, and
a transform that followed it would fetch — at build time, from whatever the
document said. An author who has an imported document inlines it. `rpc/encoded`
is refused too (`soap-073`): SOAP encoding's multi-reference graph and `href`
indirection are a second aliasing surface and a serialization nobody has
interoperated on in twenty years. `document/literal` and `rpc/literal` are read.

**A WSDL states no idempotency, and the corpus pins that at the source**
(`soap-077`): there is nowhere in the grammar to say whether an operation is
safe to repeat, so the ingest can only ever write an authoring TODO (CK-4b,
`connector.md` I-8). A reading that inferred it from an operation's NAME would
be a guess a person is accountable for.

---

## §3. Semantics

### §3.1. Determinism, purity and the ring

Every def is **pure** (I-3): same arguments, same answer, no effect, on every
profile. There is no `$now` argument except where a decision is about time, and
there it is an ARGUMENT — `timestamp-check` takes one, which is why a window
that closed in 2026 grades identically in 2046. There is no entropy: a nonce is
supplied, never drawn. A `ring=1` case is graded at every profile including
`embed`, which has no http-client pack — the second reason no def touches a
transport.

### §3.2. Parse and emit — the canonical form, and its idempotence

`emit` answers the envelope's octets in **schema order**: `Header` before
`Body`, and inside `Security` the profile's own order (§2.5). Insignificant
whitespace between elements is not emitted, every element is written with an
explicit end tag rather than self-closed — which is what exclusive C14N
produces — and namespace declarations are written where they are first used.

**Idempotence.** `emit(parse(emit(parse(t)))) = emit(parse(t))` for every `t`
this module parses (`soap-024`). A canonical form that moved on the second pass
would make an envelope's content address — which the kit's audit record carries
(`connector.md` §3.12.4) — depend on how many times it had been read.

**`emit` is not the canonicalizer.** The octets a signature is computed over are
`saml:canonicalize`'s exclusive C14N of the referenced subtree, never `emit`'s
output. A codec whose emitted octets were assumed to equal its canonical octets
invites the reader to compare the wrong two things (`crypto.md` §3.11 says the
same of its own signer).

### §3.3. `mustUnderstand` is a refusal, not a warning

A header block marked `mustUnderstand` and targeted at this node whose expanded
name the caller did not declare understood is `CXER6604` (`soap-009`). This is
SOAP's own rule and it is the one place a codec refuses on the caller's behalf:
a node that silently ignored such a block has processed a message under
semantics it did not implement. The caller declares what it understands **by
expanded name** (`soap-027`), so a vendor that adds a block cannot quietly
change what a running connector agreed to.

### §3.4. The two outcomes, and who decides what to do with them

| `outcome` answers | When | Who decides what to do |
|---|---|---|
| `:ok` | the `Body` carries no `Fault` | the caller may read the body |
| `:fault` | the `Body`'s only child is a `Fault` | `connector.md` §3.12.3 classifies, from `soap-code=` and `subcode=` |

**There is no `:partial`.** SOAP admits no half-answer, which is the one place
this kind is *simpler* than `kind=graphql`, and `connector.md` §3.12.3 says so
rather than leaving a reader to notice that `CXER6330` is missing from this
kind's table.

### §3.5. Classification is read, never decided

`fault` answers the normalized code, the subcode and the reason and stops
there (I-9). Which subcodes are retryable, what a wait is and whether a page
may be yielded are `connector.md` §3.12.3's. A codec that decided retryability
would be the second retry loop CK-8 refused — and for this protocol it would
also have to decide what to do with a `Fault` that arrives behind an HTTP 500,
which is a transport question this module cannot see (§1.1).

### §3.6. The pagination reading is the kit's

This module projects nothing about a walk. A SOAP service that pages does it in
the **body**, with a cursor element the response carries, and the kit registers
that as this kind's `cursor` style (`connector.md` §3.12.2) over `path=` — a
CXPath into the parsed body this module answers. §2.2's four stop reasons are
the core's and are not restated here.

---

## §4. The public function surface

### §4.1. The sixteen defs

| Function | Signature | Answers |
|---|---|---|
| `parse` | `($xml::string $opts::map {})` → element | `[envelope version= …]`, or an `[err]` |
| `emit` | `($envelope::element $opts::map {})` → string | the envelope's octets, schema order (§3.2) |
| `envelope` | `($body::element $opts::map {})` → element | `[envelope …]` from a body element and `opts.header` blocks |
| `headers` | `($envelope::element $opts::map {})` → `[sequence element]` | the header blocks targeted at this node, after the `mustUnderstand` check (§3.3) |
| `outcome` | `($envelope::element)` → element | `[outcome state=:ok\|:fault]` |
| `fault` | `($envelope::element $opts::map {})` → element | the canonical `[err]` of §2.3, or an `[err]` when the envelope carries no fault |
| `action` | `($envelope::element $opts::map {})` → string | the one action (§2.4) |
| `addressing` | `($args::map)` → element | `[addressing to= action= message-id= reply-to= relates-to= from= fault-to=]` |
| `security` | `($members::[sequence element] $opts::map {})` → element | `[security must-understand= role= …]`, its members in profile order |
| `username-token` | `($args::map)` → element | `[username-token username= mode= …]`, `:plain` or `:digest` |
| `timestamp` | `($args::map)` → element | `[timestamp created= expires=]` |
| `timestamp-check` | `($envelope::element $now::datetime $opts::map {})` → element | `[ok]`, or an `[err]` naming the window |
| `binary-security-token` | `($args::map)` → element | `[binary-security-token id= value-type= encoding-type= value=]` |
| `sign` | `($envelope::element $key::element $opts::map {})` → element | the envelope carrying one detached `[signature]` over the `Body` (§1.3's landing) |
| `verify` | `($envelope::element $keys::[sequence element] $opts::map {})` → element | **the verified `Body`** (I-6), or an `[err]` |
| `wsdl` | `($text::string $opts::map {})` → element | `[service name= [port …] [operation …]]`, or an `[err]` |

### §4.2. Ring, purity, capability and effects of every def

| Function | Ring | Purity | Capability | Effects | Graded by |
|---|---|---|---|---|---|
| `parse` | 1 | pure | none | none | `soap-001`, `002`, `010 … 013`, `020 … 022`, `025`, `026`, `028`, `029`, `044` |
| `emit` | 1 | pure | none | none | `soap-023`, `024` |
| `envelope` | 1 | pure | none | none | `soap-023` |
| `headers` | 1 | pure | none | none | `soap-009`, `027` |
| `outcome` | 1 | pure | none | none | `soap-033`, `034` |
| `fault` | 1 | pure | none | none | `soap-008`, `030 … 032`, `035 … 039` |
| `action` | 1 | pure | none | none | `soap-042`, `043` |
| `addressing` | 1 | pure | none | none | `soap-040`, `041`, `045` |
| `security` | 1 | pure | none | none | `soap-012`, `059` |
| `username-token` | 1 | pure | none | none | `soap-013`, `050 … 053` |
| `timestamp` | 1 | pure | none | none | `soap-054`, `056`, `057` |
| `timestamp-check` | 1 | pure | none | none | `soap-007`, `055` |
| `binary-security-token` | 1 | pure | none | none | `soap-058` |
| `sign` | 1 | pure | none | none | `soap-061`, `062` |
| `verify` | 1 | pure | none | none | `soap-003 … 006`, `060`, `063 … 067` |
| `wsdl` | 1 | pure | none | none | `soap-014`, `070 … 077` |

**Sixteen defs, sixteen pure, no capability and no effect point.** The table has
no column that varies, and that is the statement: a module with an impure def
here would be a platform-group module in a Ring 1 directory, which `make placement-gate`
refuses and which the corpus would expose at the `embed` profile first.

### §4.3. The `opts` every def takes

| Key | Defs | Meaning |
|---|---|---|
| `max-bytes`, `max-depth`, `max-attributes`, `max-text-bytes` | `parse`, `wsdl` | `saml.md` §2.1's four reader bounds, each a tightening of §5's ceiling and never a loosening |
| `max-header-blocks`, `max-elements` | `parse` | this module's own two, beneath §5 |
| `max-nodes`, `max-operations` | `wsdl` | the description's own bounds |
| `version` | `envelope` | `:1.1` (default) or `:1.2` |
| `header` | `envelope` | the header blocks, in the order given |
| `lang` | `fault` | the `xml:lang` of the wanted `Reason/Text`; the first is the fallback (§2.3) |
| `soap-action` | `action` | the transport's own action, which the envelope's must agree with (§2.4) |
| `understood` | `headers` | the expanded names of the blocks this caller implements (§3.3) |
| `must-understand`, `role` | `security` | the block's own targeting |
| `mode`, `nonce`, `created` | `username-token` | `:plain` or `:digest`, and the digest's two required arguments (§2.5) |
| `max-skew`, `require-expires` | `timestamp-check` | the tolerated clock skew beneath §5's ceiling, and whether an absent `Expires` refuses |
| `id`, `digest`, `key-info`, `certificate`, `inclusive-ns` | `sign` | `crypto.md` §3.11's own keys, passed through unchanged |
| `require` | `verify` | `:body` (default) — the node the signature must cover |

The options key set is closed: a key not in this table's rows for the def — and, for the four `$args::map` builders (`addressing`, `username-token`, `timestamp`, `binary-security-token`), a key that is not an attribute of the element §4.1 says it builds (`username`/`password` for `username-token` beside `mode`, `nonce`, `created`) — is refused by name with `cx-err:CXER0100`; `emit` takes no key (README §4.1; cx-private#1812, case `soap-081`; RULED: GAPS-1).

A key naming a bound **above** the ceiling in §5 is `CXER6603`'s sibling
refusal per def, exactly as a deployment raising a kit bound is `CXER6300`
(`connector.md` §4.6): a bound is a ceiling a caller lowers and never raises.

### §4.4. Verbs deliberately absent

- **No `send`, `call`, `invoke` or `client`.** They would be a transport, and
  the transport — TLS included — is `http`'s through the kit (I-3, §1.1).
- **No `retry`, `backoff` or `classify-retryable`.** They are the kit's, once
  (I-9, `connector.md` §3.3).
- **No `canonicalize` and no `digest`.** `saml:canonicalize` and `crypto`'s
  primitives are the ones this module calls; a second copy of either is a
  second opinion about what was signed (§1.1).
- **No `serve`, `dispatch` or `make-fault`.** The server half is a landing
  (§1.3).
- **No `escape` or `quote`.** A module with an XML-escaping helper is a module
  whose callers concatenate XML; I-1 removes the need rather than supplying the
  tool.

---

## §5. Bounds, and the attack surface the corpus carries

Every bound is a spec'd ceiling a caller may lower (§4.3) and may not raise. A
value outside its bound is a refusal naming the bound — never a truncation and
never a clamp.

| Bound | Ceiling | Refusal |
|---|---|---|
| envelope octets | 1 MiB | `CXER6603`, counted **before** the decode (I-8) |
| element nesting depth | 64 | `CXER6603`, checked on the way INTO an element |
| attributes per element | 256 | `CXER6603` |
| one text node's run | 256 KiB | `CXER6603` |
| header blocks per envelope | 64 | `CXER6603` |
| elements per envelope | 100 000 | `CXER6603` |
| a `Timestamp` window | 5 minutes | `CXER6610` |
| tolerated clock skew | 60 seconds | `CXER6610` |
| a `Nonce`'s octets | 1 KiB | `CXER6609` |
| `Reference`s per signature | **1** | `CXER6612` (I-5) |
| `Security` blocks per role | **1** | `CXER6608` (I-5) |
| `Body` elements per envelope | **1** | `CXER6601` (I-5) |
| WSDL octets | 4 MiB | `CXER6615` |
| WSDL nodes | 200 000 | `CXER6615` |
| operations per WSDL | 512 | `CXER6615` |

The response body's own byte bound is **not** this module's: the bytes are the
transport's and `connector.md` §8's 64 MiB ceiling is where they are refused,
before anything here is called.

### §5.1. The fourteen attack classes the corpus grades

| # | The class | Refusal | Graded by |
|---|---|---|---|
| 1 | **XML external entity** — an entity naming `file:///`, resolved while parsing an envelope anyone can post | `CXER6600`, the `DOCTYPE` refused outright (`saml.md` §2.1) | `soap-001` |
| 2 | **A billion-laughs envelope** — nested entity definitions whose expansion is exponential | `CXER6600`. ONE refusal closes both: no `DOCTYPE` means no internal subset means no expansion, so there is no number to tune | `soap-002` |
| 3 | **A signature over the wrong node** — signature wrapping: a well-formed signature over a decoy the attacker added, beside the `Body` it does not cover | `CXER6612` | `soap-003` |
| 4 | **A digest that does not cover the Body** — the quieter half: nothing duplicated, the signature simply covers a header and the `Body` is unsigned | `CXER6612`, before any digest is computed | `soap-004` |
| 5 | **A duplicated `wsu:Id`** — two nodes answer the `Reference`, so the verified node and the consumed node can differ | `CXER6612`; ambiguity refused rather than resolved by a rule an attacker can aim at (I-5) | `soap-005` |
| 6 | **A transform outside the admitted one** — inclusive C14N, XPath, XSLT, `#STR-Transform`: an indirection the document chooses | `CXER6613` | `soap-006`, `soap-065`, `soap-066` |
| 7 | **A `Timestamp` outside the window** — a replayed envelope is a valid envelope | `CXER6610`, against the supplied `$now` | `soap-007` |
| 8 | **A `Fault` carrying a body** — a message that is both a failure and a result, whose classification would depend on which child the vendor wrote first | `CXER6606` | `soap-008` |
| 9 | **A `mustUnderstand` header nobody declared** — semantics a node did not implement, processed silently | `CXER6604` | `soap-009` |
| 10 | **Version confusion** — a 1.1 envelope with a 1.2 body, which two readers disagree about and a fault-code mapping can be aimed at | `CXER6602` | `soap-010` |
| 11 | **A second `Body`** — the wrapping ambiguity moved up one level | `CXER6601` | `soap-011` |
| 12 | **Two `Security` blocks for one role** — an appended block after a legitimate one | `CXER6608` | `soap-012` |
| 13 | **A password-form downgrade** — a `UsernameToken` carrying both a `PasswordText` and a `PasswordDigest`, letting the receiver be talked out of the digest | `CXER6609` | `soap-013` |
| 14 | **A `wsdl:import`, and a WSDL bomb** — a build-time fetch of whatever the document names, and a description over its bounds; a build-time XXE reads the *builder's* filesystem | `CXER6614`, `CXER6615`, `CXER6600` | `soap-014`, `soap-075`, `soap-076` |

---

## §6. Error codes

Band **`CXER6600–CXER6699`**, registered in `governance.md` §9.6 with this
spec — the `audit` precedent of #1422, the `connector` precedent of #1430 and
the `graphql` precedent of #1429, because every code below is asserted by a
corpus case that exists before the implementation. Allocated: `6600–6615`.
Reserved: `6616–6699`.

| Code | Symbolic | Raised when |
|---|---|---|
| `CXER6600` | `E_SOAP_PARSE` | the octets are not a well-formed XML document this reader accepts: a `DOCTYPE`, an undeclared namespace prefix, a non-UTF-8 declaration or octets, a duplicate attribute name, a character outside XML's `Char` production |
| `CXER6601` | `E_SOAP_ENVELOPE_INVALID` | the document element is not an `Envelope` in either version's namespace; no `Body`; a second `Body`; a `Header` after the `Body`; a child of `Envelope` that is neither |
| `CXER6602` | `E_SOAP_VERSION` | both envelope namespaces in one document; a version the caller declared and the document does not carry |
| `CXER6603` | `E_SOAP_BOUND` | the envelope is over the octet, depth, attribute, text, header-block or element bound, each counted before the work it bounds |
| `CXER6604` | `E_SOAP_MUST_UNDERSTAND` | a header block marked `mustUnderstand` and targeted at this node whose expanded name the caller did not declare understood |
| `CXER6605` | `E_SOAP_FAULT` | the canonical fault — carries `soap-code=`, `subcode=`, `reason=`, `node=`, `role=` and the `[detail]` child |
| `CXER6606` | `E_SOAP_FAULT_INVALID` | a `Fault` this reader cannot make canonical: no `faultcode`/`Code`, no `faultstring`/`Reason`, a 1.2 `Code/Value` outside the five, a `Fault` that is not the `Body`'s only child; or `fault` of an envelope carrying none |
| `CXER6607` | `E_SOAP_ADDRESSING` | no `Action`, two `Action`s, an envelope action disagreeing with the transport's, a `MessageID` that is not an absolute IRI, CR/LF/NUL in an addressing value |
| `CXER6608` | `E_SOAP_SECURITY_HEADER` | two `Security` blocks for one role; a `Security` block that is not a header block; a member this module neither builds nor reads |
| `CXER6609` | `E_SOAP_TOKEN_INVALID` | a `UsernameToken` with no `Username`; a `:digest` with no `Nonce` or no `Created`; both password forms in one token; a `Nonce` over its bound |
| `CXER6610` | `E_SOAP_TIMESTAMP` | `Created` after `Expires`; a window wider than the bound; an instant outside the window beyond the skew, against the supplied `$now`; an absent `Expires` where the caller required one |
| `CXER6611` | `E_SOAP_SIGNATURE_INVALID` | the signature does not verify, or the digest does not match the canonical octets of the node the `Reference` names; an envelope with no signature at `verify` |
| `CXER6612` | `E_SOAP_SIGNATURE_SCOPE` | the signature does not cover the `Body` — a `Reference` naming another node, a `wsu:Id` that occurs twice, no `Reference` or two, a `Body` with no `wsu:Id` at `sign`. **The wrapping class, and its own code** (I-7) |
| `CXER6613` | `E_SOAP_SIGNATURE_TRANSFORM` | a canonicalization or transform outside exclusive C14N — inclusive C14N, XPath, XSLT, `#STR-Transform` |
| `CXER6614` | `E_SOAP_WSDL_INVALID` | a WSDL this transform does not accept: a `wsdl:import`, an `rpc/encoded` binding, a port naming no binding, a binding naming no `portType` |
| `CXER6615` | `E_SOAP_WSDL_BOUND` | the WSDL is over its octet, node or operation bound |

Codes this module does **not** define, because another module already owns
them: `CXER45xx` (every HTTP refusal, TLS included), `CXER63xx` (every
connector-kit refusal), `CXER54xx` (`saml`'s own reader and canonicalizer
refusals, where its verbs are called directly), and `CXER37xx` (`crypto`'s —
`CXER3700` for a key or digest it will not use, `CXER3721` for a signing
argument, both propagated **unchanged** rather than re-coded here, `soap-062`).

---

## §7. Conformance

`conformance/stdlib/soap.cxd`, `[test-suite name=soap ring=1]`. Case ids
`soap-NNN`; the families below are the sections they grade. **The attack family
is FIRST in the file** because it was written first — this file's convention,
stated here rather than inherited (`conformance/stdlib/graphql.cxd` puts its
own last).

| Family | Section | Cases |
|---|---|---|
| the fourteen attack classes | §5.1 | `soap-001 … 014` |
| the envelope — both versions, one representation; the canonical form and its idempotence; the header block's targeting; the two refusals | §2.1, §2.2, §3.2, §3.3 | `soap-020 … 029` |
| the fault — two vocabularies, one reading; the normalization; the detail; the two outcomes; the four refusals | §2.3, §3.4 | `soap-030 … 039` |
| WS-Addressing — built and read, and the one action | §2.4 | `soap-040 … 045` |
| WS-Security — the `Timestamp`, the `UsernameToken` plain and digest, the `BinarySecurityToken`, the `Security` block's order | §2.5 | `soap-050 … 059` |
| the signature — the detached reference read, and every scope and transform refusal | §2.6, I-6, I-7 | `soap-060 … 067` |
| the WSDL — the service, the operation, the version from the binding, and the refusals | §2.7 | `soap-070 … 077` |

**While the module was unimplemented** the suite was `advisory` in
`conformance/gates.cxd` and every case was red by construction; the red list WAS
the implementation worklist. The module row is `enforced` since the commit that
landed the code, together with this page's `status` and this module's
`registry/modules.cxd` row, both `current`.

**Hermetic, with no live lane.** Every case is pure: no grant, no port, no store
URL, no `--manual-clock` and no listener. A module whose every def is Ring 1 has
nothing a live lane could add, which is the second half of what I-3 buys.

**One thing this corpus does not grade, named rather than left silent.** The
**signing** direction's byte-exact output waits on §1.3's landing, so `sign`
carries only the two refusals it decides from the document alone (`soap-061`,
`soap-062`). When the detached mode lands, its byte-exact case is minted against
an oracle outside this tree — the `crypto:xml-sign` precedent, where a signed
`AuthnRequest` is pinned against `xmllint --exc-c14n` and `openssl dgst`.

---

## §8. Capabilities

**None.** No def opens a socket, reads a file, writes a record or reads a clock,
so no def reaches an effect point and no grant admits or denies one. There is no
`CXER0271` lane in this corpus because there is no capability to deny.

The capabilities a SOAP call costs — `net` for the transport, `write` for the
kit's audit record, `clock` for its budget — are the connector kit's, charged
where they are spent (`connector.md` §11, §3.12.7).

---

## §9. Integration map — what `soap` owes each module, and what it refuses

This section RESTATES the rows of [`composition.md`](https://github.com/cx-home/cx-platform-xap/blob/main/spec/03-approved/platform/composition.md)
§2 that name `soap`, and `composition.md` §2 is normative for every relation
below (RULED: COMP-1).

| Module | Owes | Refuses | Carrier | Rows |
|---|---|---|---|---|
| [`connector.md`](https://github.com/cx-home/cx-platform-connector/blob/main/spec/03-approved/platform/connector.md) | `connector` → `soap`: the envelope built and read for both versions, the canonical fault the kit classifies, the action the record carries, the WS-Security header the gateway's posture declares, the signature's scope, and the WSDL its discovery and its ingest both read | open a socket, hold a handle, read a clock, resolve a credential from a handle, classify a retry or decide a wait — every one of those is the kit's, once (I-3, I-9) | in-process — the kit calls the codec | S-32 |
| [`saml.md`](saml.md) | nothing | re-implement the strict XML reader (§2.1 there) or the exclusive canonicalizer (§5 there), or re-decide the signature and digest roster (§6 there). This module CALLS them; a second copy of any of the three is a second opinion about what was signed | in-process — the codec calls the shipped functions | — |
| [`crypto.md`](crypto.md) | nothing | compute a digest, a signature or a verification itself. §3.8's primitives answer, `CXER3700`/`CXER3721` propagate unchanged, and §3.11's signer gains the detached mode §1.3 names — it is not rebuilt here | in-process — the codec calls the primitives | — |
| [`http.md`](https://github.com/cx-home/cx-platform-net/blob/main/spec/03-approved/platform/http.md) | nothing, in either direction | build a client, send a request, read a status, or configure TLS: a SOAP 1.1 fault arrives behind a 500 and this module never sees the 500 (§1.1, §3.5) | none — refused in both shapes | — |

---

## §10. Decisions, collected

### §10.1. Decisions already ruled, and where each is normative here

| Decision | What it ruled | Normative here |
|---|---|---|
| **1430-c** (owner, 2026-09-14) | the kit executes `kind=soap` over a new Ring 1 `soap` codec module — envelope, faults, WS-Security header construction over `http` — with this placement | the Placement paragraph, the whole of §1, §9 |
| **1430-d** (owner) | everything kind-specific is DECLARED by the adapter, and a connection's details stay first-class | §2.3's verbatim subcode and §2.5's reported nonce: this module reports, the kit decides |
| **1430-g** (owner) | every kind's section names its declarative description and its build-time pure transform to a package skeleton | §2.7's WSDL reader and §1.4's second consumer |
| **1430-e** (owner) | the v0.18 executable kinds, `soap` among them as #1456 | §1.4 |
| **1085-e** | CX ships no downstream consumer's name, product or vocabulary | §1.1's last paragraph |
| **CK-8** (#728) | the kit classifies; the directive decides and waits | I-9, §3.5, §4.4 |
| **CK-4b** (#728) | idempotency is never inferred | §2.7's last paragraph, `soap-077` |
| **S-8, S-4, S-5** (`saml`) | the module reads XML itself; exclusive C14N and the enveloped transform and nothing else; the signature and digest roster, SHA-1 refused for signing | §1.1, §2.6, §4.4 — reused by CITATION, never restated as this module's decisions |
| **1394-b** (`crypto`) | `xml-sign` is where a signature is produced, on the footing of `rsa-sign` | §1.3's landing: the detached mode is an option on that signer, not a signer here |
| **OL-15** | placement is decided before the spec | the Placement paragraph |
| **COMP-1** | every module page carries its own integration map | §9 |

### §10.2. The questions this document had to answer, the answer taken, and the trigger

| # | The question | The answer taken | Why, and what would change it |
|---|---|---|---|
| 1 | Two versions — two representations, or one? | **One** (I-2). Only `version=` differs, and only where the fault vocabulary and the binding do | a caller that branched on the version would be writing the check this module exists to hold once. It would be re-opened only by a version whose *envelope* differs, and neither does |
| 2 | Is a SOAP 1.1 `Fault` behind an HTTP **500** a transport failure or a fault? | **A fault** — but the decision is not made here, because this module never sees the 500. It answers the fault and `connector.md` §3.12.3 is where the 500 is refused as the classifier | I-9. It matters enough to name: the core's 5xx-retryable row would otherwise retry a permanent `Sender` fault forever |
| 3 | Where does the **signature scope** check live, and is it the same refusal as a bad signature? | Here, and **no** — `CXER6612` is its own code (I-7) | an operator who reads "signature invalid" for a wrapping attack rotates a key that was never the issue. The whole wrapping family lives in the gap between "it verified" and "that is what it verified" |
| 4 | Is the UsernameToken **digest** — which is SHA-1 — admitted? | Yes, and the reasoning is structural: it is not a digest over signed content, `crypto_digest_info` still carries no `sha1` row, and it is reached by a separate single-caller path. Minting a SHA-1 **signature** stays refused | §2.5. `saml.md` §6.1 makes the same distinction for SHA-1 inside OAEP. It would be re-opened by the profile itself changing, which is the only thing that could |
| 5 | Does this module **replay-protect** a nonce? | No. It answers the nonce and the instant; the window is `timestamp-check`'s and the dedup index is the kit's | I-3. A codec that held a nonce index would be a codec with state, on every profile, for every caller |
| 6 | Is **`wsdl:import`** followed? | No, `CXER6614` | it is a fetch, at build time, of whatever the document names. CK-4's reasoning one layer down. It would be re-opened only by a decision that also said who fetches and under what capability |
| 7 | Is **`rpc/encoded`** read? | No, `CXER6614` | SOAP encoding's multi-reference graph and `href` indirection are a second aliasing surface beside the one §5.1 already closes, and nothing has interoperated on it in twenty years |
| 8 | Can more than the `Body` be signed? | Not today (`CXER6612`) | one `Reference` is one statement about what was signed. §1.3 names the landing so the refusal is a line somebody drew rather than a thing nobody thought of |
| 9 | Does `emit`'s output equal the **canonical** octets? | **No**, and the document says so | a codec that assumed they were equal invites the reader to compare the wrong two things — the defect class XML-DSig is notorious for, and the reason `crypto.md` §3.11 says the same of its own signer |

### §10.3. What this document does NOT change, and flags instead

1. **`crypto.md` §3.11's signer is enveloped-only.** The detached `Reference`
   WS-Security needs is named as a landing (§1.3) with this module as its
   consumer. It is not specified here: it is `crypto`'s surface, it is one
   option on an existing verb, and it gets its own decision and its own corpus.
2. **`saml.md` §2.1, §5 and §6 are cited and never restated.** A sentence of
   this document that re-decided a reader rule, a canonicalization rule or an
   algorithm roster would be a second opinion; where this document needed one it
   cited instead.
3. **`connector.md` §2.2's style table** names this kind's style; §3.12 is where
   the style is registered, and this document states no kit rule.
4. **MTOM/XOP, WS-SecurityPolicy, XML Encryption of the Body and the server
   half** are named as landings (§1.3) and are not specified. Naming them is not
   scope; specifying them would be.

---

## §11. Completeness checklist

Every surface this document introduces has a section, a refusal and a graded
case family; a row with a blank cell is a defect in this document.

| # | Surface | Section | Refusal | Cases |
|---|---|---|---|---|
| 1 | the envelope, both versions, one representation | §2.1 | `CXER6601`, `CXER6602` | `soap-020 … 022`, `028`, `010`, `011` |
| 2 | an XML element, carried | §2.2 | — (total over what parses) | `soap-020`, `025` |
| 3 | the canonical form and its idempotence | §3.2 | — (total) | `soap-023`, `024` |
| 4 | a header block's targeting, and `mustUnderstand` | §2.2, §3.3 | `CXER6604` | `soap-009`, `025 … 027` |
| 5 | the fault, one reading of two vocabularies | §2.3 | `CXER6605`, `CXER6606` | `soap-008`, `030 … 032`, `035 … 039` |
| 6 | the two outcomes | §3.4 | — (total) | `soap-033`, `034` |
| 7 | WS-Addressing, and the one action | §2.4 | `CXER6607` | `soap-040 … 045` |
| 8 | the `Timestamp` and its window | §2.5 | `CXER6610` | `soap-007`, `054 … 057` |
| 9 | the `UsernameToken`, plain and digest | §2.5 | `CXER6609` | `soap-013`, `050 … 053` |
| 10 | the `BinarySecurityToken` | §2.5 | `CXER6609` | `soap-058` |
| 11 | the `Security` block and its order | §2.5 | `CXER6608` | `soap-012`, `059` |
| 12 | the signature's SCOPE | §2.6, I-7 | `CXER6612` | `soap-003 … 005`, `061`, `063`, `067` |
| 13 | the signature's transform | §2.6 | `CXER6613` | `soap-006`, `065`, `066` |
| 14 | the signature's verification, and the verified `Body` | §2.6, I-6 | `CXER6611` | `soap-060`, `064` |
| 15 | the WSDL, read | §2.7 | `CXER6614`, `CXER6615` | `soap-014`, `070 … 077` |
| 16 | the reader's bounds | §5 | `CXER6600`, `CXER6603` | `soap-001`, `002`, `029`, `076` |
| 17 | the fourteen attack classes | §5.1 | the fourteen rows | `soap-001 … 014`, `065 … 067`, `075`, `076` |
| 18 | capabilities | §8 | — (none) | — (nothing to deny) |
| 19 | the integration map | §9 | — | `composition.md` S-32 |

---

**End of `cx-stdlib/soap` §1–§11.**
