module code

// ── cx-stdlib/array natives (#925, RULED: PYE-1) ──────────────────────────
//
// The `arr-` primitives stdlib/array.cx bottoms out in. They implement
// spec/03-approved/stdlib/array.md over BOTH runtime array
// representations: the eval lane's `__cx_arr__` envelope and the data
// lane's materialized `cx.ArrayNode`. Natives operate on the item list
// DIRECTLY (never decompose through sequence flattening — a boxed-
// sequence item `[(1, 2), 3]` must survive every constructor intact).
//
// Positions are 1-based (spec §2); out-of-range REFUSES loudly, never a
// silent no-op or an invented value.

import cx
import sync.stdatomic

// arr_native_items normalizes an array argument. none = not an array.
fn arr_native_items(n cx.Node) ?[]cx.Node {
	return arr_value_items(n)
}

// arr_native_rebuild — a verb's new array: the compact array value (cx-examples#249).
fn arr_native_rebuild(items []cx.Node) cx.Node {
	return mk_arr_value(items)
}

fn arr_native_err(msg string) cx.Node {
	return mk_err('cx-err:CXER0100', msg)
}

// arr_sequence_spelling — for each array verb that has a sequence twin, the
// spelling that does the same job over a sequence. Only verbs whose twin
// exists are listed; a verb absent here gets the array-literal half of the
// message alone, never an invented verb name.
const arr_sequence_spelling = {
	'size':     '[\$count SEQ]'
	'get':      '[\$nth SEQ POSITION]'
	'head':     '[\$first SEQ]'
	'tail':     '[?drop 1 SEQ]'
	'last':     '[\$last SEQ]'
	'subarray': '[?take LEN [?drop START SEQ]]'
}

// arr_native_operand_err — the array-guard refusal, NAMING the spelling to
// use when the operand that failed the guard is a SEQUENCE (#1528, RULED:
// TRAP-1).
//
// `::array` and a sequence are distinct kinds (cxdm §2.5), and the shape that
// gets this wrong is everywhere: a comprehension, `[?to-sequence …]` and a
// tuple literal all answer a sequence, so `[$array:size (1, 2, 3)]` reads
// like it should work. The refusal was typed but silent about the remedy —
// the reader was told what the operand is NOT. It now says what a sequence
// is spelled like against an array (`(1, 2, 3)` vs `[1, 2, 3]`) and, where
// the verb has a sequence twin, names it.
// arr_operand_is_sequence — a sequence in every runtime representation the
// evaluator's own `iterate()` (eval.v) accepts as one, and in no other: the
// data lane's materialized SequenceNode; the lazy IteratorNode that `[?take]`,
// `[?map]` and the streaming sources answer; and the two envelope elements —
// `__cx_seq__` (a tuple literal, `[?to-sequence …]`) and the UNNAMED element a
// `[?for … [yield …]]` comprehension materializes into. The list is copied
// from that one function on purpose: a kind this file called a sequence that
// `iterate()` did not would be a second, disagreeing definition.
//
// Measured the hard way — the tuple and the iterator kinds were in before the
// comprehension was, and a comprehension handed straight to an array verb is
// the commonest spelling of the whole mistake.
fn arr_operand_is_sequence(n cx.Node) bool {
	u := meta_unwrap(n)
	if u.is_sequence_node() || u.is_iterator_node() {
		return true
	}
	if !u.is_element() {
		return false
	}
	name := u.element_head().name
	return name == seq_marker_name || name == ''
}

fn arr_native_operand_err(fname string, msg string, got cx.Node) cx.Node {
	if !arr_operand_is_sequence(got) {
		return arr_native_err(msg)
	}
	mut m := msg +
		' — got a SEQUENCE: an array literal is [1, 2, 3] where a sequence is (1, 2, 3)'
	if fname in arr_sequence_spelling {
		m += '; over a sequence write ' + arr_sequence_spelling[fname]
	}
	return arr_native_err(m)
}

fn arr_native_int_arg(n cx.Node) ?i64 {
	u := meta_unwrap(n)
	if u.is_scalar_node() {
		if u.scalar_kind() == .int_type {
			if u.scalar_value().is_int() {
				return u.scalar_value().int_value()
			}
		}
	}
	if v := index_from_bigint(n) {
		return v
	}
	// R-A8 (#955): note the operand-kind fault so an end-of-chain miss
	// answers CXER0100 naming `array:<fn>`, not `no callable "arr-<fn>"`.
	note_operand_fault('array', 'arr-', 'int', n)
	return none
}

fn arr_native_oob(fname string, i i64, size int) cx.Node {
	return arr_native_err('[$array:${fname}] position ${i} is out of range for an array of ${size} item(s) — positions are 1-based (E_ARRAY_INDEX_OUT_OF_RANGE)')
}

// eval_arr_builtin dispatches the arr- native primitives.
fn eval_arr_builtin(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	match name {
		'arr-size' { return arr_native_size(args) }
		'arr-get' { return arr_native_get(args) }
		'arr-append' { return arr_native_append(args, env) }
		'arr-head' { return arr_native_head(args) }
		'arr-tail' { return arr_native_tail(args) }
		'arr-last' { return arr_native_last(args) }
		'arr-pop' { return arr_native_pop(args) }
		'arr-reverse' { return arr_native_reverse(args) }
		'arr-subarray' { return arr_native_subarray(args) }
		'arr-put' { return arr_native_put(args, env) }
		'arr-remove' { return arr_native_remove(args) }
		'arr-insert-before' { return arr_native_insert_before(args) }
		'arr-flatten' { return arr_native_flatten(args) }
		'arr-join' { return arr_native_join(args) }
		'arr-filter' { return arr_native_filter(args, mut env) }
		'arr-bisect-left' { return arr_native_bisect(args, false, mut env) }
		'arr-bisect-right' { return arr_native_bisect(args, true, mut env) }
		'arr-for-each' { return arr_native_for_each(args, mut env) }
		'arr-fold-left' { return arr_native_fold_left(args, mut env) }
		'arr-fold-right' { return arr_native_fold_right(args, mut env) }
		'arr-sort' { return arr_native_sort(args) }
		'arr-combinations' { return arr_native_combinations(args) }
		'arr-permutations' { return arr_native_permutations(args, false) }
		'arr-k-permutations' { return arr_native_permutations(args, true) }
		'arr-windows' { return arr_native_windows(args) }
		'arr-zip' { return arr_native_zip(args) }
		'arr-partition-by' { return arr_native_partition_by(args, mut env) }
		else { return none }
	}
}

