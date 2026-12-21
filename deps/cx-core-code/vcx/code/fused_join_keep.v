@[has_globals]
module code

import cx
import os

// fused_join_keep.v — a join bound by a [?let] gathers only the fields the let's readers name
// (cx-core-code#309, the H2O join programs; fused_join_keep_test.v).
//
//   [?let [= $jn [?to-array [?for [in $a $x] [in $b $y] [where [= $a.id1 $b.id1]] [yield {…}]]]]
//     ({v1: [$sum [?to-array [?for [in $r $jn] [yield $r.v1]]]], …, n: [$count $jn]})]
//
// let_value_eval (prefix_lazy.v, the shared front: both tiers evaluate a [?let] through it) reads
// the rest of the let before it evaluates the binding's value: when the value is a join the
// kernel may answer (fj_keep_comp_of: two generators, one [where], a map literal yield) and every
// read of the name is one of
//
//   - [$count $name] (the program's `count` not rebound), or
//   - a comprehension whose first generator walks it — [?for [in $r $name] …] — and that reads
//     $r only by field: $r.F (plain member steps) or [$map:get $r "F"] (cx-stdlib/map's get by a
//     string literal), the name itself read nowhere else in it and $r never rebound,
//
// it names those fields for the join (g_fj_keep, matched by the comprehension's own clauses, as
// g_fa_map_comp is). The join kernel (eval_for_comp_fused_join), once it has found every yielded
// field a plain column of one side — read with no effect and no refusal — gathers only the named
// ones (fj_keep_outs): a record without the others answers each such reader what the whole
// record answers. A reader that names a field the yield does not hold, and every other read (the
// record itself, the list handed to a call, a computed step, a pattern), keeps every field; the
// walker and every other pass never read the hint.

// FjKeep is the hint: the join comprehension's clauses (its identity) and the fields read.
// wbind / wcl (fused_join_where: cx-core-code#309, TPC-H q14): when the name's one read is a
// comprehension over it, that comprehension's binder and its leading [where] clauses — the join
// may leave out a left row they drop (fj_pre_keep); empty for two readers or a [$count] of the
// join, which read the rows a [where] drops.
@[heap]
struct FjKeep {
	comp   voidptr
	fields []string
	wbind  string
	wcl    []cx.ProgramForClause
	// sums (fused_join_sum.v, cx-core-code#270): every reader a [$sum] of one field, set only
	// from the walker's [?let] (let_value_eval) — the join is then answered from its matches
	sums []FjSum
}

__global g_fj_keep = &FjKeep(unsafe { nil })

// g_fj_pruned counts the joins gathered with fewer fields than they yield (a test reads it).
__global g_fj_pruned = u64(0)

// g_fj_direct counts the joins whose probe read a direct table (FjDirect, fused_join.v; a test reads it).
__global g_fj_direct = u64(0)

// cx-core-code#309 piece 112 (direct_par, fused_join.v's fj_direct): the direct tables made on
// the workers, the test's switch and the test's least keys
__global g_fj_direct_par = u64(0)
__global g_fj_direct_par_off = false
__global g_fj_direct_par_min = 0

// fj_keep_off (CX_FUSED_JOIN_KEEP=0): every yielded field is gathered (a measurement reads both).
const fj_keep_off = os.getenv('CX_FUSED_JOIN_KEEP') == '0'

// g_fj_keep_sites counts the hints set at a compiled or native comprehension site (fj_keep_begin
// from exec_fcomp and the native 'fcomp' host): the tiers that bind a [?let]'s names themselves
// and hand only the comprehension to the interpreter, where let_value_eval never runs — a
// `cx build --native` executable of the H2O join programs gathered every field (cell box-p-cea21:
// cx.int_bounds under the gather of j1q1, whose two read fields are floats).
// g_fj_keep_test_off (a test's): no hint anywhere.
__global g_fj_keep_sites = u64(0)
__global g_fj_keep_test_off = false

