module store

// cx-platform-store#151 (design issuecomment-7517545585, change 2, red/green
// (1) read half + (2); piece P4): the run lane's readers.
//
// (1) A frame -> the classic entry and payload. For appends made the classic
//     way, the nine entry values and the payload's canonical bytes read back
//     from the store form a JrunFrame; the reader's rebuild of it must give
//     the stored entry text byte for byte, the stored chain hash (recomputed),
//     and the payload node a classic hydrate attaches. This is what every
//     laned read is made of, so it is pinned before any frame is written.
// (2) The differential test. The same appends into a CLASSIC journal and a
//     LANED one (g_jrn_run_lane) answer identically for read, slice, since,
//     query, source, head, head-fresh, verify, verify-slice, fold, snapshot,
//     temporal-slice, seq-at — on mem:// and on file://, and again on
//     file:// after a close and reopen (the run directory rebuilt from the
//     log replay). The laned arm must hold runs: until the lane writes them
//     (P3's call site in jrn_append_as) this test is RED on that assertion.
// (2b) A laned commit writes no head document or alias: the head is read from
//     the run directory by the same handle, a second one, and across handles.
// (3) cx-platform-store#161's row: journal:query over 12,000 laned entries,
//     its allocation read and printed; (3b) laned resolve + hydrate <= 3 KB an
//     entry and <= a classic read (ADDENDUM 3 (c)).
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import time

const jrr_tenant = 'tenant-151'
const jrr_fold_src = '[?def jrr-sum (\$acc \$e) [+ \$acc \$e//amount]]'

fn jrr_str(s string) cx.Node {
	return cx.mk_string(s)
}

fn jrr_event(i int) cx.Node {
	src := if i % 5 == 3 {
		'[note text="n-${i} with spaces & <marks>" [amount ${i}]]'
	} else {
		'[delta op=:create identity="r-${i}" [record [id "r-${i}"] [qty ${i * 7}]] [amount ${i}]]'
	}
	return (cx.parse(src) or { panic('parse ${src}') }).elements[0]
}

fn jrr_open(url string) cx.Node {
	j := journal_stdlib_builtin('journal-open', [jrr_str(url), jrr_str(jrr_tenant)]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

// jrr_attach — a second journal handle on the store j's journal stands on
fn jrr_attach(j cx.Node) cx.Node {
	j2 := journal_stdlib_builtin('journal-attach', [jrn_store_handle(jrr_journal(j).store_id),
		jrr_str(jrr_tenant)]) or { panic('attach') }
	assert !is_err_value(j2), 'attach: ${render_canonical(j2)}'
	return j2
}

fn jrr_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{
		name: 'x'
	}) }
}

// jrr_fill — n appends: the default stream and stream `orders` interleaved,
// three actors, and every fifth on the `none` durability
fn jrr_fill(j cx.Node, n int) {
	jrr_fill_from(j, 1, n)
}

// jrr_fill_from — appends i = from..to of the same sequence jrr_fill makes
fn jrr_fill_from(j cx.Node, from int, to int) {
	for i in from .. to + 1 {
		mut kv := [
			cx.mk_entry('actor', jrr_str('service:a${i % 3}')),
			cx.mk_entry('authority', jrr_str('binding:t')),
		]
		if i % 2 == 0 {
			kv << cx.mk_entry('stream', jrr_str('orders'))
		}
		if i % 5 != 0 {
			kv << cx.mk_entry('durability', jrr_str('none'))
		}
		r := journal_stdlib_builtin('journal-append', [j, jrr_event(i), cx.mk_map(kv)]) or {
			panic('append ${i}')
		}
		assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
	}
}

fn jrr_journal(j cx.Node) &Journal {
	id := jrn_handle_of(j) or { panic('handle') }
	return journal_lookup(id) or { panic('journal') }
}

// ── (1) a frame -> the classic entry and payload ───────────────────────────

