@[has_globals]
module code

import cx

// ── The demand-driven pull core — rule EV-PULL (code.md §6.7/§14.4;
// stream 17 W1, #710 item 6) ─────────────────────────────────────────
//
// A combinator pulls from its source exactly what it yields. The
// machinery: every combinator IteratorNode is constructed LAZY (empty
// memo) with its source normalized to an IteratorNode (materialized
// sources wrap in an exhausted iterator, so "read item i" is uniform:
// source.memo[i] when available, else pull the source). Transform
// closures are resolved at CONSTRUCTION and parked ON the iterator
// (IteratorNode.host, an opaque Ring-0 slot holding the code-layer
// IterClosureEntry; frame-local anons may be gone from env.closures by
// pull time) — iter_pull invokes them from the iterator itself, so the
// entry lives exactly as long as the iterator (cx-private#1895: the
// per-program id registry it replaced kept every dead iterator's
// transform and captured scope, ~4.4 KB each, until the program ended). `consumed`/`consumed_inner` are the
// source cursors; memo stays the yielded prefix and sources memoize,
// so nothing re-executes (ev-pull-002: once per item, ever).
//
// DOCUMENTED full-force kinds (§6.7's "except where a combinator
// documents it"): partition and group-by must see the whole source
// to produce their outputs; cycle materializes its base once, then
// yields modularly without re-pulling. Everything else is
// item-incremental. The EV-BUDGET floor guards total pulls.

// iter_wrap_source normalizes any source value to an IteratorNode so
// pull-time reads are uniform. An IteratorNode passes through (chain
// laziness); anything else materializes ONCE into an exhausted
// wrapper (its iteration was already eager by shape).
fn iter_wrap_source(n cx.Node, mut env MatchEnv) cx.Node {
	if n.is_iterator_node() {
		return n
	}
	return cx.mk_iterator_node(cx.IteratorNode{
		source_kind: .iter_range // opaque; exhausted wrappers never re-pull
		source_args: []
		memo:        iterate_env(n, mut env)
		exhausted:   true
	})
}

// IterClosureEntry parks one transform closure + the scope needed to
// rebuild a pull-time env (the closure's own captured bindings and
// defining scope carry its lexical world; the entry scope covers
// nested sibling resolution).
pub struct IterClosureEntry {
pub:
	cl    Closure
	scope &Scope = unsafe { nil }
	// The construction frame's closure table (aliased — the COW
	// discipline keeps aliases read-only): a parked closure's BODY may
	// reference sibling fn values by synthetic id (partials do), which
	// resolve only against this table.
	closures map[string]&Closure
}

// iter_park_closure resolves a transform argument (a closure sentinel
// or fn value) to its Closure and answers the heap entry the iterator
// will own (mk_lazy_iterator_parked),
// returning the registry id carried in source_args.
fn iter_park_closure(fnv cx.Node, mut env MatchEnv) !&IterClosureEntry {
	cl := resolve_closure(fnv, env) or {
		return error('cx-err:CXER0100: combinator transform is not callable')
	}
	return env.state.iter_closure_park(IterClosureEntry{
		cl:       cl
		scope:    env.scope
		closures: env.closures
	})
}

// iter_invoke_parked invokes a parked transform against its OWN
// construction-frame world (closures table + scope — EV-CLOSURE-CAP-
// faithful lexical capture), sharing the caller's state/frame pool.
fn iter_invoke_parked(host voidptr, args []cx.Node, mut env MatchEnv) !cx.Node {
	if host == unsafe { nil } {
		// An iterator decoded from ast_bin, or rebuilt by hand, carries the
		// sentinel but not the entry (host is never serialized).
		return error('cx-err:CXER0001: iterator transform is not parked on this iterator')
	}
	entry := unsafe { &IterClosureEntry(host) }
	mut penv := MatchEnv{
		state:           env.state
		scope:           entry.scope
		closures:        entry.closures
		closures_shared: true
		frame_pool:      env.frame_pool
	}
	return invoke_closure(entry.cl, args, mut penv)!
}

// iter_force_via_state is the env-free consumer's forcing hook
// (iterate() calls it for an unexhausted combinator node): it builds
// a minimal pull env over the shared ProgramState — the transform
// closures carry their own captured bindings and defining scopes, so
// the pull env supplies only state + a scope + a frame pool.
fn iter_force_via_state(mut it cx.IteratorNode, state &ProgramState) ?[]cx.Node {
	mut st := unsafe { state }
	mut scope := st.iter_closure_any_scope()
	mut penv := MatchEnv{
		state:      unsafe { state }
		scope:      scope
		frame_pool: &FramePool{}
	}
	iter_pull(mut it, -1, mut penv) or {
		// A pull failure is NEVER silent: the iterator collapses to an
		// err-terminal carrying the failure (§9.2 at the force point).
		iter_mark_err(mut it, iter_pull_err_node(err))
		return it.memo.clone()
	}
	return it.memo.clone()
}

// iter_pull_err_node turns a pull failure into the err value a program
// sees: a source's own terminal err as it was raised, a coded failure (the
// force budget, a closure's refusal) as an err of that code.
fn iter_pull_err_node(err IError) cx.Node {
	if err is IterUpstreamErr {
		return err.node
	}
	ecode := err_code_of_msg(err.msg())
	mut emsg := err.msg()
	if emsg.starts_with(ecode + ': ') {
		emsg = emsg[ecode.len + 2..]
	}
	return mk_err(ecode, emsg)
}

// iter_mark_err collapses an iterator to its §9.2 err-terminal.
fn iter_mark_err(mut it cx.IteratorNode, e cx.Node) {
	it.memo = [e]
	it.memo_base = 0
	it.exhausted = true
	it.err_terminal = true
}

fn err_code_of_msg(msg string) string {
	if i := msg.index('cx-err:CXER') {
		tail := msg[i..]
		ecode := tail.all_before(' ').trim_right('.,;')
		if ecode.len >= 15 {
			return ecode[..15]
		}
	}
	return 'cx-err:CXER0100'
}

fn scalar_text_of(n cx.Node) string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return v.string_value()
		}
	}
	if n.is_text_node() {
		n_txt := n.text_node()
		return n_txt.value
	}
	return ''
}

// mk_lazy_iterator constructs a demand-driven combinator node (the
// EV-PULL replacement for the retired mk_eager_iterator).
fn mk_lazy_iterator(source_kind cx.IteratorSourceKind, source_args []cx.Node) cx.Node {
	return cx.mk_iterator_node(cx.IteratorNode{
		source_kind: source_kind
		source_args: source_args
		memo:        []
		exhausted:   false
		single_use:  false
	})
}

// iter_parked_sentinel is the source argument standing where a parked
// transform sits in a combinator's source_args (the slot shape ast_bin and
// the arity checks read); the transform itself is the iterator's host.
const iter_parked_sentinel = 'itcl'