// fj_keep_begin sets the hint for `v`, the value a [?let] binds to `name`, from the rest of the
// let (`rest`: its later clauses and body, as let_value_eval reads them) and answers whether it
// did and the hint before it — the caller puts that back once `v` is evaluated. Nothing is set
// for a value that is no join of the kernel's shape, for a read of the name that is no field
// read, or with the switch off.
fn fj_keep_begin(v cx.ProgramNode, name string, rest []cx.ProgramNode, env &MatchEnv, sites &FjSumSites) (bool, &FjKeep) {
	prev := unsafe { g_fj_keep }
	if fj_keep_off || g_fj_keep_test_off || name == '' || rest.len == 0 {
		return false, prev
	}
	if !(v is cx.ProgramForComp || v is cx.ProgramDirective) {
		return false, prev
	}
	jc := fj_keep_comp_of(v) or {
		// cx-core-code#270: a [$join A B {… as: :records}] the let binds (H2O j1q3)
		mut jk := fj_keep_join_hint(v, rest, name, env, !isnil(sites)) or { return false, prev }
		if jk.sums.len > 0 && (isnil(sites) || jk.sums.any(it.comp !in sites.comps)) {
			jk = &FjKeep{
				comp:   jk.comp
				fields: jk.fields
			}
		}
		g_fj_keep = jk
		g_fj_keep_sites++
		return true, prev
	}
	mut k := fj_keep_hint(jc, rest, name, env, !isnil(sites)) or { return false, prev }
	// cx-core-code#270: sums only when every [$sum] reader was compiled as the interpreter's call
	// (an .fcomp node): a compiled reader would read the answer's records, which hold no field
	if k.sums.len > 0 && (isnil(sites) || k.sums.any(it.comp !in sites.comps)) {
		k = &FjKeep{
			comp:   k.comp
			fields: k.fields
			wbind:  k.wbind
			wcl:    k.wcl
		}
	}
	g_fj_keep = k
	g_fj_keep_sites++
	return true, prev
}

// FjLet is a [?let]'s binding of a comprehension the compiled and native tiers evaluate through
// fcomp_eval: the name and the let's later clauses and body (CN.klet, NHost.klet).
struct FjLet {
	name string
	rest []cx.ProgramNode
	// sites: the [$sum] calls this tier compiled as .fcomp nodes (CCtx.fsums): the join is
	// answered from its matches only when each [$sum] reader is one (fused_join_sum.v)
	sites &FjSumSites = unsafe { nil }
}

// fcomp_eval_keep is fcomp_eval with the join's keep hint for `kl` (nil: none) set around it
// (fj_keep_begin) and the earlier hint put back after it, answered or not. noinline: its locals
// stay out of the frames of exec_fcomp and native_host_call_x (native_try_frame_test).
@[noinline]
fn fcomp_eval_keep(ast cx.ProgramNode, keys []string, vals []cx.Node, kl &FjLet, mut env MatchEnv) !cx.Node {
	if isnil(kl) {
		return fcomp_eval(ast, keys, vals, mut env)
	}
	// cx-core-code#309 piece P19: a map read by [$map:get] alone (fused_stmt_scratch.v)
	sprev, sn0 := ss_bind_begin(ast, kl.name, kl.rest, &env)
	kset, kprev := fj_keep_begin(ast, kl.name, kl.rest, &env, kl.sites)
	v := fcomp_eval(ast, keys, vals, mut env) or {
		if kset {
			g_fj_keep = kprev
			g_sj_keep_comp = unsafe { nil }
		}
		ss_bind_end(sprev, sn0, cx.Node{}, false)
		return err
	}
	if kset {
		g_fj_keep = kprev
		g_sj_keep_comp = unsafe { nil }
	}
	ss_bind_end(sprev, sn0, v, true)
	return v
}

// FjReads is the walk's answer: the fields read, whether any read was found, and whether one of
// them is no field read (`other`).
struct FjReads {
mut:
	fields []string
	found  bool
	other  bool
	// readers: the comprehensions that walk the name; counts: its [$count] reads; wbind / wcl:
	// the first reader's binder and leading [where] clauses
	readers int
	counts  int
	wbind   string
	wcl     []cx.ProgramForClause
	// sums: the readers that are a [$sum] of one field (fj_sum_read)
	sums []FjSum
}

