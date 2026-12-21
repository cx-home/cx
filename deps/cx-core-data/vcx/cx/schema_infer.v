module cx

// ── Corpus shape synthesis — `cx schema infer` (shape_inference.md §8,
// L68; stream 16 W3) ──────────────────────────────────────────────────
//
// Ring 0: documents in, a deterministic `.cxs` out. No evaluator.
//
// The join lattice (normative): identical→identical; int ⊔ float →
// float (the numeric family — the validator already accepts int where
// float is declared); decimal joins only decimal (stream 11's
// no-mixing rule); anything else → `[or …]` — inference NEVER widens
// to string. Observed attr absence → `[opt]`; observed child counts →
// `[card "M..N"]`; a body absent in some occurrences → `[opt]`.
//
// Determinism contract: the same corpus yields byte-identical output
// (attrs/elems/types sorted by name, or-members sorted, no timestamps),
// so the inferred schema's content-hash is a stable E2 identity.
// Emitted schemas are mode=open (they describe what was seen); sampling
// is full-corpus by default — bounded sampling is opt-in and records
// its provenance as a header attribute (identity-bearing, but corpus-
// determined, so the contract holds).

pub struct SchemaInferOpts {
pub mut:
	// 0 = full corpus (the default). N>0 = infer from the first N
	// documents only; the header records `sample="N/TOTAL"`.
	sample int
	// rule 9 (cx-private#697): 0 = no enums (the default); N>0 = a string-
	// or atom-typed position with D <= N distinct values over >= 2D
	// observations gains `[enum …]`.
	enums int
	// rule 2: the root type's name for a VALUE-rooted corpus ('' = `document`).
	root string
}

// infer_enum_cap bounds the distinct values a position remembers for rule 9;
// past it the position is simply not an enum candidate.
const infer_enum_cap = 1024

// InferShape is the recursive join accumulator: scalar members plus at
// most one joined shape per container axis. Containers join item-wise
// (arr ⊔ arr joins the items), never textually.
@[heap]
struct InferShape {
mut:
	scalars  []string
	has_list bool
	list_it  &InferShape = unsafe { nil }
	has_seq  bool
	seq_it   &InferShape = unsafe { nil }
	has_map  bool
	map_key  &InferShape = unsafe { nil }
	map_val  &InferShape = unsafe { nil }
	// rule 6 (cx-private#697): a string-keyed Map read as a record — one
	// joined shape per field, the count of maps that carried it, and the
	// count of maps observed at this position.
	has_rec    bool
	rec_fields map[string]&InferShape
	rec_seen   map[string]int
	rec_obs    int
	// rule 9: the string / atom values observed here (capped), and how many.
	vals     map[string]int
	val_obs  int
	val_over bool
}

fn (mut s InferShape) note_value(spelled string) {
	s.val_obs++
	if s.val_over {
		return
	}
	if spelled !in s.vals && s.vals.len >= infer_enum_cap {
		s.val_over = true
		return
	}
	s.vals[spelled]++
}

fn (mut s InferShape) add_scalar(name string) {
	if name == '' {
		return
	}
	if name !in s.scalars {
		s.scalars << name
	}
	// int ⊔ float → float (the one collapsing join; decimal never
	// collapses — it stays its own member).
	if 'int' in s.scalars && 'float' in s.scalars {
		s.scalars = s.scalars.filter(it != 'int')
	}
}

fn (mut s InferShape) join_node(n Node) {
	s.join_node_rec(n, false)
}

