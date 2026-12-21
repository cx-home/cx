// vtest retry: 0
module store

// https://github.com/cx-home/cx-platform-store/issues/220 (RULED 12-17: store.md F6): a failed
// commit write under an append answers the store's CXER1116 E_STORE_WRITE_FAILED with the entry's
// seq= and held=true. The entry is in the open journal at that seq and is written with the next
// commit, or by the close; a caller must not append it again.
//   (1) laned and classic, at `background` and at the store's default: the sixth append's log
//       write fails (cxstore.fail_next_log_write): its answer, journal-head right after it (6),
//       the seventh ok, a reopen holds 7 (red: CXER4600, no seq=, no held=);
//   (2) the close with the fault still on answers the store's error, and a reopen verifies
//       (red: the close answered null and the entry was gone);
//   (3) the close once the fault is gone writes the entry: it answers null, a reopen holds 6;
//   (4) the document model's record log (document+file://), its file not writable for the sixth:
//       the same answer and head, and the seventh's commit writes both (red: the sixth's records
//       were dropped, and the reopened chain read seq-gap at 6);
//   (5) the same record log, the sixth's write cut off 40 bytes in (RLIMIT_FSIZE): the torn
//       part is cut back before the seventh, and a copy of the store taken before the close
//       reopens at 7 with no document record twice.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os
import time

fn cf220_open(url string, level string, lane bool) cx.Node {
	caps_set_all()
	g_jrn_run_lane = lane
	mut opts := []cx.MapEntry{}
	if level != '' {
		opts << cx.mk_entry('durability', cx.mk_string(level))
		opts << cx.mk_entry('flush-interval-ms', cx.mk_string('2'))
	}
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('tenant-17'),
		cx.mk_map(opts)]) or { panic('open ${url}') }
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn cf220_append(j cx.Node, stream string, i int) cx.Node {
	ev := (cx.parse('[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [amount ${i}]]]') or {
		panic('parse')
	}).elements[0]
	mut at := [cx.mk_entry('actor', cx.mk_string('service:sync')),
		cx.mk_entry('authority', cx.mk_string('binding:t'))]
	if stream != '' {
		at << cx.mk_entry('stream', cx.mk_string(stream))
	}
	return journal_stdlib_builtin('journal-append', [j, ev, cx.mk_map(at)]) or {
		panic('append ${i}')
	}
}

fn cf220_head(j cx.Node, stream string) string {
	mut args := [j]
	if stream != '' {
		args << cx.mk_string(stream)
	}
	h := journal_stdlib_builtin('journal-head', args) or { panic('head') }
	return if h.is_element() { jrn_entry_attr(h.element(), 'seq') } else { render_canonical(h) }
}

fn cf220_verify(url string, lane bool, stream string) string {
	j := cf220_open(url, '', lane)
	mut o := []cx.MapEntry{}
	if stream != '' {
		o << cx.mk_entry('stream', cx.mk_string(stream))
	}
	r := journal_stdlib_builtin('journal-verify', [j, cx.mk_map(o)]) or { panic('verify') }
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	return render_canonical(r)
}

struct Cf220Arm {
	name   string
	level  string
	lane   bool
	stream string
}

const cf220_arms = [
	Cf220Arm{'laned-background', 'background', true, ''},
	Cf220Arm{'laned-default', '', true, ''},
	Cf220Arm{'laned-named', 'background', true, 'orders'},
	Cf220Arm{'classic-background', 'background', false, ''},
	Cf220Arm{'classic-default', '', false, ''},
	Cf220Arm{'classic-named', '', false, 'orders'},
]