// mk_lazy_iterator_parked builds a lazy combinator that OWNS its parked
// transform (cx-private#1895).
fn mk_lazy_iterator_parked(source_kind cx.IteratorSourceKind, source_args []cx.Node, entry &IterClosureEntry) cx.Node {
	return cx.mk_iterator_node(cx.IteratorNode{
		source_kind: source_kind
		source_args: source_args
		memo:        []
		exhausted:   false
		single_use:  false
		host:        voidptr(entry)
	})
}

// iter_source_read reads item `idx` of a (normalized) source,
// pulling it forward on demand. none = the source ended before idx.
fn iter_source_read(src_node cx.Node, idx i64, mut env MatchEnv) !cx.Node {
	if src_node.is_iterator_node() {
		mut src := unsafe { &cx.IteratorNode(src_node.iterator_node()) }
		if iter_count(src) <= idx && !src.exhausted {
			iter_pull(mut src, idx + 1, mut env)!
		}
		if src.err_terminal && src.memo.len == 1 {
			// the source ended in an err (§9.2 err-terminal): every reader
			// downstream ends in the SAME err — a chunk, a zip, a concat never
			// reads it as an early end and answers a silently short sequence
			// (cx-private#1835 §244: fasta wrote half its output and exited 0).
			return IError(IterUpstreamErr{
				node: src.memo[0]
			})
		}
		if iter_count(src) > idx {
			if idx < src.memo_base {
				// a single reader reads forward only (iter_trim_to keeps the item
				// read); reaching below the trimmed prefix is an engine fault,
				// never a silently different item.
				if src.single_use {
					// a single-use stream (io:line-iter) read again by a second
					// reader: the lines it passed are gone, as at its end
					return error('cx-err:CXER0105: single-use iterator already walked — second walk is not permitted')
				}
				return error('cx-err:CXER0001: single-reader iterator read below its trimmed prefix (${idx} < ${src.memo_base})')
			}
			item := src.memo[int(idx - src.memo_base)]
			if src.trim {
				iter_trim_to(mut src, idx)
			}
			return item
		}
		return error(iter_src_end)
	}
	// Non-normalized source (defensive): eager read.
	items := iterate_env(src_node, mut env)
	if i64(items.len) > idx {
		return items[int(idx)]
	}
	return error(iter_src_end)
}

// IterUpstreamErr carries a source's terminal err up through a reader's
// step: iter_pull marks the reader err-terminal with the same node, so the
// err a program sees is the one its source raised, position and all.
struct IterUpstreamErr {
	Error
	node cx.Node
}

fn (e IterUpstreamErr) msg() string {
	return 'iterator source ended in an err'
}

// iter_src_end is the in-band source-exhausted sentinel for
// iter_source_read (a Result, not an Option — V callers then pattern
// on the message; never surfaces to programs).
const iter_src_end = '__iter_src_end__'

// iter_count is how many items an iterator has yielded so far — its memo's
// length plus the prefix a single reader has already passed and trimmed
// (code.md §6.7, cx-private#1866 (a)).
@[inline]
fn iter_count(it &cx.IteratorNode) i64 {
	return it.memo_base + i64(it.memo.len)
}

// iter_trim_min is the dead prefix a single-reader iterator carries before
// its memo is compacted: compaction copies the live tail, so it runs once the
// dead part is at least this long and at least half the memo — amortized
// O(1) per item, and a chain read once holds O(1) items per stage.
const iter_trim_min = 4096

// iter_trim_min_items is iter_trim_min counted in the source items a memo
// item holds: a [?chunks K …] item is K of them, so its dead prefix is
// compacted after iter_trim_min / K chunks (at least one), and a chain read
// once holds O(1) chunks, not 4,096 (cx-core-code#231; code.md §8).
fn iter_trim_min_items(it &cx.IteratorNode) i64 {
	if it.source_kind == .iter_chunks && it.source_args.len > 1 {
		k := iter_arg_int(it.source_args[1])
		if k > 1 {
			per := i64(iter_trim_min) / k
			return if per > 1 { per } else { i64(1) }
		}
	}
	return i64(iter_trim_min)
}

// iter_trim_to drops the memo prefix below `idx` (the item just read stays:
// a reader may read its current item again — [?flatten] reads its source's
// current item once per inner item). Only a trim iterator is trimmed: one
// written in place as a combinator's source, so its one reader is the only
// reader there can be (cx-private#1866 (a); named, stored, captured and
// returned iterators keep GAPS-2's replay).
fn iter_trim_to(mut it cx.IteratorNode, idx i64) {
	dead := idx - it.memo_base
	if dead < iter_trim_min_items(it) || dead * 2 < i64(it.memo.len) || it.err_terminal {
		return
	}
	// The live tail moves to the front of the same backing, which keeps its
	// capacity: the next pulls append with no allocation (cx-examples#249:
	// k-nucleotide's reports each walk 125 million windows, and a fresh backing
	// cloned at every trim plus its regrowth was ~96 B a window of garbage under
	// seven [par] threads). No backing is dropped, so none needs clearing
	// (cx-private CRIT-1 cleared the dead prefix of the one a clone dropped: a
	// stale conservative stack word into it kept 4,096 dead items alive). The
	// vacated tail is NOT cleared — V's vgc contract (cx #657, array.delete): a
	// moved item's old copy stays where a concurrent mark may still find it;
	// the next pulls overwrite those slots, so at most one trim's items stay
	// reachable a while longer. A backing a slice shares is copied instead,
	// and left as the slice sees it (V delete_many).
	it.memo.delete_many(0, int(dead))
	it.memo_base = idx
}

// iter_read_or_end wraps iter_source_read: (item, false) or
// (dummy, true) on source end; real errors propagate.
fn iter_read_or_end(src cx.Node, idx i64, mut env MatchEnv) !(cx.Node, bool) {
	item := iter_source_read(src, idx, mut env) or {
		if err.msg() == iter_src_end {
			return cx.mk_null(), true
		}
		return err
	}
	return item, false
}

// iter_pull extends `it.memo` to `want` items (want < 0 = all),
// setting `exhausted` when the source ends. The one entry point for
// demand-driven consumption; generator and live-source kinds delegate
// to the pre-W1 full-force walker (they carry no closures) except
// the bounded generators, which respect `want`.
fn iter_pull(mut it cx.IteratorNode, want i64, mut env MatchEnv) ! {
	if it.exhausted {
		return
	}
	if want < 0 && iter_statically_infinite(cx.mk_iterator_node(it)) {
		return error('cx-err:CXER0100: infinite range cannot be fully materialised — use [take] / [take-while]')
	}
	// EV-BUDGET: implementations MUST accept ≥ the floor in pulls
	// BEFORE the guard may fire — exactly-at-the-floor succeeds. The guard
	// is a backstop against a force that never ends, so it watches only a
	// chain whose length nothing bounds: a chain over a finite source (a
	// sequence, a bounded range, a [?take], a bounded [?cycle]) takes at
	// most that source's pulls and is never refused for its size
	// (cx-private#1835 §243, code.md §6.7).
	// The finiteness walk runs only once the steps pass the floor: a
	// single-reader walk calls iter_pull once per item, and building the
	// node to ask cost an allocation per item (cx-core-code#102).
	mut steps := i64(0)
	for !it.exhausted && (want < 0 || iter_count(it) < want) {
		if steps > i64(generator_force_budget) && steps == i64(generator_force_budget) + 1
			&& !iter_statically_finite(cx.mk_iterator_node(it)) {
			return error('cx-err:CXER0100: iterator force budget exceeded (EV-BUDGET floor ${generator_force_budget})')
		}
		steps++
		iter_pull_step(mut it, want, mut env) or {
			if err is IterUpstreamErr {
				iter_mark_err(mut it, err.node)
				return
			}
			return err
		}
	}
}

