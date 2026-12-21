@[has_globals]
module code

import cx

__global (
	// g_cname_probe: count the computed names coerce_computed_name coerces
	// (g_cname_coerced) — a test sets it; off, nothing is written
	// (cx-core-code#471)
	g_cname_probe   bool
	g_cname_coerced u64
)

// Homoiconic dynamic construction — computed names + quasiquote + tree-eval.
// Spec: spec/03-approved/core/code.md §6.4.2–§6.4.4; spec/03-approved/stdlib/cx.md §3.4.
//
// Three pillars:
//   1. Computed names — [?element]/[?attr]/[?entry]/[?name] (name coercion §6.4.2.1).
//   2. Quasiquote     — [?quote]/[?unquote]/[?splice] (eager, two-color hygiene §6.4.3).
//   3. Tree-eval      — [?eval] / cx:eval-tree, reusing the cx:eval sandbox (§6.4.4).
//
// The quoted value is a CXDM data tree: a cx.ProgramNode is *lifted* to a cx.Node
// tree (program_node_to_data_q) and *lowered* back (data_to_program_node) for
// [?eval] — there is no parse step, so CXER4100 is structurally unreachable
// (the §0.1 thesis).
//
// NOTE (V cgen): the lift functions build children via explicit `wrap_cx` /
// `wrap_cx_attr` / `<<` appends, NEVER inline `[fn()!]` array literals — the
// latter trips V's type_default_impl recursion on the recursive cx.Node
// sumtype (cgen.v:10636 "maximum levels of nesting").

const dc_ok_sentinel_name = '__cx_dc_ok__'

fn is_err_node(n cx.Node) bool {
	return is_err_value(n)
}

fn empty_seq_node() cx.Node {
	return cx.mk_element(cx.Element{ name: seq_marker_name })
}

fn is_empty_seq_node(n cx.Node) bool {
	if n.is_scalar_node() {
		return n.scalar_value().is_null()
	}
	if n.is_array_node() {
		return n.array_items().len == 0 // cx-examples#249: the compact array value
	}
	if n.is_map_node() {
		return n.map_node().len() == 0
	}
	if n.is_element() {
		n_el := n.element()
		if n_el.name == seq_marker_name || n_el.name == arr_marker_name
		   || n_el.name == '' {
			return n_el.items.len == 0
		}
	}
	return false
}

// is_content_sequence_value reports whether an evaluated body item is a
// SEQUENCE value for the R-A1 construction rule: a node-set / sequence
// wrapper, a raw SequenceNode, or a lazy IteratorNode. Arrays and maps
// are single values — legal children — and are deliberately excluded.
// content_seq_refusal is the R-A1 refusal an element form raises when an
// operand-produced sequence would become plain element content (after
// operator/builtin dispatch has declined to consume it as an argument).
fn content_seq_refusal(el_name string, n_members int, first_member string) EvalError {
	head := if first_member == '' { '' } else { '; first member [${first_member} …]' }
	return EvalError{
		code:    'cx-err:CXER0100'
		message: 'a sequence value (${n_members} members) cannot be element content — adopt its members with [?splice EXPR] (in [${el_name} …]${head}; code.md §6.4.1, #847-1a)'
	}
}

// content_seq_first_member names the first member of an offending sequence
// value for the refusal diagnostic (empty when it has no element head).
fn content_seq_first_member(n cx.Node) string {
	mut first := ?cx.Node(none)
	if n.is_element() {
		n_el := n.element()
		if n_el.items.len > 0 {
			first = n_el.items[0]
		}
	} else if n.is_sequence_node() {
		n_seq := n.sequence_node()
		if n_seq.items.len > 0 {
			first = n_seq.items[0]
		}
	}
	if f := first {
		if f.is_element() {
			f_el := f.element()
			return f_el.name
		}
	}
	return ''
}

fn is_content_sequence_value(n cx.Node) bool {
	if n.is_element() {
		n_el := n.element()
		return n_el.name == '' || n_el.name == seq_marker_name
	}
	if n.is_sequence_node() {
		return true
	}
	if n.is_iterator_node() {
		return true
	}
	return false
}

fn content_sequence_len(n cx.Node) int {
	if n.is_element() {
		n_el := n.element()
		return n_el.items.len
	}
	if n.is_sequence_node() {
		n_seq := n.sequence_node()
		return n_seq.items.len
	}
	if n.is_iterator_node() {
		return iterate(n).len
	}
	return 0
}

fn seq_items(n cx.Node) ([]cx.Node, bool) {
	if n.is_array_node() {
		return n.array_items(), true // cx-examples#249: the compact array value
	}
	if n.is_element() {
		n_el := n.element()
		if n_el.name == seq_marker_name || n_el.name == arr_marker_name || n_el.name == '' {
			return n_el.items, true
		}
	}
	return []cx.Node{}, false
}

// splice_members is `[?splice E]`'s adoption predicate (RULED: 1367-a). It
// admits every kind the R-A1 refusal predicate names — is_content_sequence_value
// above refuses a raw `SequenceNode` and a lazy `IteratorNode` as element
// content and tells the author to "adopt its members with [?splice EXPR]", so
// `[?splice]` must adopt exactly those. A lazy iterator is forced here, which
// is the same force `[$last]`/`[$tail]` already apply (the eager path was
// already adopting — program-collection-kind-002 pins it). The array marker
// comes from seq_items, which `[?splice]` has adopted since #1223.
fn splice_members(n cx.Node) ([]cx.Node, bool) {
	if n.is_sequence_node() {
		n_seq := n.sequence_node()
		return n_seq.items, true
	}
	if n.is_iterator_node() {
		return iterate(n), true
	}
	return seq_items(n)
}

// computed_name_plain answers the name of a computed element or attribute
// name that coerce_computed_name would take unchanged — a scalar holding a
// string or atom whose text has no edge space, is a valid NCName and is not
// true / false / null — without the trimmed copy and the new string node
// coerce_computed_name makes; none sends every other value (and every
// refusal) to coerce_computed_name. A constant `[?attr 'name' …]` paid both
// on every build (cx-core-code#471: ten attributes, ten copies and ten nodes).
@[direct_array_access]
fn computed_name_plain(v cx.Node) ?string {
	if !v.is_scalar_node() {
		return none
	}
	sv := v.scalar_value()
	if sv.kind() != .string_kind {
		return none
	}
	name := sv.string_value()
	if !is_valid_atom_name(name) {
		// an edge space, an empty name and every non-NCName go the long way
		return none
	}
	if name.len <= 5 && (name == 'true' || name == 'false' || name == 'null') {
		return none
	}
	return name
}

fn coerce_computed_name(v cx.Node, position string) cx.Node {
	if g_cname_probe {
		g_cname_coerced++
	}
	if is_empty_seq_node(v) {
		if position == 'rename' {
			return mk_err('cx-err:CXER0236', '[rename] name must be non-empty')
		}
		return empty_seq_node()
	}
	mut name := ''
	mut is_scalar := false
	mut scalar_is_string_or_atom := false
	if v.is_scalar_node() {
		sv := v.scalar_value()
		match sv.kind() {
			.string_kind {
				is_scalar = true
				name = sv.string_value()
				scalar_is_string_or_atom = true
			}
			else {
				is_scalar = true
				name = cx.scalar_value_str_public(sv)
				scalar_is_string_or_atom = false
			}
		}
	} else if v.is_text_node() {
		v_txt := v.text_node()
		is_scalar = true
		name = v_txt.value
		scalar_is_string_or_atom = true
	}
	if !is_scalar {
		return mk_err('cx-err:CXER0235', 'computed ${position} name must be a scalar')
	}
	if position == 'entry' {
		return cx.mk_string(name)
	}
	name = name.trim_space()
	if !scalar_is_string_or_atom || !is_valid_atom_name(name)
	   || name == 'true' || name == 'false' || name == 'null' {
		return mk_err('cx-err:CXER0236', 'computed ${position} name "${name}" is not a valid NCName')
	}
	return cx.mk_string(name)
}

fn coerce_entry_key(v cx.Node) (string, cx.Node, bool) {
	coerced := coerce_computed_name(v, 'entry')
	if is_err_node(coerced) {
		return '', coerced, true
	}
	if coerced.is_scalar_node() {
		k := coerced.scalar_value()
		if k.is_string() {
			return k.string_value(), empty_seq_node(), false
		}
	}
	return '', empty_seq_node(), false
}

// seq_offenders collects the member counts of operand-produced sequence
// values found in body position. The CALLER decides their fate: an element
// form that dispatches as an operator/builtin consumes them as ARGUMENTS
// (legal — `[sum $doc/line/@price]`); a form that falls through to plain
// element construction refuses per R-A1 (#847-1a).
// graft_body_member places ONE multi-sibling contribution — a [?splice]
// member or a [?for] yield — into the element under construction. An
// ATTRIBUTE NODE (what `[$attrs]` answers, RULED: 1222-a) joins the
// element's ATTRIBUTES; every other node is content, exactly as before.
//
// This is what makes `[?element [$name $e] [?splice [$attrs $e]] …]`
// reconstruct the element `[$attrs]` read, and therefore what makes generic
// all-but-one attribute rewriting expressible: the nodes go back where they
// came from. The discriminator is the reserved `cx:attr` tag a program
// cannot author (attribute_from_attribute_node), so no data element anybody
// can write changes its reading.
fn graft_body_member(g cx.Node, mut items []cx.Node, mut cx_attrs []cx.Attribute) {
	if a := attribute_from_attribute_node(g) {
		cx_attrs << a
		return
	}
	items << g
}

