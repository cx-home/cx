module store

// cx-platform-store#151 P2 (design-store151a's design, change 1): the page is
// ONE commit — `$journal:append-all $j $events $attribution`. N entries whose
// seq and chain are exactly those of N appends in order; all or nothing (a
// refused event stages nothing; a log record torn by a crash drops the whole
// batch); the head moves once; one log write and the flushes of ONE commit at
// the call's durability.
//
// (1) entries and chain hashes byte-equal to N single appends (and the golden
//     vector journal.cx's append example documents);
// (2) crash and replay: the batch's log bytes cut at every byte, reopened —
//     head = the head before the batch, and an append-all after it succeeds;
// (3) one refused event of N (a journal refusal before staging, a store
//     refusal while staging) — the head unchanged, no entry, nothing of the
//     batch read back after a reopen;
// (4) one log write, the device flushes of one append, one head alias act a
//     call of 200 events.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os
import sync.stdatomic

fn aa_ev(i int) cx.Node {
	return (cx.parse('[delta op=:create identity="r-${i}" [record [id "r-${i}"] [v ${i}]]]') or {
		panic('parse')
	}).elements[0]
}

fn aa_parse(text string) cx.Node {
	return (cx.parse(text) or { panic('parse ${text}') }).elements[0]
}

fn aa_attr(stream string, durability string) cx.Node {
	mut es := [cx.mk_entry('actor', cx.mk_string('sync:p')),
		cx.mk_entry('authority', cx.mk_string('binding:t'))]
	if stream != '' {
		es << cx.mk_entry('stream', cx.mk_string(stream))
	}
	if durability != '' {
		es << cx.mk_entry('durability', cx.mk_string(durability))
	}
	return cx.mk_map(es)
}

fn aa_open(url string, tenant string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string(tenant)]) or {
		panic('open ${url}')
	}
}

fn aa_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn aa_one(j cx.Node, ev cx.Node, at cx.Node) cx.Node {
	return journal_stdlib_builtin('journal-append', [j, ev, at]) or { cx.mk_null() }
}

fn aa_all(j cx.Node, evs []cx.Node, at cx.Node) cx.Node {
	return journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), at]) or {
		cx.mk_string('none')
	}
}

fn aa_items(r cx.Node) []cx.Node {
	if r.is_element() && r.element().name == code.seq_marker_name {
		return r.element().items
	}
	return []cx.Node{}
}

fn aa_head(j cx.Node, stream string) int {
	h := journal_stdlib_builtin('journal-head', [j, cx.mk_string(stream)]) or { return -1 }
	if !h.is_element() {
		return 0
	}
	s := jrn_entry_attr(h.element(), 'seq')
	return if s == '' { 0 } else { s.int() }
}

fn aa_read(j cx.Node, seq int, stream string) string {
	r := journal_stdlib_builtin('journal-read', [j, cx.mk_int(seq), cx.mk_string(stream)]) or {
		return ''
	}
	if !r.is_element() {
		return ''
	}
	t := render_canonical(r)
	// the absence channel (an empty sequence) reads as no entry
	return if t == '()' { '' } else { t }
}

fn aa_valid(j cx.Node, stream string) bool {
	v := journal_stdlib_builtin('journal-verify', [j, cx.mk_map([
		cx.mk_entry('stream', cx.mk_string(stream)),
	])]) or { return false }
	return v.is_element() && jrn_entry_attr(v.element(), 'valid') == 'true'
}

fn aa_store(j cx.Node) &MemStore {
	id := jrn_handle_of(j) or { panic('handle') }
	jr := journal_lookup(id) or { panic('journal') }
	return store_lookup(jr.store_id) or { panic('store') }
}

fn aa_sid(j cx.Node) int {
	id := jrn_handle_of(j) or { panic('handle') }
	jr := journal_lookup(id) or { panic('journal') }
	return jr.store_id
}