fn arr_native_size(args []cx.Node) cx.Node {
	if args.len != 1 {
		return arr_native_err('[$array:size] wrong arity — expected 1 argument, got ${args.len}')
	}
	if vec := arr_pvec_of(args[0]) {
		return cx.mk_int(i64(vec.len()))
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('size', '[$array:size] the argument must be an array (cxdm §2.5)', args[0])
	}
	return cx.mk_int(i64(items.len))
}

fn arr_native_get(args []cx.Node) cx.Node {
	if args.len != 2 {
		return arr_native_err('[$array:get] wrong arity — expected ARRAY and POSITION, got ${args.len}')
	}
	if vec := arr_pvec_of(args[0]) {
		i := arr_native_int_arg(args[1]) or {
			return arr_native_err('[$array:get] POSITION must be an int')
		}
		if i < 1 || i > vec.len() {
			return arr_native_oob('get', i, vec.len())
		}
		return vec.get(int(i - 1))
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('get', '[$array:get] the first argument must be an array (cxdm §2.5)', args[0])
	}
	i := arr_native_int_arg(args[1]) or {
		return arr_native_err('[$array:get] POSITION must be an int')
	}
	if i < 1 || i > items.len {
		return arr_native_oob('get', i, items.len)
	}
	return items[i - 1]
}

fn arr_native_append(args []cx.Node, env MatchEnv) cx.Node {
	if args.len != 2 {
		return arr_native_err('[$array:append] wrong arity — expected ARRAY and VALUE, got ${args.len}')
	}
	if f := arr_fold_of(args[0], env) {
		// A flat accumulator keeps the growth buffer (amortized O(1), and flat
		// for its readers); a vector accumulator grows its tail in place.
		if vec := arr_pvec_of(args[0]) {
			// slice 3: the transient fold's accumulator — its tail grows in place.
			return cx.mk_pvec_array(arr_marker_name, vec.push_owned(f.tok, args[1]),
				meta_unwrap(args[0]).pflags() | args[1].pflags())
		}
	}
	if vec := arr_pvec_of(args[0]) {
		// cxdm.md §2.5a: the vector's tail buffer — amortized O(1).
		return cx.mk_pvec_array(arr_marker_name, vec.push(args[1]), meta_unwrap(args[0]).pflags()
			| args[1].pflags())
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('append', '[$array:append] the first argument must be an array (cxdm §2.5)', args[0])
	}
	return arr_grow_append(args[0], items, args[1])
}

// ── amortized append (cx-private#1820 §1, gap-266) ──────────────────────────
//
// An array value is immutable to the program, so `[$array:append $a $v]` must
// answer a NEW array and leave `$a` as it was. Copying `$a` on every call made
// n appends cost O(n²) — a fold that grows a DP table one cell per step was
// quadratic. The new array now SHARES a growth buffer with `$a` when it can:
//
//   ArrGrow.buf  a buffer whose length is its capacity; slots below `hw` hold
//                the items of some array value, slots at or above it are free.
//   ArrGrow.hw   the buffer's high-water mark, claimed by compare-and-swap.
//
// An array built here carries its ArrGrow on the element's opaque slot (the
// slot no emitter, codec, `nodes_equal` or canonical form reads — OpaqueValue,
// cx-core-data ast.v) and its items are the slice `buf[..len]`. Appending to a
// value of length n whose items ARE the first n slots of its buffer claims
// slot n by moving hw from n to n+1 atomically; the winner writes slot n and
// answers the slice `buf[..n+1]`. The value appended to is untouched — its
// slice still ends at n. Any second append to the same value (in this thread
// or a par_eval worker) finds hw != n, loses the claim, and copies into a
// fresh buffer of twice the size, so no append can observe or clobber another
// one's item. A full buffer copies the same way: amortized O(1) per append.
//
// Soundness under -gc e: the buffer is reachable through ArrGrow.buf (a
// struct field of a heap object every sharing value points at), never as a
// dropped local; a published items slice is a V slice (cap == len, is_slice),
// so a V-level `<<` on any copy of it reallocates instead of writing into the
// shared buffer. A value whose opaque slot is stale (an element copied with its
// meta but given other items) fails the buffer-identity check and copies.
@[heap]
struct ArrGrow {
mut:
	buf []cx.Node
	hw  &stdatomic.AtomicVal[u64] = unsafe { nil }
}

struct ArrGrowBox {
	g &ArrGrow = unsafe { nil }
}

fn (b ArrGrowBox) opaque_kind() string {
	return 'array-growth-buffer'
}

const arr_grow_min_cap = 8

// ArrGrowRef — an array element's growth buffer and the opaque value that
// carries it (handed on unchanged to the value an append publishes, so no
// append allocates a new interface box).
struct ArrGrowRef {
	ov cx.OpaqueValue
	g  &ArrGrow = unsafe { nil }
}

// arr_grow_of answers the growth buffer an array element shares, or none.
fn arr_grow_of(n cx.Node) ?ArrGrowRef {
	return arr_grow_of_named(n, arr_marker_name)
}

// arr_grow_of_named answers the growth buffer an element of that marker name
// shares — an array's, or a sequence's (seq_grow.v) — or none.
fn arr_grow_of_named(n cx.Node, marker string) ?ArrGrowRef {
	u := meta_unwrap(n)
	if !u.is_element() {
		return none
	}
	el := u.element()
	if el.name != marker || el.items.len == 0 {
		return none
	}
	ov0 := el.opaque() or { return none }
	ov := ov0
	if ov is ArrGrowBox {
		if isnil(ov.g) {
			return none
		}
		g := ov.g
		// The element's items must BE the first items.len slots of this
		// buffer — the identity the claim below extends.
		if el.items.len > g.buf.len {
			return none
		}
		if unsafe { el.items.data != g.buf.data } {
			return none
		}
		return ArrGrowRef{
			ov: ov0
			g:  g
		}
	}
	return none
}

