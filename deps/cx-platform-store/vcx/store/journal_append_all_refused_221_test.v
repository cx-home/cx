// vtest retry: 0
module store

// https://github.com/cx-home/cx-platform-store/issues/221 (journal.md 3.2: append-all is all or
// nothing; "a store refusal or a failed flush while the batch is written leaves none of it"): an
// append-all whose commit write fails answers E_JOURNAL_OPEN_FAILED and is DROPPED for real — its
// bytes do not reach the log with the next commit or the close. Every other staged write stays:
//   (1) laned and classic, file://: five appends, the batch 6..7 with its log write failing
//       (cxstore.fail_next_log_write), then one append to another stream; a reopen verifies the
//       stream to 5 (red: the next commit wrote the refused batch, the reopen read 7);
//   (2) the same with the sixth (a single append) held by a failed write before the batch:
//       the sixth stays, the batch 7..8 goes — a reopen verifies to 6 (red: 5, or 8);
//   (3) the same batch again after the refusal: one copy, a reopen at 7;
//   (4) the document model's record log (document+file://), its file not writable for the
//       batch: one append after it is seq 6 and a reopen verifies to 6 (red: 8).
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os
import time

fn cf221_open(url string, level string, lane bool) cx.Node {
	caps_set_all()
	g_jrn_run_lane = lane
	mut opts := []cx.MapEntry{}
	if level != '' {
		opts << cx.mk_entry('durability', cx.mk_string(level))
		opts << cx.mk_entry('flush-interval-ms', cx.mk_string('2'))
	}
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('tenant-21'),
		cx.mk_map(opts)]) or { panic('open ${url}') }
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn cf221_attrs(stream string) []cx.MapEntry {
	mut at := [cx.mk_entry('actor', cx.mk_string('service:sync')),
		cx.mk_entry('authority', cx.mk_string('binding:t'))]
	if stream != '' {
		at << cx.mk_entry('stream', cx.mk_string(stream))
	}
	return at
}

fn cf221_event(i int) cx.Node {
	return (cx.parse('[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [amount ${i}]]]') or {
		panic('parse')
	}).elements[0]
}

fn cf221_append(j cx.Node, stream string, i int) cx.Node {
	return journal_stdlib_builtin('journal-append', [j, cf221_event(i), cx.mk_map(cf221_attrs(stream))]) or {
		panic('append ${i}')
	}
}

fn cf221_append_all(j cx.Node, stream string, from int, n int) cx.Node {
	mut evs := []cx.Node{}
	for i in from .. from + n {
		evs << cf221_event(i)
	}
	return journal_stdlib_builtin('journal-append-all', [j, store_seq(evs),
		cx.mk_map(cf221_attrs(stream))]) or { panic('append-all ${from}') }
}

fn cf221_head(j cx.Node, stream string) string {
	mut args := [j]
	if stream != '' {
		args << cx.mk_string(stream)
	}
	h := journal_stdlib_builtin('journal-head', args) or { panic('head') }
	return if h.is_element() { jrn_entry_attr(h.element(), 'seq') } else { render_canonical(h) }
}

fn cf221_verify(url string, lane bool, stream string) string {
	j := cf221_open(url, '', lane)
	mut o := []cx.MapEntry{}
	if stream != '' {
		o << cx.mk_entry('stream', cx.mk_string(stream))
	}
	r := journal_stdlib_builtin('journal-verify', [j, cx.mk_map(o)]) or { panic('verify') }
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	return render_canonical(r)
}

