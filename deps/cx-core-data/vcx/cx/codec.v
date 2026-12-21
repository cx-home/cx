module cx

// ── Codec registry — one source of truth for format ⇄ tree ───────────────────
//
// Per cx-core-code:spec/03-approved/core/codec.md §6 and codec_architecture.md (retired) §5/§9
// (Phase 1). The CX tree is the universal pivot: every conversion is
// `format → tree → format`, never `format → format`. A single registry keys
// format name → {parse, parse_bytes, emit, emit_bytes}, and the conversion
// layers (here: `convert()` and the CLI `--from/--to` dispatch) route through
// it rather than maintaining a per-pair `match`.
//
// Relation to the spec struct sketch (codec_architecture.md §5): the sketch
// shows `emit fn (Document) string`. The V member here takes a `ParseResult`
// plus a `lossless` flag instead, because `convert()` must preserve two
// pre-existing behaviours the sketch elides — multi-document inputs
// (ParseResult.is_multi → the `*_docs` emitters) and the XML lossless `<cx:T>`
// image (conversions.md §0.2). The mandatory contract members
// (parse/parse_bytes/emit/emit_bytes) are all present and named per §6.
//
// Phase scope: this registry is populated from the codecs that have a core V
// implementation today — cx/json/csv(+tsv/psv)/xml/yaml/toml as text codecs,
// and ast/cxcol/data-bin as binary codecs (the `*-bytes`-only half of the
// contract, codec.md §4 / §10.5). The markdown/html/url codecs live in the
// stdlib (Phase 2, stdlib_bundle.v) and are registered there, not here.

// Codec is one registry entry. Unset members default to `none`: a text-only
// codec leaves parse_bytes/emit_bytes unset; a binary codec leaves parse/emit
// unset.
pub struct Codec {
pub mut:
	name        string
	// parse: source text → tree. ParseResult carries single|multi documents.
	parse       ?fn (string) !ParseResult
	// parse_bytes: binary input → tree (binary codecs).
	parse_bytes ?fn ([]u8) !Document
	// emit: tree → text. `lossless` requests the codec's lossless image where
	// one exists (XML's `<cx:T>` typing); ignored by codecs without one.
	emit        ?fn (ParseResult, bool) !string
	// emit_bytes: tree → binary output (binary codecs). Fallible —
	// binary emitters refuse unencodable input loudly (#807: e.g.
	// out-of-range integer cells at CXCol encode).
	emit_bytes  ?fn (Document) ![]u8
	// lossless marks codecs whose text emitter honors the lossless flag
	// (#416/#444/#475): cx (inherently lossless), xml (`cx:` markers), json
	// and yaml (the `$tag` structure envelope + `cx:type` sidecar / `!!cx:T`
	// tags — full element-document round-trip) — all per conversions.md
	// §0.2/§2.2.1/§2.3.1. convert_by_name REJECTS lossless=true for any other
	// codec: TOML/MD lossless is spec'd as unsupported (§0.2 "no extension
	// protocol"), and a silent no-op (flag accepted, output unchanged) is
	// never acceptable.
	lossless bool
	// dialect_of names the codec this entry is a DIALECT of, or '' when the
	// entry is a codec in its own right. codec.md §4's coverage table rules
	// `csv` "**also subsumes TSV/PSV as dialects**, not separate codecs" — a
	// normative sentence that lived only in prose, so every registry-derived
	// consumer had to re-decide it. §6 makes the registry the one source of
	// truth, so the sentence belongs HERE: text_codec_module_names() reads it
	// to answer which codecs codec.md §3's `[?lib 'cx-stdlib/<codec>']`
	// surface applies to (#1368, RULED: 1368-a).
	dialect_of string
}

// codec_table is the static base registry, built once at program init from the
// codecs with a `cx`-layer implementation.
const codec_table = build_codec_table()

// ── Runtime overlay: codecs registered by an upper layer ─────────────────────
//
// `register_codec` is the runtime-EXTENSION seam: a layer above `cx` can install
// a codec into the one registry the CLI, the C ABI, convert_by_name and the
// in-program dispatch all read. Held behind a const pointer (no
// `-enable-globals` needed) and mutated under init ordering: V runs every
// imported module's `init()` before main / the libcx constructor, after const
// initialisation, so the overlay is populated before any lookup.
//
// RULED: CR-1 (#1126) — the overlay is NOT where a shipped codec's parse/emit
// core belongs. It used to carry the strict json parser (and html/url) because
// those cores sat in `code`, which meant an artifact that does not link `code`
// silently lost the capability while the ABI kept exporting its symbols. Every
// registered codec's text core is Ring-0 by contract now; the seam remains for
// genuine runtime extension, and CR-3's registry-inventory record makes any
// future overlay use VISIBLE at the gate instead of silent.
struct CodecOverlay {
mut:
	codecs map[string]Codec
}

const codec_overlay = &CodecOverlay{}

// register_codec installs (or overrides) a codec in the runtime overlay. Unset
// members of `c` inherit from any base-table entry of the same name, so a
// registration can override just the parser and keep the base emitter, or add
// one half to a codec the base table carries only the other half of.
pub fn register_codec(c Codec) {
	mut merged := codec_table[c.name] or { Codec{
		name: c.name
	} }
	if pf := c.parse {
		merged.parse = pf
	}
	if pbf := c.parse_bytes {
		merged.parse_bytes = pbf
	}
	if ef := c.emit {
		merged.emit = ef
	}
	if ebf := c.emit_bytes {
		merged.emit_bytes = ebf
	}
	// Capability flags are additive: a registration can ENABLE lossless
	// support but never silently strip it from the base entry.
	if c.lossless {
		merged.lossless = true
	}
	// dialect_of is likewise sticky: an overlay registration that only
	// swaps a parser must not silently promote a DIALECT into a codec in
	// its own right (#1368) — that would grow SYNTH_SET behind the gate.
	if c.dialect_of != '' {
		merged.dialect_of = c.dialect_of
	}
	// codec_overlay is a process-global singleton registry. The newer V checker
	// (Jun-11 upstream) disallows aliasing the immutable const pointer as `mut` to
	// mutate its map, so the intentional in-place registration is done under
	// `unsafe` (the established escape hatch for a deliberate global mutation).
	unsafe {
		mut o := codec_overlay
		o.codecs[c.name] = merged
	}
}

fn build_codec_table() map[string]Codec {
	mut f := &CodecFill{}
	// ── Text codecs (full parse/emit contract) ──────────────────────────────
	f.t['cx'] = Codec{
		name:     'cx'
		parse:    parse_cx
		emit:     cx_codec_emit
		lossless: true // CX text emit is inherently lossless
	}
	// The other codecs install through a fill (cx-private#2008): in the link
	// kit (-d cx_kit) cx_codec_fill, whose weak default below installs every
	// codec, so the kit's own cx converts every format; the fill `cx build`
	// writes for an executable is strong over it and calls only the installers
	// of the codecs its program's closure names (codec_fill_symbols), so
	// `-dead_strip` drops the others. Outside the kit every codec installs, in
	// the order this table always had.
	$if cx_kit ? {
		C.cx_codec_fill(voidptr(f))
	} $else {
		codec_fill_every(voidptr(f))
	}
	return f.t
}