// the head alias's lineage position (its acts so far), under the op-lock
fn aa_adv_head(j cx.Node, key string) i64 {
	mut ms := aa_store(j)
	store_lock_enter(mut ms)
	h := store_adv_head(ms, key)
	store_lock_exit(mut ms)
	return h
}

fn aa_root(tag string) string {
	return os.join_path(os.temp_dir(), 'cx_jrn_aa_151_${tag}_${os.getpid()}')
}

// (1) ────────────────────────────────────────────────────────────────────

fn aa_equal_side(url_a string, url_b string, stream string) {
	ja := aa_open(url_a, 'tenant-1')
	jb := aa_open(url_b, 'tenant-1')
	at := aa_attr(stream, '')
	// two calls: the second continues the chain from the first's last entry
	for round in 0 .. 2 {
		mut evs := []cx.Node{}
		mut singles := []string{}
		for i in 0 .. 5 {
			ev := aa_ev(round * 10 + i)
			evs << ev
			singles << render_canonical(aa_one(ja, ev, at))
		}
		r := aa_all(jb, evs, at)
		assert !is_err_value(r), '${url_b} ${stream}: append-all answered ${render_canonical(r)}'
		got := aa_items(r)
		assert got.len == 5, '${url_b} ${stream}: append-all answers one entry an event, got ${render_canonical(r)}'
		for i in 0 .. 5 {
			assert render_canonical(got[i]) == singles[i], '${url_b} ${stream} round ${round}: entry ${i} differs from the single append\n  single: ${singles[i]}\n  batch:  ${render_canonical(got[i])}'
		}
	}
	assert aa_head(jb, stream) == 10, '${url_b} ${stream}: head after two batches of 5 is 10, got ${aa_head(jb,
		stream)}'
	for s in 1 .. 11 {
		ra := aa_read(ja, s, stream)
		assert ra != '' && aa_read(jb, s, stream) == ra, '${url_b} ${stream}: read ${s} differs'
	}
	assert aa_valid(jb, stream), '${url_b} ${stream}: the batch-written chain verifies'
	aa_close(ja)
	aa_close(jb)
	if url_b.starts_with('file://') {
		// and after a reopen
		jb2 := aa_open(url_b, 'tenant-1')
		ja2 := aa_open(url_a, 'tenant-1')
		assert aa_head(jb2, stream) == 10, '${url_b} ${stream}: reopened head ${aa_head(jb2,
			stream)}'
		for s in 1 .. 11 {
			assert aa_read(jb2, s, stream) == aa_read(ja2, s, stream), '${url_b} ${stream}: reopened read ${s}'
		}
		assert aa_valid(jb2, stream)
		aa_close(jb2)
		aa_close(ja2)
	}
}

fn test_append_all_entries_equal_n_single_appends_151() {
	caps_set_all()
	root := aa_root('eq')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	aa_equal_side('mem://aa-eq-a', 'mem://aa-eq-b', '')
	aa_equal_side('mem://aa-eq-c', 'mem://aa-eq-d', 'orders')
	aa_equal_side('file://${root}/a', 'file://${root}/b', '')
	aa_equal_side('file://${root}/c', 'file://${root}/d', 'deltas/t')
	// the golden vector journal.cx's append example documents, written by append-all
	j := aa_open('mem://aa-golden', 'acme')
	r := aa_all(j, [aa_parse('[do :refund]')], cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('ops')),
		cx.mk_entry('authority', cx.mk_string('d-77')),
	]))
	items := aa_items(r)
	assert items.len == 1, 'golden: ${render_canonical(r)}'
	assert render_canonical(items[0]) == "[entry seq=1 tenant=acme actor=ops authority=d-77 ts='1970-01-01T00:00:01Z' prev-hash='genesis:' payload='sha2-256:1c28ab1fd422c356d61afc4be98fe2ff836d21b306487a4d67a62b40fc762ec5' hash='sha2-256:902dfe8cf83616e030e70ec30429c632601d4bd29308b757049706a3afb218a4' [event [do :refund]]]", 'golden: ${render_canonical(items[0])}'
	// an empty batch writes nothing and answers an empty sequence
	e := aa_all(j, []cx.Node{}, aa_attr('', ''))
	assert !is_err_value(e) && aa_items(e).len == 0 && aa_head(j, '') == 1, 'empty batch: ${render_canonical(e)}'
	aa_close(j)
}