// dc_reserve_body sizes an element body's buffers once for a multi-sibling
// contribution `members` at form `idx` — its attribute nodes (`[$attrs $e]`,
// RULED: 1222-a) in the attributes, the rest in the items plus one item for each
// form after it — instead of letting the pushes double them from the form count:
// a 16-member [?splice] grew 1, 2, 4, 8, 16, 32 Nodes, and the reconstruction
// idiom `[?element [$name $e] [?splice [$attrs $e]] …]` regrew the attributes
// past the literal ones (2.4 KB of a served publish), every outgrown buffer
// garbage (cx-core-code#399 P4). The tag test is an upper bound on what
// attribute_from_attribute_node accepts, so neither reserve is short of what
// graft_body_member places. It answers whether no member carries the tag: every
// one is then content, appended at once (dc_graft_members).
fn dc_reserve_body(mut items []cx.Node, mut cx_attrs []cx.Attribute, members []cx.Node, idx int, nforms int) bool {
	if members.len < 2 {
		return false
	}
	mut nattr := 0
	for g in members {
		if g.is_element() && g.element_head().name == attribute_node_tag {
			nattr++
		}
	}
	need := items.len + (members.len - nattr) + (nforms - idx - 1)
	if members.len - nattr >= 2 && items.cap < need {
		mut grown := []cx.Node{cap: need}
		grown << items
		unsafe {
			items = grown
		}
	}
	aneed := cx_attrs.len + nattr
	if nattr >= 2 && cx_attrs.cap < aneed {
		mut agrown := []cx.Attribute{cap: aneed}
		agrown << cx_attrs
		unsafe {
			cx_attrs = agrown
		}
	}
	return nattr == 0
}

// dc_graft_members places a multi-sibling contribution's members, in order: as one
// append when none is an attribute node (a page of 200 rows was tested twice and
// pushed a member at a time; https://github.com/cx-home/cx-core-code/issues/455),
// else each by graft_body_member
fn dc_graft_members(mut items []cx.Node, mut cx_attrs []cx.Attribute, members []cx.Node, idx int, nforms int) {
	if dc_reserve_body(mut items, mut cx_attrs, members, idx, nforms) {
		items << members
		return
	}
	for g in members {
		graft_body_member(g, mut items, mut cx_attrs)
	}
}

fn eval_dc_body_items(prog_items []cx.ProgramNode, mut items []cx.Node, mut cx_attrs []cx.Attribute, mut env MatchEnv, el_name string, mut seq_offenders []int, mut seq_offender_heads []string) !cx.Node {
	for idx, it in prog_items {
		if it is cx.ProgramDirective {
			match it.name {
				'attr' {
					if it.slots().len != 2 {
						return dir_refusal('cx-err:CXER0100', '[?attr] requires NAME and VALUE')
					}
					name_raw := eval_node(it.slots()[0].value, mut env)!
					if is_err_node(name_raw) {
						return name_raw
					}
					mut aname := computed_name_plain(name_raw) or { '' }
					if aname.len == 0 {
						name_node := coerce_computed_name(name_raw, 'attr')
						if is_err_node(name_node) {
							return name_node
						}
						if is_empty_seq_node(name_node) {
							continue
						}
						aname = name_node.scalar_value().string_value()
					}
					val_node := eval_node(it.slots()[1].value, mut env)!
					if is_err_node(val_node) {
						return val_node
					}
					sv, dt := construction_attr_value(aname, it.slots()[1].value, val_node)!
					cx_attrs << cx.new_attribute(aname, sv, cx.AttributeMeta{ data_type: dt })
					continue
				}
				'splice' {
					// a comprehension written in the splice answers a block this
					// body alone reads (g_for_fresh): its members copied, the block
					// is the thread's spare for the next one, as a compiled call's
					// argument gives it back (lever 8) — a page of 200 rows made
					// 6 KB of garbage (cx-core-code#455)
					sd := cx.ProgramDirective(it)
					from_for := splice_of_for(sd)
					if from_for {
						g_for_fresh = unsafe { nil }
					}
					grafted := eval_splice_value(sd, mut env)!
					mut own_seq := unsafe { voidptr(nil) }
					if from_for {
						if !isnil(g_for_fresh) && grafted.is_element()
							&& voidptr(grafted.element()) == g_for_fresh {
							own_seq = g_for_fresh
						}
						g_for_fresh = unsafe { nil }
					}
					if is_err_node(grafted) {
						return grafted
					}
					gitems, is_seq := splice_members(grafted)
					if is_seq {
						dc_graft_members(mut items, mut cx_attrs, gitems, idx, prog_items.len)
						if !isnil(own_seq) {
							seq_spare_give(own_seq)
						}
					} else if is_empty_seq_node(grafted) {
					} else {
						graft_body_member(grafted, mut items, mut cx_attrs)
					}
					continue
				}
				'unquote' {
					uv := eval_unquote_value(it, mut env)!
					if is_err_node(uv) {
						return uv
					}
					if is_empty_seq_node(uv) {
						continue
					}
					items << uv
					continue
				}
				'for' {
					// R-A1 (2026-08-25): [?for] in a multi-sibling slot is a
					// MULTI-SIBLING CONTRIBUTOR — one sibling per [yield],
					// the directive's defined contribution (not a value
					// being auto-spliced). An empty comprehension
					// contributes nothing.
					fv := eval_node(it, mut env)!
					if is_err_node(fv) {
						return fv
					}
					fitems := iterate(fv)
					dc_graft_members(mut items, mut cx_attrs, fitems, idx, prog_items.len)
					continue
				}
				else {}
			}
		}
		if it is cx.ProgramForComp {
			// R-A1 (2026-08-25): a for-comprehension in a multi-sibling slot
			// is a MULTI-SIBLING CONTRIBUTOR — one sibling per [yield], the
			// directive's defined contribution (not a value auto-spliced).
			// An empty comprehension contributes nothing.
			fv := eval_node(it, mut env)!
			if is_err_node(fv) {
				return fv
			}
			fitems := iterate(fv)
			dc_graft_members(mut items, mut cx_attrs, fitems, idx, prog_items.len)
			continue
		}
		// RULED 1311 (a), 2026-09-05 — A BARE WORD IN A DATA BODY DOES NOT READ
		// A BINDING.
		//
		// `[?let [= $x 5] [wrapper x]]` built `[wrapper 5]`. §6.3b specifies a
		// bare DEF reference ("the definition's name in value position, bare
		// (`double`) or sigilled (`$double`)") and §6.5 makes a bare word in
		// head position a data element; NOTHING specified a bare word reading a
		// binding. So one word meant three different things by position — the
		// binding's value here, the string as an attribute value (BC-1 /
		// [L25a]), the word itself for a builtin name — and a `[?let]` upstream
		// silently rewrote an unrelated document's content, which is the §1.3
		// data/program seam breaking on the environment.
		//
		// `$x` reads identically and is the form §12.2.3 prefers. The DEF
		// reading is deliberately untouched: it is specified, and `run.md`
		// §4.1's closures-in-data registry is built on it.
		//
		// Blast radius, measured before ruling: ONE fixture of ~6,000 — the row
		// in cmd-030 written to document this very behavior. 3,714 stdlib
		// fixtures, 68 module doc-example sets, 750 doc blocks and 22
		// conformance suites: unaffected.
		if it is cx.ProgramCall {
			if !it.explicit_call() && it.args().len == 0 && it.name != ''
			   && env.bind_ptr(it.name) != unsafe { nil }
			   && !head_names_user_def(it.name, env) {
				items << cx.mk_text_node(cx.TextNode{ value: it.name })
				continue
			}
		}
		// #1538 — A GLUED BARE RUN IN A DATA BODY IS A BAREWORD, NOT A QUOTED
		// STRING.
		//
		// §9 [L25b] joins a comma-less element body into ONE verbatim prose
		// Text run when a BAREWORD is present, and declines the join when a
		// QUOTED string is — a quoted run is self-delimiting. The lexer's
		// glued-residue run (#935 / #1384) re-scans `world` + `.` as one
		// `.bare_value` token, which `bare_run_literal` materializes as a
		// `.string_lit` when nothing auto-types: the same KIND a quoted literal
		// gets. So `classify_body_value` saw the quoted case and
		// `[prose hello world.]` came back as `[prose 'hello' 'world.']` — two
		// discrete items — while the data reading answered the one run
		// `[prose hello world.]`, at exit 0, for every sentence-final `.`, every
		// dotted run (an address, a release tag) and every glued `ab:c` in the corpus.
		//
		// The kind is restored HERE, in the data-construction body lane and
		// nowhere else, so every EXPRESSION lane keeps its string: `a=0.0.0.0`
		// is the string attribute the data reading gives it (#923 / BC-1),
		// `[@host=0.0.0.0]` tests that string, and a bare run handed to a verb
		// stays a scalar operand. #935's own sentence was "read as the data
		// reading reads the same bytes"; this is the half of it the KIND owed.
		if it is cx.ProgramLiteral {
			if it.kind == .string_lit && it.bare_run() {
				items << cx.mk_text_node(cx.TextNode{ value: it.str_val() })
				continue
			}
		}
		val := eval_node(it, mut env)!
		// R-A1 (#847-1a, ruled 2026-08-18, implemented 2026-08-25): a
		// NON-EMPTY SEQUENCE VALUE never becomes element content — a
		// binding read, call result, or directive result ([?if]/[?let]/…)
		// yielding one refuses loudly, naming [?splice] as the idiom.
		// Arrays and maps are single VALUES and stay legal children; the
		// EMPTY sequence is absence and contributes nothing (null-totality
		// — an absent optional read must not plant a visible `()` child).
		//
		// THE DISCRIMINATOR IS POSITION, NOT VALUE (the #853 literal-err
		// principle): a SOURCE-LITERAL paren sequence written in the body
		// (`[pair (1, 2)]`) is the author explicitly writing the envelope
		// the DATA reading gives those bytes — it constructs the sequence
		// child (cross-parser parity; the settled #587/#847 opaque cells
		// apply to it). Only a sequence produced by an evaluated OPERAND
		// refuses.
		// [break] / [continue] are the [?loop] protocol's POSITIONAL value
		// carriers (§8.15), not documents: every expression contributes
		// exactly ONE value — absence rides as the empty sequence and a
		// sequence value rides whole — or the loop's rebind arity breaks.
		// The R-A1 content rules below do not apply to them.
		is_loop_carrier := el_name == 'continue' || el_name == 'break'
		is_literal_seq := it is cx.ProgramLiteral
			&& (it as cx.ProgramLiteral).kind == .sequence_lit
		if !is_loop_carrier && !is_literal_seq && is_content_sequence_value(val) {
			n_members := content_sequence_len(val)
			if n_members == 0 {
				continue
			}
			// Adopt provisionally and record the offense — the caller
			// refuses ONLY when the form does not dispatch as an
			// operator/builtin consuming this as an argument.
			seq_offenders << n_members
			seq_offender_heads << content_seq_first_member(val)
			items << val
			continue
		}
		// #853 (owner ruling 2026-08-18, "2a") — element construction is
		// OPERAND-CONSUMING for propagation, per code.md §6.4.1 /
		// §9.2: a positional child that EVALUATES to an [err …] propagates
		// instead of being adopted as a child. Before this, a refusal spliced
		// into a document had stopped being a refusal — it no longer
		// short-circuited and `[?match … [case [err …] …]]` could not see it,
		// because by then it was a node in a tree. #853 caught it as a 200 OK
		// with `<err code="…">` serialized into a page.
		//
		// THE DISCRIMINATOR IS THE POSITION, NOT THE VALUE — the same
		// principle as the [?quote] hole half (@ 58df73d5). A SOURCE-LITERAL
		// `[err …]` element is data and stays data, so err-shaped documents
		// remain expressible; keying on "is this value an err" would have
		// passed the headline case and silently made them inexpressible.
		//
		// The position test is the literal HEAD NAME: a `[err …]` written in
		// source is a ProgramLiteral whose name is `err`, and it BUILDS that
		// element. Every other item — a call, a binding read, a directive, a
		// computed-name construction, or a nested literal element whose own
		// construction propagated — is an operand, so an err result
		// propagates. That last case is what makes propagation TRANSITIVE:
		// `[section [div [$concat …]]]` propagates from `div` and then from
		// `section`, so a refusal cannot come to rest at any depth.
		if is_err_node(val) && !is_literal_err_head(it) {
			return val
		}
		// cx-core-code#36 (STREAM-1 reading of code.md §6.4.1, transitive
		// propagation): a COLLECTION the element adopts — a map, an array, a
		// written (…) sequence, literal or computed — carrying a COMPUTED err
		// at collection depth propagates that err, so a refusal cannot come to
		// rest in a document inside a collection either. A WRITTEN `[err …]`
		// member is data (its provenance mark, RULED 1099-a), and a named
		// element member is not descended (an err in one has already
		// propagated out of its construction). Loop carriers carry values
		// positionally and are exempt, as from R-A1.
		if !is_loop_carrier {
			if e := content_adopted_err(it, val) {
				return e
			}
		}
		items << val
	}
	if e := duplicate_attr_refusal(cx_attrs) {
		return e
	}
	return dc_ok_sentinel()
}