// CodecFill is the table a fill installs into, handed to the installers as a
// pointer (the fill `cx build` writes is C).
struct CodecFill {
mut:
	t map[string]Codec
}

// codec_fill_names are the codecs a fill installs (cx, the program's own
// syntax, is always in the table), in the table's order.
pub const codec_fill_names = ['xml', 'json', 'yaml', 'toml', 'md', 'csv', 'tsv', 'psv', 'html', 'url', 'cxcol', 'data-bin', 'ast']

// codec_fill_symbols answers, in the table's order, the installers
// (cx_codec_<name>) of the codecs among `names` that a fill installs.
pub fn codec_fill_symbols(names map[string]bool) []string {
	mut out := []string{}
	for n in codec_fill_names {
		if n in names {
			out << 'cx_codec_' + n.replace('-', '_')
		}
	}
	return out
}

fn C.cx_codec_fill(p voidptr)

// codec_fill_every is the kit's own fill: every codec, as the CLI has. An
// executable's fill, which `cx build` writes, is strong over it.
@[export: 'cx_codec_fill']
@[weak]
fn codec_fill_every(p voidptr) {
	codec_install_xml(p)
	codec_install_json(p)
	codec_install_yaml(p)
	codec_install_toml(p)
	codec_install_md(p)
	codec_install_csv(p)
	codec_install_tsv(p)
	codec_install_psv(p)
	codec_install_html(p)
	codec_install_url(p)
	codec_install_cxcol(p)
	codec_install_data_bin(p)
	codec_install_ast(p)
}

fn codec_fill_of(p voidptr) &CodecFill {
	return unsafe { &CodecFill(p) }
}

@[export: 'cx_codec_xml']
fn codec_install_xml(p voidptr) {
	mut f := codec_fill_of(p)
	f.t['xml'] = Codec{
		name:     'xml'
		parse:    parse_xml_cx
		emit:     xml_codec_emit
		lossless: true // per-value <cx:T> carriers (conversions.md §0.2)
	}
}

// json — RULED: CR-1 (#1126). The strict, lossless parser is Ring-0
// (parser_json_strict.v::json_codec_parse), so the BASE table carries both
// halves and every artifact that links `cx` — the monolith, the data
// profile's CLI, libcx-core — reads json identically. It used to live in
// the upper `code` layer and reach the registry through the runtime
// overlay, which meant an artifact without `code` had no json parser while
// nine `cx_json_to_*` ABI symbols stayed exported. The deprecated
// element-synthesising `parse_json_cx` is retired (conversions.md §4.1).
@[export: 'cx_codec_json']
fn codec_install_json(p voidptr) {
	mut f := codec_fill_of(p)
	f.t['json'] = Codec{
		name:     'json'
		parse:    json_codec_parse
		emit:     json_codec_emit
		lossless: true // `$tag` envelope + `cx:type` sidecar + per-item carrier (conversions.md §2.2.1, #444/#475)
	}
}

@[export: 'cx_codec_yaml']
fn codec_install_yaml(p voidptr) {
	mut f := codec_fill_of(p)
	f.t['yaml'] = Codec{
		name:     'yaml'
		parse:    parse_yaml_cx
		emit:     yaml_codec_emit
		lossless: true // `$tag` envelope + `!!cx:T` / `!!binary` tags (conversions.md §2.3.1, #444/#475)
	}
}

@[export: 'cx_codec_toml']
fn codec_install_toml(p voidptr) {
	mut f := codec_fill_of(p)
	f.t['toml'] = Codec{
		name:  'toml'
		parse: parse_toml_cx
		emit:  toml_codec_emit
	}
}

// markdown — a bytes ⇄ CX tree codec (codec.md header / §4); there is no
// markdown CX *syntax*, only this codec. Present as a core V codec on the
// merged tree (restored parser_md.v / emitter_md.v).
@[export: 'cx_codec_md']
fn codec_install_md(p voidptr) {
	mut f := codec_fill_of(p)
	f.t['md'] = Codec{
		name:  'md'
		parse: parse_md_cx
		emit:  md_codec_emit
	}
}

// csv and its tab/pipe dialects (codec.md §4: TSV/PSV are CSV dialects, not
// distinct grammars — registered under their CLI-facing names here).
@[export: 'cx_codec_csv']
fn codec_install_csv(p voidptr) {
	mut f := codec_fill_of(p)
	f.t['csv'] = Codec{
		name:  'csv'
		parse: csv_codec_parse
		emit:  csv_codec_emit
	}
}

@[export: 'cx_codec_tsv']
fn codec_install_tsv(p voidptr) {
	mut f := codec_fill_of(p)
	f.t['tsv'] = Codec{
		name:       'tsv'
		parse:      tsv_codec_parse
		emit:       tsv_codec_emit
		dialect_of: 'csv'
	}
}

@[export: 'cx_codec_psv']
fn codec_install_psv(p voidptr) {
	mut f := codec_fill_of(p)
	f.t['psv'] = Codec{
		name:       'psv'
		parse:      psv_codec_parse
		emit:       psv_codec_emit
		dialect_of: 'csv'
	}
}

// html and url — RULED: CR-1 (#1126). Both have been listed in codec.md §4's
// coverage table as full-contract codecs since the contract was written.
// #1115 gave them registry entries, but through the RUNTIME OVERLAY, because
// their cores sat in the upper `code` layer — so `cx --from=html` worked in
// the monolith and answered `unknown source format` in the shipped data
// profile, silently, for the same reason json had no parser there. The cores
// are Ring-0 now (html_codec.v / url_codec.v) and ride the BASE table, so
// every artifact that links `cx` reads them identically.
//
// `lossless` is left false for both: neither format has a lossless image, so
// `--lossless` refuses them BY NAME (conversions.md §0.2) instead of
// accepting the flag as a silent no-op.
@[export: 'cx_codec_html']
fn codec_install_html(p voidptr) {
	mut f := codec_fill_of(p)
	f.t['html'] = Codec{
		name:  'html'
		parse: html_codec_parse
		emit:  html_codec_emit
	}
}

@[export: 'cx_codec_url']
fn codec_install_url(p voidptr) {
	mut f := codec_fill_of(p)
	f.t['url'] = Codec{
		name:  'url'
		parse: url_codec_parse
		emit:  url_codec_emit
	}
}

// ── Binary codecs (`*-bytes`-only half — codec.md §4 / §10.5) ────────────
@[export: 'cx_codec_cxcol']
fn codec_install_cxcol(p voidptr) {
	mut f := codec_fill_of(p)
	f.t['cxcol'] = Codec{
		name:        'cxcol'
		parse_bytes: parse_data_bin
		emit_bytes:  emit_data_bin
	}
}

