module code

// planar_query.v — the Ring-1 half of the L99 quoted planar store query
// (store.md §6.2; W6 of the I5 stream-2 ledger): static slice-set
// extraction (the L100 which-sources walk) and the sandboxed executor.
// The Ring-2 orchestration (handle resolution, the authz-slice layer, the
// wire) lives in vcx/platform/stdlib_store.v; this file owns everything
// that is a pure function of the query TEXT plus the execution sandbox.
//
// The quoted comprehension arrives as `[cx:expr '<source>']` (the [?quote]
// lowering — quoted trees lower to plain authorable CX text), so the whole
// pipeline is string-as-source: parse → §7.8 membership → slice extraction
// → L96 rewrite → sandboxed evaluation. The plan address of the same
// source (cx:plan-address / code.md §7.9) is the caching identity.

import cx

// planar_query_source extracts the source text from a quoted-comprehension
// value: the `[cx:expr '<source>']` lowering (a one-string-child element).
// Returns none for any other shape (the caller's typed refusal).
pub fn planar_query_source(v cx.Node) ?string {
	if v.is_element() {
		v_el := v.element()
		if v_el.name == 'cx:expr' && v_el.items.len == 1 {
			it := v_el.items[0]
			if it.is_scalar_node() {
				sv := it.scalar_value()
				if sv.is_string() {
					return sv.string_value()
				}
			}
			if it.is_text_node() {
				it_txt := it.text_node()
				return it_txt.value
			}
		}
	}
	return none
}

// PlanarSliceRef is one extracted source slice: kind ('store'|'journal'),
// the handle's binding NAME (resolved against the caller's bindings by the
// Ring-2 layer), and the literal path/stream.
pub struct PlanarSliceRef {
pub:
	kind   string
	handle string
	path   string
}

// planar_extract_slices extracts the STATIC slice set from a planar member
// — the L100 which-sources consumer, authored on the ONE walk
// (for_comp_children): every [$store:source …] / [$journal:source …] call
// with its literal path. The §6.5.1 purity theorem makes this set exactly
// the query's read set (membership refuses every other effect). Errors:
// a non-literal path (the slice set must be static — the caller maps to
// CXER5012) or a non-bare-binding handle argument.
pub fn planar_extract_slices(n cx.ProgramNode) ![]PlanarSliceRef {
	mut out := []PlanarSliceRef{}
	planar_slices_walk(n, mut out)!
	// dedup (handle, path) pairs — one authz check per distinct slice.
	mut seen := map[string]bool{}
	mut dedup := []PlanarSliceRef{}
	for s in out {
		key := '${s.kind}\x00${s.handle}\x00${s.path}'
		if key in seen {
			continue
		}
		seen[key] = true
		dedup << s
	}
	return dedup
}

// PlanarYieldShape is one `[yield …]` output shape: the element NAME it
// constructs and the field names it carries (attributes and element children
// alike — a consumer that asks "which fields does this produce" does not care
// which spelling the author used).
pub struct PlanarYieldShape {
pub:
	name   string
	fields []string
}

// PlanarCompShape is a comprehension's STATIC shape: the LITERAL sources its
// generators scan and the output shapes its yields construct. It is the same
// static-extraction seam `planar_extract_slices` occupies for source-reference
// builtins, for the other way a generator names its input — a literal string.
// A consumer that must decide, before running anything, WHAT a comprehension
// reads and WHAT it produces reads it here (planar_algebra.md's mandate: static
// dependency extraction).
//
// A generator whose source is not a literal contributes no entry: this answers
// what can be known statically, and says so by omission rather than by
// guessing.
pub struct PlanarCompShape {
pub:
	sources []string
	yields  []PlanarYieldShape
}

