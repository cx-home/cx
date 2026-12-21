@[has_globals]
module code

import cx
import sync
import sync.stdatomic
import v.embed_file

// stdlib_bundle.v — bundled `cx-stdlib` sub-package skeleton (Phase 2.17).
//
// The `cx-stdlib` namespace is bundled with the CX binary
// D7 + stdlib.md (retired) §2: its bytes are part of the binary itself, no
// HTTPS fetch, no SRI verification, no version pin beyond the
// `bundled:<binary-version>` tag in cx.lock.
//
// This file ships the **signature-only skeleton** — each of the
// 14 frozen sub-packages from stdlib.md (retired) §3 is represented by a
// single CX source file whose [?def] declarations expose the public
// surface only. Bodies are `null` placeholders + TODO markers; full
// implementations land per the Phase 3.x per-sub-package companion
// specs (spec/03-approved/stdlib/strings.md, spec/03-approved/stdlib/json.md, etc.).
//
// The canonical, human-readable source files live under `/stdlib/` at
// the repo root and are the SINGLE SOURCE OF TRUTH. Each
// `stdlib_src_<name>` const below is `$embed_file('../../stdlib/<name>.cx')`
// — the bundled bytes ARE the on-disk file, embedded at compile time.
// Edit `/stdlib/<name>.cx`; there is no second copy to keep in sync.
//
// ── Registration surface ────────────────────────────────────────────
//
//   `register_bundled_stdlib(mut table)` populates every
//   `cx-stdlib/<name>` registered-name resolver into the supplied
//   ModuleTable. The loader's existing registered-name path
//   (module_loader.v::resolve_lib) handles them as ordinary in-memory
//   sources from there.
//
//   `bundled_stdlib_names()` returns the canonical list of the 14
//   bundled sub-package resolver names. Tests + tooling consume this
//   to assert surface completeness against stdlib.md (retired) §3.
//
//   `bundled_stdlib_source(name)` returns the source bytes for one
//   sub-package by registered-name. Used by Phase 2.18's `cx lock`
//   subcommand when materialising the `[modules]` entry for a
//   bundled-stdlib import.
//
// ── Spec cross-references ───────────────────────────────────────────
//
// bundling rule.
//   - stdlib.md (retired) §3 — frozen sub-package surface.
//   - spec/03-approved/core/lockfile.md §4.2 — `bundled:<version>` :resolved shape.

// CX_BUNDLED_STDLIB_VERSION matches the CX binary version — the
// `bundled:<v>` tag emitted into cx.lock entries for cx-stdlib
// imports tracks this value verbatim. Bumped lock-step with the
// binary; no independent stdlib version per stdlib.md (retired) §2.
pub const cx_bundled_stdlib_version = '0.8.0'

// ── Bundled source bytes ────────────────────────────────────────────
//
// One const per sub-package, each `$embed_file`-d from `/stdlib/<name>.cx`
// (the canonical on-disk source). The path is relative to THIS .v file
// (`vcx/code/` → `../../stdlib/`). Editing the on-disk file is the only
// way to change the bundled bytes.



// http-client — the Ring-1 half of http, a module of its own since 1427-e:
// the client verbs and the message codec, which is what `-d
// cx_no_pack_http_client` packs out and what a Ring-1 consumer (saml's
// metadata fetch, any program that only CALLS an endpoint) needs without a
// serving module. Its natives are already in vcx/code; this is its surface.














// stdlib_src_hash lives in vcx/code/stdlib_hash.v (per-module ownership).

// I4 (#651/#516): the env / random / sched embeds moved HERE from their
// pack files — module-loader source embeds are DATA and profile-invariant
// (the ring-2 store/journal/xap/fabric embeds below set the precedent at
// seam H). In an artifact built without a pack (-d cx_no_pack_*), loading
// the CX wrapper module still works; its bodies bottom out in builtins
// that refuse as undefined callables.

// stdlib_src_env lives in vcx/code/stdlib_env.v (per-module ownership).









// did/vc — deferred trust additions (std-lib/README §3.2; issue #26).


// xsp — XAP Stream Protocol frame codec (cx-platform-xsp:spec/03-approved/xap/xsp.md; issue #31).
// The frame codec is Ring 1 and pure, so its CX source lives beside its V
// dispatch (stdlib_xsp.v) in the core's stdlib/ and every profile answers
// `xsp-*` (cx-core-code#103, D76c); the protocol's spec and its auth module
// stay with the product, cx-platform-xsp (D65d, RS-31).


// jsonschema — JSON Schema 2020-12 validation (#6 S7; the keyword set of jsonschema.md §2.1, cx-core-code#88).

// graphql — the Ring 1 PURE GraphQL CLIENT codec (#1429, RULED: GQL-1, 1430-c).

// soap — the Ring 1 PURE SOAP codec (#1456, RULED: 1430-c).

// ws — the Ring 1 PURE WebSocket frame codec (#1086/#1461, RULED: INT-19).

// diagram — the §10.1.2 reference diagram renderer in pure CX (#758,
// RULED DR-1…DR-11 2026-08-20; wave 1 = Mermaid + all-format extract). Ring
// 1: its source lives in the core's stdlib/ beside the V half, which `cx
// diagram` runs in every profile (cx-core-code#103, D76c; it had left with
// cx-tooling, RS-12/D59a, and was embedded from the front door's deps/).

// map + array (#925, RULED: PYE-1): the XPath 3.1 §17 operation families
// over CXDM maps and arrays — the registered-but-sourceless gap this
// bundle entry closes. Wrappers over the map-/arr- natives
// (vcx/code/stdlib_map.v / stdlib_array.v).


// set (#1173, #1174; RULED: 1173-b, 1174-a, 1174-b, SETB-1, SETM-1): sets as
// maps with ignored values, and the fixed-point closure. Wrappers over the
// set- natives (vcx/code/stdlib_set.v); the closure's loop is CX.

// heap (gap-262, cx-private#1818 §43; RULED: GAPS-1): a persistent priority
// queue — wrappers over the heap- natives (vcx/code/stdlib_heap.v); the key
// callable is applied in the CX wrapper.

// decision (cx-private#1266; RULED: 1266-a, flow.md §4.14 WF-13): decision
// tables as data — decide and validate are pure CX over the table document,
// no natives (a closed condition form, never an expression language).

// pdf (cx-private#1833, split from #1813 §10, gap-042; RULED: STREAM-1): text
// extraction from a PDF byte string — wrappers over the pdf- natives
// (vcx/code/stdlib_pdf.v); pure, no I/O.

// image (cx-home/cx-core-code#112, split from cx-private#1909; RULED:
// STREAM-1): image derivatives from a byte string — wrappers over the image-
// natives (vcx/code/stdlib_image.v); pure, no I/O.

// zip (#1078, RULED: Z-1…Z-7): the zip archive codec over the bytes scalar
// kind — pack/unpack/entries/extract, pure, deterministic output. Wrappers
// over the zip- natives (vcx/code/stdlib_zip.v).

// xlsx (cx-core-code#157): the spreadsheet codec — xlsx and ods over bytes, and
// an .xlsx read or written a row at a time off an io handle. Pure CX surface
// over the xlsx-* / ods-* natives (vcx/code/stdlib_xlsx*.v).

// openpgp (cx-core-code#158): OpenPGP messages, keys and signatures. Pure CX
// surface over the openpgp-* natives (vcx/code/stdlib_openpgp.v).

