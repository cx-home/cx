module store

// cx-platform-store#151 piece P10 jrn-lane-default (RULING (DISPATCHER, DECIDE-1)
// 14:31 12-08 (2); RULED: JRNRUN-1): the run lane is the product default; the
// environment CX_JRN_RUN=0 switches it off for one release. Run this file twice:
// as is (the product default: the lane on) and under CX_JRN_RUN=0 (the lane off);
// each case reads the switch the process started with and asserts that form.
// No case here sets the lane by hand before its first appends.
//   (1) the product default: a fresh mem:// journal's appends take the lane (no
//       entry alias, the run directory holds them) — and every public read
//       (journal-read, journal-head, journal-verify) answers what an all-classic
//       twin answers, byte for byte;
//   (2) an old classic mem:// journal (written with the lane off) appended at the
//       default: its classic entries read as before, the new appends chain onto
//       its classic head, every read equals the all-classic twin's, and the chain
//       verifies;
//   (3) an old classic file:// store (written with the lane off, closed) reopened
//       at the default: it opens, reads, appends and verifies as the all-classic
//       twin does, byte for byte, before and after a second reopen;
//   (4) two writable opens of one file:// root (one live store, two store ids:
//       #628 same-root sharing) append in turn: one chain with no fork, each
//       handle reads the other's entries, the chain verifies, and its entries
//       equal an all-classic twin's (found on the lane-on suite:
//       store_journal_since_wait, the second handle appended at seq 1 again).
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

const jrd_lane_expected = os.getenv('CX_JRN_RUN') != '0'

fn jrd_open(url string) cx.Node {
	caps_set_all()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('tenant-1')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), render_canonical(j)
	return j
}

fn jrd_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

// jrd_append — one append with every input fixed (the clock too), so two
// journals given the same calls write the same entries
fn jrd_append(j cx.Node, i int, stream string) {
	mut at := [cx.mk_entry('actor', cx.mk_string('service:${i % 3}')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string(if i % 2 == 0 { 'none' } else { 'full' }))]
	if stream != '' {
		at << cx.mk_entry('stream', cx.mk_string(stream))
	}
	ev := (cx.parse('[delta op=:create identity="d-${i}" [record [id "d-${i}"] [n ${i}]]]') or {
		panic('parse')
	}).elements[0]
	opts := cx.mk_map([
		cx.mk_entry('clock', cx.mk_string('2026-12-08T15:${(i % 60):02}:${(i % 60):02}.${(i % 1000):03}Z')),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, cx.mk_map(at), opts]) or {
		panic('append ${i}')
	}
	assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
}

fn jrd_read(j cx.Node, seq int, stream string) string {
	r := journal_stdlib_builtin('journal-read', [j, cx.mk_int(seq), cx.mk_string(stream)]) or {
		return ''
	}
	t := render_canonical(r)
	return if t == '()' { '' } else { t }
}

fn jrd_head(j cx.Node, stream string) string {
	h := journal_stdlib_builtin('journal-head', [j, cx.mk_string(stream)]) or { return '' }
	return render_canonical(h)
}

fn jrd_valid(j cx.Node, stream string) bool {
	v := journal_stdlib_builtin('journal-verify', [j, cx.mk_map([
		cx.mk_entry('stream', cx.mk_string(stream)),
	])]) or { return false }
	return v.is_element() && jrn_entry_attr(v.element(), 'valid') == 'true'
}

fn jrd_entry_alias(j cx.Node, stream string, seq int) string {
	jr, _, _ := jrn_get_open(j)
	h, found, _ := jrn_store_get_alias_err(jr.store_id, jrn_entry_alias_s(jr.tenant, stream, seq))
	return if found { h } else { '' }
}

fn jrd_span(j cx.Node, stream string) (int, int) {
	jr, _, _ := jrn_get_open(j)
	return jrn_run_span(jr.store_id, jr.tenant, stream)
}

// the twin's arm: the lane off by hand for one call, the switch back as it was
fn jrd_open_classic(url string) cx.Node {
	was := g_jrn_run_lane
	g_jrn_run_lane = false
	j := jrd_open(url)
	g_jrn_run_lane = was
	return j
}