// join_node_rec joins one value; `rec` reads a string-keyed Map as a record
// (rule 6 — value-rooted corpora and table rows).
fn (mut s InferShape) join_node_rec(n Node, rec bool) {
	if rec && n.kind() == .map_node && infer_map_is_record(n) {
		if !s.has_rec {
			s.has_rec = true
		}
		s.rec_obs++
		for entry in n.map_node().entries() {
			k := scalar_value_str(entry.key_value)
			if k !in s.rec_fields {
				s.rec_fields[k] = &InferShape{}
			}
			mut fs := s.rec_fields[k] or { continue }
			fs.join_node_rec(entry.value, rec)
			s.rec_seen[k] = (s.rec_seen[k] or { 0 }) + 1
		}
		return
	}
	match n.kind() {
		.scalar_node {
			sn := n.scalar_node()
			s.add_scalar(scalar_type_name(sn.data_type))
			if sn.data_type == .string_type || sn.data_type == .atom_type {
				pre := if sn.data_type == .atom_type { ':' } else { '' }
				s.note_value(pre + scalar_value_str(sn.value))
			}
		}
		.text_node {
			s.add_scalar('string')
			s.note_value(n.text_node().value)
		}
		.array_node {
			if !s.has_list {
				s.has_list = true
				s.list_it = &InferShape{}
			}
			mut it := unsafe { s.list_it }
			for item in n.array_node().items {
				it.join_node_rec(item, rec)
			}
		}
		.sequence_node {
			if !s.has_seq {
				s.has_seq = true
				s.seq_it = &InferShape{}
			}
			mut it := unsafe { s.seq_it }
			for item in n.sequence_node().items {
				it.join_node_rec(item, rec)
			}
		}
		.map_node {
			if !s.has_map {
				s.has_map = true
				s.map_key = &InferShape{}
				s.map_val = &InferShape{}
			}
			mut mk := unsafe { s.map_key }
			mut mv := unsafe { s.map_val }
			for entry in n.map_node().entries() {
				mk.add_scalar(entry.key_kind())
				mv.join_node_rec(entry.value, rec)
			}
		}
		else {}
	}
}

fn (s &InferShape) is_empty() bool {
	return s.scalars.len == 0 && !s.has_list && !s.has_seq && !s.has_map && !s.has_rec
}

// infer_map_is_record: every key a plain string (rule 6).
fn infer_map_is_record(n Node) bool {
	for e in n.map_node().entries() {
		if e.is_compound() || e.key_kind() != 'string' {
			return false
		}
	}
	return true
}

// enum_clause answers ` [enum …]` when rule 9 makes this position an enum.
fn (s &InferShape) enum_clause(n int) string {
	if n <= 0 || s.val_over || s.vals.len == 0 || s.vals.len > n || s.val_obs < 2 * s.vals.len {
		return ''
	}
	if s.has_list || s.has_seq || s.has_map || s.has_rec || s.scalars.len != 1
		|| s.scalars[0] !in ['string', 'atom'] {
		return ''
	}
	mut ms := s.vals.keys()
	ms.sort()
	return ' [enum ${ms.map(infer_spell_member(it)).join(' ')}]'
}

// infer_spell_member spells an enum member so the schema reads it back as
// the same string (or atom): bare when it is a plain word, quoted otherwise.
fn infer_spell_member(v string) string {
	if v.starts_with(':') {
		return v
	}
	if infer_is_bare_word(v) && v !in ['true', 'false', 'null'] {
		return v
	}
	if v.contains("'") {
		return '"' + v + '"'
	}
	return "'" + v + "'"
}

fn infer_is_bare_word(v string) bool {
	if v.len == 0 || !(v[0].is_letter() || v[0] == `_`) {
		return false
	}
	for c in v {
		if !(c.is_letter() || c.is_digit() || c == `_` || c == `-`) {
			return false
		}
	}
	return true
}

fn infer_field_name(k string) string {
	if infer_is_bare_word(k) {
		return k
	}
	if k.contains("'") {
		return '"' + k + '"'
	}
	return "'" + k + "'"
}

// render yields the type text for the joined shape: one member bare,
// several as a sorted `[or …]`. An empty shape (nothing observed —
// e.g. only empty arrays) renders `any`.
fn (s &InferShape) render() string {
	mut members := s.scalars.clone()
	if s.has_list {
		members << '[list ${s.list_it.render()}]'
	}
	if s.has_seq {
		members << '[seq ${s.seq_it.render()}]'
	}
	if s.has_map {
		members << '[map ${s.map_key.render()} ${s.map_val.render()}]'
	}
	if s.has_rec {
		members << s.render_record(0)
	}
	if members.len == 0 {
		return 'any'
	}
	members.sort()
	if members.len == 1 {
		return members[0]
	}
	return '[or ${members.join(' ')}]'
}

// render_record renders the record accumulator (rule 6): fields sorted,
// `[req]` when every observed map at this position carried the field.
fn (s &InferShape) render_record(enums int) string {
	mut names := s.rec_fields.keys()
	names.sort()
	mut parts := []string{}
	for k in names {
		fs := s.rec_fields[k] or { continue }
		req := if (s.rec_seen[k] or { 0 }) == s.rec_obs { '[req]' } else { '[opt]' }
		parts << '[field ${infer_field_name(k)}::${fs.render_e(enums)}${fs.enum_clause(enums)} ${req}]'
	}
	if parts.len == 0 {
		return '[record]'
	}
	return '[record ${parts.join(' ')}]'
}