// fj_keep_comp_of answers the join comprehension `v` is — itself or under one [?to-array] — when
// it has the join kernel's shape, or none.
fn fj_keep_comp_of(v cx.ProgramNode) ?cx.ProgramForComp {
	mut inner := v
	if v is cx.ProgramDirective {
		if v.name != 'to-array' || v.path().len > 0 || v.slots().len != 1
			|| v.slots()[0].kind != .positional {
			return none
		}
		inner = v.slots()[0].value
	}
	if inner is cx.ProgramForComp {
		f := inner as cx.ProgramForComp
		if f.path.len > 0 || f.clauses.len != 3 || f.clauses[0].kind != .generator
			|| f.clauses[1].kind != .generator || f.clauses[2].kind != .filter {
			return none
		}
		y := f.yield
		if y is cx.ProgramLiteral {
			if y.kind == .map_lit && y.items().len > 1 {
				return f
			}
		}
	}
	return none
}

// ── a bound [$join … as: :records] (cx-core-code#270, H2O j1q3; fused_join_records_keep_test.v) ──
//
//   [?let [= $jn [?to-array [$join $x $y {on: "id2", type: :left, as: :records, suffix: "_y"}]]] …]
//
// The let's reads are walked as for a bound join comprehension (fj_keep_walk: [$count $jn] and
// field reads only) and the hint names the call by its arguments (FjKeep.comp: the call's args
// array, shared by every copy of the call's node). eval_call arms it when it dispatches that very
// call with the builtin's name unshadowed (sj_keep_arm: g_sj_keep_comp), and similar_join takes
// it at its entry, so a join evaluated inside the call's arguments, or any later one, never sees
// it; sj_records_gathered then gathers only the named fields (fj_keep_outs: every field when one
// named is no output field). The records of the other paths (labeled, the walked records) are
// built whole, as before.

// g_sj_keep_comp: the hint's identity, armed by eval_call for the one [$join] it names
__global g_sj_keep_comp = voidptr(unsafe { nil })

// fj_keep_join_of answers the [$join A B OPTS] call `v` binds — the call, or its [?to-array].
fn fj_keep_join_of(v cx.ProgramNode) ?cx.ProgramCall {
	mut inner := v
	if v is cx.ProgramDirective {
		if v.name != 'to-array' || v.path().len > 0 || v.slots().len != 1
			|| v.slots()[0].kind != .positional {
			return none
		}
		inner = v.slots()[0].value
	}
	if inner is cx.ProgramCall {
		c := inner as cx.ProgramCall
		if c.name == 'join' && c.path().len == 0 && c.args().len == 3 && !c.must_succeed() && !c.fallible()
			&& c.arg_labels().all(it == '') {
			return c
		}
	}
	return none
}

// fj_keep_join_hint is the hint for a bound [$join] (see above); none for any other value, a
// shadowed `join`, or a read of the name that is no field read. With `sums` (as fj_keep_hint's),
// when every reader is a [$count] or a [$sum] of one field, those sums (similar_join's
// sj_sum_probe, fused_join_sum.v; cx-core-code#270, H2O j1q3).
fn fj_keep_join_hint(v cx.ProgramNode, rest []cx.ProgramNode, name string, env &MatchEnv, sums bool) ?&FjKeep {
	c := fj_keep_join_of(v)?
	if fused_name_rebound('join', env) {
		return none
	}
	acc := fj_keep_walk(rest, name, env)?
	if sums && acc.readers > 0 && acc.sums.len == acc.readers {
		return &FjKeep{
			comp:   voidptr(c.args().data)
			fields: acc.fields
			sums:   acc.sums
		}
	}
	return &FjKeep{
		comp:   voidptr(c.args().data)
		fields: acc.fields
	}
}

