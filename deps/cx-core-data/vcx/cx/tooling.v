module cx

import crypto.sha256
import strings
import crypto.sha512
import crypto.blake3

// Canonical-form tooling per spec/03-approved/core/canonical.md and spec/03-approved/core/abi.md §2.6.
//
// Public V API:
//   cx_text_fmt(input)        -> lossless canonical text CX
//   cx_text_canonical(input)  -> strict canonical text CX
//   cx_text_hash(input)       -> SHA-256 hex of strict canonical bytes
//   cx_text_eq(a, b)          -> true iff strict canonical(a) == strict canonical(b)
//
// Names are prefixed `cx_text_` (rather than just `fmt`/`canonical`/etc.)
// because the V module is `cx`, and the C ABI exports — which use the
// short names — live in cabi.v as `cx_fmt`, `cx_canonical`, `cx_hash`,
// `cx_eq`. The prefix here avoids clashing with V keywords/builtins.
//
// v0 limitations (documented; future enhancement):
//   - Strict canonical strips Comment, RawText, BlockContent, CXDirective,
//     and XMLDecl from prolog/items, and drops Element.anchor /
//     Element.merge metadata. It does NOT resolve anchor/alias references
//     or expand merges to their referent's content. For the vast majority
//     of CX documents (which use neither anchors nor merges) this is a
//     correct strict canonical. Documents that rely on anchor/merge for
//     semantic content will produce incorrect strict canonical bytes;
//     when the merge-resolver lands those will become correct.

// cx_text_fmt parses the input and re-emits it through the lossless
// CX emitter. Property: cx_text_fmt(cx_text_fmt(x)) == cx_text_fmt(x)
// for any valid input.
//
// A document valid under the DATA reading is re-emitted canonically. Input that
// is not valid data but IS a valid PROGRAM (operator heads like `[* a b]`,
// directives, `[$call]`s) is returned UNCHANGED — `cx fmt` no longer rejects
// valid programs (#42), and thus also serves as a structure/bracket check.
// A lossless canonical *program* formatter is follow-on work; until then
// programs pass through. Input invalid under BOTH readings surfaces whichever
// parser's diagnostic sits FURTHEST into the source (#391): the two readers
// fail at unrelated places (the program tokenizer chokes on data-only markers
// like `&anchor` long before the data parser's real offender), and the
// further error is the one nearest the byte a human must actually fix.
pub fn cx_text_fmt(input string) !string {
	mut data_err_msg := ''
	if doc := parse(input) {
		return emit_cx(doc)
	} else {
		data_err_msg = err.msg()
	}
	parse_program(input) or {
		// Program intent wins outright: a token-level `[?directive` scan is
		// string-aware (a directive mentioned inside a quoted string is one
		// string token) and stays available when the DATA reading failed —
		// the case the eval boundary's node-level scan (#11) cannot cover.
		// `cx run` reports the program diagnostic for such files; `cx fmt`
		// must agree (#391).
		if program_tokens_carry_directive(input) {
			return err
		}
		if data_error_is_further(data_err_msg, err) {
			return error(data_err_msg)
		}
		return err
	}
	return input
}

// program_tokens_carry_directive reports whether the tokenized program
// reading of `src` contains a REGISTERED `[?directive` opener — unambiguous
// program intent. The lexer folds `[?name` into one directive_name token for
// ANY identifier (membership is a parse-level concern), so the registered-
// names check happens here: an unregistered `[?custom]` stays data-shaped
// (prolog PIs, `[?cx …]` decls), exactly like the eval boundary's node-level
// scan (#11). Lexes only; returns false when the source does not even
// tokenize (nothing to claim intent from).
fn program_tokens_carry_directive(src string) bool {
	tokens := tokenize(src) or { return false }
	for t in tokens {
		if t.kind == .directive_name && t.text in directive_names {
			return true
		}
	}
	return false
}

// data_error_is_further reports whether the DATA parser's diagnostic (a
// `line:col: message` string, parser.v make_error) points further into the
// source than the PROGRAM parser's structured ParseError. Ties go to the
// program error (the historical default). Unparseable positions → false.
fn data_error_is_further(data_err_msg string, prog_err IError) bool {
	head := data_err_msg.all_before(': ')
	parts := head.split(':')
	if parts.len != 2 {
		return false
	}
	dl := parts[0].int()
	dc := parts[1].int()
	if dl <= 0 || dc <= 0 {
		return false
	}
	if prog_err is ParseError {
		return dl > prog_err.pos.line || (dl == prog_err.pos.line && dc > prog_err.pos.col)
	}
	if prog_err is LexError {
		return dl > prog_err.pos.line || (dl == prog_err.pos.line && dc > prog_err.pos.col)
	}
	return false
}

// cx_text_canonical parses the input, strips presentation nodes,
// canonicalizes namespace prefix usage and xmlns-declaration order
// sorts MapNode entries into lexicographic Unicode
// order / spec/03-approved/core/canonical.md §2.11.1, and re-emits
// it. The output is the strict canonical text per spec/03-approved/core/canonical.md
// §1.2.
pub fn cx_text_canonical(input string) !string {
	// I1 identity epoch (stream 12, L30/W-27): a legal multi-document CX
	// file HAS a canonical form — each document's strict-canonical fragment,
	// joined by the bare `\n---\n` separator line. parse_stream reads a
	// single document identically to parse (same lexer, `---` recognized
	// only at top level), so single-document bytes are unchanged.
	docs := parse_stream(input)!
	mut parts := []string{cap: docs.len}
	for d in docs {
		parts << cx_canonical_doc_text(d)!
	}
	// I1 identity epoch (campaign stream 12, W-14): strict-canonical text
	// ends with EXACTLY ONE trailing LF and the Tier-1 hash covers it —
	// canonical bytes are a complete POSIX text file, so `cx hash FILE` of
	// a canonical file and the address of its content can never differ by
	// an invisible final byte again. Uniform across every document, so
	// canonical EQUALITY is unchanged; every digest moves once, at I1.
	return parts.join('\n---\n') + '\n'
}

// cx_node_canonical is cx_text_canonical over a value tree the data reader
// cannot re-read whole: a PathNode (a program-reading value kind) has a
// canonical text, its terse form (canonical.md §2.12), but that text read
// back by the data reader is a Text run, so the text lane lost the path
// (cx-core-data#10). The same pipeline runs over the nodes as they stand.
pub fn cx_node_canonical(n Node) !string {
	return cx_canonical_doc_text(Document{
		elements: [n]
	})! + '\n'
}

// cx_node_hash is cx_text_hash over cx_node_canonical's bytes.
pub fn cx_node_hash(n Node) !string {
	// cx-core-code#422: a node that is its own canonical emission is hashed as it is written
	if a := nh_stream_node_address(n) {
		return a
	}
	digest := sha256.sum256(cx_node_canonical(n)!.bytes())
	return cx_tag_address(cx_default_hash_algo, digest.hex())
}