fn cf220_root(name string) string {
	root := os.join_path(os.temp_dir(), 'cx_cf220_${name}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

// cf220_five — five appends and the sixth with its log write failing: the journal, the answer
fn cf220_five(url string, a Cf220Arm) (cx.Node, cx.Node) {
	j := cf220_open(url, a.level, a.lane)
	for i in 1 .. 6 {
		r := cf220_append(j, a.stream, i)
		assert !is_err_value(r), '${a.name} append ${i}: ${render_canonical(r)}'
	}
	time.sleep(10 * time.millisecond) // a flusher pass: nothing staged
	cxstore.fail_next_log_write()
	return j, cf220_append(j, a.stream, 6)
}

fn cf220_is_held(r cx.Node, a Cf220Arm) {
	t := render_canonical(r)
	assert is_err_value(r), '${a.name}: the failed write answered ok: ${t}'
	assert jrn_err_code(r) == 'cx-err:CXER1116', '${a.name}: the code: ${t}'
	assert t.contains('E_STORE_WRITE_FAILED'), '${a.name}: ${t}'
	assert t.contains(' seq=6'), '${a.name}: no seq=6: ${t}'
	assert t.contains(' held=true'), '${a.name}: no held=true: ${t}'
	assert t.contains('written with the next commit'), '${a.name}: the message: ${t}'
}

fn test_a_failed_commit_under_an_append_answers_the_stores_error_with_seq_and_held_220() {
	defer {
		g_jrn_run_lane = false
	}
	for a in cf220_arms {
		root := cf220_root('a')
		url := 'file://${root}/s'
		j, r6 := cf220_five(url, a)
		h6 := cf220_head(j, a.stream)
		r7 := cf220_append(j, a.stream, 7)
		rc := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
		v := cf220_verify(url, a.lane, a.stream)
		eprintln('CF220 ${a.name}: sixth ${render_canonical(r6).replace(root, '<root>')} | head ${h6} | seventh err=${is_err_value(r7)} | reopen ${v.replace(root,
			'<root>')}')
		cf220_is_held(r6, a)
		assert h6 == '6', '${a.name}: journal-head after the error reads ${h6}'
		assert !is_err_value(r7), '${a.name}: the seventh: ${render_canonical(r7)}'
		assert !is_err_value(rc), '${a.name}: the close: ${render_canonical(rc)}'
		assert v.contains('valid=true') && v.contains('checked-to=7'), '${a.name}: reopen: ${v}'
		os.rmdir_all(root) or {}
	}
}

fn test_a_close_with_the_fault_still_on_answers_the_error_220() {
	defer {
		g_jrn_run_lane = false
	}
	for a in cf220_arms {
		root := cf220_root('b')
		url := 'file://${root}/s'
		j, r6 := cf220_five(url, a)
		cf220_is_held(r6, a)
		cxstore.fail_next_log_write()
		rc := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
		g_pack_fail_write = 0
		v := cf220_verify(url, a.lane, a.stream)
		eprintln('CF220 ${a.name}: close, fault on ${render_canonical(rc).replace(root, '<root>')} | reopen ${v.replace(root,
			'<root>')}')
		assert is_err_value(rc), '${a.name}: the close answered ${render_canonical(rc)} for an entry it did not write'
		assert jrn_err_code(rc) == 'cx-err:CXER1116', '${a.name}: the close: ${render_canonical(rc)}'
		assert v.contains('valid=true')
			&& (v.contains('checked-to=5') || v.contains('checked-to=6')), '${a.name}: reopen: ${v}'
		os.rmdir_all(root) or {}
	}
}

fn test_a_close_once_the_fault_is_gone_writes_the_held_entry_220() {
	defer {
		g_jrn_run_lane = false
	}
	for a in cf220_arms {
		root := cf220_root('c')
		url := 'file://${root}/s'
		j, r6 := cf220_five(url, a)
		cf220_is_held(r6, a)
		rc := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
		v := cf220_verify(url, a.lane, a.stream)
		eprintln('CF220 ${a.name}: close, fault gone ${render_canonical(rc)} | reopen ${v.replace(root,
			'<root>')}')
		assert !is_err_value(rc), '${a.name}: the close: ${render_canonical(rc)}'
		assert v.contains('valid=true') && v.contains('checked-to=6'), '${a.name}: reopen: ${v}'
		os.rmdir_all(root) or {}
	}
}