// (2) ────────────────────────────────────────────────────────────────────

fn aa_copy_dir(from string, to string) {
	os.rmdir_all(to) or {}
	os.mkdir_all(to) or { panic(err) }
	for f in os.ls(from) or { panic(err) } {
		p := os.join_path(from, f)
		if os.is_dir(p) {
			aa_copy_dir(p, os.join_path(to, f))
		} else {
			os.cp(p, os.join_path(to, f)) or { panic(err) }
		}
	}
}

fn aa_quiet(j cx.Node) {
	mut ms := aa_store(j)
	store_lock_enter(mut ms)
	store_ckpt_join(mut ms)
	store_lock_exit(mut ms)
}

fn test_append_all_crash_cut_at_every_byte_drops_the_whole_batch_151() {
	caps_set_all()
	root := aa_root('cut')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	live := os.join_path(root, 'live')
	j := aa_open('file://${live}', 'tenant-1')
	for i in 0 .. 3 {
		r := aa_one(j, aa_ev(i), aa_attr('s', 'full'))
		assert !is_err_value(r)
	}
	aa_quiet(j)
	pre := os.join_path(root, 'pre')
	aa_copy_dir(live, pre)
	logp := '.cxpack-active'
	pre_log := os.read_bytes(os.join_path(live, logp)) or { panic(err) }
	r := aa_all(j, [aa_ev(10), aa_ev(11), aa_ev(12)], aa_attr('s', 'full'))
	assert aa_items(r).len == 3, 'the batch: ${render_canonical(r)}'
	aa_quiet(j)
	post_log := os.read_bytes(os.join_path(live, logp)) or { panic(err) }
	aa_close(j)
	assert post_log.len > pre_log.len && post_log[..pre_log.len] == pre_log, 'the batch appends to the active log (pre ${pre_log.len} B, post ${post_log.len} B)'
	println('APPEND-ALL CUT: the batch of 3 is ${post_log.len - pre_log.len} B of log')
	cut_dir := os.join_path(root, 'cut')
	for cut in pre_log.len .. post_log.len + 1 {
		aa_copy_dir(pre, cut_dir)
		os.write_file_array(os.join_path(cut_dir, logp), post_log[..cut]) or { panic(err) }
		jc := aa_open('file://${cut_dir}', 'tenant-1')
		want := if cut == post_log.len { 6 } else { 3 }
		h := aa_head(jc, 's')
		assert h == want, 'log cut at byte ${cut} of ${post_log.len} (batch from ${pre_log.len}): head ${h}, want ${want} — a torn batch is dropped whole'
		if want == 3 {
			assert aa_read(jc, 4, 's') == '', 'cut at ${cut}: no entry of the torn batch reads'
		}
		// a re-append after the replay succeeds, on the chain the replay kept
		ra := aa_all(jc, [aa_ev(20), aa_ev(21)], aa_attr('s', 'none'))
		assert aa_items(ra).len == 2, 'cut at ${cut}: the append-all after the replay: ${render_canonical(ra)}'
		assert aa_head(jc, 's') == want + 2, 'cut at ${cut}: head after the re-append'
		if cut == pre_log.len || cut == post_log.len || cut % 97 == 0 {
			assert aa_valid(jc, 's'), 'cut at ${cut}: the chain verifies after the re-append'
		}
		aa_close(jc)
	}
}

// (3) ────────────────────────────────────────────────────────────────────