// cx_canonical_doc_text runs the full strict-canonical pipeline over ONE
// Document and returns its LF-trimmed canonical fragment. The single source
// of truth for the pass order — the text lane (cx_text_canonical) and the
// data-bin identity lane (cx_data_bin_hash, §3.12.2 "same canonical
// pipeline") both compose it.
fn cx_canonical_doc_text(doc Document) !string {
	resolved := resolve_anchors_doc(doc)!
	mut stripped := canonicalize_doc(resolved)
	canonicalize_namespaces(mut stripped)
	canonicalize_ids(mut stripped)
	canonicalize_collection_literals(mut stripped)
	// I1 identity epoch (stream 12, W-7/L20): one instant, one address —
	// offset datetimes rewrite to UTC-Z; trailing fractional zeros strip.
	canonicalize_datetimes(mut stripped)
	// I1 identity epoch (stream 12, row 2): redundant `::T` ascriptions strip
	// — an annotation that bare re-typing of the body image reproduces is a
	// second spelling of the same value, hence a second Tier-1 address.
	// After the datetime pass so the re-type oracle judges final images.
	canonicalize_annotations(mut stripped)
	// I1 W-3 (§1.3): NaN/±Inf have no canonical form — refuse loudly
	// rather than emit `+inf.0` bytes that cannot re-parse.
	reject_nonfinite_floats(stripped)!
	return emit_cx(stripped).trim_right('\n')
}

// resolve_anchors_doc performs the strict-canonical anchor resolution pass
// (spec/03-approved/core/canonical.md §2.8, the Resolved-AST step of ast.md): each
// `[*name]` AliasNode is replaced by a deep copy of the anchored element's
// resolved content; each `*name` MergeRef inlines the anchored element's
// attributes and items into the host (host values override merged values by
// attribute name); every `&name` AnchorDef is dropped. The result has no
// anchor/merge/alias structure, so two documents that differ only in how they
// share data (inline vs anchored/merged) have identical strict-canonical bytes
// — i.e. the same Tier-1 identity (§1.4).
//
// Ordering (made explicit here; proposed for §2.8 in spec/02-working): merged
// attributes form the base in anchor order, a colliding host attribute replaces
// in place, host-only attributes append after; items are the anchor's resolved
// items followed by the host's. A dangling MergeRef is a no-op strip (lint L003
// is warn-level, abi.md), while a dangling Alias or any cyclic reference is a
// hard error (no resolved form exists → no canonical form, §1.3).
// resolve_document is the PUBLIC Resolved-AST entry (ast.md "Parse AST vs.
// Resolved AST"; ruling ANC-1 2026-08-20): the SEMANTIC reading that the
// evaluator's document seams and every lossy projection (JSON / YAML / TOML /
// MD / CSV / TSV / PSV) work from. It is the same pass strict canonical
// composes (cx_canonical_doc_text), so query, projection, and identity agree
// on one resolved form. The lossless lanes — `cx fmt`, default CX output,
// the XML cx:* carry (conversions.md), and --lossless — stay on the Parse
// AST and preserve authored anchors/merges as presentation.
pub fn resolve_document(doc Document) !Document {
	return resolve_anchors_doc(doc)
}

fn resolve_anchors_doc(doc Document) !Document {
	mut table := map[string]Element{}
	// One scan populates the anchor table AND reports whether any anchor / alias /
	// merge structure exists at all. Both halves must run (|| would short-circuit
	// the second and under-populate the table).
	saw_prolog := collect_anchors(doc.prolog, mut table)
	saw_elements := collect_anchors(doc.elements, mut table)
	if !saw_prolog && !saw_elements {
		return doc // no anchor/alias/merge anywhere → nothing to resolve (common case)
	}
	// #1233: one resolve state — the anchor table, the cycle stack, a MEMO of
	// resolved anchors (shared by every alias / merge to them) and the
	// amplification budget derived from the parsed node count.
	parsed := count_parse_nodes(doc.prolog) + count_parse_nodes(doc.elements)
	mut rs := AnchorResolve{
		table:  table
		budget: alias_amplification_factor * parsed + alias_amplification_factor
	}
	new_prolog := rs.resolve_nodes(doc.prolog)!
	new_elements := rs.resolve_nodes(doc.elements)!
	return Document{
		prolog:   new_prolog
		doctype:  doc.doctype
		elements: new_elements
	}
}

// collect_anchors walks the full tree (element bodies + collection values),
// records every `&name` → its defining element (first definition wins, so a
// duplicate anchor name is deterministic), and returns whether ANY anchor /
// alias / merge structure was seen — so a doc with a stray alias-but-no-anchor
// is still routed through resolution (where it errors as dangling) rather than
// silently skipped.
fn collect_anchors(nodes []Node, mut table map[string]Element) bool {
	mut saw := false
	for n in nodes {
		if collect_anchors_one(n, mut table) {
			saw = true
		}
	}
	return saw
}

fn collect_anchors_one(n Node, mut table map[string]Element) bool {
	mut saw := false
	{
		match n.kind() {
			.element {
				e := n.element()
				if a := e.anchor() {
					saw = true
					if a !in table {
						table[a] = *e
					}
				}
				if _ := e.merge() {
					saw = true
				}
				if collect_anchors(e.items, mut table) {
					saw = true
				}
			}
			.alias_node {
				saw = true
			}
			.sequence_node {
				if collect_anchors(n.sequence_node().items, mut table) {
					saw = true
				}
			}
			.array_node {
				if collect_anchors(n.array_node().items, mut table) {
					saw = true
				}
			}
			.map_node {
				// the values in place, either form (cx-private#1925): no entry
				// view and no one-element list per entry
				for i in 0 .. n.map_len() {
					if collect_anchors_one(n.map_value_at(i), mut table) {
						saw = true
					}
				}
			}
			else {}
		}
	}
	return saw
}

// ── #1233: memoized, bounded anchor resolution (RULED 1233-Q1ab) ─────────────
//
// Every `[*name]` used to REBUILD the anchored subtree — cycle-guarded, never
// size-bounded — and since ANC-1 the pass runs before evaluation and every
// lossy projection. Two aliases per level over 64 levels expand a few KB to
// 2^64 nodes. Two things changed: each anchor is resolved ONCE and every
// alias / merge to it points at the same resolved subtree (values are
// immutable — every in-place edit in the tree goes through a `*n.element()`
// copy — so sharing is unobservable and the canonical bytes are byte-identical);
// and the resolver counts the resolved nodes it hands out (an alias adds its
// anchor's memoized count) against `alias_amplification_factor × parsed nodes
// + alias_amplification_factor`, refusing with the bound named — the same
// posture as the parser's own node-amplification gate (limits.md §2, LIM-2:
// a bound on a quantity the caller cannot see, relative to one it holds).
const alias_amplification_factor = i64(4096)

struct AnchorResolve {
	table map[string]Element
mut:
	stack  []string
	memo   map[string]Element // resolved anchored element, by anchor name
	counts map[string]i64     // resolved node count of memo[name]
	total  i64
	budget i64
}