fn test_the_document_models_record_log_keeps_the_held_entry_220() {
	defer {
		g_jrn_run_lane = false
	}
	$if windows {
		return
	}
	a := Cf220Arm{'document', '', false, ''}
	for n in [7, 6] {
		root := cf220_root('d')
		url := 'document+file://${root}/s'
		j := cf220_open(url, '', false)
		for i in 1 .. 6 {
			r := cf220_append(j, '', i)
			assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
		}
		jj, _, _ := jrn_get_open(j)
		mut ms := store_lookup(jj.store_id) or { panic('store') }
		assert ms.backend == 'file', ms.backend
		idx := os.join_path(ms.root, store_index_name)
		ms.rec_log.close()
		os.chmod(idx, 0o444) or { panic(err) }
		r6 := cf220_append(j, '', 6)
		h6 := cf220_head(j, '')
		os.chmod(idx, 0o644) or { panic(err) }
		cf220_is_held(r6, a)
		assert h6 == '6', 'journal-head after the error reads ${h6}'
		if n == 7 {
			// a put outside any scope, then the next append
			d := (cx.parse('[keep [x 1]]') or { panic('parse') }).elements[0]
			store_stdlib_builtin('store-put-doc', [jrn_store_handle(jj.store_id), d]) or {
				panic('put')
			}
			r7 := cf220_append(j, '', 7)
			assert !is_err_value(r7), 'the seventh: ${render_canonical(r7)}'
		}
		rc := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
		v := cf220_verify(url, false, '')
		eprintln('CF220 document ${n}: close ${render_canonical(rc)} | reopen ${v}')
		assert !is_err_value(rc), 'the close: ${render_canonical(rc)}'
		assert v.contains('valid=true') && v.contains('checked-to=${n}'), 'reopen: ${v}'
		os.rmdir_all(root) or {}
	}
}

fn C.setrlimit(resource i32, rlp voidptr) i32

// cf220_file_limit — no file of this process grows past `n` bytes (0: no limit); a write that
// crosses it is short, then fails (EFBIG). Nothing prints while it is on.
fn cf220_file_limit(n u64) {
	$if !windows {
		os.signal_ignore(.xfsz)
		mut rl := [2]u64{}
		assert C.getrlimit(i32(C.RLIMIT_FSIZE), voidptr(&rl[0])) == 0
		rl[0] = if n == 0 { rl[1] } else { n }
		assert C.setrlimit(i32(C.RLIMIT_FSIZE), voidptr(&rl[0])) == 0
	}
}

fn test_a_record_log_write_cut_off_part_way_is_cut_back_220() {
	defer {
		g_jrn_run_lane = false
	}
	$if windows {
		return
	}
	a := Cf220Arm{'document-short', '', false, ''}
	root := cf220_root('p')
	j := cf220_open('document+file://${root}/s', '', false)
	for i in 1 .. 6 {
		r := cf220_append(j, '', i)
		assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
	}
	jj, _, _ := jrn_get_open(j)
	ms := store_lookup(jj.store_id) or { panic('store') }
	idx := os.join_path(ms.root, store_index_name)
	s5 := os.file_size(idx)
	cf220_file_limit(s5 + 40)
	r6 := cf220_append(j, '', 6)
	s6 := os.file_size(idx)
	h6 := cf220_head(j, '')
	cf220_file_limit(0)
	cf220_is_held(r6, a)
	assert h6 == '6', 'journal-head after the error reads ${h6}'
	r7 := cf220_append(j, '', 7)
	assert !is_err_value(r7), 'the seventh: ${render_canonical(r7)}'
	// the log as a crash here would leave it
	os.cp_all('${root}/s', '${root}/c', true) or { panic(err) }
	lines := os.read_lines(idx) or { panic(err) }
	mut seen := map[string]bool{}
	for l in lines {
		if l.starts_with('D\t') { // a document record's head line
			assert l !in seen, 'a record twice: ${l}'
			seen[l] = true
		}
	}
	assert seen.len >= 7, 'document records in the log: ${seen.len}'
	v := cf220_verify('document+file://${root}/c', false, '')
	rc := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	w := cf220_verify('document+file://${root}/s', false, '')
	eprintln('CF220 short write: index ${s5} B, after the cut-off sixth ${s6} B, ${seen.len} document records | copy ${v} | closed ${w}')
	assert !is_err_value(rc), 'the close: ${render_canonical(rc)}'
	assert v.contains('valid=true') && v.contains('checked-to=7'), 'the copy: ${v}'
	assert w.contains('valid=true') && w.contains('checked-to=7'), 'reopen: ${w}'
	os.rmdir_all(root) or {}
}
