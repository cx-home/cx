module store

// cx-platform-store#26: a put-docs batch's per-document pure work (the
// canonical text, its address and its parse — PutPrep, #17) is about a fifth
// of the call on the bulk-load shape (w26, 10,000 documents a call:
// cx_node_hash_doc alone 323 of put-docs' 1,687 writer samples on box-p). It
// depends only on each document, so a large batch prepares its documents on
// several workers. The answer is the one-worker answer, document by document
// and in order; a small batch stays on the caller's thread.
import code { caps_set_all, render_canonical }
import cx
import os
import runtime

fn pp26_doc(i int) cx.Node {
	d := cx.parse('[row id="${i}" [customer "customer-${i % 1000}"] [total "${i * 7 % 100000}.${i % 100}"] [status "paid"]]') or {
		panic(err)
	}
	return d.elements[0]
}

fn pp26_docs(n int) []cx.Node {
	mut out := []cx.Node{cap: n}
	for i in 0 .. n {
		out << pp26_doc(i)
	}
	return out
}

fn pp26_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_store_pp26_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	return root
}

fn test_the_worker_count_follows_the_batch_and_the_cores() {
	// a batch under the threshold stays on the caller's thread
	assert store_put_docs_prep_workers(0) == 1
	assert store_put_docs_prep_workers(1) == 1
	assert store_put_docs_prep_workers(store_put_docs_prep_par_min - 1) == 1
	// a bulk-load batch uses more than one worker wherever there is more than
	// one core, never more than the cap, never more than the cores
	w := store_put_docs_prep_workers(10000)
	if runtime.nr_cpus() > 1 {
		assert w > 1, 'a 10,000-document batch prepares on ${w} worker(s) with ${runtime.nr_cpus()} cores'
	}
	assert w <= store_put_docs_prep_par_cap
	assert w <= runtime.nr_cpus()
	// every worker gets at least the threshold's share
	for n in [store_put_docs_prep_par_min, 2 * store_put_docs_prep_par_min, 4097, 10000, 65536] {
		k := store_put_docs_prep_workers(n)
		assert k >= 1
		assert k == 1 || n / k >= store_put_docs_prep_par_min / 2, 'n=${n} k=${k}'
	}
}

fn test_a_large_batch_prepares_what_one_worker_prepares_in_order() {
	caps_set_all()
	root := pp26_root('eq')
	defer {
		os.rmdir_all(root) or {}
	}
	for url in ['mem://', 'file://${root}'] {
		h := store_stdlib_builtin('store-open', [cx.mk_string(url)]) or { panic('open ${url}') }
		ms, _, ok := store_get_open(h)
		assert ok
		n := 4099 // not a multiple of any worker count
		docs := pp26_docs(n)
		args := [h, store_seq(docs)]
		par := store_put_docs_preps(ms, args)
		assert par.len == n, '${url}: ${par.len} preps for ${n} documents'
		for i, d in docs {
			one := store_put_prep(ms, 'store-put-doc', [h, d])
			assert par[i].ok == one.ok, '${url}: doc ${i} ok'
			assert par[i].hash == one.hash, '${url}: doc ${i} address ${par[i].hash} != ${one.hash}'
			assert par[i].canonical == one.canonical, '${url}: doc ${i} text'
			assert par[i].parsed == one.parsed, '${url}: doc ${i} parsed'
		}
		// and the batch lands: every document reads back by its alias
		mut names := []cx.Node{cap: n}
		for i in 0 .. n {
			names << cx.mk_string('orders/${i}')
		}
		r := store_stdlib_builtin('store-put-docs', [h, store_seq(docs),
			cx.mk_map([sw_kv('aliases', store_seq(names))])]) or { panic('put-docs') }
		assert r.element().items.len == n, '${url}: ${r}'
		for i in [0, 1, 2047, 2048, n - 1] {
			assert r.element().items[i].string_value() == par[i].hash, '${url}: doc ${i} key'
			k := store_stdlib_builtin('store-get-alias', [h, cx.mk_string('orders/${i}')]) or {
				panic('alias ${i}')
			}
			assert k.string_value() == par[i].hash, '${url}: alias ${i} -> ${k}'
			got := store_stdlib_builtin('store-get-doc', [h, k]) or { panic('get ${i}') }
			assert render_canonical(got) == render_canonical(docs[i]), '${url}: doc ${i} read back'
		}
		store_stdlib_builtin('store-close', [h]) or {}
	}
}