// content_adopted_err applies §6.4.1's discriminator — POSITION, not value —
// inside a collection LITERAL the element adopts: a member written as a
// literal `[err …]` head is data, and every other member position (a binding
// read, a call, a directive, a nested element) is an operand whose err
// propagates, as it would standing as the element's own child. A nested
// collection literal recurses. When the members do not align one-to-one with
// the written items (a spread, a contributing [?for], a [?splice], or a
// computed absence contributed nothing), a COMPUTED err still propagates, and
// a written err propagates when more written errs arrived than the literal
// wrote. A computed collection value (a binding read, a call) is judged by
// provenance (content_collection_err).
fn content_adopted_err(it cx.ProgramNode, val cx.Node) ?cx.Node {
	if it is cx.ProgramLiteral {
		if it.kind == .sequence_lit || it.kind == .array_lit || it.kind == .map_lit {
			return content_literal_err(it, val)
		}
	}
	return content_collection_err(val)
}

fn collection_members(n cx.Node) ?[]cx.Node {
	m := meta_unwrap(n)
	if m.is_element() {
		el := m.element()
		if el.name == seq_marker_name || el.name == arr_marker_name {
			return el.items
		}
		return none
	}
	if m.is_sequence_node() {
		return m.sequence_node().items
	}
	if m.is_array_node() {
		return m.array_items()
	}
	if m.is_map_node() {
		mut out := []cx.Node{}
		for ent in m.map_node().entries() {
			out << ent.value
		}
		return out
	}
	return none
}

fn content_literal_err(l cx.ProgramLiteral, val cx.Node) ?cx.Node {
	members := collection_members(val) or { return none }
	mut aligned := members.len == l.items().len
	if aligned {
		for pit in l.items() {
			if literal_for_contributes(pit) {
				aligned = false
				break
			}
			if _ := literal_spread_expr(pit) {
				aligned = false
				break
			}
			if pit is cx.ProgramDirective && pit.name == 'splice' {
				aligned = false
				break
			}
		}
		if l.kind == .map_lit {
			for k in l.keys() {
				if k == cx.computed_entry_key_marker {
					aligned = false
					break
				}
			}
		}
	}
	if aligned {
		for i, pit in l.items() {
			mv := meta_unwrap(members[i])
			if is_err_value(mv) {
				if is_literal_err_head(pit) {
					continue
				}
				return mv
			}
			if pit is cx.ProgramLiteral {
				if pit.kind == .sequence_lit || pit.kind == .array_lit || pit.kind == .map_lit {
					if e := content_literal_err(pit, mv) {
						return e
					}
					continue
				}
			}
			if e := content_collection_err(mv) {
				return e
			}
		}
		return none
	}
	if e := content_collection_err(val) {
		return e
	}
	written := count_literal_err_heads(l)
	mut seen := 0
	mut first := -1
	for i, mem in members {
		if is_err_value(meta_unwrap(mem)) {
			seen++
			if first < 0 {
				first = i
			}
		}
	}
	if seen > written {
		return meta_unwrap(members[first])
	}
	return none
}

fn count_literal_err_heads(l cx.ProgramLiteral) int {
	mut n := 0
	for pit in l.items() {
		if is_literal_err_head(pit) {
			n++
		}
	}
	return n
}

// content_collection_err answers the first COMPUTED err a collection value
// carries at collection depth (map values, array items, sequence members,
// recursively; never inside a named element), or none. A written `[err …]`
// (Element.is_literal_err) is data. Not a collection → none.
fn content_collection_err(n cx.Node) ?cx.Node {
	m := meta_unwrap(n)
	if m.is_element() {
		el := m.element()
		if el.name != seq_marker_name && el.name != arr_marker_name {
			return none
		}
		for it in el.items {
			if e := content_member_err(it) {
				return e
			}
		}
		return none
	}
	if m.is_sequence_node() {
		for it in m.sequence_node().items {
			if e := content_member_err(it) {
				return e
			}
		}
		return none
	}
	if m.is_array_node() {
		for it in m.array_items() {
			if e := content_member_err(it) {
				return e
			}
		}
		return none
	}
	if m.is_map_node() {
		for ent in m.map_node().entries() {
			if e := content_member_err(ent.value) {
				return e
			}
		}
	}
	return none
}

fn content_member_err(n cx.Node) ?cx.Node {
	m := meta_unwrap(n)
	if is_err_value(m) {
		if m.is_element() && m.element().is_literal_err() {
			return none
		}
		return m
	}
	return content_collection_err(m)
}

// is_literal_err_head reports whether a body item is a SOURCE-LITERAL
// `[err …]` element — the one child position whose err-shaped value is DATA
// rather than a propagating refusal (code.md §6.4.1, "the discriminator is
// POSITION, not value"). A computed-name construction is deliberately NOT
// covered: a computed name is itself a computation, so it is an operand
// position like any other.
@[inline]
fn is_literal_err_head(it cx.ProgramNode) bool {
	if it is cx.ProgramLiteral {
		return it.name() == 'err' && it.name_expr() == none
	}
	return false
}

// dc_ok_sentinel_node is the one sentinel every construction pass answers —
// built once, never mutated, read only by is_dc_ok_sentinel (a fresh element
// per pass was two heap allocations on every data element the evaluator
// builds, cx-core-code#64).
const dc_ok_sentinel_node = cx.mk_element(cx.Element{ name: dc_ok_sentinel_name })

fn dc_ok_sentinel() cx.Node {
	return dc_ok_sentinel_node
}

fn is_dc_ok_sentinel(n cx.Node) bool {
	if n.is_element() {
		n_el := n.element()
		return n_el.name == dc_ok_sentinel_name
	}
	return false
}

fn eval_unquote_value(d cx.ProgramDirective, mut env MatchEnv) !cx.Node {
	if d.slots().len != 1 {
		return dir_refusal('cx-err:CXER0100', '[?unquote] requires one EXPR')
	}
	v := eval_node(d.slots()[0].value, mut env)!
	if is_err_node(v) {
		return v
	}
	items, is_seq := seq_items(v)
	if is_seq {
		if items.len == 0 {
			return empty_seq_node()
		}
		if items.len == 1 {
			return items[0]
		}
		return mk_err('cx-err:CXER0237', '[?unquote] yielded a ${items.len}-item sequence')
	}
	return v
}

// splice_of_for: the [?splice]'s one operand is a comprehension written in it
fn splice_of_for(d cx.ProgramDirective) bool {
	return d.slots().len == 1 && d.slots()[0].value is cx.ProgramForComp
}