@[export: 'cx_codec_data_bin']
fn codec_install_data_bin(p voidptr) {
	mut f := codec_fill_of(p)
	f.t['data-bin'] = Codec{
		name:        'data-bin'
		parse_bytes: parse_data_bin
		emit_bytes:  emit_data_bin
	}
}

@[export: 'cx_codec_ast']
fn codec_install_ast(p voidptr) {
	mut f := codec_fill_of(p)
	f.t['ast'] = Codec{
		name:        'ast'
		parse_bytes: bin_to_doc
		emit_bytes:  emit_ast_bin_bytes
	}
}

// emit_ast_bin_bytes adapts the infallible ast_bin emitter to the
// fallible emit_bytes registry shape (binary emitters MAY refuse).
fn emit_ast_bin_bytes(doc Document) ![]u8 {
	return emit_ast_bin(doc)
}

// codec_names returns every registered codec name — the registry-driven
// discovery surface the in-program dispatch, the CLI, and the gate read from
// (codec.md §6). Order is unspecified.
pub fn codec_names() []string {
	mut names := codec_table.keys()
	for k in codec_overlay.codecs.keys() {
		if k !in names {
			names << k
		}
	}
	return names
}

// text_codec_module_names names every codec that codec.md §3's in-program
// module surface applies to: a FULL TEXT contract (both a parse and an emit
// half) and not a dialect of another codec. Sorted, so the answer is stable.
//
// §3 mandates `[$<codec>:parse|emit|parse-bytes|emit-bytes]` reached via
// `[?lib 'cx-stdlib/<codec>']`; §4's coverage table excludes the dialects
// ("csv … also subsumes TSV/PSV as dialects, not separate codecs") and the
// binary codecs (cxcol/data-bin/ast are `*-bytes`-only, never `[?lib]`
// targets). Both exclusions are read from the registry here — the parse/emit
// halves and `dialect_of` — never from a second hand-written list.
//
// This is the INDEPENDENT basis the stdlib catalog gate compares the
// synthesized module enumeration against (#1368, RULED: 1368-a rider ii): the
// enumeration in stdlib_bundle.v is hand-written, so a name dropped from it
// must red somewhere, and it reds here.
pub fn text_codec_module_names() []string {
	mut out := []string{}
	for n in codec_names() {
		c := codec_lookup(n) or { continue }
		if c.dialect_of != '' {
			continue
		}
		if _ := c.parse {
			if _ := c.emit {
				out << n
			}
		}
	}
	out.sort()
	return out
}

// codec_inventory_text renders the MERGED registry (base table + runtime
// overlay) as a deterministic, sorted listing — one line per codec:
//
//	<name>\t<parse>\t<parse_bytes>\t<emit>\t<emit_bytes>\t<lossless>
//
// each half rendered `1` when present and `0` when unset. Lines are sorted by
// name and terminated with `\n`, so the whole text is a stable artifact
// fingerprint of what this build can convert.
//
// RULED: CR-3 (#1130) — capability parity must be a property the gates CHECK,
// not an accident fixtures reach. `cx_codec_inventory` exports this text over
// the C ABI and the extraction-gate probe records it once, before the corpus
// walk, in BOTH artifacts' transcripts; the transcripts are `cmp`d, so any
// registry divergence between libcx and libcx-core goes red with zero fixtures
// required — including a future overlay registration, the day it appears.
// That is exactly the class #1126 escaped: nine `cx_json_to_*` symbols exported
// from an artifact whose registry had no json parser, invisible because no
// fixture reached them.
pub fn codec_inventory_text() string {
	mut names := codec_names()
	names.sort()
	mut lines := []string{cap: names.len}
	for n in names {
		c := codec_lookup(n) or { continue }
		mut parse := '0'
		if _ := c.parse {
			parse = '1'
		}
		mut parse_bytes := '0'
		if _ := c.parse_bytes {
			parse_bytes = '1'
		}
		mut emit := '0'
		if _ := c.emit {
			emit = '1'
		}
		mut emit_bytes := '0'
		if _ := c.emit_bytes {
			emit_bytes = '1'
		}
		lossless := if c.lossless { '1' } else { '0' }
		lines << '${n}\t${parse}\t${parse_bytes}\t${emit}\t${emit_bytes}\t${lossless}'
	}
	return lines.join('\n') + '\n'
}

// codec_lookup returns the registered Codec for `name`, or none. The runtime
// overlay (register_codec) takes precedence over the static base table.
pub fn codec_lookup(name string) ?Codec {
	// Both tables are read in place (cx-home/cx-core-code#209): an index read
	// that misses builds a heap error value ("map key does not exist") that the
	// generated code frees again on the spot, and a base-table codec misses the
	// overlay on every lookup — one allocation and one explicit free per codec
	// lookup, on every thread that converts a document. A lookup allocates
	// nothing now.
	mut p := unsafe { &Codec(codec_overlay.codecs.value_ptr(name)) }
	if isnil(p) {
		p = unsafe { &Codec(codec_table.value_ptr(name)) }
	}
	if isnil(p) {
		return none
	}
	return *p
}

// convert_by_name is the registry compose primitive: parse `src` with the
// `from` codec, then emit the tree with the `to` codec. This is the single
// `parse → emit` path that `convert()` and the CLI `--from/--to` dispatch
// share (codec.md §6 / §7). Errors if either name is unknown or the codec
// lacks the requested text half.
// first_map_declaration_key walks a node tree for a declaration-only map
// entry `{k: ::T}` (RULED: MSS-4 #917) and returns `k (::T)` for the first
// one found. Lossy targets have no absent-field image (`null` would
// conflate — check-null-absence-conflation), so the ANC-1 seams refuse a
// document that carries one.
pub fn first_map_declaration_key(n Node) ?string {
	match n.kind() {
		.map_node {
			// read in place, either form (cx-private#1925): map_node() builds a
			// shaped map's entry view per call, and this guard visits every map
			// of every converted document
			for i in 0 .. n.map_len() {
				entry := n.map_entry_at(i)
				if entry.decl_kind() != '' {
					return '${scalar_value_str(entry.key_value)} (::${entry.decl_kind()})'
				}
				if hit := first_map_declaration_key(entry.value) {
					return hit
				}
			}
		}
		.element {
			e := n.element()
			// A `__cx_map__` envelope ENTRY carries its declaration on
			// meta.decl_kind (program-lane representation, MSS-4).
			if e.meta != unsafe { nil } {
				if dk := e.meta.decl_kind {
					if dk != '' {
						return '${e.name} (::${dk})'
					}
				}
			}
			if td := e.table_opt() {
				for row in td.rows {
					for cell in row {
						if cell is MapNode {
							if hit := first_map_declaration_key(mk_map_node(cell)) {
								return hit
							}
						}
					}
				}
			}
			for it in e.items {
				if hit := first_map_declaration_key(it) {
					return hit
				}
			}
		}
		.cx_directive_node {
			for it in n.cx_directive_node().items {
				if hit := first_map_declaration_key(it) {
					return hit
				}
			}
		}
		.eval_directive_node {
			for it in n.eval_directive_node().items {
				if hit := first_map_declaration_key(it) {
					return hit
				}
			}
		}
		.sequence_node {
			for it in n.sequence_node().items {
				if hit := first_map_declaration_key(it) {
					return hit
				}
			}
		}
		.array_node {
			for it in n.array_node().items {
				if hit := first_map_declaration_key(it) {
					return hit
				}
			}
		}
		.iterator_node {
			for it in n.iterator_node().memo {
				if hit := first_map_declaration_key(it) {
					return hit
				}
			}
		}
		else {}
	}
	return none
}