// count_parse_nodes is the parsed-side size the budget is relative to.
fn count_parse_nodes(nodes []Node) i64 {
	mut n := i64(0)
	for nd in nodes {
		n += count_parse_node(nd)
	}
	return n
}

fn count_parse_node(nd Node) i64 {
	mut n := i64(0)
	{
		n++
		match nd.kind() {
			.element { n += count_parse_nodes(nd.element().items) }
			.sequence_node { n += count_parse_nodes(nd.sequence_node().items) }
			.array_node { n += count_parse_nodes(nd.array_node().items) }
			.map_node {
				for i in 0 .. nd.map_len() {
					n += count_parse_node(nd.map_value_at(i))
				}
			}
			else {}
		}
	}
	return n
}

fn (mut rs AnchorResolve) charge(n i64) ! {
	rs.total += n
	if rs.total > rs.budget {
		return error('strict canonical: alias/merge expansion exceeds the amplification bound — ${rs.total} resolved nodes against a budget of ${rs.budget} (${alias_amplification_factor} × parsed nodes + ${alias_amplification_factor}; cx-core-code:spec/03-approved/core/limits.md §2, #1233)')
	}
}

// anchored resolves the anchor `name` once and shares it thereafter; `via` is
// the reference form for the cycle message (`[*name]` or `*name`).
fn (mut rs AnchorResolve) anchored(name string, via string) !Element {
	if e := rs.memo[name] {
		rs.charge(rs.counts[name])!
		return e
	}
	target := rs.table[name] or {
		return error('strict canonical: alias [*${name}] references no anchor &${name} (spec/03-approved/core/canonical.md §2.8)')
	}
	if name in rs.stack {
		if via.starts_with('[*') {
			return error('strict canonical: cyclic anchor reference via ${via}')
		}
		return error('strict canonical: cyclic merge reference via ${via}')
	}
	rs.stack << name
	before := rs.total
	resolved := rs.resolve_element(target)!
	rs.stack.delete_last()
	rs.memo[name] = resolved
	rs.counts[name] = rs.total - before
	return resolved
}

fn (mut rs AnchorResolve) resolve_nodes(nodes []Node) ![]Node {
	mut out := []Node{cap: nodes.len}
	for n in nodes {
		out << rs.resolve_node(n)!
	}
	return out
}

fn (mut rs AnchorResolve) resolve_node(n Node) !Node {
	match n.kind() {
		.alias_node {
			an := n.alias_node()
			resolved := rs.anchored(an.name, '[*${an.name}]')!
			return mk_element(resolved)
		}
		.element {
			return mk_element(rs.resolve_element(n.element())!)
		}
		.sequence_node {
			rs.charge(1)!
			s := n.sequence_node()
			mut c := *s
			c.items = rs.resolve_nodes(s.items)!
			return mk_sequence_node(c)
		}
		.array_node {
			rs.charge(1)!
			a := n.array_node()
			mut c := *a
			c.items = rs.resolve_nodes(a.items)!
			return mk_array_node(c)
		}
		.map_node {
			rs.charge(1)!
			mut entries := n.map_node().entries().clone()
			for i := 0; i < entries.len; i++ {
				entries[i].value = rs.resolve_node(entries[i].value)!
			}
			return mk_map_node(MapNode{
				es: entries
			})
		}
		else {
			rs.charge(1)!
			return n
		}
	}
}

fn (mut rs AnchorResolve) resolve_element(e Element) !Element {
	// Merge base: the resolved anchored element's attrs + items (if `*name` set and
	// the anchor exists). A dangling merge inlines nothing (L003 warn-level).
	mut base_attrs := []Attribute{}
	mut base_items := []Node{}
	if mname := e.merge() {
		if _ := rs.table[mname] {
			rt := rs.anchored(mname, '*${mname}')!
			base_attrs = rt.attrs.clone()
			base_items = rt.items.clone()
		}
	}
	rs.charge(1)!
	// Attributes: merged base, host overrides in place by name, host-only append.
	mut out_attrs := base_attrs.clone()
	for ha in e.attrs {
		mut replaced := false
		for i := 0; i < out_attrs.len; i++ {
			if out_attrs[i].name == ha.name {
				out_attrs[i] = ha
				replaced = true
				break
			}
		}
		if !replaced {
			out_attrs << ha
		}
	}
	// Items: merged base (already resolved, shared) then the host's own resolved items.
	mut out_items := base_items.clone()
	for it in e.items {
		out_items << rs.resolve_node(it)!
	}
	// Rebuild without anchor/merge meta (§2.8 drops both); id / data_type /
	// body_ref are preserved exactly as canonicalize_node does, namespace meta is
	// recomputed by canonicalize_namespaces downstream.
	mut canon := new_element(e.name, ElementMeta{
		data_type: e.data_type()
		id:        e.id()
		body_ref:  e.body_ref()
	}, out_attrs, out_items)
	if td := e.table_opt() {
		canon = canon.with_table(td)
	}
	return canon
}

// cx_text_hash returns the SELF-DESCRIBING Tier-1 address of the strict
// canonical text bytes — `sha2-256:<lowercase-hex>` (I1 stream 19,
// L31/L32: multiformats-named tagged addresses; bare hex is not an
// address any more).
pub fn cx_text_hash(input string) !string {
	// cx-core-code#422 bar 1: a text in the inert subset is hashed as it is read, with no tree
	// (hash_stream.v's text lane); any other text is parsed once, and a document the passes
	// leave as it is is hashed as it is written, with no canonical text
	if a := text_stream_address(input) {
		return a
	}
	docs := parse_stream(input)!
	if docs.len == 1 {
		if a := nh_stream_doc_address(docs[0]) {
			return a
		}
	}
	mut parts := []string{cap: docs.len}
	for d in docs {
		parts << cx_canonical_doc_text(d)!
	}
	canonical := parts.join('\n---\n') + '\n'
	digest := sha256.sum256(canonical.bytes())
	return cx_tag_address(cx_default_hash_algo, digest.hex())
}