// arr_grow_publish answers the array of the buffer's first `len` slots.
// `has_err` is its contains-err bit (RULED: 1239-a, cx-core-data#45), which the
// caller ORs from the array it grew from and the appended item — O(1), where
// mk_element's rescan of the items would make n appends quadratic again.
fn arr_grow_publish(ov cx.OpaqueValue, g &ArrGrow, len int, flags u16) cx.Node {
	mut el := cx.Element{
		name:  arr_marker_name
		attrs: unsafe { crun_no_attrs }
		items: g.buf[..len]
	}
	el.set_opaque(ov)
	return cx.mk_element_grown(el, flags)
}

fn arr_grow_append(arr cx.Node, items []cx.Node, v cx.Node) cx.Node {
	n := items.len
	if r := arr_grow_of(arr) {
		mut g := r.g
		if n < g.buf.len && g.hw.compare_and_swap(u64(n), u64(n + 1)) {
			// Slot n is ours alone: no other value ends past n in this
			// buffer, and every later claim starts at n+1.
			g.buf[n] = v
			return arr_grow_publish(r.ov, g, n + 1, meta_unwrap(arr).pflags() | v.pflags())
		}
	}
	// Copy: a fresh buffer of twice the new length, items then v, the rest of
	// the capacity filled with v (never read: those slots lie past hw).
	mut cap := 2 * (n + 1)
	if cap < arr_grow_min_cap {
		cap = arr_grow_min_cap
	}
	mut buf := []cx.Node{cap: cap}
	buf << items
	buf << v
	for buf.len < cap {
		buf << v
	}
	g := &ArrGrow{
		buf: buf
		hw:  stdatomic.new_atomic[u64](u64(n + 1))
	}
	mut pf := v.pflags()
	for it in items {
		if pf == cx.node_flag_propagated {
			break
		}
		pf |= it.pflags()
	}
	return arr_grow_publish(cx.OpaqueValue(ArrGrowBox{ g: g }), g, n + 1, pf)
}

fn arr_native_head(args []cx.Node) cx.Node {
	if args.len != 1 {
		return arr_native_err('[$array:head] wrong arity — expected 1 argument, got ${args.len}')
	}
	if vec := arr_pvec_of(args[0]) {
		if vec.len() == 0 {
			return fp_mk_seq([])
		}
		return vec.get(0)
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('head', '[$array:head] the argument must be an array (cxdm §2.5)', args[0])
	}
	if items.len == 0 {
		return fp_mk_seq([]) // absence (#584), matching the language reader
	}
	return items[0]
}

fn arr_native_tail(args []cx.Node) cx.Node {
	if args.len != 1 {
		return arr_native_err('[$array:tail] wrong arity — expected 1 argument, got ${args.len}')
	}
	if vec := arr_vec_operand(args[0]) {
		return arr_from_vec(vec.drop(1), meta_unwrap(args[0]).pflags())
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('tail', '[$array:tail] the argument must be an array (cxdm §2.5)', args[0])
	}
	if items.len == 0 {
		return arr_native_rebuild([])
	}
	return arr_native_rebuild(items[1..])
}

// arr_native_last / arr_native_pop — the stack pair (cx-private#1813 §5,
// RULED: GAPS-1): `last` mirrors `head` at the other end — the empty array
// yields absence (#584) — and `pop` mirrors `tail` — everything before the
// last item, the empty array's pop being the empty array — so the two ends of
// an array answer an empty array alike (array.md §3).
fn arr_native_last(args []cx.Node) cx.Node {
	if args.len != 1 {
		return arr_native_err('[$array:last] wrong arity — expected 1 argument, got ${args.len}')
	}
	if vec := arr_pvec_of(args[0]) {
		if vec.len() == 0 {
			return fp_mk_seq([])
		}
		return vec.get(vec.len() - 1)
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('last', '[$array:last] the argument must be an array (cxdm §2.5)', args[0])
	}
	if items.len == 0 {
		return fp_mk_seq([]) // absence (#584), as head answers
	}
	return items[items.len - 1]
}

fn arr_native_pop(args []cx.Node) cx.Node {
	if args.len != 1 {
		return arr_native_err('[$array:pop] wrong arity — expected 1 argument, got ${args.len}')
	}
	if vec := arr_vec_operand(args[0]) {
		return arr_from_vec(vec.pop(), meta_unwrap(args[0]).pflags())
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('pop', '[$array:pop] the argument must be an array (cxdm §2.5)', args[0])
	}
	if items.len == 0 {
		return arr_native_rebuild([]) // as tail answers
	}
	return arr_native_rebuild(items[..items.len - 1])
}

fn arr_native_reverse(args []cx.Node) cx.Node {
	if args.len != 1 {
		return arr_native_err('[$array:reverse] wrong arity — expected 1 argument, got ${args.len}')
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('reverse', '[$array:reverse] the argument must be an array (cxdm §2.5)', args[0])
	}
	mut out := []cx.Node{cap: items.len}
	for i := items.len - 1; i >= 0; i-- {
		out << items[i]
	}
	return arr_native_rebuild(out)
}

fn arr_native_subarray(args []cx.Node) cx.Node {
	if args.len != 3 {
		return arr_native_err('[$array:subarray] wrong arity — expected ARRAY, START, LENGTH, got ${args.len}')
	}
	if vec := arr_pvec_of(args[0]) {
		start := arr_native_int_arg(args[1]) or {
			return arr_native_err('[$array:subarray] START must be an int')
		}
		length := arr_native_int_arg(args[2]) or {
			return arr_native_err('[$array:subarray] LENGTH must be an int')
		}
		if start < 1 || start > vec.len() + 1 {
			return arr_native_oob('subarray', start, vec.len())
		}
		if length < 0 {
			return arr_native_err('[$array:subarray] LENGTH must be non-negative, got ${length}')
		}
		mut take := length
		if start - 1 + take > vec.len() {
			take = vec.len() - (start - 1)
		}
		return arr_from_vec(vec.drop(int(start - 1)).take(int(take)), meta_unwrap(args[0]).pflags())
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('subarray', '[$array:subarray] the first argument must be an array (cxdm §2.5)', args[0])
	}
	start := arr_native_int_arg(args[1]) or {
		return arr_native_err('[$array:subarray] START must be an int')
	}
	length := arr_native_int_arg(args[2]) or {
		return arr_native_err('[$array:subarray] LENGTH must be an int')
	}
	if start < 1 || start > items.len + 1 {
		return arr_native_oob('subarray', start, items.len)
	}
	if length < 0 {
		return arr_native_err('[$array:subarray] LENGTH must be non-negative, got ${length}')
	}
	mut endpos := int(start - 1 + length)
	if endpos > items.len {
		endpos = items.len // clamp to the array's end (spec §3)
	}
	return arr_native_rebuild(items[int(start - 1)..endpos])
}