// table (cx-core-code#165 #166 #167 #168; cx-private#1957 D5 (a)): pivot,
// window, resample and missing values over lists of records. Pure CX surface
// over the table-* natives (vcx/code/stdlib_table.v).

// parquet (cx pivots, cx-core-code#256): a result's rows to a Parquet file in
// one call — the table-parquet-write native (vcx/code/stdlib_parquet_write.v),
// the writer the columnar library's (cx-columnar), an error naming it elsewhere.

// oidc (#1090, RULED: O-1…O-8): the OpenID Connect relying party — the
// LOGIN half of enterprise SSO, composing crypto §3.10 for verification
// and http for transport. Natives in vcx/code/stdlib_oidc.v.

// tar (#1084, RULED: T-1…T-9): the tar archive codec over bytes — the
// unix-native half of the archive story, sibling to zip. tar.gz is
// composition with bytes:gzip, not a verb here.

// term — the raw-mode terminal module over the $term-* natives (#30); graduated
// from the x/ tier by the membership test (RULED: RS-5, #1591 item 7).

// scim (#1092, RULED: C-0…C-8 + C-2a/C-3a/C-8a): SCIM 2.0 provisioning
// SEMANTICS — the provisioning half of enterprise SSO, sibling to oidc's
// login half. A pure module, not a mounted service: the feature routes.

// sasl (#1085, RULED: 1085-a/1085-b): the SASL mechanism registry and
// framing codec — one gs2/base64 framing and one `[sasl-auth]` credential
// for smtp and imap both, so RFC 7628's gs2-header and RFC 4616's NUL
// placement have exactly one implementation and one attack corpus. Every
// verb is pure; the module has no effect point at all.
//
// sasl is Ring 1 and pure, and the ring decides where a module's code lives
// (RULED: D76c): its source, spec and corpus live in the core beside its V
// dispatch (stdlib_sasl.v), so every profile answers `sasl-*` and `code`
// compiles from cx-core-code + cx-core-data alone (cx-core-code#103; it had
// left with smtp and imap to cx-platform-mail, RS-12/RS-19, and was embedded
// from the front door's deps/).

// supervise (SUP-1, #765): restart policies over monitored workers —
// graduated + implemented 2026-08-20 with the module.

// ── Public surface ──────────────────────────────────────────────────

// bundled_stdlib_names returns the 14 frozen `cx-stdlib/*` resolver
// names per stdlib.md (retired) §3. Order is the §3-table order.
pub fn bundled_stdlib_names() []string {
	mut names := embedded_bundled_names()
	for n in g_product_source_names {
		if n !in names {
			names << n
		}
	}
	// the link kit's image (cx-private#2008): the bundled modules an
	// executable's payload carries, which no product registered there
	for n in payload_bundled_names() {
		if n !in names {
			names << n
		}
	}
	return names
}

// embedded_bundled_names is the resolver names whose sources this repository
// embeds. The cx-platform/* modules left (cx-core-code#72 step 3, RULED:
// STREAM-1): each product registers its own source from its module's init()
// (register_bundled_source below); the package repositories' (CX source,
// no V module) are registered by the front door that composes them, from a
// module of its own its cx, libcx and wasm entries import. Four Ring-1
// cx-stdlib modules whose .cx is still carried by a platform repository (ft,
// xsp, sasl, diagram) stay embedded here: the cli profile, which compiles no
// platform module, answers them.
fn embedded_bundled_names() []string {
	return [
		'cx-stdlib/strings',
		'cx-stdlib/json',
		'cx-stdlib/http-client',
		'cx-stdlib/re',
		'cx-stdlib/time',
		'cx-stdlib/math',
		'cx-stdlib/io',
		'cx-stdlib/bytes',
		'cx-stdlib/format',
		'cx-stdlib/path',
		'cx-stdlib/log',
		'cx-stdlib/hash',
		'cx-stdlib/env',
		'cx-stdlib/test',
		'cx-stdlib/random',
		'cx-stdlib/uuid',
		'cx-stdlib/csv',
		'cx-stdlib/url',
		'cx-stdlib/crypto',
		'cx-stdlib/geo',
		'cx-stdlib/graph',
		'cx-stdlib/mime',
		'cx-stdlib/validate',
		'cx-stdlib/email',
		'cx-stdlib/html',
		'cx-stdlib/i18n',
		'cx-stdlib/locale',
		'cx-stdlib/ft',
		'cx-stdlib/similar',
		'cx-stdlib/prof',
		'cx-stdlib/perf',
		'cx-stdlib/process',
		'cx-stdlib/ffi',
		'cx-stdlib/fp',
		'cx-stdlib/bus',
		'cx-stdlib/authz',
		'cx-stdlib/sched',
		'cx-stdlib/did',
		'cx-stdlib/vc',
		'cx-stdlib/xsp',
		'cx-stdlib/jsonrpc',
		'cx-stdlib/jsonschema',
		'cx-stdlib/graphql',
		'cx-stdlib/soap',
		'cx-stdlib/ws',
		'cx-stdlib/supervise',
		'cx-stdlib/diagram',
		'cx-stdlib/map',
		'cx-stdlib/array',
		'cx-stdlib/set',
		'cx-stdlib/heap',
		'cx-stdlib/decision',
		'cx-stdlib/pdf',
		'cx-stdlib/image',
		'cx-stdlib/zip',
		'cx-stdlib/xlsx',
		'cx-stdlib/openpgp',
		'cx-stdlib/table',
		'cx-stdlib/parquet',
		'cx-stdlib/oidc',
		'cx-stdlib/tar',
		'cx-stdlib/term',
		'cx-stdlib/scim',
		'cx-stdlib/saml',
		'cx-stdlib/sasl',
	]
}

// bundled_stdlib_source returns the source bytes for a single bundled
// sub-package by its resolver name (e.g. `cx-stdlib/strings`).
// Returns `none` for any name not in `bundled_stdlib_names()`.
pub fn bundled_stdlib_source(name string) ?string {
	// a product's own registration (cx-core-code#72): every cx-platform/*
	// module is answered from one; this repository embeds none of them.
	if src := g_product_sources[name] {
		return src
	}
	return embedded_stdlib_source(name)
}

// ── retired resolver names (RULED: RS-4; the x/ graduation, D45a) ──────────

// retired_bundled_names — every resolver name this binary once resolved and
// now REFUSES, mapped to the spelling that replaced it. RS-4 took `cx-xap` and
// `cx-fabric` out of namespaces of their own and put them under
// `cx-platform/`; the owner's D45a applied the same rule to the eleven
// `cx-x/<name>` experimental-tier modules, whose tier ceased to have a member.
// The old names are not kept as aliases, because an alias is a second spelling
// of one surface that every reader of an import has to know about for ever.
//
// This table is read in exactly two places, which is why it is one table: the
// loader's refusal (module_loader.v, `module_unknown_registered_error`) names
// the new spelling from it, and `cx --migrate-namespace --retired`
// (namespace_migrate.v) rewrites every `[?lib]` site from it — so the sweep
// and the refusal can never disagree about what is retired, and the sweep
// needs no file but the binary when a component repository runs it at its pin
// bump (RS-7, RS-8).
pub fn retired_bundled_names() map[string]string {
	return {
		'cx-xap':          'cx-platform/xap'
		'cx-fabric':       'cx-platform/fabric'
		'cx-x/run':        'cx-platform/run'
		'cx-x/llm':        'cx-platform/llm'
		'cx-x/mcp':        'cx-platform/mcp'
		'cx-x/mcp-server': 'cx-platform/mcp-server'
		'cx-x/a2a':        'cx-platform/a2a'
		'cx-x/a2a-xap':    'cx-platform/a2a-xap'
		'cx-x/adjudicate': 'cx-platform/adjudicate'
		'cx-x/tools':      'cx-platform/tools'
		'cx-x/ux':         'cx-platform/ux'
		'cx-x/ux-web':     'cx-platform/ux-web'
		'cx-x/ux-tui':     'cx-platform/ux-tui'
	}
}

