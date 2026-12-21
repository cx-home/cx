module store

import code { caps_set_all, did_key_from_seed, err_code_of, is_err_value, render_canonical, ring2_registry_seal }
import cx
import net
import net.http
import os
import testenv
import time

// store_graph_verbs_test.v — store.md §6.10 / graph.md §3.4 (cx-platform-store#41):
// match-store, join-store and reach-store answer exactly what match, join and
// reach answer over the store's documents in insertion order — with the
// triple index and without it, through appends and deletes — and the index
// visits only the documents holding a triple a hop can use.

fn testsuite_begin() {
	store_ring2_register()
	journal_ring2_register()
	audit_ring2_register()
	store_ft_ring2_register()
	live_ring2_register()
	store_ring2_register_env_main()
	live_ring2_register_env_main()
	ring2_registry_seal()
}

fn sg_open(url string, on bool) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if on {
		if e := store_triple_index_apply(h, 'true') {
			panic('triple-index: ${render_canonical(e)}')
		}
	}
	return h
}

fn sg_put(h cx.Node, text string) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or { panic('put: ${err}') }
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
	return sw_scalar(r)
}

fn sg_node(text string) cx.Node {
	doc := cx.parse(text) or { panic('parse ${text}: ${err}') }
	return doc.elements[0]
}

// the oracle: the in-memory verb over the store's documents, in order
fn sg_docs(h cx.Node) cx.Node {
	ms := store_for_guard(h) or { panic('no store') }
	return graph_store_all(ms) or { panic('docs: ${err}') }
}

fn sg_witness(h cx.Node) int {
	ms := store_for_guard(h) or { panic('no store') }
	if ms.triple_ix == unsafe { nil } {
		return -1
	}
	return ms.triple_ix.last_candidates
}

const sg_names = ['ann', 'bo', 'cy', 'di', 'ed', 'flo', 'gus', 'hal', 'ivy', 'jo', 'kim', 'lu']

// document k: three triples, a few people knowing and liking things
fn sg_doc(k int) string {
	a := sg_names[k % sg_names.len]
	b := sg_names[(k * 5 + 1) % sg_names.len]
	c := sg_names[(k * 7 + 3) % sg_names.len]
	thing := ['tea', 'jazz', 'chess', 'rain'][k % 4]
	return '[g id=${k} [t s=${a} p=knows o=${b}] [t s=${b} p=likes o=${thing}] [note [t s=${c} p=knows o=${a}]] [t s=${a} p=owns]]'
}

const sg_patterns = ['[t]', '[t s=ann]', '[t p=likes]', '[t o=bo]', '[t s=ann p=knows]', '[t p=knows o=cy]',
	'[t s=bo o=jazz]', '[t s=ann p=knows o=bo]', '[t s=nobody]', '[t p=owns]']

const sg_joins = [['[t s=ann p=knows]', '[t p=likes]'], ['[t p=knows]', '[t p=knows]'],
	['[t s=cy]', '[t p=knows]', '[t p=likes]'], ['[t p=knows]', '[t p=knows]', '[t p=knows]'],
	['[t s=nobody]', '[t]']]

fn sg_check(ix cx.Node, plain cx.Node, what string) {
	docs := sg_docs(plain)
	for pt in sg_patterns {
		p := sg_node(pt)
		want := code.graph_match(docs, p) or { panic('match') }
		for h in [ix, plain] {
			got := graph_match_store([h, p]) or { panic('match-store') }
			assert render_canonical(got) == render_canonical(want), '${what} match ${pt}:\n  got  ${render_canonical(got)}\n  want ${render_canonical(want)}'
		}
	}
	for jl in sg_joins {
		ps := graph_seq_of(jl.map(sg_node(it)))
		want := code.graph_join(docs, ps) or { panic('join') }
		for h in [ix, plain] {
			got := graph_join_store([h, ps]) or { panic('join-store') }
			assert render_canonical(got) == render_canonical(want), '${what} join ${jl}:\n  got  ${render_canonical(got)}\n  want ${render_canonical(want)}'
		}
	}
	for from in ['ann', 'cy', 'nobody'] {
		for e in ['[t p=knows]', '[t]', '[t s=ann]'] {
			for mx in [1, 2, 4] {
				want := code.graph_reach(docs, cx.mk_string(from), sg_node(e), cx.mk_int(mx)) or { panic('reach') }
				for h in [ix, plain] {
					got := graph_reach_store([h, cx.mk_string(from), sg_node(e), cx.mk_int(mx)]) or {
						panic('reach-store')
					}
					assert render_canonical(got) == render_canonical(want), '${what} reach ${from} ${e} ${mx}:\n  got  ${render_canonical(got)}\n  want ${render_canonical(want)}'
				}
			}
		}
	}
}