fn arr_native_put(args []cx.Node, env MatchEnv) cx.Node {
	if args.len != 3 {
		return arr_native_err('[$array:put] wrong arity — expected ARRAY, POSITION, VALUE, got ${args.len}')
	}
	if f := arr_fold_of(args[0], env) {
		if vec := arr_vec_operand(args[0]) {
			i := arr_native_int_arg(args[1]) or {
				return arr_native_err('[$array:put] POSITION must be an int')
			}
			if i < 1 || i > vec.len() {
				return arr_native_oob('put', i, vec.len())
			}
			// slice 3: the transient fold's accumulator — the nodes the fold
			// already owns are written in place, the rest copied once.
			return cx.mk_pvec_array(arr_marker_name, vec.set_owned(f.tok, int(i - 1), args[2]),
				meta_unwrap(args[0]).pflags() | args[2].pflags())
		}
	}
	if vec := arr_pvec_of(args[0]) {
		i := arr_native_int_arg(args[1]) or {
			return arr_native_err('[$array:put] POSITION must be an int')
		}
		if i < 1 || i > vec.len() {
			return arr_native_oob('put', i, vec.len())
		}
		// cxdm.md §2.5a: the path to the leaf copied, every other node shared.
		// The contains-err bit may over-report after an [err] is replaced; the
		// boundary's walk then finds none (find_err_at_rest).
		return cx.mk_pvec_array(arr_marker_name, vec.set(int(i - 1), args[2]),
			meta_unwrap(args[0]).pflags() | args[2].pflags())
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('put', '[$array:put] the first argument must be an array (cxdm §2.5)', args[0])
	}
	i := arr_native_int_arg(args[1]) or {
		return arr_native_err('[$array:put] POSITION must be an int')
	}
	if i < 1 || i > items.len {
		return arr_native_oob('put', i, items.len)
	}
	if items.len >= cx.pvec_threshold {
		// A flat array of 32+ items becomes a persistent vector on its first
		// put (one O(n) build); every later put into the result is O(log32 n).
		return cx.mk_pvec_array(arr_marker_name, cx.pvec_from(items).set(int(i - 1), args[2]),
			meta_unwrap(args[0]).pflags() | args[2].pflags())
	}
	mut out := items.clone()
	out[i - 1] = args[2]
	return arr_native_rebuild(out)
}

// arr_pvec_of answers the persistent vector an array operand is held as
// (cxdm.md §2.5a; cx-core-data#44, cx-private#1836 (a)), or none for a flat
// array or any other value — without building the operand's flat item list.
fn arr_pvec_of(n cx.Node) ?&cx.PVec {
	return meta_unwrap(n).array_pvec()
}

// arr_fold_of answers the transient fold `a` is the accumulator of — the
// payload the current [?reduce] step was handed (reduce_pvec_fold) — or none.
fn arr_fold_of(a cx.Node, env MatchEnv) ?&PVecFold {
	f := env.pvec_fold
	if isnil(f) || isnil(f.acc) || pvec_payload(a) != f.acc {
		return none
	}
	return f
}

// arr_vec_operand answers the operand as a persistent vector: its own when it
// is one, built once from a flat array of 32+ items (the first update of a
// large flat array pays O(n), every later one O(log32 n)), none for a small
// flat array (its update copies at most 31 slots) or a non-array.
fn arr_vec_operand(n cx.Node) ?&cx.PVec {
	if vec := arr_pvec_of(n) {
		return vec
	}
	items := arr_native_items(n) or { return none }
	if items.len >= cx.pvec_threshold {
		return cx.pvec_from(items)
	}
	return none
}

// arr_from_vec answers the array a vector holds: vector-backed at 32+ items,
// a flat array below (cxdm.md §2.5a: a small array carries no structure).
fn arr_from_vec(vec &cx.PVec, flags u16) cx.Node {
	if vec.len() < cx.pvec_threshold {
		return arr_native_rebuild(vec.to_slice())
	}
	return cx.mk_pvec_array(arr_marker_name, vec, flags)
}

fn arr_native_remove(args []cx.Node) cx.Node {
	if args.len != 2 {
		return arr_native_err('[$array:remove] wrong arity — expected ARRAY and POSITION, got ${args.len}')
	}
	if vec := arr_vec_operand(args[0]) {
		i := arr_native_int_arg(args[1]) or {
			return arr_native_err('[$array:remove] POSITION must be an int')
		}
		if i < 1 || i > vec.len() {
			return arr_native_oob('remove', i, vec.len())
		}
		return arr_from_vec(vec.take(int(i - 1)).concat(vec.drop(int(i))), meta_unwrap(args[0]).pflags())
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('remove', '[$array:remove] the first argument must be an array (cxdm §2.5)', args[0])
	}
	i := arr_native_int_arg(args[1]) or {
		return arr_native_err('[$array:remove] POSITION must be an int')
	}
	if i < 1 || i > items.len {
		return arr_native_oob('remove', i, items.len)
	}
	mut out := []cx.Node{cap: items.len - 1}
	for j, it in items {
		if j != int(i - 1) {
			out << it
		}
	}
	return arr_native_rebuild(out)
}

