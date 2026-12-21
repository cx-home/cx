module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import time

// https://github.com/cx-home/cx-platform-store/issues/223 done-when 3: the kept 32,000,000-record
// store of design-store197h's growth read (store-0000.cxpack 2,249,966,203 B) opens and every
// record reads back equal to the row's generator (journal_run_seal_bg_rows_186_test.v s197_text:
// record k = [delta op=:create identity="acct-k" [record [id "acct-k"] [amount (k*37)%10000]]]).
// Run on a COPY (cp -c) only: CX_S223_DIR=<the copy's store dir>, CX_S223_OUT=<result file>
// (a passing test prints nothing). CX_S223_APPEND=<n> then appends n more records of the same
// generator, closes, reopens and reads every record back again (a fold may take pack 0 as a
// source: the fold's source offsets past 2 GiB). Unset CX_S223_DIR: the test is skipped.
// Red (store main fc06a08e): the open fails, E_STORE_INTEGRITY_MISMATCH ... pack too small.

fn s223_text(k int) string {
	return '[delta op=:create identity="acct-${k}" [record [id "acct-${k}"] [amount ${(k * 37) % 10000}]]]'
}

fn s223_out(path string, line string) {
	mut f := os.open_append(path) or { return }
	f.writeln('${time.now().format_ss()} ${line}') or {}
	f.close()
}

fn s223_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url),
		cx.mk_string('acme')]) or { cx.mk_string('open failed: ${err.msg()}') }
	return j
}

// s223_read_back answers (last seq, records unequal or missing) of the open journal `j`
fn s223_read_back(j cx.Node, out string) (int, int) {
	jj, _, _ := jrn_get_open(j)
	first, last := jrn_run_span(jj.store_id, 'acme', '')
	s223_out(out, 'span first=${first} last=${last}')
	mut bad := 0
	mut shown := 0
	t0 := time.sys_mono_now()
	for k in 1 .. last + 1 {
		want := render_canonical((cx.parse(s223_text(k)) or { panic('parse') }).elements[0])
		got, _ := jrn_run_payload_at(jj.store_id, 'acme', '', k) or {
			bad++
			if shown < 10 {
				s223_out(out, 'MISSING seq ${k}')
				shown++
			}
			continue
		}
		mut ok := got == want
		if !ok {
			// the payload may be stored in another text form of the same event
			if d := cx.parse(got) {
				if d.elements.len > 0 {
					ok = render_canonical(d.elements[0]) == want
				}
			}
		}
		if !ok {
			bad++
			if shown < 10 {
				s223_out(out, 'UNEQUAL seq ${k}: got ${got#[..200]} want ${want}')
				shown++
			}
		}
		if k % 4000000 == 0 {
			secs := f64(time.sys_mono_now() - t0) / 1e9
			s223_out(out, 'progress ${k} bad=${bad} ${secs:.0f} s')
		}
	}
	return last, bad
}

fn test_the_kept_32m_store_reads_back_223() {
	dir := os.getenv('CX_S223_DIR')
	if dir == '' {
		return
	}
	out := if os.getenv('CX_S223_OUT') != '' {
		os.getenv('CX_S223_OUT')
	} else {
		os.join_path(os.temp_dir(), 's223.out')
	}
	url := 'file://${dir}'
	j := s223_open(url)
	if is_err_value(j) || j.is_string() {
		s223_out(out, 'OPEN FAILED: ${render_canonical(j)}')
		assert false, 'open ${url}: ${render_canonical(j)}'
		return
	}
	last, bad := s223_read_back(j, out)
	s223_out(out, 'READ-BACK-223 records=${last} unequal_or_missing=${bad}')
	_ := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	assert bad == 0, '${bad} of ${last} records unequal or missing'
	n := os.getenv('CX_S223_APPEND').int()
	if n <= 0 {
		return
	}
	j2 := s223_open(url)
	assert !is_err_value(j2) && !j2.is_string(), 'reopen for the append: ${render_canonical(j2)}'
	mut k := last + 1
	for k <= last + n {
		mut evs := []cx.Node{}
		for m in 0 .. 1000 {
			if k + m > last + n {
				break
			}
			evs << (cx.parse(s223_text(k + m)) or { panic('parse') }).elements[0]
		}
		at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
			cx.mk_entry('authority', cx.mk_string('g'))])
		r := journal_stdlib_builtin('journal-append-all', [j2, store_seq(evs), at]) or {
			assert false, 'append at ${k}: ${err.msg()}'
			return
		}
		assert !is_err_value(r), 'append at ${k}: ${render_canonical(r)}'
		k += evs.len
	}
	_ := journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_null() }
	s223_out(out,
		'APPENDED ${n}; packs: ${os.ls(dir) or { []string{} }.filter(it.ends_with('.cxpack')).sorted().join(' ')}')
	j3 := s223_open(url)
	assert !is_err_value(j3) && !j3.is_string(), 'reopen after the append: ${render_canonical(j3)}'
	last3, bad3 := s223_read_back(j3, out)
	s223_out(out, 'READ-BACK-223-AFTER-APPEND records=${last3} unequal_or_missing=${bad3}')
	_ := journal_stdlib_builtin('journal-close', [j3]) or { cx.mk_null() }
	assert last3 == last + n && bad3 == 0, '${bad3} of ${last3} unequal or missing after the append'
}