// ── The function-value serialization boundary (#1147) ────────────────────────
//
// fn_value_marker_name is the reserved element name a FUNCTION VALUE wears.
// The `code` layer builds it (mk_closure_sentinel / mk_closure_value) and
// carries the Closure itself in the element's OpaqueValue payload; Ring 0
// cannot name `code.Closure` and never needs to. That asymmetry is the whole
// measurement behind putting this predicate HERE: by the time a callable
// reaches any emitter it IS an ordinary marker Element, and its NAME is
// sufficient to recognise it. Ring 0 therefore owns the SCAN (one walk, one
// definition, shared by every lane) while the REFUSAL's code and its
// diagnostic stay a §8.6 language rule.
pub const fn_value_marker_name = '__cx_closure__'

// The ONE CXER0291 (E_FN_NOT_SERIALIZABLE, §8.6) diagnostic for every
// serialization boundary in the tree — the codec emit seam here, the
// program-result boundaries, and the render targets. It lives at the lowest
// layer that needs it so the teaching text exists exactly once: #1142 rider 5
// trued that wording (it names the FIX, because with operator values and
// callables-in-maps idiomatic the reader's next question is always "what do I
// do instead"), and a second copy would be the next place such a truing
// silently fails to reach.
//
// It is DECOMPOSED because the refusal has to appear in two error SHAPES, and
// each shape is required by a contract:
//   • an err VALUE (`[err code=… message=…]`) at the evaluator boundaries,
//     whose message keeps the exact #1142 wording;
//   • a V `!` error at the Ring-0 codec seam, where CR-2 says the message
//     carries the TF-9 contract shape `cx-err:CODE CLASS: message` so the
//     Ring-1 conversion can recover the code instead of stamping the generic
//     parse code over it (measured: it did — every registry emit lane
//     answered CXER0100 for a CXER0291 refusal until this split).
// Code, class and advice are each ONE string; only the assembly differs.
pub const fn_not_serializable_code = 'cx-err:CXER0291'
pub const fn_not_serializable_class = 'E_FN_NOT_SERIALIZABLE'
// #1280: the second half exists because the first sentence sent that report's
// author to the wrong place. Their program was `[t3 1 cmd [do 'x' [a 1]]]` with
// `[?def t3 …]` and `[?def cmd …]` in scope, and they concluded from "APPLY it"
// that construction had serialized a sibling argument. It had not. TWO bare
// spellings were doing something they did not intend, and BOTH have a canonical
// `$` form that does what they meant:
//   • a bare def name in value position is a REFERENCE to the callable
//     (§6.3b) — `[t3 1 cmd …]` passes `cmd` itself;
//   • a bareword HEAD builds a data element (§6.5) — `[t3 …]` CONSTRUCTS,
//     while `[$t3 …]` calls. `[$t3 1 $cmd [do 'x' [a 1]]]` is what they wanted
//     and it already worked.
// So the advice names the sigil, which §12.2.3 already says to prefer in new
// code ("`$name` … reads the same in every position"), rather than describing
// the two bare readings as if the reader had to choose between them.
pub const fn_not_serializable_advice = 'a callable is opaque — it has no data image, so it cannot cross a serialization boundary; APPLY it and return its RESULT (`[\$f …]`) rather than the callable itself. Two bare spellings adopt a callable by accident: a bare def NAME in value position is a reference to it (§6.3b) — write `\'name\'` for the data word — and a bareword HEAD constructs a data element rather than calling (§6.5), so `[f a b]` builds `[f …]` while `[\$f a b]` calls `f`. Prefer the `\$` form in both positions (§12.2.3)'
pub const fn_not_serializable_message = 'a function value is not serialisable (${fn_not_serializable_code} ${fn_not_serializable_class}): ${fn_not_serializable_advice}'
pub const fn_not_serializable_err_msg = '${fn_not_serializable_code} ${fn_not_serializable_class}: ${fn_not_serializable_advice}'

// contains_fn_value reports whether a function value sits ANYWHERE in `n`.
//
// #1147: CXER0291 used to be enforced only at the TOP-LEVEL program result,
// by identity on the root node. So `[$json:emit [?fn …]]`,
// `[$format:canonical …]`, `[$xml-emit …]`, `{op: [+ _ _]}` through any
// emitter — and even a bare `[wrap [?fn …]]` as the program result — all
// serialized the internal `__cx_closure__` spelling instead of refusing.
// Post-FE-1 that exposure is not theoretical: an op-table holding `[+ _ _]`
// values is the idiom the ergonomics campaign promotes, and an accidental
// emit of the table itself must refuse loudly rather than write sentinels
// into someone's JSON.
//
// The walk mirrors first_map_declaration_key's node-family coverage
// deliberately — the two guards defend the same seam against the same class
// of unrepresentable value, and a family this one missed would be a hole in
// exactly the place the other one is checked.
pub fn contains_fn_value(n Node) bool {
	match n.kind() {
		.element, .map_node, .sequence_node, .array_node {
			// node_flag_has_fn is set at construction (cx-private#1926 slice
			// 1): the walk runs only on a hit, to confirm it.
			if n.flags & node_flag_has_fn == 0 {
				$if cx_flagcheck ? {
					if contains_fn_value_walk(n) {
						panic('cx_flagcheck: node_flag_has_fn clear on a node the walk finds a function value under')
					}
				}
				return false
			}
			return contains_fn_value_walk(n)
		}
		.document_node, .cx_directive_node, .eval_directive_node, .iterator_node {
			return contains_fn_value_walk(n)
		}
		else {
			return false
		}
	}
}