fn test_graph_store_verbs_answer_the_in_memory_verbs_over_the_documents() {
	ix := sg_open('mem://sg-ix', true)
	plain := sg_open('mem://sg-plain', false)
	mut hashes := []string{}
	for k in 0 .. 60 {
		d := sg_doc(k)
		hashes << sg_put(ix, d)
		assert sg_put(plain, d) == hashes.last()
	}
	// a document with no triple is no candidate and changes nothing
	sg_put(ix, '[note "no triple here"]')
	sg_put(plain, '[note "no triple here"]')
	sg_check(ix, plain, 'after 61 puts')
	// appends fold in
	for k in 60 .. 90 {
		d := sg_doc(k)
		sg_put(ix, d)
		sg_put(plain, d)
	}
	sg_check(ix, plain, 'after the appends')
	// a delete rebuilds
	for h in [ix, plain] {
		r := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(hashes[3])]) or { panic('delete') }
		assert !is_err_value(r)
	}
	sg_check(ix, plain, 'after a delete')
}

fn test_the_triple_index_visits_only_candidate_documents() {
	ix := sg_open('mem://sg-witness', true)
	for k in 0 .. 200 {
		sg_put(ix, '[g [t s=n${k} p=next o=n${k + 1}] [t s=n${k} p=color o=${['red', 'blue'][k % 2]}]]')
	}
	// one subject: one document
	r := graph_match_store([ix, sg_node('[t s=n7]')]) or { panic('match') }
	assert render_canonical(r).count('[t ') == 2
	assert sg_witness(ix) == 1, 'one subject visits one document: ${sg_witness(ix)}'
	// a three-hop chain from n10 visits the four documents its hops use
	j := graph_join_store([ix, graph_seq_of([sg_node('[t s=n10 p=next]'), sg_node('[t p=next]'),
		sg_node('[t p=next]')])]) or { panic('join') }
	assert render_canonical(j).count('[chain') == 1
	assert sg_witness(ix) == 3, 'the chain visits n10, n11, n12: ${sg_witness(ix)}'
	// a traversal bounded at 5 hops visits five documents
	rr := graph_reach_store([ix, cx.mk_string('n0'), sg_node('[t p=next]'), cx.mk_int(5)]) or {
		panic('reach')
	}
	assert render_canonical(rr).count('[node') == 5
	assert sg_witness(ix) == 5, 'reach 5 visits five: ${sg_witness(ix)}'
	// p bound alone: every document holding a color triple (all of them)
	_ := graph_match_store([ix, sg_node('[t p=color o=red]')]) or { panic('match') }
	assert sg_witness(ix) == 100, 'p and o bound: the documents holding both: ${sg_witness(ix)}'
}

// a hop's next documents are the subjects' postings checked against the
// bound predicate's (store.md §6.10: candidates O(log n + hits)) — a join
// or traversal over a predicate every document holds reads the few postings
// of the subjects it reached, never the predicate's whole list
fn test_a_hop_reads_its_subjects_postings_not_the_bound_predicates_list() {
	ix := sg_open('mem://sg-probe', true)
	for k in 0 .. 400 {
		sg_put(ix, '[g [t s=n${k} p=next o=n${k + 1}] [t s=n${k} p=color o=${['red', 'blue'][k % 2]}]]')
	}
	ms := store_for_guard(ix) or { panic('no store') }
	j := graph_join_store([ix, graph_seq_of([sg_node('[t s=n10 p=next]'), sg_node('[t p=next]'),
		sg_node('[t p=next]')])]) or { panic('join') }
	assert render_canonical(j).count('[chain') == 1
	assert ms.triple_ix.last_probed > 0 && ms.triple_ix.last_probed <= 12, 'the last hop reads the n12 postings: ${ms.triple_ix.last_probed}'
	rr := graph_reach_store([ix, cx.mk_string('n0'), sg_node('[t p=next]'), cx.mk_int(5)]) or {
		panic('reach')
	}
	assert render_canonical(rr).count('[node') == 5
	assert ms.triple_ix.last_probed > 0 && ms.triple_ix.last_probed <= 12, 'a depth reads one subject posting: ${ms.triple_ix.last_probed}'
	// no posting for the bound predicate: nothing read past the subjects
	_ := graph_join_store([ix, graph_seq_of([sg_node('[t s=n10 p=next]'), sg_node('[t p=absent]')])]) or {
		panic('join')
	}
	assert ms.triple_ix.last_probed <= 1, 'an absent predicate: ${ms.triple_ix.last_probed}'
}

