# CX Roadmap

What is landing now, what is queued, and what CX will not do. What has shipped
is in [`CHANGELOG.md`](CHANGELOG.md) and the `RELEASE_NOTES_v*.md` files.

The project owner sets priorities, and the
[issue tracker](https://github.com/cx-home/cx/issues) is the live queue.
Nothing here is a delivery date.

## Stability boundary

From v0.8.0 through 1.0, no breaking change to the public surface (C ABI, <!-- version-literal-ok: the boundary is a fixed point in history -->
binding APIs, wire formats, spec-normative grammar) without a documented
migration in the release notes.

---

## Now — the `release/0.18` line

The *Unreleased* section of [`CHANGELOG.md`](CHANGELOG.md) is the running
list. The four rings become separate repositories:

- **One repository per ring and product** — this repository is the front
  door. `cx-core-data` is Ring 0 and `cx-core-code` is Ring 1. Each platform
  product is a `cx-platform-*` repository, each binding a `cx-binding-*`, and
  the editor surface `cx-tooling`. The front door pins each by sha in
  `deps.cxd`; `registry/repos.cxd` says what each owns.
- **CI and CD as cx flow** — the pre-merge rounds, the post-merge run and the
  release are flow documents run by `cx flow`.
- **The guide redone** — every example a conformance case, a phone-width
  pass, and dark mode at WCAG AA.
- **The corpus gaps closed** — the language, library and command gaps found
  porting real programs, each fixed with a failing case first.

## Next — queued in the tracker

- **Easier to pick up** — a browser playground over Ring 0 wasm with
  shareable snippets, `cx schema infer`, a model-facing docs pack, and the
  Ring 0 bindings on pip / npm / brew / cargo.
- **Analytics** — wider aggregate coverage, generalized pushdown, a typed
  value-range index, and distributed queries over composed stores.
- **Platform tracks in design** — ETL components, a native extension SDK,
  foreign-runtime engines, a REPL and notebook surface, a native TypeScript
  client for the browser, and CX as CI/CD and as IaC. Each needs an approved
  spec first.
- **HTTP/2 on the serve path** — the platform has a tested RFC 7540 codec;
  the work is TLS + ALPN and stream mapping.
- **Shorter test runs** — tiered lanes and per-ring gates.
- **Smaller items** — a spreadsheet writer, the XSD → CX schema catalog,
  and a Windows investigation (no port commitment).

## Toward 1.0

- **External security audit** — a third-party review of the parser, the C ABI
  and the binding FFI shims. [`SECURITY.md`](SECURITY.md) has today's posture.

---

## Released history

Each release's notes file has the detail. Binaries and tags are on the
[releases page](https://github.com/cx-home/cx/releases).

<!-- version-literal-ok:begin — the shipped releases, history by design -->
| Release | Date | Theme |
|---|---|---|
| [v0.17.0](RELEASE_NOTES_v0.17.0.md) | 2026-08-27 | Settlement: the path/value model a total, measured, frozen matrix with a conformance pin per cell; a refusal can no longer leave a program as silent data at the effect boundary — [release](https://github.com/cx-home/cx/releases/tag/v0.17.0) |
| [v0.16.0](RELEASE_NOTES_v0.16.0.md) | 2026-08-20 | Partition: four rings (Data, Code, Platform, Ecosystem) with a one-directional import contract, enforced by gates, buildable per ring, taught by the guide, shown by a reference storefront — [release](https://github.com/cx-home/cx/releases/tag/v0.16.0) |
| [v0.15.0](RELEASE_NOTES_v0.15.0.md) | 2026-08-03 | Toolchain: vendored V moves to upstream 0.5.2, carrying the fork's memory-management series — deliberately thin — [release](https://github.com/cx-home/cx/releases/tag/v0.15.0) |
| [v0.14.0](RELEASE_NOTES_v0.14.0.md) | 2026-08-02 | Eventing + endurance: `cx fabric` graduates to a served tier (consumer groups, failover, DLQ, request–reply, backpressure) — [release](https://github.com/cx-home/cx/releases/tag/v0.14.0) |
| [v0.13.0](RELEASE_NOTES_v0.13.0.md) | 2026-07-16 | Platform + consumption: the store becomes a production component under a service tier; XAP features become a full distribution unit — [release](https://github.com/cx-home/cx/releases/tag/v0.13.0) |
| [v0.12.0](RELEASE_NOTES_v0.12.0.md) | 2026-06-22 | Reliability: sound concurrency + memory (TCO, cooperative-safepoint GC, reactor/streaming hardening) — [release](https://github.com/cx-home/cx/releases/tag/v0.12.0) |
| [v0.11.0](RELEASE_NOTES_v0.11.0.md) | 2026-06-18 | Agentic substrate: `cx-x/` tier (MCP, A2A, LLM), did/vc/jsonrpc/jsonschema stdlib, XAP advances — [release](https://github.com/cx-home/cx/releases/tag/v0.11.0) |
| [v0.10.1](RELEASE_NOTES_v0.10.1.md) | 2026-06-15 | Version-hygiene patch; VERSION file becomes the single source of truth — [release](https://github.com/cx-home/cx/releases/tag/v0.10.1) |
| [v0.10.0](RELEASE_NOTES_v0.10.0.md) | 2026-06-14 | `-gc e` hardening + performance under concurrency — [release](https://github.com/cx-home/cx/releases/tag/v0.10.0) |
| [v0.9.0](RELEASE_NOTES_v0.9.0.md) | 2026-06-13 | Memory model: Perceus-style RC front line + precise STW backstop (`-gc e`) |
| [v0.8.0](RELEASE_NOTES_v0.8.0.md) | 2026-06-09 | Data+code unification: CXPath value kind, `[?match]` / `[?modify]`, module system, bundled stdlib; API/format-stability boundary |
| v0.7.x | 2026-05 | Proof-of-concept line (superseded); the cxpath/cxquery surface was retired and replaced by CX code in v0.8.0 — see [`RELEASE_NOTES_v0.7.0.md`](RELEASE_NOTES_v0.7.0.md) |
| [v0.6.0](RELEASE_NOTES_v0.6.0.md) | 2026-05 | Production-hardening: schema language, namespaces, ID/IDREF, delimited formats, release-hygiene docs — [release](https://github.com/cx-home/cx/releases/tag/v0.6.0) |
<!-- version-literal-ok:end -->

---

## Deliberate non-features

Decisions, not gaps.

- **External entity references.** They are the attack surface behind XXE and
  billion-laughs. `[?cx include=...]` covers file inclusion without it.
- **An `xml:space="preserve"` equivalent.** Quoted strings preserve, unquoted
  bodies normalize, raw-text blocks (`[# ... #]`) preserve verbatim. A
  per-element override would be a third way to say the same thing.
- **More than one character encoding.** CX is UTF-8.
- **MessagePack / CBOR / Protobuf as conversion targets.** The CX binary wire
  formats cover the compact-wire need. Third parties can write codecs against
  the C ABI.
- **DOCTYPE as an active declaration.** CX parses DOCTYPE for XML round-trip
  only. Validation is `.cxs`.

---

## Updating this document

- When a "Now" or "Next" item ships, remove it here. The record moves to
  `CHANGELOG.md` and the release notes.
- Derive "Next" from the open tracker. The owner decides priority.
- When a capability is rejected, add it under "Deliberate non-features" with
  the reason.