// cx_text_hash_doc is cx_text_hash AND the input's parsed Document from ONE
// parse (cx-core-data#70): a caller that hashes a text and then reads the
// same text into an object graph (cx-platform-store's put-doc) parsed it
// twice. The address is byte-identical to cx_text_hash for every input.
//
// The Document is the input's parse, never the strict-canonical rewrite: the
// canonical passes rebuild elements but share and rewrite some nodes in place
// (a map's entry order, a datetime's spelling), so the parse that fed them is
// handed back only when the input already IS its strict-canonical text — then
// every in-place rewrite was a no-op and the tree equals a fresh parse. Any
// other input (and a multi-document stream) parses again, as before: the
// saving is the common case's, the answer is never a different tree.
//
// The tree is cx.parse_view's (https://github.com/cx-home/cx-core-code/issues/422 S3, DESIGN-422 (2)):
// its verbatim string values and body runs are views of `input`, under parse_view's contract — it
// holds `input`, a value kept past the call keeps all of `input` (clone what is kept), and a value
// never goes to C by its pointer alone. Its one job — a put hashes a text and reads the same text
// into objects within the call — is why: 1.97x the canonical bytes of the 12,000-child index where
// cx.parse's tree held it at 2.78x (bar 2x).
pub fn cx_text_hash_doc(input string) !(string, Document) {
	docs := parse_stream_view(input)!
	if docs.len != 1 {
		mut parts := []string{cap: docs.len}
		for d in docs {
			parts << cx_canonical_doc_text(d)!
		}
		canon := parts.join('\n---\n') + '\n'
		addr := cx_tag_address(cx_default_hash_algo, sha256.sum256(canon.bytes()).hex())
		return addr, parse_view(input)!
	}
	// cx-core-code#422: a document the passes leave as it is, and that is its own canonical
	// emission, is hashed as it is written — no canonical text, and the parse handed back
	if a := nh_stream_doc_address(docs[0]) {
		return a, docs[0]
	}
	// asked BEFORE the passes run: they are what could touch the tree
	untouched := canonical_passes_leave_parse(docs[0])
	frag := cx_canonical_doc_text(docs[0])!
	canon := frag + '\n'
	addr := cx_tag_address(cx_default_hash_algo, sha256.sum256(canon.bytes()).hex())
	if untouched || frag == input.trim_right('\n') {
		return addr, docs[0]
	}
	return addr, parse_view(input)!
}

// canonical_passes_leave_parse reports whether the strict-canonical passes
// (cx_canonical_doc_text) can rewrite no node the parse `d` owns, so `d` is
// still the input's parse after they run (cx-platform-store#17: a put-doc's
// text is render_canonical's, which quotes `body='…'` where strict canonical
// writes it bare — the text is never its own canonical form, and every put
// parsed twice, ~6.5 KB of the ~45 KB a 70-byte record allocated).
//
// canonicalize_doc rebuilds every element and item list, but the rebuilt
// element shares the parse's ATTRIBUTE array, and a map, sequence or array
// node is the parse's own: the passes write through those — a datetime or
// time attribute's spelling (canonicalize_datetimes), a ref attribute's
// renamed target (canonicalize_ids), an annotated attribute's dtype
// (canonicalize_annotations), a collection's order and items. A scalar or text
// item is replaced in the rebuilt list, never written through. So: no prolog,
// and only elements (without anchor, merge, id, body ref, data type, table or
// a prefixed name), text and scalars, whose attributes are not refs, are not
// namespace declarations or prefixed, and whose string values carry no type
// and are neither times nor datetimes in a spelling the datetime pass moves
// (cx-core-data#74: a number typed inline, as the reader types `seq=1`, is
// written by no pass). Conservative: anything else answers false and is parsed
// again, as before.
// The sentences above describe the passes before cx-core-data#91 (a): they now copy a
// collection value they change instead of writing it (canonical_leaves_value_test.v),
// so this bar is stricter than the passes need. Widening it, and handing the parse
// back for every input, is a follow-up on #91, not part of it.
fn canonical_passes_leave_parse(d Document) bool {
	if d.prolog.len > 0 {
		return false
	}
	for n in d.elements {
		if !canonical_pass_inert(n) {
			return false
		}
	}
	return true
}

// canonical_pass_inert is canonical_pass_inert_as without decimals: the bar the one-parse path keeps
// (canonical_passes_leave_parse, cx-platform-store#17 — its test re-parses a decimal attribute).
fn canonical_pass_inert(n Node) bool {
	return canonical_pass_inert_as(n, false)
}

// canonical_pass_inert_as reports whether the strict-canonical passes write none of `n`'s own parts;
// `decimals`: a decimal attribute whose image is canonical counts as inert (the node lane's bar,
// cx-core-data#94).
fn canonical_pass_inert_as(n Node, decimals bool) bool {
	match n.kind() {
		.text_node, .scalar_node {
			return true
		}
		.element {
			e := n.element()
			// cx-core-data#82: an accessor's `none` is an allocation, so an
			// element without metadata asks none of them
			if e.name.contains(':') || !isnil(e.table) || (!isnil(e.meta)
				&& (e.anchor() != none || e.merge() != none || e.id() != none
				|| e.body_ref() != none || e.data_type() != none)) {
				return false
			}
			for a in e.attrs {
				if a.is_ref || a.name == 'xmlns' || a.name.contains(':') {
					return false
				}
				if a.value.is_string() {
					// cx-core-data#94: a decimal is written by no pass — the reader
					// normalized its image (normalize_decimal_token) and the emitter
					// alone spells it bare or glued (cx_attr_scalar; canonical.md
					// §2.5) — so one whose image is canonical is inert; a built one
					// whose image is not (`+1.50`) re-parses to another image
					if decimals && a.has_dtype && a.dtype == .decimal_type && isnil(a.meta) {
						if !decimal_token_is_canonical(a.value.string_value()) {
							return false
						}
						continue
					}
					// cx-core-data#101: an atom is written by no pass — the emitter
					// alone spells it `:name` (cx_attr_scalar_parts) — so one whose
					// name re-reads as that atom ([L40], not a reserved word) is
					// inert; a built one that would not (`a b`, `:true`) is the
					// text lane's, which refuses it
					if a.has_dtype && a.dtype == .atom_type && isnil(a.meta) {
						an := a.value.string_value()
						if !is_atom_name(an) || an in ['true', 'false', 'null'] {
							return false
						}
						continue
					}
					// https://github.com/cx-home/cx-private/issues/2169: a string the reader
					// typed inline (a date, a datetime, a time, a bigint, bytes, a duration,
					// a period) is written by no pass when its image is already the
					// canonical one — the datetime pass below moves only a datetime or a
					// time that is not, and the emitter alone writes the ascription the
					// annotation pass would keep, the same bytes as over a re-read (the
					// corpus identity, nhd_check). Any other typed string, and an ascription
					// carried in metadata (`x::string='a'`, the annotation pass's to judge),
					// is the text lane's.
					if a.has_dtype {
						if a.dtype !in [.date_type, .datetime_type, .time_type, .bigint_type,
							.bytes_type, .duration_type, .period_type] {
							return false
						}
					} else if !isnil(a.meta) && a.data_type() != none {
						return false
					}
					sv := a.value.string_value()
					// cx-core-data#74: a datetime already in its canonical spelling
					// is not written (canonical_dt_nodes writes only a moved one); a
					// time likewise (canonical_time_text)
					// https://github.com/cx-home/cx-core-code/issues/422 S1: asked in place, nothing built
					if (is_datetime(sv) && dt_spelling_moves(sv)) || time_spelling_moves(sv) {
						return false
					}
				} else if !a.has_dtype && a.data_type() != none {
					// a sized numeric's pooled type name: conservative
					return false
				}
				// cx-core-data#74: a number, bool or null — typed inline as the
				// reader types `seq=1`, or untyped — is written by no pass
			}
			for it in e.items {
				if !canonical_pass_inert_as(it, decimals) {
					return false
				}
			}
			return true
		}
		else {
			return false
		}
	}
}