fn jrd_append_classic(j cx.Node, i int, stream string) {
	was := g_jrn_run_lane
	g_jrn_run_lane = false
	jrd_append(j, i, stream)
	g_jrn_run_lane = was
}

fn jrd_close_classic(j cx.Node) {
	was := g_jrn_run_lane
	g_jrn_run_lane = false
	jrd_close(j)
	g_jrn_run_lane = was
}

// jrd_same — every public read of `stream` on `got` equals `want`'s, 1..n
fn jrd_same(got cx.Node, want cx.Node, stream string, n int, what string) {
	for seq in 1 .. n + 1 {
		w := jrd_read(want, seq, stream)
		assert w != '', '${what} ${stream}: the classic twin reads no seq ${seq}'
		assert jrd_read(got, seq, stream) == w, '${what} ${stream} seq ${seq}:\n  got  ${jrd_read(got,
			seq, stream)}\n  want ${w}'
	}
	assert jrd_read(got, n + 1, stream) == '', '${what} ${stream}: a read past the head'
	assert jrd_head(got, stream) == jrd_head(want, stream), '${what} ${stream}: the heads differ\n  got  ${jrd_head(got,
		stream)}\n  want ${jrd_head(want, stream)}'
	assert jrd_valid(got, stream), '${what} ${stream}: the chain does not verify'
}

// (1)
fn test_lane_is_the_product_default_151() {
	tag := os.getpid()
	jd := jrd_open('mem://jrd-default-${tag}')
	jc := jrd_open_classic('mem://jrd-default-classic-${tag}')
	for stream in ['', 'sync/d'] {
		for i in 0 .. 12 {
			jrd_append(jd, i, stream)
			jrd_append_classic(jc, i, stream)
		}
		first, last := jrd_span(jd, stream)
		if jrd_lane_expected {
			assert first == 1 && last == 12, '${stream}: the product default took the lane for ${first}..${last}, want 1..12'
			for seq in 1 .. 13 {
				assert jrd_entry_alias(jd, stream, seq) == '', '${stream} seq ${seq}: a laned append wrote an entry alias'
			}
		} else {
			assert first == 0, '${stream}: CX_JRN_RUN=0 still took the lane (${first}..${last})'
			assert jrd_entry_alias(jd, stream, 1) != '', '${stream}: CX_JRN_RUN=0 wrote no entry alias'
		}
		jrd_same(jd, jc, stream, 12, 'default')
	}
}

// (2)
fn test_lane_default_appends_onto_an_old_classic_mem_journal_151() {
	tag := os.getpid()
	jo := jrd_open('mem://jrd-old-${tag}')
	jc := jrd_open_classic('mem://jrd-old-classic-${tag}')
	for stream in ['', 'sync/o'] {
		for i in 0 .. 10 {
			jrd_append_classic(jo, i, stream)
			jrd_append_classic(jc, i, stream)
		}
		for i in 10 .. 20 {
			jrd_append(jo, i, stream)
			jrd_append_classic(jc, i, stream)
		}
		first, last := jrd_span(jo, stream)
		if jrd_lane_expected {
			assert first == 11 && last == 20, '${stream}: the default appends took ${first}..${last}, want 11..20'
			assert jrd_entry_alias(jo, stream, 10) != '', '${stream}: the old classic entry 10 lost its alias'
		} else {
			assert first == 0, '${stream}: CX_JRN_RUN=0 still took the lane'
		}
		jrd_same(jo, jc, stream, 20, 'old classic mem')
	}
}

// (3)
fn test_lane_default_opens_an_old_classic_file_store_151() {
	base := os.join_path(os.temp_dir(), 'cx_jrd_file_${os.getpid()}')
	os.mkdir_all(base) or { panic(err) }
	defer {
		os.rmdir_all(base) or {}
	}
	url_o := 'file://${base}/old'
	url_c := 'file://${base}/classic'
	jo0 := jrd_open_classic(url_o)
	jc0 := jrd_open_classic(url_c)
	for stream in ['', 'sync/f'] {
		for i in 0 .. 8 {
			jrd_append_classic(jo0, i, stream)
			jrd_append_classic(jc0, i, stream)
		}
	}
	jrd_close_classic(jo0)
	jrd_close_classic(jc0)
	for round in 0 .. 2 {
		jo := jrd_open(url_o)
		jc := jrd_open_classic(url_c)
		for stream in ['', 'sync/f'] {
			n := 8 + 4 * round
			jrd_same(jo, jc, stream, n, 'old classic file reopened ${round}')
			for i in n .. n + 4 {
				jrd_append(jo, i, stream)
				jrd_append_classic(jc, i, stream)
			}
			jrd_same(jo, jc, stream, n + 4, 'old classic file appended ${round}')
		}
		jrd_close(jo)
		jrd_close_classic(jc)
	}
}