fn jrr_frame_side(url string) {
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = true
	}
	j := jrr_open(url)
	jrr_fill(j, 24)
	jj := jrr_journal(j)
	mut checked := 0
	for stream in ['', 'orders'] {
		for seq in 1 .. 13 {
			text := jrn_store_entry_text(jj.store_id, jj.tenant, stream, seq) or {
				panic('${url} ${stream}#${seq}: no classic entry')
			}
			e := jrn_parse_entry(text) or { panic('${url} ${stream}#${seq}: parse') }
			addr := jrn_entry_attr(e, 'payload')
			payload := jrn_store_get_doc_text(jj.store_id, addr) or {
				panic('${url} ${stream}#${seq}: no payload doc ${addr}')
			}
			f := JrunFrame{
				seq:          seq
				tenant:       jj.tenant
				stream:       stream
				actor:        jrn_entry_attr(e, 'actor')
				authority:    jrn_entry_attr(e, 'authority')
				ts:           jrn_entry_attr(e, 'ts')
				prev_hash:    jrn_entry_attr(e, 'prev-hash')
				hash:         jrn_entry_attr(e, 'hash')
				payload_addr: addr
				payload:      payload
			}
			got := jrun_entry_text_of(&f)
			assert got == text, '${url} ${stream}#${seq}: the rebuilt entry text differs from the stored one:\n  stored  ${text}\n  rebuilt ${got}'
			rehash := jrn_chain_hash(jj.hash_algo, seq, jj.tenant, stream, f.actor, f.authority,
				f.ts, f.prev_hash, addr) or { panic('chain hash') }
			assert rehash == f.hash, '${url} ${stream}#${seq}: chain hash ${rehash} != ${f.hash}'
			paddr := cx.cx_text_hash(f.payload) or { panic('payload hash') }
			assert paddr == addr, '${url} ${stream}#${seq}: the payload bytes hash to ${paddr}, not ${addr}'
			// the lane's rule: the sha2-256 of the STRICT-canonical bytes is the address
			strict := cx.cx_text_canonical(f.payload) or { panic('strict canonical') }
			assert jrun_payload_addr(strict) == addr, '${url} ${stream}#${seq}: jrun_payload_addr(strict canonical) ${jrun_payload_addr(strict)} != ${addr}'
			assert jrun_payload_addr(strict) == jrn_run_payload_addr(strict), '${url} ${stream}#${seq}: P4 and P3 address rules differ'
			pn := jrun_payload_node_of(&f) or { panic('${url} ${stream}#${seq}: payload parse') }
			hyd := jrn_hydrate_entry(jj.store_id, cx.mk_element(e))
			ev := jrn_entry_event(*hyd.element())
			assert render_canonical(pn) == render_canonical(ev), '${url} ${stream}#${seq}: payload node ${render_canonical(pn)} != hydrated ${render_canonical(ev)}'
			// and the entry node, hydrated, is the classic read's node
			ln := jrn_hydrate_entry(jj.store_id, jrun_entry_node_of(&f))
			assert render_canonical(ln) == render_canonical(hyd), '${url} ${stream}#${seq}: hydrated node differs'
			checked++
		}
	}
	jrr_close(j)
	println('JRR-FRAME ${url}: ${checked} entries rebuilt byte-equal')
}

fn test_a_frame_rebuilds_the_classic_entry_and_payload_151() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrr_frame_151_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	jrr_frame_side('mem://jrr-frame-151')
	jrr_frame_side('file://${root}/a')
}

// ── (2) the differential test ──────────────────────────────────────────────

struct JrrCall {
	key  string
	verb string
	args []cx.Node
}