fn cf221_root(name string) string {
	root := os.join_path(os.temp_dir(), 'cx_cf221_${name}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	return root
}

struct Cf221Arm {
	name   string
	level  string
	lane   bool
	stream string
}

const cf221_arms = [
	Cf221Arm{'laned-background-named', 'background', true, 'orders'},
	Cf221Arm{'laned-default-named', '', true, 'orders'},
	Cf221Arm{'laned-background-default', 'background', true, ''},
	Cf221Arm{'classic-background-named', 'background', false, 'orders'},
	Cf221Arm{'classic-default-named', '', false, 'orders'},
]

// cf221_five — the journal with five appends on the arm's stream, the flusher idle
fn cf221_five(url string, a Cf221Arm) cx.Node {
	j := cf221_open(url, a.level, a.lane)
	for i in 1 .. 6 {
		r := cf221_append(j, a.stream, i)
		assert !is_err_value(r), '${a.name} append ${i}: ${render_canonical(r)}'
	}
	time.sleep(10 * time.millisecond)
	return j
}

fn cf221_is_refused(r cx.Node, a Cf221Arm, from int, to int) {
	t := render_canonical(r)
	assert is_err_value(r), '${a.name}: the failed batch answered ok: ${t}'
	assert t.contains('E_JOURNAL_OPEN_FAILED'), '${a.name}: ${t}'
	assert t.contains('at seq ${from}..${to}'), '${a.name}: ${t}'
	assert !t.contains('held=true'), '${a.name}: a dropped batch is not held: ${t}'
}

fn test_a_refused_append_all_does_not_reach_the_log_with_the_next_commit_221() {
	defer {
		g_jrn_run_lane = false
	}
	for a in cf221_arms {
		root := cf221_root('a')
		url := 'file://${root}/s'
		j := cf221_five(url, a)
		cxstore.fail_next_log_write()
		ra := cf221_append_all(j, a.stream, 6, 2)
		h := cf221_head(j, a.stream)
		other := if a.stream == '' { 'other' } else { '' }
		ro := cf221_append(j, other, 1)
		rc := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
		v := cf221_verify(url, a.lane, a.stream)
		eprintln('CF221 ${a.name}: batch ${render_canonical(ra).replace(root, '<root>')} | head ${h} | other err=${is_err_value(ro)} | close ${render_canonical(rc)} | reopen ${v}')
		cf221_is_refused(ra, a, 6, 7)
		assert h == '5', '${a.name}: journal-head after the refusal reads ${h}'
		assert !is_err_value(ro), '${a.name}: the other append: ${render_canonical(ro)}'
		assert !is_err_value(rc), '${a.name}: the close: ${render_canonical(rc)}'
		assert v.contains('valid=true') && v.contains('checked-to=5'), '${a.name}: reopen: ${v}'
		vo := cf221_verify(url, a.lane, other)
		assert vo.contains('valid=true'), '${a.name}: the other stream: ${vo}'
		os.rmdir_all(root) or {}
	}
}

fn test_a_held_single_append_stays_when_the_batch_after_it_is_refused_221() {
	defer {
		g_jrn_run_lane = false
	}
	for a in cf221_arms {
		root := cf221_root('h')
		url := 'file://${root}/s'
		j := cf221_five(url, a)
		cxstore.fail_next_log_write()
		r6 := cf221_append(j, a.stream, 6)
		cxstore.fail_next_log_write()
		ra := cf221_append_all(j, a.stream, 7, 2)
		h := cf221_head(j, a.stream)
		rc := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
		v := cf221_verify(url, a.lane, a.stream)
		eprintln('CF221 held ${a.name}: sixth ${render_canonical(r6).replace(root, '<root>')} | batch ${render_canonical(ra).replace(root,
			'<root>')} | head ${h} | close ${render_canonical(rc)} | reopen ${v}')
		assert render_canonical(r6).contains('held=true'), '${a.name}: the sixth: ${render_canonical(r6)}'
		cf221_is_refused(ra, a, 7, 8)
		assert h == '6', '${a.name}: journal-head after the refusal reads ${h}'
		assert !is_err_value(rc), '${a.name}: the close: ${render_canonical(rc)}'
		assert v.contains('valid=true') && v.contains('checked-to=6'), '${a.name}: reopen: ${v}'
		os.rmdir_all(root) or {}
	}
}

fn test_the_same_batch_again_after_a_refusal_is_written_once_221() {
	defer {
		g_jrn_run_lane = false
	}
	for a in cf221_arms {
		root := cf221_root('r')
		url := 'file://${root}/s'
		j := cf221_five(url, a)
		cxstore.fail_next_log_write()
		ra := cf221_append_all(j, a.stream, 6, 2)
		rb := cf221_append_all(j, a.stream, 6, 2)
		h := cf221_head(j, a.stream)
		rc := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
		v := cf221_verify(url, a.lane, a.stream)
		eprintln('CF221 retry ${a.name}: second err=${is_err_value(rb)} | head ${h} | reopen ${v}')
		cf221_is_refused(ra, a, 6, 7)
		assert !is_err_value(rb), '${a.name}: the retry: ${render_canonical(rb)}'
		assert h == '7', '${a.name}: journal-head after the retry reads ${h}'
		assert !is_err_value(rc), '${a.name}: the close: ${render_canonical(rc)}'
		assert v.contains('valid=true') && v.contains('checked-to=7'), '${a.name}: reopen: ${v}'
		os.rmdir_all(root) or {}
	}
}

