@[has_globals]
module code

import cx
import os
import sync

// fused_stmt_scratch.v — cx-core-code#309 piece P19 (stmt_scratch; TPC-H q21's $supps and $lates,
// cx build --native): the arrays of a [?let]-bound grouping map that no value outlives come from
// the statement's scratch, not the heap.
//
//   [?let …
//     [= $supps [?to-map [?for [in $l $li] [= $s $l.l_suppkey] [group-by $l.l_orderkey]
//                 [yield ($key, [$count [$distinct $group/s]])]]]]
//     [= $ans [?to-array [?for [in $l $li] [where [> [$map:get $supps $l.l_orderkey] 1]] …]]]
//     …]
//
// q21's statement allocates 94.9 MB at SF1 against 43 MB of room before the heap's next
// collection (cell box-p-pc309p16t), so a collection is owed inside every run; with none the
// statement read 9.61 ms against 11.35 (cell box-p-pc309p19s0). Most of those bytes are the two
// maps' groups — each group's first row, rows, key and count, 24 bytes a group, 1.5 million
// groups a map — and the maps are read by [$map:get] alone, by comprehensions that end before
// the [?let] does.
//
// The rule (ss_only_gets): the value a [?let] binds is a [?to-map] of one comprehension, and
// every read of the name in the let's later clauses and body is `[$map:get NAME K]` inside a
// comprehension directly under [?to-array] or [?to-map] (evaluated whole where it stands — no
// closure, no bare [?for], no other form between). Such a map cannot leave the let: a
// [$map:get] answers one of its values, an int. Then the grouping's arrays (fa_run_two,
// fa_run_two_kept, fa_answers_un: ss_array) are paged scratch of the statement's (FaScratch,
// g_ss_scr), which the top-level form's end hands to the releaser (ss_stmt_end) after the maps'
// tables are dropped from fl_pre's list. Any other read, any other value, another thread than
// the one that runs the top-level forms: the heap, as before. Both let sites set the hint: the
// compiled and native tiers' (fcomp_eval_keep) and the walker's (let_value_eval).
//
// CX_STMT_SCRATCH=0 (ss_env_off) and g_ss_off (a test's): the heap, as before.

// g_ss_binds counts the bindings the rule admitted; g_ss_arrays the arrays served from the
// statement's scratch and g_ss_bytes their bytes; g_ss_released the top-level forms whose end
// released scratch (fused_stmt_scratch_test.v reads them all).
__global g_ss_binds = u64(0)
__global g_ss_arrays = u64(0)
__global g_ss_bytes = u64(0)
__global g_ss_released = u64(0)
__global g_ss_off = false

// g_ss_comp: the admitted binding's comprehension (its clauses' array, as g_fa_map_comp names
// it) while its value is evaluated; g_ss_tid: the thread running the top-level forms (0: none);
// g_ss_scr: the statement's scratch; g_ss_live: its bytes; g_ss_maps: the maps built over it;
// g_ss_lets: the rule's answer by binding, for the top-level form running (SsLet).
__global g_ss_comp = voidptr(unsafe { nil })
__global g_ss_tid = u64(0)
__global g_ss_scr = FaScratch{}
__global g_ss_live = u64(0)
__global g_ss_maps = []voidptr{}
__global g_ss_lets = map[u64]SsLet{}

const ss_env_off = os.getenv('CX_STMT_SCRATCH') == '0'

// ss_cap_bytes: a statement holding more scratch than this takes the heap for the rest (a def
// whose let runs many times in one top-level form: the heap's collections give those back)
const ss_cap_bytes = u64(1) << 30

// SsLet is the rule's answer for one binding within a top-level form: `hold` is the bound
// comprehension's clauses — the array whose address is the key, kept so that no other program
// text can take that address while the answer stands; `name` / `n`: the binding it was asked for.
struct SsLet {
	ok   bool
	name string
	n    int
	hold []cx.ProgramForClause
}

struct SsReads {
mut:
	gets  int
	other bool
}

// ss_only_gets answers whether every read of `name` in `rest` is [$map:get NAME K] inside a
// comprehension directly under [?to-array] or [?to-map], and there is one (see the file's head).
fn ss_only_gets(rest []cx.ProgramNode, name string, env &MatchEnv) bool {
	mut st := SsReads{}
	for r in rest {
		ss_gets_walk(r, name, env, false, mut st)
		if st.other {
			return false
		}
	}
	return st.gets > 0
}

