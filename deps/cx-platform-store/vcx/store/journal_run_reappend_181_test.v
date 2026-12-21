module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os
import time

// cx-platform-store#181: a payload appended again after delete-doc of its address. Bar 1: append
// P, delete its address X, append P again; the second sequence reads P — with the run store on
// AND off. Red on store main fb43b29b with the run store on (the erased set is by address and
// never cleared, so the acknowledged second append reads erased at once). Each check prints one
// RA-181 line before its assert so a red run shows both modes' answers.

fn jr181_open(url string, lane bool) cx.Node {
	caps_set_all()
	g_jrn_run_lane = lane
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

// jr181_append — the payload address of the acknowledged append ('' plus the error text when
// the append was refused)
fn jr181_append(j cx.Node, i int) (string, string) {
	ev := (cx.parse('[fact n=${i} k="v${i}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('g'))])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { return '', err.msg() }
	if is_err_value(r) || !r.is_element() {
		return '', render_canonical(r)
	}
	return jrn_entry_attr(r.element(), 'payload'), ''
}

fn jr181_store(j cx.Node) cx.Node {
	jj, _, ok := jrn_get_open(j)
	assert ok
	return jrn_store_handle(jj.store_id)
}

fn jr181_delete(j cx.Node, addr string) string {
	r := store_stdlib_builtin('store-delete-doc', [jr181_store(j), cx.mk_string(addr)]) or {
		return 'error ${err.msg()}'
	}
	return render_canonical(r)
}

// jr181_reads — the event the entry at `seq` hydrates ('-' when it reads event-less)
fn jr181_reads(j cx.Node, seq int) string {
	r := journal_stdlib_builtin('journal-read', [j, cx.mk_int(i64(seq))]) or { return 'error' }
	assert r.is_element(), 'read ${seq}: ${render_canonical(r)}'
	ev := jrn_entry_event(*r.element())
	if !ev.is_element() {
		return '-'
	}
	return render_canonical(ev)
}

fn jr181_verify(j cx.Node) cx.Element {
	r := journal_stdlib_builtin('journal-verify', [j, cx.mk_map([])]) or { panic('verify') }
	assert r.is_element(), 'verify: ${render_canonical(r)}'
	return *r.element()
}

fn jr181_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

// the bar-1 shape on one store: P at seq 1, a sibling at seq 2, delete X, P again at seq 3
fn jr181_case(tag string, url string, lane bool, reopen bool) {
	defer {
		g_jrn_run_lane = false
	}
	j := jr181_open(url, lane)
	x, e1 := jr181_append(j, 1)
	assert e1 == '' && x != '', '${tag}: the first append: ${e1}'
	jr181_append(j, 2)
	d1 := jr181_delete(j, x)
	assert d1 == 'true', '${tag}: delete-doc of X: ${d1}'
	assert jr181_reads(j, 1) == '-', '${tag}: seq 1 reads erased after the delete'
	x2, e3 := jr181_append(j, 1)
	println('RA-181 ${tag} lane=${lane}: the append of P after the delete: addr-same=${x2 == x} refused=${e3 != ''} ${e3}')
	assert e3 == '', '${tag} lane=${lane}: the append of P after the delete is acknowledged (bar 1): ${e3}'
	assert x2 == x, '${tag}: the same payload has the same address'
	mut jr := j
	if reopen {
		jr181_close(j)
		jr = jr181_open(url, lane)
	}
	s1 := jr181_reads(jr, 1)
	s3 := jr181_reads(jr, 3)
	v := jr181_verify(jr)
	println('RA-181 ${tag} lane=${lane} reopen=${reopen}: seq1=${s1} seq2=${jr181_reads(jr,
		2)} seq3=${s3} verify valid=${jrn_entry_attr(v, 'valid')} unattributed-missing=${jrn_entry_attr(v,
		'unattributed-missing')}')
	assert s3 != '-', '${tag} lane=${lane} reopen=${reopen}: the second append (seq 3) reads P (bar 1): seq3=${s3}'
	assert jrn_entry_attr(v, 'valid') == 'true', '${tag}: verify after the second append: ${render_canonical(cx.mk_element(v))}'
	jr181_close(jr)
}

fn jr181_root(name string) string {
	root := os.join_path(os.temp_dir(), 'cx_jr181_${name}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

fn test_reappend_after_delete_reads_p_run_store_off_mem() {
	jr181_case('mem', 'mem://jr181-off', false, false)
}

fn test_reappend_after_delete_reads_p_run_store_on_mem() {
	jr181_case('mem', 'mem://jr181-on', true, false)
}

fn test_reappend_after_delete_reads_p_run_store_off_file_reopen() {
	root := jr181_root('off')
	defer {
		os.rmdir_all(root) or {}
	}
	jr181_case('file', 'file://${root}/s', false, true)
}

fn test_reappend_after_delete_reads_p_run_store_on_file_reopen() {
	root := jr181_root('on')
	defer {
		os.rmdir_all(root) or {}
	}
	jr181_case('file', 'file://${root}/s', true, true)
}

// bar 3's first half, read in both modes: after P is appended again the first sequence still
// reads erased (the delete erased that copy). Printed for the judge's rule on bar 2; the
// assert holds the rule 'the erasure covers the frames written before it'.
fn jr181_first_stays(lane bool) {
	defer {
		g_jrn_run_lane = false
	}
	j := jr181_open('mem://jr181-first-${lane}', lane)
	x, _ := jr181_append(j, 1)
	assert jr181_delete(j, x) == 'true'
	_, e2 := jr181_append(j, 1)
	s1 := jr181_reads(j, 1)
	s2 := jr181_reads(j, 2)
	// a second delete of X: the copy at seq 2 is readable again, so it has something to erase
	d2 := jr181_delete(j, x)
	println('RA-181 first lane=${lane}: after the second append seq1=${s1} seq2=${s2}; a second delete answers ${d2}, then seq1=${jr181_reads(j,
		1)} seq2=${jr181_reads(j, 2)}')
	assert e2 == ''
	assert s1 == '-', 'lane=${lane}: the first sequence stays erased after P is appended again (bar 3): seq1=${s1}'
	assert s2 != '-', 'lane=${lane}: the second sequence reads P (bar 1)'
	assert d2 == 'true', 'lane=${lane}: a second delete of X erases the readable copy: ${d2}'
	assert jr181_reads(j, 2) == '-', 'lane=${lane}: the second delete erases seq 2'
	jr181_close(j)
}

fn test_first_sequence_stays_erased_run_store_off() {
	jr181_first_stays(false)
}

fn test_first_sequence_stays_erased_run_store_on() {
	jr181_first_stays(true)
}

// ── step 1 (RULING 2, design-store151p 15:07 ET 12-10): the run store on ─────────────────

fn jr181_sid(j cx.Node) int {
	jj, _, ok := jrn_get_open(j)
	assert ok
	return jj.store_id
}

// jr181_sealed_frame — the frame of `seq` as the sealed run object holding it stores it
fn jr181_sealed_frame(sid int, seq int) ?(JrnRunFrame, string) {
	mut ms := store_lookup(sid) or { return none }
	cat := jrun_catalog(mut ms) or { return none }
	for c in cat {
		if seq >= c.first_seq && seq < c.first_seq + c.count {
			run := jrun_sealed_read(ms, c.key) or { return none }
			return run.frames[seq - c.first_seq], c.key
		}
	}
	return none
}

// bar 3 on file://: P in a sealed run (seq 3), deleted, appended again (seq 121), more appends
// seal seq 121 too; the compaction re-seals seq 3 in the erased form and leaves seq 121's
// payload whole; a reopen keeps both; a second delete erases seq 121; a third answers false
fn test_the_compaction_erases_the_first_copy_and_keeps_the_second() {
	root := jr181_root('seal')
	g_jrun_seal_bytes = 4 * 1024
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jr181_open(url, true)
	mut x := ''
	for i in 1 .. 121 {
		a, _ := jr181_append(j, if i == 3 { 3 } else { 1000 + i })
		if i == 3 {
			x = a
		}
	}
	sid := jr181_sid(j)
	f0, key0 := jr181_sealed_frame(sid, 3) or { panic('seq 3 is not in a sealed run') }
	assert f0.payload != ''
	head0 := jrn_entry_attr(jr181_verify(j), 'head-hash')
	assert jr181_delete(j, x) == 'true'
	x2, e2 := jr181_append(j, 3) // seq 121: P again
	assert e2 == '' && x2 == x
	for i in 122 .. 241 {
		jr181_append(j, 1000 + i)
	}
	f121, _ := jr181_sealed_frame(sid, 121) or { panic('seq 121 is not in a sealed run') }
	println('RA-181 seal: seq 121 sealed after the delete: payload kept=${f121.payload != ''}')
	assert f121.payload != '', 'the seal wrote the payload appended after the delete in the erased form'
	mut ms := store_lookup(sid) or { panic('store') }
	store_cxpack_compact(mut ms) or { panic('compact: ${err.msg()}') }
	f1, key1 := jr181_sealed_frame(sid, 3) or { panic('seq 3 has no sealed run after the compaction') }
	g121, _ := jr181_sealed_frame(sid, 121) or { panic('seq 121 has no sealed run after the compaction') }
	println('RA-181 compaction: seq 3 re-sealed=${key1 != key0} erased-form=${f1.payload == ''}; seq 121 payload kept=${g121.payload != ''}; reads seq3=${jr181_reads(j,
		3)} seq121=${jr181_reads(j, 121) != '-'}')
	assert key1 != key0 && f1.payload == '', 'bar 3: the first copy leaves disk at the compaction'
	assert g121.payload != '', 'the compaction erased the payload appended after the delete'
	assert jr181_reads(j, 3) == '-'
	assert jr181_reads(j, 121) != '-'
	v := jr181_verify(j)
	assert jrn_entry_attr(v, 'valid') == 'true', 'verify: ${render_canonical(cx.mk_element(v))}'
	assert jrn_entry_attr(v, 'unattributed-missing') == '1', 'verify: ${render_canonical(cx.mk_element(v))}'
	jr181_close(j)
	jrn_run_dir_drop(sid)
	j2 := jr181_open(url, true)
	assert jr181_reads(j2, 3) == '-', 'seq 3 stays erased after the reopen'
	assert jr181_reads(j2, 121) != '-', 'seq 121 reads P after the reopen'
	v2 := jr181_verify(j2)
	assert jrn_entry_attr(v2, 'valid') == 'true'
	assert jrn_entry_attr(v2, 'head-hash') != head0 // more appends since
	assert jr181_delete(j2, x) == 'true', 'a second delete covers the copy appended after the first'
	assert jr181_reads(j2, 121) == '-'
	assert jr181_reads(j2, 3) == '-'
	assert jr181_delete(j2, x) == 'false', 'nothing left to erase'
	jr181_close(j2)
	jrn_run_dir_drop(sid)
	j3 := jr181_open(url, true)
	assert jr181_reads(j3, 3) == '-' && jr181_reads(j3, 121) == '-', 'both erased after the second reopen'
	assert jrn_entry_attr(jr181_verify(j3), 'unattributed-missing') == '2'
	jr181_close(j3)
}

// an erased list an earlier build wrote (addresses only) covers every frame present at the
// load: seq 1 stays erased at the upgrade, a later append of P lives
fn test_an_addresses_only_list_covers_the_frames_present_at_load() {
	root := jr181_root('old')
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jr181_open(url, true)
	x, _ := jr181_append(j, 1)
	jr181_append(j, 2)
	assert jr181_delete(j, x) == 'true'
	sid := jr181_sid(j)
	// the list as the build before this one wrote it
	old := (cx.parse('[jrn-erased [p a="${x}"]]') or { panic('parse') }).elements[0]
	h, _ := jrn_store_put_doc_err(sid, old)
	assert h != ''
	if e := jrn_store_set_alias(sid, jrun_erased_alias, h) {
		assert false, 'the old list alias: ${render_canonical(e)}'
	}
	jr181_close(j)
	jrn_run_dir_drop(sid)
	j2 := jr181_open(url, true)
	assert jr181_reads(j2, 1) == '-', 'the upgrade brings no erased payload back'
	assert jr181_reads(j2, 2) != '-'
	x2, e3 := jr181_append(j2, 1)
	assert e3 == '' && x2 == x
	println('RA-181 old list: after the upgrade seq1=${jr181_reads(j2, 1)} seq3=${jr181_reads(j2,
		3)}')
	assert jr181_reads(j2, 3) != '-', 'the append after the upgrade lives'
	assert jr181_delete(j2, x) == 'true'
	assert jr181_reads(j2, 3) == '-'
	jr181_close(j2)
	jrn_run_dir_drop(sid)
	j3 := jr181_open(url, true)
	assert jr181_reads(j3, 1) == '-' && jr181_reads(j3, 3) == '-' && jr181_reads(j3, 2) != '-'
	jr181_close(j3)
}

// bar 5: the cost with erasures, three sizes (mem://, the run store on): n laned appends,
// k = n/100 of them deleted; then the time of a delete, of an append of a deleted payload,
// and of reading every entry, against the same store with no erasure (printed CO-181)
fn jr181_cost(n int, lane bool) {
	defer {
		g_jrn_run_lane = false
	}
	for erase in [false, true] {
		j := jr181_open('mem://jr181-cost-${n}-${erase}-${lane}', lane)
		mut addrs := []string{}
		for i in 1 .. n + 1 {
			a, _ := jr181_append(j, i)
			addrs << a
		}
		k := n / 100
		mut sw := time.new_stopwatch()
		mut del_ms := 0.0
		if erase {
			for i in 0 .. k {
				assert jr181_delete(j, addrs[i * 100]) == 'true'
			}
			del_ms = f64(sw.elapsed().microseconds()) / 1000.0 / f64(k)
		}
		sw.restart()
		for i in 0 .. k {
			jr181_append(j, i * 100 + 1)
		}
		app_ms := f64(sw.elapsed().microseconds()) / 1000.0
		sw.restart()
		mut gone := 0
		for q in 1 .. n + k + 1 {
			if jr181_reads(j, q) == '-' {
				gone++
			}
		}
		read_ms := f64(sw.elapsed().microseconds()) / 1000.0
		println('CO-181 lane=${lane} n=${n} erasures=${if erase { k } else { 0 }}: delete ${del_ms:.3f} ms each; ${k} appends of ${if erase { 'deleted' } else { 'live' }} payloads ${app_ms:.2f} ms; read all ${n + k} entries ${read_ms:.1f} ms (${gone} erased)')
		assert gone == if erase { k } else { 0 }
		jr181_close(j)
	}
}

fn test_the_cost_with_erasures_at_three_sizes() {
	for n in [1000, 4000, 16000] {
		jr181_cost(n, true)
	}
}

// ── step 2 (RULING 2): the documents mode ────────────────────────────────────────────────

// file:// with the run store off, across a reopen: the deleted sequence stays erased after
// P is put back by the second append, which reads P; a second delete covers it too
fn test_the_documents_mode_keeps_the_deleted_sequence_erased_across_a_reopen() {
	root := jr181_root('docs')
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jr181_open(url, false)
	x, _ := jr181_append(j, 1)
	jr181_append(j, 2)
	assert jr181_delete(j, x) == 'true'
	x2, e3 := jr181_append(j, 1)
	assert e3 == '' && x2 == x
	sid := jr181_sid(j)
	jr181_close(j)
	jrn_run_dir_drop(sid)
	j2 := jr181_open(url, false)
	s1 := jr181_reads(j2, 1)
	s3 := jr181_reads(j2, 3)
	v := jr181_verify(j2)
	println('RA-181 docs reopen: seq1=${s1} seq2=${jr181_reads(j2, 2)} seq3=${s3} verify valid=${jrn_entry_attr(v,
		'valid')}')
	assert s1 == '-', 'the documents mode: the deleted sequence stays erased after the reopen'
	assert s3 != '-', 'the documents mode: the second append reads P after the reopen'
	assert jrn_entry_attr(v, 'valid') == 'true', 'verify: ${render_canonical(cx.mk_element(v))}'
	assert jr181_delete(j2, x) == 'true'
	assert jr181_reads(j2, 3) == '-' && jr181_reads(j2, 1) == '-'
	jr181_close(j2)
}