fn eval_splice_value(d cx.ProgramDirective, mut env MatchEnv) !cx.Node {
	if d.slots().len != 1 {
		return dir_refusal('cx-err:CXER0100', '[?splice] requires one EXPR')
	}
	return eval_node(d.slots()[0].value, mut env)!
}

// eval_computed_attr — a standalone [?attr] outside attribute position is a
// structural misuse (CXER0100); eval_dc_body_items intercepts the valid case.
fn eval_computed_attr(d cx.ProgramDirective, mut env MatchEnv) !cx.Node {
	return dir_refusal('cx-err:CXER0100', '[?attr …] is valid only in attribute position (inside an element body)')
}

// eval_computed_entry — a standalone [?entry] outside a `{…}` map is a misuse;
// eval_map intercepts the valid case.
fn eval_computed_entry(d cx.ProgramDirective, mut env MatchEnv) !cx.Node {
	return dir_refusal('cx-err:CXER0100', '[?entry …] is valid only inside a `{…}` map literal')
}

// eval_name_misplaced — standalone [?name] is only meaningful in a [set-attr] /
// [rename] name slot, where eval_modify resolves it.
fn eval_name_misplaced(d cx.ProgramDirective, mut env MatchEnv) !cx.Node {
	return dir_refusal('cx-err:CXER0100', '[?name …] is valid only in a [set-attr] / [rename] name slot')
}

// eval_unquote_misplaced — a top-level [?unquote] outside a [?quote] is a misuse.
fn eval_unquote_misplaced(d cx.ProgramDirective, mut env MatchEnv) !cx.Node {
	return dir_refusal('cx-err:CXER0100', '[?unquote …] is valid only inside a [?quote …]')
}

// eval_splice_misplaced — a top-level [?splice] outside a multi-sibling slot.
fn eval_splice_misplaced(d cx.ProgramDirective, mut env MatchEnv) !cx.Node {
	return dir_refusal('cx-err:CXER0100', '[?splice …] is valid only in a multi-sibling slot (an element body, a (…) sequence literal or a [...] array literal — code.md §6.4.3)')
}

// eval_quote evaluates `[?quote FORM]` (§6.4.3): build FORM's CXDM tree
// unevaluated, except [?unquote]/[?splice] holes (resolved here, eagerly, at
// the quote site). The result is a data tree suitable for [?eval].
fn eval_quote(d cx.ProgramDirective, mut env MatchEnv) !cx.Node {
	if d.slots().len != 1 {
		return dir_refusal('cx-err:CXER0100', '[?quote] requires exactly one FORM')
	}
	// #853 — a HOLE's `[err]` propagates railway-style, per §6.4.3.1:
	// "holes are evaluated once, left-to-right, at quote-eval time; a hole's
	// `[err]` propagates railway-style (§9.2) then."
	//
	// It did not. The lift resolved each hole through eval_unquote_value /
	// eval_splice_value — which do surface the err — and then appended that
	// value to the tree under construction like any other child. The result
	// was a document with a refusal buried in it: 200 OK with
	// `<err code="…">` serialized into the page, unmatchable by
	// `[?match … [case [err …] …]]` because by then it was a node in a tree.
	//
	// This also restores §6.4.3's stated equivalence — "building with
	// [?quote]+holes and building imperatively with
	// [?element]/[?attr]/[?entry] produce the SAME tree". The imperative path
	// already aborted on a hole err (eval_dc_body_items' [?attr]/[?splice]/
	// [?unquote] arms); only the quote path disagreed.
	//
	// WHAT IS DELIBERATELY UNCHANGED: a plain positional child that evaluates
	// to an err is still CONTAINED (`[a [err …]]`), and a literal `[err …]`
	// written inside a quoted form is still data. Element construction is
	// data-building, not a railway — see the note in eval_dc_body_items. The
	// carrier below records only what a HOLE produced, so the two cases cannot
	// be confused: the discriminator is the POSITION, not the value.
	mut hole_err := []cx.Node{}
	lifted := quote_form(d.slots()[0].value, mut env, mut hole_err)!
	if hole_err.len > 0 {
		return hole_err[0]
	}
	return lifted
}

// note_hole_err records the FIRST err a [?quote] hole produced. Returns true
// when `v` was an err, so the caller can stop grafting it. The lift keeps
// walking rather than unwinding: holes are specified to evaluate
// left-to-right, and the first err is the one that propagates.
@[inline]
fn note_hole_err(v cx.Node, mut hole_err []cx.Node) bool {
	if is_err_node(v) {
		if hole_err.len == 0 {
			hole_err << v
		}
		return true
	}
	return false
}

// quote_form lifts a cx.ProgramNode to its CXDM data image, resolving holes. A
// bare $x (cx.ProgramBinding with no path) becomes an inert <cx:var> data node
// (two-color rule §6.4.3.2).
fn quote_form(node cx.ProgramNode, mut env MatchEnv, mut hole_err []cx.Node) !cx.Node {
	if node is cx.ProgramDirective {
		if node.name == 'unquote' {
			uv := eval_unquote_value(node, mut env)!
			note_hole_err(uv, mut hole_err)
			return uv
		}
		if node.name == 'splice' {
			return dir_refusal('cx-err:CXER0100', '[?splice] is valid only in a multi-sibling slot, not a single quoted value')
		}
	}
	return program_node_to_data_q(node, mut env, mut hole_err)!
}

fn resolve_name_subform(d cx.ProgramDirective, position string, mut env MatchEnv) !cx.Node {
	if d.slots().len != 1 {
		return dir_refusal('cx-err:CXER0100', '[?name] requires one NAME-EXPR')
	}
	v := eval_node(d.slots()[0].value, mut env)!
	if is_err_node(v) {
		return v
	}
	return coerce_computed_name(v, position)
}

// ── cx.ProgramNode → CXDM data (lift, quote-time) ──────────────────────────────

// program_node_to_data_q lifts a cx.ProgramNode to its CXDM data image at quote
// time, resolving [?unquote]/[?splice] holes nested anywhere inside. Bare $x
// (no path) becomes an inert <cx:var> data node. The tag convention mirrors
// the program-XML codec so the data tree round-trips and [?eval] lowers it
// back (data_to_program_node). Inline `[call()!]` array literals are avoided
// throughout (they trip V's type_default_impl recursion for the recursive
// cx.Node sumtype) — children are built via explicit `<<` appends.
fn program_node_to_data_q(node cx.ProgramNode, mut env MatchEnv, mut hole_err []cx.Node) !cx.Node {
	if node is cx.ProgramLiteral {
		return literal_to_data_q(node, mut env, mut hole_err)!
	}
	if node is cx.ProgramBinding {
		if node.path().len == 0 && !node.is_rest() && node.type_test() == '' {
			// I1 row 9 (L78): a bare $x lowers to the authorable HOLE node
			// — canonical spelling `$x` — so quoted trees carry plain CX
			// text and Tier-1 addresses. (The former <cx:var> image died on
			// re-parse, E210 — cx-094 pinned that death.)
			return cx.mk_hole_node(cx.HoleNode{ name: node.name })
		}
		return mk_cx_expr(node)
	}
	if node is cx.ProgramDirective {
		if node.name == 'unquote' {
			uv := eval_unquote_value(node, mut env)!
			note_hole_err(uv, mut hole_err)
			return uv
		}
		if node.name == 'splice' {
			sp := eval_splice_value(node, mut env)!
			note_hole_err(sp, mut hole_err)
			return sp
		}
		mut kids := []cx.Node{}
		for s in node.slots() {
			if s.kind == .labeled {
				inner := program_node_to_data_q(s.value, mut env, mut hole_err)!
				kids << wrap_cx(('cx:' + s.label), inner)
			} else {
				if s.value is cx.ProgramDirective && (s.value as cx.ProgramDirective).name == 'splice' {
					sp := eval_splice_value(s.value as cx.ProgramDirective, mut env)!
					if note_hole_err(sp, mut hole_err) {
						continue
					}
					sitems, is_seq := splice_members(sp)
					if is_seq {
						for it in sitems {
							kids << it
						}
						continue
					}
					kids << sp
					continue
				}
				kids << program_node_to_data_q(s.value, mut env, mut hole_err)!
			}
		}
		return mk_cx_node(('cx:' + node.name), '', kids)
	}
	return mk_cx_expr(node)
}

fn literal_to_data_q(l cx.ProgramLiteral, mut env MatchEnv, mut hole_err []cx.Node) !cx.Node {
	if l.kind == .int_lit {
		return mk_cx_scalar('cx:int', i64(l.int_val()).str())
	}
	if l.kind == .float_lit {
		return mk_cx_scalar('cx:float', l.flt_val().str())
	}
	if l.kind == .bool_lit {
		return mk_cx_scalar('cx:bool', l.bool_val().str())
	}
	if l.kind == .string_lit {
		return mk_cx_scalar('cx:str', l.str_val())
	}
	if l.kind == .atom_lit {
		return mk_cx_scalar('cx:atom', l.str_val())
	}
	if l.kind == .duration_lit {
		return mk_cx_scalar('cx:dur', l.dur_val())
	}
	if l.kind == .cx_element {
		return element_to_data_q(l, mut env, mut hole_err)!
	}
	if l.kind == .sequence_lit {
		return mk_cx_node('cx:seq', '', wrap_items_q(l.items(), mut env, mut hole_err)!)
	}
	if l.kind == .array_lit {
		return mk_cx_node('cx:arr', '', wrap_items_q(l.items(), mut env, mut hole_err)!)
	}
	if l.kind == .block {
		return mk_cx_node('cx:block', '', wrap_items_q(l.items(), mut env, mut hole_err)!)
	}
	if l.kind == .node_lit {
		// Quoting an embedded pure-DATA construct yields that data node verbatim.
		return l.node() or {
			return EvalError{ code: 'cx-err:CXER0001', message: 'node_lit literal carries no node' }
		}
	}
	// map_lit
	mut entries := []cx.Node{}
	for i, v in l.items() {
		key := if i < l.keys().len { l.keys()[i] } else { '' }
		inner := program_node_to_data_q(v, mut env, mut hole_err)!
		entries << wrap_cx_attr('entry', 'key', key, inner)
	}
	return mk_cx_node('cx:map', '', entries)
}