// ss_gets_walk reads `n` for reads of `name`; `comp`: inside a comprehension that is evaluated
// whole where it stands.
fn ss_gets_walk(n cx.ProgramNode, name string, env &MatchEnv, comp bool, mut st SsReads) {
	if st.other || !fj_free(n, name) {
		return
	}
	match n {
		cx.ProgramCall {
			if comp && n.args().len == 2 && n.path().len == 0 && !n.fallible() && !n.must_succeed()
				&& n.arg_labels().all(it == '') && sp_is_map_get(n.name, env)
				&& fj_plain_read(n.args()[0], name) && !fj_free(n.args()[1], name) {
				st.gets++
				return
			}
			mut free := map[string]bool{}
			planar_free_in_steps(n.path(), map[string]bool{}, mut free)
			if name in free || n.name == name || n.name == '\$' + name {
				st.other = true
				return
			}
			for a in n.args() {
				ss_gets_walk(a, name, env, comp, mut st)
			}
		}
		cx.ProgramDirective {
			if n.path().len == 0 && n.name in ['to-array', 'to-map'] && n.slots().len == 1
				&& n.slots()[0].kind == .positional {
				sv := n.slots()[0].value
				if sv is cx.ProgramForComp {
					ss_comp_walk(sv, name, env, mut st)
					return
				}
			}
			// a form that may keep its body for later ([?fn], a [?def]) or that this walk does
			// not know: a whole read
			if comp || n.path().len > 0 || n.name !in ['do', 'let', 'if'] {
				st.other = true
				return
			}
			for s in n.slots() {
				ss_gets_walk(s.value, name, env, false, mut st)
			}
		}
		cx.ProgramForComp {
			// a comprehension under no [?to-array] / [?to-map] may be walked after the let
			if !comp {
				st.other = true
				return
			}
			ss_comp_walk(n, name, env, mut st)
		}
		cx.ProgramLiteral {
			// a literal with a step path, a def's parameters (a function written in place) or a
			// computed name: a whole read
			if fj_literal_opaque(n) {
				st.other = true
				return
			}
			// a binding clause `[= $x V]` and an operator form `[> A B]` are literals: their parts
			// are items, slots and attributes (a bare $NAME among them is refused below)
			for child in n.items() {
				ss_gets_walk(child, name, env, comp, mut st)
			}
			for sl in n.slots() {
				ss_gets_walk(sl.value, name, env, comp, mut st)
			}
			for at in n.attrs() {
				ss_gets_walk(at.value, name, env, comp, mut st)
			}
		}
		else {
			st.other = true
		}
	}
}

fn ss_comp_walk(f cx.ProgramForComp, name string, env &MatchEnv, mut st SsReads) {
	if f.path.len > 0 {
		st.other = true
		return
	}
	for c in f.clauses {
		if c.bind == name {
			st.other = true
			return
		}
		if _ := c.pattern {
			st.other = true
			return
		}
	}
	for item in cx.for_comp_children(f) {
		ss_gets_walk(item.node, name, env, true, mut st)
		if st.other {
			return
		}
	}
}

// ss_bind_begin: `ast`, the value a [?let] binds to `name`, is about to be evaluated; `rest` is
// the let's later clauses and body. Sets the hint when the rule admits it (asked once a binding
// a top-level form: g_ss_lets, by the bound comprehension's clauses); answers the
// hint before and the scratch's arrays so far (ss_bind_end's).
fn ss_bind_begin(ast cx.ProgramNode, name string, rest []cx.ProgramNode, env &MatchEnv) (voidptr, int) {
	prev := g_ss_comp
	n0 := g_ss_scr.maps.len
	if ss_env_off || g_ss_off || g_ss_tid == 0 || name == '' || rest.len == 0 {
		return prev, n0
	}
	// piece P19 stmt-scratch-tmp: a [?for-map] (a comprehension whose outer form is a map) under
	// the same rule; its tables are the arena's (fused_stmt_tmp.v), so not with that switch off
	mut fm := false
	if ast is cx.ProgramForComp {
		fm = ast.outer_form == .map && ast.path.len == 0 && !st_env_off && !g_st_off
	}
	if ast is cx.ProgramDirective {
		if ast.name != 'to-map' || ast.path().len > 0 || ast.slots().len != 1
			|| ast.slots()[0].kind != .positional {
			return prev, n0
		}
	}
	if ast is cx.ProgramDirective || fm {
		sv := if ast is cx.ProgramDirective { ast.slots()[0].value } else { ast }
		if sv is cx.ProgramForComp {
			if sync.thread_id() != g_ss_tid {
				return prev, n0
			}
			key := u64(voidptr(sv.clauses.data))
			mut ok := false
			mut known := false
			if key in g_ss_lets {
				e := g_ss_lets[key]
				if e.name == name && e.n == rest.len {
					ok = e.ok
					known = true
				}
			}
			if !known {
				ok = ss_only_gets(rest, name, env)
				g_ss_lets[key] = SsLet{
					ok:   ok
					name: name
					n:    rest.len
					hold: sv.clauses
				}
			}
			if ok {
				g_ss_comp = voidptr(sv.clauses.data)
				g_ss_binds++
			}
		}
	}
	return prev, n0
}