// register_bundled_stdlib registers every `cx-stdlib/<name>`
// resolver from `bundled_stdlib_names()` into the supplied
// `ModuleTable`. The loader's existing registered-name resolution
// path (module_loader.v::resolve_lib) handles them as ordinary
// in-memory sources from there.
//
// Per: the loader's HTTPS fetch path is bypassed; no
// SRI verification; no transitive lockfile gate for bundled-↔-bundled
// edges. Callers wiring this into the lockfile path emit the
// `:resolved "bundled:<cx_bundled_stdlib_version>"` shape per
// spec/03-approved/core/lockfile.md §4.2.
pub fn register_bundled_stdlib(mut table ModuleTable) {
	for name in bundled_stdlib_names() {
		src := bundled_stdlib_source(name) or { continue }
		table.register_source(name, src)
	}
}

// ── Codec module surfaces (core, registry-driven — design D2/D3/D6) ──────────
//
// Codecs are CORE (spec/03-approved/core/codec.md), not stdlib modules: they
// are deliberately ABSENT from `bundled_stdlib_names()` (the frozen 37-surface)
// and have no std-lib/*.md `[module-meta]`. But codec.md §3 mandates an
// in-program surface `[$<codec>:parse|emit|parse-bytes|emit-bytes]`, reached via
// `[?lib 'cx-stdlib/<codec>']`. We register those module sources here, SYNTHESIZED
// uniformly from the codec name — there are no committed per-codec source files
// and nothing can drift from the registry (the synthesis IS the single source).
//
// Only the text codecs that lack a dedicated stdlib module are registered here;
// json/csv/url/html already ship richer dedicated modules, and the binary codecs
// (cxcol/data-bin/ast) are bytes-only ABI/CLI surfaces, not `[?lib]` targets.
pub fn bundled_codec_module_names() []string {
	return ['cx', 'xml', 'yaml', 'toml', 'md']
}

// codec_module_source synthesizes the uniform `[$<fmt>:…]` codec module surface
// (codec.md §3). Bodies forward to the registry-driven native primitives
// (`<fmt>-parse` etc., vcx/code/stdlib_codec.v → vcx/cx/codec.v node entry
// points). `pure` per §5 — codecs charge no capability.
//
// The `cx` codec additionally carries the `cx:` self-host core surface
// (spec/03-approved/stdlib/cx.md §2.1, #437): serialize / canonical / hash / diff /
// patch / to-format / from-format / equal / select forward to the native
// primitives in vcx/code/stdlib_cx.v. `carries-err` (§2.2, #1351 —
// RULED: 1351-a1) joins them: the err-result rule asked of RENDERED
// TEXT, the one question about a run's output that only the thing which
// renders the bytes can answer. The same primitives are also reachable
// with NO [?lib] at all (modules/cx.md §1 activation "Always") through the
// call-fallback chain; the [?def]s here keep `[?lib 'cx-stdlib/cx' as=…]`
// aliasing working like every other module.
fn codec_module_source(fmt string) string {
	stdatomic.add_u64(&g_codec_src_built, 1)
	mut n := CodecOut{}
	codec_module_source_into(mut n, fmt)
	mut o := CodecOut{
		buf: unsafe { malloc_noscan(n.n + 1) }
	}
	codec_module_source_into(mut o, fmt)
	return o.text(0)
}

// CodecOut takes a codec source's pieces: with no store it counts their bytes,
// with one it writes them (the store is made at the count: a source is one
// allocation, and codec_module_sources_build writes all five into one —
// `src += …` of interpolated pieces made every piece and every partial source
// its own allocation, 37 KB at a built program's start for 14 KB of text,
// cx-private#2052).
struct CodecOut {
mut:
	buf &u8 = unsafe { nil }
	n   int
}

// codec_tpl_mark stands for the codec's name in a template (a byte no source
// holds).
const codec_tpl_mark = u8(1)

// tpl takes a template: its bytes, the codec's name at each mark.
fn (mut o CodecOut) tpl(t string, fmt string) {
	mut from := 0
	for i in 0 .. t.len {
		if unsafe { t.str[i] } == codec_tpl_mark {
			o.raw(unsafe { t.str + from }, i - from)
			o.raw(fmt.str, fmt.len)
			from = i + 1
		}
	}
	o.raw(unsafe { t.str + from }, t.len - from)
}

@[inline]
fn (mut o CodecOut) raw(p &u8, n int) {
	if n <= 0 {
		return
	}
	if o.buf != unsafe { nil } {
		unsafe { vmemcpy(o.buf + o.n, p, n) }
	}
	o.n += n
}

// text ends the source begun at `from` with a NUL and answers it: a view of
// the store.
fn (mut o CodecOut) text(from int) string {
	unsafe {
		o.buf[o.n] = 0
	}
	s := unsafe {
		string{
			str:    o.buf + from
			len:    o.n - from
			is_lit: 1
		}
	}
	o.n++
	return s
}