fn test_the_document_models_record_log_drops_a_refused_batch_221() {
	defer {
		g_jrn_run_lane = false
	}
	$if windows {
		return
	}
	a := Cf221Arm{'document', '', false, ''}
	root := cf221_root('d')
	url := 'document+file://${root}/s'
	j := cf221_open(url, '', false)
	for i in 1 .. 6 {
		r := cf221_append(j, '', i)
		assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
	}
	jj, _, _ := jrn_get_open(j)
	mut ms := store_lookup(jj.store_id) or { panic('store') }
	assert ms.backend == 'file', ms.backend
	idx := os.join_path(ms.root, store_index_name)
	ms.rec_log.close()
	os.chmod(idx, 0o444) or { panic(err) }
	ra := cf221_append_all(j, '', 6, 2)
	h := cf221_head(j, '')
	os.chmod(idx, 0o644) or { panic(err) }
	r6 := cf221_append(j, '', 6)
	rc := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	v := cf221_verify(url, false, '')
	eprintln('CF221 document: batch ${render_canonical(ra).replace(root, '<root>')} | head ${h} | next err=${is_err_value(r6)} | close ${render_canonical(rc)} | reopen ${v}')
	assert is_err_value(ra), 'the batch answered ok: ${render_canonical(ra)}'
	assert !render_canonical(ra).contains('held=true'), 'a dropped batch is not held: ${render_canonical(ra)}'
	assert h == '5', 'journal-head after the refusal reads ${h}'
	assert !is_err_value(r6), 'the next append: ${render_canonical(r6)}'
	assert !is_err_value(rc), 'the close: ${render_canonical(rc)}'
	assert v.contains('valid=true') && v.contains('checked-to=6'), 'reopen: ${v}'
	os.rmdir_all(root) or {}
	_ = a
}

// (5) design-store216e 12:08: between the batch's failed commit write and its take-back (the
// op-lock let go) another handle appends to the same stream, chained on the batch (its 8 on the
// batch's 7) — its commit fails too (held) or writes. Nothing is lost: the batch can no longer be
// taken out alone, so it is held whole (CXER1116 seq=6 held=true), and a reopen verifies to 8
// with every entry once (red: the take-back cut the other handle's entry out, or the reopen
// read a broken chain)
fn test_a_batch_another_handle_chained_on_is_held_whole_221() {
	defer {
		g_jrn_run_lane = false
		g_jrn_take_back_seam = JrnTakeBackSeam{}
	}
	for a in cf221_arms {
		for fail in [true, false] {
			root := cf221_root('s')
			url := 'file://${root}/s'
			j := cf221_five(url, a)
			jb := cf221_open(url, a.level, a.lane)
			g_jrn_take_back_seam = JrnTakeBackSeam{
				on:   true
				fail: fail
				j:    jb
				ev:   cf221_event(8)
				at:   cx.mk_map(cf221_attrs(a.stream))
			}
			cxstore.fail_next_log_write()
			ra := cf221_append_all(j, a.stream, 6, 2)
			rb := g_jrn_take_back_seam.out
			ran := !g_jrn_take_back_seam.on
			g_jrn_take_back_seam = JrnTakeBackSeam{}
			h := cf221_head(j, a.stream)
			rcb := journal_stdlib_builtin('journal-close', [jb]) or { cx.mk_null() }
			rc := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
			v := cf221_verify(url, a.lane, a.stream)
			tb := render_canonical(rb)
			ta := render_canonical(ra)
			eprintln('CF221 seam ${a.name} fail=${fail}: ran=${ran} | batch ${ta.replace(root,
				'<root>')} | other ${tb.replace(root, '<root>')} | head ${h} | close ${render_canonical(rcb)} ${render_canonical(rc)} | reopen ${v}')
			assert ran, '${a.name}: the seam did not run'
			assert is_err_value(ra) && jrn_err_code(ra) == 'cx-err:CXER1116', '${a.name} fail=${fail}: the batch: ${ta}'
			assert ta.contains(' seq=6') && ta.contains(' held=true'), '${a.name} fail=${fail}: the batch: ${ta}'
			if fail {
				assert tb.contains(' seq=8') && tb.contains(' held=true'), '${a.name}: the other: ${tb}'
			} else {
				assert !is_err_value(rb), '${a.name}: the other: ${tb}'
			}
			assert h == '8', '${a.name} fail=${fail}: journal-head reads ${h}'
			assert !is_err_value(rcb) && !is_err_value(rc), '${a.name} fail=${fail}: the closes'
			assert v.contains('valid=true') && v.contains('checked-to=8'), '${a.name} fail=${fail}: reopen: ${v}'
			os.rmdir_all(root) or {}
		}
	}
}