// render_e is render() with rule 9 applied inside nested records.
fn (s &InferShape) render_e(enums int) string {
	if enums <= 0 {
		return s.render()
	}
	mut members := s.scalars.clone()
	if s.has_list {
		members << '[list ${s.list_it.render_e(enums)}]'
	}
	if s.has_seq {
		members << '[seq ${s.seq_it.render_e(enums)}]'
	}
	if s.has_map {
		members << '[map ${s.map_key.render()} ${s.map_val.render_e(enums)}]'
	}
	if s.has_rec {
		members << s.render_record(enums)
	}
	if members.len == 0 {
		return 'any'
	}
	members.sort()
	if members.len == 1 {
		return members[0]
	}
	return '[or ${members.join(' ')}]'
}

struct InferAttrAcc {
mut:
	shape &InferShape = unsafe { nil }
	seen  int
}

struct InferTypeAcc {
mut:
	occurrences int
	attrs       map[string]InferAttrAcc
	child_min   map[string]int
	child_max   map[string]int
	body        &InferShape = unsafe { nil }
	body_seen   int
	has_kids    bool
	// rule 8 (cx-private#697): the rows of a table-bearing element, read as
	// records (schema.md §6.1).
	rows        &InferShape = unsafe { nil }
	has_rows    bool
}

// schema_infer synthesizes an open-mode `.cxs` schema from a corpus of
// documents. Every document's top-level elements must share ONE name —
// that name becomes `of=` (mixed roots are refused loudly; a corpus
// with two document kinds is two inference runs).
pub fn schema_infer(docs []Document, opts SchemaInferOpts) !string {
	if docs.len == 0 {
		return error('schema infer: empty corpus (no documents)')
	}
	total := docs.len
	take := if opts.sample > 0 && opts.sample < total { opts.sample } else { total }
	// rule 2 — a VALUE-rooted corpus: every document one top-level value.
	mut value_rooted := 0
	for di in 0 .. take {
		if infer_doc_value(docs[di]) != none {
			value_rooted++
		}
	}
	if value_rooted > 0 {
		if value_rooted != take {
			return error('schema infer: the corpus mixes element-rooted and value-rooted documents (one corpus, one document kind; run infer per kind)')
		}
		return schema_infer_values(docs, take, total, opts)
	}
	mut root := ''
	mut accs := map[string]&InferTypeAcc{}
	mut type_order := []string{}
	for di in 0 .. take {
		doc := docs[di]
		mut saw_root := false
		for n in doc.elements {
			if n.is_element() {
				e := n.element()
				if root == '' {
					root = e.name
				} else if e.name != root {
					return error('schema infer: mixed root elements — saw <${root}> and <${e.name}> (one corpus, one document kind; run infer per kind)')
				}
				saw_root = true
				infer_walk(e, mut accs, mut type_order)
			}
		}
		if !saw_root {
			return error('schema infer: document ${di + 1} has no root element')
		}
	}
	if root == '' {
		return error('schema infer: corpus has no root element')
	}
	// ── Emission (deterministic) ──
	mut sb := []string{}
	sample_attr := if take < total { ' sample="${take}/${total}"' } else { '' }
	sb << '[schema of=${root} mode=open${sample_attr}]'
	mut names := type_order.clone()
	names.sort()
	// Root first, the rest sorted.
	root_acc := accs[root] or { return error('schema infer: internal — root accumulator missing') }
	sb << infer_render_type(root, root_acc, opts.enums)
	for name in names {
		if name == root {
			continue
		}
		acc := accs[name] or { continue }
		sb << infer_render_type(name, acc, opts.enums)
	}
	return sb.join('\n') + '\n'
}

// infer_doc_value answers a document's one top-level VALUE (rule 2), or
// none when it carries an element (or no value, or several).
fn infer_doc_value(doc Document) ?Node {
	mut vals := []Node{}
	for n in doc.elements {
		if n.is_element() {
			return none
		}
		if n.is_comment_node() || n.is_pi_node() || n.is_xml_decl_node() || n.is_cx_directive_node() {
			continue
		}
		vals << n
	}
	if vals.len != 1 {
		return none
	}
	return vals[0]
}