// canonical_emit_direct reports, for a node canonical_pass_inert admits,
// whether cx_canonical_doc_text over it is exactly emit_cx over it, LF-trimmed
// (cx-core-data#81): every element carries no metadata and no table (so
// canonicalize_doc rebuilds each as it stands and canonicalize_annotations has
// no ascription to strip), no scalar item is a date-time or a time
// (canonicalize_datetimes respells those), and no float is NaN or infinite
// (reject_nonfinite_floats refuses those, and the node lane answers none).
// canonical_pass_inert has already ruled out every namespace, id, reference,
// anchor, merge, collection and typed or moved string attribute. Conservative:
// anything else answers false, and the passes run.
fn canonical_emit_direct(n Node) bool {
	match n.kind() {
		.text_node {
			return true
		}
		.scalar_node {
			k := n.scalar_kind()
			if k == .datetime_type || k == .time_type {
				return false
			}
			s := n.scalar_node()
			return !(s.value.is_float() && !cx_f64_is_finite(s.value.float_value()))
		}
		.element {
			e := n.element()
			if e.meta != unsafe { nil } || e.table != unsafe { nil } {
				return false
			}
			for a in e.attrs {
				if a.value.is_float() && !cx_f64_is_finite(a.value.float_value()) {
					return false
				}
			}
			for it in e.items {
				if !canonical_emit_direct(it) {
					return false
				}
			}
			return true
		}
		else {
			return false
		}
	}
}

// cx_node_hash_doc is the node lane of cx_text_hash_doc (cx-core-data#74): the
// Tier-1 address and the strict-canonical bytes of a BUILT node, without
// rendering it and re-parsing the rendering. It answers only when the
// strict-canonical passes write none of the node's own parts
// (canonical_pass_inert): then they run over the caller's node as it stands,
// leave it unchanged, and the bytes are those the text lane computes from the
// node's lossless emission — cx_text_hash(emit_cx(Document{elements: [n]})),
// byte for byte (node_hash_doc_test.v checks the identity over the corpus'
// nodes). Any other node answers none, and the caller takes the text lane.
// The canonical bytes end with the one trailing LF the address covers.
pub fn cx_node_hash_doc(n Node) ?(string, string) {
	if !canonical_pass_inert_as(n, true) {
		return none
	}
	// cx-core-data#81: where no pass can write anything at all, the bytes are
	// the node's own emission, and the passes (which rebuild and walk every
	// element) are skipped
	canon := if canonical_emit_direct(n) {
		// emit_cx's lane for a one-element document (cx_write_doc: the node,
		// its trailing newline run trimmed), into a builder sized for a record
		// rather than emit_cx's 4 KiB, with the one LF the address covers. The
		// node is written as it stands: no Document and no one-node list are
		// made for it (cx-platform-store#26: that list was a typed allocation
		// per put in put-docs' prep)
		mut b := strings.new_builder(256)
		cx_emit_node(n, 0, false, mut b)
		sb_trim_trailing_nl(mut b, 0)
		b.write_u8(`\n`)
		b.str()
	} else {
		cx_canonical_doc_text(Document{ elements: [n] }) or { return none } + '\n'
	}
	// the digest reads the bytes in place (a string is immutable; no copy)
	digest := sha256.sum256(unsafe { canon.str.vbytes(canon.len) })
	return cx_default_address_of(digest), canon
}

// cx_default_address_of is cx_tag_address(cx_default_hash_algo, digest.hex())
// written as one string: the tag, the colon and the digest's lowercase hex,
// with no hex string and no interpolation between (cx-platform-store#26: the
// node lane names every put of a put-docs batch).
fn cx_default_address_of(digest []u8) string {
	tag := cx_default_hash_algo
	n := tag.len + 1 + digest.len * 2
	unsafe {
		mut buf := malloc_noscan(n + 1)
		vmemcpy(buf, tag.str, tag.len)
		buf[tag.len] = `:`
		mut j := tag.len + 1
		for x in digest {
			buf[j] = '0123456789abcdef'[x >> 4]
			buf[j + 1] = '0123456789abcdef'[x & 15]
			j += 2
		}
		buf[n] = 0
		return tos(buf, n)
	}
}

// cx_text_hash_algo returns the lowercase hex digest of the strict
// canonical text bytes under the named algorithm — one of `sha256`,
// `sha384`, `sha512`, `blake3`. Unlike a single fixed digest, callers
// that advertise a configurable hash algorithm (e.g. the journal chain,
// std-lib/journal §4.2) MUST produce a genuinely DIFFERENT digest per
// algo, or the algorithm choice is a lie and tamper-evidence is hollow
// (sha256 and sha512 of the same bytes must not collide in length or
// value). An unknown algo is an error (the caller maps it to its domain
// code, e.g. CXER4607). sha256 is byte-identical to `cx_text_hash`.
pub fn cx_text_hash_algo(input string, algo string) !string {
	canonical := cx_text_canonical(input)!
	b := canonical.bytes()
	// I1 stream 19 (L35): ONE registry, multiformats names. The legacy
	// private spellings (`sha256`, `b3`) are gone — fail-loud, no
	// dual-accept (the registry error names the valid rows).
	hex := match algo {
		'sha2-256' { sha256.sum256(b).hex() }
		'sha2-384' { sha512.sum384(b).hex() }
		'sha2-512' { sha512.sum512(b).hex() }
		'blake3'   { blake3.sum256(b).hex() }
		else {
			return error('unrecognized hash algorithm `${algo}` — registry: sha2-256 (default), sha2-384, sha2-512, blake3 (cx-err:CXER0131)')
		}
	}
	return cx_tag_address(algo, hex)
}

// cx_text_eq returns true iff the strict canonical of `a` equals the
// strict canonical of `b` (byte-identical, not just data-equivalent —
// per the canonical-form spec, byte-identity *is* data equivalence).
pub fn cx_text_eq(a string, b string) !bool {
	ca := cx_text_canonical(a)!
	cb := cx_text_canonical(b)!
	return ca == cb
}