// (4)
fn test_two_writable_opens_of_one_root_append_one_chain_151() {
	base := os.join_path(os.temp_dir(), 'cx_jrd_two_${os.getpid()}')
	os.mkdir_all(base) or { panic(err) }
	defer {
		os.rmdir_all(base) or {}
	}
	url := 'file://${base}/two'
	ja := jrd_open(url)
	jc := jrd_open_classic('file://${base}/classic')
	jrd_append(ja, 0, 'sync/t')
	jrd_append_classic(jc, 0, 'sync/t')
	jb := jrd_open(url)
	for i in 1 .. 9 {
		jrd_append(if i % 2 == 1 { jb } else { ja }, i, 'sync/t')
		jrd_append_classic(jc, i, 'sync/t')
		for h in [ja, jb] {
			got := jrd_read(h, i + 1, 'sync/t')
			assert got != '', 'append ${i}: a handle does not read seq ${i + 1}'
			assert got.contains('seq=${i + 1} '), 'append ${i}: ${got}'
		}
	}
	jrd_same(ja, jc, 'sync/t', 9, 'two handles (a)')
	jrd_same(jb, jc, 'sync/t', 9, 'two handles (b)')
	jrd_close(jb)
	jrd_close(ja)
	jrd_close_classic(jc)
}

// (5) a payload read by its address answers the classic form: the laned
// frame holds the payload's canonical text with its trailing newline (its
// address is over it), and the classic store-get-doc-text answers that text
// without it — a laned journal's payload docs must read as its classic twin's
// (store_group_take_stream (3) red with the lane on: the landed payload 79 B,
// the source's 80 B)
fn test_a_laned_payload_reads_by_address_as_the_classic_twin_151() {
	tag := os.getpid()
	for kind in ['mem', 'file'] {
		base := os.join_path(os.temp_dir(), 'cx_jrd_pl_${kind}_${tag}')
		os.rmdir_all(base) or {}
		defer {
			os.rmdir_all(base) or {}
		}
		url_l := if kind == 'mem' { 'mem://jrd-pl-l-${tag}' } else { 'file://${base}/l' }
		url_c := if kind == 'mem' { 'mem://jrd-pl-c-${tag}' } else { 'file://${base}/c' }
		lj := jrd_open(url_l)
		cj := jrd_open_classic(url_c)
		for i in 0 .. 6 {
			jrd_append(lj, i, 'p/x')
			jrd_append_classic(cj, i, 'p/x')
		}
		lr, _, _ := jrn_get_open(lj)
		cr, _, _ := jrn_get_open(cj)
		for seq in 1 .. 7 {
			ct := jrn_store_entry_text(cr.store_id, cr.tenant, 'p/x', seq) or {
				panic('${kind}: classic entry ${seq}')
			}
			// a reader learns a payload's address from the entry it read
			lt := jrn_store_entry_text(lr.store_id, lr.tenant, 'p/x', seq) or {
				panic('${kind}: laned entry ${seq}')
			}
			assert lt == ct, '${kind} seq ${seq}: the laned entry is not the classic twin\'s'
			ce := jrn_parse_entry(lt) or { panic('${kind}: parse ${seq}') }
			pa := jrn_entry_attr(ce, 'payload')
			assert pa != ''
			want := jrn_store_get_doc_text(cr.store_id, pa) or { panic('${kind}: classic payload ${seq}') }
			got := jrn_store_get_doc_text(lr.store_id, pa) or { 'NONE' }
			assert got == want, '${kind} seq ${seq}: the laned payload by its address reads ${got.len} B ${got.bytes()#[-2..]}, the classic twin ${want.len} B ${want.bytes()#[-2..]}'
		}
		jrd_close(lj)
		jrd_close_classic(cj)
	}
}