// iter_pull_step advances the iterator by AT LEAST one yielded item
// or exhausts it. One match arm per incremental kind.
fn iter_pull_step(mut it cx.IteratorNode, want i64, mut env MatchEnv) ! {
	match it.source_kind {
		.iter_map {
			item, item_end := iter_read_or_end(it.source_args[0], it.consumed, mut env)!
			if item_end {
				it.exhausted = true
				return
			}
			it.consumed++
			mapped := iter_invoke_parked(it.host, [item], mut env)!
			if is_err_value(mapped) {
				iter_mark_err(mut it, mapped)
				return
			}
			it.memo << mapped
		}
		.iter_filter {
			// gap-259 (#1818 §40): a third source argument names the
			// [?take-while] / [?drop-while] mode (eval_while_directive).
			mode := if it.source_args.len > 2 && it.source_args[2].is_scalar_node() {
				it.source_args[2].scalar_value().string_value()
			} else {
				''
			}
			item, item_end := iter_read_or_end(it.source_args[0], it.consumed, mut env)!
			if item_end {
				it.exhausted = true
				return
			}
			it.consumed++
			if mode == 'drop-while' && iter_count(it) > 0 {
				// past the leading run: every item is kept, the predicate
				// no longer consulted.
				it.memo << item
				return
			}
			verdict := iter_invoke_parked(it.host, [item], mut env)!
			if is_err_value(verdict) {
				// §9.2 / #348(a): an err-valued predicate short-circuits
				// the whole filter — under EV-PULL it surfaces at the
				// force point (err-terminal).
				iter_mark_err(mut it, verdict)
				return
			}
			pass := node_ebv(verdict)!
			match mode {
				'take-while' {
					if pass {
						it.memo << item
					} else {
						it.exhausted = true
					}
				}
				'drop-while' {
					if !pass {
						it.memo << item
					}
				}
				else {
					if pass {
						it.memo << item
					}
				}
			}
		}
		.iter_take {
			n := iter_arg_int(it.source_args[1])
			if iter_count(it) >= n {
				it.exhausted = true
				return
			}
			item, item_end := iter_read_or_end(it.source_args[0], it.consumed, mut env)!
			if item_end {
				it.exhausted = true
				return
			}
			it.consumed++
			it.memo << item
			if iter_count(it) >= n {
				it.exhausted = true
			}
		}
		.iter_drop {
			n := iter_arg_int(it.source_args[1])
			idx := n + it.consumed
			item, item_end := iter_read_or_end(it.source_args[0], idx, mut env)!
			if item_end {
				it.exhausted = true
				return
			}
			it.consumed++
			it.memo << item
		}
		.iter_enumerate {
			item, item_end := iter_read_or_end(it.source_args[0], it.consumed, mut env)!
			if item_end {
				it.exhausted = true
				return
			}
			// GAPS-1 (#1810 §1): the index is the item's 1-based POSITION —
			// code.md §D4's one value-surface index origin, the index $nth
			// reads the item back with (gap-151-enumerate-one-based).
			idx := it.consumed + 1
			it.consumed++
			it.memo << cx.mk_element(cx.Element{
				name:  seq_marker_name
				items: [cx.mk_int(idx),
					item]
			})
		}
		.iter_zip {
			// n-ary (#1238): the [?zip] directive takes two OR MORE sources and
			// stops at the shortest — the stepper used to read exactly two.
			mut tup := []cx.Node{cap: it.source_args.len}
			for src in it.source_args {
				item, ended := iter_read_or_end(src, it.consumed, mut env)!
				if ended {
					it.exhausted = true
					return
				}
				tup << item
			}
			it.consumed++
			it.memo << cx.mk_element(cx.Element{ name: seq_marker_name, items: tup })
		}
		.iter_chunks {
			size := iter_arg_int(it.source_args[1])
			mut chunk := []cx.Node{}
			for i64(chunk.len) < size {
				item, ended := iter_read_or_end(it.source_args[0], it.consumed, mut env)!
				if ended {
					break
				}
				it.consumed++
				chunk << item
			}
			if chunk.len == 0 {
				it.exhausted = true
				return
			}
			it.memo << cx.mk_element(cx.Element{ name: seq_marker_name, items: chunk })
			if i64(chunk.len) < size {
				it.exhausted = true
			}
		}
		.iter_concat, .iter_chain {
			// consumed_inner = which source; consumed = index within it.
			for int(it.consumed_inner) < it.source_args.len {
				item, ended := iter_read_or_end(it.source_args[int(it.consumed_inner)], it.consumed, mut env)!
				if ended {
					it.consumed_inner++
					it.consumed = 0
					continue
				}
				it.consumed++
				it.memo << item
				return
			}
			it.exhausted = true
		}
		.iter_cycle {
			// `max=` bounds the TOTAL yield (#1238: the directive yields exactly
			// max items; the stepper used to cycle forever).
			// GAPS-1 (#1810 §4): a third argument is the ROUND bound
			// ([?cycle N SOURCE]) — N periods of the base, checked once the
			// base's period is known below.
			rounds_bound := it.source_args.len > 2
			if it.source_args.len > 1 && !rounds_bound
				&& it.consumed >= iter_arg_int(it.source_args[1]) {
				it.exhausted = true
				return
			}
			// The base materializes ONCE (documented — a cycle must know
			// its period); yields are modular reads of the base memo.
			base := it.source_args[0]
			if base.is_iterator_node() {
				mut b := unsafe { &cx.IteratorNode(base.iterator_node()) }
				if !b.exhausted {
					iter_pull(mut b, -1, mut env)!
				}
				if b.memo.len == 0 {
					it.exhausted = true
					return
				}
				// REFUTE-1 on the union: N × period can pass int64 — a bound
				// that large is never reached, so it is not multiplied (the
				// product wrapped negative and the cycle yielded nothing).
				if rounds_bound {
					rounds := iter_arg_int(it.source_args[2])
					period := i64(b.memo.len)
					if rounds <= max_i64 / period && it.consumed >= rounds * period {
						it.exhausted = true
						return
					}
				}
				it.memo << b.memo[int(it.consumed % i64(b.memo.len))]
				it.consumed++
				return
			}
			it.exhausted = true
		}
		.iter_scan {
			// The seed is item 0 (#1238: [?scan] over n items yields n + 1 values,
			// init first — the eager form's shape, now pulled).
			if iter_count(it) == 0 && it.consumed == 0 {
				it.memo << it.source_args[2]
				return
			}
			item, item_end := iter_read_or_end(it.source_args[0], it.consumed, mut env)!
			if item_end {
				it.exhausted = true
				return
			}
			it.consumed++
			acc := it.memo.last()
			stepped := iter_invoke_parked(it.host, [acc, item], mut env)!
			if is_err_value(stepped) {
				// #1821 §4: an err-valued step short-circuits the scan, as an
				// err-valued [?map] transform does (§9.2 at the force point).
				iter_mark_err(mut it, stepped)
				return
			}
			it.memo << stepped
		}
		.iter_flatten {
			for {
				inner, inner_end := iter_read_or_end(it.source_args[0], it.consumed, mut env)!
				if inner_end {
					it.exhausted = true
					return
				}
				// GAPS-1 (#1811 §2): an inner ITERATOR is pulled item by
				// item through its own memo — never forced whole (an
				// infinite inner iterator used to force to its refusal and
				// answer `()` silently; gap-171-flatten-is-lazy). An
				// already-materialized inner value reads its items directly.
				if inner.is_iterator_node() {
					sub, sub_end := iter_read_or_end(inner, it.consumed_inner, mut env)!
					if sub_end {
						it.consumed++
						it.consumed_inner = 0
						continue
					}
					if is_err_value(sub) {
						iter_mark_err(mut it, sub)
						return
					}
					it.consumed_inner++
					it.memo << sub
					return
				}
				inner_items := iterate_env(inner, mut env)
				if it.consumed_inner < i64(inner_items.len) {
					it.memo << inner_items[int(it.consumed_inner)]
					it.consumed_inner++
					if it.consumed_inner >= i64(inner_items.len) {
						it.consumed++
						it.consumed_inner = 0
					}
					return
				}
				it.consumed++
				it.consumed_inner = 0
			}
		}
		.iter_iterate {
			// GAPS-1 (#1810 §19, #1811 §1): [$iterate f seed] pulls ONE
			// step per demanded item — seed, f(seed), f(f(seed)), … — so a
			// bounded consumer ([?take n], [$first]) reads its prefix the
			// way it reads [$range 1 *]'s. Forcing it WHOLE keeps the
			// static refusal (iter_pull's want < 0 guard). The step function
			// is parked at construction (iter_iterate_parked) and applied
			// against its own construction frame; an err step value ends the
			// progression (railway, §1.4), as in the [?for] walker.
			if it.source_args.len < 2 {
				it.exhausted = true
				return
			}
			if iter_count(it) == 0 {
				it.memo << it.source_args[1]
				return
			}
			cur := it.memo.last()
			if is_err_value(cur) {
				it.exhausted = true
				return
			}
			next := if it.source_args.len > 2 {
				iter_invoke_parked(it.host, [cur], mut env)!
			} else {
				apply_fn_value(it.source_args[0], [cur], mut env)!
			}
			it.memo << next
		}
		.iter_unfold {
			// cx-core-code#104 (code.md §6.5): [$unfold f seed] pulls ONE
			// application of f per demanded item — f(state) answers () (the
			// end) or [value, next-state] — so it is force-realizable from any
			// consumer ([$count], a bound value, a combinator's source), the
			// EV-BUDGET floor backstopping a runaway. An err from f is that
			// element and ends the generator (§9.2); a malformed answer is
			// CXER0100 at that pull. Unparked (no fourth argument), it keeps
			// the walker-only refusal below.
			if it.source_args.len < 4 {
				iter_mark_err(mut it, mk_err('cx-err:CXER0100',
					'unfold: generator must be consumed in a value or [?for] context'))
				return
			}
			res := iter_invoke_parked(it.host, [it.source_args[3]], mut env)!
			if is_err_value(res) {
				it.memo << res
				it.exhausted = true
				return
			}
			if is_empty_seq(res) {
				it.exhausted = true
				return
			}
			val, nxt := unfold_pair(res) or {
				iter_mark_err(mut it, mk_err('cx-err:CXER0100',
					'unfold: f must return () or a 2-element [value, next-state] array'))
				return
			}
			it.memo << val
			it.source_args[3] = nxt
		}
		.iter_host_pull {
			// cx-core-data#66 / cx-core-code#102: a finite live source — one
			// item per pull through its named hook; none is its end. An err item
			// is the last (§9.2).
			item := host_pull_next(mut it) or {
				it.exhausted = true
				return
			}
			it.memo << item
			if is_err_value(item) && !host_pull_errs_are_items(it) {
				it.exhausted = true
			}
		}
		.iter_range_open {
			// The open range yields bounded under EV-PULL: value =
			// start + step * yielded-count; never self-exhausts (the
			// bounded consumer or the budget is the stop).
			start := iter_arg_int(it.source_args[0])
			step := if it.source_args.len > 1 { iter_arg_int(it.source_args[1]) } else { i64(1) }
			it.memo << cx.mk_int(start + step * iter_count(it))
		}
		.iter_range {
			// A bounded integer range written in place as a combinator's
			// source (iter_owned_range) is read in place, one item per pull
			// — never materialized (cx-private#1866 (a)). Every other range
			// node keeps the classic walker.
			if it.trim && it.source_args.len == 3 {
				start := iter_arg_int(it.source_args[0])
				end := iter_arg_int(it.source_args[1])
				step := iter_arg_int(it.source_args[2])
				v := start + step * iter_count(it)
				if (step > 0 && v > end) || (step < 0 && v < end) {
					it.exhausted = true
					return
				}
				it.memo << cx.mk_int(v)
				return
			}
			pull_iterator_to_end(mut it) or {
				it.exhausted = true
				return err
			}
		}
		else {
			// Generator / live / full-force kinds: the pre-W1 walker
			// (range/open-range/iterate/unfold respect no `want` — the
			// bounded consumers above are the demand seam; partition /
			// group-by are DOCUMENTED full-force).
			pull_iterator_to_end(mut it) or {
				it.exhausted = true
				return err
			}
		}
	}
}