fn sg_none(r ?cx.Node) bool {
	if _ := r {
		return false
	}
	return true
}

fn test_graph_store_refusals() {
	h := sg_open('mem://sg-refuse', true)
	sg_put(h, '[g [t s=a p=r o=b]]')
	// a malformed pattern, an empty join, a bound below 1: none (the
	// dispatcher answers CXER0100 naming the slot), before any read
	assert sg_none(graph_match_store([h, sg_node('[x s=a]')]))
	assert sg_none(graph_match_store([h, sg_node('[t q=1]')]))
	assert sg_none(graph_join_store([h, graph_seq_of([]cx.Node{})]))
	assert sg_none(graph_reach_store([h, cx.mk_string('a'), sg_node('[t]'), cx.mk_int(0)]))
	// the triple-index option takes true or false only
	e := store_triple_index_apply(h, 'yes') or { panic('no refusal') }
	assert render_canonical(e).contains('CXER0108')
}

fn sg_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	port := l.addr() or { return 0 }.port() or { return 0 }
	l.close() or {}
	return port
}

// "on a cx-store:// handle" (store.md §6.10): the three verbs run on the
// daemon, against the mount's triple index, on the XSP store profile and the
// gRPC edge alike, and answer what the same verbs answer on a local store of
// the same documents
fn test_graph_store_verbs_on_cx_store_and_grpc_answer_as_local() {
	cxbin := testenv.cx_bin()
	if !os.exists(cxbin) {
		eprintln('graph wire: SKIP — no cx binary at ${cxbin}')
		return
	}
	cport := sg_free_port()
	gport := sg_free_port()
	xport := sg_free_port()
	assert cport != 0 && gport != 0 && xport != 0
	tmp := os.join_path(os.temp_dir(), 'cx-sgw-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir: ${err}') }
	sseed := []u8{len: 32, init: 0x36}
	sdid := did_key_from_seed(sseed) or { panic('sdid: ${err}') }
	os.setenv('CX_SGW_SEED', sseed.hex(), true)
	cseed := []u8{len: 32, init: 0x35}
	cdid := did_key_from_seed(cseed) or { panic('cdid: ${err}') }
	os.setenv('CX_SGW_CSEED', cseed.hex(), true)
	cfg := '[cxstore-service
  [bind addr="127.0.0.1:${cport}"]
  [grpc enabled=true addr="127.0.0.1:${gport}"]
  [stores [store name="main" url="file://${tmp}/store" triple-index=true]]
  [xsp enabled=true addr="127.0.0.1:${xport}"
    [identity did="${sdid}" seed-env="CX_SGW_SEED"]
    [policy mode=floor floor="guest"]]
  [workers query-pool=2]]'
	cfg_path := os.join_path(tmp, 'svc.cx')
	os.write_file(cfg_path, cfg) or { panic('cfg: ${err}') }
	mut proc := os.new_process('/bin/sh')
	proc.set_args(['-c',
		'exec "${cxbin}" store-serve --config "${cfg_path}" --exit-on-stdin-eof --allow-read --allow-write --allow-net=127.0.0.1:${cport} --allow-net=127.0.0.1:${gport} --allow-net=127.0.0.1:${xport} --allow-env >"${tmp}/daemon.log" 2>&1'])
	proc.set_redirect_stdio()
	proc.run()
	defer {
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	mut up := false
	for _ in 0 .. 150 {
		time.sleep(100 * time.millisecond)
		r0 := http.get('http://127.0.0.1:${cport}/cx-store/v1/ready') or { continue }
		if r0.status_code == 200 && r0.body.contains('[accepting true]') {
			up = true
			break
		}
	}
	assert up, 'the store daemon never came up: ${os.read_file(os.join_path(tmp, 'daemon.log')) or {
		''
	}}'
	caps_set_all()
	idopts := cx.mk_map([
		sw_kv('xsp-did', cx.mk_string(cdid)),
		sw_kv('xsp-seed-env', cx.mk_string('CX_SGW_CSEED')),
	])
	hx := store_stdlib_builtin_inner('store-open-opts', [cx.mk_string('cx-store+xsp://127.0.0.1:${xport}/'),
		idopts]) or { panic('xsp open: ${err}') }
	assert !is_err_value(hx), 'xsp open: ${render_canonical(hx)}'
	hg := store_stdlib_builtin_inner('store-open-opts', [cx.mk_string('cx-store+grpc://127.0.0.1:${gport}/main/'),
		idopts]) or { panic('grpc open: ${err}') }
	assert !is_err_value(hg), 'grpc open: ${render_canonical(hg)}'
	local := sg_open('mem://sgw-local', true)
	for k in 0 .. 40 {
		d := sg_doc(k)
		assert sg_put(hx, d) == sg_put(local, d)
	}
	for pt in sg_patterns {
		p := sg_node(pt)
		want := graph_match_store([local, p]) or { panic('match') }
		for h in [hx, hg] {
			got := graph_match_store([h, p]) or { panic('remote match') }
			assert render_canonical(got) == render_canonical(want), 'match ${pt} on ${render_canonical(h)}:\n  got  ${render_canonical(got)}\n  want ${render_canonical(want)}'
		}
	}
	for jl in sg_joins {
		ps := graph_seq_of(jl.map(sg_node(it)))
		want := graph_join_store([local, ps]) or { panic('join') }
		for h in [hx, hg] {
			got := graph_join_store([h, ps]) or { panic('remote join') }
			assert render_canonical(got) == render_canonical(want), 'join ${jl}: ${render_canonical(got)}'
		}
	}
	for mx in [1, 3] {
		want := graph_reach_store([local, cx.mk_string('ann'), sg_node('[t p=knows]'), cx.mk_int(mx)]) or {
			panic('reach')
		}
		for h in [hx, hg] {
			got := graph_reach_store([h, cx.mk_string('ann'), sg_node('[t p=knows]'), cx.mk_int(mx)]) or {
				panic('remote reach')
			}
			assert render_canonical(got) == render_canonical(want), 'reach ${mx}: ${render_canonical(got)}'
		}
	}
	// a malformed pattern is refused before the wire, as locally
	for h in [hx, hg] {
		assert sg_none(graph_match_store([h, sg_node('[x s=a]')]))
	}
	// the daemon's own refusal comes back as its CXER0100 value
	bad := cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: [sg_node('[x s=a]')]
	})
	ans := store_graph_wire_answer(local, *sg_node('[graph verb=match [args::bytes 0x${sxj_image(bad)}]]').element())
	assert err_code_of(ans) == 'cx-err:CXER0100', render_canonical(ans)
}