fn codec_module_source_into(mut o CodecOut, fmt string) {
	o.tpl('[; cx-stdlib/\x01 — codec surface (core; codec.md §3). Synthesized
   from the codec registry; bodies forward to registry-driven native
   primitives. The CX tree is the universal pivot (codec.md §1). ]
[?def parse        scope=public pure [returns any]    (\$s::string) [\$\x01-parse \$s]]
[?def parse-bytes  scope=public pure [returns any]    (\$b::bytes)  [\$\x01-parse-bytes \$b]]
[?def emit         scope=public pure [returns string] (\$v::any)    [\$\x01-emit \$v]]
[?def emit-bytes   scope=public pure [returns bytes]  (\$v::any)    [\$\x01-emit-bytes \$v]]
', fmt)
	// The OPTIONAL with-opts pair (codec.md §3.2, RULED: TF-3 — #1121/#1115).
	// Synthesized only for a format that actually has options in that
	// direction: codec.md §3 provides the optional verbs "only where the
	// format warrants it", and a verb whose whole option vocabulary is empty
	// warrants nothing. Calling it on a format without options is then an
	// unknown callable — a refusal, not a silent no-op.
	if cx.codec_parse_opt_keys(fmt).len > 0 {
		o.tpl('[?def parse-with-opts scope=public pure [returns any]    (\$s::string \$opts::map) [\$\x01-parse-with-opts \$s \$opts]]\n', fmt)
	}
	if cx.codec_emit_opt_keys(fmt).len > 0 {
		o.tpl('[?def emit-with-opts  scope=public pure [returns string] (\$v::any \$opts::map)    [\$\x01-emit-with-opts \$v \$opts]]\n', fmt)
	}
	// parse-many (cx-private#1872 §8, ruling (a)): a format whose source may
	// hold a STREAM of documents (yaml's `---`) reads it whole into the
	// sequence of its documents, as json:parse-many reads concatenated values;
	// parse stays single-document and refuses a stream naming this verb.
	if cx.codec_is_multi_document(fmt) {
		o.tpl('[?def parse-many       scope=public pure [returns [sequence any]] (\$s::string) [\$\x01-parse-many \$s]]\n', fmt)
		o.tpl('[?def parse-many-bytes scope=public pure [returns [sequence any]] (\$b::bytes)  [\$\x01-parse-many-bytes \$b]]\n', fmt)
	}
	if fmt == 'cx' {
		o.tpl('[?def serialize    scope=public pure [returns string] (\$v::any)    [\$cx-serialize \$v]]
[?def canonical    scope=public pure [returns string] (\$v::any)    [\$cx-canonical \$v]]
[?def hash         scope=public pure [returns string] (\$v::any)    [\$cx-hash \$v]]
[?def diff         scope=public pure [returns any]    (\$a::any \$b::any) [\$cx-diff \$a \$b]]
[?def patch        scope=public pure [returns any]    (\$v::any \$d::any) [\$cx-patch \$v \$d]]
[?def to-format    scope=public pure [returns string] (\$v::any \$fmt::string) [\$cx-to-format \$v \$fmt]]
[?def from-format  scope=public pure [returns any]    (\$t::string \$fmt::string) [\$cx-from-format \$t \$fmt]]
[?def equal        scope=public pure [returns bool]   (\$a::any \$b::any) [\$cx-equal \$a \$b]]
[?def select       scope=public pure [returns any]    (\$v::any \$p::string) [\$cx-select \$v \$p]]
[?def carries-err  scope=public pure [returns bool]   (\$t::string) [\$cx-carries-err \$t]]
[?def lint         scope=public pure [returns any]    (\$s::string) [\$cx-lint \$s]]
[?def texts-contain-any scope=public pure [returns bool] (\$v::any \$needles::any) [\$cx-texts-contain-any \$v \$needles]]
[?def children-named scope=public pure [returns bool] (\$v::any \$name::string) [\$cx-children-named \$v \$name]]
', fmt)
	}
	codec_module_docs_into(mut o, fmt)
}

// codec_module_docs synthesizes the co-located documentation for a codec
// module — a `[module-doc]` plus one `[fn-doc]` per public `[?def]` the
// surface above emits — from ONE template per verb, the codec name
// interpolated (#1368, RULED: 1368-a rider i).
//
// It exists because 1368-a puts these five modules INSIDE the fn-doc graders
// (scripts/gen_guide/stdlib_docs_check.cx, guide_build.cx), which enforce
// presence parity: every public def needs a matching `[fn-doc]` with an
// agreeing purity word. Hand-writing four near-identical docs per codec would
// reintroduce exactly the drift surface the synthesis exists to remove — the
// docs are derived from the same name the defs are.
//
// No `[example]` is synthesized for the uniform verbs. The graders' EXAMPLE
// BACKING check requires a documented example to appear VERBATIM in
// conformance/stdlib/<m>.cxd, and three of the five (yaml, toml, md) have no
// corpus file; an unbacked example is the drift the gate is for. The two
// hand-written examples below (`cx:carries-err`, and none other) are backed.
fn codec_module_docs_into(mut o CodecOut, fmt string) {
	o.tpl('\n[module-doc name=\x01
  [scope """The `\x01` codec surface (core; spec/03-approved/core/codec.md §3), reached with `[?lib \'cx-stdlib/\x01\']`. Four uniform verbs convert between `\x01` and the CX tree, which is the universal pivot: every conversion is format → tree → format, never format → format. Synthesized from the codec registry, so this surface cannot drift from what the build can actually convert."""]]
[fn-doc name=parse scope=public purity=pure
  [sig """-> any"""]
  [summary """Parse \x01 source TEXT into a CXDM value."""]
]
[fn-doc name=parse-bytes scope=public purity=pure
  [sig """-> any"""]
  [summary """Parse \x01 source BYTES into a CXDM value — the binary half of the codec contract."""]
]
[fn-doc name=emit scope=public purity=pure
  [sig """-> string"""]
  [summary """Emit a CXDM value as \x01 TEXT."""]
]
[fn-doc name=emit-bytes scope=public purity=pure
  [sig """-> bytes"""]
  [summary """Emit a CXDM value as \x01 BYTES — the binary half of the codec contract."""]
]
', fmt)
	// The optional with-opts pair is documented exactly when it is
	// synthesized: the same registry predicate, read once each side, so a
	// format that gains an option vocabulary gains its def AND its doc.
	if cx.codec_parse_opt_keys(fmt).len > 0 {
		o.tpl('[fn-doc name=parse-with-opts scope=public purity=pure
  [sig """-> any"""]
  [summary """Parse \x01 source text under an option map (codec.md §3.2). The key set is CLOSED — an unknown key or an out-of-range value REFUSES, naming what the codec accepts, rather than being silently ignored."""]
]
', fmt)
	}
	if cx.codec_emit_opt_keys(fmt).len > 0 {
		o.tpl('[fn-doc name=emit-with-opts scope=public purity=pure
  [sig """-> string"""]
  [summary """Emit a CXDM value as \x01 text under an option map (codec.md §3.2). The key set is CLOSED — an unknown key or an out-of-range value REFUSES rather than being silently ignored."""]
]
', fmt)
	}
	if cx.codec_is_multi_document(fmt) {
		o.tpl('[fn-doc name=parse-many scope=public purity=pure
  [sig """-> [sequence any]"""]
  [summary """Parse a \x01 STREAM — documents separated by `---` (a bare document after `...` is the next one) — into the sequence of its documents, in order; one document is a sequence of one, an empty source the empty sequence. parse reads one document and refuses a stream naming this verb."""]
]
[fn-doc name=parse-many-bytes scope=public purity=pure
  [sig """-> [sequence any]"""]
  [summary """parse-many over \x01 source BYTES."""]
]
', fmt)
	}
	if fmt == 'cx' {
		o.tpl(codec_module_docs_cx_core(), '')
	}
}

// codec_module_docs_cx_core is the `cx:` self-host core's half of the doc set
// (modules/cx.md §2.1, #437) — the nine verbs that are NOT the uniform codec
// four, so they are written once here rather than templated. `carries-err`
// (§2.2, #1351 — RULED: 1351-a1) carries the one EXAMPLE in this whole file,
// and it is backed verbatim by conformance/stdlib/cx.cxd (case
// cx-164): that backing is what the graders check, and what makes the
// example non-vacuous.
fn codec_module_docs_cx_core() string {
	return '[fn-doc name=serialize scope=public purity=pure
  [sig """-> string"""]
  [summary """Render a value as CX text — the lossless image, presentation included."""]
]
[fn-doc name=canonical scope=public purity=pure
  [sig """-> string"""]
  [summary """Render a value as STRICT CANONICAL CX text: presentation stripped, data-equivalent to the input. The basis of the content address."""]
]
[fn-doc name=hash scope=public purity=pure
  [sig """-> string"""]
  [summary """SHA-256 hex digest of a value\'s strict-canonical bytes — its content address."""]
]
[fn-doc name=diff scope=public purity=pure
  [sig """-> any"""]
  [summary """Structural difference between two values, as a patch document."""]
]
[fn-doc name=patch scope=public purity=pure
  [sig """-> any"""]
  [summary """Apply a patch document to a value, answering the patched value."""]
]
[fn-doc name=to-format scope=public purity=pure
  [sig """-> string"""]
  [summary """Convert a value to any registered text format by name — the in-program face of the codec registry."""]
]
[fn-doc name=from-format scope=public purity=pure
  [sig """-> any"""]
  [summary """Parse text in any registered format by name into a CXDM value."""]
]
[fn-doc name=equal scope=public purity=pure
  [sig """-> bool"""]
  [summary """Data equality of two values: canonical images compared, presentation ignored."""]
]
[fn-doc name=select scope=public purity=pure
  [sig """-> any"""]
  [summary """Evaluate a path expression against a value and answer what it selects."""]
]
[fn-doc name=carries-err scope=public purity=pure
  [sig """-> bool"""]
  [summary """Report whether RENDERED output text carries an err value anywhere in it — the err-result rule of the run surface, published once (#1351)."""]
  [example [code """[\$cx:carries-err \'(1, 4, 9, 16, [err code=shard-offline shard=5], 36)\']"""] [expect """true"""]]
]
[fn-doc name=lint scope=public purity=pure
  [sig """-> any"""]
  [summary """Lint CX source TEXT as `cx lint` does, answered as data: one [refusal] when the source would be refused (the reader, a directive shape, a [?def] or [?const] body that does not parse), else one [finding] per finding; a clean source answers the empty sequence (cx-private#1812)."""]
]
[fn-doc name=texts-contain-any scope=public purity=pure
  [sig """-> bool"""]
  [summary """Report whether some text under a value — a text, a scalar, an attribute value, a sequence item, a map value — contains some string of NEEDLES (a string or a sequence of strings), each text read once for every needle and no string built; a needle is matched inside one text, never across two (cx-core-code#457)."""]
]
[fn-doc name=children-named scope=public purity=pure
  [sig """-> bool"""]
  [summary """Report whether every child element of an element is named NAME — what comparing the counts of its `*` and its NAME children asks, with neither sequence built (cx-core-code#457)."""]
]
'
}