fn iter_arg_int(n cx.Node) i64 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_int() {
			return v.int_value()
		}
	}
	return 0
}

// iterate_env is the env-bearing forcing consumer: combinator
// iterators pull to exhaustion THROUGH their closures; every other
// shape takes the classic iterate() path.
pub fn iterate_env(n cx.Node, mut env MatchEnv) []cx.Node {
	if n.is_iterator_node() {
		n_itr := n.iterator_node()
		if !n_itr.exhausted {
			mut it := unsafe { &cx.IteratorNode(n.iterator_node()) }
			iter_pull(mut it, -1, mut env) or {
				// cx-private#1821 §4 (gap-280, RULED: GAPS-2): a pull failure
				// is NEVER silent here either — it used to answer the memo
				// pulled so far, so a [?scan] whose step refused answered its
				// init alone at exit 0 (and a force-budget refusal answered a
				// truncated prefix). The iterator collapses to its §9.2
				// err-terminal carrying the failure (a source's own terminal
				// err as raised, cx-private#1835 §244), as iter_force_via_state
				// does, and the program-result boundary answers it bare.
				iter_mark_err(mut it, iter_pull_err_node(err))
				return it.memo.clone()
			}
			return it.memo.clone()
		}
	}
	return iterate(n)
}

// force_lazy_result forces any unexhausted iterators reachable in a
// program RESULT while the env is still alive — the one boundary
// where laziness must end (render/EBV are env-free by design and
// never force). Containers recurse shallowly (sequence/array/element
// items); everything else passes through.
pub fn force_lazy_result(n cx.Node, mut env MatchEnv) cx.Node {
	if n.is_iterator_node() {
		n_itr := n.iterator_node()
		items := iterate_env(n, mut env)
		if n_itr.err_terminal && items.len == 1 {
			// §9.2 short-circuit: the err IS the result, bare.
			return items[0]
		}
		return cx.mk_element(cx.Element{ name: seq_marker_name, items: items })
	}
	if n.is_element() {
		n_el := n.element()
		mut changed := false
		mut new_items := []cx.Node{cap: n_el.items.len}
		for it in n_el.items {
			f := force_lazy_result(it, mut env)
			if !changed && !f.is_iterator_node() {
				// cheap identity check is not possible on sum values;
				// track change by kind transition only.
				if it.is_iterator_node() {
					changed = true
				}
			}
			new_items << f
		}
		if changed {
			mut e2 := *n.element()
			e2.items = new_items
			return cx.mk_element(e2)
		}
		return n
	}
	return n
}