// ss_bind_end puts the earlier hint back; a map built while scratch was served is listed
// (ss_stmt_end drops its table).
fn ss_bind_end(prev voidptr, n0 int, v cx.Node, ok bool) {
	// (piece P19 stmt-scratch-tmp: an admitted binding's map is listed whether its arrays are the
	// scratch's or the arena's — the rule admitted it, so its tables die with the statement)
	if ok && (g_ss_scr.maps.len > n0 || g_ss_comp != prev) && v.is_map_node() && !v.map_is_shaped() {
		g_ss_maps << voidptr(v.map_node())
	}
	g_ss_comp = prev
}

// ss_on answers whether the grouping kernel running now is the admitted binding's own (the
// comprehension [?to-map] named, g_fa_map_comp) on the top-level forms' thread.
@[inline]
fn ss_on() bool {
	return !isnil(g_ss_comp) && g_fa_map_comp == g_ss_comp && g_ss_live < ss_cap_bytes
		&& sync.thread_id() == g_ss_tid
}

// ss_array answers an array of n slots, not zero-filled, every slot written before it is read
// (fa_unfilled's promise): the statement's scratch when the kernel is the admitted binding's
// (ss_on) and the array is a paged one (fa_scratch), else the heap's.
fn ss_array[T](n int) []T {
	if ss_on() {
		k := g_ss_scr.maps.len
		a := fa_scratch[T](mut g_ss_scr, n)
		if g_ss_scr.maps.len > k {
			b := u64(n) * u64(sizeof(T))
			g_ss_arrays++
			g_ss_bytes += b
			g_ss_live += b
		}
		return a
	}
	return fa_unfilled[T](n)
}

// ss_stmt_begin: eval_top_level_each starts; true when this call's thread now owns the
// statement's scratch (a nested call, or another thread's, owns nothing).
fn ss_stmt_begin() bool {
	if ss_env_off || g_ss_tid != 0 {
		return false
	}
	g_ss_tid = sync.thread_id()
	g_st_mine = true
	return true
}

// ss_stmt_end: a top-level form of the owner's ended. The maps built over the statement's
// scratch leave fl_pre's list (their tables read the scratch), and the scratch goes to the
// releaser (FaScratch.release).
@[noinline]
fn ss_stmt_end() {
	if g_ss_lets.len > 0 {
		g_ss_lets = map[u64]SsLet{}
	}
	// the arena's blocks are this thread's to read here: no kernel of the statement runs
	if g_ss_scr.maps.len == 0 && g_st_maps.len == 0 {
		if g_ss_maps.len > 0 {
			g_ss_maps = []voidptr{}
		}
		return
	}
	if g_ss_maps.len > 0 {
		g_fl_pre_mu.lock()
		mut keep := []FlPre{cap: g_fl_pre.len}
		for e in g_fl_pre {
			if e.mp !in g_ss_maps {
				keep << e
			}
		}
		g_fl_pre = unsafe { keep }
		g_fl_pre_mu.unlock()
		g_ss_maps = []voidptr{}
	}
	if g_ss_scr.maps.len > 0 {
		g_ss_scr.release()
		g_ss_live = 0
	}
	if g_st_maps.len > 0 {
		st_release()
	}
	g_ss_released++
}

// ss_stmt_done: the owner's eval_top_level_each returns.
fn ss_stmt_done() {
	ss_stmt_end()
	g_ss_tid = 0
	g_st_mine = false
}
