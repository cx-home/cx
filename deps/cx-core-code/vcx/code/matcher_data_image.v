module code

import cx

// matcher_data_image.v — matching a pattern that arrived as DATA.
//
// `[?match]`'s patterns are authored in code and reach the matcher as
// cx.ProgramPattern. A pattern can also arrive as a DATA TREE: the CXDM image
// `[?quote FORM]` builds, whose bare `$x` holes are the authorable
// cx.HoleNode (I1 row 9 / L78, `program_node_to_data_q`). RULED: 1294-a2
// requires that such a pattern bind its holes by exactly the rules `[?match]`
// binds them by —
//
//   [$xap:on $rt [?quote [do :create [id $x]]] HANDLER]
//
// — so this file does NOT grow a second comparator. It lowers the data image
// with the existing `data_to_program_node` (the same lowering `[?eval]` uses)
// and runs the existing `match_value_pattern` over the result. One pattern
// language (C7).
//
// It adds exactly ONE thing to the engine: the arm for
// cx.ProgramLiteral{kind: .cx_element}, which is what an ELEMENT inside a
// lowered data pattern becomes.
//
// That arm cannot move an authored pattern's meaning, and the reason is a
// parser fact, not an assumption: `parse_match_pattern`
// (cx/program_parser.v:3670) is the single reader for all three pattern
// positions, and a `[`-led pattern goes to `parse_array_pattern` (.array_lit)
// or `parse_bracket(.pattern)` (cx.ProgramPattern). A .cx_element literal is
// minted only by the EXPRESSION-mode element parse (:2577 → :2910), which no
// pattern position reaches. Before this arm existed a .cx_element in pattern
// position fell through to `scalar_literal_matches` and could only ever
// return false, so the arm's whole reachable effect is on patterns that
// arrived as data.

// match_data_pattern matches the DATA IMAGE of a pattern against a value and
// returns the bindings its holes produced — an empty map for a hole-free
// pattern that matched, `none` on a miss.
//
// The env is FRESH rather than the caller's: a pattern hole is written, never
// read, so nothing in the caller's scope can be consulted, and a fresh env
// makes every binding in the result a hole of this pattern (no diffing
// against the caller's frame, no chance of reporting one of its bindings as a
// hole). Per `match_pattern`'s own note the returned env's `state` is nil, so
// the bindings are COPIED out here and the env never reaches an evaluator
// entry point.
pub fn match_data_pattern(pattern cx.Node, val cx.Node) ?map[string]cx.Node {
	pat := data_to_program_node(pattern) or { return none }
	mut env := MatchEnv{
		frame:        &Frame{}
		closures:     map[string]&Closure{}
		state:        unsafe { nil }
		anon_counter: 0
	}
	if !match_value_pattern(pat, val, mut env) {
		return none
	}
	return env.bind_snapshot()
}

// match_cx_element_literal matches a lowered data-image element pattern
// against an element value. The rules, and why each is the one it is:
//
//   - The head NAME must be equal. A data image is a literal tree; it has no
//     head-predicate vocabulary (`[* …]`, `[a|b …]`), so a name is a name.
//   - Every attribute the pattern NAMES must be present on the value, and its
//     sub-pattern must match that attribute's scalar. An attribute the
//     pattern does not name is unconstrained — the pattern is a constraint,
//     not a census.
//   - The pattern's body items must appear among the value's body items IN
//     ORDER, and the value may carry MORE. This is the rule the caller needs:
//     an act carries fields the pattern does not mention, so an exact-arity
//     body would force a pattern that names one field to name them all. Order
//     is still honored, so `[do [a $x] [b $y]]` cannot match `[do [b 1] [a 2]]`
//     — a pattern that reads as a shape keeps reading as one.
//   - An empty pattern body constrains the head name only.
//
// Sub-patterns recurse through `match_value_pattern`, so a hole, a literal, a
// nested element, a collection pattern and a typed bind all mean inside a data
// pattern what they mean inside an authored one.
fn match_cx_element_literal(pat cx.ProgramLiteral, val cx.Node, mut env MatchEnv) bool {
	if !val.is_element() {
		return false
	}
	el := val.element()
	if el.name != pat.name() {
		return false
	}
	mut snap := env.clone()
	for ap in pat.attrs() {
		sv := el.attr_val(ap.name) or { return false }
		if !match_value_pattern(ap.value, cx.mk_scalar_node(cx.ScalarNode{ value: sv }), mut snap) {
			return false
		}
	}
	// Ordered-subsequence walk. `vi` never rewinds: a value item that failed
	// one pattern item is not retried against it, which keeps the walk linear
	// and makes the match deterministic (the FIRST value item that fits a
	// pattern item is the one it binds).
	mut vi := 0
	for ip in pat.items() {
		mut hit := false
		for vi < el.items.len {
			mut trial := snap.clone()
			if match_value_pattern(ip, el.items[vi], mut trial) {
				snap = trial
				vi++
				hit = true
				break
			}
			vi++
		}
		if !hit {
			return false
		}
	}
	env = snap
	return true
}