// contains_fn_value_walk is the walk itself (the reference the bit stands for).
fn contains_fn_value_walk(n Node) bool {
	match n.kind() {
		.element {
			e := n.element()
			if e.name == fn_value_marker_name {
				return true
			}
			// the table pointer read directly: table_opt()'s option wrapping
			// was most of this walk's cost on every element of an emitted
			// tree (cx-private#1869)
			if !isnil(e.table) {
				td := e.table
				// A `:table` cell is a TableCellValue, not a Node: its
				// collection variants are the three the sum admits, and a
				// callable can only ride inside one of those. The arms are
				// split one-per-variant because the Node each lifts to is
				// now built by its own constructor.
				for row in td.rows {
					for cell in row {
						match cell {
							ArrayNode {
								if contains_fn_value(mk_array_node(cell)) {
									return true
								}
							}
							MapNode {
								if contains_fn_value(mk_map_node(cell)) {
									return true
								}
							}
							SequenceNode {
								if contains_fn_value(mk_sequence_node(cell)) {
									return true
								}
							}
							else {}
						}
					}
				}
			}
			for it in e.items {
				if contains_fn_value(it) {
					return true
				}
			}
		}
		.map_node {
			if n.map_is_shaped() {
				// a shaped map read in place: its values only (cx-private#1925)
				for v in n.map_shaped_vals() {
					if contains_fn_value(v) {
						return true
					}
				}
				return false
			}
			for entry in n.map_node().entries() {
				if contains_fn_value(entry.value) {
					return true
				}
			}
		}
		.sequence_node {
			for it in n.sequence_node().items {
				if contains_fn_value(it) {
					return true
				}
			}
		}
		.array_node {
			for it in n.array_node().items {
				if contains_fn_value(it) {
					return true
				}
			}
		}
		.document_node {
			for it in n.document_node().elements {
				if contains_fn_value(it) {
					return true
				}
			}
		}
		.cx_directive_node {
			for it in n.cx_directive_node().items {
				if contains_fn_value(it) {
					return true
				}
			}
		}
		.eval_directive_node {
			for it in n.eval_directive_node().items {
				if contains_fn_value(it) {
					return true
				}
			}
		}
		.iterator_node {
			// Only the MEMOISED prefix is inspected — forcing an iterator to
			// judge it would change the program's meaning at a guard, and an
			// infinite source would hang the emit path. The unmemoised tail is
			// judged when it materialises, at this same boundary.
			for it in n.iterator_node().memo {
				if contains_fn_value(it) {
					return true
				}
			}
		}
		else {}
	}
	return false
}

// NOTE: there is deliberately NO `document_contains_fn_value` twin of
// `document_map_declaration`. That one exists because convert_by_name has to
// guard a Document it PARSED; a parsed document can never hold a callable (no
// text syntax produces one), so a Document-level twin here would be a seam
// with no live consumer.

// document_map_declaration returns the first declaration-only entry in a
// Document, prolog included — the convert/emit seam guard (MSS-4).
pub fn document_map_declaration(d Document) ?string {
	for n in d.prolog {
		if hit := first_map_declaration_key(n) {
			return hit
		}
	}
	for n in d.elements {
		if hit := first_map_declaration_key(n) {
			return hit
		}
	}
	return none
}

pub fn convert_by_name(src string, from string, to string, lossless bool) !string {
	from_codec := codec_lookup(from) or { return error('unknown source format: ${from}') }
	to_codec := codec_lookup(to) or { return error('unknown target format: ${to}') }
	parse_fn := from_codec.parse or { return error('codec ${from} has no text parser') }
	emit_fn := to_codec.emit or { return error('codec ${to} has no text emitter') }
	// #416: a lossless request against a codec whose emitter ignores the
	// flag must be a hard error, never a silent no-op — before this,
	// `--lossless --to=json|yaml|toml` was accepted and changed nothing.
	if lossless && !to_codec.lossless {
		return error('--lossless is not supported for --to=${to}; supported: ${lossless_codec_names().join(', ')}')
	}
	// RULED: 1536-a (#1536) — `--ast` ARBITRATES THE TWO READINGS, the way
	// `cx lint` has since #1546. The data reading refusing a call-shaped
	// document is TRAP-1's stated property (#1529), not a defect; what was a
	// defect is a projection tool that refused source the run, `cx lint` and
	// `cx fmt` all read. So when the DATA reading refuses and the PROGRAM
	// reading succeeds, the program tree is projected — the same dispatch, no
	// second rule, and only for the `ast` target, which is the one projection
	// with a program image (emitter_program_json.v).
	// RULED: 1536-a (#1536) — the `ast` target arbitrates the two readings
	// (the same dispatch `cx lint` uses since #1546). `cli.convert_and_print`
	// reaches the projection through `cx.to_ast`, which carries the rule; this
	// arm covers the registry path (`--from=cx --to=ast`, the C ABI, an
	// in-program convert) so ONE rule serves every caller rather than the CLI
	// having a private one.
	mut res := parse_fn(src) or {
		if from == 'cx' && to == 'ast' && !data_refusal_is_attribute_lift(err.msg()) {
			if prog := parse_program(src) {
				return emit_program_ast_json(prog)
			}
		}
		return err
	}
	// ANC-1 (ast.md "Parse AST vs. Resolved AST", 2026-08-20): a LOSSY
	// projection emits the SEMANTIC document — aliases expanded, merges
	// applied — matching strict canonical's resolved form, so a consumer
	// without a CX reader never sees an inert `[*name]` or a merge that
	// inherited nothing. The lossless lanes keep the authored carry: `cx`
	// (fmt / round-trip), `xml` (the cx:* attribute carry, conversions.md),
	// and any target under --lossless (the bijective sidecar modes).
	// RULED: MSS-4 (#917): declaration-only map entries carry through the
	// cx / round-trip-xml lanes and the BIJECTIVE --lossless sidecar modes
	// (the `cx:decl` sidecar, twin of `cx:key-type`) — every LOSSY target
	// has no absent-field image, so the seam REFUSES (the ANC-1
	// precedent), never nulls or drops.
	if !lossless && to != 'cx' && to != 'xml' {
		if s := res.single {
			if hit := document_map_declaration(s) {
				return error('declaration-only map entry `${hit}` has no lossy ${to} image — declarations carry through cx, xml, and the --lossless sidecar modes (cx-err:CXER0100)')
			}
		} else if m := res.multi {
			for d in m {
				if hit := document_map_declaration(d) {
					return error('declaration-only map entry `${hit}` has no lossy ${to} image — declarations carry through cx, xml, and the --lossless sidecar modes (cx-err:CXER0100)')
				}
			}
		}
	}
	if !lossless && to != 'cx' && to != 'xml' {
		if s := res.single {
			res.single = resolve_document(s)!
		} else if m := res.multi {
			mut rm := []Document{cap: m.len}
			for d in m {
				rm << resolve_document(d)!
			}
			res.multi = rm
		}
	}
	// the parse and the resolve are done: clear their dead frames, so no slot the
	// emit leaves unwritten keeps the source tree through it
	// (https://github.com/cx-home/cx-core-code/issues/464)
	fmt_stack_scrub()
	return emit_fn(res, lossless)!
}