// wrap_items_q wraps each quoted item in an <item> element. A [?splice] hole
// expands into multiple siblings (each wrapped), so a spliced sequence inside a
// quoted (…)/[…]/block grafts as several items, not one nested sequence (§6.4.3).
fn wrap_items_q(prog_items []cx.ProgramNode, mut env MatchEnv, mut hole_err []cx.Node) ![]cx.Node {
	mut out := []cx.Node{}
	for it in prog_items {
		if it is cx.ProgramDirective && it.name == 'splice' {
			sp := eval_splice_value(it, mut env)!
			sitems, is_seq := splice_members(sp)
			if is_seq {
				for s in sitems {
					out << wrap_cx('item', s)
				}
			} else if is_empty_seq_node(sp) {
				// () → graft nothing
			} else {
				out << wrap_cx('item', sp)
			}
			continue
		}
		inner := program_node_to_data_q(it, mut env, mut hole_err)!
		out << wrap_cx('item', inner)
	}
	return out
}

// lift_quoted_items lifts a list of quoted body items to CXDM data kids,
// expanding [?splice] holes into siblings: each sequence item is grafted in
// order, () grafts nothing, and a non-sequence value grafts as a single node
// (§6.4.3). All other items ([?unquote], plain forms) lift to one node via
// program_node_to_data_q. This mirrors the splice handling in the directive-slot
// loop so element bodies and slot lists expand splice consistently.
fn lift_quoted_items(prog_items []cx.ProgramNode, mut env MatchEnv, mut hole_err []cx.Node) ![]cx.Node {
	mut out := []cx.Node{}
	for it in prog_items {
		if it is cx.ProgramDirective && it.name == 'splice' {
			sp := eval_splice_value(it, mut env)!
			if note_hole_err(sp, mut hole_err) {
				continue
			}
			sitems, is_seq := splice_members(sp)
			if is_seq {
				for s in sitems {
					out << s
				}
			} else if is_empty_seq_node(sp) {
				// () → graft nothing
			} else {
				out << sp
			}
			continue
		}
		if it is cx.ProgramDirective && it.name == 'unquote' {
			// [?unquote ()] removes the slot (absence), mirroring the
			// [?element]-construction path (eval_dc_body_items); a non-empty
			// value injects as one node.
			uv := eval_unquote_value(it, mut env)!
			if note_hole_err(uv, mut hole_err) {
				continue
			}
			if is_empty_seq_node(uv) {
				continue
			}
			out << uv
			continue
		}
		out << program_node_to_data_q(it, mut env, mut hole_err)!
	}
	return out
}

fn element_to_data_q(l cx.ProgramLiteral, mut env MatchEnv, mut hole_err []cx.Node) !cx.Node {
	if op_name := operator_xml_names[l.name()] {
		kids := lift_quoted_items(l.items(), mut env, mut hole_err)!
		return mk_cx_node_attr('cx:op', 'name', op_name, kids)
	}
	if name_e := l.name_expr() {
		mut kids := []cx.Node{}
		name_inner := program_node_to_data_q(name_e, mut env, mut hole_err)!
		kids << wrap_cx('cx:name', name_inner)
		for a in l.attrs() {
			av := program_node_to_data_q(a.value, mut env, mut hole_err)!
			kids << wrap_cx_attr('cx:attr', 'name', a.name, av)
		}
		kids << lift_quoted_items(l.items(), mut env, mut hole_err)!
		return mk_cx_node('cx:element', '', kids)
	}
	mut kids := []cx.Node{}
	for a in l.attrs() {
		av := program_node_to_data_q(a.value, mut env, mut hole_err)!
		kids << wrap_cx_attr('cx:attr', 'name', a.name, av)
	}
	kids << lift_quoted_items(l.items(), mut env, mut hole_err)!
	return mk_cx_node(l.name(), '', kids)
}

// mk_cx_node builds a cx.Element with the given tag, optional text body, and
// children (appended explicitly — no array-literal default generation).
fn mk_cx_node(tag string, text string, children []cx.Node) cx.Node {
	mut items := []cx.Node{}
	if text != '' {
		items << cx.mk_text_node(cx.TextNode{ value: text })
	}
	for ch in children {
		items << ch
	}
	return cx.mk_element(cx.Element{ name: tag, items: items })
}

// mk_cx_node_attr is mk_cx_node plus a single XML attribute.
fn mk_cx_node_attr(tag string, attr_name string, attr_val string, children []cx.Node) cx.Node {
	mut items := []cx.Node{}
	for ch in children {
		items << ch
	}
	mut attrs := []cx.Attribute{}
	attrs << cx.Attribute{ name: attr_name, value: cx.sv_of(attr_val) }
	return cx.mk_element(cx.Element{ name: tag, items: items, attrs: attrs })
}

// wrap_cx wraps a single child node in a <tag>…</tag> element.
fn wrap_cx(tag string, child cx.Node) cx.Node {
	mut items := []cx.Node{}
	items << child
	return cx.mk_element(cx.Element{ name: tag, items: items })
}

// wrap_cx_attr wraps a single child in a <tag attr="val">…</tag> element.
fn wrap_cx_attr(tag string, attr_name string, attr_val string, child cx.Node) cx.Node {
	mut items := []cx.Node{}
	items << child
	mut attrs := []cx.Attribute{}
	attrs << cx.Attribute{ name: attr_name, value: cx.sv_of(attr_val) }
	return cx.mk_element(cx.Element{ name: tag, items: items, attrs: attrs })
}

// mk_cx_scalar builds a scalar value node `<cx:KIND>text</cx:KIND>`.
fn mk_cx_scalar(tag string, text string) cx.Node {
	mut items := []cx.Node{}
	items << cx.mk_text_node(cx.TextNode{ value: text })
	return cx.mk_element(cx.Element{ name: tag, items: items })
}

// mk_cx_expr is the bijective escape hatch: a <cx:expr> node carrying the
// canonical source of a cx.ProgramNode (lowered by re-parse — the source is the
// codec's own emission, not user input, so no user-facing CXER4100 surface).
fn mk_cx_expr(node cx.ProgramNode) cx.Node {
	return mk_cx_scalar('cx:expr', program_node_to_source(node))
}

// ── quote value → CX TEXT image (RULED: 1363-b) ───────────────────────────────
//
// canonical.md §11.4 ("Closure over quote results (E1/L78)") and
// semantic_value_model.md §2 L78: every CX TEXT image of a `[?quote]` value —
// the program's answer print, `cx:serialize`, `cx:canonical`, and the preimage
// `cx:hash` reads — is the LOWERED SOURCE FORM (`[+ 1 2]`, `[list '1' 2]`,
// `[?match 5 $n::int [yield $n]]`), with a type annotation retained exactly
// where the bare spelling would re-type differently and a variable hole spelt
// `$x`. The reserved-prefix lift stays the XML projection of code.md §6.4.3.3
// (program_xml.v), reachable only through the XML image: it reaches no CX text
// and is never parse input, so E210 stays intact and `parse ∘ serialize` closes
// over a quote result (the §11.4 property the lift made unreachable — the
// re-parse died on E210, and `cx:canonical` refused with CXER4100).
//
// The lowering is the pair this module already owns, composed on the text path:
// `data_to_program_node` (the `[?eval]` lowering, the lift's inverse) followed
// by `program_node_to_source` (the ProgramNode → CX-source emitter). One
// definition, one spelling — the same bytes `[?eval]` reads back.

// quote_lift_image returns the CX source form of a reserved-prefix quote-lift
// node, or none when `n` is not one. Detection is the emitter-internal prefix
// (unauthorable by E210) carrying a lift-shaped body that lowers cleanly, so
// an ordinary data value — including the XML `cx:` carriers, which decode to
// CXDM collections rather than elements — never enters this path.
fn quote_lift_image(n cx.Node) ?string {
	if !n.is_element() {
		return none
	}
	name := n.element_head().name
	if !name.starts_with('cx:') {
		return none
	}
	local := name[3..]
	if !cxdm_is_value_tag(local) && !cx.is_directive_name(local) {
		return none
	}
	prog := data_to_program_node(n) or { return none }
	return program_node_to_source(prog)
}

// quote_lift_shared_tags are the reserved-prefix tags the CODE-DIAGRAM's own
// `cx:` projection (#1038, diagram_cx_seam.v) spells too — the computed-name
// envelope, the attribute child, the map/entry wrappers and the `cx:expr`
// source hatch it deliberately KEEPS in `ref` mode and on a stepped literal.
// Both projections are values that reach the same renderer, and at these tags
// the two are indistinguishable from the node alone. A quote value never needs
// them on their own account: each is reached only INSIDE a lift that lowers as
// a whole (a `cx:element`, a `cx:map`, a directive), and the whole is what the
// guard fires on. So the in-place reading declines exactly these, and the
// diagram's image is left as #1038 rules it.
const quote_lift_shared_tags = ['expr', 'name', 'attr', 'entry', 'key']

// quote_lift_image_in_place is quote_lift_image for a node met while walking a
// value whose outer shape is not known to be a quote result — the renderer's
// reading, and the codec lane's nested one.
fn quote_lift_image_in_place(n cx.Node) ?string {
	if !n.is_element() {
		return none
	}
	name := n.element_head().name
	if !name.starts_with('cx:') {
		return none
	}
	if name[3..] in quote_lift_shared_tags {
		return none
	}
	return quote_lift_image(n)
}