// planar_bind_literal_sources rewrites a comprehension's LITERAL generator
// sources into BINDINGS, and reports the binding name it chose for each.
//
// A generator may name its input as a literal — `[?for [in $o 'orders/order']
// …]` — where the string is a NAME the host resolves, not a value the language
// knows. The evaluator has no such notion (a string source is a string), so a
// host that resolves names rewrites them before evaluating: each distinct
// literal becomes `$<prefix><n>`, and the caller binds that name to whatever
// the name denotes. The rewrite is STRUCTURAL — the spans come from the parsed
// generator sources, so a literal appearing anywhere else in the fragment (as
// data, inside a `[where]`, in a yielded attribute) is untouched.
//
// Returns the rewritten source and `literal → binding name`.
pub fn planar_bind_literal_sources(src string, prefix string) !(string, map[string]string) {
	program := code_parse_program(src) or {
		return error('does not parse: ${err.msg()}')
	}
	mut spans := []int{}
	mut lits := []string{}
	planar_source_spans(program.body, mut spans, mut lits)
	if spans.len == 0 {
		return src, map[string]string{}
	}
	mut names := map[string]string{}
	mut n := 0
	for l in lits {
		if l in names {
			continue
		}
		names[l] = '${prefix}${n}'
		n++
	}
	// splice RIGHT TO LEFT so each offset still addresses the original text
	// Sorted right-to-left through a plain comparator over (offset, index)
	// pairs — not a closure over `spans` (#1374: V closures do not run under
	// wasm32).
	mut order := []PlanarSpanAt{cap: spans.len}
	for i, off in spans {
		order << PlanarSpanAt{
			off: off
			idx: i
		}
	}
	order.sort_with_compare(planar_span_at_desc)
	mut out := src
	for sp in order {
		i := sp.idx
		off := sp.off
		if off < 0 || off >= out.len {
			continue
		}
		q := out[off]
		if q != `'` && q != `"` {
			continue
		}
		mut end := off + 1
		for end < out.len && out[end] != q {
			end++
		}
		if end >= out.len {
			continue
		}
		out = out[..off] + '\$' + names[lits[i]] + out[end + 1..]
	}
	return out, names
}

// PlanarSpanAt pairs a string-literal source offset with its index into the
// parallel `lits`, so the splice order can be sorted without a closure.
struct PlanarSpanAt {
	off int
	idx int
}

// planar_span_at_desc orders offsets right-to-left (largest first).
fn planar_span_at_desc(a &PlanarSpanAt, b &PlanarSpanAt) int {
	return b.off - a.off
}

fn planar_source_spans(n cx.ProgramNode, mut spans []int, mut lits []string) {
	match n {
		cx.Program {
			planar_source_spans(n.body, mut spans, mut lits)
		}
		cx.ProgramForComp {
			for c in n.clauses {
				if c.kind != .generator {
					continue
				}
				s := c.source or { continue }
				if s is cx.ProgramLiteral && s.kind == .string_lit {
					spans << s.pos().offset
					lits << s.str_val()
				}
			}
			for item in cx.for_comp_children(n) {
				planar_source_spans(item.node, mut spans, mut lits)
			}
		}
		cx.ProgramCall {
			for a in n.args() {
				planar_source_spans(a, mut spans, mut lits)
			}
		}
		cx.ProgramDirective {
			for s in n.slots() {
				planar_source_spans(s.value, mut spans, mut lits)
			}
		}
		cx.ProgramLiteral {
			for it in n.items() {
				planar_source_spans(it, mut spans, mut lits)
			}
			for s in n.slots() {
				planar_source_spans(s.value, mut spans, mut lits)
			}
			for a in n.attrs() {
				planar_source_spans(a.value, mut spans, mut lits)
			}
		}
		else {}
	}
}

// planar_comprehension_shape_src is planar_comprehension_shape over SOURCE —
// the form a comprehension takes when it is carried as data (a quoted planar
// fragment, store.md §6.2's own shape).
pub fn planar_comprehension_shape_src(src string) !PlanarCompShape {
	program := code_parse_program(src) or {
		return error('does not parse: ${err.msg()}')
	}
	return planar_comprehension_shape(program.body)!
}

// planar_comprehension_shape extracts the static shape of every comprehension
// in a program fragment.
pub fn planar_comprehension_shape(n cx.ProgramNode) !PlanarCompShape {
	mut srcs := []string{}
	mut ys := []PlanarYieldShape{}
	planar_shape_walk(n, mut srcs, mut ys)
	return PlanarCompShape{
		sources: srcs
		yields:  ys
	}
}