// jrr_answers — every reader's answer, rendered, keyed by verb
fn jrr_answers(j cx.Node, mut env code.MatchEnv) map[string]string {
	fv := code.mk_closure_sentinel('jrr-sum')
	zero := cx.mk_int(i64(0))
	o := jrr_str('orders')
	n := fn (i int) cx.Node {
		return cx.mk_int(i64(i))
	}
	calls := [
		JrrCall{'read 3', 'journal-read', [j, n(3)]},
		JrrCall{'read orders 4', 'journal-read', [j, n(4), o]},
		JrrCall{'slice 2..9', 'journal-slice', [j, n(2), n(9)]},
		JrrCall{'slice orders 1..12', 'journal-slice', [j, n(1), n(12), o]},
		JrrCall{'since 7', 'journal-since', [j, n(7)]},
		JrrCall{'since orders 5', 'journal-since', [j, n(5), o]},
		JrrCall{'query', 'journal-query', [j, jrr_str('/event/delta/record/id')]},
		JrrCall{'query attrs', 'journal-query', [j, jrr_str('/@actor')]},
		JrrCall{'source', 'journal-source', [j]},
		JrrCall{'source orders', 'journal-source', [j, o]},
		JrrCall{'head', 'journal-head', [j]},
		JrrCall{'head orders', 'journal-head', [j, o]},
		JrrCall{'head-fresh orders', 'journal-head-fresh', [j, o]},
		JrrCall{'verify', 'journal-verify', [j]},
		JrrCall{'verify-slice 2..10', 'journal-verify-slice', [j, n(2), n(10)]},
		JrrCall{'seq-at', 'journal-seq-at', [j, jrr_str('1970-01-01T00:00:05Z')]},
		JrrCall{'streams', 'journal-streams', [j]},
	]
	mut out := map[string]string{}
	for c in calls {
		r := journal_stdlib_builtin(c.verb, c.args) or { cx.mk_string('<none>') }
		out[c.key] = render_canonical(r)
	}
	f := journal_stdlib_builtin_env('journal-fold', [j, fv, zero], mut env) or {
		cx.mk_string('<none>')
	}
	out['fold'] = render_canonical(f)
	fo := journal_stdlib_builtin_env('journal-fold', [j, fv, zero, o], mut env) or {
		cx.mk_string('<none>')
	}
	out['fold orders'] = render_canonical(fo)
	sopts := cx.mk_map([cx.mk_entry('signing-key', jrr_str([]u8{len: 32, init: 0x05}.hex()))])
	sn := journal_stdlib_builtin_env('journal-snapshot', [j, fv, zero, sopts], mut env) or {
		cx.mk_string('<none>')
	}
	out['snapshot'] = render_canonical(sn)
	sv := journal_stdlib_builtin('journal-snapshot-verify', [j, sn]) or { cx.mk_string('<none>') }
	out['snapshot-verify'] = render_canonical(sv)
	so := cx.mk_map([cx.mk_entry('signing-key', jrr_str([]u8{len: 32, init: 0x05}.hex())),
		cx.mk_entry('stream', o)])
	sno := journal_stdlib_builtin_env('journal-snapshot', [j, fv, zero, so], mut env) or {
		cx.mk_string('<none>')
	}
	out['snapshot orders'] = render_canonical(sno)
	ff := journal_stdlib_builtin_env('journal-fold-from', [j, sno, fv], mut env) or {
		cx.mk_string('<none>')
	}
	out['fold-from'] = render_canonical(ff)
	fs := journal_stdlib_builtin_env('journal-fold-slice', [j, fv, zero, n(3), n(11)], mut env) or {
		cx.mk_string('<none>')
	}
	out['fold-slice 3..11'] = render_canonical(fs)
	rp := journal_stdlib_builtin_env('journal-replay', [j, fv, zero], mut env) or {
		cx.mk_string('<none>')
	}
	out['replay'] = render_canonical(rp)
	co := journal_stdlib_builtin_env('journal-coherence', [j], mut env) or { cx.mk_string('<none>') }
	out['coherence'] = render_canonical(co)
	src := journal_stdlib_builtin('journal-source', [j]) or { cx.mk_string('<none>') }
	ts := journal_stdlib_builtin('journal-temporal-slice', [src,
		cx.mk_map([cx.mk_entry('at-seq', cx.mk_int(i64(6)))])]) or { cx.mk_string('<none>') }
	out['temporal-slice at-seq 6'] = render_canonical(ts)
	return out
}

fn jrr_compare(classic map[string]string, laned map[string]string, what string) {
	for k, v in classic {
		assert !v.starts_with('[err') && v != "'<none>'" && v != '<none>', '${what}: ${k} answered no value on the classic side, so equality would prove nothing: ${v}'
		assert k in laned, '${what}: the laned journal gave no answer for ${k}'
		assert laned[k] == v, '${what}: ${k} differs\n  classic ${v}\n  laned   ${laned[k]}'
	}
	assert classic['verify'].contains("valid=true"), '${what}: verify ${classic['verify']}'
	assert !classic['source'].contains('err'), '${what}: source ${classic['source']}'
}