// cx_data_bin_hash returns the lowercase hex SHA-256 of the strict
// canonical text bytes of a CXCol binary input. Compression-invariant
// per spec/03-approved/core/data-bin.md §3.12.2: row groups wrapped in body-tag 0x90
// are decompressed by parse_data_bin, the resulting Document is run
// through the same canonical pipeline as cx_text_hash, and the
// canonical text bytes are hashed. zstd-1 / zstd-19 / plain
// encodings of the same logical table produce identical hashes
// because parse_data_bin yields the same Document for each, and
// canonical text is a function of Document content only.
//
// HH1 — closes the §3.12.2 promise that was documented but unwired.
// The pipeline composes the chunked decoder (which
// already decompresses 0x90 wrappers internally) with the existing
// canonical pipeline, so no new decompression code path lands; the
// surface is purely an entry-point composition.
pub fn cx_data_bin_hash(input []u8) !string {
	doc := parse_data_bin(input)!
	// I1: compose the SAME per-document pipeline as cx_text_hash — §3.12.2
	// promises identical treatment, and the lane had drifted (it was
	// missing the datetime + annotation passes and the W-14 trailing LF,
	// so the same logical document hashed differently through data-bin).
	canonical_text := cx_canonical_doc_text(doc)! + '\n'
	digest := sha256.sum256(canonical_text.bytes())
	return cx_tag_address(cx_default_hash_algo, digest.hex())
}

// canonicalize_doc returns a new Document with presentation-only
// nodes stripped: Comment, CXDirective, XMLDecl, BlockContent. RawText
// `[# … #]` is content and is PRESERVED (I1 W-5).
// Anchor/merge metadata on Elements is also dropped (v0 — see note at
// top of file).
fn canonicalize_doc(d Document) Document {
	mut new_prolog := []Node{cap: d.prolog.len}
	for n in d.prolog {
		if keep := canonicalize_node(n) {
			new_prolog << keep
		}
	}
	mut new_elements := []Node{cap: d.elements.len}
	for n in d.elements {
		if keep := canonicalize_node(n) {
			new_elements << keep
		}
	}
	return Document{
		prolog:   new_prolog
		doctype:  d.doctype
		elements: new_elements
	}
}

// canonicalize_node returns Some(stripped node) if it should be kept,
// None if it should be dropped from the parent's items list.
fn canonicalize_node(n Node) ?Node {
	match n.kind() {
		.comment_node, .cx_directive_node, .xml_decl_node {
			return none
		}
		.raw_text_node {
			// I1 W-5: RawText `[# … #]` is CONTENT, not presentation —
			// stripping it made `[a [#raw#]]` and `[a]` share an address
			// (a data-loss collision). Strict canonical preserves it
			// verbatim per canonical.md §2.10.
			return n
		}
		.block_content_node {
			// BlockContent is presentation; expand its items in place
			// so callers see a flattened list. Since we can't return
			// multiple nodes from one call, drop the wrapper here and
			// let the caller's list-build flatten via canonicalize_items.
			return none
		}
		.element {
			e := n.element()
			mut new_items := []Node{cap: e.items.len}
			for item in e.items {
				if item.is_block_content_node() {
					// Inline BlockContent's items into the parent.
					for inner in item.block_content_node().items {
						if keep := canonicalize_node(inner) {
							new_items << keep
						}
					}
				} else if keep := canonicalize_node(item) {
					new_items << keep
				}
			}
			mut canon := new_element(e.name, ElementMeta{
				// anchor/merge stripped per strict-canonical
				data_type: e.data_type()
				id:        e.id() // preserved; canonicalize_ids renames in document order
				body_ref:  e.body_ref() // preserved; canonicalize_ids rewrites
			}, e.attrs, new_items)
			// Preserve the `:table` block payload — it lives in the
			// pointer-ized `table` field, NOT in `items`, so rebuilding the
			// element without it silently dropped every row (the surviving
			// `::table` data_type then rendered as a bare `[name::table]`).
			if td := e.table_opt() {
				canon = canon.with_table(td)
			}
			return mk_element(canon)
		}
		else {
			// TextNode, ScalarNode, EntityRefNode, AliasNode, PINode,
			// DoctypeDecl, SequenceNode, ArrayNode, MapNode: keep as-is.
			// Collection-literal canonicalization (lex key sort for maps,
			// recursive descent) runs in a dedicated pass —
			// canonicalize_collection_literals below.
			return n
		}
	}
}

// canonicalize_collection_literals rewrites every MapNode in the
// document so its entries appear in lexicographic Unicode order of
// the canonical key serialization + spec/03-approved/core/canonical.md
// §2.11.1. SequenceNode and ArrayNode items keep their source order
// (sequences are flat at parse time per CXDM §1, arrays are nested-
// preserving per §D3). Recurses into element bodies, sequence /
// array / map values, and map values. Idempotent: a map already in
// canonical order produces the same output.
pub fn canonicalize_collection_literals(mut doc Document) {
	canonicalize_collection_nodes(mut doc.prolog)
	canonicalize_collection_nodes(mut doc.elements)
}

// canonicalize_collection_nodes puts every collection value in `nodes` in canonical
// order. `nodes` is canonicalize_doc's own list (the document's, or an element's
// items): an element there is canonicalize_node's rebuild, written in place. A value
// is the caller's (cx-core-data#91): canonical_collection_value never writes it, and
// a value already in canonical order is left as it is, at no cost.
fn canonicalize_collection_nodes(mut nodes []Node) {
	for i := 0; i < nodes.len; i++ {
		n := nodes[i]
		// `mut n is X` smart-cast a COPY here; the accessor aliases, so the
		// element branch takes the copy explicitly before mutating it.
		if n.is_element() {
			mut e := n.element_mut()
			canonicalize_collection_nodes(mut e.items)
			nodes[i] = n
		} else {
			v, changed := canonical_collection_value(n)
			if changed {
				nodes[i] = v
			}
		}
	}
}

// canonical_collection_value is n with every map in it in canonical key order, and
// whether that is a new value. Copy on write (cx-core-data#91): n and everything in
// it are the caller's, so a map that is out of order, or holds a value that is, is
// copied, and so is every sequence, array, map and element on the way down to it;
// everything else is shared with n. Hashing a value never reorders it — a plain map
// and a shape-shared record of the same entries behave alike
// (runtime_representation.md §2).
fn canonical_collection_value(n Node) (Node, bool) {
	match n.kind() {
		.sequence_node {
			if items := canonical_collection_values(n.sequence_node().items) {
				return mk_sequence_node(SequenceNode{
					items: items
				}), true
			}
		}
		.array_node {
			if items := canonical_collection_values(n.array_node().items) {
				return mk_array_node(ArrayNode{
					items: items
				}), true
			}
		}
		.map_node {
			r := canon_map_read(n)
			mut es := []MapEntry{}
			mut copied := false
			for j in 0 .. r.len() {
				v, changed := canonical_collection_value(r.value(j))
				if changed {
					if !copied {
						es = r.entries()
						copied = true
					}
					es[j].value = v
				}
			}
			if !r.in_canonical_order() {
				if !copied {
					es = r.entries()
					copied = true
				}
				es.sort_with_compare(map_entry_cmp)
			}
			if copied {
				return mk_map_node(MapNode{
					es: es
				}), true
			}
		}
		.element {
			// an element inside a collection value: its items are the caller's too
			e := n.element()
			if items := canonical_collection_values(e.items) {
				return mk_element(Element{
					name:  e.name
					attrs: e.attrs
					items: items
					meta:  e.meta
					table: e.table
				}), true
			}
		}
		else {}
	}
	return n, false
}