// bar 5 for the documents mode: the same rows with the run store off (a delete reads the
// document's root and the stream heads; a read asks the erasure only once the store holds one)
fn test_the_documents_mode_cost_with_erasures_at_three_sizes() {
	for n in [1000, 4000, 16000] {
		jr181_cost(n, false)
	}
}

// JUDGED design-store151p 15:55 (1): the addresses-only list is written in the new form at
// the load that settles it — an append of P after the upgrade with NO delete before the next
// open (and before a reload of the run directory in this process) still reads P
fn test_a_settled_list_is_written_before_the_next_load() {
	root := jr181_root('settle')
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jr181_open(url, true)
	x, _ := jr181_append(j, 1)
	jr181_append(j, 2)
	assert jr181_delete(j, x) == 'true'
	sid := jr181_sid(j)
	old := (cx.parse('[jrn-erased [p a="${x}"]]') or { panic('parse') }).elements[0]
	h, _ := jrn_store_put_doc_err(sid, old)
	assert h != ''
	if e := jrn_store_set_alias(sid, jrun_erased_alias, h) {
		assert false, 'the old list alias: ${render_canonical(e)}'
	}
	jr181_close(j)
	jrn_run_dir_drop(sid)
	j2 := jr181_open(url, true)
	assert jr181_reads(j2, 1) == '-'
	x2, _ := jr181_append(j2, 1) // seq 3, no delete after it
	assert x2 == x
	assert jr181_reads(j2, 3) != '-'
	// a reload of the run directory in this process
	sid2 := jr181_sid(j2)
	jrn_run_dir_drop(sid2)
	r1 := jr181_reads(j2, 1)
	r3 := jr181_reads(j2, 3)
	println('RA-181 settle: after a same-process reload seq1=${r1} seq3=${r3}')
	assert r1 == '-' && r3 != '-', 'a reload settled the old list again over the append: seq1=${r1} seq3=${r3}'
	jr181_close(j2)
	jrn_run_dir_drop(sid2)
	j3 := jr181_open(url, true)
	s1 := jr181_reads(j3, 1)
	s3 := jr181_reads(j3, 3)
	println('RA-181 settle: after the next open (no delete between) seq1=${s1} seq3=${s3}')
	assert s1 == '-', 'seq 1 stays erased'
	assert s3 != '-', 'the acknowledged append after the upgrade reads erased at the next open: seq3=${s3}'
	jr181_close(j3)
}

