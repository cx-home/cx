module store

// cx-platform-store#26: staging a put-docs batch asked the cold stack three
// things a row on the caller's thread, under the op-lock — is the document's
// address there, what is the alias's cold target, what is the alias stream's
// sealed head — and each walked the stack's levels for a key no level holds
// (759 of put-docs' 4,194 calling-thread samples, w26 2M on box-2, store
// 691c668). A large batch now reads those answers on workers before it
// stages (store_put_docs_cold_read; the stack is fixed while the batch holds
// the op-lock). The answers are the caller-thread answers: a batch that
// re-puts documents the cold tier holds adds none of them, an alias the cold
// tier names moves with its previous target kept for the undo, and each alias
// stream's next position follows its cold head — the same store, document by
// document, as the same batch read on the caller's thread.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

const cr26_old = 1500
const cr26_batch = 2048

fn cr26_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_store_cr26_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	return root
}

fn cr26_doc(i int) cx.Node {
	d := cx.parse('[row id="${i}" [customer "customer-${i % 997}"] [total "${i * 7 % 100000}.${i % 100}"] [status "paid"]]') or {
		panic(err)
	}
	return d.elements[0]
}

fn cr26_put(h cx.Node, docs []cx.Node, names []string) []string {
	r := store_stdlib_builtin_inner('store-put-docs', [h, store_seq(docs),
		cx.mk_map([sw_kv('aliases', store_seq(names.map(store_str(it))))])]) or {
		panic('put-docs')
	}
	assert !is_err_value(r), render_canonical(r)
	return store_seq_items(r).map(store_arg_str(it) or { '' })
}

fn cr26_alias(h cx.Node, name string) string {
	r := store_stdlib_builtin_inner('store-get-alias', [h, store_str(name)]) or { panic('alias') }
	assert !is_err_value(r), '${name}: ${render_canonical(r)}'
	return store_arg_str(r) or { '' }
}

// cr26_store — a file:// store whose first 1,500 documents and aliases are in
// its cold tier; then the batch: 1,024 of those documents again under new
// aliases, and 1,024 new documents taking over 1,024 of the cold aliases
struct Cr26Out {
	hashes []string
	roots  int
	alias  map[string]string
	heads  map[string]i64
	undo   []string // the batch's alias undo entries, as name=prev
	par    bool     // the batch's cold reads ran on workers
	grows  u64      // the worker ranges that found a joined list full
}

fn cr26_store(tag string, serial bool) Cr26Out {
	root := cr26_root(tag)
	defer {
		os.rmdir_all(root) or {}
	}
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	assert !is_err_value(h), render_canonical(h)
	id := store_handle_of(h) or { panic('handle') }
	mut ms := store_lookup(id) or { panic('store') }
	ms.refs_floor = 4
	mut old := []cx.Node{}
	mut old_names := []string{}
	for i in 0 .. cr26_old {
		old << cr26_doc(i)
		old_names << 'orders/${i}'
	}
	old_hashes := cr26_put(h, old, old_names)
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	assert ms.cold != unsafe { nil }, 'the refs checkpoint made a cold tier'
	assert ms.obj_roots.len == 0, 'every root is cold: ${ms.obj_roots.len} hot'
	assert ms.aliases.len == 0, 'every alias is cold: ${ms.aliases.len} hot'
	if serial {
		// a stack that keeps read counts is read on the caller's thread
		mut st := ms.cold
		st.stats = &ColdStats{}
	}
	mut docs := []cx.Node{cap: cr26_batch}
	mut names := []string{cap: cr26_batch}
	for i in 0 .. cr26_batch / 2 {
		docs << cr26_doc(i) // in the cold tier already
		names << 'moved/${i}'
	}
	for i in 0 .. cr26_batch / 2 {
		docs << cr26_doc(100000 + i) // new
		names << 'orders/${i}' // a cold alias, moving
	}
	c0 := store_put_docs_cold_reads
	j0 := store_put_docs_join_grows
	hashes := cr26_put(h, docs, names)
	par := store_put_docs_cold_reads > c0
	grows := store_put_docs_join_grows - j0
	for i in 0 .. cr26_batch / 2 {
		assert hashes[i] == old_hashes[i], 'doc ${i} re-put: ${hashes[i]} != ${old_hashes[i]}'
	}
	mut alias := map[string]string{}
	mut heads := map[string]i64{}
	for i in [0, 1, 511, 1023] {
		for n in ['orders/${i}', 'moved/${i}'] {
			alias[n] = cr26_alias(h, n)
			heads[n] = store_adv_head(ms, store_feed_stream_key('aliases', n))
		}
	}
	for n in ['orders/1024', 'orders/1499'] {
		alias[n] = cr26_alias(h, n)
		heads[n] = store_adv_head(ms, store_feed_stream_key('aliases', n))
	}
	out := Cr26Out{
		hashes: hashes
		roots:  store_root_count(ms)
		alias:  alias
		heads:  heads
		par:    par
		grows:  grows
	}
	store_stdlib_builtin('store-close', [h]) or {}
	return out
}

fn test_a_large_batch_reads_the_cold_tier_on_workers_and_answers_as_the_caller_does_26() {
	caps_set_all()
	par := cr26_store('par', false)
	one := cr26_store('one', true)
	// the stack with a meter is read on the caller's thread; the other on
	// workers wherever there is more than one worker for the batch
	assert !one.par, 'a counted stack was read on workers'
	if store_put_docs_prep_workers(cr26_batch) > 1 {
		assert par.par, 'a ${cr26_batch}-document batch read the cold tier on the caller thread'
	}
	// cx-platform-store#26: the workers' ranges join into lists allocated at
	// the batch's size (its preps, its cold reads), never regrown
	assert par.grows == 0, 'a ${cr26_batch}-document batch regrew its joined lists ${par.grows} times'
	// the same store, document by document
	assert par.hashes == one.hashes
	assert par.roots == one.roots, 'roots ${par.roots} vs ${one.roots}'
	assert par.roots == cr26_old + cr26_batch / 2, 'a re-put cold document was added again: ${par.roots} roots'
	assert par.alias == one.alias
	assert par.heads == one.heads, 'stream heads ${par.heads} vs ${one.heads}'
	// a moved cold alias names the new document, a new alias the cold one,
	// an untouched cold alias still its own
	assert par.alias['orders/0'] == par.hashes[cr26_batch / 2]
	assert par.alias['moved/0'] == par.hashes[0]
	assert par.alias['orders/1499'] != ''
	// an alias stream's next position follows its head: a moved cold alias
	// one past its first, a new one at 1
	assert par.heads['orders/0'] == par.heads['orders/1499'] + 1, 'heads: ${par.heads}'
	assert par.heads['moved/0'] == 1, 'heads: ${par.heads}'
}

fn test_a_small_batch_reads_on_the_caller_thread_26() {
	caps_set_all()
	root := cr26_root('small')
	defer {
		os.rmdir_all(root) or {}
	}
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	c0 := store_put_docs_cold_reads
	cr26_put(h, [cr26_doc(1), cr26_doc(2)], ['a/1', 'a/2'])
	assert store_put_docs_cold_reads == c0, 'a two-document batch spawned cold readers'
	store_stdlib_builtin('store-close', [h]) or {}
}