fn jrr_laned_holds_runs(j cx.Node, what string) {
	jj := jrr_journal(j)
	assert jrr_has_runs(jj.store_id, jj.tenant, ''), '${what}: the laned journal holds no run for its default stream (the lane is not writing: P3 call site)'
	assert jrr_has_runs(jj.store_id, jj.tenant, 'orders'), '${what}: the laned journal holds no run for stream orders'
}

fn test_laned_and_classic_journals_answer_every_reader_identically_151() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrr_diff_151_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
		g_jrn_run_lane = true
	}
	mut env := code.new_env()
	prog := cx.parse_program(jrr_fold_src) or { panic('parse: ${err}') }
	code.eval(prog.body, mut env) or { panic('reg: ${err}') }
	for kind in ['mem', 'file'] {
		cu := if kind == 'mem' { 'mem://jrr-diff-classic-151' } else { 'file://${root}/classic' }
		lu := if kind == 'mem' { 'mem://jrr-diff-laned-151' } else { 'file://${root}/laned' }
		g_jrn_run_lane = false
		jc := jrr_open(cu)
		jrr_fill(jc, 40)
		g_jrn_run_lane = true
		jl := jrr_open(lu)
		jrr_fill(jl, 40)
		ca := jrr_answers(jc, mut env)
		la := jrr_answers(jl, mut env)
		jrr_compare(ca, la, kind)
		jrr_laned_holds_runs(jl, kind)
		println('JRR-DIFF ${kind}: ${ca.len} reader answers identical')
		if kind == 'file' {
			// reopen: the laned store's runs come back from the log replay
			jrr_close(jc)
			jrr_close(jl)
			jc2 := jrr_open(cu)
			jl2 := jrr_open(lu)
			ca2 := jrr_answers(jc2, mut env)
			la2 := jrr_answers(jl2, mut env)
			jrr_compare(ca2, la2, 'file reopened')
			jrr_compare(ca, ca2, 'classic before/after reopen')
			jrr_laned_holds_runs(jl2, 'file reopened')
			// and both take more appends after the reopen, still identical
			g_jrn_run_lane = false
			jrr_fill(jc2, 6)
			g_jrn_run_lane = true
			jrr_fill(jl2, 6)
			jrr_compare(jrr_answers(jc2, mut env), jrr_answers(jl2, mut env), 'file reopened + 6')
			println('JRR-DIFF file reopened: identical, before and after 6 more appends')
			jrr_close(jc2)
			jrr_close(jl2)
		} else {
			jrr_close(jc)
			jrr_close(jl)
		}
	}
}

// (2b) design-store151b 10:13: a laned commit writes NO head document and NO
// head alias (the seal writes one a run). The readers then find a stream's
// head in the run directory: the same handle, a second handle opened on the
// store (a reopen: its heads read cold), and a handle that reads another's
// appends (head-fresh / source after a write it did not make) all answer as
// the classic journal does — default and named streams, the stream listing
// too (the lane of P3b a2c8397d writes no head document and no head alias).

fn jrr_no_head_alias(j cx.Node, what string) {
	jj := jrr_journal(j)
	for st in ['', 'orders'] {
		dhash, ok, _ := jrn_store_get_alias_err(jj.store_id, jrn_head_alias_s(jj.tenant, st))
		assert !ok || dhash == '', '${what}: stream "${st}" has a head alias ${dhash} — the lane wrote a head'
	}
}