// JUDGED design-store151p 15:55 (3): a delete that cannot read a run it has to read raises
// (it does not answer false and leave the payload to a reader served it later)
fn test_a_delete_that_cannot_read_a_run_raises() {
	root := jr181_root('unread')
	g_jrun_seal_bytes = 4 * 1024
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jr181_open(url, true)
	mut x := ''
	for i in 1 .. 121 {
		a, _ := jr181_append(j, if i == 3 { 3 } else { 1000 + i })
		if i == 3 {
			x = a
		}
	}
	sid := jr181_sid(j)
	_, key0 := jr181_sealed_frame(sid, 3) or { panic('seq 3 is not in a sealed run') }
	mut ms := store_lookup(sid) or { panic('store') }
	store_delete_local(mut ms, key0)
	jrn_run_dir_drop(sid)
	d := jr181_delete(j, x)
	println('RA-181 unreadable run: delete-doc answers ${d}')
	assert d != 'false' && d != 'true', 'a delete that could not read the run of seq 3 answered ${d}'
	jr181_close(j)
}

// ── PRE-READ design-store151q (https://github.com/cx-home/cx-platform-store/issues/181#issuecomment-7601017118) ──

// jr181_list_text — the erased list document's text ('' when the store names none)
fn jr181_list_text(sid int) string {
	h := jrn_store_get_alias(sid, jrun_erased_alias) or { return '' }
	if h == '' {
		return ''
	}
	return jrn_store_get_doc_text(sid, h) or { '' }
}