// lossless_codec_names returns the sorted names of codecs whose text
// emitter honors the lossless flag (for the #416 rejection message).
pub fn lossless_codec_names() []string {
	mut names := []string{}
	for name in codec_names() {
		c := codec_lookup(name) or { continue }
		if c.lossless {
			names << name
		}
	}
	names.sort()
	return names
}

// parse_to_doc parses `src` with codec `name` and returns the single Document.
// It is the registry-backed bridge for the C ABI loaders (data-bin / ast emit)
// that previously called a per-format `parse_*` helper directly — routing them
// through the ONE registry (codec.md §6) keeps them on whatever parser the
// registry names, rather than on a second copy chosen at the call site.
pub fn parse_to_doc(name string, src string) !Document {
	c := codec_lookup(name) or { return error('unknown codec: ${name}') }
	pf := c.parse or { return error('codec ${name} has no text parser') }
	res := pf(src)!
	if res.is_multi {
		return error('codec ${name}: multi-document (---) streams are not supported here')
	}
	return res.single or { return error('codec ${name}: parse produced no document') }
}

// ── Node-level entry points: the in-program (CX value) codec surface ─────────
//
// The CLI composes `parse → emit` over strings (convert_by_name). In-program,
// a codec call passes and returns ONE `Node` value, so these entry points
// bridge the registry's ParseResult/Document shape to a single Node:
//
//   • parse → a transparent `DocumentNode` (design D7 / codec.md §1) so a
//     multi-root / prolog / doctype source round-trips by construction.
//   • emit  → `node_to_doc` unwraps a DocumentNode (or wraps a bare node in a
//     single-element document) before the registry emitter runs.
//   • the `-bytes` halves are AUTO-DERIVED here (design D4): a binary codec's
//     own parse_bytes/emit_bytes is used when present; a text codec decodes
//     UTF-8 (BOM-stripped) / encodes UTF-8 around the text half. No codec
//     hand-writes a bytes variant.

// ── the text-codec encoding boundary (#1117, audit F18) ──────────────────────
//
// conversions.md §0.4 states ONE encoding policy for every input the parse
// surface ingests: source is UTF-8; invalid UTF-8 in **any** input is a parse
// error; UTF-16 / UTF-32 are not accepted and their BOMs must be rejected; a
// leading UTF-8 BOM is tolerated and discarded.
//
// One rule, and the codecs had four behaviors. An `encoding="ISO-8859-1"`
// declaration was ignored and its latin-1 bytes flowed through raw, so the
// OUTPUT was invalid UTF-8 at RC=0; invalid UTF-8 in XML text passed through
// byte-verbatim; and a tolerated UTF-8 BOM was a hard parse error in xml and
// json and became part of the first KEY in yaml and toml. Mojibake propagating
// silently into a store — or into a signature — is the one outcome §0.4 exists
// to prevent, so the check lives at the boundary where it can be stated once.
//
// The cx text parser and the delimited reader already met the policy; these
// are the lanes that did not.
//
// NOT settled here: whether XML should HONOR a declared single-byte encoding
// (transcode it) or refuse the declaration outright. That is a design choice
// #1117 leaves open. What it costs today is nothing: a declared latin-1
// document whose bytes are not valid UTF-8 now refuses on those bytes, and one
// whose bytes ARE valid UTF-8 (i.e. ASCII) reads identically under either
// interpretation.
pub fn codec_text_boundary(fmt string, src string) !string {
	// #1208: sniff the BOM on the string itself and validate through a
	// no-copy view — this boundary used to materialise the WHOLE input as a
	// fresh []u8 twice, only to index it.
	b := src
	if b.len >= 4 && b[0] == 0x00 && b[1] == 0x00 && b[2] == 0xFE && b[3] == 0xFF {
		return codec_encoding_error(fmt, 'a UTF-32BE byte-order mark')
	}
	if b.len >= 4 && b[0] == 0xFF && b[1] == 0xFE && b[2] == 0x00 && b[3] == 0x00 {
		return codec_encoding_error(fmt, 'a UTF-32LE byte-order mark')
	}
	if b.len >= 2 && ((b[0] == 0xFE && b[1] == 0xFF) || (b[0] == 0xFF && b[1] == 0xFE)) {
		return codec_encoding_error(fmt, 'a UTF-16 byte-order mark')
	}
	out := codec_strip_bom(src)
	if off := validate_utf8_str(out) {
		return error('cx-err:CXER0100 PARSE_ERROR: ${fmt} — invalid UTF-8 at byte offset ${off}; CX reads UTF-8 only (conversions.md §0.4)')
	}
	return out
}

fn codec_encoding_error(fmt string, what string) IError {
	return error('cx-err:CXER0100 PARSE_ERROR: ${fmt} — the input opens with ${what}; CX reads UTF-8 only (conversions.md §0.4)')
}

// codec_strip_bom drops a leading UTF-8 BOM, if present.
fn codec_strip_bom(s string) string {
	if s.len >= 3 && s[0] == 0xEF && s[1] == 0xBB && s[2] == 0xBF {
		return s[3..]
	}
	return s
}

// codec_parse_node parses `src` with the named codec and returns the tree as a
// single Node (a transparent DocumentNode for whole-document codecs).
pub fn codec_parse_node(name string, src string) !Node {
	c := codec_lookup(name) or { return error('unknown codec: ${name}') }
	pf := c.parse or { return error('codec ${name} has no text parser') }
	res := pf(src)!
	if res.is_multi {
		// parse reads ONE document; a stream is valid input it declines, and
		// parse-many reads it (cx-private#1872 §8, ruling (a))
		return error('cx-err:CXER0100 PARSE_ERROR: ${name}: unsupported: a multi-document (`---`) stream — parse reads one document; read the stream with [\$${name}:parse-many]')
	}
	doc := res.single or { return error('codec ${name}: parse produced no document') }
	return parse_doc_to_value_node(doc)
}

// codec_parse_nodes parses `src` with the named codec and answers EVERY
// document it holds, in order — one for a single document, none for an empty
// source (the `[$<fmt>:parse-many]` surface; cx-private#1872 §8).
pub fn codec_parse_nodes(name string, src string) ![]Node {
	c := codec_lookup(name) or { return error('unknown codec: ${name}') }
	pf := c.parse or { return error('codec ${name} has no text parser') }
	res := pf(src)!
	if res.is_multi {
		docs := res.multi or { []Document{} }
		return docs.map(parse_doc_to_value_node(it))
	}
	doc := res.single or { return []Node{} }
	if doc.elements.len == 0 && doc.prolog.len == 0 {
		return []Node{}
	}
	return [parse_doc_to_value_node(doc)]
}

// codec_parse_bytes_nodes is codec_parse_nodes over bytes (a UTF-8 BOM
// stripped, as codec_parse_bytes_node does for a text codec).
pub fn codec_parse_bytes_nodes(name string, b []u8) ![]Node {
	return codec_parse_nodes(name, codec_strip_bom(b.bytestr()))
}