// schema_infer_values is rule 2's value-rooted corpus: `[type ROOT::T]`,
// T joined over every document's value with string-keyed Maps read as
// records (rule 6).
fn schema_infer_values(docs []Document, take int, total int, opts SchemaInferOpts) !string {
	root := if opts.root != '' { opts.root } else { 'document' }
	mut sh := &InferShape{}
	for di in 0 .. take {
		v := infer_doc_value(docs[di]) or { continue }
		sh.join_node_rec(v, true)
	}
	sample_attr := if take < total { ' sample="${take}/${total}"' } else { '' }
	return '[schema of=${root} mode=open${sample_attr}]\n[type ${root}::${sh.render_e(opts.enums)}${sh.enum_clause(opts.enums)}]\n'
}

fn infer_walk(e Element, mut accs map[string]&InferTypeAcc, mut type_order []string) {
	if e.name !in accs {
		accs[e.name] = &InferTypeAcc{
			body: &InferShape{}
		}
		type_order << e.name
	}
	mut acc := accs[e.name] or { return }
	prior := acc.occurrences
	acc.occurrences++
	for a in e.attrs {
		if a.name !in acc.attrs {
			acc.attrs[a.name] = InferAttrAcc{
				shape: &InferShape{}
			}
		}
		mut aa := acc.attrs[a.name] or { continue }
		mut sh := unsafe { aa.shape }
		an := infer_attr_type_name(a)
		sh.add_scalar(an)
		if an == 'string' || an == 'atom' {
			sh.note_value(if an == 'atom' { ':' } else { '' } + scalar_value_str(a.value))
		}
		aa.seen++
		acc.attrs[a.name] = aa
	}
	mut counts := map[string]int{}
	mut body_here := false
	for n in e.items {
		match n.kind() {
			.element {
				ce := n.element()
				counts[ce.name]++
				infer_walk(ce, mut accs, mut type_order)
			}
			.scalar_node, .text_node, .array_node, .sequence_node, .map_node {
				mut b := unsafe { acc.body }
				b.join_node(n)
				body_here = true
			}
			else {}
		}
	}
	// rule 8 — a table-bearing element's rows, as records.
	if !isnil(e.table) {
		if !acc.has_rows {
			acc.has_rows = true
			acc.rows = &InferShape{}
		}
		mut rs := unsafe { acc.rows }
		for r in 0 .. e.table.rows.len {
			rs.join_node_rec(table_row_node(e.table, r), true)
		}
	}
	if counts.len > 0 {
		acc.has_kids = true
	}
	if body_here {
		acc.body_seen++
	}
	// Cardinality bookkeeping: names absent in this occurrence floor to
	// 0; names first seen after occurrence 1 also floor to 0.
	for name, c in counts {
		if name !in acc.child_max {
			acc.child_max[name] = c
			acc.child_min[name] = if prior > 0 { 0 } else { c }
		} else {
			if c > acc.child_max[name] {
				acc.child_max[name] = c
			}
			if c < acc.child_min[name] {
				acc.child_min[name] = c
			}
		}
	}
	for name, _ in acc.child_max {
		if name !in counts {
			acc.child_min[name] = 0
		}
	}
}

fn infer_attr_type_name(a Attribute) string {
	if dt := a.data_type() {
		st := scalar_type_from_name(dt) or { ScalarType.string_type }
		return scalar_type_name(st)
	}
	return match a.value.kind() {
		.int_kind    { 'int' }
		.float_kind  { 'float' }
		.bool_kind   { 'bool' }
		.string_kind { 'string' }
		.null_kind   { 'null' }
	}
}

fn infer_render_type(name string, acc &InferTypeAcc, enums int) string {
	mut parts := []string{}
	mut attr_names := acc.attrs.keys()
	attr_names.sort()
	for an in attr_names {
		aa := acc.attrs[an] or { continue }
		req := if aa.seen == acc.occurrences { '[req]' } else { '[opt]' }
		parts << ' [attr ${an}::${aa.shape.render()}${aa.shape.enum_clause(enums)} ${req}]'
	}
	mut child_names := acc.child_max.keys()
	child_names.sort()
	for cn in child_names {
		parts << ' [elem ${cn} [card "${acc.child_min[cn]}..${acc.child_max[cn]}"]]'
	}
	// A body rule only when body content was observed and the element
	// is not mixed-content (children + body — open mode covers it).
	if acc.body_seen > 0 && !acc.has_kids {
		req := if acc.body_seen == acc.occurrences { '[req]' } else { '[opt]' }
		parts << ' [body ${acc.body.render_e(enums)}${acc.body.enum_clause(enums)} ${req}]'
	}
	if acc.has_rows {
		parts << ' [rows ${acc.rows.render_record(enums)}]'
	}
	if parts.len == 0 {
		return '[${name}]'
	}
	return '[${name}\n' + parts.join('\n') + ']'
}