// g_iter_pull_state carries the current program's state pointer so the
// env-free iterate() can force combinator chains (set by new_env; one
// program per process at a time — the established process-global
// posture of caps/prof/sched).
__global (
	g_iter_pull_state voidptr
)

// iter_pull_state_set is called by new_env.
fn iter_pull_state_set(state &ProgramState) {
	g_iter_pull_state = voidptr(state)
}

// iter_is_pull_kind reports whether a source kind takes the W1
// demand-driven pull path (combinator kinds; generators and live
// sources keep the classic walker).
fn iter_is_pull_kind(k cx.IteratorSourceKind) bool {
	return k in [cx.IteratorSourceKind.iter_map, .iter_filter, .iter_take, .iter_drop,
		.iter_zip, .iter_enumerate, .iter_chunks, .iter_concat, .iter_chain, .iter_cycle,
		.iter_scan, .iter_flatten, .iter_range_open, .iter_unfold, .iter_host_pull]
}

// iter_iterate_parked parks the step function of a freshly built
// [$iterate f seed] (GAPS-1, #1810 §19): the builtin that builds it is
// env-free, so its call site (dispatch_call_fallback / a builtin function
// value) hands the result here with the live env, and the step closure joins
// the iterator as its parked host (a sentinel third source argument) — the pull step then
// applies it from ANY consumer's env, as every combinator's transform is.
// Every other value passes through untouched.
fn iter_iterate_parked(r cx.Node, mut env MatchEnv) cx.Node {
	if !r.is_iterator_node() {
		return r
	}
	ri := r.iterator_node()
	if ri.source_kind !in [cx.IteratorSourceKind.iter_iterate, .iter_unfold]
		|| ri.source_args.len != 2 || ri.exhausted || ri.memo.len > 0 {
		return r
	}
	entry := iter_park_closure(ri.source_args[0], mut env) or { return r }
	if ri.source_kind == .iter_unfold {
		// cx-core-code#104: [$unfold f seed] parks f as [$iterate]'s step is,
		// and carries the state the next pull applies f to as a fourth
		// source argument (the seed until the first pull) — so ANY consumer
		// forces it through the pull core, as code.md §6.5 says it may.
		return mk_lazy_iterator_parked(.iter_unfold, [ri.source_args[0], ri.source_args[1],
			mk_scalar_string(iter_parked_sentinel), ri.source_args[1]], entry)
	}
	return mk_lazy_iterator_parked(.iter_iterate, [ri.source_args[0], ri.source_args[1],
		mk_scalar_string(iter_parked_sentinel)], entry)
}

// iter_first_lazy answers [$first] of an unexhausted iterator by pulling ONE
// item (GAPS-1, #1811 §1: gap-170-first-is-lazy) — never the whole source, so
// a search written as `[$first [?map XS [using F]]]` stops at the first hit
// and an infinite source answers its head. The empty iterator answers `()`;
// a pull failure is the err value, never a silent empty.
fn iter_first_lazy(n cx.Node) cx.Node {
	items := iter_prefix_lazy(n, 1) or { return err_node_of(err) }
	if items.len > 0 {
		return items[0]
	}
	return cx.mk_element(cx.Element{ name: seq_marker_name })
}

// iter_prefix_lazy pulls at most `k` items of an unexhausted iterator and
// answers them (fewer when the source ends first) — the one pull the
// prefix consumers share: [$first] / [$head] (1), [$empty] / [$exists] (1),
// [$nth … K] (K). GAPS-1 (#1811): a consumer that needs a prefix never
// forces the whole source, so an infinite source answers instead of
// refusing "cannot be fully materialised", and [$nth] of an iterator reads
// its K-th item (it read the iterator as ONE item: 'out of range (1..1)').
fn iter_prefix_lazy(n cx.Node, k int) ![]cx.Node {
	mut it := unsafe { &cx.IteratorNode(n.iterator_node()) }
	if g_iter_pull_state == unsafe { nil } {
		items := iterate(n)
		return if items.len > k { items[..k] } else { items }
	}
	state := unsafe { &ProgramState(g_iter_pull_state) }
	mut st := unsafe { state }
	mut scope := st.iter_closure_any_scope()
	mut penv := MatchEnv{
		state:      unsafe { state }
		scope:      scope
		frame_pool: &FramePool{}
	}
	iter_pull(mut it, i64(k), mut penv)!
	return if it.memo.len > k { it.memo[..k].clone() } else { it.memo.clone() }
}

// err_node_of turns a pull failure into the err value the consumer answers
// (a source's own terminal err as raised — iter_pull_err_node).
fn err_node_of(e IError) cx.Node {
	return iter_pull_err_node(e)
}