// codec_is_multi_document reports a codec whose source may hold a stream of
// documents (yaml) — the codecs `parse-many` is synthesized for.
pub fn codec_is_multi_document(name string) bool {
	return name == 'yaml'
}

// parse_doc_to_value_node shapes a parsed Document for the in-program parse
// surface (`[$<codec>:parse]`). Per codec.md §7: a document with a SINGLE
// top-level node (no prolog / doctype) returns THAT node directly — so a
// `[$cx:parse "[feature name=helm]"]` is navigable as the element
// (`$f@name`, `$f/child`), not only via the descendant axis (#39). A
// multi-top-level / prolog / doctype document returns the transparent
// DocumentNode (D7), navigated with `//`.
fn parse_doc_to_value_node(doc Document) Node {
	mut has_doctype := false
	if _ := doc.doctype {
		has_doctype = true
	}
	if doc.elements.len == 1 && doc.prolog.len == 0 && !has_doctype {
		return doc.elements[0]
	}
	return doc_to_node(doc)
}

// codec_emit_node emits a single Node as text with the named codec.
pub fn codec_emit_node(name string, n Node, lossless bool) !string {
	c := codec_lookup(name) or { return error('unknown codec: ${name}') }
	ef := c.emit or { return error('codec ${name} has no text emitter') }
	// #1147: the REGISTRY half of the CXER0291 boundary. Every `<fmt>-emit`,
	// `<fmt>:emit` and `<fmt>-emit-with-opts` verb converges here (and
	// codec_emit_bytes_node's text fallback below), so one check covers
	// cx / xml / yaml / toml / md and every future registered codec — a codec
	// added to the table cannot forget it. The message carries its own
	// `cx-err:` code per the CR-2 contract; the Ring-1 conversion preserves
	// it rather than stamping the generic parse code over it.
	if contains_fn_value(n) {
		return error(fn_not_serializable_err_msg)
	}
	// RULED: MSS-4 (#917): the in-program codec surface takes the same
	// lossy-lane refusal as convert_by_name — declarations carry through
	// cx, xml, and the --lossless sidecar modes.
	if !lossless && name != 'cx' && name != 'xml' {
		if hit := first_map_declaration_key(n) {
			return error('declaration-only map entry `${hit}` has no lossy ${name} image — declarations carry through cx, xml, and the --lossless sidecar modes (cx-err:CXER0100)')
		}
	}
	mut doc := node_to_doc(n)
	// #1717 (ANC-1, conversions.md §2.3): the in-program codec surface takes
	// convert_by_name's lossy-target resolution too — a LOSSY target projects
	// the SEMANTIC document, aliases expanded and merges applied, so
	// `[$cx:to-format … "yaml"]` and `cx --to=yaml` answer one document with
	// the same bytes. The lossless targets (cx, xml, any --lossless mode) keep
	// the authored carry, as they do there.
	if !lossless && name != 'cx' && name != 'xml' {
		doc = resolve_document(doc)!
	}
	return ef(ParseResult{
		single:   doc
		is_multi: false
	}, lossless)!
}

// codec_parse_bytes_node parses bytes → Node. Binary codecs use their native
// parse_bytes; text codecs decode UTF-8 (BOM-stripped) then parse (auto-derived).
pub fn codec_parse_bytes_node(name string, b []u8) !Node {
	c := codec_lookup(name) or { return error('unknown codec: ${name}') }
	if pbf := c.parse_bytes {
		doc := pbf(b)!
		return parse_doc_to_value_node(doc)
	}
	// A codec whose parse crosses codec_text_boundary strips the leading BOM
	// there; stripping it here as well read a SECOND mark as the first and
	// dropped it (`EF BB BF EF BB BF a=1` read as {a: 1}; toml-test
	// invalid/encoding/bom-not-at-start-02/03, cx-private#1875 §3). Only
	// the codecs that do not cross the boundary have their mark dropped here.
	text := if name in codec_self_boundary { b.bytestr() } else { codec_strip_bom(b.bytestr()) }
	return codec_parse_node(name, text)!
}

// codec_self_boundary names the text codecs whose parse applies
// codec_text_boundary (conversions.md §0.4) itself.
const codec_self_boundary = ['xml', 'json', 'yaml', 'toml', 'md', 'html', 'url']

// codec_emit_bytes_node emits a Node → bytes. Binary codecs use their native
// emit_bytes; text codecs emit then encode UTF-8 (auto-derived).
pub fn codec_emit_bytes_node(name string, n Node) ![]u8 {
	c := codec_lookup(name) or { return error('unknown codec: ${name}') }
	if ebf := c.emit_bytes {
		// #1147: the BINARY branch does not pass through codec_emit_node, so
		// it carries the guard itself. Measured before the fix: a `__cx_arr__`
		// map holding `[+ _ _]` through `[$data-bin-emit-bytes …]` produced a
		// CXCol frame with the marker name written into it as a column label.
		if contains_fn_value(n) {
			return error(fn_not_serializable_err_msg)
		}
		return ebf(node_to_doc(n))!
	}
	return codec_emit_node(name, n, false)!.bytes()
}


// ── The opts surface (codec.md §3.2 — RULED: TF-3, #1121 / #1115) ────────────
//
// `parse-with-opts` / `emit-with-opts` are codec.md §3's OPTIONAL verbs, so
// this adds no new surface shape and is not a frozen-surface event. What it
// adds is REACH. The registry's `lossless` capability existed only behind the
// CLI's `--lossless` flag: a CX program — the thing the platform actually runs
// — could not produce the lossless image of its own document (audit F16, and
// orthogonality finding 6: "a registry capability trapped inside one
// consumer", the exact inversion of codec.md §6). The same is true of every
// parse policy a format has: the CLI could have one, a program could not.
//
// Options are per-format and the key set is CLOSED: a key a format does not
// define is REFUSED, never ignored. A silently-ignored option is a promise the
// caller believes and the codec did not keep — the same class of defect as a
// parser that reads what it cannot read.

// CodecOpts is the option set the with-opts verbs carry across the registry
// boundary. Every field is a POLICY, and every field's zero value is the
// default the option-less verb already applies, so `parse-with-opts SRC {}`
// is exactly `parse SRC`.
pub struct CodecOpts {
pub mut:
	// emit: produce the codec's lossless image (`<cx:T>` for xml, the `$tag`
	// envelope + `!!cx:T` tags for yaml) instead of the lossy default.
	lossless bool
	// xml parse: '' / 'default' — layout whitespace strips at import (W-6,
	// owner-ruled 2026-08-05, the right default for data documents);
	// 'preserve' — whitespace-only text runs survive, for document-oriented
	// mixed content.
	whitespace string
	// xml parse: '' / 'preserve' — a custom entity reference stays an
	// EntityRefNode (entity NON-EXPANSION is the deliberate policy,
	// limits.md §3); 'refuse' — an undeclared entity reference in text is a
	// parse error, which is what the ATTRIBUTE lane already does (#1107).
	entities string
}