// canonical_collection_values is items with canonical_collection_value applied to
// each, as a new list, or none when no item changed.
fn canonical_collection_values(items []Node) ?[]Node {
	mut out := []Node{}
	mut copied := false
	for i, it in items {
		v, changed := canonical_collection_value(it)
		if changed {
			if !copied {
				out = items.clone()
				copied = true
			}
			out[i] = v
		}
	}
	if copied {
		return out
	}
	return none
}

// CanonMapRead reads a map's entries for the canonical passes without building
// anything: a plain map's own entries, or a shape-shared record's shape keys and
// its values in place (no entry view, cx-core-data#91). entries() is the one copy,
// made when a pass writes.
struct CanonMapRead {
	es []MapEntry
	sm &ShapedMap = unsafe { nil }
}

fn canon_map_read(n Node) CanonMapRead {
	if n.map_is_shaped() {
		return CanonMapRead{
			sm: n.shaped_map()
		}
	}
	return CanonMapRead{
		es: n.map_node().entries()
	}
}

fn (r CanonMapRead) len() int {
	if !isnil(r.sm) {
		return r.sm.shape.keys.len
	}
	return r.es.len
}

// key is entry j for a key comparison (map_entry_cmp reads the key only).
fn (r CanonMapRead) key(j int) MapEntry {
	if !isnil(r.sm) {
		return r.sm.shape.keys[j]
	}
	return r.es[j]
}

fn (r CanonMapRead) value(j int) Node {
	if !isnil(r.sm) {
		return unsafe { r.sm.vals[j] }
	}
	return r.es[j].value
}

// entries is a copy of the map's entries, the caller's to write.
fn (r CanonMapRead) entries() []MapEntry {
	if !isnil(r.sm) {
		return r.sm.materialized().entries()
	}
	return r.es.clone()
}

fn (r CanonMapRead) in_canonical_order() bool {
	for j := 1; j < r.len(); j++ {
		a := r.key(j - 1)
		b := r.key(j)
		if map_entry_cmp(&a, &b) > 0 {
			return false
		}
	}
	return true
}

// map_entry_cmp implements the canonical-form key ordering rules
// from spec/03-approved/core/canonical.md §2.11.1. The primary sort is by type-tag
// NAME — the ten admissible key kinds are every CXDM scalar kind but
// `atom` (bigint < bool < bytes < date < datetime < decimal < float <
// int < null < string); ties break by lexicographic Unicode order of
// the canonical-string serialization of the key value. Reading the
// order off the tag name is what keeps this correct without a
// hand-kept list: decimal/bigint slotted in by construction when I1
// promoted them to full kinds (#777's spec catch-up trued the
// enumeration, not the rule).
fn map_entry_cmp(a &MapEntry, b &MapEntry) int {
	// RULED: CKEY-1 (cxdm §2.6, canonical.md §2.11.1): every scalar key
	// sorts before every compound key; compound keys sort among themselves
	// by their canonical bytes.
	if a.is_compound() || b.is_compound() {
		if !b.is_compound() {
			return 1
		}
		if !a.is_compound() {
			return -1
		}
		ak := a.key_value.string_value()
		bk := b.key_value.string_value()
		return if ak < bk { -1 } else if ak > bk { 1 } else { 0 }
	}
	a_tag := map_key_type_tag_name(a.key_type)
	b_tag := map_key_type_tag_name(b.key_type)
	if a_tag != b_tag {
		return if a_tag < b_tag { -1 } else { 1 }
	}
	a_key := scalar_value_str(a.key_value)
	b_key := scalar_value_str(b.key_value)
	if a_key < b_key { return -1 }
	if a_key > b_key { return 1 }
	return 0
}

fn map_key_type_tag_name(t ScalarType) string {
	return match t {
		.invalid_type  { panic(invalid_scalar_type_panic('map_key_type_tag_name')) }
		.bool_type     { 'bool' }
		.bytes_type    { 'bytes' }
		.date_type     { 'date' }
		.datetime_type { 'datetime' }
		.float_type    { 'float' }
		.int_type      { 'int' }
		.string_type   { 'string' }
		.null_type     { 'null' }
		.decimal_type  { 'decimal' }
		.bigint_type   { 'bigint' }
		.duration_type { 'duration' }
		.period_type   { 'period' }
		.time_type     { 'time' }
		// Atoms are not valid map keys per
		// spec/03-approved/core/cxdm.md §2.5 closing note. This branch
		// is unreachable for well-formed inputs; we still spell it so
		// the V exhaustive-match rule passes. Reachable only via a
		// programming bug — surface as 'atom' so the diagnostic
		// matches the underlying type tag.
		.atom_type     { 'atom' }
	}
}

// node_hash_block: the most bytes one shared block of NodeHashScratch answers
// holds — the shape NIn.strs_from_native reads strings back in
// (cx-core-code#324): one allocation per block, not one per answer. A w26
// record's answer is ~195 bytes (its canonical text ~120 and its 73-byte
// address, each with a NUL), so a block of 8 KiB is 1 allocation per ~40
// documents (the bar: 3 per 100); 4 KiB was 1 per ~21. Still a small object to
// the collector (vgc_max_small_size 32 KiB).
const node_hash_block = 8192

// NodeHashScratch is cx_node_hash_doc with its working memory held by its
// owner and reused from document to document (cx-platform-store#99 slice 1:
// put-docs' prep calls the node lane once a document, and each call made a
// text builder and its copy, a SHA-256 state and its checksum, and the
// address, ~6 allocations and ~750 B of collected memory a w26 record). The
// scratch holds one builder and one SHA-256 state; the canonical text and the
// address are carved, with their NULs, out of shared pointer-free blocks of
// node_hash_block bytes (malloc_noscan: the collector never scans them;
// a block lives while any answer carved from it is held, and is never written
// again once the next one is taken). Its answers are cx_node_hash_doc's, byte
// for byte (node_hash_scratch_test.v), and so is what it refuses. A node the
// strict-canonical passes must run over (not canonical_emit_direct) takes
// cx_node_hash_doc itself. One scratch serves one thread at a time.
@[heap]
pub struct NodeHashScratch {
mut:
	b    strings.Builder
	h    NhSha256
	blk  &u8 = unsafe { nil }
	left int
pub mut:
	// blocks counts the allocations the answers took (a shared block, or a
	// text over a block's size alone)
	blocks u64
}

// new_node_hash_scratch is a scratch whose builder holds a record's text
pub fn new_node_hash_scratch() &NodeHashScratch {
	return &NodeHashScratch{
		b: strings.new_builder(512)
	}
}