fn test_a_laned_head_is_read_from_the_runs_151() {
	caps_set_all()
	mut env := code.new_env()
	prog := cx.parse_program(jrr_fold_src) or { panic('parse: ${err}') }
	code.eval(prog.body, mut env) or { panic('reg: ${err}') }
	defer {
		g_jrn_run_lane = true
	}
	g_jrn_run_lane = false
	jc := jrr_open('mem://jrr-nohead-classic-151')
	jrr_fill(jc, 40)
	g_jrn_run_lane = true
	jl := jrr_open('mem://jrr-nohead-laned-151')
	jrr_fill(jl, 40)
	jrr_laned_holds_runs(jl, 'no head')
	jrr_no_head_alias(jl, 'no head')
	jrr_compare(jrr_answers(jc, mut env), jrr_answers(jl, mut env), 'no head alias, same handle')
	// a second handle on each store: every head read cold (journal-attach on
	// the first handle's store — a mem:// open is a fresh store each time)
	jc2 := jrr_attach(jc)
	jl2 := jrr_attach(jl)
	jrr_compare(jrr_answers(jc2, mut env), jrr_answers(jl2, mut env), 'no head alias, second handle')
	// the first handles append, the second ones read what they did not write
	g_jrn_run_lane = false
	jrr_fill_from(jc, 41, 46)
	g_jrn_run_lane = true
	jrr_fill_from(jl, 41, 46)
	jrr_no_head_alias(jl, 'no head + 6')
	jrr_compare(jrr_answers(jc2, mut env), jrr_answers(jl2, mut env), 'no head alias, second handle after 6 appends by the first')
	// and the second handle appends after them, its chain continuing the runs'
	g_jrn_run_lane = false
	jrr_fill_from(jc2, 47, 50)
	g_jrn_run_lane = true
	jrr_fill_from(jl2, 47, 50)
	ca := jrr_answers(jc, mut env)
	jrr_compare(ca, jrr_answers(jl, mut env), 'no head alias, first handle after 4 appends by the second')
	assert ca['verify'].contains('valid=true')
	println('JRR-NOHEAD mem://: ${ca.len} reader answers identical over same / second / crossing handles')
	for j in [jc2, jl2, jc, jl] {
		jrr_close(j)
	}
}

// ── (3) cx-platform-store#161's row ────────────────────────────────────────

fn test_query_over_12000_laned_entries_reads_its_allocation_161() {
	caps_set_all()
	g_jrn_run_lane = true
	j := jrr_open('mem://jrr-query-161')
	for i in 1 .. 12001 {
		at := cx.mk_map([
			cx.mk_entry('actor', jrr_str('service:a')),
			cx.mk_entry('authority', jrr_str('binding:t')),
			cx.mk_entry('durability', jrr_str('none')),
		])
		r := journal_stdlib_builtin('journal-append', [j, jrr_event(i), at]) or {
			panic('append ${i}')
		}
		assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
	}
	gc_collect()
	a0 := gc_total_allocated()
	q := journal_stdlib_builtin('journal-query', [j, jrr_str('/event/delta/record/id')]) or {
		panic('query')
	}
	a1 := gc_total_allocated()
	answer := render_canonical(q).len
	alloc := a1 - a0
	println('JRR-161 query over 12,000 entries: allocated ${alloc} B for an answer of ${answer} B (${f64(alloc) / f64(answer):.1f}x)')
	jrr_laned_holds_runs_default(j)
	assert !is_err_value(q), 'query: ${render_canonical(q)[..200]}'
	assert answer > 0
	// ADDENDUM 3 (c), design-store151b 08:50: the '<= 2x its answer' number is
	// replaced by (3b)'s resolve + hydrate bound; the select_path share (83 %)
	// is a core piece on cx-platform-store#161. The row is read and printed here.
	jrr_close(j)
}


// (3b) ADDENDUM 3 (c): resolve + hydrate of 12,000 #75 entries on mem://,
// bytes an entry, laned <= 3 KB and <= classic. CX_JRR_151_N sets the entry count
// (default 12,000; https://github.com/cx-home/cx-platform-store/issues/189 reads it at
// 1,200 / 12,000 / 120,000); the resolve's wall time is read beside its bytes.
fn jrr_resolve_n() int {
	n := os.getenv('CX_JRR_151_N').int()
	return if n > 0 { n } else { 12000 }
}

fn jrr_resolve_bytes(url string, lane bool, n_entries int) (u64, bool, i64) {
	g_jrn_run_lane = lane
	j := jrr_open(url)
	for i in 1 .. n_entries + 1 {
		at := cx.mk_map([
			cx.mk_entry('actor', jrr_str('service:a')),
			cx.mk_entry('authority', jrr_str('binding:t')),
			cx.mk_entry('durability', jrr_str('none')),
		])
		journal_stdlib_builtin('journal-append', [j, jrr_event(i), at]) or { panic('append ${i}') }
	}
	jj := jrr_journal(j)
	laned := jrun_any_run(jj.store_id, jj.tenant)
	gc_collect()
	sw := time.new_stopwatch()
	a0 := gc_total_allocated()
	mut n := 0
	for s in 1 .. n_entries + 1 {
		if _ := jrn_entry_node(jj, s) {
			n++
		}
	}
	a1 := gc_total_allocated()
	us := sw.elapsed().microseconds()
	assert n == n_entries, '${url}: ${n} entries resolved'
	jrr_close(j)
	return (a1 - a0) / u64(n_entries), laned, us
}