// codec_parse_opt_keys / codec_emit_opt_keys name the options each format
// accepts. An empty list means the format has no options at all and its
// `*-with-opts` verb is not synthesized — codec.md §3 provides the optional
// verbs "only where the format warrants it", and a verb whose whole option
// vocabulary is empty warrants nothing.
pub fn codec_parse_opt_keys(fmt string) []string {
	return match fmt {
		'xml' { ['whitespace', 'entities'] }
		else { []string{} }
	}
}

pub fn codec_emit_opt_keys(fmt string) []string {
	return match fmt {
		// The codecs with a lossless image (conversions.md §0.2). `cx` is
		// inherently lossless, so the flag would be a no-op there and the
		// verb is not offered; toml and md have no lossless image at all and
		// `--lossless` already refuses them by name.
		'xml', 'yaml', 'json' { ['lossless'] }
		else { []string{} }
	}
}

// codec_parse_node_with_opts is codec_parse_node under a parse policy.
pub fn codec_parse_node_with_opts(name string, src string, opts CodecOpts) !Node {
	if name != 'xml' {
		// No other registered format defines a parse option today; the caller
		// was refused at the key check before reaching here.
		return codec_parse_node(name, src)
	}
	res := parse_xml_cx_opts(src, XmlParseOpts{
		preserve_ws: opts.whitespace == 'preserve'
		refuse_custom_entities: opts.entities == 'refuse'
	})!
	if res.is_multi {
		return error('codec ${name}: multi-document (---) streams are not yet supported by parse → node')
	}
	doc := res.single or { return error('codec ${name}: parse produced no document') }
	return parse_doc_to_value_node(doc)
}

// codec_emit_node_with_opts is codec_emit_node under an emit policy. The
// lossless flag is the registry's own — the same one --lossless sets — so the
// in-program image and the CLI image are the same bytes by construction, not
// by two implementations agreeing.
pub fn codec_emit_node_with_opts(name string, n Node, opts CodecOpts) !string {
	return codec_emit_node(name, n, opts.lossless)
}

// ── Emit adapters: tree (ParseResult) → text ─────────────────────────────────

// refuse_compound_keys_res — RULED: CKEY-1: a projection whose keys are text
// (json, yaml, toml, xml, md, the delimited formats) refuses a map holding a
// compound key by name, naming the map's path and the key (cxdm §2.6), where
// it would otherwise write the key's image as if it were a string key.
fn refuse_compound_keys_res(fmt string, res ParseResult) ! {
	if res.is_multi {
		docs := res.multi or { return }
		for d in docs {
			refuse_compound_keys_doc(fmt, d)!
		}
		return
	}
	doc := res.single or { return }
	refuse_compound_keys_doc(fmt, doc)!
}
// Each mirrors the single/multi/lossless dispatch that lived inline in
// convert_opts() and the per-format to_* helpers, so routing through the
// registry is behaviour-identical.

fn cx_codec_emit(res ParseResult, lossless bool) !string {
	if res.is_multi {
		docs := res.multi or { return error('no multi docs') }
		return emit_cx_docs(docs)
	}
	doc := res.single or { return error('no document') }
	return emit_cx(doc)
}

fn xml_codec_emit(res ParseResult, lossless bool) !string {
	refuse_compound_keys_res('xml', res)!
	if res.is_multi {
		docs := res.multi or { return error('no multi docs') }
		return if lossless { emit_xml_docs_lossless(docs)! } else { emit_xml_docs(docs)! }
	}
	doc := res.single or { return error('no document') }
	return if lossless { emit_xml_lossless(doc)! } else { emit_xml(doc)! }
}

fn json_codec_emit(res ParseResult, lossless bool) !string {
	refuse_compound_keys_res('json', res)!
	if res.is_multi {
		docs := res.multi or { return error('no multi docs') }
		return if lossless { emit_semantic_json_docs_lossless(docs) } else { emit_semantic_json_docs(docs) }
	}
	doc := res.single or { return error('no document') }
	return if lossless { emit_semantic_json_lossless(doc) } else { emit_semantic_json(doc) }
}

fn yaml_codec_emit(res ParseResult, lossless bool) !string {
	refuse_compound_keys_res('yaml', res)!
	if res.is_multi {
		docs := res.multi or { return error('no multi docs') }
		return if lossless { emit_yaml_docs_lossless(docs) } else { emit_yaml_docs(docs) }
	}
	doc := res.single or { return error('no document') }
	return if lossless { emit_yaml_lossless(doc) } else { emit_yaml(doc) }
}

fn toml_codec_emit(res ParseResult, lossless bool) !string {
	refuse_compound_keys_res('toml', res)!
	if res.is_multi {
		docs := res.multi or { return error('no multi docs') }
		return emit_toml_docs(docs)
	}
	doc := res.single or { return error('no document') }
	return emit_toml(doc)
}

fn md_codec_emit(res ParseResult, lossless bool) !string {
	refuse_compound_keys_res('md', res)!
	if res.is_multi {
		docs := res.multi or { return error('no multi docs') }
		return emit_md_docs(docs)
	}
	doc := res.single or { return error('no document') }
	return emit_md(doc)
}

// ── Delimited (csv/tsv/psv) adapters ─────────────────────────────────────────
// These mirror from_delimited (parse) and to_delimited (emit): delimited input
// is single-document, so parse wraps a single Document and emit reads
// res.single. tsv/psv differ from csv only in the delimiter byte.

fn delimited_codec_parse(src string, delim u8) !ParseResult {
	mut opts := default_parse_options()
	opts.delimiter = delim
	doc := parse_delimited(src, opts)!
	return ParseResult{
		single:   doc
		is_multi: false
	}
}

fn delimited_codec_emit(res ParseResult, delim u8) !string {
	refuse_compound_keys_res(if delim == `,` { 'csv' } else { 'delimited' }, res)!
	doc := res.single or { return error('no document') }
	mut opts := default_emit_options()
	opts.delimiter = delim
	return emit_delimited(doc, opts)
}

fn csv_codec_parse(src string) !ParseResult {
	return delimited_codec_parse(src, `,`)
}

fn csv_codec_emit(res ParseResult, lossless bool) !string {
	return delimited_codec_emit(res, `,`)
}

fn tsv_codec_parse(src string) !ParseResult {
	return delimited_codec_parse(src, u8(`\t`))
}

fn tsv_codec_emit(res ParseResult, lossless bool) !string {
	return delimited_codec_emit(res, u8(`\t`))
}

fn psv_codec_parse(src string) !ParseResult {
	return delimited_codec_parse(src, `|`)
}

fn psv_codec_emit(res ParseResult, lossless bool) !string {
	return delimited_codec_emit(res, `|`)
}