// quote_lift_lowered is quote_lift_image materialised as a CXDM node — the
// parse of the source form. It is the image a quote value carries when it
// rides INSIDE a larger value through the codec lane (cx_mod_lower_value), so
// no reserved-prefix name reaches serialized bytes there either. A source form
// the data reader declines keeps the lift untouched (none), never a half image.
fn quote_lift_lowered(n cx.Node) ?cx.Node {
	src := quote_lift_image_in_place(n) or { return none }
	return cx_mod_parse_single(src)
}

// ── CXDM data → cx.ProgramNode (lower, eval-time) ──────────────────────────────

// data_to_program_node lowers a quoted CXDM data tree back to a cx.ProgramNode
// (the inverse of program_node_to_data_q). No text parse for the structural
// forms; the <cx:expr> hatch re-parses the codec's own source.
fn data_to_program_node(n cx.Node) !cx.ProgramNode {
	if n.is_scalar_node() {
		return scalar_node_to_program(n.scalar_node())
	}
	if n.is_text_node() {
		n_txt := n.text_node()
		return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .string_lit, str_val: n_txt.value, pos: cx.Position{} }))
	}
	if n.is_element() {
		return element_data_to_program(*n.element())!
	}
	if n.is_hole_node() {
		n_hole := n.hole_node()
		// I1 row 9 (L78): the authorable hole lowers back to a bare
		// binding reference — [?eval] of a quoted tree resolves it in the
		// eval-site environment.
		return cx.ProgramNode(cx.program_binding(cx.ProgramBindingFields{ name: n_hole.name, pos: cx.Position{} }))
	}
	return error('tree-eval: cannot lower this node kind to code')
}

fn scalar_node_to_program(n cx.ScalarNode) cx.ProgramNode {
	v := n.value
	if v.is_int() {
		return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .int_lit, int_val: v.int_value(), pos: cx.Position{} }))
	}
	if v.is_float() {
		return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .float_lit, flt_val: v.float_value(), pos: cx.Position{} }))
	}
	if v.is_bool() {
		return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .bool_lit, bool_val: v.bool_value(), pos: cx.Position{} }))
	}
	if v.is_string() {
		if n.data_type == cx.ScalarType.atom_type {
			return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .atom_lit, str_val: v.string_value(), pos: cx.Position{} }))
		}
		return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .string_lit, str_val: v.string_value(), pos: cx.Position{} }))
	}
	return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .sequence_lit, pos: cx.Position{} }))
}

fn element_text(e cx.Element) string {
	mut s := ''
	for it in e.items {
		if it.is_text_node() {
			it_txt := it.text_node()
			s += it_txt.value
		}
	}
	return s
}

fn element_children(e cx.Element) []cx.Node {
	mut out := []cx.Node{}
	for it in e.items {
		if it.is_text_node() {
			continue
		}
		out << it
	}
	return out
}

fn first_child(e cx.Element) !cx.Node {
	for it in e.items {
		if it.is_text_node() {
			continue
		}
		return it
	}
	return error('tree-eval: expected a child node')
}

fn element_data_to_program(e cx.Element) !cx.ProgramNode {
	if !e.name.starts_with('cx:') {
		mut attrs := []cx.ProgramAttr{}
		mut items := []cx.ProgramNode{}
		for ch in element_children(e) {
			if ch.is_element() && ch.element_head().name == 'cx:attr' {
				aname := cx_attr_name(*ch.element()) or { return error('tree-eval: <cx:attr> missing name') }
				av := data_to_program_node(cx_attr_value(*ch.element()))!
				attrs << cx.ProgramAttr{ name: aname, value: av }
			} else {
				items << data_to_program_node(ch)!
			}
		}
		return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .cx_element, name: e.name, attrs: attrs, items: items, pos: cx.Position{} }))
	}
	local := e.name[3..]
	if local == 'int' {
		return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .int_lit, int_val: element_text(e).i64(), pos: cx.Position{} }))
	}
	if local == 'float' {
		return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .float_lit, flt_val: element_text(e).f64(), pos: cx.Position{} }))
	}
	if local == 'bool' {
		return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .bool_lit, bool_val: element_text(e) == 'true', pos: cx.Position{} }))
	}
	if local == 'str' {
		return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .string_lit, str_val: element_text(e), pos: cx.Position{} }))
	}
	if local == 'atom' {
		return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .atom_lit, str_val: element_text(e), pos: cx.Position{} }))
	}
	if local == 'dur' {
		return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .duration_lit, dur_val: element_text(e), pos: cx.Position{} }))
	}
	if local == 'var' {
		return cx.ProgramNode(cx.program_binding(cx.ProgramBindingFields{ name: element_text(e), pos: cx.Position{} }))
	}
	if local == 'expr' {
		src := element_text(e)
		// #1149: a rest-bind `*$r` or a value-kind test `$n::T` is a pattern
		// spelling parse_program cannot read; the hatch carries it verbatim.
		if src.starts_with('*') || src.contains('::') {
			if pb := cx.parse_pattern_binding(src) {
				return pb
			}
		}
		prog := code_parse_program(src)!
		return prog.body
	}
	if local == 'op' {
		op_name := cx_elem_attr(e, 'name') or { return error('tree-eval: <cx:op> missing name') }
		sym := operator_symbol_for(op_name) or { return error('tree-eval: <cx:op> unknown op ${op_name}') }
		mut items := []cx.ProgramNode{}
		for ch in element_children(e) {
			items << data_to_program_node(ch)!
		}
		return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .cx_element, name: sym, items: items, pos: cx.Position{} }))
	}
	if local == 'seq' {
		return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .sequence_lit, items: unwrap_items(e)!, pos: cx.Position{} }))
	}
	if local == 'arr' {
		return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .array_lit, items: unwrap_items(e)!, pos: cx.Position{} }))
	}
	if local == 'block' {
		return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .block, items: unwrap_items(e)!, pos: cx.Position{} }))
	}
	if local == 'map' {
		mut keys := []string{}
		mut vals := []cx.ProgramNode{}
		mut decls := []string{}
		for ch in element_children(e) {
			if ch.is_element() && ch.element_head().name == 'entry' {
				k := cx_elem_attr(*ch.element(), 'key') or { '' }
				keys << k
				// RULED: MSS-4 (#917): decl-kind marks a declaration-only
				// entry — no value node (value ABSENT).
				if dk := cx_elem_attr(*ch.element(), 'decl-kind') {
					vals << cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .string_lit }))
					decls << dk
					continue
				}
				vals << data_to_program_node(first_child(*ch.element())!)!
				decls << ''
			}
		}
		return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .map_lit, items: vals, pos: cx.Position{}, x: cx.program_literal_x(cx.ProgramLiteralX{keys: keys, decl_kinds: decls}) }))
	}
	if local == 'element' {
		mut name_expr := cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .string_lit, pos: cx.Position{} }))
		mut has_name := false
		mut attrs := []cx.ProgramAttr{}
		mut items := []cx.ProgramNode{}
		for ch in element_children(e) {
			if ch.is_element() && ch.element_head().name == 'cx:name' {
				name_expr = data_to_program_node(first_child(*ch.element())!)!
				has_name = true
			} else if ch.is_element() && ch.element_head().name == 'cx:attr' {
				aname := cx_attr_name(*ch.element()) or { return error('tree-eval: <cx:attr> missing name') }
				av := data_to_program_node(cx_attr_value(*ch.element()))!
				attrs << cx.ProgramAttr{ name: aname, value: av }
			} else {
				items << data_to_program_node(ch)!
			}
		}
		if !has_name {
			return error('tree-eval: <cx:element> missing <cx:name>')
		}
		return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{ kind: .cx_element, name: '', attrs: attrs, items: items, pos: cx.Position{}, x: cx.program_literal_x(cx.ProgramLiteralX{name_expr: name_expr}) }))
	}
	// Directive `<cx:NAME>` when NAME is a directive name.
	if cx.is_directive_name(local) {
		mut slots := []cx.ProgramSlot{}
		for ch in element_children(e) {
			if ch.is_element() && ch.element_head().name.starts_with('cx:')
			   && !cxdm_is_value_tag(ch.element_head().name[3..]) && !cx.is_directive_name(ch.element_head().name[3..]) {
				label := ch.element_head().name[3..]
				slots << cx.ProgramSlot{ kind: .labeled, label: label, value: data_to_program_node(first_child(*ch.element())!)! }
			} else {
				slots << cx.ProgramSlot{ kind: .positional, value: data_to_program_node(ch)! }
			}
		}
		return cx.ProgramNode(cx.program_directive(cx.ProgramDirectiveFields{ name: local, slots: slots, pos: cx.Position{} }))
	}
	return error('tree-eval: unrecognized <${e.name}> in code tree')
}

fn unwrap_items(e cx.Element) ![]cx.ProgramNode {
	mut out := []cx.ProgramNode{}
	for ch in element_children(e) {
		if ch.is_element() && ch.element_head().name == 'item' {
			out << data_to_program_node(first_child(*ch.element())!)!
		} else {
			out << data_to_program_node(ch)!
		}
	}
	return out
}

fn cx_elem_attr(e cx.Element, name string) ?string {
	for a in e.attrs {
		if a.name == name {
			return cx.scalar_value_str_public(a.value)
		}
	}
	return none
}

fn cx_attr_name(e cx.Element) ?string {
	return cx_elem_attr(e, 'name')
}

fn cx_attr_value(e cx.Element) cx.Node {
	for it in e.items {
		if it.is_text_node() {
			continue
		}
		return it
	}
	return empty_seq_node()
}

fn cxdm_is_value_tag(local string) bool {
	return local in ['int', 'float', 'bool', 'str', 'atom', 'dur', 'var', 'expr',
		'call', 'op', 'seq', 'arr', 'map', 'block', 'wildcard', 'slice', 'slice-access',
		'for-comp', 'pattern', 'element', 'name', 'attr', 'entry', 'key']
}

