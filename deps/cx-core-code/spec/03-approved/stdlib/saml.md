# `cx-stdlib/saml` — SAML 2.0 assertion verification

```cx
[module-meta name=saml ring=1 tier=A status=current
  [standard ref='OASIS SAMLCore 2.0' title='Assertions and Protocols for the OASIS Security Assertion Markup Language (SAML) V2.0']
  [standard ref='W3C XMLDSIG-CORE1' title='XML Signature Syntax and Processing Version 1.1']
  [standard ref='W3C xml-exc-c14n' title='Exclusive XML Canonicalization Version 1.0']]
```

**Status:** Current

Normative reference for the `cx-stdlib/saml` sub-package. (RULED: S-0…S-7 plus S-8/S-9 — ledger/rulings_2026_08_29_saml_sp_1091.md, #1091.)

---

## §1. Scope

`cx-stdlib/saml` is the **verify core** of a SAML 2.0 service provider: XML-DSig verification and assertion validation, as a pure codec over the CXDM. It is the half of SAML that is identical for every deployment and dangerous to write twice.

It is the enterprise counterpart to [oidc.md](oidc.md). A platform that ships OIDC and not SAML hands every product built on it a choice between failing enterprise procurement and hand-rolling XML-DSig (RULED: S-0).

Owning this surface is the **safer** outcome, not the riskier one. The alternative to one pinned verifier is N verifiers in feature code, written by people solving a login problem, with no conformance corpus and no attack-class fixtures. That is the same reasoning that put `jwt-verify` in [crypto.md](crypto.md) rather than leaving features to check tokens themselves.

### §1.1. What is out of v1, and why

- **Request *signing*** (RULED: 1402-b). The **bindings are IN** — `acs-decode`, `redirect-encode` / `redirect-decode`, `authn-request`, and the Single Logout trio (§3.2, §3.3): S-6's blanket exclusion held only while nobody had written the decode. What an ACS receives is a form body whose `SAMLResponse` is base64 under the reader's byte bound and whose `RelayState` is capped at 80 bytes, and each of those three is a refusal a feature would otherwise re-derive — the recorded trigger, *"the first feature that needs to accept a real IdP POST"*, fired with S7. What stayed out was **producing a signature**, and the recorded trigger — *the first IdP that requires a signed request* — fired with the enterprise deployment surface: Ping and every federation deployment require one, and an SP cannot publish `AuthnRequestsSigned="true"` truthfully without one. RULED 1394-b brings signing in **without moving the signer here**: `opts.sign` carries the SP's signing key and the finished document goes to [`crypto:xml-sign`](crypto.md) §3.11 (§3.3). Unsigned emission remains the default for the `AuthnRequest`, which ADFS, Entra and Okta all accept; it is **refused** when the `[sp]` itself says `authn-requests-signed=true`, and for the two logout messages, which this module's own reader refuses unsigned.
- **An assertion-bearing `Response` over the HTTP-Redirect binding** (RULED: 1402-b, refusal (c)). Redirect signs the **query string** rather than the document, a placement §4.2's verify core cannot honour, and no IdP in scope emits it. POST is a `Response`'s only binding, refused on both the encode and the decode side (§3.2).
- **Metadata *signature* verification** (RULED: 1402-a). Metadata parsing and emission are **in** — `metadata`, `keys` and `sp-metadata` (§3.1): exchanging metadata is the one mechanism that turns four bespoke IdP onboardings into one configuration step, so S-6's blanket metadata exclusion is lifted by ruling. What stays out is verifying a `ds:Signature` carried **on** the metadata document. The trust anchor for a metadata signer is a federation concept (InCommon-style) that no single-tenant Entra / Okta / Ping / ADFS deployment uses, and the document is obtained from the administrator over TLS — the same posture RULED 1287-Q1 gives the certificate itself. A signature present is left in place and ignored. Revisit trigger, recorded: the first federation deployment.
- **Signing and IdP-side issuance** (S-6, amended by RULED: 1394-b). This is a service provider's verify path, and **nothing in this module produces a signature** — that half of S-6 is unchanged, and it is the point: a verify core that also minted signatures would be two surfaces sharing one reader, with the signing half able to move what the verifying half admits. What changed is that the signature now exists *somewhere*. **`crypto:xml-sign`** ([crypto.md](crypto.md) §3.11) is an enveloped XML-DSig signer — exclusive C14N, RSA-SHA256 or ECDSA-SHA256 chosen from the key, `KeyInfo` by reference — and it is built **on this module's own strict XML reader (§2.1) and exclusive canonicalizer (§5), the functions themselves rather than a second copy**. One implementation of C14N in the tree, not two: disagreement between two is the defect class XML-DSig is notorious for, and here the signer and the verifier cannot disagree about what was signed because they compute it with the same code. It lives in `crypto` on exactly the footing of `rsa-sign` and `jwt-sign` — handed key material, it writes octets, holds no state, owns no protocol — so the ownership line this bullet draws is intact, not relaxed.

  What that unlocks is the reason 1394-b ruled it in: a signed `AuthnRequest` and `LogoutRequest` (which Ping and every federation deployment require, and without which SP metadata cannot say `AuthnRequestsSigned="true"` truthfully), signed SP metadata, and an **in-tree identity provider that mints live, correctly-dated assertions** — which is what lets [sso.md](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) §9.4 grade the SAML **accept** path over the wire instead of against a stale fixture. That call is now wired into this module's emitters (§3.1, §3.3): `opts.sign` names the key, the emitter builds the document it always built, and the signer splices the `ds:Signature` in. Nothing in this file writes XML-DSig, and a caller that wants a different placement still calls `crypto:xml-sign` itself. IdP-side issuance stays out of this module for the reason it always was: what an identity provider mints is a document plus a call to that signer, not a new verb here — which is exactly what the in-tree identity provider (`scripts/sso_interop/idp.cx`) does to mint the live, correctly-dated assertions [sso.md](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) §9.4 grades the ACS **accept** path with.
- **Replay/one-time-use tracking.** Detecting a replayed assertion needs state, and state is the deployment's (its store, its clock skew policy, its tenancy). §4.3 returns the identifiers a caller needs to do it; the module holds nothing.
- **Evaluating a `ProxyRestriction`** (RULED: 1404-a). The element is **recognized** and evaluates **Valid**, and `Count` and its `Audience` children are read by nothing. That is not laxity: a `ProxyRestriction` bounds a relying party that **re-issues** the assertion onward to a further audience, and this module issues nothing at all — so the restriction is satisfied trivially, `Count="0"` (no re-issuance whatever) included. Recognizing it matters because the alternative is the §4.5 refusal below, and an assertion carrying a proxy restriction is an assertion a correct IdP sends. Revisit trigger, recorded: the first verb here that re-issues an assertion.
- **`Advice`** (RULED: 1404-a). Not read. SAML Core says a relying party **MAY** ignore it, and what it carries is the issuer's supporting material rather than a condition on this assertion — so reading it would add a surface with no refusal attached to it. It is not a `Conditions` child, so §4.5's rule does not reach it.
- **Holder-of-key and sender-vouches subject confirmation.** The Web SSO profile is `bearer`; the other two methods are declined (`CXER5411`).
- **SHA-1** (RULED: S-5). Refused by default, not unimplemented — and available under a loud per-deployment `opts.allow-sha1`, logged at every use (RULED: 1410-a). See §6.

**XML Encryption is IN, as of RULED: 1400-a / 1401-a** (#1400 / #1401 — `ledger/rulings_2026_09_11_saml_xml_encryption_1400_1401.md`). The revisit trigger this section recorded — *"the first IdP that will not send plaintext assertions over TLS"* — fired: ADFS and Entra tenants enforce assertion encryption by security policy. `verify` decrypts `EncryptedAssertion`, `EncryptedID` and `EncryptedAttribute` when the caller supplies `opts.decryption-keys` (§2.3, §4.3), and answers `CXER5413` naming the encrypted element when they do not. Two algorithm families stay out, each with its trigger:

- **`xmlenc#tripledes-cbc`** — refused as a decision, with no opt-in (`CXER5405`): a 64-bit block is Sweet32-vulnerable on any long-lived key, and no IdP this module is built for defaults to it.
- **Symmetric key wrap** (`xmlenc#kw-aes128/192/256`, `#kw-tripledes`) — declined in v1 (`CXER5405`): SAML IdPs use RSA key transport, and a wrap key has to reach the SP by some channel this module does not define. Revisit trigger: the first IdP metadata advertising key-wrap only.
- **`xmlenc#rsa-1_5`** is refused by default and available under a loud per-deployment `opts.allow-rsa-1_5`, logged at every use (§6).

## §2. The value model

### §2.1. The module reads XML itself (RULED: S-8)

`verify` takes the **raw XML octets**, not a pre-parsed document, and parses them with a reader that lives in this module.

That is a deliberate departure from reusing `cx.parse_xml`, and the reason is the whole correctness story. XML-DSig verifies a digest over the *canonical octets* of a subtree. Any parse that does not preserve the infoset produces canonical octets that differ from what the IdP signed, and every signature fails — or worse, a permissive implementation "fixes" the difference and verifies things it should not. `cx.parse_xml` is a **data-oriented importer** and is correct as that: it strips ignorable whitespace, autotypes lone text runs, and tolerates duplicate attribute names. All three are wrong here.

So the module's reader preserves, exactly:

- every text run verbatim, with no autotyping and no trimming;
- **whitespace-only text nodes**, including between elements — they are part of the signed octet stream;
- attribute **order** as authored, and attribute values before normalization collapse;
- comments and processing instructions as nodes;
- namespace declarations as authored, with expanded names resolved alongside.

And it **refuses** what XML 1.0 makes ill-formed rather than tolerating it (RULED: S-9) — duplicate attribute names first among them, since duplicate `ID` is one of the attack classes §8 pins. (The core parser's tolerance of duplicates was #1104, closed 2026-08-31; the module refuses on its own reading regardless, because S-9 makes well-formedness this module's decision, not an inherited one.) The reader also refuses, as `CXER5400`:

- a `DOCTYPE` — SAML has no DTD, and an internal subset is where entity expansion and external-entity attacks live; no entity beyond the five predefined ones and numeric character references is ever expanded;
- an XML declaration naming an encoding other than UTF-8, and octets that are not UTF-8;
- an undeclared namespace prefix on an element or attribute;
- unbalanced or mis-nested tags, an unquoted attribute value, a character outside the XML `Char` production.

What survives the reader is what XML 1.0 §2.11 leaves after line-end normalization and §3.3.3 attribute-value normalization — the same octets every conforming XML processor hands its application, which is what makes the canonical form reproducible.

**The reader is bounded, and the deployment sets the bounds (RULED: 1410-c).** An ACS endpoint is unauthenticated by construction — anyone who can reach the host can post a document at it — and the `DOCTYPE` refusal closes entity expansion without closing a very large or a very deeply nested document. So the reader carries four bounds, each an `opts` key on the verb that reads (`verify`, `canonicalize`, `metadata`) and each with a default a real IdP is nowhere near:

| opts key | default | bounds |
|---|---|---|
| `max-bytes` | 1 MiB (1048576) | the octets handed to the reader, checked before they are decoded, scanned or copied |
| `max-depth` | 64 | element nesting, checked on the way **into** an element |
| `max-attributes` | 256 | attributes on one element, checked as each is appended |
| `max-text-bytes` | 256 KiB (262144) | one text node's run, checked as it grows |

Each is enforced **before the allocation it governs** — a bound enforced after the fact is not a bound — and each refusal is `CXER5414` **naming the bound that was hit and the key that moves it**. The same bounds apply to decrypted octets (§4.3): a plaintext an attacker chose is exactly as attacker-reachable as one they posted. A bound that is not a positive integer is the caller's own error, `CXER5408`.

`CXER5414` is deliberately not `CXER5400`. These are the `smtp`/`imap` kind of limit — **about the peer's behaviour, not about one message's syntax** — and the document that hits one may be perfectly well-formed. `scim.md` §336 tells the deployment to bound the request body before parsing it; this is the same instruction, honored inside the reader rather than delegated to the caller.

### §2.2. What the reader produces is ordinary CXDM

The reader emits `element` values. A verified assertion is a path-addressable CX element like any other, so a feature reads it with CXPath and nothing is translated between the wire and the value. Owning the reader buys fidelity; it does not buy a private data model.

### §2.3. Keys and expectations ride in `opts`

Verification keys are `crypto` public-key elements (§6), passed as a sequence so an IdP mid-rotation with two published certificates verifies under either. **Decryption** keys ride in `opts.decryption-keys` — a sequence of `[rsa-private-key n= e= d= …]` elements or private RSA `[jwk]`s, tried in turn the same way, so an SP mid-rotation with two encryption certificates reads under either. `opts.allow-rsa-1_5` and `opts.allow-sha1` are the two booleans here, and each is true-or-nothing (§6). The four reader bounds — `max-bytes`, `max-depth`, `max-attributes`, `max-text-bytes` — ride `opts` too (§2.1), because the size a deployment will read is the deployment's decision and not the sender's. Everything a check needs — `audience`, `issuer`, `recipient`, `in-response-to`, `destination`, `now`, `leeway` — is an `opts` key, because a pure verb cannot read a clock or a config. A check whose `opts` key is absent is **not run**, except `now`, which `validate` requires (§4.5).

The options key set is closed: a key a verb does not take is refused by name with `cx-err:CXER5408` (README §4.1; cx-private#1812, case `saml-207`; RULED: GAPS-1). Each verb takes the keys this document gives it — `canonicalize`: `id`, `prefix-list`; `verify`: `decryption-keys`, `allow-sha1`, `allow-rsa-1_5`; `assertion`: `issuer`, `in-response-to`, `destination`, `strict`; `validate`: `now`, `leeway`, `issuer`, `audience`, `recipient`, `in-response-to`, `strict`, `idp-initiated`; `attributes`, `name-id`: none; `claims`: `attrs`; `metadata`: `now`; `sp-metadata`: `id`, `valid-until`, `cache-duration`, `sign` and `xml-sign`'s `key-info`, `certificate`, `key-name`, `digest`, `inclusive-ns`; `redirect-encode`: `relay-state`; `authn-request`, `logout-request`, `logout-response`: `id`, `issue-instant`, `destination`, `sign` and the same five `xml-sign` keys, plus `name-id-format`, `allow-create`, `force-authn`, `is-passive`, `requested-authn-context` / `name-id`, `name-id-format`, `session-index`, `reason` / `in-response-to`, `status` respectively; `logout-parse`: `issuer`, `in-response-to`, `allow-sha1` — and every verb that reads a document (`canonicalize`, `verify`, `metadata`, `acs-decode`, `redirect-encode`, `redirect-decode`, `logout-parse`) also takes the four reader bounds of §2.1.

**`opts.strict` — the login-surface reading (RULED: 1397-a).** The sentence above is the whole trouble with a lenient reading on a login: *a check whose `opts` key is absent is not run*, and neither is a check whose **document** carries nothing to check. An assertion with no `Conditions/@NotOnOrAfter`, a bearer `SubjectConfirmation` with no `SubjectConfirmationData`, or a `SubjectConfirmationData` with no `Recipient` passes every check there is, because there is nothing there to fail. `opts.strict` (a boolean, true-or-nothing) turns those absences into refusals, and refuses a supplied option the document's **signature placement** cannot honour instead of ignoring it — see §4.4 and §4.5 for the arms and their codes. `opts.idp-initiated` (a boolean) declares that no `AuthnRequest` was sent, and under `strict` a confirmation that answers one is then refused: an unsolicited response must not answer a request.

`strict` is **opts-gated here and set by the login surface**: these verbs are a codec, and a caller composing SAML outside a login reads exactly what it read before. `session:attach-saml` always passes `strict: true` and offers no way to turn it off (`session.md` §2.2) — that is where the security default belongs, because that is the verb that mints a session.

## §3. Public function surface

| Verb | Signature | Purity | Summary |
|---|---|---|---|
| `canonicalize` | `(xml::string, opts::map {}) -> string` | pure | Exclusive C14N octets of a document, or of the element `opts.id` names; `opts.prefix-list` is an `InclusiveNamespaces` `PrefixList`. |
| `verify` | `(xml::string, keys::[sequence element], opts::map {}) -> element` | pure | Verify XML-DSig and return **the verified subtree**. |
| `assertion` | `(verified::element, opts::map {}) -> element` | pure | The single `Assertion` **within** a verified subtree, after the `Response`-level checks (§4.4). |
| `validate` | `(assertion::element, opts::map {}) -> element` | pure | Check `Issuer`, `Conditions` and `SubjectConfirmationData` (§4.5); return the validated assertion. |
| `attributes` | `(assertion::element, opts::map {}) -> map` | pure | The `AttributeStatement` as a map: `Name` → the sequence of its values. |
| `name-id` | `(assertion::element, opts::map {}) -> map` | pure | The `Subject`'s `NameID`: `value`, `format`, and its qualifiers when present. |
| `claims` | `(assertion::element, opts::map {}) -> element` | pure | The assertion projected onto the `[claims …]` value `crypto:jwt-verify` yields (§4.6). |
| `metadata` | `(xml::string, opts::map {}) -> element` | pure | One `md:EntityDescriptor` read into the `[entity …]` a deployment configures from — roles, endpoints, NameID formats, and keys with their validity windows (§3.1). |
| `keys` | `(entity::element, use::string 'signing') -> [sequence element]` | pure | The role's public-key elements for a use, as the sequence `verify` takes; `signing` and `encryption` each include a use-less `KeyDescriptor` (§3.1). |
| `sp-metadata` | `(sp::element, opts::map {}) -> string` | pure | Our own `md:EntityDescriptor` XML, in schema order and byte-deterministic (§3.1). |
| `acs-decode` | `(form-body::string, opts::map {}) -> map` | pure | The ACS POST's form body read into `{response, relay-state}` (§3.2). |
| `redirect-encode` | `(message::string, opts::map {}) -> string` | pure | A request or logout message as an HTTP-Redirect query string (§3.2). |
| `redirect-decode` | `(query::string, opts::map {}) -> map` | pure | The same query string read into `{param, message, relay-state}` (§3.2). |
| `authn-request` | `(config::element, opts::map {}) -> string` | pure | An `AuthnRequest` in schema order, byte-deterministic; signed through `crypto:xml-sign` when `opts.sign` names the SP key (§3.3). |
| `logout-request` | `(config::element, opts::map {}) -> string` | pure | A **signed** `LogoutRequest` in schema order (§3.3). |
| `logout-response` | `(config::element, opts::map {}) -> string` | pure | The **signed** answer to a `LogoutRequest` (§3.3). |
| `logout-parse` | `(xml::string, keys::[sequence element], opts::map {}) -> map` | pure | An incoming logout message, **signature verified** (§3.3). |

Every verb is pure: no I/O, no clock, no capability (RULED: S-6) — `crypto:xml-sign` is pure too (it reads no clock and draws no entropy), so the signed emitters stay pure and byte-deterministic. A whole SAML exchange replays in a fixture.

**There is no `parse` verb, and that is the point.** The only verb in this module that yields a SAML element is `verify`, so nothing here ever hands a caller an unverified assertion. (A caller can still parse XML with the core reader and pass the result to `validate`; that is the caller misleading itself, and it is not the class this module closes. The class it closes is the one where the IdP-side *document* is the adversary — §4.1.)

`attributes` always maps a `Name` to a **sequence** of strings, one per `AttributeValue`, even when there is one. A shape that changes with the count is how a `groups` attribute with one member breaks the code that handled two. Attributes repeated by `Name` merge in document order. `name-id` returns `{value, format}` plus `name-qualifier`, `sp-name-qualifier` and `sp-provided-id` when the element carries them; an absent `Format` is SAML's own default, `urn:oasis:names:tc:SAML:1.1:nameid-format:unspecified`.

### §3.1. Metadata exchange (RULED: 1402-a)

Metadata is read with **this module's reader** (§2.1), not with `cx.parse_xml`: a document fetched from a URL is attacker-reachable input, and the data importer tolerates duplicate attributes, autotypes text and strips whitespace — a certificate body split across lines is precisely what it would mangle. So a `DOCTYPE`, a duplicate attribute name or a non-UTF-8 declaration is `CXER5400` at this door too. Elements are matched by **expanded name** — `md` is `urn:oasis:names:tc:SAML:2.0:metadata`, `ds` is `http://www.w3.org/2000/09/xmldsig#` — never by the prefix the document happens to use.

**`metadata`** reads one `md:EntityDescriptor` and yields

```
[entity entity-id="…" valid-until=<datetime> cache-duration="…"
  [idp want-authn-requests-signed=false
    [sso binding="urn:…:HTTP-Redirect" location="…"]…
    [slo binding="…" location="…"]…
    [name-id-format "urn:…:persistent"]…
    [key use=signing not-before=<datetime> not-after=<datetime> [rsa-public-key n= e=]]…]
  [sp authn-requests-signed=false want-assertions-signed=true
    [acs binding="…" location="…" index=0 default=true]… [slo …]… [name-id-format …]… [key …]…]]
```

Either role, or both; a document carrying **neither** `IDPSSODescriptor` nor `SPSSODescriptor` has no SAML role to configure from and is **`CXER5412`**. An `EntitiesDescriptor` is admitted only when it holds exactly one `EntityDescriptor` — picking among several is how the wrong entity gets trusted, the §4.2 rule one layer out — and is otherwise `CXER5412`. `cache-duration` is reported as the document's own `xs:duration` lexical form, because that type's year and month components have no fixed length and therefore no faithful CX `duration` image.

Every `KeyDescriptor` becomes a `[key]`. A `KeyDescriptor` with **no** `use` is both signing and encryption (SAML Metadata §2.4.1.1) and carries `use=both`. The key element inside is what `crypto:certificate-key` yields for the `ds:X509Certificate` body with whitespace stripped, so the result feeds `verify` unchanged, and `not-before` / `not-after` come from `crypto:certificate-validity` over the same octets. A certificate that does not parse is `CXER5412` **naming the key's index** — never skipped, because a silently dropped key is a rotation that stops working with no diagnostic.

**`opts.now`** (optional; the verb still reads no clock) is where certificate expiry is checked: supplied, a `use=signing` or `use=both` key whose certificate is outside its window at `now` is `CXER5412` naming the key and its `not-after`. This is RULED 1410-b's *configuration-time* expiry check and this is the only place the module performs it — never inside `verify` (§9). Without `now`, the windows are reported and nothing is refused.

**`keys`** answers the key elements of a role for a use — `signing`, which includes `use=both`, or `encryption`, which also includes it — as the sequence `verify` takes. It exists so the common call is one line and so nobody writes the `both` rule by hand. It accepts the `[entity …]` or either role element; `use` outside those two names is the caller's own error, `CXER5408`.

**`sp-metadata`** takes

```
[sp entity-id="https://rp.example" authn-requests-signed=false want-assertions-signed=true
  [acs binding=HTTP-POST location="https://rp.example/saml/acs" index=0 default=true]
  [slo binding=HTTP-Redirect location="…"]?
  [name-id-format "urn:oasis:names:tc:SAML:1.1:nameid-format:emailAddress"]?
  [signing-certificate "<PEM | base64 DER>"]? [encryption-certificate "…"]?]
```

and emits the `md:EntityDescriptor` XML string **in schema order** — `KeyDescriptor`, `SingleLogoutService`, `NameIDFormat`, `AssertionConsumerService` — with `md:` and `ds:` declared on the root and the schema-required `protocolSupportEnumeration` on the role. Bindings are accepted as `HTTP-POST` / `HTTP-Redirect` / `HTTP-Artifact` or as the full URN, and always emitted as the URN; certificates are emitted as the bare base64 body with PEM armor stripped. `opts.valid-until` (a datetime) and `opts.cache-duration` (a duration, or an `xs:duration` string carried verbatim) are emitted when given. A missing `entity-id`, no `[acs]`, or a binding outside the three is `CXER5408` — the caller's. The emitter is **deterministic**: equal input, byte-identical output, which is what lets §8 pin it byte-for-byte and what an administrator diffing two exports needs.

**`opts.id` and `opts.sign` — signed SP metadata** (RULED: 1394-b). `opts.id` is emitted as the descriptor's `ID`, immediately after `entityID`; it is an `xs:ID`, so the same NCName rule §3.3 enforces applies and anything else is `CXER5408`. `opts.sign` signs the document through [`crypto:xml-sign`](crypto.md) §3.11, exactly as §3.3's messages are signed, with the signature as the **first child** — the metadata schema's own particle order, which the signer knows by expanded name. `opts.sign` without `opts.id` is `CXER5408`: an enveloped signature's `Reference` is `URI="#<ID>"`, and a descriptor carrying no `ID` has nothing for it to name. During a rotation window the `[sp]` carries **two** `[signing-certificate]` children and publishes both with `use="signing"`, so the IdP accepts a request signed with either; the document is signed with the **first**, which is `active` (sso.md §3.4), and `key-info: :x509` with no explicit `certificate` publishes that same one rather than asking for it twice.

### §3.2. The bindings (RULED: 1402-b)

Binding decode is where an unauthenticated peer's octets first become a document, so the refusals here are the ones a feature would otherwise re-derive at four IdPs.

**`acs-decode`** reads the `application/x-www-form-urlencoded` body an Assertion Consumer Service receives — with [`url:query-parse`](url.md) §3.3, the very function `cx-stdlib/url` exposes and never a second parser — and yields

```
{response: "<samlp:Response …>", relay-state: "…"}
```

- `SAMLResponse` is required. Absent, empty, or **present twice** is `CXER5415`: two `SAMLResponse` parameters in one body is HTTP parameter pollution, and there is no rule that picks one (the §4.2 "one, or none" rule, one layer out).
- The reader's **byte bound applies before decoding**. The decoded length is computed from the encoded length and compared against `opts.max-bytes` (§2.1), so a document past the bound is refused with `CXER5414` **without the allocation it would need** — the 1410-c rule that a bound enforced after the fact is not a bound.
- The base64 tolerates **CR and LF only**, never `SPACE` or `TAB`. A space in this position is almost always a `+` that reached the form decoder unescaped, and folding it away would produce a document whose signature then fails with `CXER5402`, sending the operator to check an IdP signing configuration that is correct. Non-base64 is `CXER5415`.
- **`RelayState` is a KEY, never a URL.** It is returned as an opaque string and capped at **80 bytes**, the SAML binding specification's own limit; over it is `CXER5415`. That cap is not incidental — it is *why* the return-to cannot ride in `RelayState` at all. The deployment parks the return-to in the session pending table under the `AuthnRequest` id and `RelayState` carries that id, so a `RelayState` that is not a parked key is refused by the route and **there is no open redirect to build** (§9).

The HTTP route that calls `acs-decode` is the deployment's; this verb is pure and reads no request.

**`redirect-encode` / `redirect-decode`** are the HTTP-Redirect binding: raw DEFLATE ([bytes.md](bytes.md) §3.6.1) → base64 → percent-encoded query string, and back. The parameter is chosen by **the message**, not by the caller — `SAMLRequest` for an `AuthnRequest` or a `LogoutRequest`, `SAMLResponse` for a `LogoutResponse` — because getting it wrong produces a peer that silently ignores the message. `RelayState` rides along under the same 80-byte cap.

**The Redirect binding carries requests and logout messages and nothing else.** An assertion-bearing `samlp:Response` is `CXER5415` on **both** sides, with its own sentence rather than a generic one, because it is the thing an integrator will try: Redirect signs the query string rather than the document, which is a placement §4.2 cannot honour, and POST is a `Response`'s only binding. A document element outside the three admitted messages is `CXER5415` too.

`redirect-decode` is **bounded on the inflated length** by `opts.max-bytes` (1 MiB by default): 2 MiB of one byte fits in a 2 KiB query string, and this door is unauthenticated by construction. Over the bound, bad base64, a stream that is not raw DEFLATE, trailing bytes after it, both parameters at once, and neither parameter are each `CXER5415`.

`redirect-encode` is **not** byte-pinnable and is not pinned: DEFLATE output is an encoder's choice and two conforming encoders disagree. What §8 pins is the round trip, plus a decode of a stream an independent implementation produced.

Neither verb signs. `SigAlg` and `Signature` query parameters are not emitted and are not read — the module produces no signatures (§1.1), and a signature it cannot produce is one it must not claim to check.

### §3.3. The messages this SP sends, and the logout messages it reads (RULED: 1402-b)

All three emitters take the **same `[sp …]` element `sp-metadata` takes** (§3.1), so an entity id and an ACS URL are configured once rather than in two places that can drift. All three are **deterministic**: equal input, byte-identical output — signature included, because RSA PKCS#1 v1.5 is deterministic by construction and ECDSA's `k` is RFC 6979 ([crypto.md](crypto.md) §3.8).

**Signing, and where it lives** (RULED: 1394-b). None of these verbs writes XML-DSig. `opts.sign` names the SP's signing **private** key — an `[rsa-private-key …]` or an `[ec-private-key …]`, the `active` one during a rotation window (sso.md §3.4) — and the finished document goes to [`crypto:xml-sign`](crypto.md) §3.11, which splices one enveloped `ds:Signature` in after `Issuer`, over the message's own `ID`. S-6 is intact: the verify core stays a verify core and calls a primitive, and because that primitive reads the octets with **this module's** reader and canonicalizes with **this module's** exclusive canonicalizer, the signing half and the verifying half cannot disagree about what was signed. `xml-sign`'s other options ride through under their own names — `key-info`, `certificate`, `key-name`, `digest`, `inclusive-ns` — so there is one vocabulary for a signature in this tree and not two. `opts.id` is **not** among them: the element signed is always the message the verb just emitted.

**What must be signed, and what is refused.**

- An **`AuthnRequest`** may be unsigned — ADFS, Entra and Okta all accept one by default — but an `[sp authn-requests-signed=true]` with no `opts.sign` is **`CXER5417`**. That flag is what `sp-metadata` publishes to the IdP; an SP whose metadata promises signed requests and then sends an unsigned one is rejected at the IdP with a message the operator cannot act on.
- A **`LogoutRequest`** and a **`LogoutResponse`** require `opts.sign`; without it they are `CXER5417`. The rule is `logout-parse`'s below, read from the other side: this module refuses an unsigned logout message on the way **in**, and an emitter that produced a document its own reader must refuse would be a shortfall rather than an option. There is no lenient mode here either.
- `opts.sign` that is not an `[rsa-private-key …]` or an `[ec-private-key …]` is `CXER5408`, the caller's own error about a SAML option. A **malformed** key of either kind reaches `crypto` and comes back as its own `CXER3700`, unchanged — this module does not restate crypto's answers.

`opts.id` and `opts.issue-instant` are **required**, on every emitter. These verbs are pure — no clock, no randomness — so a default would be the module inventing a value the deployment has to be able to correlate against its own pending-request table. `opts.id` must be an XML **NCName**, which is what `xs:ID` makes a SAML `ID`: an id drawn from a bare UUID or a counter starts with a digit, and every schema-validating IdP rejects the document with a message that does not say why. Either absence, or an id that is not an NCName, is `CXER5408`.

**`authn-request`** emits, in schema order, `saml:Issuer` then `samlp:NameIDPolicy`, with `ProtocolBinding` fixed to HTTP-POST and `AssertionConsumerServiceURL` taken from the `[sp]`'s default HTTP-POST `[acs]` (else its lowest `index`). An `[sp]` carrying no HTTP-POST `[acs]` is `CXER5408`. `opts.destination`, `opts.name-id-format`, `opts.allow-create`, `opts.force-authn` and `opts.is-passive` are emitted when given and omitted when not. `opts.requested-authn-context` — an `AuthnContextClassRef` URI — emits a `samlp:RequestedAuthnContext Comparison="exact"` naming that class after the `NameIDPolicy`, the step-up request of [`sso.md`](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) §6.2 (GAPS-1; `saml-208-authn-request-carries-requested-authn-context`).

**`logout-request`** emits `saml:Issuer`, the `saml:NameID` (`opts.name-id`, required; `opts.name-id-format` when given) and `samlp:SessionIndex` (`opts.session-index` when given), with `opts.destination` and `opts.reason` as attributes. `SessionIndex` is what makes the logout single-**session** rather than a logout of every session that `NameID` ever had.

**`logout-response`** emits `saml:Issuer` and `samlp:Status`; `opts.in-response-to` is required (a `LogoutResponse` that names no request is one the peer cannot match to anything it sent) and `opts.status` defaults to `Success`.

**`logout-parse`** reads an incoming `LogoutRequest` or `LogoutResponse` and yields

```
{kind: "LogoutRequest", id, issue-instant, issuer, destination,
 name-id, name-id-format, session-index: ("…"), reason}
{kind: "LogoutResponse", id, issue-instant, issuer, destination,
 in-response-to, status}
```

`session-index` is **always a sequence**, even for one — the same rule `attributes` follows, for the same reason. Keys whose element or attribute is absent are absent.

**A logout message MUST be signed** (RULED: 1402-b, refusal (d)), and the signature must be on the message itself — the only admitted position for a document with no `Assertion` in it (`saml-178`, `saml-206`). An unsigned `LogoutRequest` is a **forced logout of any user by anyone who learns a `NameID`**: a denial of service that needs no credential and leaves no trace at the IdP. An unsigned `LogoutResponse` lets anyone convince the SP that a logout it started succeeded when it did not. There is no lenient mode and no opt-in.

The check is the **same code `verify` runs**, over the keys the deployment already holds from `metadata` (§3.1), so its refusals keep their own codes: `CXER5402` still says the key is wrong or the bytes moved, `CXER5403` still says the signature is in a position that is not admitted. `CXER5416` is reserved for what is specific to logout — a document that is not a logout message, an unsigned one, and an **unmatched** one: `opts.in-response-to`, when supplied, must equal the `LogoutResponse`'s own, because accepting an answer to a request this caller never sent would close the wrong logout. `opts.issuer` is checked as elsewhere (`CXER5410`).

Matching the session by `SessionIndex` / `NameID` and detaching it is the **deployment's** route; everything either side of that is here.

## §4. `verify` — the verified node IS the consumed node (RULED: S-3)

### §4.1. The invariant

`verify` does **not** return a boolean beside a document. It returns the verified subtree itself, and every downstream verb consumes only what `verify` returned.

This is the module's central property and the reason it is worth owning. Signature wrapping — in all of its variants — ultimately exploits one shape: a caller holding a "valid" answer that it obtained from one node, and then reading a *different* node. An API that never yields a bare "valid" cannot be used that way.

The chain is closed at both ends:

- `verify` yields only the subtree its verified `Reference` resolved to.
- `assertion` selects an `Assertion` **from within** that subtree, so an assertion that was not covered by the signature is unreachable.
- `validate`, `attributes` and `name-id` take an assertion, which can only have come from `assertion`.

### §4.2. Which element is authoritative (RULED: S-2)

An element is authoritative **iff it is the verified subtree or a descendant of it.** Stated as a rule rather than left to traversal order, with a fixture for each arm:

| Document | `verify` returns | `assertion` then yields |
|---|---|---|
| Signed `Response` wrapping an unsigned `Assertion` | the `Response` | the `Assertion` — it is a descendant, so it is covered |
| Unsigned `Response` containing a signed `Assertion` | the `Assertion` | that `Assertion` |
| Both signed | the `Response` — both signatures must verify | the `Assertion` within it |
| Signed `Assertion` relocated, attacker `Assertion` inserted | *refusal* — §8 | — |

`assertion` refuses a subtree carrying no `Assertion` (`CXER5401`), and refuses one carrying **more than one** (`CXER5403`) rather than picking. Picking is how the wrong assertion gets consumed.

**Where a signature may sit.** A `ds:Signature` is admitted in exactly two positions: as a child of the document element (a `Response`, or an `Assertion` sent bare), or as a child of an `Assertion` that is itself a child of the document element. It must be **enveloped** — its one `Reference` must resolve to its own parent. A signature anywhere else, or one whose reference names any element but its parent, is `CXER5403`: that shape has no honest reading, and it is the shape every wrapping variant takes.

**Every signature present must verify.** A document carrying two signatures, one good and one bad, is not half-trustworthy; the bad one is `CXER5402` even when the good one covers everything. Nothing is ever skipped because something else verified.

**What lies outside the verified subtree must be nothing that looks consumable.** When the document element is unsigned and `verify` returns a signed `Assertion`, every other `Assertion` in the document is content the signature does not cover and no verb will ever read. `verify` refuses it (`CXER5403`) rather than leaving it inert: an IdP does not send unsigned assertions beside a signed one, and an attacker does. Two signed `Assertion`s under an unsigned `Response` are refused the same way — there is no rule that picks one. (An unsigned `Response`'s `Status`, `Destination` and `InResponseTo` are unsigned data; §4.4 does not read them.)

### §4.3. Verification steps

1. Parse the octets with the §2.1 reader. Ill-formed input is the sender's fault: `CXER5400`. A document element that is neither a SAML 2.0 `Response` nor an `Assertion` is `CXER5400` too.
2. Collect every `ds:Signature` in the document and check each one's position against §4.2 (`CXER5403`). None at all is `CXER5401`.
3. For each signature, read its `SignedInfo`. Refuse a `CanonicalizationMethod` that is not exclusive C14N, and any `Transform` beyond enveloped-signature + exclusive C14N — loudly, never best-effort (§5, `CXER5404`). A `Reference` with no canonicalization transform is inclusive C14N by XML-DSig's default, and is refused on the same grounds.
4. Refuse a `SignatureMethod` or `DigestMethod` outside §6 (`CXER5405`).
5. Resolve the one `Reference`'s `URI` — `#id` against the **`ID`** attribute, the SAML identifier and no other spelling (`Id`, `id`, `xml:id` do not resolve) — to an element. **Exactly one** match is required: zero or more-than-one is `CXER5403`, which is where duplicate-`ID` wrapping dies. The match must be the signature's parent (§4.2). A `SignedInfo` with more or fewer than one `Reference` is `CXER5403`.
6. Apply the enveloped-signature transform (remove this `Signature` subtree — only this one), canonicalize, digest, and compare against `DigestValue` in constant time. A mismatch is `CXER5403`.
7. Canonicalize `SignedInfo` in its document context and verify `SignatureValue` over it against `keys`, via `crypto` (§6). No key verifying is `CXER5402`, and that refusal **names what the document's `ds:KeyInfo` carried and the thumbprints of the supplied keys**, so the rotation it usually is can be read off the message (§9). `KeyInfo` is still never consulted for key **selection** (§9).
8. Return the outermost verified element: the document element when it is signed, else the one signed `Assertion` — with the namespace declarations exclusive C14N renders in it materialized as `xmlns` attributes, at the apex and on every descendant that needs one, so the value stands on its own: the same bindings the digested octets carry, and a CXPath step such as `//saml:Attribute` resolves against it without the `Response` it was cut from.

**XML Encryption, interleaved (RULED: 1400-a).** Encryption is detected **before** step 2 — a walk for `EncryptedAssertion` / `EncryptedID` / `EncryptedAttribute` runs first, and with no `opts.decryption-keys` the answer is `CXER5413` naming which element is encrypted. That ordering is the whole of #1401: an unsigned `Response` carrying an encrypted, internally-signed assertion has no visible `ds:Signature`, so the signature search would otherwise report `CXER5401` and send the operator to check an IdP configuration that is correct. With keys, the steps run in this fixed order and no other:

1. Every **visible** signature verifies, over the document **as delivered** — a signed `Response` is verified over the *ciphertext* it carries. This is why decryption cannot be a separate verb the caller sequences: only `verify` can order it.
2. Each `EncryptedAssertion` decrypts. Its `xenc:EncryptedKey` is resolved inline under `ds:KeyInfo`, through a `ds:RetrievalMethod URI="#id"`, or from a sibling `EncryptedKey` whose `xenc:ReferenceList/xenc:DataReference` names this `EncryptedData` — the three shapes the wire uses. The content key is RSA-unwrapped, the `CipherValue` decrypted (§6), and the plaintext octets parsed with the §2.1 reader **in the in-scope namespace context of the element being replaced** (XML-Enc §4.3): an assertion encrypted inside a `Response` carries no `xmlns:saml` of its own, and splicing a synthetic declaration into the octets would change the very bytes its enveloped signature digests. The `Assertion` is spliced where the `EncryptedAssertion` stood.
3. The decrypted assertion's **own** signatures verify, against the spliced document — and only those; re-checking the outer signature against the plaintext would correctly fail. An unsigned decrypted assertion under an unsigned `Response` is `CXER5401`, exactly as a plaintext one is: **decryption is not authentication**.
4. Inside the verified subtree, each `EncryptedID` decrypts to its `NameID` and each `EncryptedAttribute` to its `Attribute`, spliced in place. This happens **after** verification because the signature covers the ciphertext, not the plaintext.
5. A fully-plaintext verified subtree comes back. `assertion`, `validate`, `attributes`, `name-id` and `claims` are unchanged — they never see ciphertext, and a decrypted assertion reads exactly as a plaintext one.

A decryption that cannot be completed — no supplied key unwraps the `EncryptedKey`, or the content does not decrypt — is `CXER5413`, the decryption analogue of `CXER5402`: the key is wrong, or the ciphertext is not what was sent. An algorithm outside §6 is `CXER5405`, as for signatures.

A digest mismatch and a signature mismatch are **different** refusals (`CXER5403` vs `CXER5402`) on purpose: an integration that cannot tell "the content moved" from "the key is wrong" cannot be debugged, and the first is an attack signal while the second is usually a rotation.

### §4.4. `assertion` — the `Response` envelope

When the verified subtree is a `Response`, `assertion` checks the envelope before selecting from it, each with its own code:

- `Status/StatusCode@Value` must be `urn:oasis:names:tc:SAML:2.0:status:Success`, else `CXER5409` carrying the IdP's code and `StatusMessage` verbatim — the IdP's own refusal, surfaced, never read past.
- `Issuer` must equal `opts.issuer` when supplied (`CXER5410`).
- `InResponseTo` must equal `opts.in-response-to` when supplied, and `Destination` must equal `opts.destination` when supplied (`CXER5407`). An unsolicited response carries no `InResponseTo`; a caller that expects one supplies the key and an absent attribute then refuses.

Then exactly one `Assertion` is selected (§4.2). When the verified subtree is a bare `Assertion`, there is no envelope to check and the selection is the subtree itself.

**Under `opts.strict`, an unhonourable envelope option is refused, not ignored (RULED: 1397-a).** Most identity providers sign the **Assertion only**, so `verify` returns the Assertion and the `Response` around it — when there is one at all — is unsigned data no verb reads. Two of the envelope options survive that intact: `opts.issuer` is checked against the Assertion's own signed `Issuer` by `validate`, and `opts.in-response-to` against the signed `SubjectConfirmationData`. `opts.destination` does not: `Destination` exists **only** on the `Response`. So when the verified subtree is an `Assertion` and `opts.destination` is supplied, `strict` refuses with `CXER5408` **naming why** — have the IdP sign the `Response`, or drop the key knowingly. A deployment that configured a `Destination` check believes it has one.

`Status` stays unread in this shape, and that is not an oversight (§4.2, §9): it is unsigned data on an unsigned envelope, and refusing on bytes nobody authenticated is theatre.

**A `Response` reaches this verb over POST and no other binding (RULED: 1402-b).** `acs-decode` (§3.2) is the only door in this module that yields `Response` octets; `redirect-decode` refuses one on sight, in both directions. That is a property of the binding layer and not of this section — but it is the reason §4.4 never has to reason about an envelope whose signature sat in a query parameter.

### §4.5. `validate` — the assertion's own claims

`validate` requires `opts.now` (a `datetime`; absent → `CXER5408`) and reads `opts.leeway` (a duration or integer seconds, default `0`) for clock skew. It checks, in order:

- `Issuer` equals `opts.issuer` when supplied (`CXER5410`).
- `Conditions`: every child and every attribute is **recognized first** (the rule below), then `now + leeway >= NotBefore` and `now - leeway < NotOnOrAfter` when each is present; when `opts.audience` is supplied, some `AudienceRestriction/Audience` equals it (`CXER5406`). An `AudienceRestriction` present with no `opts.audience` supplied is refused too: an audience the caller did not name is an audience the caller did not check.
- `Subject/SubjectConfirmation`: at least one with `Method` `urn:oasis:names:tc:SAML:2.0:cm:bearer` (another method is `CXER5411`); its `SubjectConfirmationData`, when present, satisfies `NotOnOrAfter` the same way, `Recipient` equals `opts.recipient` when supplied, and `InResponseTo` equals `opts.in-response-to` when supplied (`CXER5407`).

**Under `opts.strict` (RULED: 1397-a)** it additionally refuses, on the same values:

- **no `Conditions/@NotOnOrAfter` anywhere** — `CXER5406`. An assertion that never expires is a bearer credential that never expires. This is also what makes `claims` always carry an `exp` on the login path, so a session's own expiry logic always has its input.
- **a bearer `SubjectConfirmation` carrying no `SubjectConfirmationData`** — `CXER5407`. Zero data children is zero checks and therefore a *satisfied* confirmation under the lenient reading: no recipient, no window, no request binding.
- **a `SubjectConfirmationData` carrying no `Recipient`** — `CXER5407`. An assertion that names no service provider is one any service provider can be made to accept; the lenient reading compares only a `Recipient` the document happens to carry.
- **a `SubjectConfirmationData` carrying an `InResponseTo` when `opts.idp-initiated` is true** — `CXER5407`. The deployment declared there was no `AuthnRequest`; a document that answers one either belongs to another login or the deployment is mis-declared.

Without `strict` every one of those reads exactly as it did before: the flag adds refusals and changes no existing one.

**An unrecognized condition INVALIDATES the assertion (RULED: 1404-a).** SAML Core §2.5.1.1 rule 3 is not advisory: *"if an element is encountered that is not understood, then the validity of the assertion cannot be determined and is considered to be Indeterminate"*, and *"an assertion that is determined to be Invalid or Indeterminate MUST be rejected by a relying party"* (`saml-195`, `saml-196`, `saml-197`). So `Conditions` is read against an **allow-list**, not a skip-list, and the check runs **before** the windows and the audience — a condition nobody evaluated makes every other answer meaningless, because accepting an assertion on the terms we happen to understand is accepting it on terms the issuer did not set.

| In `Conditions` | Answer |
|---|---|
| `AudienceRestriction` | recognized — evaluated above |
| `OneTimeUse` | recognized — **Valid**, and surfaced (§4.6) |
| `ProxyRestriction` | recognized — **Valid** (§1.1) |
| any other child, in any namespace | `CXER5406`, naming the element |
| `<saml:Condition xsi:type=…>` | `CXER5406` — the abstract base is unrecognized **by construction**; there is no arm that reads a type and decides it is harmless |
| an attribute other than `NotBefore` / `NotOnOrAfter` | `CXER5406`, naming the attribute — rule 3 covers attributes, and a near-miss spelling such as `NotOnOrAfterUTC` is otherwise an assertion with no expiry anyone checked |

Namespace declarations (`xmlns`, `xmlns:*`) are not conditions and are skipped. This refusal is **not** gated on `opts.strict`: the normative text is a MUST on every relying party, and a lenient reading of it is a reading of a different specification (`saml-195`).

**`OneTimeUse` is recognized and Valid, never a failure (RULED: 1404-a).** Its normative text — the assertion *"SHOULD be used immediately … and MUST NOT be retained for future use"* — constrains the relying party's **caching**, and says nothing about whether this presentation is good (`saml-198`, `saml-199`). Refusing it would reject every tenant that sets it; ignoring it would leave the caller unable to honour it. So it validates here and is **surfaced** by `claims` (§4.6), where the deployment that owns the state can act on it.

**`AuthnStatement` is read, and projected — never re-spelled (RULED: 1404-a).** The statement the identity provider makes about the authentication itself (§4.6): `AuthnInstant`, `AuthnContextClassRef`, and the `SessionNotOnOrAfter` that bounds the IdP's **own** session. Until this decision nothing in the module read it, which meant a login surface discarded the one bound an enterprise security review asks about first. `validate` does not refuse on it — the statement carries no condition — and §4.6 carries it onward.

**`@Version` is required, and is `"2.0"` (RULED: 1404-a).** SAML Core §2.3.3 makes `Version` **[Required]** and fixes it at `"2.0"`. It is checked in exactly two places, because they are different integration problems:

- on the **document element**, in `verify` step 1 (§4.3) — before the signature search, so the answer is *"this is not a SAML 2.0 document"* rather than a refusal about a signature inside one. An endpoint wired to a SAML 1.1 identity provider reads this.
- on the **`Assertion`**, in `assertion` (§4.4) — the element every verb after it consumes. A `Response` that is SAML 2.0 around an assertion that is not is a document mixing versions, which no honest identity provider emits.

Absent or anything but `"2.0"` is `CXER5400` in both places: §7 already words 5400 as *well-formed XML that is not a SAML 2.0 `Response`/`Assertion`*, and a different version is a different document format with different processing rules, not a tolerance.

It returns the assertion it was given. It does not check replay (§9) and it does not read the clock.

### §4.6. `claims` — the projection a session can consume (RULED: 1360-a)

`validate` answers the question "is this assertion good?". `claims` answers
the one after it: **what identity does it assert, in a shape the rest of the
platform already reads?** Without it a verified assertion is a dead end —
`cx-platform/session` establishes a principal from a verified IdP token and
knew only the JWT shape, so a SAML-only enterprise IdP could be verified and
could not become a session principal (#1360).

`claims` yields the `[claims …]` value **in exactly the shape
`crypto:jwt-verify` yields** (`crypto.md` §3.10) — same element name, same
registered claims as attributes, same `[payload <map>]` child — so
`crypto:claim` reads it unchanged and `session:map-claims` maps it unchanged.

| claim | read from |
|---|---|
| `iss` | `Issuer` |
| `sub` | `Subject/NameID` value |
| `aud` | `AudienceRestriction/Audience` |
| `exp` | the **earlier** of `Conditions/@NotOnOrAfter` and `AuthnStatement/@SessionNotOnOrAfter` |
| `jti` | the assertion's own `@ID` |
| `nbf` | `Conditions/@NotBefore` |
| `jti` | `Assertion/@ID` (RULED: 1405-a) |
| `iat` | `@IssueInstant` |
| `auth_time` | `AuthnStatement/@AuthnInstant` (RULED: 1404-a) |
| `acr` | `AuthnStatement/AuthnContext/AuthnContextClassRef` (RULED: 1404-a) |
| `one_time_use` | `true` when `Conditions/OneTimeUse` is present; absent otherwise (RULED: 1404-a) |

`auth_time`, `acr` and `one_time_use` reach the caller in the `[payload]`
child alone, because `crypto:jwt-verify` lifts only `iss`/`sub`/`aud`/`jti`
and `exp`/`nbf`/`iat` to attributes and this value is that value (§4.6's
opening rule). `crypto:claim` reads them either way.

**The three the `AuthnStatement` carries (RULED: 1404-a).** They are
projected onto the **JWT** names the platform already consumes rather than
SAML spellings of their own, which is the whole of their value: `acr`
reaches an `authz` policy exactly the way an OIDC `acr` does, and
`auth_time` reaches `session` without `session` learning what an
`AuthnStatement` is. The first `AuthnStatement` is read; SAML admits
several and the Web SSO profile sends one.

**`exp` takes the earlier of the two bounds (RULED: 1404-a).** JWT defines
`exp` as exactly *do not accept on or after*, and `session` derives a
session's expiry from it — so an identity provider's `SessionNotOnOrAfter`
is enforced **here, at the projection**, with no new session code at all. A
session that outlived the IdP's own session would keep a principal alive
after the identity provider considers the login over. It is a **minimum**
and never a replacement: a session bound running *past* the `Conditions`
window would extend a credential `validate` refuses on that window, and a
`SessionNotOnOrAfter` with no `Conditions/@NotOnOrAfter` at all supplies
`exp` on its own.

**`one_time_use` is surfaced, never honoured here (RULED: 1404-a).**
Honouring it needs state, and this module holds none (§1.1). It rides
beside `jti` because those are the two halves a replay table needs: the
flag that says this assertion may be presented once, and the identifier
that says *which* one.

**`jti` — the assertion identifier is a claim (normative — RULED: 1405-a §1).**
`@ID` is what a replay table has to remember, and before 1405-a it was
reachable only by driving `verify` → `assertion` → `validate` by hand: the
path a deployment actually uses, `session:attach-saml`, consumed the
assertion internally and handed back a session, so the one identifier
one-time-use tracking needs never reached the caller (#1405). It is
projected here under the **JWT spelling**, so the same claim name carries
the SAML assertion's `@ID`, an OIDC ID token's `jti` and a back-channel
logout token's `jti` — and **one** replay table, `session:replay-claim`
(`session.md` §3.2), defends all three rather than one per protocol. An
assertion whose `@ID` is absent or empty yields no `jti`, by the same rule
every other row here follows. This module still **remembers nothing**: the
claim is projected, never checked, because saml holds no state (§1.1, S-6);
the check is the session module's, at the one place that has a store.

`exp`, `nbf` and `iat` are **NumericDate integers** (epoch seconds), not
`xs:dateTime` strings, because that is what the JWT shape carries; the
conversion happens here, at the boundary. A claim whose source is absent from
the assertion is absent from the result.

`opts.attrs` is a map from **claim name** to SAML attribute `Name` — e.g.
`{tid: 'urn:acme:tenant', groups: 'urn:acme:groups'}`. A named attribute the
assertion does not carry yields no claim. An attribute with exactly one
`AttributeValue` yields the **scalar**; any other count yields a
**sequence**. (§3's `attributes` verb always answers a sequence, because it
reports the statement; a *claim* is read by name, so a single-valued
attribute reads as the string a JWT would carry.) `opts.attrs` naming a claim
the registered set above already filled is `CXER5408`: overwriting `sub` from
an IdP attribute would redirect the principal with no diagnostic, and
ignoring the mapping would discard what the deployment configured — both are
silent, and this is the caller's own error.

As with `attributes` and `name-id`, `claims` **projects and does not
verify**. It takes the assertion `assertion` returned, and the fail-closed
property lives in `session:attach-saml` (`session.md` §2.2), which runs the
whole pipeline in-path. Nothing in this module yields an unverified
assertion, so there is no way to reach `claims` without having verified.

A fault from any of these verbs is returned **verbatim** to a direct caller
of this module — a `CXER54xx` value with its own message. Reached through
`session:attach-saml` it is instead **wrapped** as that module's
`CXER4801`, riding in `[cause]` unchanged (`session.md` §2.2, RULED:
1360-b): the session surface presents one refusal band across all five of
its attach paths, and this module's codes stay the diagnosis one level
down. Nothing here changes shape to make that happen — the wrapping is the
consumer's, not the producer's.

The multi-valued rule is inherited, not invented: `crypto:jwt-verify` lifts a
registered claim to an attribute only when it is scalar, so a `groups`
sequence — or an `aud` with two `Audience` children — lives in the
`[payload]` child and is read back with `crypto:claim`. `session`'s claim
reader is attribute-first with a payload fallback, so tenant resolution works
either way.

## §5. Canonicalization (RULED: S-4)

Exclusive XML Canonicalization 1.0 (`http://www.w3.org/2001/10/xml-exc-c14n#`), with the enveloped-signature transform and nothing else.

Inclusive C14N, XPath transforms and XSLT transforms are **refused**, not attempted. A transform algebra is where XML-DSig implementations go to die: an attacker who can name an arbitrary transform can make the signed octets and the consumed octets differ by construction. No consumer needs one.

The canonical form, as this module produces it:

- namespace declarations emitted only for prefixes **visibly utilized** by the element (its own prefix and its attributes' prefixes), and only where the nearest output ancestor has not already rendered the same binding; an `InclusiveNamespaces` `PrefixList` names prefixes handled the inclusive way instead (`#default` for the default namespace);
- namespace declarations first, sorted by prefix (the default namespace first); then attributes sorted by (namespace URI, local name), attributes in no namespace first;
- empty elements as a start/end tag pair, never self-closed;
- text escaping `&`, `<`, `>` and carriage return as `&amp;`, `&lt;`, `&gt;`, `&#xD;`; attribute values escaping `&`, `<`, `"`, tab, newline and carriage return as `&amp;`, `&lt;`, `&quot;`, `&#x9;`, `&#xA;`, `&#xD;`;
- `CDATA` sections and character references replaced by the text they denote, then escaped as text;
- comments **omitted** (the non-`WithComments` variant), which is exactly why §9's comment class matters; processing instructions retained;
- no XML declaration; for a whole document, the processing instructions outside the document element separated from it by a single newline, as the recommendation requires.

`canonicalize` is public so that this is testable directly rather than only through a signature: §8 pins the canonical octets of documents whose C14N is not obvious.

## §6. Signature algorithms (RULED: S-5)

Reused from [crypto.md](crypto.md) §3.8, never reimplemented here:

**S-6 is amended on one word: *production* (RULED: 1394-b).** "Nothing here produces a signature" stays true of this module — the verify core stays a verify core, holds no key material and gains no signing verb. What changes is that a signature is now *reachable*: [`crypto`](crypto.md) gains `xml-sign` (enveloped XML-DSig over the exclusive canonicalization §5 already implements, RSA-SHA256 and ECDSA-SHA256, `KeyInfo` by reference), and **this module's emitters call it** — `authn-request`, `logout-request`, `logout-response` and `sp-metadata` take the signing key in `opts` and hand the canonicalized bytes to crypto. §1.1's "request signing is out" trigger fired: the consumer is [`sso.md`](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) §6.2, whose service provider must be able to say `AuthnRequestsSigned="true"` and mean it, and whose in-tree identity provider must mint live, correctly-dated assertions so the accept path is graded over the wire rather than against a stale fixture. It lands as phase 2 of #1394, crypto's corpus first. SHA-1 has no signing counterpart: `opts.allow-sha1` below is a verify-side decision and the signer names SHA-256 algorithms only.

| Family | Accepted |
|---|---|
| RSA | PKCS#1 v1.5 and PSS, with SHA-256 / SHA-384 / SHA-512 |
| ECDSA | P-256 / P-384 / P-521, with SHA-256 / SHA-384 / SHA-512 |
| Digest | SHA-256 / SHA-384 / SHA-512 |

**SHA-1 is refused** — both `rsa-sha1` signatures and `sha1` digests — as a decision, not a gap, on the same footing as crypto's HS\* refusal. An enterprise whose IdP can only sign with SHA-1 is asking for a signature that is not one; the refusal says so with `CXER5405` rather than quietly accepting it.

**SHA-1 is a per-deployment decision, not a per-call one (RULED: 1410-a).** The default is unchanged and stays the `CXER5405` refusal. `opts.allow-sha1` — true-or-nothing, exactly like `opts.allow-rsa-1_5` (§6.1) — accepts `http://www.w3.org/2000/09/xmldsig#rsa-sha1` as a `SignatureMethod` and `http://www.w3.org/2000/09/xmldsig#sha1` as a `DigestMethod`, and **the module writes a line to the diagnostic stream at every use**, naming the document's `ID` and the algorithm. Those two identifiers and no others: `dsa-sha1` and `hmac-sha1` stay refused with no opt-in, because neither is an algorithm this module verifies at all, so there is nothing to opt into. The opt-in exists because ADFS tenants still emit `rsa-sha1` in the field and the only other remedy is on the customer's side of the engagement; a hard wall with no override is not a posture a platform that has to *"participate in their SSO without ceremony"* can hold.

The enforcement is structural, the same way §6.1's is: `crypto`'s `crypto_digest_info` — which every ordinary signature path gates on — still has **no `sha1` row**, and the opt-in arm reaches PKCS#1 v1.5 over SHA-1 through a separate, single-caller entry point. So no JOSE `alg`, no `rsa-verify` call, and no default SAML arm can reach SHA-1 by naming a hash; a caller has to name the opt-in, and every use of it is logged. Through `session:attach-saml` the key rides `cfg.saml` unchanged, so the decision is still recorded in one place a security review can grep for.

Key elements are the `crypto` public-key shapes and nothing new: `[rsa-public-key n= e=]`, `[ec-public-key crv= x= y=]`, a `[jwk]`, or a `[jwks]` whose members are tried in turn — so an IdP that publishes JWKS and one that publishes raw key material are supplied the same way. The algorithm named by `SignatureMethod` selects the key family (`rsa-*` needs an RSA key, `ecdsa-*` an EC key on the curve the key names); keys of another family are skipped, not errors. An ECDSA `SignatureValue` is the raw fixed-width `r‖s` XML-DSig prescribes (RFC 4050), which is the same encoding `crypto` speaks for JOSE. Every primitive answer propagates from `crypto` **unchanged** (`CXER371x`) rather than being re-coded here — a malformed key element is `crypto`'s `CXER3700`.

The algorithm identifiers, exactly:

| `SignatureMethod` / `DigestMethod` | Meaning |
|---|---|
| `http://www.w3.org/2001/04/xmldsig-more#rsa-sha256` · `#rsa-sha384` · `#rsa-sha512` | RSA PKCS#1 v1.5 |
| `http://www.w3.org/2007/05/xmldsig-more#sha256-rsa-MGF1` · `#sha384-rsa-MGF1` · `#sha512-rsa-MGF1` | RSA PSS (RFC 6931), salt length = hash length |
| `http://www.w3.org/2001/04/xmldsig-more#ecdsa-sha256` · `#ecdsa-sha384` · `#ecdsa-sha512` | ECDSA over the key's curve |
| `http://www.w3.org/2001/04/xmlenc#sha256` · `http://www.w3.org/2001/04/xmldsig-more#sha384` · `http://www.w3.org/2001/04/xmlenc#sha512` | digests |
| `http://www.w3.org/2000/09/xmldsig#rsa-sha1` · `#sha1` | **refused** `CXER5405` by default; available under `opts.allow-sha1`, logged at every use |
| `http://www.w3.org/2000/09/xmldsig#dsa-sha1` · `#hmac-sha1`, and any other identifier | **refused**, `CXER5405`, with no opt-in |

### §6.1. Encryption algorithms (RULED: 1400-a)

Reused from [crypto.md](crypto.md) §3.7/§3.8 — `rsa-decrypt`, `cbc-decrypt` and `aead-decrypt` — never reimplemented here.

| XML-Enc identifier | Decision |
|---|---|
| `http://www.w3.org/2001/04/xmlenc#rsa-oaep-mgf1p` | **accepted** — every named IdP's default key transport |
| `http://www.w3.org/2009/xmlenc11#rsa-oaep` (`ds:DigestMethod` sha1/256/384/512, `xenc11:MGF` mgf1sha1/256/384/512) | **accepted** |
| `http://www.w3.org/2001/04/xmlenc#rsa-1_5` | **refused** `CXER5405` by default; available under `opts.allow-rsa-1_5`, logged at every use |
| `http://www.w3.org/2001/04/xmlenc#aes128-cbc` · `#aes192-cbc` · `#aes256-cbc` | **accepted** — ADFS and Entra default to aes256-cbc, Okta to aes128-cbc |
| `http://www.w3.org/2009/xmlenc11#aes128-gcm` · `#aes192-gcm` · `#aes256-gcm` | **accepted** — IV‖C‖T, 12-byte IV, 16-byte tag |
| `http://www.w3.org/2001/04/xmlenc#tripledes-cbc` | **refused** `CXER5405`, no opt-in (§1.1) |
| `#kw-aes128` · `#kw-aes192` · `#kw-aes256` · `#kw-tripledes` | **declined** in v1 `CXER5405` (§1.1) |

**SHA-1 INSIDE OAEP IS ALLOWED, and this line exists so nobody reads §6 as forbidding it.** The `rsa-oaep-mgf1p` identifier *means* SHA-1: it fixes the OAEP label hash and drives MGF1. Neither is a collision-sensitive use, so S-5's SHA-1 refusal — which is about digests over *signed content* — does not extend to it. The enforcement is structural rather than documentary: `crypto`'s `crypto_digest_info`, which the signature paths gate on, still has no `sha1` row, and the encryption paths reach SHA-1 through a separate table.

**`rsa-1_5` is a per-deployment decision, not a per-call one.** It is the Bleichenbacher/ROBOT padding-oracle construction. `opts.allow-rsa-1_5` is true-or-nothing, and the module writes a line naming the document to the diagnostic stream at every use — an opt-in nobody can see is an opt-in nobody revisits. The primitive underneath uses **implicit rejection** (`crypto.md` §3.8): a padding failure yields a deterministic pseudo-random key rather than an error, so the wrapped-key path exposes no oracle even when opted in.

**CBC has no integrity, and the signature is the integrity.** AES-CBC authenticates nothing; a decrypted assertion could in principle be anything. What makes it safe here is step 3 of §4.3: the decrypted assertion must still carry a signature that verifies, and nothing this module returns has skipped it. A caller that used `crypto:cbc-decrypt` directly and acted on the plaintext without a signature or a MAC over the ciphertext would have built a padding oracle of their own, and `crypto.md` §3.7 says so there too.

Padding is XML-Enc §5.2: the last octet gives the number of padding octets including itself, and the preceding pad octets are **arbitrary**. PKCS#7 satisfies it and is what every real IdP emits, but a reader that insisted on PKCS#7 would reject a conformant document.

## §7. Error codes

`CXER5400–CXER5499`, registered in [governance.md](../process/governance.md) §9.6, which is the registry — this table is a convenience view of it.

| Code | Name | Whose fault |
|---|---|---|
| 5400 | `E_SAML_MALFORMED` | IdP — not well-formed XML (incl. duplicate attribute names, a `DOCTYPE`, a non-UTF-8 encoding, an undeclared prefix), or well-formed XML that is not a SAML 2.0 `Response`/`Assertion` — including a `@Version` that is **absent or is not `"2.0"`**, on the document element (`verify` step 1) or on the `Assertion` (`assertion`), RULED: 1404-a |
| 5401 | `E_SAML_SIGNATURE_MISSING` | IdP — no signature in the document, or a verified subtree carrying no `Assertion` |
| 5402 | `E_SAML_SIGNATURE_INVALID` | IdP — a signature in an admitted position does not verify under the supplied keys |
| 5403 | `E_SAML_REFERENCE_INVALID` | IdP — the reference resolves to nothing, to several (duplicate `ID`), or to any element but the signature's parent; a signature outside the §4.2 positions; an `Assertion` outside the verified subtree; more than one `Assertion` to choose from; **also a digest mismatch**, which says the referenced content is not the content that was signed |
| 5404 | `E_SAML_TRANSFORM_UNSUPPORTED` | declined — a transform or canonicalization outside §5 |
| 5405 | `E_SAML_ALGORITHM_REFUSED` | declined — SHA-1, or an algorithm outside §6 |
| 5406 | `E_SAML_CONDITIONS` | IdP — outside `NotBefore`/`NotOnOrAfter`, or an `AudienceRestriction` the caller's `audience` does not satisfy; **a `Conditions` child or attribute this module does not evaluate**, which SAML Core §2.5.1.1 rule 3 makes Indeterminate and therefore a MUST-reject, ungated by `strict` (§4.5, RULED: 1404-a); under `opts.strict`, also **no `Conditions/@NotOnOrAfter` at all** (§4.5) (`saml-195`, `saml-197`, `saml-148`) |
| 5407 | `E_SAML_SUBJECT_INVALID` | IdP — `InResponseTo`, `Recipient` or `Destination` disagree with what the caller expected, or `SubjectConfirmationData` has expired; under `opts.strict`, also a bearer `SubjectConfirmation` with **no** `SubjectConfirmationData`, a `SubjectConfirmationData` with **no** `Recipient`, and one carrying an `InResponseTo` under `opts.idp-initiated` (§4.5) |
| 5408 | `E_SAML_ARG_INVALID` | the CX caller — a verb handed something that is not a SAML element, `opts` missing what its check needs (`now` for `validate`), a reader bound that is not a positive integer, or — under `opts.strict` — a supplied option the document's signature placement **cannot honour**, such as `destination` when the verified subtree is an `Assertion` (§4.4) |
| 5409 | `E_SAML_STATUS` | IdP — the `Response` `Status` is not `Success`; the code and `StatusMessage` ride the message verbatim |
| 5410 | `E_SAML_ISSUER_MISMATCH` | IdP — the `Response` or `Assertion` `Issuer` is not the one the caller named |
| 5411 | `E_SAML_UNSUPPORTED` | declined — valid SAML this module does not read: a non-`bearer` subject confirmation. Its XML-Encryption clause was deleted by RULED: 1400-a |
| 5412 | `E_SAML_METADATA` | IdP/administrator — the metadata document has no IdP or SP role, holds more than one entity, carries an unparseable certificate, or a signing certificate outside its validity window at `opts.now` |
| 5413 | `E_SAML_ENCRYPTED` | this call cannot read the document — no `opts.decryption-keys`, no supplied key unwraps the `xenc:EncryptedKey`, or the content did not decrypt. Detected **before** the signature search (RULED: 1401-a) |
| 5414 | `E_SAML_LIMIT` | IdP/peer — the document exceeds a reader bound the deployment set: `max-bytes`, `max-depth`, `max-attributes` or `max-text-bytes` (§2.1). The message names the bound. A limit is about the peer's behaviour, not one message's syntax, which is why it is not `CXER5400` (RULED: 1410-c) |
| 5415 | `E_SAML_BINDING` | the sender/caller — the binding layer cannot read this message: a form body with no `SAMLResponse` or two of them, a payload that is not base64, a `RelayState` over 80 bytes, a query string with neither binding parameter or both, a payload that is not raw DEFLATE or that inflates past `opts.max-bytes`, and an assertion-bearing `Response` arriving over HTTP-Redirect (§3.2) |
| 5416 | `E_SAML_LOGOUT` | the sender/caller — what is specific to a logout message: a document that is neither a `LogoutRequest` nor a `LogoutResponse`, an **unsigned** one (refused as a decision: unsigned logout is a forced-logout denial of service), a `LogoutRequest` that names no single `NameID`, a `LogoutResponse` with no `Status`, and one answering a request `opts.in-response-to` says this caller never sent (§3.3) |
| 5417 | `E_SAML_SIGN_REQUIRED` | the CX caller — a document this module knows must be signed and `opts.sign` names no key: an `AuthnRequest` from an `[sp authn-requests-signed=true]`, and either logout message (§3.3). Not `CXER5408`: the arguments are well formed and the verb names exactly what is missing. Not `CXER5416`: that stays the reader's refusal over a message that arrived |

The 5404/5405/5411 split from the rest is the #1100 rule: those three are **valid** SAML this module declines on policy; 5408 is the caller's; the others are the sender being wrong.

## §8. Conformance fixtures

`conformance/stdlib/saml.cxd`.

**The attack corpus is written BEFORE the verifier (RULED: S-2), and the sequencing is the point** — the `zip` hostile-container precedent, where the adversarial cases existed before the decoder did. These classes are pinned before any verify code lands:

- **Classic XSW**: the signed assertion relocated and an attacker assertion inserted as a **sibling**, as a **child**, and inside an **`Extensions`** element.
- **`Reference URI` indirection**: a reference resolving to a different element than the one consumed.
- **Duplicate `ID`** across the document.
- **The XML-comment `NameID` truncation class**: a comment splitting a text node so that verify and consume read different strings (§9).

The binding classes (RULED: 1402-b) are graded the same way — one case per refusal and per positive arm:

- **The POST arm end to end**: a real form body decoded, verified, and read down to the `NameID`, offline.
- **ACS refusals**: no `SAMLResponse`, two of them, non-base64, a `RelayState` over 80 bytes, and a payload past `opts.max-bytes` refused *before* decoding.
- **The Redirect arm**: an encode/decode round trip, and a decode of a stream **an independent implementation produced** (python `zlib`, raw) — a decoder graded only against its own encoder has been graded against nothing.
- **A `Response` over Redirect**, refused on the encode side and on the decode side.
- **The DEFLATE bound**: 2 MiB of one byte in a 2 KiB query string, refused under the default bound.
- **The emitters pinned byte for byte** — `AuthnRequest`, `LogoutRequest`, `LogoutResponse` — plus the caller refusals: no `opts.id`, an id that is not an NCName, an `[sp]` with no HTTP-POST `[acs]`.
- **Single Logout**: a signed `LogoutRequest` and a signed `LogoutResponse` accepted; the unsigned one, the unmatched one, a tampered signature (which keeps `verify`'s own `CXER5402`), and a document that is not a logout message.

The signed logout documents were minted with the corpus's own oracle — `xmllint --exc-c14n` over the `rsa.pem` this file's header carries, signatures by OpenSSL — so a logout that verifies here verifies against an independent implementation too.
- **Transform abuse**: anything beyond enveloped-signature + exclusive C14N.
- **Authority arms**: a signed `Assertion` inside an unsigned `Response`, and a signed `Response` wrapping an unsigned `Assertion` — each with the §4.2 rule as its expectation.

- **Well-formedness** (RULED: S-9): duplicate attribute names, a `DOCTYPE`, an undeclared prefix — each refused by this module's own reader.

Plus the ordinary lanes: canonical octets for documents whose C14N is non-obvious (checked against an independent canonicalizer, not against this module's own output), a real RSA and a real ECDSA verification end to end, algorithm refusals, and each `Response`-envelope, `Conditions` and `SubjectConfirmationData` arm. Every `§7` code has at least one case.

**The `strict` arms (RULED: 1397-a)** are all in the **signed-Assertion-only** shape, which is what most identity providers send and what the corpus had none of: every earlier envelope case signs the `Response`. One arm per refusal — the missing `Conditions/@NotOnOrAfter`, the bearer confirmation with no data, the confirmation data with no `Recipient`, the `idp-initiated` document that answers a request, the unhonourable `destination` — plus the fully configured login that still validates, and the arm that pins the rule as **opts-gated**: the same document the strict arm refuses validates without the flag.

**XML Encryption** (RULED: 1400-a / 1401-a) is pinned against ciphertext from an
**independent implementation** — OpenSSL 3.6.2, the S-2 rule applied to the
encryption half — over the corpus's own `saml-020` signed assertion, so what
comes out of the decrypt is a document whose signature the corpus already
verifies. The arms: an encrypted assertion under an unsigned `Response`
decrypts and verifies, and reads through `attributes` / `name-id` exactly as
its plaintext twin does; the same document with no `decryption-keys` is
`CXER5413` and **not** `CXER5401`, which is the #1401 defect itself; a signed
`Response` wrapping an encrypted assertion (both signatures verify, the
`Response` one over the ciphertext); `EncryptedID` → `name-id`;
`EncryptedAttribute` → `attributes`, and without keys `CXER5413` rather than
the measured silent DROP; `aes128-cbc` and `aes256-gcm` content variants;
`xmlenc11#rsa-oaep` with SHA-256; `rsa-1_5` refused `CXER5405` and accepted
under `allow-rsa-1_5`; `tripledes-cbc` refused; an `EncryptedKey` resolved
through a `ReferenceList`; a wrong SP key and a tampered `CipherValue` — in
both content families, because CBC's refusal comes from the padding check or
the reader while GCM's comes from the tag, and both must surface as the same
`CXER5413` rather than letting `crypto`'s `CXER3704` escape — each
`CXER5413`. `saml-063` is deliberately **re-recorded** from `CXER5411` to
`CXER5413`: the meaning changed by ruling, and the case says so.

The `crypto` primitives underneath are pinned in `conformance/stdlib/crypto.cxd`
against the same OpenSSL vectors, plus the implicit-rejection property (two
different bad `pkcs1-v1_5` ciphertexts yield two different NON-error
plaintexts), and in `vcx/code/stdlib_crypto_xmlenc_test.v` against the
published NIST SP 800-38D GCM known-answer tests — `openssl enc` refuses AEAD
ciphers, so the GCM key-length widening could not be graded from the CLI.

**The `claims` projection** (§4.6) is pinned by cases that record the exact
`[claims …]` bytes over the corpus's canonical signed Response — including
that a multi-valued attribute reads as a sequence and a single-valued one as
the scalar — and by the `CXER5408` refusal when `opts.attrs` names a claim
the registered set already filled. `saml-094` pins the **`jti`** row of that
table specifically — the projected `@ID`, read back both as an attribute and
through `crypto:claim`, so the identifier a replay table needs is graded on
the path a deployment uses rather than assumed from the code (RULED:
1405-a §1). The end-to-end arms live in
`conformance/platform/session.cxd`, because what the projection is *for* is
`session:attach-saml`: a SAML login reaching a tenant-scoped principal, and
an expired `NotOnOrAfter`, a mismatched `Audience` and an unsigned assertion
each refusing with **no session minted** — there as `session`'s `CXER4801`
with this module's code in `[cause]` (`session.md` §2.2), which is why the
end-to-end refusal arms are pinned in that corpus and the verbatim `CXER54xx`
arms in this one.

**The 1410 arms.** SHA-1: `saml-031`/`saml-032` are unchanged — the default is
still the `CXER5405` refusal — and beside them a **test vector** signed
`rsa-sha1` with a `sha1` digest, over the corpus's own `alice` assertion and
the corpus's own IdP key, refuses by default and **verifies under
`opts.allow-sha1`**; the openssl and xmllint command lines that minted it are
recorded on the case, the same way every other signature in this corpus is.
Reader bounds: a 65-deep nesting and a document past `max-bytes` each refuse
`CXER5414`, a lowered `max-attributes` and `max-text-bytes` each refuse
`CXER5414` over a document the defaults accept, and a bound that is not a
positive integer is `CXER5408` — the regression for the defaults is **the
corpus itself**, every document in which is read under them. The rotation
diagnostic: `saml-029`'s `CXER5402` message now names the document's
`ds:KeyInfo` key hint and the supplied key's thumbprint, and a document with no
`KeyInfo` says so.

**The metadata cases** (§3.1) are pinned over two real-shaped documents: an
**Entra-shaped** IdP `EntityDescriptor` — two `KeyDescriptor`s, one
`use="signing"` and one use-less, `SingleSignOnService` on Redirect and POST,
a `SingleLogoutService`, two `NameIDFormat`s — recorded as the exact
`[entity …]` bytes, and an **ADFS-shaped** one carrying
`WantAuthnRequestsSigned="true"` and a `use="encryption"` key. Around them:
`keys … 'signing'` answers two keys where `'encryption'` answers one (the
`use=both` rule); a certificate body **wrapped across lines with leading
spaces** parses, which is the whitespace class the data importer would mangle;
the same certificate through `certificate-key` and through `metadata` yields
equal `n`/`e`, which is the plumbing pin; `opts.now` past `not-after` refuses
`CXER5412` naming the key, and `opts.now` inside the window passes; an
`EntitiesDescriptor` holding two entities, a document with neither role, and a
`DOCTYPE` refuse with `CXER5412`, `CXER5412` and `CXER5400`. Emission: the
minimal SP and the full SP (both certificates, a logout endpoint, two formats,
two ACS rows) are pinned **byte-for-byte and in schema order**; `HTTP-POST`
expands to its URN; PEM armor is stripped; a missing `entity-id` is
`CXER5408`; and the emitted XML re-read by `metadata` yields an `[sp …]` whose
`acs` and `key` rows equal the input — the round trip that grades the emitter
against the parser rather than against itself. The validity window itself is
pinned in `conformance/stdlib/crypto.cxd`, over the same EC certificate
`certificate-key`'s own case uses, plus a truncated DER refusing `CXER3700`.

**The signed emitters** (RULED: 1394-b). The `AuthnRequest`, both logout
messages and SP metadata are each pinned **byte-for-byte, signed**, against an
oracle minted outside this tree from the octets the unsigned cases already
pin — `xmllint --exc-c14n` for both canonicalizations, `openssl dgst -sha256`
for the digest and `-sign` for the signature, over this corpus's own
`rsa.pem`. The metadata case carries **two** `[signing-certificate]` children
and pins the SHA-256 of its octets rather than the octets, because that
document has indentation and the whitespace is signed content. The **ECDSA**
arm is not OpenSSL-mintable — `k` is RFC 6979 here and random there — so it is
graded by verification instead: `verify` accepts what the emitter produced and
the document names `ecdsa-sha256`. Round trips: a signed `LogoutRequest` and a
signed `LogoutResponse` are read back by `logout-parse`, and signed metadata
by `metadata`. Refusals: an `[sp authn-requests-signed=true]` with no
`opts.sign` and a logout message with none are `CXER5417`; a public key in
`opts.sign` and signed metadata with no `opts.id` are `CXER5408`; and a
malformed private key keeps crypto's own `CXER3700`, which is the layering
rule as a case. The **live** counterpart is the interop step: the in-tree
identity provider mints a correctly-dated signed `Response`+`Assertion` per
profile and the relying party drives `verify → assertion → validate` over real
sockets ([sso.md](https://github.com/cx-home/cx-platform-sso/blob/main/spec/03-approved/platform/sso.md) §9.4, §9.5).

## §9. Security notes

**The comment truncation class deserves its own paragraph**, because it is the one that survives a correct signature check. Exclusive C14N **omits comments**, so `admin<!--x-->@evil.com` canonicalizes — and therefore signs and verifies — as `admin@evil.com`. A consumer that reads the `NameID` by taking the first text node instead reads `admin`, and authenticates as a different principal than the one the IdP signed. The signature is valid throughout; the bug is entirely in the reading.

This module therefore reads element text the way canonicalization does: **the concatenation of all descendant text, comments elided**, never the first text node. `name-id` is the verb that exists so a caller never has to do this by hand.

**Encryption is confidentiality, never authenticity.** A decrypted assertion is not a verified one: AES-CBC authenticates nothing, and even AES-GCM only says the holder of the content key produced these bytes — and the content key came out of an `EncryptedKey` anyone holding the SP's *public* half could have written. §4.3 therefore verifies the decrypted assertion's own signature after decryption and refuses `CXER5401` when there is none. The `EncryptedKey` decrypt itself is never a decision point: `rsa-decrypt`'s `pkcs1-v1_5` arm answers a pseudo-random key rather than an error (`crypto.md` §3.8), so a chosen-ciphertext attacker learns nothing from the refusal that follows.

**`KeyInfo` is never consulted for key selection.** A key that arrives inside the document it is meant to verify proves only that the sender can sign; the keys that count are the ones the deployment configured from the IdP's metadata, and they arrive in `keys`. Selecting on `KeyInfo` is how a verifier ends up trusting the attacker's certificate, and nothing here does it.

**`KeyInfo` IS read for the diagnostic, and only for the diagnostic (#1410 item 3).** `CXER5402` is "usually a rotation" (§4.3), and an operator told only *"none of your 1 key worked"* has to diff certificates by hand — during an outage, since a rotation logs everyone out. So the `CXER5402` message additionally names what the document's `ds:KeyInfo` carried — a `ds:KeyName` verbatim, each `ds:X509Certificate` by its SHA-256 fingerprint, its serial and the RFC 7638 thumbprint of the key inside it, a `ds:X509IssuerSerial` verbatim — beside the RFC 7638 thumbprints of the **supplied** keys, so the two sides of the rotation are in one sentence and directly comparable. Certificates are named by fingerprint and serial rather than by subject because rendering an X.501 `Name` needs RDN decoding this tree does not have, and because `openssl x509 -noout -fingerprint -sha256 -serial` prints exactly those two. This cannot change an outcome: it runs only on the refusal path, it adds nothing to `keys`, and a `KeyInfo` that is absent, malformed or hostile contributes nothing to the sentence — a document with no `KeyInfo` gets the message it always got, plus the supplied thumbprints.

**What this module does not do for you.** It holds no state, so it cannot detect a replayed assertion; `validate` checks the assertion's own conditions and no more. A deployment that accepts assertions must track `ID` against its own store for the assertion's validity window. §4.3 and `name-id` surface the identifiers to do it with.

**Metadata is trusted the way the certificate is (RULED: 1402-a).** A metadata document is obtained from the administrator over TLS, and its own `ds:Signature` — if it carries one — is **not verified**: `metadata` leaves it in place and ignores it. That is the same posture RULED 1287-Q1 gives the certificate itself, and it is honest for the deployments in scope, where the operator pasted or fetched a URL they chose. It is *not* honest for a federation, where the signer is the trust anchor and the document arrives from an aggregator — which is exactly the recorded revisit trigger (§1.1). A `metadata` result therefore carries no more authority than its source did; what it buys is that the keys and endpoints a deployment configures are read once, by one reader, instead of by hand at four IdPs.

**Certificate expiry is checked at import, never inside `verify` (RULED: 1410-b).** `metadata` refuses a signing certificate outside its window **only** when the caller supplies `opts.now` (§3.1) — configuration time, where an administrator can act on it and where the deployment tooling performs the check. `verify` does not consult a certificate at all: it is handed key elements, and a key has no expiry. Moving the check into the login path would turn an operational fact an operator could have fixed a month earlier into an outage at the moment a user tries to sign in.

**`RelayState` cannot carry a return-to, and that is the whole open-redirect defence (RULED: 1402-b).** The SAML binding specification caps `RelayState` at 80 bytes, so it was never a place a URL fits; the module returns it as an opaque string and refuses anything longer. The return-to lives in the deployment's pending-request table, parked under the `AuthnRequest` id, and `RelayState` carries that id — so a `RelayState` that is not a parked key resolves to nothing and the route refuses it. There is no code path in which an attacker-supplied string becomes a location: the defence is structural rather than a validation rule someone has to remember to write.

**A compression ratio is not a size the sender chooses.** The HTTP-Redirect binding is raw DEFLATE, and 2 MiB of one byte fits in a 2 KiB query string. `redirect-decode` and `bytes:inflate-raw` ([bytes.md](bytes.md) §3.6.1) are therefore bounded on the **inflated** length by a number the deployment set — 1 MiB by default, never "unbounded" — and `acs-decode` checks its byte bound from the **encoded** length, before the allocation it governs. An SSO endpoint is unauthenticated by construction: the only bound that means anything there is the one the receiver chose.

**Unsigned logout is a forced-logout denial of service (RULED: 1402-b, refusal (d)).** Anyone who learns a `NameID` — an email address, at most deployments — could otherwise log that user out at will, repeatedly, with no credential and no trace at the IdP. `logout-parse` therefore requires a signature on every `LogoutRequest` and every `LogoutResponse`, verified against the keys the deployment configured from metadata, with no lenient mode and no opt-in. The same argument runs the other way for the response: an unsigned `LogoutResponse` lets anyone convince the SP that a logout it started succeeded when it did not, which is the same failure with the states exchanged.

**Nothing here signs, and nothing here pretends to.** The `AuthnRequest` and both logout messages are emitted unsigned, and `redirect-encode` emits no `SigAlg` / `Signature` query parameters — a signature this module cannot produce is one it must not claim to check. The recorded revisit trigger is the first IdP that requires a signed request (§1.1).

**Clock.** Every time-dependent check reads `opts.now`. There is no default: a purity-preserving module that silently assumed a clock would be checking conditions against a time the caller did not choose.

## §10. Cross-references

- [oidc.md](oidc.md) — the OIDC relying party; the login half this one sits beside.
- [crypto.md](crypto.md) — §3.8 signature verification, reused wholesale (§6).
- [scim.md](scim.md) — the provisioning half of enterprise SSO; shares the "return the checked value, never a boolean beside it" thesis (its C-8a, this module's S-3).
- [governance.md](../process/governance.md) §9.6 — the `CXER5400–5499` registration.
- `ledger/rulings_2026_08_29_saml_sp_1091.md` — S-0…S-9.
- `ledger/rulings_2026_09_11_saml_xml_encryption_1400_1401.md` — 1400-a / 1401-a, XML Encryption.
- `ledger/rulings_2026_09_11_saml_metadata_exchange_1402a.md` — 1402-a, the metadata surface (§3.1).
- [bytes.md](bytes.md) §3.6.1 — raw DEFLATE, the encoding the HTTP-Redirect binding is defined over.
- [url.md](url.md) §3.3 — `query-parse`, the one form/query reader `acs-decode` and `redirect-decode` use.
- `ledger/rulings_2026_09_11_saml_binding_1402b_scim_1406b.md` — 1402-b, the binding layer (§3.2, §3.3).
- `ledger/rulings_2026_09_10_lane_s_sso_1394_1397_1399_1404_1408.md` — 1410-a (the SHA-1 opt-in, §6), 1410-b (configuration-time certificate expiry, §3.1/§9) and 1410-c (the reader bounds, §2.1).
