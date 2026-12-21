module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

// cx-platform-store#177: a damaged record in the active log, with a whole record after it,
// is damage to committed data, not a torn tail. The open must REFUSE (an error naming the
// log and the offset) and must not cut the log; a real torn tail (nothing whole after the
// bad bytes) opens as before. Lane on (journal runs in the log) and lane off (classic
// objects + refs) read alike. A file:// journal of rd_n entries is closed, one thing is
// changed in `.cxpack-active` on disk, and the store is reopened and verified. Every arm's
// outcome is printed in one line (LOG-DAMAGE-177).

const rd_n = 120

fn rd_open(url string, lane bool) !cx.Node {
	caps_set_all()
	g_jrn_run_lane = lane
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		return error('open none')
	}
	if is_err_value(j) {
		return error(render_canonical(j))
	}
	return j
}

fn rd_append(j cx.Node, i int) {
	ev := (cx.parse('[fact n=${i} k="pv${i}q"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('actor-${i}q')),
		cx.mk_entry('authority', cx.mk_string('g'))])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${i}') }
	assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
}

// rd_build — a closed file:// store of rd_n entries; answers its root
fn rd_build(tag string, lane bool) string {
	root := os.join_path(os.temp_dir(), 'cx_rd177_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	j := rd_open('file://${root}/s', lane) or { panic(err) }
	for i in 1 .. rd_n + 1 {
		rd_append(j, i)
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	return root
}

// rd_outcome — what a reopen answers: verify's verdict, or the refusal (its text kept)
fn rd_outcome(root string, lane bool) (string, string) {
	j := rd_open('file://${root}/s', lane) or { return 'refused-open', err.msg() }
	r := journal_stdlib_builtin('journal-verify', [j, cx.mk_map([])]) or {
		return 'verify-none', ''
	}
	t := render_canonical(r)
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	if is_err_value(r) {
		return 'verify-refused', t
	}
	if t.contains('valid=true') {
		return 'VALID-TRUE(${rd_attr(t, 'checked-to')})', t
	}
	return 'valid-false(${rd_attr(t, 'first-bad-seq')} ${rd_attr(t, 'reason')})', t
}

fn rd_attr(t string, name string) string {
	i := t.index(' ${name}=') or { return '?' }
	rest := t[i + name.len + 2..]
	e := rest.index_any(' ]')
	return if e < 0 { rest } else { rest[..e] }
}

fn rd_logs(dir string, mut out []string) {
	for e in os.ls(dir) or { []string{} } {
		p := os.join_path(dir, e)
		if os.is_dir(p) {
			rd_logs(p, mut out)
		} else if e == '.cxpack-active' {
			out << p
		}
	}
}

fn rd_find(b []u8, pat []u8) int {
	if pat.len == 0 || pat.len > b.len {
		return -1
	}
	for i in 0 .. b.len - pat.len + 1 {
		if b[i] == pat[0] && b[i..i + pat.len] == pat {
			return i
		}
	}
	return -1
}

// rd_patch — replace the first occurrence of `from` by `to` (same length) in the log
fn rd_patch(root string, from string, to string) bool {
	mut files := []string{}
	rd_logs(root, mut files)
	for f in files {
		mut b := os.read_bytes(f) or { continue }
		i := rd_find(b, from.bytes())
		if i < 0 {
			continue
		}
		tb := to.bytes()
		for k in 0 .. tb.len {
			b[i + k] = tb[k]
		}
		os.write_file_array(f, b) or { panic(err) }
		return true
	}
	return false
}

// rd_log_bytes — the log's bytes (first log file)
fn rd_log_bytes(root string) []u8 {
	mut files := []string{}
	rd_logs(root, mut files)
	if files.len == 0 {
		return []u8{}
	}
	return os.read_bytes(files[0]) or { []u8{} }
}

// rd_arm — build, change, reopen; answers outcome, refusal text, and whether the log's
// bytes are unchanged by the open (no truncation)
fn rd_arm(tag string, lane bool, change fn (string) bool) (string, string, bool) {
	root := rd_build(tag, lane)
	defer {
		os.rmdir_all(root) or {}
	}
	if !change(root) {
		return 'not-located', '', true
	}
	before := rd_log_bytes(root)
	o, t := rd_outcome(root, lane)
	after := rd_log_bytes(root)
	return o, t, before == after
}

fn rd_payload(root string) bool {
	return rd_patch(root, 'pv119q', 'pw119q')
}

fn rd_field(root string) bool {
	return rd_patch(root, 'actor-119q', 'actor-119r')
}

fn rd_swap(root string) bool {
	return rd_patch(root, 'pv118q', 'pvXXXq') && rd_patch(root, 'pv119q', 'pv118q')
		&& rd_patch(root, 'pvXXXq', 'pv119q')
}

// rd_cut — the log cut inside entry 120's record (a crash mid-append)
fn rd_cut(root string) bool {
	mut files := []string{}
	rd_logs(root, mut files)
	for f in files {
		b := os.read_bytes(f) or { continue }
		i := rd_find(b, 'pv120q'.bytes())
		if i > 0 {
			os.write_file_array(f, b[..i]) or { panic(err) }
			return true
		}
	}
	return false
}

// rd_junk — a torn tail of bytes that hold no whole record: zeros (a reserve / give-back
// tail) then a record header whose lengths run past the end
fn rd_junk(root string) bool {
	mut files := []string{}
	rd_logs(root, mut files)
	for f in files {
		mut b := os.read_bytes(f) or { continue }
		b << []u8{len: 4096}
		b << [u8(0), 0, 0, 8, 0, 0, 1, 0]
		b << 'partial-key'.bytes()
		os.write_file_array(f, b) or { panic(err) }
		return true
	}
	return false
}

fn test_a_damaged_record_with_a_whole_record_after_it_refuses_the_open_177() {
	defer {
		g_jrn_run_lane = false
	}
	mut res := []string{}
	mut bad := []string{}
	for lane in [true, false] {
		ln := if lane { 'on' } else { 'off' }
		for arm in ['payload', 'field', 'swap'] {
			ch := match arm {
				'payload' { rd_payload }
				'field' { rd_field }
				else { rd_swap }
			}
			o, t, same := rd_arm('${arm}${ln}', lane, ch)
			res << '${arm}/${ln}=${o}${if same { '' } else { '+CUT' }}'
			if o != 'refused-open' {
				bad << '${arm}/${ln}: ${o} (want refused-open)'
			} else if !t.contains('.cxpack-active') || !t.contains('offset') {
				bad << '${arm}/${ln}: refusal does not name the log and the offset: ${t#[..300]}'
			}
			if !same {
				bad << '${arm}/${ln}: the open changed the log (truncated)'
			}
		}
		// a real torn tail opens as today, the entries before it whole
		o, _, _ := rd_arm('cut${ln}', lane, rd_cut)
		res << 'cut/${ln}=${o}'
		if o != 'VALID-TRUE(119)' {
			bad << 'cut/${ln}: ${o} (want VALID-TRUE(119))'
		}
		o2, _, _ := rd_arm('junk${ln}', lane, rd_junk)
		res << 'junk/${ln}=${o2}'
		if o2 != 'VALID-TRUE(120)' {
			bad << 'junk/${ln}: ${o2} (want VALID-TRUE(120))'
		}
	}
	println('LOG-DAMAGE-177: ${res.join(' ')}')
	assert bad.len == 0, bad.join(' | ')
}

// design-store151o C1: a power loss inside ONE flush's write may leave a later block of
// it durable and an earlier one never written (zeros). The bad span then holds a whole
// zero block aligned at 4,096: the open cuts as a torn tail, but keeps the bytes it cuts
// in a sibling file `.cxpack-active.cut-<gen>-<offset>`. The control — the same span with
// one byte changed and no zero block — is refused.

struct RdRec {
	start int
	end   int
}

fn rd_u32(b []u8, at int) u32 {
	return (u32(b[at]) << 24) | (u32(b[at + 1]) << 16) | (u32(b[at + 2]) << 8) | u32(b[at + 3])
}

// rd_records — the record frames of `b` from `from` on, by their lengths ([u32 klen]
// [u32 blen][key][blob][u32 crc])
fn rd_records(b []u8, from int) []RdRec {
	mut out := []RdRec{}
	mut at := from
	for at + 8 <= b.len {
		end := i64(at) + 8 + i64(rd_u32(b, at)) + i64(rd_u32(b, at + 4)) + 4
		if end > b.len {
			break
		}
		out << RdRec{at, int(end)}
		at = int(end)
	}
	return out
}

fn rd_log_path(root string) string {
	mut files := []string{}
	rd_logs(root, mut files)
	return if files.len > 0 { files[0] } else { '' }
}

// rd_sides — the sibling files an open kept next to the log
fn rd_sides(root string) []string {
	lp := rd_log_path(root)
	if lp == '' {
		return []string{}
	}
	dir := os.dir(lp)
	mut out := []string{}
	for e in os.ls(dir) or { []string{} } {
		if e.starts_with('.cxpack-active.cut-') {
			out << os.join_path(dir, e)
		}
	}
	return out
}

// rd_build_big — the first rd_n - nb entries, the log's length then, entry rd_n - nb + 1
// with a payload of `big` bytes, then the rest small, one append each; closed. Answers
// root and the offset where the unacknowledged span (the last nb appends) starts. Lane
// off one append is one flush of several records (objects, then the refs / lineage
// record): nb = 1. Lane on one append is ONE run record, so the span of >= 3 records is
// the last 3 appends — flushes the deferred device flush may hold unacknowledged together.
fn rd_build_big(tag string, lane bool, big int, nb int) (string, int) {
	root := os.join_path(os.temp_dir(), 'cx_rd177_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	j := rd_open('file://${root}/s', lane) or { panic(err) }
	for i in 1 .. rd_n - nb + 1 {
		rd_append(j, i)
	}
	l0 := rd_log_bytes(root).len
	pad := 'x'.repeat(big)
	ev := (cx.parse('[fact n=${rd_n - nb + 1} k="pv${rd_n - nb + 1}q${pad}"]') or {
		panic('parse')
	}).elements[0]
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('actor-${rd_n - nb + 1}q')),
		cx.mk_entry('authority', cx.mk_string('g'))])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append big') }
	assert !is_err_value(r), 'append big: ${render_canonical(r)}'
	for i in rd_n - nb + 2 .. rd_n + 1 {
		rd_append(j, i)
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	return root, l0
}

fn test_an_unfinished_flush_with_a_zero_block_is_cut_and_its_bytes_kept_177() {
	// cx-platform-store#197 P5 begins a background job at an open whose log holds unsealed runs,
	// and its adopt appends the seal's blobs; this case reads the log's length after the open
	// (the cut), so P5 is off here
	g_jrun_197_p5 = 0
	defer {
		g_jrun_197_p5 = -1
		g_jrn_run_lane = false
	}
	mut res := []string{}
	mut bad := []string{}
	for lane in [true, false] {
		ln := if lane { 'on' } else { 'off' }
		for control in [false, true] {
			tag := if control { 'ctl${ln}' } else { 'zero${ln}' }
			nb := if lane { 3 } else { 1 }
			root, l0 := rd_build_big(tag, lane, 12 * 1024, nb)
			lp := rd_log_path(root)
			orig := os.read_bytes(lp) or { panic(err) }
			recs := rd_records(orig, l0)
			// the first record of the flush holding a whole aligned block past its lengths
			mut ri := -1
			mut blk := -1
			for k, r in recs {
				a := (r.start + 8 + 4095) / 4096 * 4096
				if a + 4096 <= r.end - 4 {
					ri = k
					blk = a
					break
				}
			}
			sizes := recs.map(it.end - it.start)
			layout := 'span of the last ${nb} append(s) @${l0}: ${recs.len} records ${sizes} block@${blk} in record ${ri}'
			if recs.len < 3 || ri < 0 || ri >= recs.len - 1 {
				bad << '${tag}: the span is not >= 3 records with a block-holding record before a whole one: ${layout}'
				os.rmdir_all(root) or {}
				continue
			}
			mut b := orig.clone()
			if control {
				b[blk + 100] = b[blk + 100] ^ 0x01
			} else {
				for i in blk .. blk + 4096 {
					b[i] = 0
				}
			}
			os.write_file_array(lp, b) or { panic(err) }
			o, t := rd_outcome(root, lane)
			after := rd_log_bytes(root)
			sides := rd_sides(root)
			cut_at := recs[ri].start
			if control {
				res << '${tag}=${o}${if after == b { '' } else { '+CHANGED' }} sides=${sides.len}'
				if o != 'refused-open' || !t.contains('offset ${cut_at}') {
					bad << '${tag}: ${o} (want refused-open at offset ${cut_at}) ${t#[..300]}'
				}
				if after != b || sides.len != 0 {
					bad << '${tag}: the refused open changed the log or kept a side file'
				}
			} else {
				kept := if sides.len == 1 { os.read_bytes(sides[0]) or { []u8{} } } else { []u8{} }
				res << '${tag}=${o} log ${b.len}->${after.len} side=${if sides.len == 1 { os.file_name(sides[0]) } else { '${sides.len} files' }} ${kept.len} B'
				if o != 'VALID-TRUE(${rd_n - nb})' {
					bad << '${tag}: ${o} (want VALID-TRUE(${rd_n - nb})) ${t#[..300]}'
				}
				if sides.len != 1 || !sides[0].ends_with('-${cut_at}') || kept != b[cut_at..] {
					bad << '${tag}: want one side file ending -${cut_at} holding the ${b.len - cut_at} bytes cut (${sides})'
				}
				if after.len != cut_at || after != b[..cut_at] {
					bad << '${tag}: the log is ${after.len} B after the open, want the ${cut_at} B before the bad record'
				}
			}
			res << '(${layout})'
			os.rmdir_all(root) or {}
		}
	}
	println('LOG-DAMAGE-177-C1: ${res.join(' ')}')
	assert bad.len == 0, bad.join(' | ')
}