// sj_keep_arm: eval_call is about to dispatch `c`, a [$join]; arm the hint when it names this call.
@[noinline]
fn sj_keep_arm(c &cx.ProgramCall, env &MatchEnv) {
	k := g_fj_keep
	if isnil(k) || k.comp != voidptr(c.args().data) || c.args().len != 3 || c.path().len > 0
		|| fused_name_rebound('join', env) {
		return
	}
	g_sj_keep_comp = k.comp
}

// fj_keep_reads answers the fields the reads of `name` in `rest` name, when every read is a field
// read (see the file's head); none when a read is anything else, or when nothing reads the name.
fn fj_keep_reads(rest []cx.ProgramNode, name string, env &MatchEnv) ?[]string {
	acc := fj_keep_walk(rest, name, env)?
	return acc.fields
}

// fj_keep_walk is fj_keep_reads' walk, whole: the fields, and the readers it met.
fn fj_keep_walk(rest []cx.ProgramNode, name string, env &MatchEnv) ?FjReads {
	if fused_name_rebound('count', env) {
		return none
	}
	mut acc := FjReads{}
	for r in rest {
		fj_reads_walk(r, name, env, mut acc)
		if acc.other {
			return none
		}
	}
	if !acc.found {
		return none
	}
	return acc
}

// fj_keep_hint answers the hint for join comprehension `jc` bound to `name` from the rest of its
// [?let]: the fields read (fj_keep_reads), and — when the name's one read is one comprehension
// over it and nothing counts it — that reader's binder and leading [where]s. With `sums` (the
// walker's [?let] alone: fused_join_sum.v), when every reader is a [$sum] of one field, those
// sums.
fn fj_keep_hint(jc cx.ProgramForComp, rest []cx.ProgramNode, name string, env &MatchEnv, sums bool) ?&FjKeep {
	acc := fj_keep_walk(rest, name, env)?
	if sums && acc.readers > 0 && acc.sums.len == acc.readers {
		return &FjKeep{
			comp:   voidptr(jc.clauses.data)
			fields: acc.fields
			sums:   acc.sums
		}
	}
	if acc.readers == 1 && acc.counts == 0 && acc.wcl.len > 0 {
		return &FjKeep{
			comp:   voidptr(jc.clauses.data)
			fields: acc.fields
			wbind:  acc.wbind
			wcl:    acc.wcl
		}
	}
	return &FjKeep{
		comp:   voidptr(jc.clauses.data)
		fields: acc.fields
	}
}

// fj_plain_read answers whether `n` is the bare binding $name.
fn fj_plain_read(n cx.ProgramNode, name string) bool {
	if n is cx.ProgramBinding {
		return n.name == name && n.path().len == 0 && n.type_test() == '' && !n.is_rest()
	}
	return false
}

// fj_free answers whether `n` reads `name` free.
fn fj_free(n cx.ProgramNode, name string) bool {
	mut free := map[string]bool{}
	planar_free_bindings(n, map[string]bool{}, mut free)
	return name in free
}