// g_codec_src_built counts codec_module_source's syntheses (the once-test,
// codec_sources_once_test.v, reads it).
__global g_codec_src_built u64

// bundled_codec_surface answers the synthesized module source of a bundled
// codec's registered name (`cx-stdlib/<codec>`), none for any other name.
// `cx build` reads it in the closure scan (cx-core-code#247): the surface is
// synthesized at run time and is not carried in the payload, but the natives
// its defs forward to ([$cx-canonical …]) are what OUT must link.
pub fn bundled_codec_surface(name string) ?string {
	if !name.starts_with('cx-stdlib/') {
		return none
	}
	fmt := name.all_after('cx-stdlib/')
	if fmt !in bundled_codec_module_names() {
		return none
	}
	return codec_module_source(fmt)
}

// register_bundled_codecs registers every `cx-stdlib/<codec>` module source
// (synthesized) into `table`, so `[?lib 'cx-stdlib/cx']` etc. resolve.
pub fn register_bundled_codecs(mut table ModuleTable) {
	for fmt, src in codec_module_sources_once() {
		table.register_source('cx-stdlib/${fmt}', src)
	}
}

// The synthesized codec module sources, built once per process at the first
// seeded table (cx-private#1934, the start-up floor): a source depends only on
// its codec's name and the registry, so every table shares the one string per
// codec. The empty program seeded two tables and synthesized all five twice
// (37 KB of start-up allocation). g_codec_src_mu is made in init()
// (stdlib_codec.v), before any second thread can seed a table.
__global (
	g_codec_src      map[string]string
	g_codec_src_done u64
	g_codec_src_mu   &sync.Mutex
)

fn codec_module_sources_build() map[string]string {
	names := bundled_codec_module_names()
	mut m := map[string]string{}
	// the five sources in one store made at their size: counted, then written
	mut n := CodecOut{}
	for fmt in names {
		codec_module_source_into(mut n, fmt)
	}
	mut o := CodecOut{
		buf: unsafe { malloc_noscan(n.n + names.len) }
	}
	for fmt in names {
		stdatomic.add_u64(&g_codec_src_built, 1)
		from := o.n
		codec_module_source_into(mut o, fmt)
		m[fmt] = o.text(from)
	}
	return m
}

// codec_module_sources_once answers every bundled codec's module source by
// codec name, synthesized at the first call (in bundled_codec_module_names()
// order: a V map keeps insertion order).
fn codec_module_sources_once() map[string]string {
	if stdatomic.load_u64(&g_codec_src_done) == 1 {
		return g_codec_src
	}
	if isnil(g_codec_src_mu) {
		// before init() made the mutex: module initialisation, one thread
		g_codec_src = codec_module_sources_build()
		stdatomic.store_u64(&g_codec_src_done, 1)
		return g_codec_src
	}
	g_codec_src_mu.@lock()
	if g_codec_src_done == 0 {
		g_codec_src = codec_module_sources_build()
		stdatomic.store_u64(&g_codec_src_done, 1)
	}
	g_codec_src_mu.unlock()
	return g_codec_src
}

// new_seeded_module_table builds a fresh ModuleTable pre-seeded with
// every bundled cx-stdlib sub-package source, ready for [?lib]
// resolution at program-eval time. This is the per-program loader state
// stored on ProgramState (see matcher.v new_env).
pub fn new_seeded_module_table() ModuleTable {
	mut t := new_module_table()
	register_bundled_stdlib(mut t)
	register_bundled_codecs(mut t)
	// xap and fabric are no longer registered here under names of their own:
	// RS-4 moved them into bundled_stdlib_names() as `cx-platform/xap` and
	// `cx-platform/fabric`, and `cx-xap` / `cx-fabric` are retired names the
	// loader refuses with the new spelling (retired_bundled_names).
	// The conformance fixture module sources are NOT registered here (#701):
	// they carry file-path / HTTPS resolver keys, and resolve_lib gives
	// registered sources precedence over disk — registering them in the
	// production constructor made `[?lib './local-helpers.cx']` silently
	// resolve to embedded fixture code instead of the user's own file.
	// The conformance gate registers them EXPLICITLY per-env
	// (register_conformance_test_modules, called by
	// vcx/tests/code_eval_fixtures_test.v); the production pin is
	// vcx/tests/module_loader_shadowing_test.v.
	return t
}

// ── Conformance test modules (in-memory, no filesystem / no live fetch) ──
//
// The module-system conformance fixtures (conformance/code.cxd §12) import
// modules by file-path / registered-name / HTTPS-URL resolvers whose sources
// have no on-disk or network presence. To keep the gate hermetic and
// deterministic — and to satisfy the spec's resolver-shape contracts without
// a real HTTP client (deferred per §12.4.2) — we register each fixture's
// module source IN MEMORY keyed by its literal resolver string. The loader's
// registered-name path already consults `registered_sources`; the resolver
// extension below (module_loader.v) routes the file-path / HTTPS shapes to
// the same in-memory map when an entry exists, so `'./local-helpers.cx'` and
// `'https://cdn.example.com/regex-helpers-1.2.3.zip'` resolve from these
// sources rather than disk / network.
//
// These are NOT bundled stdlib; they live under fixture-only resolver keys
// (`./*.cx`, `github.com/example/*`, `https://cdn.example.com/*`,
// `cx-stdlib/json/encoder`) and never clash with the 14 frozen names.

// ./local-helpers.cx — module-lib-resolver-file: `greet(name)`.
const testmod_src_local_helpers = '[?def greet scope=public ($name) [\$concat "hello, " \$name]]'

// The L139 approval-binding pair (stream 18 W2) — same name/params/body
// (⇒ same Tier-2), [effects] widened in v2 (⇒ different Tier-1 text).
const testmod_src_cmd_v1 = '[?def refund-order scope=public impure [effects] [returns int] (\$order::string \$amount::int 10) \$amount]'

const testmod_src_cmd_v2 = '[?def refund-order scope=public impure [effects [net]] [returns int] (\$order::string \$amount::int 10) \$amount]'