// a byte-source remote (no daemon) refuses by name, never a silent empty
fn test_graph_store_verbs_on_a_byte_source_remote_refuse() {
	rb := &RemoteBackend{
		scheme: 's3'
	}
	r := store_remote_graph(rb, 'match', [sg_node('[t]')])
	assert err_code_of(r) == 'cx-err:CXER5012', render_canonical(r)
}

fn sg_decoded(h cx.Node) int {
	ms := store_for_guard(h) or { panic('no store') }
	return if ms.triple_ix == unsafe { nil } { -1 } else { ms.triple_ix.last_decoded }
}

// store.md §6.10, match-store without decoding: a candidate whose triples are
// all plain (`t`, no items, exactly s, p and o as untyped strings, in any
// order) answers from the index; one holding a typed position, a fourth
// attribute or a triple with items is read. The rows are the in-memory
// match's either way, before and after a delete rebuilds the index.
fn test_match_store_answers_plain_triples_from_the_index() {
	ix := sg_open('mem://sg-pix', true)
	plain := sg_open('mem://sg-pplain', false)
	docs := [
		'[g id=1 [t s=a p=k o=b] [t o=c s=a p=k]]', // plain, two orders
		'[g id=2 [x [t p=k s=b o=a]] [t s=a p=owns]]', // plain, nested; a t with no o is no triple
		'[g id=3 [t s=a p=k o=5]]', // read: a number
		'[g id=4 [t s=a p=k o=b w=1]]', // read: a fourth attribute
		'[g id=5 [t s=a p=k o=b [t s=b p=k o=c]]]', // read: a triple with items
		'[g id=6 [t s="a" p=k o="b b"]]', // plain, quoted
		'[g id=7 [t s=a p=k o=b]]', // plain
	]
	mut hashes := []string{}
	for d in docs {
		hashes << sg_put(ix, d)
		sg_put(plain, d)
	}
	// (pattern, documents read)
	cases := [['[t]', '3'], ['[t s=a]', '3'], ['[t p=k]', '3'], ['[t o=b]', '2'], ['[t s=a p=k o=b]', '2'],
		['[t o=5]', '1'], ['[t s=b]', '1'], ['[t o="b b"]', '0'], ['[t s=zz]', '0']]
	for c in cases {
		p := sg_node(c[0])
		want := code.graph_match(sg_docs(plain), p) or { panic('match') }
		got := graph_match_store([ix, p]) or { panic('match-store') }
		assert render_canonical(got) == render_canonical(want), 'match ${c[0]}:\n  got  ${render_canonical(got)}\n  want ${render_canonical(want)}'
		assert sg_decoded(ix) == c[1].int(), 'match ${c[0]} reads ${c[1]} documents: ${sg_decoded(ix)}'
	}
	// a delete rebuilds the projection
	for h in [ix, plain] {
		r := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(hashes[2])]) or { panic('delete') }
		assert !is_err_value(r)
	}
	for c in cases {
		p := sg_node(c[0])
		want := code.graph_match(sg_docs(plain), p) or { panic('match') }
		got := graph_match_store([ix, p]) or { panic('match-store') }
		assert render_canonical(got) == render_canonical(want), 'after a delete, match ${c[0]}'
	}
	assert sg_decoded(ix) == 0, '[t s=zz] reads nothing'
	got := graph_match_store([ix, sg_node('[t]')]) or { panic('match-store') }
	assert sg_decoded(ix) == 2, 'after the delete [t] reads the two documents left that are not plain: ${sg_decoded(ix)}'
	assert render_canonical(got) == render_canonical(code.graph_match(sg_docs(plain), sg_node('[t]')) or { panic('m') })
}