fn planar_shape_walk(n cx.ProgramNode, mut srcs []string, mut ys []PlanarYieldShape) {
	match n {
		cx.Program {
			planar_shape_walk(n.body, mut srcs, mut ys)
		}
		cx.ProgramForComp {
			for c in n.clauses {
				if c.kind != .generator {
					continue
				}
				s := c.source or { continue }
				if s is cx.ProgramLiteral && s.kind == .string_lit {
					if s.str_val() !in srcs {
						srcs << s.str_val()
					}
				}
			}
			ys << planar_yield_shape(n.yield)
			for item in cx.for_comp_children(n) {
				planar_shape_walk(item.node, mut srcs, mut ys)
			}
		}
		cx.ProgramCall {
			for a in n.args() {
				planar_shape_walk(a, mut srcs, mut ys)
			}
		}
		cx.ProgramDirective {
			for s in n.slots() {
				planar_shape_walk(s.value, mut srcs, mut ys)
			}
		}
		cx.ProgramLiteral {
			for it in n.items() {
				planar_shape_walk(it, mut srcs, mut ys)
			}
			for s in n.slots() {
				planar_shape_walk(s.value, mut srcs, mut ys)
			}
			for a in n.attrs() {
				planar_shape_walk(a.value, mut srcs, mut ys)
			}
		}
		else {}
	}
}

// planar_yield_shape reads one yield expression's constructed element name and
// the fields it carries. A yield that constructs no element (a bare binding, a
// scalar) has no name and no fields, which is itself the answer a caller needs.
fn planar_yield_shape(y cx.ProgramNode) PlanarYieldShape {
	if y is cx.ProgramLiteral {
		mut fields := []string{}
		for a in y.attrs() {
			if a.name !in fields {
				fields << a.name
			}
		}
		for it in y.items() {
			if it is cx.ProgramLiteral && it.name() != '' {
				if it.name() !in fields {
					fields << it.name()
				}
			}
		}
		return PlanarYieldShape{
			name:   y.name()
			fields: fields
		}
	}
	return PlanarYieldShape{}
}

fn planar_slices_walk(n cx.ProgramNode, mut out []PlanarSliceRef) ! {
	match n {
		cx.Program {
			planar_slices_walk(n.body, mut out)!
		}
		cx.ProgramForComp {
			// the ONE walk: every child node of the comprehension exactly
			// once — clause sources/exprs, yield, yield-value.
			for item in cx.for_comp_children(n) {
				planar_slices_walk(item.node, mut out)!
			}
		}
		cx.ProgramCall {
			if n.name in planar_source_ref_names {
				kind := if n.name == 'store:source' { 'store' } else { 'journal' }
				if n.args().len < 2 {
					return error('a [\$${n.name}] source reference needs (handle, path)')
				}
				handle := n.args()[0]
				if handle !is cx.ProgramBinding {
					return error('a [\$${n.name}] handle must be a bare enclosing-scope binding (code.md §7.8 point 3)')
				}
				hb := handle as cx.ProgramBinding
				if hb.path().len > 0 {
					return error('a [\$${n.name}] handle must be a bare binding (got a path expression)')
				}
				parg := n.args()[1]
				mut path := ''
				if parg is cx.ProgramLiteral && parg.kind == .string_lit {
					path = parg.str_val()
				} else if parg is cx.ProgramLiteral && parg.kind == .atom_lit {
					// journal streams may be spelled as atoms (:default)
					path = ':${parg.str_val()}'
				} else {
					return error('the [\$${n.name}] path/stream must be a literal — the slice set is extracted statically, authorize-before-execute needs it (store.md §6.2)')
				}
				out << PlanarSliceRef{
					kind:   kind
					handle: hb.name
					path:   path
				}
				return
			}
			for a in n.args() {
				planar_slices_walk(a, mut out)!
			}
		}
		cx.ProgramDirective {
			for s in n.slots() {
				planar_slices_walk(s.value, mut out)!
			}
		}
		cx.ProgramLiteral {
			for it in n.items() {
				planar_slices_walk(it, mut out)!
			}
			for s in n.slots() {
				planar_slices_walk(s.value, mut out)!
			}
			for a in n.attrs() {
				planar_slices_walk(a.value, mut out)!
			}
		}
		cx.ProgramPattern {
			for a in n.attrs {
				if v := a.value {
					planar_slices_walk(v, mut out)!
				}
			}
			for child in n.body {
				planar_slices_walk(child, mut out)!
			}
		}
		cx.ProgramSliceAccess {
			for ax in n.axes {
				if s := ax.start {
					planar_slices_walk(s, mut out)!
				}
				if s := ax.stop {
					planar_slices_walk(s, mut out)!
				}
				if s := ax.step {
					planar_slices_walk(s, mut out)!
				}
			}
		}
		else {}
	}
}