// (S1-4): a position one past its stream's newest seq (a frame a failed flush took back,
// the back-out's rewrite lost) comes back to that seq at the load — the append made at the
// seq it named reads P. Red before the change: the position covers the new append.
fn test_a_position_past_the_newest_seq_comes_back_at_the_load() {
	root := jr181_root('past')
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jr181_open(url, true)
	x, _ := jr181_append(j, 1)
	jr181_append(j, 2)
	assert jr181_delete(j, x) == 'true'
	sid := jr181_sid(j)
	text := jr181_list_text(sid)
	assert text.contains("q='1'") || text.contains('q="1"') || text.contains('q=1]'), 'the list names seq 1: ${text}'
	// the list as a lost back-out leaves it: X's position at seq 3, one past the head (2)
	past := text.replace("q='1'", "q='3'").replace('q="1"', 'q="3"').replace('q=1]', 'q=3]')
	pd := (cx.parse(past) or { panic('parse ${past}') }).elements[0]
	h, _ := jrn_store_put_doc_err(sid, pd)
	assert h != ''
	if e := jrn_store_set_alias(sid, jrun_erased_alias, h) {
		assert false, 'the list alias: ${render_canonical(e)}'
	}
	jr181_close(j)
	jrn_run_dir_drop(sid)
	j2 := jr181_open(url, true)
	x2, e3 := jr181_append(j2, 1) // seq 3
	assert e3 == '' && x2 == x
	s1 := jr181_reads(j2, 1)
	s3 := jr181_reads(j2, 3)
	println('RA-181 S1-4 past the head: seq1=${s1} seq3=${s3} list after the load: ${jr181_list_text(jr181_sid(j2)).len} bytes')
	assert s1 == '-', 'seq 1 stays erased'
	assert s3 != '-', 'a position one past the head erased the append made at that seq: seq3=${s3}'
	jr181_close(j2)
	jrn_run_dir_drop(sid)
	j3 := jr181_open(url, true)
	assert jr181_reads(j3, 3) != '-' && jr181_reads(j3, 1) == '-', 'after the next open'
	jr181_close(j3)
}