// fj_reads_walk reads `n` for reads of the let's name (prefix_reads_walk's traversal).
fn fj_reads_walk(n cx.ProgramNode, name string, env &MatchEnv, mut acc FjReads) {
	if acc.other {
		return
	}
	match n {
		cx.ProgramCall {
			if (n.name == 'count' || n.name == '\$count') && n.args().len == 1 && n.path().len == 0
				&& !n.fallible() && !n.must_succeed() && n.arg_labels().all(it == '')
				&& fj_plain_read(n.args()[0], name) {
				acc.found = true
				acc.counts++
				return
			}
			// a [$sum] of one field of the records (fused_join_sum.v): walked on as any call, its
			// comprehension the reader
			if s := fj_sum_read(n, name, env) {
				readers0 := acc.readers
				for a in n.args() {
					fj_reads_walk(a, name, env, mut acc)
				}
				if !acc.other && acc.readers == readers0 + 1 {
					acc.sums << s
				}
				return
			}
		}
		cx.ProgramForComp {
			if n.path.len == 0 && n.clauses.len > 0 {
				c0 := n.clauses[0]
				mut walks := c0.kind == .generator && c0.bind != '' && c0.bind != '_' && c0.bind != name
				if _ := c0.pattern {
					walks = false
				}
				if _ := c0.expr {
					walks = false
				}
				if walks {
					if src := c0.source {
						walks = fj_plain_read(src, name)
					} else {
						walks = false
					}
				}
				if walks {
					// $r rebound by a later clause, or a pattern that may bind it: a whole read
					for c in n.clauses[1..] {
						if c.bind == c0.bind || c.bind == name {
							acc.other = true
							return
						}
						if _ := c.pattern {
							acc.other = true
							return
						}
					}
					kids := cx.for_comp_children(n)
					// kids[0] is the first generator's source, the name's one read here
					for item in kids[1..] {
						if fj_free(item.node, name) {
							acc.other = true
							return
						}
						fj_bind_walk(item.node, c0.bind, env, mut acc)
						if acc.other {
							return
						}
					}
					acc.found = true
					acc.readers++
					if acc.readers == 1 {
						// the [where]s right after the generator, before any other clause
						acc.wbind = c0.bind
						for c in n.clauses[1..] {
							if c.kind != .filter {
								break
							}
							if _ := c.pattern {
								break
							}
							// a [where] that reads any name but the reader's own binder is judged
							// by the reader alone: the join runs before the let's later names are
							// bound, and a name of that spelling bound outside is another value
							we := c.expr or { break }
							mut wfree := map[string]bool{}
							planar_free_bindings(we, map[string]bool{}, mut wfree)
							mut own := true
							for fname, _ in wfree {
								if fname != c0.bind {
									own = false
								}
							}
							if !own {
								break
							}
							acc.wcl << c
						}
					}
					return
				}
			}
		}
		else {}
	}
	// any other read of the name is a whole read
	mut free := map[string]bool{}
	match n {
		cx.ProgramBinding, cx.ProgramSliceAccess, cx.ProgramPattern, cx.Program {
			if fj_free(n, name) {
				acc.other = true
			}
			return
		}
		cx.ProgramCall {
			planar_free_in_steps(n.path(), map[string]bool{}, mut free)
			if name in free || n.name == name || n.name == '\$' + name {
				acc.other = true
				return
			}
			for a in n.args() {
				fj_reads_walk(a, name, env, mut acc)
			}
		}
		cx.ProgramDirective {
			planar_free_in_steps(n.path(), map[string]bool{}, mut free)
			if name in free {
				acc.other = true
				return
			}
			for s in n.slots() {
				fj_reads_walk(s.value, name, env, mut acc)
			}
		}
		cx.ProgramLiteral {
			if fj_literal_opaque(n) {
				if fj_free(n, name) {
					acc.other = true
				}
				return
			}
			for child in n.items() {
				fj_reads_walk(child, name, env, mut acc)
			}
			for s in n.slots() {
				fj_reads_walk(s.value, name, env, mut acc)
			}
			for a in n.attrs() {
				fj_reads_walk(a.value, name, env, mut acc)
			}
		}
		cx.ProgramForComp {
			// a comprehension that binds the name shadows it for its children
			for c in n.clauses {
				if c.bind == name {
					if fj_free(n, name) {
						acc.other = true
					}
					return
				}
				if _ := c.pattern {
					if fj_free(n, name) {
						acc.other = true
					}
					return
				}
			}
			if n.path.len > 0 {
				if fj_free(n, name) {
					acc.other = true
				}
				return
			}
			for item in cx.for_comp_children(n) {
				fj_reads_walk(item.node, name, env, mut acc)
			}
		}
		else {
			if fj_free(n, name) {
				acc.other = true
			}
		}
	}
}

// fj_literal_opaque answers whether literal `n` carries parts the walks do not read one by one (a
// step path, a def's parameters, a computed element name): such a literal is judged whole.
fn fj_literal_opaque(n cx.ProgramLiteral) bool {
	if isnil(n.x()) {
		return false
	}
	if n.x().path.len > 0 || n.x().def_params.len > 0 {
		return true
	}
	if _ := n.x().name_expr {
		return true
	}
	return false
}