// (6) design-store216e 12:23, the second clause of journal.md 3.2's sentence ("or a flush already
// wrote it"): in the seam another handle appends to ANOTHER stream and its commit writes — that
// flush also writes whatever of the refused batch is still staged. Either the batch answers
// CXER4600 and a reopen verifies the stream to 5, or it answers CXER1116 seq=6 held=true and a
// reopen verifies to 7; never CXER4600 with 7 after the reopen
fn test_a_batch_a_flush_already_wrote_is_held_or_gone_221() {
	defer {
		g_jrn_run_lane = false
		g_jrn_take_back_seam = JrnTakeBackSeam{}
	}
	for a in cf221_arms {
		root := cf221_root('w')
		url := 'file://${root}/s'
		j := cf221_five(url, a)
		jb := cf221_open(url, a.level, a.lane)
		other := if a.stream == '' { 'other' } else { '' }
		g_jrn_take_back_seam = JrnTakeBackSeam{
			on: true
			j:  jb
			ev: cf221_event(1)
			at: cx.mk_map(cf221_attrs(other))
		}
		cxstore.fail_next_log_write()
		ra := cf221_append_all(j, a.stream, 6, 2)
		rb := g_jrn_take_back_seam.out
		ran := !g_jrn_take_back_seam.on
		g_jrn_take_back_seam = JrnTakeBackSeam{}
		h := cf221_head(j, a.stream)
		rcb := journal_stdlib_builtin('journal-close', [jb]) or { cx.mk_null() }
		rc := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
		v := cf221_verify(url, a.lane, a.stream)
		vo := cf221_verify(url, a.lane, other)
		ta := render_canonical(ra)
		eprintln('CF221 wrote ${a.name}: ran=${ran} | batch ${ta.replace(root, '<root>')} | other err=${is_err_value(rb)} | head ${h} | close ${render_canonical(rcb)} ${render_canonical(rc)} | reopen ${v} | other ${vo}')
		assert ran, '${a.name}: the seam did not run'
		assert !is_err_value(rb), '${a.name}: the other stream: ${render_canonical(rb)}'
		assert is_err_value(ra), '${a.name}: the batch answered ok: ${ta}'
		if jrn_err_code(ra) == 'cx-err:CXER1116' {
			assert ta.contains(' seq=6') && ta.contains(' held=true'), '${a.name}: ${ta}'
			assert h == '7', '${a.name}: held, journal-head reads ${h}'
			assert v.contains('valid=true') && v.contains('checked-to=7'), '${a.name}: held, reopen: ${v}'
		} else {
			assert ta.contains('E_JOURNAL_OPEN_FAILED'), '${a.name}: ${ta}'
			assert h == '5', '${a.name}: dropped, journal-head reads ${h}'
			assert v.contains('valid=true') && v.contains('checked-to=5'), '${a.name}: dropped, reopen: ${v}'
		}
		assert !is_err_value(rcb) && !is_err_value(rc), '${a.name}: the closes'
		assert vo.contains('valid=true') && vo.contains('checked-to=1'), '${a.name}: the other stream: ${vo}'
		os.rmdir_all(root) or {}
	}
}