// planar_query_narrowed_caps — the L99 narrowed set: everything the pure
// fragment cannot legitimately need is denied for the query's dynamic
// extent. read/net stay — they are what source scans use; eval is denied
// INSIDE (membership already refuses [?eval] statically — this is the
// defense-in-depth layer).
const planar_query_narrowed_caps = ['write', 'env', 'clock', 'random', 'subprocess', 'eval',
	'secret-reveal', 'keychain', 'ffi']

// planar_query_execute runs a MEMBERSHIP-CHECKED planar comprehension in
// the L99 sandbox: the `eval` host capability gates entry (quoted code is
// dynamic execution — the shipped [?eval] posture), the narrowed cap set
// is installed for the dynamic extent, and the isolated environment
// receives ONLY `bindings` (the resolved source-ref handles — the purity
// theorem's "exactly its source set"). The stdlib store/journal modules
// are activated inside the sandbox (the source-ref verbs are the one
// effect surface the fragment is allowed). Returns the comprehension's
// own relation, or an err VALUE.
pub fn planar_query_execute(prog cx.ProgramNode, bindings map[string]cx.Node, mut env MatchEnv) cx.Node {
	if !cap_allowed('eval') {
		return mk_err('cx-err:CXER0271',
			'eval capability denied — the host-capability layer: a quoted planar query executes through the sandboxed [?eval] and requires the `eval` capability (run with --allow-eval)')
	}
	saved := caps_push_narrowed(planar_query_narrowed_caps)
	defer {
		caps_restore(saved)
	}
	mut sub := new_sandbox_env()
	sub.state = env.state
	for k, v in bindings {
		sub.bind_set(k, v)
	}
	// activate the source-ref modules in the sandbox (fresh env = no
	// [?lib] state; the source verbs are the fragment's one effect
	// surface), and the pure geo module under its default name `geo`
	// (store.md §6.2; geo.md §3: construction, distance and bearing,
	// bounding-box and polygon operations, normalization — pure functions,
	// no effect, so the purity theorem's read set is unchanged). A quote
	// captures no environment, so the caller's own [?lib] aliases do not
	// travel: the sandbox binds the default name, identically local and on
	// a remote handle (cx-core-code#238).
	prelude := code_parse_program("[?lib 'cx-platform/store'] [?lib 'cx-platform/journal'] [?lib 'cx-stdlib/geo']") or {
		return mk_err('cx-err:CXER0001', 'planar query sandbox: prelude parse failed: ${err.msg()}')
	}
	eval_node(prelude.body, mut sub) or {
		return mk_err('cx-err:CXER0001', 'planar query sandbox: prelude failed: ${err.msg()}')
	}
	body := if prog is cx.Program { prog.body } else { prog }
	result := eval_node(body, mut sub) or { return unwrap_guard_err(err) or { mk_err('cx-err:CXER0001',
		'planar query execution failed: ${err.msg()}') } }
	if is_err_value(result) {
		return result
	}
	// materialize the relation (a comprehension may return a lazy
	// iterator) into the SAME plain sequence shape the CXPath query verb
	// returns — one rendering convention, byte-parity with the wire path.
	return cx.mk_element(cx.Element{
		name:  seq_marker_name
		items: iterate(result)
	})
}