fn arr_native_insert_before(args []cx.Node) cx.Node {
	if args.len != 3 {
		return arr_native_err('[$array:insert-before] wrong arity — expected ARRAY, POSITION, VALUE, got ${args.len}')
	}
	if vec := arr_vec_operand(args[0]) {
		i := arr_native_int_arg(args[1]) or {
			return arr_native_err('[$array:insert-before] POSITION must be an int')
		}
		if i < 1 || i > vec.len() + 1 {
			return arr_native_oob('insert-before', i, vec.len())
		}
		return arr_from_vec(vec.take(int(i - 1)).push(args[2]).concat(vec.drop(int(i - 1))),
			meta_unwrap(args[0]).pflags() | args[2].pflags())
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('insert-before', '[$array:insert-before] the first argument must be an array (cxdm §2.5)', args[0])
	}
	i := arr_native_int_arg(args[1]) or {
		return arr_native_err('[$array:insert-before] POSITION must be an int')
	}
	if i < 1 || i > items.len + 1 {
		return arr_native_oob('insert-before', i, items.len)
	}
	mut out := []cx.Node{cap: items.len + 1}
	for j, it in items {
		if j == int(i - 1) {
			out << args[2]
		}
		out << it
	}
	if int(i) == items.len + 1 {
		out << args[2]
	}
	return arr_native_rebuild(out)
}

// arr_native_flatten_into expands nested arrays AND boxed sequences,
// depth-first, per XPath array:flatten (whose result is a SEQUENCE).
fn arr_native_flatten_into(n cx.Node, mut out []cx.Node) {
	if items := arr_native_items(n) {
		for it in items {
			arr_native_flatten_into(it, mut out)
		}
		return
	}
	u := meta_unwrap(n)
	if u.is_element() {
		u_el := u.element()
		if u_el.name == seq_marker_name {
			for it in u_el.items {
				arr_native_flatten_into(it, mut out)
			}
			return
		}
	}
	if u.is_sequence_node() {
		u_seq := u.sequence_node()
		for it in u_seq.items {
			arr_native_flatten_into(it, mut out)
		}
		return
	}
	out << n
}

fn arr_native_flatten(args []cx.Node) cx.Node {
	if args.len != 1 {
		return arr_native_err('[$array:flatten] wrong arity — expected 1 argument, got ${args.len}')
	}
	mut out := []cx.Node{}
	arr_native_flatten_into(args[0], mut out)
	return fp_mk_seq(out)
}

// arr_join_push_max is the size of a plain member [$array:join] pushes onto
// a vector accumulator item by item (a vector leaf's width) instead of
// concatenating it as a vector of its own.
const arr_join_push_max = 32

fn arr_native_join(args []cx.Node) cx.Node {
	if args.len != 1 {
		return arr_native_err('[$array:join] wrong arity — expected one sequence/array of arrays, got ${args.len}')
	}
	operand := meta_unwrap(args[0])
	mut arrays := []cx.Node{}
	if outer := arr_native_items(operand) {
		// array.md: `join` takes a sequence OR AN ARRAY of arrays. An array
		// whose every item is an array is an array of arrays and is
		// concatenated (cx-private#1812 gap-174 — it used to answer itself);
		// an array holding no array at all is a single bare array and joins
		// to itself; one holding both refuses below, naming the item.
		mut n_arr := 0
		for it in outer {
			// GAPS-1 (cx-private#1809 §24): an err member is the answer.
			if is_err_value(it) {
				return it
			}
			if _ := arr_native_items(it) {
				n_arr++
			}
		}
		if outer.len > 0 && n_arr == outer.len {
			arrays = outer.clone()
		} else if n_arr == 0 {
			arrays << operand // a single bare array joins to itself
		} else {
			arrays = outer.clone()
		}
	} else {
		arrays = iterate(operand)
	}
	// cxdm.md §2.5a: when a member is a persistent vector, the members are
	// concatenated as vectors (O(log32 n) a seam) instead of copied.
	mut any_vec := false
	for a in arrays {
		if _ := arr_pvec_of(a) {
			any_vec = true
			break
		}
	}
	if any_vec {
		mut acc := cx.pvec_from([]cx.Node{})
		mut pf := u16(0)
		for i, a in arrays {
			if is_err_value(a) {
				return a
			}
			if vec := arr_pvec_of(a) {
				if vec.cnt <= arr_join_push_max && acc.cnt > 0 {
					for it in vec.to_slice() {
						acc = acc.push(it)
					}
				} else {
					acc = acc.concat(vec)
				}
			} else {
				items := arr_native_items(a) or {
					return arr_native_err('[$array:join] every item must be an array (cxdm §2.5) — item ${i + 1} is not')
				}
				if items.len <= arr_join_push_max && acc.cnt > 0 {
					// cx-private#1836: a short plain member is pushed onto the
					// vector's tail. Concatenating it as a vector flushed the
					// accumulator's partial tail into the tree as a leaf per
					// join, so a fold of 2-item joins grew a tree of 2-item
					// leaves, each push rebuilding a relaxed path; pushes keep
					// the leaves full and cost a tail copy each.
					for it in items {
						acc = acc.push(it)
					}
				} else {
					acc = acc.concat(cx.pvec_from(items))
				}
			}
			pf |= meta_unwrap(a).pflags()
		}
		return arr_from_vec(acc, pf)
	}
	// cx-examples#249 (fannkuch-redux, a quarter of its time in this verb): the
	// members' items are read first — the same refusals, in member order, as the
	// copy below used to raise them — and the answer is made at its final size,
	// each member copied as one block. It grew item by item before (array_push
	// and array_ensure_cap were 23 % of fannkuch-redux's samples at N=11).
	mut parts := [][]cx.Node{cap: arrays.len}
	mut total := 0
	for i, a in arrays {
		// GAPS-1 (cx-private#1809 §24): an err member is the answer, with its
		// own code — not the kind refusal below.
		if is_err_value(a) {
			return a
		}
		items := arr_native_items(a) or {
			return arr_native_err('[$array:join] every item must be an array (cxdm §2.5) — item ${i + 1} is not')
		}
		parts << items
		total += items.len
	}
	mut out := []cx.Node{cap: total}
	for items in parts {
		out << items
	}
	return arr_native_rebuild(out)
}

