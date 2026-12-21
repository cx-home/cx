# `cx-platform/shell` — one host, features by pin, three ways in

```cx
[module-meta name=shell ring=none group=platform tier=basic status=current]
```

**Status:** APPROVED, 2026-10-25, written from `design/vision.md` §4,
§4.1–§4.3, §7, §10 and §11a and the owner's rulings of 2026-10-24
(cx-decisions `ledger/rulings_2026_10_24_shell.md`: SHELL-1a, SHELL-2a,
SHELL-4a, SHELL-6a, SHELL-8a, SHELL-12a). It is row 1 of `design/effort.md`
(#5 under epic #4). It moved here from `spec/02-working/shell.md` (SHELL-2a's
name) in the commit where its corpus, `conformance/shell.cxd`, is green;
`status=new` flipped to `current` in the same commit.

**Convention:** every claim is a numbered sentence, cited `§n.m`. MUST, MUST
NOT and MAY are normative. Output roots and child names carry the prefix
`sh:`. The shell registers no error band of its own: every refusal it raises
is a code the xap market and host already own (§8).

**Plain words:** "the bundle" is the shell's deployment document; "a feature"
is a feature package (market §1, §1.2); "the registry" is the store
`CX_REGISTRY` binds (market §6.2); "the host" is `[$xap:host]` (market §6.3);
"the shell" is this module.

---

## 1. Scope

- **§1.1** The shell is a host xap (SHELL-1a). It owns the bundle, the
  workspace, the feature loader, sign-in and policy taken from the xap kernel,
  and the three ways in. It holds no feature logic: every verb a person, a
  terminal or an agent reaches is a verb of a loaded feature, except the
  shell's own four verbs of §6.2.
- **§1.2** One executable (vision §4.3). The shell is compiled into `cx` and
  reached as `cx shell` through the CLI verb-registration hook (RULED: D73a),
  exactly as `store-serve` and `fabric-serve` are (§6.5). It never starts a
  second rendering stack and never forks the host.
- **§1.3** A feature never imports the shell (SHELL-8a, vision §11a case 3).
  Nothing in a feature package may name `cx-platform/shell`; the loader
  refuses a feature whose code does (§4.6). Every feature the shell's bundle
  ships is graded under a bare xap host as well as under the shell (§9.3).
- **§1.4** Features load by pin (SHELL-4a). A feature built into an edition
  (§2.5) and a feature loaded from the registry after the build run the same
  package through the same contract; a feature cannot observe which way it
  got in.
- **§1.5** The shell boots with zero features. A bundle with no `[feature]`
  row is valid, boots in all three ways in, and answers every shell verb.
- **§1.6** Not here: the editor (`spec/02-working/editor.md`), the notebook
  (`spec/02-working/notebook.md`), paid tiers (SHELL-3a; a paid feature is a
  package like any other and the loader's entitlement check of §4.4 is the
  only place the shell knows about tiers), cross-organization workspaces
  (vision §9).

## 2. The bundle

- **§2.1** The bundle is an ordinary xap deployment document (market §6.3),
  root `[xap name=… version=…]`, conventionally the file `shell.xap.cxd`
  (SHELL-2a). The shell adds no element to the deployment grammar.