// hash_doc is cx_node_hash_doc(n) — the address and the strict-canonical
// bytes with their one trailing LF, or none — over the scratch's memory.
pub fn (mut s NodeHashScratch) hash_doc(n Node) ?(string, string) {
	if !canonical_pass_inert_as(n, true) {
		return none
	}
	if !canonical_emit_direct(n) {
		return cx_node_hash_doc(n)
	}
	s.b.go_back_to(0)
	cx_emit_node(n, 0, false, mut s.b)
	sb_trim_trailing_nl(mut s.b, 0)
	s.b.write_u8(`\n`)
	tl := s.b.len
	s.h.reset()
	s.h.write(unsafe { &u8(s.b.data) }, tl)
	s.h.finish()
	tag := cx_default_hash_algo
	al := tag.len + 1 + 64
	p := s.take(al + 1 + tl + 1)
	unsafe {
		vmemcpy(p, tag.str, tag.len)
		p[tag.len] = `:`
		mut j := tag.len + 1
		for w in 0 .. 8 {
			x := s.h.h[w]
			for sh := 28; sh >= 0; sh -= 4 {
				p[j] = '0123456789abcdef'[(x >> u32(sh)) & 15]
				j++
			}
		}
		p[al] = 0
		q := p + al + 1
		vmemcpy(q, s.b.data, tl)
		q[tl] = 0
		return p.vstring_literal_with_len(al), q.vstring_literal_with_len(tl)
	}
}

// take answers `need` bytes out of the current block, a new block when it
// holds fewer, or an allocation of their own when they are over a block
fn (mut s NodeHashScratch) take(need int) &u8 {
	s.blocks++
	if need > node_hash_block {
		return unsafe { &u8(malloc_noscan(isize(need))) }
	}
	if need > s.left {
		s.blk = unsafe { &u8(malloc_noscan(isize(node_hash_block))) }
		s.left = node_hash_block
	} else {
		s.blocks--
	}
	p := s.blk
	unsafe {
		s.blk = s.blk + need
	}
	s.left -= need
	return p
}

// NhSha256 is a SHA-256 state written in place (FIPS 180-4): fixed arrays, no
// pointer, reset per document — crypto.sha256's digest allocates its state,
// its padding and its checksum on every sum256.
// Whole blocks go to the CPU's SHA-2 instructions where the build has them
// (nh_sha256_hw.h: every Apple arm64 target), 2 GB/s against the portable
// block's 0.4 (https://github.com/cx-home/cx-platform-connector/issues/55 F1: a
// 4 MB publish hashed for 10.7 of its 26.4 ms); `soft` keeps a state on the
// portable block (nh_sha256_hw_test.v reads both forms against each other).
struct NhSha256 {
mut:
	h    [8]u32
	x    [64]u8
	nx   int
	len  u64
	soft bool
}

#include "@DIR/nh_sha256_hw.h"

fn C.cx_nh_sha256_hw() int
fn C.cx_nh_sha256_blocks_hw(h &u32, p &u8, n usize)

// nh_sha256_hw: this build's block function runs on the CPU's SHA-2 instructions
const nh_sha256_hw = C.cx_nh_sha256_hw() != 0

const nh_sha256_k = [u32(0x428a2f98), 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
	0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
	0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa,
	0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
	0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb,
	0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624,
	0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
	0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb,
	0xbef9a3f7, 0xc67178f2]!

fn (mut d NhSha256) reset() {
	d.h[0] = 0x6a09e667
	d.h[1] = 0xbb67ae85
	d.h[2] = 0x3c6ef372
	d.h[3] = 0xa54ff53a
	d.h[4] = 0x510e527f
	d.h[5] = 0x9b05688c
	d.h[6] = 0x1f83d9ab
	d.h[7] = 0x5be0cd19
	d.nx = 0
	d.len = 0
}

fn (mut d NhSha256) write(p &u8, n int) {
	d.len += u64(n)
	mut i := 0
	for i < n {
		if d.nx == 0 && n - i >= 64 {
			if nh_sha256_hw && !d.soft {
				// every whole block of the rest in one call
				nb := (n - i) >> 6
				unsafe { C.cx_nh_sha256_blocks_hw(&d.h[0], p + i, usize(nb)) }
				i += nb << 6
				continue
			}
			unsafe { d.block(p + i) }
			i += 64
			continue
		}
		d.x[d.nx] = unsafe { p[i] }
		d.nx++
		i++
		if d.nx == 64 {
			d.block(&d.x[0])
			d.nx = 0
		}
	}
}

// finish pads the message and leaves the digest in h (big-endian words)
fn (mut d NhSha256) finish() {
	bits := d.len << 3
	d.x[d.nx] = 0x80
	d.nx++
	if d.nx > 56 {
		for d.nx < 64 {
			d.x[d.nx] = 0
			d.nx++
		}
		d.block(&d.x[0])
		d.nx = 0
	}
	for d.nx < 56 {
		d.x[d.nx] = 0
		d.nx++
	}
	for k in 0 .. 8 {
		d.x[56 + k] = u8(bits >> u64(56 - 8 * k))
	}
	d.block(&d.x[0])
	d.nx = 0
}

@[direct_array_access]
fn (mut d NhSha256) block(p &u8) {
	if nh_sha256_hw && !d.soft {
		C.cx_nh_sha256_blocks_hw(&d.h[0], p, 1)
		return
	}
	mut w := [64]u32{}
	for t in 0 .. 16 {
		unsafe {
			w[t] = (u32(p[4 * t]) << 24) | (u32(p[4 * t + 1]) << 16) | (u32(p[4 * t + 2]) << 8) | u32(p[
				4 * t + 3])
		}
	}
	for t in 16 .. 64 {
		v1 := w[t - 2]
		t1 := ((v1 >> 17) | (v1 << 15)) ^ ((v1 >> 19) | (v1 << 13)) ^ (v1 >> 10)
		v2 := w[t - 15]
		t2 := ((v2 >> 7) | (v2 << 25)) ^ ((v2 >> 18) | (v2 << 14)) ^ (v2 >> 3)
		w[t] = t1 + w[t - 7] + t2 + w[t - 16]
	}
	mut a := d.h[0]
	mut b := d.h[1]
	mut c := d.h[2]
	mut e4 := d.h[3]
	mut e := d.h[4]
	mut f := d.h[5]
	mut g := d.h[6]
	mut h := d.h[7]
	for t in 0 .. 64 {
		s1 := ((e >> 6) | (e << 26)) ^ ((e >> 11) | (e << 21)) ^ ((e >> 25) | (e << 7))
		ch := (e & f) ^ (~e & g)
		t1 := h + s1 + ch + nh_sha256_k[t] + w[t]
		s0 := ((a >> 2) | (a << 30)) ^ ((a >> 13) | (a << 19)) ^ ((a >> 22) | (a << 10))
		maj := (a & b) ^ (a & c) ^ (b & c)
		t2 := s0 + maj
		h = g
		g = f
		f = e
		e = e4 + t1
		e4 = c
		c = b
		b = a
		a = t1 + t2
	}
	d.h[0] += a
	d.h[1] += b
	d.h[2] += c
	d.h[3] += e4
	d.h[4] += e
	d.h[5] += f
	d.h[6] += g
	d.h[7] += h
}