fn aa_refused_side(url string, root_for_reopen string) {
	j := aa_open(url, 'tenant-1')
	for i in 0 .. 3 {
		assert !is_err_value(aa_one(j, aa_ev(i), aa_attr('s', 'full')))
	}
	head_text := aa_read(j, 3, 's')
	ms := aa_store(j)
	// event 2's payload alone is new to the store: it must not stay
	fresh := aa_parse('[fresh-payload-151 n=1]')
	fresh_addr := store_put_prep(ms, 'store-put-doc', jrn_put_args(aa_sid(j), fresh)).hash
	assert fresh_addr != ''
	cases := {
		// a journal refusal (the nonce equals the event's own seq: 3 entries, event 2 is seq 6)
		'nonce = its seq':             [aa_ev(30), fresh, aa_parse('[ev subject="did:key:a" nonce="6"]')]
		// a store refusal while staging (a subject-bearing payload on a store
		// that is not encrypted at rest: refused as its doc lands)
		'store refuses the payload':   [aa_ev(31), fresh, aa_parse('[ev subject="did:key:a" nonce="r4nd0m-q"]')]
	}
	for name, evs in cases {
		r := aa_all(j, evs, aa_attr('s', 'full'))
		assert is_err_value(r), '${url} ${name}: refused, got ${render_canonical(r)}'
		assert aa_head(j, 's') == 3, '${url} ${name}: head unchanged (${aa_head(j, 's')})'
		assert aa_read(j, 4, 's') == '', '${url} ${name}: no entry 4'
		assert aa_read(j, 3, 's') == head_text, '${url} ${name}: entry 3 unchanged'
		assert !store_doc_present(ms, fresh_addr), '${url} ${name}: the refused batch\'s payload doc is not in the store'
	}
	// attribution refusals stage nothing either
	for name, at in {
		'no actor':             cx.mk_map([cx.mk_entry('authority', cx.mk_string('g')),
			cx.mk_entry('stream', cx.mk_string('s'))])
		'the audit stream':     aa_attr('cx:audit', '')
		'the erasure stream':   aa_attr('cx:erasure', '')
		'a durability no level': aa_attr('s', 'sometimes')
		'stale expect-pos':     cx.mk_map([cx.mk_entry('actor', cx.mk_string('a')),
			cx.mk_entry('authority', cx.mk_string('g')), cx.mk_entry('stream', cx.mk_string('s')),
			cx.mk_entry('expect-pos', cx.mk_int(2))])
	} {
		r := aa_all(j, [aa_ev(40), fresh], at)
		assert is_err_value(r), '${url} ${name}: refused, got ${render_canonical(r)}'
		assert aa_head(j, 's') == 3 && !store_doc_present(ms, fresh_addr), '${url} ${name}: nothing staged'
	}
	// expect-pos at the head: taken
	ok := aa_all(j, [aa_ev(41)], cx.mk_map([cx.mk_entry('actor', cx.mk_string('sync:p')),
		cx.mk_entry('authority', cx.mk_string('binding:t')), cx.mk_entry('stream', cx.mk_string('s')),
		cx.mk_entry('expect-pos', cx.mk_int(3))]))
	assert aa_items(ok).len == 1 && aa_head(j, 's') == 4, '${url}: expect-pos at the head: ${render_canonical(ok)}'
	aa_close(j)
	if root_for_reopen != '' {
		j2 := aa_open(url, 'tenant-1')
		assert aa_head(j2, 's') == 4, '${url}: reopened head ${aa_head(j2, 's')}'
		assert aa_read(j2, 5, 's') == ''
		assert !store_doc_present(aa_store(j2), fresh_addr), '${url}: reopened — no payload of a refused batch on disk'
		r := aa_all(j2, [aa_ev(50), fresh], aa_attr('s', 'full'))
		assert aa_items(r).len == 2 && aa_head(j2, 's') == 6, '${url}: a batch after the refusals: ${render_canonical(r)}'
		assert aa_valid(j2, 's')
		aa_close(j2)
	}
}