// (S2-1): the erasure is durable before the document goes — a delete whose erasure write
// fails raises and leaves the document; the retried delete erases seq 1 for good, across a
// reopen, after P is put back (file://, the run store off: mem:// does not write the list)
fn test_a_delete_whose_erasure_write_fails_leaves_the_document() {
	root := jr181_root('wfail')
	defer {
		g_jrun_erase_write_fail = false
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jr181_open(url, false)
	x, _ := jr181_append(j, 1)
	jr181_append(j, 2)
	g_jrun_erase_write_fail = true
	d1 := jr181_delete(j, x)
	g_jrun_erase_write_fail = false
	r1 := jr181_reads(j, 1)
	println('RA-181 S2-1 erasure write fails: delete-doc answers ${d1}; seq1=${r1}')
	assert d1 != 'true', 'a delete whose erasure could not be written answered true'
	assert r1 != '-', 'the document went although its erasure was not written'
	assert jr181_delete(j, x) == 'true', 'the retried delete'
	x2, e3 := jr181_append(j, 1)
	assert e3 == '' && x2 == x
	sid := jr181_sid(j)
	jr181_close(j)
	jrn_run_dir_drop(sid)
	j2 := jr181_open(url, false)
	s1 := jr181_reads(j2, 1)
	s3 := jr181_reads(j2, 3)
	println('RA-181 S2-1 after the retry and a reopen: seq1=${s1} seq3=${s3}')
	assert s1 == '-', 'seq 1 reads P again after the retried delete and a reopen'
	assert s3 != '-'
	jr181_close(j2)
}

fn jr181_append_s(j cx.Node, i int, stream string) string {
	ev := (cx.parse('[fact n=${i} k="w${i}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('g')), cx.mk_entry('stream', cx.mk_string(stream))])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${i}: ${err}') }
	assert r.is_element(), 'append ${i}: ${render_canonical(r)}'
	return jrn_entry_attr(r.element(), 'payload')
}

// (S2-2): one erasure record per address, not per stream — 16,000 appends spread over
// 1 / 1,000 / 16,000 streams, 1,000 addresses deleted: the time of a delete and the list's
// bytes after the last (file://, printed CO-181 streams=)
fn jr181_streams_cost(streams int, n int, k int, lane bool) int {
	root := jr181_root('sc${streams}${lane}')
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	j := jr181_open('file://${root}/s', lane)
	mut addrs := []string{cap: n}
	for i in 0 .. n {
		addrs << jr181_append_s(j, i, 's${i % streams}')
	}
	mut sw := time.new_stopwatch()
	for i in 0 .. k {
		d := jr181_delete(j, addrs[i * (n / k)])
		assert d == 'true', 'delete ${i}: ${d}'
	}
	del_ms := f64(sw.elapsed().microseconds()) / 1000.0 / f64(k)
	bytes := jr181_list_text(jr181_sid(j)).len
	println('CO-181 streams=${streams} lane=${lane} appends=${n} deleted=${k}: delete ${del_ms:.3f} ms each; the erased list ${bytes} bytes (${bytes / k} per address)')
	jr181_close(j)
	return bytes
}

// the PRE-READ's row (16,000 appends over 1 / 1,000 / 16,000 streams, 1,000 deleted) runs
// with CX_TEST_181_STREAMS_COST=1 (about 12 minutes on file://); by default the same shape at
// a tenth (1,600 appends over 1 / 100 / 1,600 streams, 100 deleted)
fn test_the_erasure_cost_at_one_thousand_and_sixteen_thousand_streams() {
	// https://github.com/cx-home/cx-platform-store/issues/178: the store's flush path runs
	// whole, the device flush is not made (cxstore.sync_device_off) — this case asserts the erased list's bytes, not the device; its printed delete times are the store's own, without the device wait
	cxstore.sync_device_off(true)
	defer {
		cxstore.sync_device_off(false)
	}
	full := os.getenv('CX_TEST_181_STREAMS_COST') == '1'
	n := if full { 16000 } else { 1600 }
	k := if full { 1000 } else { 100 }
	for lane in [true, false] {
		mut b := []int{}
		for s in [1, n / 16, n] {
			b << jr181_streams_cost(s, n, k, lane)
		}
		assert b[2] <= b[0] * 2 + 4096, 'lane=${lane}: the list grows with the streams: ${b}'
	}
}

// PRE-READ 2 design-store151q (S2-4): every delete of a document that is not a journal's own
// in a store that holds a journal records an erasure — the time of a delete with 1,000 /
// 4,000 / 16,000 addresses already deleted (the run store off, file://; with
// CX_TEST_181_DELETED_COST=1, else a tenth), and the erased list's bytes (printed CO-181 S2-4)
fn test_the_delete_time_with_many_addresses_already_deleted() {
	// https://github.com/cx-home/cx-platform-store/issues/178: the store's flush path runs
	// whole, the device flush is not made (cxstore.sync_device_off) — this case asserts the reads after a reload and an open, not the device; its printed times are the store's own, without the device wait
	cxstore.sync_device_off(true)
	defer {
		cxstore.sync_device_off(false)
	}
	full := os.getenv('CX_TEST_181_DELETED_COST') == '1'
	levels := if full { [1000, 4000, 16000] } else { [100, 400, 1600] }
	root := jr181_root('many')
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	mut j := jr181_open(url, false)
	total := levels.last() + 100
	mut addrs := []string{cap: total}
	for i in 0 .. total {
		a, e := jr181_append(j, 100000 + i)
		assert e == '', e
		addrs << a
	}
	mut sid := jr181_sid(j)
	mut done := 0
	mut each := []f64{}
	for l in levels {
		for done < l {
			assert jr181_delete(j, addrs[done]) == 'true'
			done++
		}
		mut sw := time.new_stopwatch()
		for i in 0 .. 100 {
			assert jr181_delete(j, addrs[done + i]) == 'true'
		}
		ms := f64(sw.elapsed().microseconds()) / 1000.0 / 100.0
		done += 100
		each << ms
		println('CO-181 S2-4 lane=false already deleted=${l}: delete ${ms:.3f} ms each (next 100); the erased list ${jr181_list_text(sid).len} bytes')
		// (S2-6): a same-process reload of the run directory, then a close and an open, each
		// timed to its first read (the deleted seq 1 reads erased after both)
		sw.restart()
		jrn_run_dir_drop(sid)
		r1 := jr181_reads(j, 1)
		reload_ms := f64(sw.elapsed().microseconds()) / 1000.0
		jr181_close(j)
		jrn_run_dir_drop(sid)
		sw.restart()
		j = jr181_open(url, false)
		r2 := jr181_reads(j, 1)
		open_ms := f64(sw.elapsed().microseconds()) / 1000.0
		sid = jr181_sid(j)
		println('CO-181 S2-6 lane=false already deleted=${l + 100}: reload + first read ${reload_ms:.2f} ms; open + first read ${open_ms:.2f} ms')
		assert r1 == '-' && r2 == '-', 'seq 1 after the reload ${r1}, after the open ${r2}'
	}
	jr181_close(j)
	println('CO-181 S2-4 growth: ${each[2] / each[0]:.2f}x from ${levels[0]} to ${levels[2]} deleted')
}