// fj_bind_walk reads `n` for reads of the record binding `r` of a comprehension over the join:
// $r.F and [$map:get $r "F"] name field F; any other read of $r is a whole read (acc.other).
fn fj_bind_walk(n cx.ProgramNode, r string, env &MatchEnv, mut acc FjReads) {
	if acc.other {
		return
	}
	mut free := map[string]bool{}
	match n {
		cx.ProgramBinding {
			if n.name == r && n.type_test() == '' && !n.is_rest() && n.path().len > 0
				&& n.path().all(it.kind == .member && it.predicates.len == 0 && it.computed_name == ''
				&& it.name != '') {
				if n.path()[0].name !in acc.fields {
					acc.fields << n.path()[0].name
				}
				return
			}
			if fj_free(n, r) {
				acc.other = true
			}
		}
		cx.ProgramCall {
			if n.args().len == 2 && n.path().len == 0 && !n.fallible() && !n.must_succeed()
				&& n.arg_labels().all(it == '') && fj_plain_read(n.args()[0], r)
				&& sp_is_map_get(n.name, env) {
				a1 := n.args()[1]
				if a1 is cx.ProgramLiteral {
					if a1.kind == .string_lit && isnil(a1.x()) && a1.items().len == 0 {
						if a1.str_val() !in acc.fields {
							acc.fields << a1.str_val()
						}
						return
					}
				}
				acc.other = true
				return
			}
			planar_free_in_steps(n.path(), map[string]bool{}, mut free)
			if r in free || n.name == r || n.name == '\$' + r {
				acc.other = true
				return
			}
			for a in n.args() {
				fj_bind_walk(a, r, env, mut acc)
			}
		}
		cx.ProgramDirective {
			planar_free_in_steps(n.path(), map[string]bool{}, mut free)
			if r in free {
				acc.other = true
				return
			}
			for s in n.slots() {
				fj_bind_walk(s.value, r, env, mut acc)
			}
		}
		cx.ProgramLiteral {
			if fj_literal_opaque(n) {
				if fj_free(n, r) {
					acc.other = true
				}
				return
			}
			for child in n.items() {
				fj_bind_walk(child, r, env, mut acc)
			}
			for s in n.slots() {
				fj_bind_walk(s.value, r, env, mut acc)
			}
			for a in n.attrs() {
				fj_bind_walk(a.value, r, env, mut acc)
			}
		}
		cx.ProgramForComp {
			// a nested comprehension that may bind $r, or carries a step path: judged whole
			mut whole := n.path.len > 0
			for c in n.clauses {
				if c.bind == r {
					whole = true
				}
				if _ := c.pattern {
					whole = true
				}
			}
			if whole {
				if fj_free(n, r) {
					acc.other = true
				}
				return
			}
			for item in cx.for_comp_children(n) {
				fj_bind_walk(item.node, r, env, mut acc)
			}
		}
		else {
			if fj_free(n, r) {
				acc.other = true
			}
		}
	}
}

// fj_keep_outs answers the yielded fields the join gathers for the comprehension whose clauses
// are `comp`: the ones the hint names, in the yield's order (the first when it names none: the
// count alone); every field when no hint is this comprehension's or a named field is not one of
// the yield's keys as written.
fn fj_keep_outs(outs []FjOut, comp voidptr) []FjOut {
	k := g_fj_keep
	if fj_keep_off || g_fj_keep_test_off || isnil(k) || k.comp != comp || outs.len < 2 {
		return outs
	}
	names := outs.map(it.name)
	for f in k.fields {
		if f !in names {
			return outs
		}
	}
	mut kept := outs.filter(it.name in k.fields)
	if kept.len == outs.len {
		return outs
	}
	if kept.len == 0 {
		kept = [outs[0]]
	}
	g_fj_pruned++
	return kept
}