// ── [?eval] / cx:eval-tree — tree-eval (§6.4.4) ─────────────────────────────

const tree_eval_default_depth = 8

// eval_tree evaluates `[?eval TREE [context MAP]? [opts MAP]?]` (§6.4.4):
// evaluate a CXDM value as code with NO parse step. Reuses the cx:eval sandbox.
fn eval_tree(d cx.ProgramDirective, mut env MatchEnv) !cx.Node {
	if d.slots().len == 0 {
		return dir_refusal('cx-err:CXER0100', '[?eval] requires a TREE expression')
	}
	tree_val := eval_node(d.slots()[0].value, mut env)!
	if is_err_node(tree_val) {
		return tree_val
	}
	mut ctx := map[string]cx.Node{}
	mut max_depth := tree_eval_default_depth
	for i := 1; i < d.slots().len; i++ {
		s := d.slots()[i]
		if s.kind != .labeled {
			continue
		}
		if s.label == 'context' {
			cv := eval_node(s.value, mut env)!
			ctx = map_value_to_bindings(cv)
		} else if s.label == 'opts' {
			ov := eval_node(s.value, mut env)!
			// cx-private#1812 gap-172: the options key set is closed.
			if ov.is_map_node() {
				if e := opts_refuse_unknown('[?eval]', 'cx-err:CXER0100', ov, cx_eval_opt_keys) {
					return e
				}
			}
			md, has_md := map_get_int(ov, 'max-depth')
			if has_md {
				max_depth = md
			}
		}
	}
	return run_tree_eval(tree_val, ctx, max_depth, mut env)!
}

// eval_tree_fn is the function-call form of tree-eval — cx:eval-tree per
// spec/03-approved/stdlib/cx.md §3.4, the dual of the [?eval] directive. Args are
// positional: ($tree $context::map=$nil $opts::map=$nil). Reuses the shared
// run_tree_eval engine (capability gate + shared depth counter + context
// isolation), so [?eval TREE [context MAP] [opts {…}]] and
// cx:eval-tree($tree $context $opts) are observably identical.
fn eval_tree_fn(args []cx.Node, mut env MatchEnv) !cx.Node {
	if args.len == 0 {
		return EvalError{ code: 'cx-err:CXER0100', message: 'cx:eval-tree requires a TREE argument' }
	}
	tree_val := args[0]
	if is_err_node(tree_val) {
		return tree_val
	}
	mut ctx := map[string]cx.Node{}
	if args.len > 1 {
		// $context defaults to $nil (empty context); map_value_to_bindings
		// yields {} for a nil/non-map value.
		ctx = map_value_to_bindings(args[1])
	}
	mut max_depth := tree_eval_default_depth
	if args.len > 2 {
		// cx-private#1812 gap-172: the options key set is closed.
		if args[2].is_map_node() {
			if e := opts_refuse_unknown('[\$cx:eval-tree]', 'cx-err:CXER0100', args[2],
				cx_eval_opt_keys)
			{
				return e
			}
		}
		md, has_md := map_get_int(args[2], 'max-depth')
		if has_md {
			max_depth = md
		}
	}
	return run_tree_eval(tree_val, ctx, max_depth, mut env)!
}

// run_tree_eval is the shared tree-eval engine (used by [?eval] and
// cx:eval-tree). Checks the eval capability, builds an isolated context env,
// enforces the shared depth counter, lowers the tree (no parse step), evaluates.
fn run_tree_eval(tree_val cx.Node, ctx map[string]cx.Node, max_depth int, mut env MatchEnv) !cx.Node {
	if !cap_allowed('eval') {
		return mk_err('cx-err:CXER0271', 'eval capability denied — tree-eval requires the `eval` capability (run with --allow-eval)')
	}
	if is_empty_seq_node(tree_val) {
		return empty_seq_node()
	}
	if tree_val.is_scalar_node() {
		return tree_val
	}
	if tree_val.is_text_node() {
		return tree_val
	}
	has_state := env.state != unsafe { nil }
	if has_state && env.state.eval_depth >= max_depth {
		return mk_err('cx-err:CXER4114', 'tree-eval recursion depth exceeded (max-depth=${max_depth})')
	}
	prog := data_to_program_node(tree_val) or {
		return mk_err('cx-err:CXER0238', 'tree-eval: tree node not evaluable as code in its position')
	}
	// A construction sub-form ([?attr]/[?entry]/[?name]/[?unquote]/[?splice])
	// is valid only nested inside a constructor; as the top-level eval target
	// it is non-evaluable-in-position (§6.4.6). Surface the tree-eval-specific
	// CXER0238 instead of letting the node's generic CXER0100 misuse escape.
	if prog is cx.ProgramDirective {
		if prog.name in ['attr', 'entry', 'name', 'unquote', 'splice'] {
			return mk_err('cx-err:CXER0238', 'tree-eval: [?${prog.name}] is not evaluable as code in this position')
		}
	}
	return run_sandboxed_eval(prog, ctx, mut env)!
}

// eval_pure_predicate evaluates a cx expression SOURCE under the §3.1 sandbox
// — a fresh env carrying only the supplied bindings, no ambient capture of the
// caller's [?def] / [?fn] / [?let] scope — and WITHOUT the `eval` capability
// gate.
//
// The missing gate is the point, and it is earned rather than assumed: the
// caller is the XAP grammar's enforcement point (#1302, RULED: 1308-CG-2),
// whose `[check …]` predicates are verified PURE at compose time by
// `check_expression_purity` (W10). The `eval` capability exists to gate
// running arbitrary DATA as code, where the data may reach an effect; a
// predicate the gate has already proved cannot reach one is not that, and
// requiring the capability would mean a deployment could only enforce its own
// declared laws by granting the broadest capability there is.
//
// Everything else the sandbox does is kept: the [?lib] non-widening allow-list
// (CXER4113) and the shared recursion counter (CXER4114).
pub fn eval_pure_predicate(src string, ctx map[string]cx.Node, mut env MatchEnv) !cx.Node {
	program := code_parse_program(src) or {
		return error('predicate does not parse: ${err.msg()}')
	}
	return run_grammar_expression(program.body, ctx, mut env)!
}

// grammar_expression_modules is the CLOSED module set a grammar expression may
// read (RULED: GE-1, ledger/rulings_2026_09_05_grammar_expression_env.md):
// text, numbers and patterns. `re` is RE2, so matching is linear-time — a law
// that runs once per intent may not carry a backtracking blowup.
//
// Every member declares no impure def, which #1298 made a VERIFIED property
// rather than a trusted annotation: the module loader runs the purity checker
// over each module's defs and its resolved imports and refuses CXER0233 on a
// contradiction. Purity is NECESSARY and not sufficient — a module joins this
// list by ruling, with the case that motivated it, never because it happens to
// be pure.
pub const grammar_expression_modules = ['cx-stdlib/strings', 'cx-stdlib/math', 'cx-stdlib/re']

// run_grammar_expression evaluates a grammar's own expression — a rule's
// `[check]` (composition spec §4.9a) or a derived noun's `[fold]` (§4.12) — in
// the environment those sections define.
//
// It is NOT the cx:eval sandbox, and the difference is the defect it repairs
// (RULED: GE-0). `run_sandboxed_eval` installs THE CALLER'S `[?lib]` set as the
// non-widening allow-list, which is right for `cx:eval` — where the caller is
// the author of the fragment — and wrong here, where the author is the FEATURE
// and the caller is whoever emitted the intent. Measured before the fix: the
// same law admitted or refused depending on whether the emitting program
// happened to import `cx-stdlib/strings`. §4.9's whole claim is that a module
// and a grammar rule refuse the same intent for the same reason; a law whose
// meaning follows its caller does not meet it.
//
// So the environment is FIXED: the context bindings, the built-in operators,
// and exactly `grammar_expression_modules` pre-imported under their canonical
// prefixes (GE-2). The allow-list is pinned to that same set, so an expression
// can neither reach past it nor inherit from whoever called. A module call
// outside it is refused at COMPOSE (W10 / W13), never here — by the time this
// runs, the grammar has been gated.
fn run_grammar_expression(prog cx.ProgramNode, ctx map[string]cx.Node, mut env MatchEnv) !cx.Node {
	has_state := env.state != unsafe { nil }
	mut sub := new_sandbox_env()
	sub.state = env.state
	for k, v in ctx {
		sub.bind_set(k, v)
	}
	mut allowed := []string{cap: grammar_expression_modules.len}
	if has_state {
		for name in grammar_expression_modules {
			node := cx.LibNode{
				resolver_kind:   .registered_name
				resolver_source: name
			}
			mod := env.state.module_resolve(node) or {
				return error('the grammar-expression environment could not load `${name}`: ${err.msg()}')
			}
			prefix := module_call_prefix(node)
			register_module_members(mod, prefix, none, mut sub)!
			allowed << prefix
		}
	}
	mut prev_allow := ?[]string(none)
	if has_state {
		if p := env.state.tree_eval_lib_allow {
			prev_allow = p.clone()
		}
		env.state.tree_eval_lib_allow = allowed
		env.state.eval_depth++
	}
	result := eval_node(prog, mut sub) or {
		if has_state {
			env.state.eval_depth--
			env.state.tree_eval_lib_allow = prev_allow
		}
		return err
	}
	if has_state {
		env.state.eval_depth--
		env.state.tree_eval_lib_allow = prev_allow
	}
	return result
}

