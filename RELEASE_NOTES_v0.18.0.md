# CX v0.18.0 — Release Notes

What v0.18.0 adds, what it changes, and what to do before you upgrade.
Every issue has its own line in [`CHANGELOG.md`](CHANGELOG.md).

**Tag:** `v0.18.0`. **Date:** set when the tag is cut. Current to 2026-12-20,
`release/0.18` at `d6c41dbb5` and the riders of its last merge train.

**Before you upgrade:** republish feature packages. The feature runtime's
entry points take `$host` where they took a store handle. See
[Migration](#migration).

## Speed

Every number here is a row on the
[report card](https://cxhome.org/report-card.html).

- **Native against CPython.** spectral-norm runs in 0.84 s against 103.57 s,
  123× faster, n-body 48.6× faster and a 100 MB CSV aggregate 7.7× faster,
  each on less memory
  ([same program, same box, same run](https://cxhome.org/report-card.html#native-vs-python)).
- **Native against DuckDB and polars.** Level with the best of the two on all
  22 TPC-H queries, time and memory, and ahead on the 15 H2O queries
  ([the native rows](https://cxhome.org/report-card.html#language-native)).
- **Native against Go.** mandelbrot at 16,000 runs in 459.9 ms against
  472.2 ms
  ([the native rows](https://cxhome.org/report-card.html#language-native)).
- **The store against RocksDB.** Level with one writer, 1.95× ahead with 16
  (3,072 appends a second against 1,574) and ahead with 64 (9,199 against
  7,122); peak memory on the 60-second heavy-write run is behind, 371.1 MB
  against 281.0 MB
  ([the platform rows](https://cxhome.org/report-card.html#platform),
  [cx-private#2123](https://github.com/cx-home/cx-private/issues/2123)).
- **The store's append has a limit a test holds.** A journal `append-all`
  with its close costs 380 ns a record and peaks at 17.06 MB at 768,000
  records
  ([the append row](https://cxhome.org/report-card.html#cs197-append-fixed-limits)).
- **A connector against Python.** A walk of 100,000 records from a paged API
  into a table takes 0.4742 s against 0.4757 s, on 37.70 MB against 36.50 MB
  ([the walk row](https://cxhome.org/report-card.html#cn58-walk-to-table-vs-python)).
- **Parallel.** `[par]` on 28 workers, interpreted, aggregates the 100 MB CSV
  in 0.054 s against 3.54 s for Python's multiprocessing pool
  ([the interpreted rows](https://cxhome.org/report-card.html#language-interpreted)).

## New

- **A first page that says what CX is.** The guide now opens on
  "What is CX?": what CX is, the axiom, and seven figures drawn from the
  registry when the page is built. The figures show data and code as two
  halves of one form, pieces chaining output to input, the same pattern in
  what ships and in what you write, code running only when allowed, an agent
  writing a document and not an action, one source run interpreted or native,
  and every library and platform component by name with a link to its page
  ([cx-private#2178](https://github.com/cx-home/cx-private/issues/2178)).
- **Native executables.** `cx build --native` runs the program once on a
  training input, compiles each function it can to native code, and keeps the
  rest on the evaluator. String loops, `[?match]` on strings, templates,
  `[?zip]`, `[?map]`, closures, `[?reduce]` and the column verbs compile, so
  `fasta`, `k-nucleotide`, `regex-redux`, `reverse-complement` and
  `binary-trees` compile whole. `--native-only` and `CX_NATIVE_STRICT` name
  every function that did not compile and fail the build.
- **Column data and table verbs.** Shaped record lists live in an
  Arrow-compatible columnar layout
  ([cx-core-data#76](https://github.com/cx-home/cx-core-data/issues/76)).
  They read from CSV, JSON, SQLite, Arrow IPC and Parquet, and pass to Arrow
  without a copy. New verbs: `pivot` and unpivot, window verbs (rolling, rank,
  `lag` and `lead`, cumulative), `resample`, the as-of join, and missing-value
  handling
  ([cx-core-code#165](https://github.com/cx-home/cx-core-code/issues/165)–[#168](https://github.com/cx-home/cx-core-code/issues/168)).
  A 10-million-row pivot takes 38.8 ms against 232.6 ms for pandas
  ([interpreted rows](https://cxhome.org/report-card.html#language-interpreted)).
- **Spreadsheets.** `cx-stdlib/xlsx` reads and writes `.xlsx`, sheet
  protection included
  ([cx-core-code#157](https://github.com/cx-home/cx-core-code/issues/157)).
  Reading a workbook a row at a time takes 1.54 s and 15.30 MB against
  13.49 s and 50.08 MB for openpyxl
  ([interpreted rows](https://cxhome.org/report-card.html#language-interpreted)).
- **The store speaks the Postgres wire protocol and runs as a cluster.**
  DBeaver and `psql` browse a cx store over its Postgres listener, with
  SCRAM-SHA-256-PLUS on SSL sessions
  ([cx-platform-store#92](https://github.com/cx-home/cx-platform-store/issues/92),
  [#105](https://github.com/cx-home/cx-platform-store/issues/105)). A
  replication group replaces a killed leaseholder without losing an
  acknowledged write, and a rolling upgrade of a three-node store fails no
  write
  ([cx-private#2033](https://github.com/cx-home/cx-private/issues/2033)–[#2036](https://github.com/cx-home/cx-private/issues/2036)).
  An ownership move stalls writes for 662 ms at 100,000 entries and 950 ms at
  10 million, and loses none
  ([own-bound rows](https://cxhome.org/report-card.html#own-bound)).
- **Connectors.** Google Sheets, Drive and Docs behind one sign-in
  ([cx-platform-connector#34](https://github.com/cx-home/cx-platform-connector/issues/34)–[#37](https://github.com/cx-home/cx-platform-connector/issues/37)),
  SSE and WebSocket gateways, OpenPGP files over SFTP, and seven reference
  connectors: REST, database, inbound webhook, GraphQL, SOAP, a flow across
  two of them, and a bulk export. A walk or a sync takes `pace` and waits for
  the vendor's window, a restarted walk resumes at its next page, and
  `auth=refresh-token` rotates the stored token
  ([cx-platform-connector#66](https://github.com/cx-home/cx-platform-connector/issues/66),
  [#70](https://github.com/cx-home/cx-platform-connector/issues/70), [#72](https://github.com/cx-home/cx-platform-connector/issues/72),
  [#83](https://github.com/cx-home/cx-platform-connector/issues/83)). A `kind=bus` gateway over a served fabric
  commits a processed message exactly once
  ([#47](https://github.com/cx-home/cx-platform-connector/issues/47)).
- **Files, one way.** Read, write and update work the same across local
  paths, HTTP(S), FTP, FTPS, SFTP and S3
  ([cx-private#2125](https://github.com/cx-home/cx-private/issues/2125)).
- **Libraries over HTTPS.** `cx lock` fetches each `https://` library and
  writes its hash to `cx.lock`; a changed remote file refuses `CXER0209`, and
  a built executable loads the locked library
  ([cx-core-code#347](https://github.com/cx-home/cx-core-code/issues/347), [#348](https://github.com/cx-home/cx-core-code/issues/348)). The guide's
  "Write a library and share it" walks it end to end
  ([cx-private#2129](https://github.com/cx-home/cx-private/issues/2129)).
- **Standard library.** ECDH key agreement, process resource limits,
  `cx-stdlib/ffi` for calling C (behind `--allow-ffi`), complex numbers,
  `env:stack`, `io:truncate`, `strings:strip-prefix` and `strip-suffix`.
- **SAML 2.0.** `cx-stdlib/saml` verifies a service provider's responses
  (#1091). `verify` takes the raw XML and the IdP's public keys and returns
  the verified subtree, never a yes beside a document, so a signature-wrapping
  attack has no unverified node to read. SHA-1 and every transform beyond
  enveloped-signature and exclusive C14N refuse by name. `KeyInfo` is never
  read. 81 cases are pinned against libxml2's canonical bytes.
- **Install with Homebrew and pip.** `brew tap cx-home/cx`, then
  `brew install cx-home/cx/cx`. The Python binding is on PyPI
  ([cx-private#2043](https://github.com/cx-home/cx-private/issues/2043),
  [#2044](https://github.com/cx-home/cx-private/issues/2044)).
- **Editors.** A tree-sitter grammar, Vim and Neovim support, and a Mason
  package for the `cx` language server
  ([cx-private#2041](https://github.com/cx-home/cx-private/issues/2041),
  [#2042](https://github.com/cx-home/cx-private/issues/2042)).
- **The collector.** The V fork's garbage collector lets native code attach
  threads, pin objects and enter safe regions, and frees a dropped closure's
  context
  ([cx-home/v#47](https://github.com/cx-home/v/issues/47),
  [#105](https://github.com/cx-home/v/issues/105),
  [#67](https://github.com/cx-home/v/issues/67)).

## The split

CX is a graph of repositories, pinned by commit in `deps.cxd`
([#1589](https://github.com/cx-home/cx-private/issues/1589),
[#1591](https://github.com/cx-home/cx-private/issues/1591)).

- **Two rings.** `cx-core-data` is the data format. It cannot execute.
  `cx-core-code` is the language. It cannot reach a socket, a store or a
  protocol. The build enforces both.
- **Platform**, one repository a product: `cx-platform-net`, `-mail`,
  `-store`, `-db`, `-identity`, `-fabric`, `-xsp`, `-xap`, `-connector`,
  `-sso`, `-flow`, `-ux`, `-agent`.
- **Bindings:** `cx-binding-python`, `-go`, `-rust`, `-v`. The `-typescript`,
  `-java`, `-kotlin`, `-csharp`, `-swift` and `-ruby` bindings are archived.
- **Ecosystem:** `cx-registry`, `cx-decisions`, `cx-tooling`. The reference
  applications live in `cx-platform-reference`.
- **`cx`** is what you install. It pins 24 repositories, and `make deps-sync`
  fetches each pin and stops on a stale one. A release ships what is pinned.
- The documentation is one site, built from `docs-src/`, with a short README
  in each repository.
- The project's own build, merge and release run on `cx flow`.

## Grammar and composition

- **A feature's rules run** (#1301–#1307, #1193). A `[rule]` used to carry
  prose that nothing evaluated. Now, before anything is appended:
  - a noun's `[field]`s, their `type=` and the valid-time axis are part of
    the composed grammar, so a client needs only the served grammar;
  - `[check]` is a pure predicate over the intent and the merged row
    (`CXER4865`), `kind=cardinality` counts sibling nouns (`CXER4866`), and
    `[transition]` is a state machine on an enum field (`CXER4868`);
  - `[$xap:state RT PATH {at-seq: N, valid-at: T}]` reads at a journal
    position and a valid time together;
  - a `derived=true` noun carries its own `[fold]` over its `[from …]`
    sources.
- **A rule gives the same answer for every caller.** `[check]` and `[fold]`
  see their own bindings, the built-in operators, and `cx-stdlib/strings`,
  `math` and `re`. A call to any other module is a compose-time conflict.
- **The feature runtime takes the deployment context** (#1210, #1260).
  `readout`, `apply` and `simulate` receive one
  `[host tenant=… [store …] [journal …]]` element, so a feature appends to
  its own tenant's journal. The host's `POST /intent` journals the whole act,
  `[do 'ns/verb' [field value]…]`, so a host-committed act replays from the
  journal. An `actor=` that does not match a proven principal is refused.

## Flow

- **[cx-platform-flow#3](https://github.com/cx-home/cx-platform-flow/issues/3) — who performs a step.** `by=:principal`, `:agent` or `:peer`. A step can offer work, escalate along a ladder, require a `quorum=`, send a `[notify]`, and be claimed, released or reassigned.
- **[cx-platform-flow#4](https://github.com/cx-home/cx-platform-flow/issues/4) — `fleet`.** A live view of every run a party holds, with a pure check for stalled runs.
- **[cx-platform-flow#5](https://github.com/cx-home/cx-platform-flow/issues/5) — `migrate`.** Moves running instances to a new flow version. A dry run sorts each run into clean, drifted or refused.
- **[cx-platform-flow#6](https://github.com/cx-home/cx-platform-flow/issues/6) — flows across companies.** A `:peer` step is a delegated intent over XSP, answered by a signed acknowledgement.
- **[cx-platform-flow#7](https://github.com/cx-home/cx-platform-flow/issues/7) — operator actions.** `cancel`, `pause`, `resume`, `skip`, `retry-now` and `resolve`.
- **[cx-platform-flow#8](https://github.com/cx-home/cx-platform-flow/issues/8) — three more words.** `until`, `flow=` (a sub-flow by address) and `calendar=`.
- **[cx-platform-xap#1](https://github.com/cx-home/cx-platform-xap/issues/1) — the XAP host runs flows.** An `[on …]` row in the deployment document binds a flow. The runner's signing key and connector credentials come in through a secrets handle, never the document ([cx-platform-xap#9](https://github.com/cx-home/cx-platform-xap/issues/9)).
- **[cx-private#1498](https://github.com/cx-home/cx-private/issues/1498) — end users write automations.** "When X then Y" rules are composed in the studio or with `cx xap scaffold`, and published as a versioned feature.

## Changed

Each of these used to pass and now refuses, or answers differently.

- **A package signature covers the whole manifest, and you say whose
  signature you accept** ([cx-platform-xap#33](https://github.com/cx-home/cx-platform-xap/issues/33)).
  Before, the signature covered only the content hash: a manifest whose
  `requires` or `exports` were changed after signing still verified, a
  package signed with any key verified, and required packages were pinned
  without being verified. Now `pkg-verify`, `pkg-install`, the `requires`
  closure, a `pkg:` load and host boot run one chain: content hash, a
  signature over the whole manifest (`CXER4882`), a publisher you named
  (`CXER4888`), and the same for every required package. `versions=` on a
  `[require]` reads `1.2.0`, `1.x`, `1.2.x` or `*`. See Migration.

- Feature entry points take `[host tenant=… [store …] [journal …]]`, not a
  store handle (#1210). See Migration.
- `POST /intent` journals the `[do …]` act. The `[intent …]` body is retired
  (#1260). See Migration.
- `[check]` and `[fold]` never see the caller's `[?lib]` set.
- A feature name containing `/` refuses (#1191).
- `type=` on a grammar field resolves to the closed scalar set, a sibling
  noun or a `[types]` declaration. Free text does not compose.
- A default-pure module def that calls an impure one refuses `CXER0233` at
  load (#1298, #1288).
- `S021` (incomplete required key set) and `S022` (duplicate or empty enum
  members) are schema errors.
- Diagnostics print an atom bare (`:gone`) and a string quoted (`'gone'`).
- An unreachable journal store reports the store fault, not a chain-integrity
  finding (#1293).
- `map:entries` answers (key, value) pairs, so
  `[?for [in ($k, $v) [$map:entries $m]] …]` walks a map
  ([cx-core-code#197](https://github.com/cx-home/cx-core-code/issues/197)).
- A typed table cell that is not its type's spelling (`abc` as `::int`)
  refuses `CXER0290`
  ([cx-core-data#90](https://github.com/cx-home/cx-core-data/issues/90),
  [cx-private#2024](https://github.com/cx-home/cx-private/issues/2024)).
- `[$string]` of more than one item refuses `CXER0100`
  ([cx-core-code#193](https://github.com/cx-home/cx-core-code/issues/193)).
- `time:parse-rfc3339`, `parse-date` and `parse-duration` refuse strings that
  are not RFC 3339 dates or ISO 8601 durations
  ([cx-core-code#128](https://github.com/cx-home/cx-core-code/issues/128)).
- A `[?const]` inside a body refuses. Constants are top-level
  ([cx-core-code#235](https://github.com/cx-home/cx-core-code/issues/235)).
- `[set-attr NAME ()]` refuses an empty value
  ([cx-core-code#214](https://github.com/cx-home/cx-core-code/issues/214)).
- A program with invalid UTF-8 is a parse error, exit 1
  ([cx-private#1567](https://github.com/cx-home/cx-private/issues/1567)).
- `[?cx include]` needs the `read` grant and path admission
  ([cx-private#1556](https://github.com/cx-home/cx-private/issues/1556)).
- `cx build` refuses a module whose `def` body does not parse
  ([cx-core-code#275](https://github.com/cx-home/cx-core-code/issues/275)).
- The store's SQL facade builds no index or cache unless the store's options
  ask for one
  ([cx-platform-store#94](https://github.com/cx-home/cx-platform-store/issues/94)).
- A builtin called with too few arguments answers `CXER0100` naming the
  builtin. It used to end the process
  ([cx-core-code#415](https://github.com/cx-home/cx-core-code/issues/415)).
- `=` and `!=` answer the error when forcing a lazy operand fails, not
  `false` or `true` ([cx-core-code#404](https://github.com/cx-home/cx-core-code/issues/404)).
- `re:find-from` reads its position as a 1-based codepoint position
  ([cx-core-code#401](https://github.com/cx-home/cx-core-code/issues/401)).
- `cx.lock` is read from beside the program's source file, not the working
  directory ([cx-core-code#357](https://github.com/cx-home/cx-core-code/issues/357)).
- `http:send` and `http:get` send `Accept-Encoding: gzip` unless the caller
  sets the header, and the options set on `[$http-client:client]` reach every
  request ([cx-core-code#381](https://github.com/cx-home/cx-core-code/issues/381), [#370](https://github.com/cx-home/cx-core-code/issues/370)).
- `io:update-file` over HTTP and HTTPS refuses a stale update `CXER3417` and
  no longer creates an absent file
  ([cx-platform-net#31](https://github.com/cx-home/cx-platform-net/issues/31), [#32](https://github.com/cx-home/cx-platform-net/issues/32)).
- A connector act verb not declared `idempotent=true` is not sent again on a
  500. A `kind=http` response over the 64 MiB body bound refuses `CXER6323`,
  and a `walk-each` page over 100,000 items refuses `CXER6324`
  ([cx-platform-connector#69](https://github.com/cx-home/cx-platform-connector/issues/69), [#67](https://github.com/cx-home/cx-platform-connector/issues/67),
  [#68](https://github.com/cx-home/cx-platform-connector/issues/68)).

## Migration

- **Republish feature packages** against toolchain v0.18.0 or later. The
  `readout`, `apply` and `simulate` argument is a `$host` element. A module
  built against the old contract loads, then fails at its first store call.
- **Sign published packages again.** A signature made before this release
  is refused (`CXER4882`). Sign the manifest with `pkg-sign` and publish it
  under the same name and version; `pkg-publish` admits a manifest that
  differs only in its signature. A manifest hash you pinned before
  (`pkg:name@version#sha2-256:…`, an installed deployment row) names the old
  manifest: pin the new one, or install again.
- **Name the publisher you accept.** By name, `pkg-verify` and `pkg-install`
  take `{publishers: {<package>: <did>}}`, or the deployment document carries
  a `[publishers [publisher name=… did=…]]` block. A `pkg:name@version` load
  with no `#hash` reads the file `CX_PKG_PUBLISHERS` names. With none of
  these a package referenced by name is refused (`CXER4888`); referenced by
  manifest hash it needs none.
- **Post the act form to `POST /intent`:** `[do 'ns/verb' [field value]…]`,
  bare or inside `[event actor=? focus=? [do …]]`. The old
  `[intent verb= field=…]` body answers `ok=false reason=intent-form-retired`.
- **A `[check]` or `[fold]` that called a module through the caller's
  imports** is a conflict. Use `strings`, `math` or `re`, or file the case
  for another module.
- **A free-text `type=`** does not compose. Declare it as a `[types]` member
  or a sibling noun.
- **`cx-home/cx-v` is retired.** The V fork is `cx-home/v`, branch
  `cx-patches-0.18`.
- **The single repository is gone.** `cx` still pins and builds everything a
  user needs. To build one product or binding, pin its `cx-platform-*`,
  `cx-binding-*` or `cx-core-*` repository from `deps.cxd`.

## Known state

- **The store past 2 GiB.** A store whose active log or pack file passes
  2 GiB opens again. Journals of 12, 48 and 100 million records written by
  `append-all` each read back whole after a close and a reopen
  ([cx-platform-store#223](https://github.com/cx-home/cx-platform-store/issues/223), [#226](https://github.com/cx-home/cx-platform-store/issues/226)). Its closing
  comment lists the size limits. One commit into the active log is refused
  with `CXER4600` at the 2 GiB view limit less a 256 MiB reserve, and the
  next page appends. A record on the run lane holds 64 KiB; a larger one
  takes the classic lane. A stream counts its records in a 32-bit sequence,
  read as far as 1,000 million records.
- **Open: append time past 12 million records.** The time to append a record
  still rises with the stream's size
  ([cx-platform-store#227](https://github.com/cx-home/cx-platform-store/issues/227)).
- **Open: past 100 million records.** A store's memory and its pack sizes
  grow with the store. No record is lost: a store of 1,000 million records
  reopened and counted every one
  ([cx-platform-store#228](https://github.com/cx-home/cx-platform-store/issues/228)).
- **Open: peak memory against RocksDB** on the heavy-write run, the row under
  Speed ([cx-private#2123](https://github.com/cx-home/cx-private/issues/2123)).
- The store's FTP and FTPS backends are still in the binary
  ([cx-platform-store#144](https://github.com/cx-home/cx-platform-store/issues/144)).
- Component repositories are private. Each goes public at the cut, after its
  own `check-no-consumer-terms` run and a secrets scan. `cx-private` stays
  private.

## Toolchain

- **V:** the fork `cx-home/v`, branch `cx-patches-0.18`, at
  `1a018eb4ff825472f7c03e81a5fedc49f899e5e9` through the `third_party/v`
  submodule. Every V product builds with that commit. A `v-fork=` value in
  `deps.cxd` marks a row as a V repository; it does not choose the compiler.
- **Pins:** `cx-core-code` at `505093922e700b2f5dd1a0685b9b6c6c232f36fa`,
  `cx-core-data` at `39a02a3fde8a9a7386108f53a2298f056a6c3445` and
  `cx-platform-store` at `9848eb58c005f45d4770eb69feffb7dde870b552`.
  `deps.cxd` carries every other pin.
- **C compiler:** the system C compiler through V, with profile-guided
  optimisation (`make build-vcx-pgo`) at the tag.