// ./public-only-module.cx — module-visibility-public / -private:
// one exported fn (identity) + one private helper (exists → CXER0216).
const testmod_src_public_only = '[?def exported-fn scope=public (\$x) \$x]
[?def private-helper (\$x) \$x]'

// ./mixed-module.cx — module-visibility-mixed: two public + one private.
const testmod_src_mixed = '[?def pub-a scope=public (\$x) \$x]
[?def pub-b scope=public (\$x) \$x]
[?def priv-c (\$x) \$x]'

// github.com/example/level-{a,b,c} — module-transitive-3-deep:
// a → b → c; `[\$a:call-through]` returns level-c\'s answer.
const testmod_src_level_a = '[?lib \'github.com/example/level-b\' as=b]
[?def call-through scope=public () [\$b:call-through]]'
const testmod_src_level_b = '[?lib \'github.com/example/level-c\' as=c]
[?def call-through scope=public () [\$c:call-through]]'
const testmod_src_level_c = '[?def call-through scope=public () from-level-c]'

// regex-helpers — module-lockfile-roundtrip / -lib-resolver-https /
// -https-fetch-sri-ok. Registered under BOTH the github name and the
// pinned HTTPS URL (an in-memory test source, not a live fetch).
const testmod_src_regex_helpers = '[?def compile scope=public (\$p) [regex pattern=\$p]]
[?def source scope=public (\$r) \$r/@pattern]
[?def version scope=public () "1.2.3"]'

// Phase 2.14 (register R3.12, RULED (b) 2026-08-09) — the tampered/unpinned
// battery. The in-memory registry is the loader's TRANSPORT seam only; the
// seeded lockfile below carries the pins, so verification runs for real:
// module-https-fetch-sri-mismatch / module-lockfile-integrity-mismatch
// register bytes that DIFFER from the pinned sri (one comment of drift) and
// must refuse CXER0209; module-https-fetch-unpinned pins the direct module
// but its dependency URL has NO lock entry — CXER0211 at the transitive
// resolve, before any transport is consulted.
const testmod_src_regex_helpers_tampered = '[?def compile scope=public (\$p) [regex pattern=\$p]]
[?def source scope=public (\$r) \$r/@pattern]
[?def version scope=public () "1.2.3"]
[; tampered — one line of drift the SRI pin must catch ]'

const testmod_src_needs_unpinned = '[?lib \'https://cdn.example.com/unpinned-dep-9.9.9.zip\' as=dep]
[?def use-it scope=public () [\$dep:anything]]'

// cx-stdlib/json/encoder — module-subpath-public: the manifest-declared
// public sub-path re-exporting `encode`.
const testmod_src_json_encoder = '[?def encode scope=public (\$v::any) [\$format-canonical \$v]]'

// ./scope-frames-module.cx — module-scope-through-frames (#646): a [?fn]
// created under a [?let]/HOF frame INSIDE a module def must capture the
// module\'s defining scope (sibling defs resolvable), not the importing
// program\'s scope. Before the fix the derived frames dropped
// in_function_body/cur_defining_scope, so these failed with `no callable
// "bump"` when imported — while running green as a program. `bare-call`
// holds the BAREWORD `[bump \$p]`, a data element under BARE-1 in a module
// frame exactly as at the top level.
const testmod_src_scope_frames = '[?def offset () 7]
[?def bump (\$x) [+ \$x [\$offset]]]
[?def fold-bump scope=public (\$a \$b \$c)
  [?let [= \$total [\$reduce (\$a, \$b, \$c) [?fn (\$acc \$e) [+ \$acc [\$bump \$e]]] 0]]
    [total n=\$total]]]