// store.md §6.10, the graph verbs without decoding: join-store and
// reach-store take a plain candidate's triples from the index — each hop's
// next subjects and the final rows — and read only a candidate holding a
// triple that is not plain. The rows are the in-memory verbs' either way.
fn test_join_and_reach_store_answer_plain_triples_from_the_index() {
	ix := sg_open('mem://sg-jix', true)
	for k in 0 .. 400 {
		sg_put(ix, '[g [t s=n${k} p=next o=n${k + 1}] [t o=${['red', 'blue'][k % 2]} s=n${k} p=color]]')
	}
	j := graph_join_store([ix, graph_seq_of([sg_node('[t s=n10 p=next]'), sg_node('[t]'),
		sg_node('[t p=next]')])]) or { panic('join') }
	assert render_canonical(j).count('[chain') == 1, render_canonical(j)
	assert sg_decoded(ix) == 0, 'a three-hop chain over plain documents reads none: ${sg_decoded(ix)}'
	rr := graph_reach_store([ix, cx.mk_string('n0'), sg_node('[t p=next]'), cx.mk_int(5)]) or {
		panic('reach')
	}
	assert render_canonical(rr).count('[node') == 5
	assert sg_decoded(ix) == 0, 'a traversal over plain documents reads none: ${sg_decoded(ix)}'
	// a mixed store: the rows are the in-memory verbs'; only the candidates
	// that are not plain (ids 3, 4 and 5) are read
	mx := sg_open('mem://sg-jmix', true)
	plain := sg_open('mem://sg-jplain', false)
	for d in ['[g id=1 [t s=a p=k o=b] [t o=c s=a p=k]]', '[g id=2 [x [t p=k s=b o=a]] [t s=a p=owns]]',
		'[g id=3 [t s=a p=k o=5]]', '[g id=4 [t s=a p=k o=b w=1]]', '[g id=5 [t s=a p=k o=b [t s=b p=k o=c]]]',
		'[g id=6 [t s="a" p=k o="b b"]]', '[g id=7 [t s=a p=k o=b]]'] {
		sg_put(mx, d)
		sg_put(plain, d)
	}
	docs := sg_docs(plain)
	// (join, documents read)
	joins := [[['[t s=a]', '[t p=k]'], ['3']], [['[t s=b p=k o=c]', '[t]'], ['1']], [['[t s=b p=k o=a]', '[t p=k]',
		'[t]'], ['3']], [['[t s=c]', '[t]'], ['0']]]
	for jc in joins {
		ps := graph_seq_of(jc[0].map(sg_node(it)))
		want := code.graph_join(docs, ps) or { panic('join') }
		got := graph_join_store([mx, ps]) or { panic('join-store') }
		assert render_canonical(got) == render_canonical(want), 'join ${jc[0]}:\n  got  ${render_canonical(got)}\n  want ${render_canonical(want)}'
		assert sg_decoded(mx) == jc[1][0].int(), 'join ${jc[0]} reads ${jc[1][0]} documents: ${sg_decoded(mx)}'
	}
	for from in ['a', 'b', 'c'] {
		for e in ['[t p=k]', '[t]'] {
			want := code.graph_reach(docs, cx.mk_string(from), sg_node(e), cx.mk_int(3)) or { panic('reach') }
			got := graph_reach_store([mx, cx.mk_string(from), sg_node(e), cx.mk_int(3)]) or {
				panic('reach-store')
			}
			assert render_canonical(got) == render_canonical(want), 'reach ${from} ${e}:\n  got  ${render_canonical(got)}\n  want ${render_canonical(want)}'
		}
	}
}