fn test_a_laned_read_allocates_no_more_than_a_classic_one_151() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrr_rb_151_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
		g_jrn_run_lane = true
	}
	// RULING (DISPATCHER, DECIDE-1) 08:53 (3): both numbers are read and
	// printed on both backends before either is asserted
	mut rows := []string{}
	mut fails := []string{}
	n := jrr_resolve_n()
	for kind in ['mem', 'file'] {
		cu := if kind == 'mem' { 'mem://jrr-rb-classic-151' } else { 'file://${root}/classic' }
		lu := if kind == 'mem' { 'mem://jrr-rb-laned-151' } else { 'file://${root}/laned' }
		cb, _, cus := jrr_resolve_bytes(cu, false, n)
		lb, laned, lus := jrr_resolve_bytes(lu, true, n)
		rows << '${kind}:// classic ${cb} B an entry (resolve ${cus / 1000} ms), laned ${lb} B an entry (resolve ${lus / 1000} ms)'
		if !laned {
			fails << '${kind}://: the laned journal holds no run (the lane is not writing there)'
		} else if lb > cb {
			fails << '${kind}://: a laned read allocates ${lb} B an entry, more than a classic one (${cb} B)'
		} else if lb > 3072 {
			fails << '${kind}://: a laned read allocates ${lb} B an entry, above 3 KB (classic ${cb} B)'
		}
	}
	println('JRR-RESOLVE ${n} #75 entries, resolve + hydrate: ${rows.join('; ')}')
	assert fails.len == 0, 'ADDENDUM 3 (c) / RULING 08:53 (3), laned resolve + hydrate <= 3 KB and <= classic: ${fails.join('; ')}'
}

fn jrun_any_run(store_id int, tenant string) bool {
	return jrr_has_runs(store_id, tenant, '')
}

fn jrr_laned_holds_runs_default(j cx.Node) {
	jj := jrr_journal(j)
	assert jrr_has_runs(jj.store_id, jj.tenant, ''), '#161 row: the journal holds no run (the lane is not writing: P3 call site)'
}


// ── (4) a classic store takes laned appends ────────────────────────────────
// A file:// store written classic (as today's binary writes it) is reopened
// with the lane on and takes 20 more appends laned; its readers — verify
// across the join included — answer what an all-classic twin with the same
// appends answers, before and after one more reopen.

fn test_a_classic_store_takes_laned_appends_and_verifies_across_the_join_151() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrr_join_151_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
		g_jrn_run_lane = true
	}
	mut env := code.new_env()
	prog := cx.parse_program(jrr_fold_src) or { panic('parse: ${err}') }
	code.eval(prog.body, mut env) or { panic('reg: ${err}') }
	g_jrn_run_lane = false
	jt := jrr_open('file://${root}/twin')
	jrr_fill(jt, 40)
	jo := jrr_open('file://${root}/old')
	jrr_fill(jo, 20)
	jrr_close(jo)
	g_jrn_run_lane = true
	jn := jrr_open('file://${root}/old')
	jrr_fill_from(jn, 21, 40)
	jrr_laned_holds_runs(jn, 'joined')
	jrr_compare(jrr_answers(jt, mut env), jrr_answers(jn, mut env), 'classic 1..20 + laned 21..40')
	jrr_close(jn)
	jn2 := jrr_open('file://${root}/old')
	jrr_compare(jrr_answers(jt, mut env), jrr_answers(jn2, mut env), 'joined, reopened')
	println('JRR-JOIN: a classic store took 20 laned appends; every reader answers as its classic twin, before and after a reopen')
	jrr_close(jn2)
	jrr_close(jt)
}


fn jrr_has_runs(store_id int, tenant string, stream string) bool {
	first, _ := jrn_run_span(store_id, tenant, stream)
	return first > 0
}
