module code

import cx

// select_path_once_test.v — https://github.com/cx-home/cx-core-code/issues/389
// (cx-platform-store#161: journal:query over 12,000 entries allocated 415 MB for
// a 4.2 MB answer, 343 MB of it — 28.5 KB an entry — in select_path_on_node).
// The journal asks ONE path of every entry and reads only the match count, but
// select_path_on_node parsed the path text again, built a fresh sandbox env and
// rendered the whole match set at every call.
//
// The doors this test reads:
//   - select_path_query(path) parses and checks the path ONCE and holds one env;
//     its count(doc) evaluates against a doc and counts the matches, rendering
//     nothing (the journal's per-entry call);
//   - select_path_count_on_node(doc, path) is the one-shot count door: the path
//     text is parsed once a process (a cache keyed by the text), not once a call;
//   - select_path_on_node keeps its answer (rendering + count) and reads the
//     same cache.
// The bound: the count of 12,000 calls costs a few hundred bytes a call (the
// node-set wrapper the evaluator builds), flat in N — never the 28.5 KB a call
// of a parse + an env + a render.

// spo_docs are small journal-entry-shaped docs: half carry the promo the path
// asks for, so a count is 1 or 0.
fn spo_docs() []cx.Node {
	mut out := []cx.Node{}
	for i in 0 .. 16 {
		src := if i % 2 == 0 {
			'[entry seq=${i} actor=u${i} [event [do kind=put key=k${i}] [promo valid-from=2026-12-0${i % 9 + 1}]]]'
		} else {
			'[entry seq=${i} actor=u${i} [event [do kind=del key=k${i}]]]'
		}
		out << parse_input_doc(src) or { panic('doc ${i}: ${err.msg()}') }
	}
	return out
}

// spo_path empties the path cache first, so no earlier row's entry answers it.
fn spo_path() string {
	select_path_cache_clear()
	return '\$doc/event/promo'
}

fn test_a_query_counts_each_doc_as_select_path_on_node_does() {
	docs := spo_docs()
	path := spo_path()
	mut q := select_path_query(path) or { panic(err.msg()) }
	for i, d in docs {
		want := select_path_on_node(d, path) or { panic(err.msg()) }
		got := q.count(d) or { panic(err.msg()) }
		one := select_path_count_on_node(d, path) or { panic(err.msg()) }
		assert got == want.count, 'doc ${i}: query count ${got}, select_path_on_node ${want.count}'
		assert one == want.count, 'doc ${i}: count door ${one}, select_path_on_node ${want.count}'
		assert got == (if i % 2 == 0 { 1 } else { 0 }), 'doc ${i}: count ${got}'
	}
	// a multi-match path counts every match
	mut q2 := select_path_query('\$doc//*') or { panic(err.msg()) }
	all := select_path_on_node(docs[0], '\$doc//*') or { panic(err.msg()) }
	assert all.count > 1
	assert (q2.count(docs[0]) or { panic(err.msg()) }) == all.count
}

fn test_the_path_text_is_parsed_once_for_12000_calls() {
	docs := spo_docs()
	path := spo_path()
	p0 := select_path_parses()
	mut n := 0
	for i in 0 .. 12_000 {
		n += select_path_count_on_node(docs[i % docs.len], path) or { panic(err.msg()) }
	}
	parses := select_path_parses() - p0
	assert n == 6_000, 'matched ${n} of 12,000 (every other doc carries the promo)'
	assert parses == 1, 'the same path text was parsed ${parses} times for 12,000 calls'
	// select_path_on_node reads the same cache
	p1 := select_path_parses()
	for i in 0 .. 100 {
		select_path_on_node(docs[i % docs.len], path) or { panic(err.msg()) }
	}
	assert select_path_parses() == p1, 'select_path_on_node parsed a cached path again'
}

// spo_bytes is the thread's allocation over n counts of one path: through one
// query (`query`), through the count door (`door`), or through
// select_path_on_node (`node`, the door journal:query used).
fn spo_bytes(how string, n int) u64 {
	docs := spo_docs()
	path := spo_path()
	mut q := select_path_query(path) or { panic(err.msg()) }
	// one warm call each, outside the meter (the cache's own entry, first-use tables)
	q.count(docs[0]) or { panic(err.msg()) }
	select_path_count_on_node(docs[0], path) or { panic(err.msg()) }
	select_path_on_node(docs[0], path) or { panic(err.msg()) }
	mut m := 0
	a0 := gc_thread_allocated()
	for i in 0 .. n {
		d := docs[i % docs.len]
		m += match how {
			'query' { q.count(d) or { panic(err.msg()) } }
			'door' { select_path_count_on_node(d, path) or { panic(err.msg()) } }
			else { (select_path_on_node(d, path) or { panic(err.msg()) }).count }
		}
	}
	a := gc_thread_allocated() - a0
	assert m == n / 2
	return a
}

fn test_12000_counts_allocate_a_bounded_amount_a_call_flat_in_n() {
	caps_set_all()
	effects_trace_disable()
	node_small := spo_bytes('node', 2_000)
	node_big := spo_bytes('node', 12_000)
	door_small := spo_bytes('door', 2_000)
	door_big := spo_bytes('door', 12_000)
	q_small := spo_bytes('query', 2_000)
	q_big := spo_bytes('query', 12_000)
	println('select_path_on_node: ${node_big / 12_000} B a call (2,000: ${node_small / 2_000})')
	println('select_path_count_on_node: ${door_big / 12_000} B a call (2,000: ${door_small / 2_000})')
	println('select_path_query count: ${q_big / 12_000} B a call (2,000: ${q_small / 2_000})')
	// flat in N: 10,000 more calls cost what 10,000 calls cost, no growth
	q_extra := if q_big > q_small { (q_big - q_small) / 10_000 } else { u64(0) }
	door_extra := if door_big > door_small { (door_big - door_small) / 10_000 } else { u64(0) }
	assert q_extra <= 1_024, 'a query count allocates ${q_extra} B a call (bound 1,024; select_path_on_node ${node_big / 12_000})'
	assert door_extra <= 2_048, 'the count door allocates ${door_extra} B a call (bound 2,048; select_path_on_node ${node_big / 12_000})'
	assert q_big / 12_000 <= 1_024
	assert door_big / 12_000 <= 2_048
}

fn test_a_text_that_is_not_a_path_is_refused_by_every_door() {
	docs := spo_docs()
	for bad in ['[+ 1 2]', '', '42'] {
		if _ := select_path_query(bad) {
			assert false, 'select_path_query accepted ${bad}'
		}
		if _ := select_path_count_on_node(docs[0], bad) {
			assert false, 'select_path_count_on_node accepted ${bad}'
		}
		if _ := select_path_on_node(docs[0], bad) {
			assert false, 'select_path_on_node accepted ${bad}'
		}
	}
}