fn arr_native_filter(args []cx.Node, mut env MatchEnv) cx.Node {
	if args.len != 2 {
		return arr_native_err('[$array:filter] wrong arity — expected ARRAY and FN, got ${args.len}')
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('filter', '[$array:filter] the first argument must be an array (cxdm §2.5)', args[0])
	}
	fn_val := args[1]
	mut out := []cx.Node{}
	for it in items {
		r := apply_fn_value(fn_val, [it], mut env) or { return err_to_node(err) }
		if is_err_node(r) {
			return r
		}
		ru := meta_unwrap(r)
		if ru.is_scalar_node() {
			if ru.scalar_kind() == .bool_type {
				if ru.scalar_value().is_bool() {
					if ru.scalar_value().bool_value() {
						out << it
					}
					continue
				}
			}
		}
		return mk_err('cx-err:CXER0290', '[$array:filter] the predicate must answer a bool (cx-err:CXER0290)')
	}
	return arr_native_rebuild(out)
}

// arr_native_bisect — gap-260 (cx-private#1818 §41, RULED: GAPS-1): binary
// search over an ascending array (Python's bisect.bisect_left / _right), in
// O(log n) comparisons. bisect-left answers the first 1-based position whose
// item is x or more, bisect-right the first whose item is more than x — the
// position [$array:insert-before] keeps the order at, size + 1 past the end.
// Items order as `<` and [$sort] order them (value_order); an optional
// {key: FN} reads each ITEM, never x (as Python's key= does). A pair with no
// order refuses CXER0100.
fn arr_native_bisect(args []cx.Node, right bool, mut env MatchEnv) cx.Node {
	verb := if right { 'bisect-right' } else { 'bisect-left' }
	if args.len < 2 || args.len > 3 {
		return arr_native_err('[\$array:${verb}] wrong arity — expected ARRAY, X and an optional {key: FN}, got ${args.len}')
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err(verb, '[\$array:${verb}] the first argument must be an array (cxdm §2.5)', args[0])
	}
	mut key_fn := cx.mk_null()
	mut has_key := false
	if args.len == 3 {
		if e := opts_refuse_unknown('[\$array:${verb}]', 'cx-err:CXER0100', args[2], ['key']) {
			return e
		}
		o := meta_unwrap(args[2])
		if o.is_map_node() {
			if k := o.map_get('key') {
				if !is_fn_value(k) {
					return mk_err('cx-err:CXER0100', '[\$array:${verb}] key: must be a function')
				}
				key_fn = k
				has_key = true
			}
		}
	}
	if !has_key {
		if at := arr_bisect_num(items, args[1], right) {
			return cx.mk_int(i64(at + 1))
		}
	}
	x := minmax_atomize(args[1])
	mut lo := 0
	mut hi := items.len
	for lo < hi {
		mid := (lo + hi) / 2
		mut probe := items[mid]
		if has_key {
			probe = apply_fn_value(key_fn, [probe], mut env) or { return err_to_node(err) }
			if is_err_node(probe) {
				return probe
			}
		}
		c := order_value_cmp(minmax_atomize(probe), x) or {
			return mk_err('cx-err:CXER0100',
				'[\$array:${verb}] ${order_kind_name(minmax_atomize(probe))} and ${order_kind_name(x)} have no order between them')
		}
		if c < 0 || (right && c == 0) {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return cx.mk_int(i64(lo + 1))
}

// arr_bisect_num is the bisect's search when X and every item it probes are
// numbers of one kind — two floats or two ints, each read off its payload as
// the compiled tree reads an operand (crun_float_payload; an int_type scalar
// rides u.i) — the 0-based insertion point, or none at the first probe of any
// other kind (or an X that is not a bare float or int), and the caller then
// searches through order_value_cmp from the start. The answer is
// order_value_cmp's: floats by sort_float_cmp (IEEE order, NaN last, NaN = NaN),
// ints by value. Every probe through order_value_cmp rebuilt a ScalarNode for
// the probe and for X (sort_num_of): ~240 ns a probe, so the bisect draw of the
// game's Python entries cost more than the scan it replaces (cx-examples#249,
// prof-054).
fn arr_bisect_num(items []cx.Node, xn cx.Node, right bool) ?int {
	if xn.nkind != .scalar_node || (xn.skind != .float_type && xn.skind != .int_type) {
		return none
	}
	is_f := xn.skind == .float_type
	xf := if is_f { crun_float_payload(xn) } else { 0.0 }
	xi := if is_f { i64(0) } else { unsafe { *(&i64(voidptr(&xn.u))) } }
	mut lo := 0
	mut hi := items.len
	for lo < hi {
		mid := (lo + hi) / 2
		p := items[mid]
		if p.nkind != .scalar_node || p.skind != xn.skind {
			return none
		}
		c := if is_f {
			sort_float_cmp(crun_float_payload(p), xf)
		} else {
			pi := unsafe { *(&i64(voidptr(&p.u))) }
			if pi < xi { -1 } else if pi > xi { 1 } else { 0 }
		}
		if c < 0 || (right && c == 0) {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

fn arr_native_for_each(args []cx.Node, mut env MatchEnv) cx.Node {
	if args.len != 2 {
		return arr_native_err('[$array:for-each] wrong arity — expected ARRAY and FN, got ${args.len}')
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('for-each', '[$array:for-each] the first argument must be an array (cxdm §2.5)', args[0])
	}
	fn_val := args[1]
	mut out := []cx.Node{cap: items.len}
	for it in items {
		r := apply_fn_value(fn_val, [it], mut env) or { return err_to_node(err) }
		if is_err_node(r) {
			return r
		}
		out << r
	}
	return arr_native_rebuild(out)
}

fn arr_native_fold_left(args []cx.Node, mut env MatchEnv) cx.Node {
	if args.len != 3 {
		return arr_native_err('[$array:fold-left] wrong arity — expected ARRAY, INIT, FN, got ${args.len}')
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('fold-left', '[$array:fold-left] the first argument must be an array (cxdm §2.5)', args[0])
	}
	fn_val := args[2]
	mut acc := args[1]
	for it in items {
		acc = apply_fn_value(fn_val, [acc, it], mut env) or { return err_to_node(err) }
		if is_err_node(acc) {
			return acc
		}
	}
	return acc
}

fn arr_native_fold_right(args []cx.Node, mut env MatchEnv) cx.Node {
	if args.len != 3 {
		return arr_native_err('[$array:fold-right] wrong arity — expected ARRAY, INIT, FN, got ${args.len}')
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('fold-right', '[$array:fold-right] the first argument must be an array (cxdm §2.5)', args[0])
	}
	fn_val := args[2]
	mut acc := args[1]
	for i := items.len - 1; i >= 0; i-- {
		acc = apply_fn_value(fn_val, [items[i], acc], mut env) or { return err_to_node(err) }
		if is_err_node(acc) {
			return acc
		}
	}
	return acc
}

fn arr_native_sort(args []cx.Node) cx.Node {
	if args.len != 1 && args.len != 2 {
		return arr_native_err('[$array:sort] wrong arity — expected ARRAY and an optional options map, got ${args.len}')
	}
	// GAPS-1 (cx-private#1809 §8): an optional options map — the bundled
	// [?def] passes its rest parameter, a sequence of zero or one map —
	// whose order: (:asc / :desc) is read exactly as [$sort] reads it.
	mut desc := false
	if args.len == 2 {
		opts := iterate(args[1])
		if opts.len > 1 || (opts.len == 1 && !similar_opt_is_map(opts[0])) {
			return mk_err('cx-err:CXER4901', 'E_SIMILAR_SORT: [$array:sort] takes one options map after the array, e.g. {order: :desc}')
		}
		if opts.len == 1 {
			// cx-private#1812 gap-172 (stdlib README §4.1): the key set is
			// closed — order:, and dir: its older spelling.
			if e := opts_refuse_unknown('[\$array:sort]', 'cx-err:CXER0100', opts[0], ['order', 'dir']) {
				return e
			}
			desc = sort_order_desc(opts[0], false) or { return sort_order_err(opts[0]) }
		}
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('sort', '[$array:sort] the argument must be an array (cxdm §2.5)', args[0])
	}
	// The ordering delegates to the SAME comparator the [$sort] builtin
	// uses (similar_sort_key_of / similar_sort_keys), boxed back into an
	// array — one ordering authority for both surfaces.
	mut keys := []SimilarSortKey{cap: items.len}
	for i, it in items {
		keys << similar_sort_key_of(it, i)
	}
	order := similar_sort_keys(keys, desc)
	return arr_native_rebuild(order.map(items[it]))
}

// ── combinatorics and runs (cx-private#1809 sections 31, 32, 34, 42;
//    RULED: GAPS-1) ──────────────────────────────────────────────────────────

// arr_combinatoric_limit bounds how many arrays one combinatoric verb answers
// (combinations, permutations, k-permutations): past it the verb refuses,
// naming the count, rather than build an answer no memory holds — the
// caller iterates a recursive [?for] instead.
const arr_combinatoric_limit = u64(1000000)

// arr_count_bounded multiplies by `f`, saturating past the limit.
fn arr_count_bounded(acc u64, f u64) u64 {
	if acc == 0 || f == 0 {
		return 0
	}
	if acc > arr_combinatoric_limit || f > arr_combinatoric_limit {
		return arr_combinatoric_limit + 1
	}
	r := acc * f
	if r > arr_combinatoric_limit * arr_combinatoric_limit {
		return arr_combinatoric_limit + 1
	}
	return r
}

// arr_binomial_bounded is C(n, k), saturating past the limit.
fn arr_binomial_bounded(n int, k int) u64 {
	if k < 0 || k > n {
		return 0
	}
	kk := if k > n - k { n - k } else { k }
	mut r := u64(1)
	for i in 0 .. kk {
		r = r * u64(n - i) / u64(i + 1)
		if r > arr_combinatoric_limit {
			return arr_combinatoric_limit + 1
		}
	}
	return r
}

fn arr_combinatoric_refusal(fname string, what string) cx.Node {
	return arr_native_err('[\$array:${fname}] would answer ${what} arrays, more than the ${arr_combinatoric_limit} one call builds — iterate a recursive [?for] instead (E_ARRAY_TOO_MANY)')
}

// arr_native_combinations — gap-131: the k-element combinations of an array,
// each an array of the items in their array order, the combinations in
// lexicographic order of their positions (Python itertools.combinations).
// k = 0 answers the one empty combination [[]]; k past the size answers [];
// a negative k refuses.
fn arr_native_combinations(args []cx.Node) cx.Node {
	if args.len != 2 {
		return arr_native_err('[\$array:combinations] wrong arity — expected ARRAY and K, got ${args.len}')
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('combinations', '[\$array:combinations] the first argument must be an array (cxdm §2.5)', args[0])
	}
	k64 := arr_native_int_arg(args[1]) or {
		return arr_native_err('[\$array:combinations] K must be an int')
	}
	if k64 < 0 {
		return arr_native_err('[\$array:combinations] K must not be negative, got ${k64}')
	}
	n := items.len
	if k64 > i64(n) {
		return arr_native_rebuild([])
	}
	k := int(k64)
	count := arr_binomial_bounded(n, k)
	if count > arr_combinatoric_limit {
		return arr_combinatoric_refusal('combinations', 'C(${n}, ${k})')
	}
	mut out := []cx.Node{cap: int(count)}
	mut idx := []int{len: k, init: index}
	for {
		mut combo := []cx.Node{cap: k}
		for i in idx {
			combo << items[i]
		}
		out << arr_native_rebuild(combo)
		// advance to the next combination of positions
		mut i := k - 1
		for i >= 0 && idx[i] == n - k + i {
			i--
		}
		if i < 0 {
			break
		}
		idx[i]++
		for j in i + 1 .. k {
			idx[j] = idx[j - 1] + 1
		}
	}
	return arr_native_rebuild(out)
}

// arr_native_permutations — gap-132: every ordering of the array's items
// (`permutations ARRAY`), or of k of them (`k-permutations ARRAY K`), each an
// array, in lexicographic order of positions (Python itertools.permutations
// with and without r). The empty array has the one empty ordering [[]];
// k = 0 answers [[]], k past the size answers [], a negative k refuses.
fn arr_native_permutations(args []cx.Node, with_k bool) cx.Node {
	fname := if with_k { 'k-permutations' } else { 'permutations' }
	want := if with_k { 2 } else { 1 }
	if args.len != want {
		shape := if with_k { 'ARRAY and K' } else { 'ARRAY' }
		return arr_native_err('[\$array:${fname}] wrong arity — expected ${shape}, got ${args.len}')
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err(fname, '[\$array:${fname}] the first argument must be an array (cxdm §2.5)', args[0])
	}
	n := items.len
	mut k := n
	if with_k {
		k64 := arr_native_int_arg(args[1]) or {
			return arr_native_err('[\$array:${fname}] K must be an int')
		}
		if k64 < 0 {
			return arr_native_err('[\$array:${fname}] K must not be negative, got ${k64}')
		}
		if k64 > i64(n) {
			return arr_native_rebuild([])
		}
		k = int(k64)
	}
	mut count := u64(1)
	for i in 0 .. k {
		count = arr_count_bounded(count, u64(n - i))
	}
	if count > arr_combinatoric_limit {
		return arr_combinatoric_refusal(fname, 'P(${n}, ${k})')
	}
	mut out := []cx.Node{cap: int(count)}
	mut used := []bool{len: n}
	mut cur := []int{cap: k}
	arr_permute_into(items, k, mut used, mut cur, mut out)
	return arr_native_rebuild(out)
}

// arr_permute_into appends every k-ordering extending `cur`, positions tried
// in ascending order — so the orderings come out lexicographic by position.
fn arr_permute_into(items []cx.Node, k int, mut used []bool, mut cur []int, mut out []cx.Node) {
	if cur.len == k {
		mut perm := []cx.Node{cap: k}
		for i in cur {
			perm << items[i]
		}
		out << arr_native_rebuild(perm)
		return
	}
	for i in 0 .. items.len {
		if used[i] {
			continue
		}
		used[i] = true
		cur << i
		arr_permute_into(items, k, mut used, mut cur, mut out)
		cur.delete_last()
		used[i] = false
	}
}

// arr_native_windows — gap-134: the overlapping runs of k adjacent items, each
// an array, in order (Rust's `windows(k)`, Kotlin's `windowed(k)`): n - k + 1
// windows for k <= n, none for k past the size; k < 1 refuses.
fn arr_native_windows(args []cx.Node) cx.Node {
	if args.len != 2 {
		return arr_native_err('[\$array:windows] wrong arity — expected ARRAY and K, got ${args.len}')
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('windows', '[\$array:windows] the first argument must be an array (cxdm §2.5)', args[0])
	}
	k64 := arr_native_int_arg(args[1]) or {
		return arr_native_err('[\$array:windows] K must be an int')
	}
	if k64 < 1 {
		return arr_native_err('[\$array:windows] K must be at least 1, got ${k64}')
	}
	if k64 > i64(items.len) {
		return arr_native_rebuild([])
	}
	k := int(k64)
	mut out := []cx.Node{cap: items.len - k + 1}
	// each window is a slice of the operand's items, as tail / pop / subarray
	// answer (a V slice: cap == len, so a `<<` on it reallocates, and no array
	// verb writes a flat array's items in place) — cx-private#1836: copying
	// every window held n * k nodes live (k-nucleotide's 18-mers: 720 MB at
	// 1.25M letters, the whole GC cost)
	for i in 0 .. items.len - k + 1 {
		out << arr_native_rebuild(items[i..i + k])
	}
	return arr_native_rebuild(out)
}

// arr_native_zip — cx-private#1534 (RULED: STREAM-1, the letter's four
// recommendations): the pairs of two arrays of EQUAL size, in order, as an
// array of 2-item arrays ([[a1, b1], [a2, b2] …]); a size mismatch refuses
// CXER0100 naming both sizes (E_ARRAY_ZIP_MISMATCH) — two arrays that are
// meant to correspond and do not are a failure, never a silent truncation.
fn arr_native_zip(args []cx.Node) cx.Node {
	if args.len != 2 {
		return arr_native_err('[\$array:zip] wrong arity — expected ARRAY and ARRAY, got ${args.len}')
	}
	a := arr_native_items(args[0]) or {
		return arr_native_operand_err('zip', '[\$array:zip] the first argument must be an array (cxdm §2.5)', args[0])
	}
	b := arr_native_items(args[1]) or {
		return arr_native_operand_err('zip', '[\$array:zip] the second argument must be an array (cxdm §2.5)', args[1])
	}
	if a.len != b.len {
		return arr_native_err('[\$array:zip] the arrays hold ${a.len} and ${b.len} item(s) — zip pairs arrays of equal size; take a subarray of the longer first if a truncation is meant (E_ARRAY_ZIP_MISMATCH)')
	}
	mut out := []cx.Node{cap: a.len}
	for i in 0 .. a.len {
		out << arr_native_rebuild([a[i], b[i]])
	}
	return arr_native_rebuild(out)
}

// arr_native_partition_by — gap-142: the runs of consecutive items whose key
// (the one-parameter FN applied to each item) is equal under value equality,
// each run an array, in order (Clojure partition-by, Python
// itertools.groupby): a key that recurs after another starts a NEW run, unlike
// [?group-by], which partitions the whole input. An err key is the answer.
fn arr_native_partition_by(args []cx.Node, mut env MatchEnv) cx.Node {
	if args.len != 2 {
		return arr_native_err('[\$array:partition-by] wrong arity — expected ARRAY and FN, got ${args.len}')
	}
	items := arr_native_items(args[0]) or {
		return arr_native_operand_err('partition-by', '[\$array:partition-by] the first argument must be an array (cxdm §2.5)', args[0])
	}
	fn_val := args[1]
	mut out := []cx.Node{}
	mut run := []cx.Node{}
	mut prev := cx.mk_null()
	for i, it in items {
		key := apply_fn_value(fn_val, [it], mut env) or { return err_to_node(err) }
		if is_err_node(key) {
			return key
		}
		if i > 0 && !nodes_equal(prev, key) {
			out << arr_native_rebuild(run)
			run = []cx.Node{}
		}
		run << it
		prev = key
	}
	if run.len > 0 {
		out << arr_native_rebuild(run)
	}
	return arr_native_rebuild(out)
}