- **§2.2** A `[feature]` row in the bundle's `[features]` block MUST be
  pinned: `name=`, `version=`, `manifest=` (the manifest's Tier-1 address)
  and `hash=` (the content tree's). An authored row (no pins) refuses
  `CXER4880`, as it does for the host.
- **§2.3** The repository ships the basic edition's bundle at its root as
  `shell.xap.cxd`. At this row it carries zero features; each basic feature
  joins it with one pinned row when its own row lands (SHELL-12a).
- **§2.4** The bundle a session uses is, in order: `--bundle <path>` on the
  command line; else `shell.xap.cxd` at the workspace root (§3.1); else the
  basic edition's bundle compiled into the executable (§2.3).
- **§2.5** An edition is a bundle built native (SHELL-4a): `cx build` over a
  bundle compiles the shell and the bundle's features into one executable.
  A row added to a workspace's bundle after the build is loaded from the
  registry by pin and run interpreted (§4). Nothing in this row waits on the
  native build (vision §7).

## 3. The workspace

- **§3.1** A workspace is a directory, its root. The root is `--root <dir>`
  when given, else the nearest ancestor of the current directory that holds a
  `shell.xap.cxd`, else the current directory.
- **§3.2** The workspace document is what the shell has open: the root, the
  bundle it read, every feature row of that bundle with the loader's verdict,
  and the principal the session runs as. `cx shell status` prints it:

```cx
# verify-skip — shape template: `<…>` marks values
[sh:workspace surface=1 root=<dir> bundle=<path | builtin>
  bundle-address=<sha2-256:…>
  [sh:principal id=<principal> via=<local | session | bearer>]
  [sh:feature name=<n> version=<v> manifest=<sha2-256:…>
     status=<loaded | refused> [sh:verbs [verb name=<v>]*]? [sh:error …]?]*
  [sh:error code=CXER4906 …]?]
```

- **§3.3** `bundle-address` is the `cx hash` of the bundle as read; two
  sessions over the same bundle answer the same address.
- **§3.4** `[sh:feature]` rows appear in the bundle's row order. A loaded
  feature lists its verbs (its command defs' names, §4.5) in source order. A
  refused feature carries its refusal as `[sh:error code= message= stage=?]`
  (§4) and no verbs. A refusal is written data, never a computed `[err]`
  value, so reading the workspace never raises; the bundle-level fulfilment
  refusal (§4.3) is a `[sh:error]` child of the root.
- **§3.5** The workspace document is computed, never stored: the shell keeps
  no state of its own between invocations. What a feature keeps (a sidecar, a
  journal, a session) is the feature's (SHELL-8a).

## 4. Loading

- **§4.1** The loader reads the bundle once and checks every `[feature]` row
  before any feature runs. With no registry bound, every feature row refuses
  `CXER4889 E_XAP_PKG_REGISTRY_UNBOUND`; a bundle with zero rows needs no
  registry.
- **§4.2** Each row runs the market's fail-closed chain (market §6.1
  `pkg-verify`, §3): the manifest at `manifest=` is fetched by its address,
  never by alias (absent: `CXER4886`); the content tree re-hashes to the
  manifest's `hash=` (else `CXER4881`, which an honest content-addressed
  store never lets happen, market §6.1); the detached signature verifies
  against the publisher DID (else `CXER4882`); and the manifest's name,
  version and `hash=` equal the row's (else `CXER4888`).
- **§4.3** The fulfilment check (RULED: 1359-a) runs over the same read of
  `[features]`: a feature that declares no runtime module of its own and that
  no `[fulfilment]` row stands behind refuses `CXER4906
  E_XAP_FEATURE_UNFULFILLED`, naming every such feature.
- **§4.4** Where the bundle's install policy demands an entitlement
  (`require-entitlement`, market §6.1), the row's license VC is verified with
  `[$xap:license-verify]`; absent or failing, `CXER4883`. The shell has no
  other notion of a tier (SHELL-3a).
- **§4.5** A row that passes yields its verbs: the command defs its
  `<name>.cx` code entry declares (market §6.2, RULED: #728 CK-3), each with
  its `[fn-doc]`.
- **§4.6** A feature whose code entry names `cx-platform/shell` in a
  `[?lib]` refuses `CXER4884 E_XAP_PKG_GATE_REJECTED` with
  `stage=imports-shell` (§1.3).
- **§4.7** Report-every: the loader checks every row and the workspace
  document carries every refusal; it never stops at the first. A session
  whose bundle has a refused row still answers `status` (§6.2); every other
  verb refuses with the first refusal (`[sh:error]`) until the bundle is
  fixed. A half-loaded shell does not serve.

## 5. Sign-in and policy

- **§5.1** At the terminal the session is one local principal (vision §4.2):
  `principal:local:<user>`, `via=local`, with the grants the `cx` process was
  started with. No server, no sign-in.
- **§5.2** Served (§6.3), sign-in is the host's: the bundle's `[runtime]`
  session binding (cx-platform/session) resolves each request's principal,
  the cookie a sign-in set or a bearer minted for a CLI or an agent, and
  every act commits as that principal (xap serve's `session:`). A
  journal-bound bundle served with no session binding refuses at boot, as the
  host does (`E_XAP_SERVE_UNATTRIBUTED`).
- **§5.3** Policy is the bundle's: its `[principals]` roles, each feature's
  `[governance]` grants and the `[agents]` capabilities become the runtime's
  dials (market §6.3 step 3). The shell adds no policy of its own.
- **§5.4** A feature verb run from the terminal runs with no grant the shell
  process does not hold: the shell runs it under the same grants it was
  started with, and never widens them.

## 6. The three ways in

- **§6.1** Every verb returns a CX document. The terminal prints it, the web
  surface renders it through the ux emitter, an agent receives it as a tool
  result. No way in holds logic (vision §4.1 seam 5).
- **§6.2** The terminal: `cx shell` with no argument is `cx shell status`.
  The shell's own verbs are:

| Verb | Does | Output root |
|---|---|---|
| `status` | loads the bundle and prints the workspace document (§3.2) | `sh:workspace` |
| `serve` | serves the bundle over HTTP (§6.3) | the host's surface |
| `tools` | prints the MCP projection of every loaded feature (§6.4) | `sh:tools` |
| `mcp` | runs the MCP server over stdio for the loaded features (§6.4) | MCP JSON-RPC |

- **§6.2a** Any other first word names a feature: `cx shell <feature> <verb>
  [<args>]` runs that feature's command def `<verb>` with the remaining
  arguments and prints its result. A word that is neither a shell verb nor a
  loaded feature refuses with `[sh:refusal reason=unknown-feature
  word=<w>]` listing every loaded feature as `[candidate]`; a verb the feature
  does not declare refuses `[sh:refusal reason=unknown-verb feature=<f>
  word=<w>]` listing the feature's verbs. Both exit 1. A feature's own name
  never shadows a shell verb: a bundle row named `status`, `serve`, `tools`
  or `mcp` refuses `CXER4880` at load.
- **§6.3** The web: `cx shell serve --url <host:port>` boots the bundle with
  `[$xap:host]` (market §6.3) — acquire, compose, govern, load, serve — in
  one process (vision §4.3), and the standard surface answers (`/grammar`,
  `/features`, `/surface`, `/intent`, `/stream`). With zero features,
  `/features` answers an empty feature list and `/surface` an empty surface.
- **§6.4** The agent: the MCP projection of a loaded feature is
  `cx-platform/tools`' `descriptors-of` over its code entry (RULED: 1352),
  each tool named `<feature>.<verb>`. `cx shell tools` prints
  `[sh:tools [tool …]*]` in bundle order, then source order; with zero
  features it is `[sh:tools]`. `cx shell mcp` serves the same descriptors as
  MCP `tools/list` through `cx-platform/mcp-server`. A `tools/call` never
  executes: the MCP boundary is propose-only (`mcp-server.md`, L113, L139,
  L140), so the reply carries the proposal's canonical text and its address,
  and a person approves it out of band (vision §10). The projection fails
  loud as the tools projection does (an undocumented command def refuses the
  whole projection, L143).
- **§6.5** `cx shell` is registered by the shell's own `init()` through
  `code.register_cli_verb` (RULED: D73a); cx's verb table lists it among the
  platform verbs; a profile without the platform refuses `cx shell` by name.

## 7. Native and loading

- **§7.1** An edition's features are compiled into its executable (§2.5); a
  row the edition did not carry is loaded from the registry through §4 and
  evaluated. Both go through the same §4 checks: a built-in feature is
  verified against its pin at boot like a loaded one.
- **§7.2** The shell's own code is cx (`x/shell.cx`), run by the evaluator;
  the verbs it spends its time in (parse, canonicalize, hash, diff, render,
  serve) are cx builtins and already native (vision §7).

## 8. Codes

- **§8.1** The shell raises only codes owned elsewhere: `CXER4880`,
  `CXER4881`, `CXER4882`, `CXER4883`, `CXER4884`, `CXER4886`, `CXER4888`,
  `CXER4889` (market §6.1) and `CXER4906` (market §6.3, RULED: 1359-a), each
  with the meaning its owner gives it. `[sh:refusal]` (§6.2a) is a value, not
  an error code: a word the shell does not know is an answer, not a fault.
- **§8.2** Every `sh:` name and attribute in §3.2, §6.2a and §6.4 is frozen
  at `surface=1`; growth adds attributes and children, never renames, as the
  editor's §8 does.

## 9. Conformance

- **§9.1** `conformance/shell.cxd`, graded by `make corpus` with the cx on
  PATH. Families:

| Family | Cases |
|---|---|
| bundle | the zero-feature bundle boots; the workspace document's shape (§3.2); `bundle-address` is the bundle's hash; an authored row refuses `CXER4880`; a row named after a shell verb refuses `CXER4880` |
| load | a pinned signed feature loads with its verbs; no registry: every row `CXER4889`; a manifest absent: `CXER4886`; name, version or content hash off the row: `CXER4888`; an unsigned manifest: `CXER4882`; report-every over two bad rows beside a good one; a feature importing the shell: `CXER4884 stage=imports-shell` |
| fulfil | a contract nobody fulfils: `CXER4906` naming every such feature |
| dispatch | feature and verb resolve to the pinned `[sh:call]` and its child program; an unknown word, an unknown verb and a refused feature answer `sh:refusal` with candidates |
| tools | zero features: `[sh:tools]`; a fixture feature: its descriptors named `<feature>.<verb>`, equal to `descriptors-of` over its code entry |

- **§9.2** What a case cannot hold is `real/shell_real.cx`, which spawns the
  cx on PATH and exits 1 naming the failed check, in `make check`: a verb run
  in a child cx against a file registry (§6.2a); `cx shell serve` answering
  `/features` over a real socket with zero features and with the fixture
  (§6.3); the fixture feature booting under a bare `[$xap:host]` without the
  shell (bare-host, SHELL-8a); `cx shell mcp` answering `tools/list` over
  stdio (§6.4).
- **§9.3** The fixture feature (`conformance/fixtures/hello/`) is a feature
  package sealed and signed into a planted registry by the case that uses it;
  it declares one command def and imports nothing of the shell.