fn test_append_all_one_refused_event_stages_nothing_151() {
	caps_set_all()
	root := aa_root('ref')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	aa_refused_side('mem://aa-refused', '')
	aa_refused_side('file://${root}/r', root)
}

// (4) ────────────────────────────────────────────────────────────────────

fn test_append_all_is_one_log_write_and_one_commits_flushes_151() {
	caps_set_all()
	root := aa_root('w')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := aa_open('file://${root}/w', 'tenant-1')
	mut ms := aa_store(j)
	// a single full append: what one commit's flushes are on this store
	assert !is_err_value(aa_one(j, aa_ev(0), aa_attr('deltas', 'full')))
	aa_quiet(j)
	f0 := cxstore.sync_count_full()
	assert !is_err_value(aa_one(j, aa_ev(1), aa_attr('deltas', 'full')))
	aa_quiet(j)
	one_flushes := cxstore.sync_count_full() - f0
	hkey := store_feed_stream_key('aliases', jrn_head_alias_s('tenant-1', 'deltas'))
	for page in 0 .. 3 {
		mut evs := []cx.Node{}
		for i in 0 .. 200 {
			evs << aa_ev(1000 * (page + 1) + i)
		}
		w0 := ms.obj_pack.log_writes()
		g0 := ms.gc_staged
		s0 := cxstore.sync_count_full()
		h0 := aa_adv_head(j, hkey)
		r0 := ms.obj_pack.run_count()
		// a refs checkpoint the commit starts is a background job (one per
		// ~256 appends' refs, P1's count): held at its start while the
		// commit path is read, joined after
		stdatomic.store_u64(&g_ckpt_gate, 1)
		r := aa_all(j, evs, aa_attr('deltas', 'full'))
		assert aa_items(r).len == 200, 'page ${page}: ${render_canonical(r)}'
		// the log appends the store wrote under the op-lock, and the group
		// commits staged (each one leader's ONE log append, P24X's deferred
		// write included, which the first counter does not see)
		writes := ms.obj_pack.log_writes() - w0
		commits := ms.gc_staged - g0
		flushes := cxstore.sync_count_full() - s0
		h1 := aa_adv_head(j, hkey)
		stdatomic.store_u64(&g_ckpt_gate, 0)
		aa_quiet(j)
		println('APPEND-ALL page ${page}: 200 events, ${commits} group commits (${writes} log writes under the op-lock), ${flushes} full flushes (a single full append: ${one_flushes}), head alias acts ${h1 - h0}')
		assert commits == 1 && writes <= 1, 'page ${page}: ${commits} group commits, ${writes} log writes under the op-lock for one append-all of 200 (one commit is one log append)'
		assert flushes == one_flushes, 'page ${page}: ${flushes} full device flushes for one append-all of 200; a single full append makes ${one_flushes}'
		// the head moves once a call: on the run lane (the default, RULED:
		// JRNRUN-1) the call's one run record is its head and no head alias
		// moves (design-store151b 10:13); in the classic form the alias moves once
		runs := ms.obj_pack.run_count() - r0
		jr := journal_lookup(jrn_handle_of(j) or { panic('handle') }) or { panic('journal') }
		lf, _ := jrn_run_span(jr.store_id, jr.tenant, 'deltas')
		if lf > 0 {
			assert h0 >= 0 && h1 - h0 == 0 && runs == 1, 'page ${page}: laned — the head alias moved ${h1 - h0} times, ${runs} run records (one a call, no alias)'
		} else {
			assert h0 >= 0 && h1 - h0 == 1 && runs == 0, 'page ${page}: the head alias moved ${h1 - h0} times (once a call), ${runs} run records'
		}
		assert aa_head(j, 'deltas') == 2 + 200 * (page + 1)
	}
	assert aa_valid(j, 'deltas')
	aa_close(j)
}