// iter_statically_infinite reports a chain that can NEVER exhaust —
// an open-range (or a map/filter/… whose source chain bottoms out in
// one) with no bounding take between. Unbounded forcing of such a
// chain keeps the classic STATIC refusal (never a 1M-pull crawl to
// the budget guard).
// iter_statically_finite reports whether a chain's length is bounded by a
// finite source it bottoms out in — the dual of iter_statically_infinite,
// and conservative: a kind whose end depends on a closure or a live source
// ([$unfold], [?flatten] of possibly-unbounded members, the accept / read
// iterators) is never finite here, so the EV-BUDGET guard keeps watching it.
fn iter_statically_finite(n cx.Node) bool {
	if !n.is_iterator_node() {
		// a materialized value (a sequence, an array, a scalar) is finite
		return true
	}
	n_itr := n.iterator_node()
	match n_itr.source_kind {
		.iter_range, .iter_take, .iter_host_pull {
			// a host pull source is bounded by what it reads (a file by its
			// size; cx-core-data#66), never by the generator budget
			return true
		}
		.iter_cycle {
			return n_itr.source_args.len >= 2
		}
		.iter_map, .iter_filter, .iter_drop, .iter_scan, .iter_enumerate, .iter_chunks {
			return n_itr.source_args.len > 0 && iter_statically_finite(n_itr.source_args[0])
		}
		.iter_zip {
			// stops at the shortest source: finite when ANY source is.
			for s in n_itr.source_args {
				if iter_statically_finite(s) {
					return true
				}
			}
			return false
		}
		.iter_concat, .iter_chain {
			for s in n_itr.source_args {
				if !iter_statically_finite(s) {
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

fn iter_statically_infinite(n cx.Node) bool {
	if n.is_iterator_node() {
		n_itr := n.iterator_node()
		match n_itr.source_kind {
			.iter_range_open, .iter_iterate {
				return true
			}
			.iter_cycle {
				// #1238: a cycle with max= yields exactly max items — finite; only
				// the unbounded form (no max) is statically infinite.
				return n_itr.source_args.len < 2
			}
			.iter_take {
				return false
			}
			.iter_map, .iter_filter, .iter_drop, .iter_scan, .iter_enumerate, .iter_chunks, .iter_flatten {
				// gap-259 (#1818 §40): [?take-while] stops at its first failing
				// item, so it is never statically infinite — a predicate bounds
				// it as a count bounds [?take].
				if n_itr.source_kind == .iter_filter && n_itr.source_args.len > 2
					&& n_itr.source_args[2].is_scalar_node()
					&& n_itr.source_args[2].scalar_value().string_value() == 'take-while' {
					return false
				}
				if n_itr.source_args.len > 0 {
					return iter_statically_infinite(n_itr.source_args[0])
				}
			}
			.iter_zip {
				// stops at the shortest source: infinite only if EVERY source is.
				for s in n_itr.source_args {
					if !iter_statically_infinite(s) {
						return false
					}
				}
				return n_itr.source_args.len > 0
			}
			.iter_concat, .iter_chain {
				for s in n_itr.source_args {
					if iter_statically_infinite(s) {
						return true
					}
				}
			}
			else {}
		}
	}
	return false
}

fn mk_scalar_string(s string) cx.Node {
	return cx.mk_string(s)
}

// ── [?for] over a pull-kind iterator source (gap-272, cx-private#1820,
// RULED: GAPS-2) ─────────────────────────────────────────────────────
//
// A `[?for]` generator whose source is an unexhausted combinator iterator
// (a lazy [?map] / [?filter] / [?scan] / [?flatten] / …) and whose
// comprehension carries a terminator (`[take]` / `[take-while]`) pulls the
// source ONE item at a time through iter_source_read, so the terminator stops
// the source: `[?for [in $r [?map [$range 1 *] [using F]]] [take 1] …]`
// evaluates F once. The pulled prefix is the source node's own memo, so a
// second reader of the same iterator replays it and pulls on from there.
// Without a terminator the walk keeps the whole-force path (iterate), whose
// refusals and err-terminal shape are unchanged.
//
// The force budget (EV-BUDGET) still bounds a terminator that never fires:
// past the floor of pulled source items the comprehension REFUSES with
// CXER0100 — never a truncated answer (the #1821 §3 rule, gap-279).

// iter_for_pull_walkable reports whether a [?for] generator source takes the
// one-item-at-a-time walk: an unexhausted pull-kind iterator under a
// comprehension that carries a terminator.
fn iter_for_pull_walkable(source_val cx.Node, limit_state ForLimitState) bool {
	if !source_val.is_iterator_node() {
		return false
	}
	it := source_val.iterator_node()
	if it.exhausted || !iter_is_pull_kind(it.source_kind) {
		return false
	}
	// an owned (single-reader) chain over a finite source is walked item by
	// item even with no terminator, so it trims as it goes (cx-private#1866
	// (a)); an unbounded one keeps the classic force and its refusal.
	return (it.trim && iter_statically_finite(source_val)) || limit_state.remaining >= 0
		|| limit_state.takewhile_active
}

// iter_own_fresh_host_pull — a host pull source not yet read (strings:windows,
// io:line-iter), answered by a call written in place, is owned by its one
// reader (trim): the for walk above, the light group-by and the compiled
// runner then read it one item at a time (cx-private#1836: every window of
// k-nucleotide's 1.25M-letter sequence was built first — 106 MB live per
// report, 965 MB RSS for the seven under [par]). Answers whether the source
// is such an iterator (a read one, or any other kind, is left as it is).
fn iter_own_fresh_host_pull(source_val cx.Node) bool {
	if !source_val.is_iterator_node() {
		return false
	}
	it := source_val.iterator_node()
	if it.source_kind != .iter_host_pull || it.exhausted || it.memo.len > 0 || it.memo_base > 0 {
		return false
	}
	iter_own(source_val)
	return true
}

// iter_for_budget_refusal — the refusal a [?for] raises when it has pulled its
// source past the EV-BUDGET floor without its terminator firing.
fn iter_for_budget_refusal() IError {
	return EvalError{
		code:    'cx-err:CXER0100'
		message: 'iterator force budget exceeded (EV-BUDGET floor ${generator_force_budget}) — the [?for] pulled its source past the floor without its [take] / [take-while] firing'
	}
}

// iter_for_pull_item reads item `i` of a pull-kind source for the walk.
// Answers (item, ended, last). A pull failure, and an err-valued step that
// collapsed the source to its err-terminal, are delivered as the item at the
// pull point — the §9.2 force-point rule, the err iterate() would have
// delivered — and end the walk after it (`last`). A force-budget failure
// inside the source's own pull is the comprehension's refusal.
fn iter_for_pull_item(src cx.Node, i i64, mut env MatchEnv) !(cx.Node, bool, bool) {
	mut it := unsafe { &cx.IteratorNode(src.iterator_node()) }
	item, ended := iter_read_or_end(src, i, mut env) or {
		if err.msg().contains('force budget exceeded') {
			return iter_for_budget_refusal()
		}
		ecode := err_code_of_msg(err.msg())
		mut emsg := err.msg()
		if emsg.starts_with(ecode + ': ') {
			emsg = emsg[ecode.len + 2..]
		}
		e := mk_err(ecode, emsg)
		iter_mark_err(mut it, e)
		return e, false, true
	}
	if it.err_terminal {
		if ended {
			if it.memo.len > 0 {
				return it.memo[0], false, true
			}
			return item, true, true
		}
		return item, false, true
	}
	return item, ended, false
}

// iter_single_use_walked (cx-core-code#170): a walk of a single-use source
// (io:line-iter) leaves it walked however it ended — at the source's end, or
// early at a [take], a [take-while] or a decided [$any] — so the items it read
// are gone and a second walk is CXER0105 (io.md §3.4, csv.md §3.1), never a
// replay of the first items its memo still held (the trim is lazy).
fn iter_single_use_walked(source_val cx.Node) {
	if !source_val.is_iterator_node() {
		return
	}
	mut it := unsafe { &cx.IteratorNode(source_val.iterator_node()) }
	if !it.single_use || it.exhausted || it.err_terminal {
		return
	}
	it.memo_base += i64(it.memo.len)
	it.memo = []cx.Node{}
	it.exhausted = true
}

// iter_pull_walk walks a pull-kind source one item at a time through the
// downstream clauses (run_for_clauses' twin of iter_open_range_walk).
fn iter_pull_walk(source_val cx.Node, c cx.ProgramForClause, clauses []cx.ProgramForClause,
	idx int, spec YieldSpec, mut env MatchEnv, mut out []cx.Node,
	mut limit_state ForLimitState) ! {
	defer {
		iter_single_use_walked(source_val)
	}
	// cx-private#1843 §6: EV-BUDGET watches only a chain whose length nothing
	// bounds — a chain over a finite source (a bounded range through
	// [?scan] / [?map] / …) is pulled to its end at any length, with a
	// [take] that never fires as without one (code.md §6.7, #1835 §243).
	bounded := iter_statically_finite(source_val)
	mut i := i64(0)
	for {
		if limit_state.remaining == 0 {
			return
		}
		if !bounded && i > i64(generator_force_budget) {
			return iter_for_budget_refusal()
		}
		item, ended, last := iter_for_pull_item(source_val, i, mut env)!
		if ended {
			return
		}
		gen_emit_item(c, item, clauses, idx, spec, int(i), mut env, mut out, mut limit_state)!
		if last {
			return
		}
		i++
	}
}

// iter_pull_walk_streamed — the streamed twin of iter_pull_walk.
fn iter_pull_walk_streamed(source_val cx.Node, c cx.ProgramForClause, clauses []cx.ProgramForClause,
	idx int, spec YieldSpec, mut env MatchEnv, mut ctx StreamCtx,
	mut limit_state ForLimitState) ! {
	defer {
		iter_single_use_walked(source_val)
	}
	// cx-private#1843 §6: EV-BUDGET watches only a chain whose length nothing
	// bounds — a chain over a finite source (a bounded range through
	// [?scan] / [?map] / …) is pulled to its end at any length, with a
	// [take] that never fires as without one (code.md §6.7, #1835 §243).
	bounded := iter_statically_finite(source_val)
	mut i := i64(0)
	for {
		if limit_state.remaining == 0 {
			return
		}
		if !bounded && i > i64(generator_force_budget) {
			return iter_for_budget_refusal()
		}
		item, ended, last := iter_for_pull_item(source_val, i, mut env)!
		if ended {
			return
		}
		gen_emit_item_streamed(c, item, clauses, idx, spec, int(i), mut env, mut ctx, mut limit_state)!
		if last {
			return
		}
		i++
	}
}

// host_pull_io_line names io:line-iter's pull hook (cx-core-code#102).
const host_pull_io_line = 'io:line-iter'

// host_pull_csv_rows names csv:rows' pull hook (cx-core-code#131): one record
// off the handle per pull, source_args [name, handle, dialect, header].
const host_pull_csv_rows = 'csv:rows'

// host_pull_csv_schema_rows names csv:rows-with-schema's pull hook (csv.md §3.1, cx-core-data#83
// row 4): one checked record off the handle per pull, source_args [name, handle, schema, header].
// The first row outside the shape is the walk's last item (§9.2), as an err item is for every
// source but csv:rows and xlsx:rows.
const host_pull_csv_schema_rows = 'csv:rows-with-schema'

// host_pull_csv_typed_rows names the typed csv:rows walk (cx-core-code#253, cx pivots): rows-with-schema's
// pull hook under the schema {types: …} makes, its rows numbered from the first after the header.
const host_pull_csv_typed_rows = 'csv:rows-typed'

// host_pull_xlsx_rows names xlsx:rows' pull hook (xlsx.md §3.3,
// cx-core-code#157): one sheet row off the handle per pull, source_args
// [name, handle, 1-based sheet position, shape]. A row that cannot be read is
// that ROW's item and the walk goes on past it, as csv:rows' is.
const host_pull_xlsx_rows = 'xlsx:rows'

// host_pull_errs_are_items — whether an err item of this host pull source is
// one item among others rather than its last (§9.2). csv:rows' malformed or
// short record is that ROW's item and the walk goes on past it (csv.md §3.1,
// cx-core-code#95), as it did when csv:rows was an unfold of row pairs.
fn host_pull_errs_are_items(it &cx.IteratorNode) bool {
	if it.source_args.len == 0 {
		return false
	}
	name := scalar_text_of(it.source_args[0])
	return name == host_pull_csv_rows || name == host_pull_xlsx_rows
}

// host_pull_str_windows names strings:windows' pull hook (cx-private#1836).
const host_pull_str_windows = 'strings:windows'

// host_pull_str_chunks names strings:chunks' pull hook (cx-private#1836).
const host_pull_str_chunks = 'strings:chunks'

// HostPullHook is a host pull source's reader: the next item, none at the end.
type HostPullHook = fn (mut it cx.IteratorNode) ?cx.Node

// g_host_pull_xlsx is xlsx:rows' pull hook in the link kit, set by the xlsx
// slot's installer (code_slot_xlsx); nil when the slot is not linked, and then
// no xlsx:rows source exists to pull (cx-private#2008).
__global g_host_pull_xlsx = HostPullHook(unsafe { nil })

// g_host_pull_csv_schema is csv:rows-with-schema's pull hook in the link kit, set by the csv
// slot's installer (code_slot_csv); nil when the slot is not linked, and then no
// csv:rows-with-schema source exists to pull. Its fields' pattern tests are RE2, so RE2 links
// only with the slot (cx-private#2008).
__global g_host_pull_csv_schema = HostPullHook(unsafe { nil })

// host_pull_next answers the next item of an iter_host_pull source
// (cx-core-data#66): source_args is [hook name, state…], and the hook named
// reads one item — none at the source's end. Env-free (a live read needs no
// closure), so the pull core and the env-less pull_iterator_to_end share it.
// A name no hook answers is CXER0100, never a silent empty.
fn host_pull_next(mut it cx.IteratorNode) ?cx.Node {
	name := if it.source_args.len > 0 { scalar_text_of(it.source_args[0]) } else { '' }
	if name == host_pull_io_line && it.source_args.len > 2 {
		return io_line_pull(it.source_args[1], it.source_args[2])
	}
	if name == host_pull_csv_rows && it.source_args.len > 3 {
		return csv_rows_pull(mut it)
	}
	if (name == host_pull_csv_schema_rows || name == host_pull_csv_typed_rows) && it.source_args.len > 3 {
		$if cx_kit ? {
			if !isnil(g_host_pull_csv_schema) {
				return g_host_pull_csv_schema(mut it)
			}
		} $else {
			return csv_schema_rows_pull(mut it)
		}
	}
	if name == host_pull_xlsx_rows && it.source_args.len > 3 {
		$if cx_kit ? {
			if !isnil(g_host_pull_xlsx) {
				return g_host_pull_xlsx(mut it)
			}
		} $else {
			return xlsx_rows_pull(mut it)
		}
	}
	if name == host_pull_str_chunks && it.source_args.len > 2 {
		// strings:chunks over an ASCII string: the next piece starts at
		// cursor * k; the last is shorter; the cursor is the iterator's own
		// (consumed), as windows' is.
		s := scalar_text_of(it.source_args[1])
		k := int(it.source_args[2].scalar_value().int_value())
		idx := int(it.consumed) * k
		if k < 1 || idx < 0 || idx >= s.len {
			return none
		}
		end := if idx + k < s.len { idx + k } else { s.len }
		it.consumed++
		return cx.mk_string(s[idx..end])
	}
	if name == host_pull_str_windows && it.source_args.len > 2 {
		// strings:windows over an ASCII string: the next window is the one
		// at the source cursor (`consumed`: windows pulled so far), read off
		// the string — nothing of the source is held but the string. The
		// cursor is the iterator's own, NOT memo's length: a counting
		// consumer ($count's host-pull fast path) pulls without memoizing,
		// and a memo-derived index stood still there — the first window
		// forever (strings-136 hung under `make check`).
		s := scalar_text_of(it.source_args[1])
		k := int(it.source_args[2].scalar_value().int_value())
		idx := int(it.consumed)
		if k < 1 || idx < 0 || idx + k > s.len {
			return none
		}
		it.consumed++
		if k == 1 {
			// a one-letter window is the shared string of its byte, as split ''
			// gives letters (cx-core-code#177: a fresh copy per window, 125
			// million at k-nucleotide's official size)
			return cx.mk_string(ascii_one_strs[s[idx]])
		}
		// a longer window is a view of the string's own k bytes, not a copy
		// (cx-examples#249: k-nucleotide's five reports of k = 2..18 made
		// 125 million k-byte copies each, all garbage): the view keeps the
		// string's block alive while it is held, and no eager free takes it (a
		// string is dropped early only when built by a concat or an
		// interpolation; str_windows_alloc_test.v, str_windows_view_test.v)
		return cx.mk_string(unsafe { s.substr_unsafe(idx, idx + k) })
	}
	return mk_err('cx-err:CXER0100', 'host pull source "${name}" has no registered pull hook')
}

// ── a comparison's force of a lazy sequence (cx-core-code#403 S2, #404) ──
//
// `=`, `<`, `$min` / `$max`, `$sort` and `[order-by]` read a lazy sequence as
// the Sequence it denotes. Two rules bound what such a read may do:
//   * it pulls nothing from a source that may be unbounded or that can be read
//     once only (a single-use reader anywhere in the chain) — those keep
//     identity / the base path, and a single-use reader keeps its rows;
//   * a force that fails is never data: it is reported as the force's own err
//     node (the one `$count` raises), never compared as a one-member memo.

// iter_chain_single_use reports whether any iterator in n's source chain is a
// single-use reader.
fn iter_chain_single_use(n cx.Node) bool {
	if !n.is_iterator_node() {
		return false
	}
	it := n.iterator_node()
	if it.single_use {
		return true
	}
	for s in it.source_args {
		if iter_chain_single_use(s) {
			return true
		}
	}
	return false
}

// IterForced — a comparison's force: the members, or the err node that ended it.
struct IterForced {
	items  []cx.Node
	err    cx.Node
	failed bool
}

// iter_forced_err answers the err node a force of n ended in: an err-terminal
// iterator's err, or the CXER0105 a single-use reader answers on a second walk.
fn iter_forced_err(n cx.Node, items []cx.Node) ?cx.Node {
	it := n.iterator_node()
	if items.len == 1 && is_err_value(items[0]) && (it.err_terminal || it.single_use) {
		return items[0]
	}
	return none
}

// iter_seq_force forces a lazy sequence a comparison may read: none when it may
// be unbounded or reads a single-use source (nothing is pulled); otherwise its
// members, or `failed` with the force's own err node.
fn iter_seq_force(n cx.Node) ?IterForced {
	if !n.is_iterator_node() || !iter_statically_finite(n) || iter_chain_single_use(n) {
		return none
	}
	items := iterate(n)
	if e := iter_forced_err(n, items) {
		return IterForced{
			err:    e
			failed: true
		}
	}
	return IterForced{
		items: items
	}
}

// eq_iter_operand_err — `=` / `!=` / `$eq` (cx-core-code#404): before
// nodes_equal answers a bool, force each top-level lazy operand the comparison
// will read, left first, and answer the err node a failed force ended in. A
// lazy operand against a value is read as before (GAPS-1); two lazy operands
// are read only when iter_seq_force may read both. A single-use reader already
// walked answers its CXER0105 against anything. none = compare as data.
fn eq_iter_operand_err(a_in cx.Node, b_in cx.Node) ?cx.Node {
	a := meta_unwrap(a_in)
	b := meta_unwrap(b_in)
	a_it := a.is_iterator_node()
	b_it := b.is_iterator_node()
	if !a_it && !b_it {
		return none
	}
	for n in [a, b] {
		if n.is_iterator_node() {
			it := n.iterator_node()
			if it.single_use && it.exhausted {
				items := iterate(n)
				if e := iter_forced_err(n, items) {
					return e
				}
			}
		}
	}
	if a_it && b_it {
		if unsafe { voidptr(a.iterator_node()) == voidptr(b.iterator_node()) } {
			return none
		}
		if !iter_statically_finite(a) || iter_chain_single_use(a) || !iter_statically_finite(b)
			|| iter_chain_single_use(b) {
			return none
		}
	}
	for n in [a, b] {
		// a fresh single-use reader against a value is walked once, by
		// nodes_equal, as before — a force here would use its one walk up
		if n.is_iterator_node() && !iter_chain_single_use(n) {
			items := iterate(n)
			if e := iter_forced_err(n, items) {
				return e
			}
		}
	}
	return none
}