// run_sandboxed_eval is the §3.1–§3.2 sandbox itself, shared by tree-eval
// (`[?eval]` / `cx:eval-tree`) and string-eval (`cx:eval` / `cx:render`): a
// FRESH env carrying only the `$context` keys (no ambient capture of the
// caller's [?def] / [?fn] / [?for] / [?let] / [?with] bindings), the caller's
// [?lib] alias set installed as the non-widening allow-list (CXER4113), and
// the shared recursion counter bumped for the duration. Split out of
// run_tree_eval when cx:eval landed (#940 / VC-6) so BOTH eval forms answer
// to one sandbox implementation rather than two that can drift — §3.4 makes
// "reuses the cx:eval sandbox wholesale" normative, and the counter is ONE
// budget across the two by construction (§3.3).
fn run_sandboxed_eval(prog cx.ProgramNode, ctx map[string]cx.Node, mut env MatchEnv) !cx.Node {
	has_state := env.state != unsafe { nil }
	mut sub := new_sandbox_env()
	sub.state = env.state
	for k, v in ctx {
		sub.bind_set(k, v)
	}
	// §6.4.4 module non-widening (#808): capture the caller's `[?lib]` alias
	// set for the duration of the tree-eval, so eval_lib can refuse a lib the
	// caller did not have (CXER4113). NOT merely unenforced before this — the
	// sub-env shares `state`, and eval_lib registers into
	// state.module_table, so a `[?lib]` inside an evaluated tree WIDENED THE
	// CALLER'S OWN module table as a side effect. The depth-cap twin
	// (CXER4114, just above) was enforced; this half of the same sandbox rule
	// was not.
	//
	// Saved and restored rather than cleared, so a nested tree-eval narrows
	// against ITS caller and the outer one is unaffected on the way out.
	mut prev_allow := ?[]string(none)
	if has_state {
		if p := env.state.tree_eval_lib_allow {
			prev_allow = p.clone()
		}
		allowed := env.state.module_alias_names()
		env.state.tree_eval_lib_allow = allowed
		env.state.eval_depth++
	}
	result := eval_node(prog, mut sub) or {
		if has_state {
			env.state.eval_depth--
			env.state.tree_eval_lib_allow = prev_allow
		}
		return err
	}
	if has_state {
		env.state.eval_depth--
		env.state.tree_eval_lib_allow = prev_allow
	}
	return result
}

// ── cx:eval / cx:render — string-eval (modules/cx.md §2.2 + §3) ─────────────
//
// cx_mod_eval / cx_mod_render are the DISPATCH-BOUNDARY wrappers, and they
// exist for a measured reason. The `cx:` dispatch hook returns `?cx.Node`; a
// `!` error propagated out of it becomes `none`, the chain falls through to the
// next dispatcher, and the user is told `no callable "cx:eval"` — which is the
// silent-absence defect #940 is about, reproduced by the very function meant
// to fix it. Measured on the first build of this change: a fragment whose
// `[?lib]` widens raised CXER4113 inside the sandbox and the CALLER saw
// `no callable "cx:eval"`, making CXER4113 unobservable.
//
// So a raise crossing this boundary is converted to an err VALUE with
// closure_err_to_value — the same converter, for the same reason, that the
// closure-dispatch boundary uses so "a [?def] body that raises surfaces as
// [err code=… message=…] at the call site instead of being swallowed". An err
// value is also the better railway citizen: it auto-propagates through
// argument positions (code.md §9.2) and `[?fallback]` recovers it.
//
// NOTE (measured, pre-existing, NOT changed here): `cx:eval-tree` still
// dispatches with a bare `!` at eval.v and therefore still has the swallow —
// it is why #940's own method note records eval-tree answering
// `no callable "cx:eval-tree"` at zero args. Left alone deliberately: VC-6
// authorizes the ten, and changing a shipped function's error surface is its
// own issue.
//
// `cx:eval($source::string $context::map $opts::map=$nil) → any`, impure.
// The tree-eval twin with a PARSE STEP in front: the source string parses as a
// CX PROGRAM (cx.parse_program — the same reader `cx <file>` uses, so a
// fragment is exactly the language, not a subset), then the §3.1–§3.2 sandbox
// runs it. Every sandbox property is inherited from run_sandboxed_eval rather
// than re-implemented (§3.4 "reuses the cx:eval sandbox wholesale" read in the
// direction the spec actually orders it — cx:eval is the definition, eval-tree
// the parse-free dual):
//
//   §3.1 context-only bindings — the fresh env carries ONLY $context's keys.
//   §3.2 [?lib] narrowing-only  — CXER4113 on a widening [?lib].
//   §3.3 depth cap 8            — $opts `max-depth`, CXER4114, ONE counter
//                                 shared with cx:eval-tree AND with the
//                                 cx:render path (which routes through here).
//   capability                  — `eval`, CXER0271 when denied.
//
// The one thing tree-eval CANNOT raise (§3.4: "structurally unreachable") is
// live here: a malformed source string is CXER4100.
fn cx_mod_eval(args []cx.Node, mut env MatchEnv) cx.Node {
	return eval_string_fn(args, mut env) or { closure_err_to_value(err) }
}

fn cx_mod_render(args []cx.Node, mut env MatchEnv) cx.Node {
	return render_string_fn(args, mut env) or { closure_err_to_value(err) }
}

fn eval_string_fn(args []cx.Node, mut env MatchEnv) !cx.Node {
	// Arity is the §2.2 signature exactly: $source and $context are BOTH
	// required (only $opts carries `=$nil`). cx:eval-tree's $context DOES
	// default — the spec draws that distinction deliberately, so accepting a
	// one-argument cx:eval here would invent surface the spec withheld.
	if args.len < 2 || args.len > 3 {
		return mk_err('cx-err:CXER0100', 'cx:eval requires (\$source::string \$context::map \$opts::map=\$nil) — \$context is not optional')
	}
	if is_err_node(args[0]) {
		return args[0]
	}
	src := cx_mod_source_text(args[0]) or {
		return mk_err('cx-err:CXER0100', 'cx:eval: \$source must be a string of CX source text')
	}
	// map_value_to_bindings yields {} for a nil / non-map value, so an
	// explicit empty context is spelled {} and behaves as one.
	ctx := map_value_to_bindings(args[1])
	mut max_depth := tree_eval_default_depth
	if args.len > 2 {
		md, has_md := map_get_int(args[2], 'max-depth')
		if has_md {
			max_depth = md
		}
	}
	return run_string_eval(src, ctx, max_depth, mut env)!
}

// run_string_eval is the shared string-eval engine: capability gate, shared
// depth counter, parse, sandbox. Used by cx:eval and (through
// render_string_fn) by cx:render, so the §3.3 sentence "the counter increments
// on each cx:eval invocation including indirect invocation through cx:render"
// holds by construction rather than by a second bump.
fn run_string_eval(src string, ctx map[string]cx.Node, max_depth int, mut env MatchEnv) !cx.Node {
	if !cap_allowed('eval') {
		return mk_err('cx-err:CXER0271', 'eval capability denied — cx:eval requires the `eval` capability (run with --allow-eval)')
	}
	has_state := env.state != unsafe { nil }
	if has_state && env.state.eval_depth >= max_depth {
		return mk_err('cx-err:CXER4114', 'cx:eval recursion depth exceeded (max-depth=${max_depth})')
	}
	program := code_parse_program(src) or {
		return mk_err('cx-err:CXER4100', 'cx:eval: malformed CX source: ${err.msg()}')
	}
	return run_sandboxed_eval(program.body, ctx, mut env)!
}

// render_string_fn is `cx:render($template::string $context::map) → string`,
// impure — §2.2: "sugar for cx:serialize(cx:eval($t $ctx))". Implemented AS
// that composition (one eval engine, one serializer) so the two can never
// disagree; the "permission to stream output directly" §2.2 grants is a
// latitude about WHERE the bytes may go, not a different result value, and
// this engine has no streaming sink at a function-call return position.
//
// $opts is not part of cx:render's §2.2 signature, so the depth cap is the
// default 8 — and because the eval it performs goes through run_string_eval,
// it consumes the SAME budget as a direct cx:eval (§3.3's "including indirect
// invocation through cx:render").
fn render_string_fn(args []cx.Node, mut env MatchEnv) !cx.Node {
	// §2.2 gives cx:render exactly two parameters, neither defaulted.
	if args.len != 2 {
		return mk_err('cx-err:CXER0100', 'cx:render requires (\$template::string \$context::map)')
	}
	if is_err_node(args[0]) {
		return args[0]
	}
	tmpl := cx_mod_source_text(args[0]) or {
		return mk_err('cx-err:CXER0100', 'cx:render: \$template must be a string of CX source text')
	}
	ctx := map_value_to_bindings(args[1])
	evaluated := run_string_eval(tmpl, ctx, tree_eval_default_depth, mut env)!
	if is_err_node(evaluated) {
		return evaluated
	}
	return cx_mod_serialize([evaluated])
}

// map_value_to_bindings flattens a map value to a name → node map.
fn map_value_to_bindings(v cx.Node) map[string]cx.Node {
	mut out := map[string]cx.Node{}
	for e in v.map_entries() {
		if e.decl_kind() == '' {
			out[e.key_str()] = e.value
		}
	}
	return out
}

// map_get_int reads an integer-valued key from a map value.
fn map_get_int(v cx.Node, key string) (int, bool) {
	binds := map_value_to_bindings(v)
	val := binds[key] or { return 0, false }
	if val.is_scalar_node() {
		iv := val.scalar_value()
		if iv.is_int() {
			return int(iv.int_value()), true
		}
	}
	return 0, false
}


// dc_attr_holes counts a construction body's `[?attr]` holes: each adds one
// attribute and no item, so the builder sizes its buffers with it
// (cx-core-code#399).
fn dc_attr_holes(prog_items []cx.ProgramNode) int {
	mut n := 0
	for it in prog_items {
		if it is cx.ProgramDirective && it.name == 'attr' {
			n++
		}
	}
	return n
}