[?def label-of scope=public (\$v)
  [?let [= \$f [?fn (\$p) [?let [= \$o [\$offset]] [?str \'v={\$p}|o={\$o}\']]]]
    [\$f \$v]]]
[?def bare-call scope=public (\$v)
  [?let [= \$f [?fn (\$p) [bump \$p]]]
    [\$f \$v]]]'

// #1298 — the module-purity battery. The static purity check ran for
// PROGRAM-level defs only, so a module's declared purity was a label the
// engine never verified; these five sources are the arms the loader's check
// now decides.
//
// ./impure-sibling-dollar.cx / ./impure-sibling-bareword.cx — a default-pure
// def naming an impure sibling in each spelling. The `[\$bump \$x]` call
// refuses CXER0233 at LOAD, exactly as the same text refuses at the top level
// (#1288); the bareword `[bump \$x]` is a data element (BARE-1: a bare head
// is data, namespaced or not), so that module loads and `quiet` builds it.
const testmod_src_impure_sibling_dollar = '[?def bump scope=public impure [effects [write]] (\$x) [+ \$x 1]]
[?def quiet scope=public (\$x) [\$bump \$x]]'

const testmod_src_impure_sibling_bareword = '[?def bump scope=public impure [effects [write]] (\$x) [+ \$x 1]]
[?def quiet scope=public (\$x) [bump \$x]]'

// ./pure-siblings.cx — the negative: a module whose defs agree loads and
// answers exactly as before the check existed.
const testmod_src_pure_siblings = '[?def twice (\$x) [+ \$x \$x]]
[?def quadruple scope=public (\$x) [\$twice [\$twice \$x]]]'

// ./impure-only.cx + ./calls-imported-impure.cx — a module-QUALIFIED call
// into an import classifies through the IMPORTED module\'s declared purity.
// `./impure-only.cx` is itself well-formed (nothing pure calls the impure
// member), so the refusal is the importer\'s and names the member.
const testmod_src_impure_only = '[?def bump scope=public impure [effects [write]] (\$x) [+ \$x 1]]'

const testmod_src_calls_imported_impure = '[?lib \'./impure-only.cx\' as=dep]
[?def relay scope=public (\$x) [\$dep:bump \$x]]'

// ./duplicate-def.cx + ./shadowed-const.cx — the two ISOLATION fixtures
// GRADER-1 (#1515) names. The loader shares Pass 1\'s PARSE across a process,
// keyed by (module name, source hash); these two are the cases that would tell
// if it shared anything more.
//
// `./duplicate-def.cx` declares `twice` twice: the duplicate is found while the
// bytes are being parsed, so the parse never reaches the cache and every load
// of these bytes refuses again (CXER0205, wrapped as CXER0210 at the [?lib]
// boundary). A cache that recorded a FAILED parse as an entry, or one that
// skipped the duplicate check on a hit, would let the second case through.
const testmod_src_duplicate_def = '[?def twice scope=public (\$x) [* \$x 2]]
[?def twice scope=public (\$x) [* \$x 3]]'

// `./shadowed-const.cx` exports a const and a def that reads it. The importing
// program declares its OWN const of the same name: the program\'s binding is
// the program\'s, the module member still answers the module\'s. The parse of
// `[?const LIMIT 10]` is shared; the BINDING is not, which is the whole
// distinction the ruling draws (it rejected sharing the loaded Module for
// exactly this reason — consts evaluate per env).
const testmod_src_shadowed_const = '[?const LIMIT 10]
[?def limit scope=public () LIMIT]'

// `./lib-const-tuple.cx` — https://github.com/cx-home/cx-core-code/issues/450:
// a library def whose `(…)` literal reads its module's consts by their bare
// names (returned, and passed as a call argument), and one whose literal holds
// a bare word that is also its parameter's name. The const is the module's
// value and the word is the word, whatever consts the importing program holds.
const testmod_src_lib_const_tuple = '[?const A-SH \'echo val\']
[?const N 7]
[?const LIMIT 10]
[?def pair scope=public () (\'x\', A-SH)]
[?def both scope=public () (A-SH, N)]
[?def second (\$t) [\$nth \$t 2]]
[?def arg scope=public () [\$second (\'x\', A-SH)]]
[?def p scope=public (\$n) (n, LIMIT)]
[?def q scope=public (\$n) [?let [= \$w 3] (w, n, LIMIT)]]
[?def mk scope=public () [?fn () (\'x\', A-SH)]]
[?def app scope=public (\$f) [\$f]]'

// ./raw-text-module.cx — #1661 (RULED: SHIP-1): a module whose TOP LEVEL holds
// raw-text blocks, the doc-block shape scripts/gen_guide/guide_build.cx uses.
// The second block spells a `[?def …]`, a `]` and an apostrophe, all opaque:
// the block declares nothing, and nothing in it balances or opens a string.
const testmod_src_raw_text_module = '[# a doc comment #]
[# doc: [?def g scope=public () 2] isn\'t a def ] #]
[?def f scope=public () 1]'

// ./def-body-unparsable.cx / ./def-body-unparsable-inline.cx — cx-private#1777
// bug 1: a module def whose BODY does not parse (a `;` that is not a comment,
// the cx-examples letter's own shape; a `)` on the def's first line, where the
// column shifts too). The refusal names the module file's line:column.
const testmod_src_def_body_unparsable = '[; a def whose body holds a `;` that is not a comment, on line 6 of this
   module (cx-private#1777) ]

[?def f scope=public (\$x)
  [?let [= \$y 1]
        [= \$z 2]  ; one, two
    [+ \$x \$y \$z]]]'

const testmod_src_def_body_unparsable_inline = '[?def ok scope=public (\$x) [+ \$x 1]]

[?def f scope=public (\$x) [+ \$x ) 1]]'

// ./def-body-unlexable.cx — the same refusal when the body does not even
// TOKENIZE (a lexical refusal, `0x` with no digits, on the body's third line).
const testmod_src_def_body_unlexable = '[?def ok scope=public (\$x) [+ \$x 1]]
[?def f scope=public (\$x)
  [\$concat \$x
     0x]]'

// ./def-body-text-repeated-in-doc.cx and ./def-body-text-repeated-in-quote.cx —
// cx-private#1777 bug 1 (REFUTE-1): the broken def's exact text also sits EARLIER
// in the module (in a `[# … #]` doc block; in a `[?quote]` inside another def),
// so a refusal positioned by searching the module text for the def's text named
// the earlier copy (2:33; 1:67) instead of the def the loader parsed (6:33; 2:33).
const testmod_src_def_body_text_repeated_in_doc = '[# doc: the broken def, quoted as an example:
[?def f scope=public (\$x) [+ \$x ) 1]]
#]
[?def ok scope=public (\$x) [+ \$x 1]]

[?def f scope=public (\$x) [+ \$x ) 1]]'

const testmod_src_def_body_text_repeated_in_quote = '[?def tpl scope=public () [?quote [?def f scope=public (\$x) [+ \$x ) 1]]]]
[?def f scope=public (\$x) [+ \$x ) 1]]'

// ./unterminated-raw-module.cx — cx-home/cx-core-code#8 (REFUTE-1): a top-level raw
// block that never closes; program-lib-007 (advisory) reads the refusal's code.
const testmod_src_unterminated_raw_module = '[# never closed
[?def f scope=public () 1]'

// cx-private#1680 — scope=platform (code.md §12.6): an owner module with a
// platform-scoped seam, a bundled-namespace consumer that calls it, and a
// file module that tries to (refused, as a program is).
const testmod_src_seam_owner = '[?def seam scope=platform (\$x) [+ \$x 1]]
[?def api scope=public (\$x) [\$seam \$x]]'

const testmod_src_seam_consumer = '[?lib \'cx-platform/conformance-seam-owner\' as=o]
[?def use scope=public (\$x) [\$o:seam \$x]]'

const testmod_src_seam_file_user = '[?lib \'cx-platform/conformance-seam-owner\' as=o]
[?def use scope=public (\$x) [\$o:seam \$x]]'

// register_conformance_test_modules seeds the in-memory sources every
// module-system fixture imports. Idempotent; safe to call on any fresh
// seeded table.
pub fn register_conformance_test_modules(mut table ModuleTable) {
	table.register_source('./local-helpers.cx', testmod_src_local_helpers)
	// Stream-18 W2 (L139): the approval-binds-Tier-1 pair — two versions
	// of the SAME command def (name/params/body identical → same Tier-2
	// computes-as, cmd-011's clause-exclusion invariance) differing ONLY
	// in the [effects] clause (OUTSIDE Tier-2 by S0). v1 declares the
	// empty clause; v2 widens to [net]. An approval minted against v1's
	// proposal must never admit v2 — Tier-1 def text is the trust key.
	table.register_source('./cmd-v1.cx', testmod_src_cmd_v1)
	table.register_source('./cmd-v2-widened.cx', testmod_src_cmd_v2)
	table.register_source('./public-only-module.cx', testmod_src_public_only)
	table.register_source('cx-platform/conformance-seam-owner', testmod_src_seam_owner)
	table.register_source('cx-platform/conformance-seam-consumer', testmod_src_seam_consumer)
	table.register_source('./seam-file-user.cx', testmod_src_seam_file_user)
	table.register_source('./mixed-module.cx', testmod_src_mixed)
	table.register_source('github.com/example/level-a', testmod_src_level_a)
	table.register_source('github.com/example/level-b', testmod_src_level_b)
	table.register_source('github.com/example/level-c', testmod_src_level_c)
	table.register_source('github.com/example/regex-helpers', testmod_src_regex_helpers)
	table.register_source('https://cdn.example.com/regex-helpers-1.2.3.zip', testmod_src_regex_helpers)
	table.register_source('cx-stdlib/json/encoder', testmod_src_json_encoder)
	table.register_source('./scope-frames-module.cx', testmod_src_scope_frames)
	// #1298 — the module-purity battery.
	table.register_source('./impure-sibling-dollar.cx', testmod_src_impure_sibling_dollar)
	table.register_source('./impure-sibling-bareword.cx', testmod_src_impure_sibling_bareword)
	table.register_source('./pure-siblings.cx', testmod_src_pure_siblings)
	table.register_source('./impure-only.cx', testmod_src_impure_only)
	table.register_source('./calls-imported-impure.cx', testmod_src_calls_imported_impure)
	// #1515 (RULED: GRADER-1) — the shared-parse isolation pair.
	table.register_source('./duplicate-def.cx', testmod_src_duplicate_def)
	table.register_source('./shadowed-const.cx', testmod_src_shadowed_const)
	// https://github.com/cx-home/cx-core-code/issues/450 — a library's bare const in a `(…)` literal.
	table.register_source('./lib-const-tuple.cx', testmod_src_lib_const_tuple)
	// #1661 (RULED: SHIP-1) — top-level raw-text blocks.
	table.register_source('./raw-text-module.cx', testmod_src_raw_text_module)
	table.register_source('./unterminated-raw-module.cx', testmod_src_unterminated_raw_module)
	// cx-private#1777 bug 1 — a module def body's refusal names the file's position.
	table.register_source('./def-body-unparsable.cx', testmod_src_def_body_unparsable)
	table.register_source('./def-body-unparsable-inline.cx', testmod_src_def_body_unparsable_inline)
	table.register_source('./def-body-unlexable.cx', testmod_src_def_body_unlexable)
	table.register_source('./def-body-text-repeated-in-doc.cx', testmod_src_def_body_text_repeated_in_doc)
	table.register_source('./def-body-text-repeated-in-quote.cx', testmod_src_def_body_text_repeated_in_quote)
	// Phase 2.14 transport-seam bytes for the pin-verification battery.
	table.register_source('https://cdn.example.com/regex-helpers-tampered.zip', testmod_src_regex_helpers_tampered)
	table.register_source('https://cdn.example.com/needs-unpinned-dep.zip', testmod_src_needs_unpinned)
	table.register_source('https://cdn.example.com/tampered-helpers-1.0.0.zip', testmod_src_regex_helpers_tampered)
	// The seeded lockfile — the pins the loader now REQUIRES for every
	// HTTPS-resolved module (code.md §12.1.3). SRIs are computed here from
	// the true sources (never hardcoded), so the seed can't drift; the two
	// tampered entries deliberately pin the UNTAMPERED bytes' sri.
	sri_true := make_sri('sha384', testmod_src_regex_helpers) or { '' }
	sri_needs := make_sri('sha384', testmod_src_needs_unpinned) or { '' }
	lock_text := '[cx.lock version=1
  [modules
    [module name="https://cdn.example.com/regex-helpers-1.2.3.zip" resolved="https://cdn.example.com/regex-helpers-1.2.3.zip" sri="${sri_true}"]
    [module name="https://cdn.example.com/regex-helpers-tampered.zip" resolved="https://cdn.example.com/regex-helpers-tampered.zip" sri="${sri_true}"]
    [module name="https://cdn.example.com/needs-unpinned-dep.zip" resolved="https://cdn.example.com/needs-unpinned-dep.zip" sri="${sri_needs}"]
    [module name="github.com/example/tampered-helpers" resolved="https://cdn.example.com/tampered-helpers-1.0.0.zip" sri="${sri_true}"]]]'
	table.lockfile = cx.parse_lockfile_text(lock_text) or { cx.Lockfile{} }
	table.lock_probed = true
}

// ── Product-registered bundled sources (cx-core-code#72, RULED: STREAM-1) ────
//
// A product (a platform repository's V module) embeds its own `stdlib/*.cx`
// and registers it here from its init(), the hook D71a built for dispatch
// (register_stdlib_builtin) carried to source: `code` then compiles from
// cx-core-code + cx-core-data alone, and no platform repository has to pin
// the front door to compile `code`. LIFECYCLE as stdlib_builtin_registry.v:
// `code`'s init() makes the containers live before any product's init()
// registers; read-only once evaluation starts. A registered name joins
// bundled_stdlib_names() and is answered by bundled_stdlib_source() before
// any embedded copy of the same name.

__global (
	g_product_source_names []string
	g_product_sources      map[string]string
)

// product_source_registry_init makes the containers live (code's init()).
fn product_source_registry_init() {
	// _vinit made both live; empty them in place, allocating nothing (cx-private#2068)
	g_product_source_names.clear()
	g_product_sources.clear()
}

// register_bundled_source installs `src` as the bundled source of the
// resolver name `name` (`cx-platform/<module>` or `cx-stdlib/<module>`).
// Refuses, by name: a name outside those two prefixes or with an empty module,
// a retired spelling, an empty source, and a name a product already
// registered (one repository owns a module).
pub fn register_bundled_source(name string, src string) ! {
	bundled_name_admissible(name)!
	if source_is_blank(src) {
		return error('register_bundled_source: `${name}` registers an empty source (cx-core-code#72)')
	}
	g_product_source_names << name
	g_product_sources[name] = src
}

// bundled_name_admissible refuses, by name, what register_bundled_source
// refuses before it reads the source: a name outside cx-platform/<module> and
// cx-stdlib/<module>, a retired spelling, and a name already registered.
fn bundled_name_admissible(name string) ! {
	prefix_ok := (name.starts_with('cx-platform/') && name.len > 'cx-platform/'.len)
		|| (name.starts_with('cx-stdlib/') && name.len > 'cx-stdlib/'.len)
	if !prefix_ok {
		return error('register_bundled_source: `${name}` is no bundled resolver name — write cx-platform/<module> or cx-stdlib/<module> (cx-core-code#72)')
	}
	if name in retired_bundled_names() {
		return error('register_bundled_source: `${name}` is a retired spelling (cx-core-code#72)')
	}
	if name in g_product_source_names {
		return error('register_bundled_source: `${name}` is already registered; one repository owns a module (cx-core-code#72)')
	}
}

// register_bundled_embed is register_bundled_source over an embedded file,
// WITHOUT copying its bytes (embed_str below, cx-core-code#63): what a
// product's init() calls, `code.register_bundled_embed(name,
// $embed_file('../../stdlib/<m>.cx'))`. `$embed_file(…).to_string()` memdups
// the file, and the 33 cx-platform/* sources the products register (#72 step
// 3) doubled an empty program's resident set (11 -> 21 MB, idle_memory_test).
pub fn register_bundled_embed(name string, e embed_file.EmbedFileData) ! {
	register_bundled_static(name, embed_str(e))!
}

// register_bundled_static is register_bundled_source over bytes that are
// static in the binary, WITHOUT reading one of them
// (https://github.com/cx-home/cx-examples/issues/249): the blank check of
// register_bundled_source read each source up to its first byte that is no
// whitespace, so every process paged in the first 16 KB page of every product
// source at start-up, the ones it never imports too — 28 pages, 0.46 MB of the
// resident set of `cx --version` and of every run (box-2 arm64, a first-touch
// trace of the cli's __TEXT). It refuses what the name alone and the length
// alone refuse; a file of whitespace alone registers, and the loader's parse
// refuses it where a [?lib] reads it (register_bundled_stdlib hands every
// source to the module table at a program's start: a check there, or in
// bundled_stdlib_source, would read the same pages again).
fn register_bundled_static(name string, src string) ! {
	bundled_name_admissible(name)!
	if src.len == 0 {
		return error('register_bundled_source: `${name}` registers an empty source (cx-core-code#72)')
	}
	g_product_source_names << name
	g_product_sources[name] = src
}

// source_is_blank answers whether `src` holds only whitespace, reading up to
// its first other byte — trim_space() would copy every registered source
// whole (V's substr allocates), the start-up heap cost register_bundled_embed
// exists to avoid.
fn source_is_blank(src string) bool {
	for c in src {
		if !c.is_space() {
			return false
		}
	}
	return true
}

// product_registered_sources answers the names products registered, in
// registration order.
pub fn product_registered_sources() []string {
	return g_product_source_names.clone()
}

// embed_str answers an embedded file's bytes as a string WITHOUT copying them
// (cx-core-code#63): `$embed_file(…).to_string()` memdup'd every bundled
// source at start-up — 4.3 MB of the idle heap for 83 modules. In a -prod
// build the bytes are static in the binary and the string points at them; a
// dev build reads the file once at runtime, which is the copy it already made.
fn embed_str(e embed_file.EmbedFileData) string {
	mut ed := e
	return unsafe { tos(ed.data(), ed.len) }
}

// bundled_payload_key is a bundled module's key in a `cx build` payload's
// modules section (cx-private#2008): its resolver name behind `bundled:`, a
// spelling no path-form key takes (those are paths relative to the program's
// directory or absolute ones; module_bundle_key).
pub fn bundled_payload_key(name string) string {
	return 'bundled:${name}'
}
