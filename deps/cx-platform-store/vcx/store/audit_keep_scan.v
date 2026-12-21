@[has_globals]
module store

// audit_keep_scan.v — https://github.com/cx-home/cx-platform-connector/issues/55 P2 (pc55-p2b):
// the kept audit record of a node-less privileged mem:// frame read off the frame's own text.
//
// A privileged mem:// append keeps the event's text, not its node (DESIGN-55 P2), so the
// handle's kept records (DESIGN-161 S1) were built by parsing every frame on the first window
// over a stream: ~3.4 KB allocated a record for a ~170 B event (perf/budget.cxd audit query,
// a fresh journal of 1,000 records: 4.98 MB against its row's 3.22 MB, x86 green10). The record
// needs seven attribute values and, for the records a window answers, the stripped element. The
// scan reads the seven values in place; the strip is built from a parse when a window first
// answers the record (audit_kept_strip), so a query parses at most its page.
//
// The scan reads exactly the class whose values it can name without the parser, and answers
// none for anything else (the parse answers then, as before):
//   - `[audit` then attributes, each ` name=value`, up to `]` or a newline (the children);
//   - a value `:name` (an atom: store_plain_name, not true / false / null) reads `name`;
//   - `'…'` with no backslash, quote or newline inside reads its bytes;
//   - a bare run reads its bytes when it is a letter-led plain run the parser leaves a string
//     (jrn_pay_plain_run and not jrn_pay_autotypes), a `/` then a plain run (a path), or an
//     int's canonical digits.
// A core attribute named twice is not this class. The first scan of the process and one in 256
// after it are checked against the parse; a difference turns the scan off for the process.

import cx

__global g_audit_scan_n = u64(0)
__global g_audit_scan_off = false

// audit_kept_of_frame — the kept record of laned frame `seq` of `stream` (an erased payload
// reads none, as jrun_payload_node_kept answers) and the bytes its read made that the record
// does not keep (a parse)
fn audit_kept_of_frame(plan AuditLanePlan, stream string, seq int, fr &JrnRunFrame, mut memo AuditAtMemo) (AuditKept, u64) {
	if isnil(fr.node) && fr.text != '' {
		if jrun_erased_bytes(plan.store_id, fr.payload, plan.tenant, stream, seq) {
			return AuditKept{
				seq: seq
			}, u64(0)
		}
		if !g_audit_scan_off {
			if k := audit_kept_scan(seq, fr.text, mut memo) {
				g_audit_scan_n++
				if g_audit_scan_n & 255 != 1 {
					return k, u64(0)
				}
				a0 := gc_thread_allocated()
				full := audit_kept_of(seq, jrn_run_parse_text(fr.text), mut memo)
				if audit_kept_same(k, full) {
					return k, gc_thread_allocated() - a0
				}
				g_audit_scan_off = true
				return full, u64(0)
			}
		}
		a0 := gc_thread_allocated()
		nd := jrn_run_parse_text(fr.text)
		g := gc_thread_allocated() - a0
		return audit_kept_of(seq, nd, mut memo), g
	}
	a0 := gc_thread_allocated()
	nd := jrun_payload_node_kept(plan.store_id, fr.kept(), fr.payload, plan.tenant, stream,
		seq)
	g := gc_thread_allocated() - a0
	return audit_kept_of(seq, nd, mut memo), g
}

// audit_kept_same — two kept records read the same (the strip aside)
fn audit_kept_same(a AuditKept, b AuditKept) bool {
	return a.seq == b.seq && a.ok == b.ok && a.module == b.module && a.actor == b.actor
		&& a.authority == b.authority && a.subject == b.subject && a.act == b.act
		&& a.dec == b.dec && a.ms == b.ms
}

// audit_kept_scan — audit_kept_of over an event's canonical text read in place (no parse):
// none when the text is not the class this scan reads exactly
fn audit_kept_scan(seq int, text string, mut memo AuditAtMemo) ?AuditKept {
	if text.len < 7 || !text.starts_with('[audit') {
		return none
	}
	mut vals := [7]string{}
	mut seen := 0
	mut i := 6
	for {
		if i >= text.len {
			return none
		}
		c := text[i]
		if c == `]` || c == `\n` {
			break
		}
		if c != ` ` {
			return none
		}
		i++
		ns := i
		for i < text.len && audit_scan_name_byte(text[i]) {
			i++
		}
		if i == ns || i >= text.len || text[i] != `=` {
			return none
		}
		ci := audit_scan_core_index(text, ns, i)
		i++
		if i >= text.len {
			return none
		}
		vs, ve, next := audit_scan_value(text, i) or { return none }
		i = next
		if ci >= 0 {
			if seen & (1 << ci) != 0 {
				return none
			}
			seen |= 1 << ci
			vals[ci] = text[vs..ve]
		}
	}
	return AuditKept{
		seq:       seq
		ok:        true
		module:    vals[0]
		actor:     vals[2]
		authority: vals[3]
		subject:   vals[4]
		act:       audit_sym(vals[1])
		dec:       audit_sym(vals[5])
		ms:        memo.ms_of(vals[6])
		text:      text
		lazy:      true
	}
}

// audit_scan_value — the value at text[i]: the span of the string the parser reads for it and
// the index past it; none when the value is not the scan's class
fn audit_scan_value(text string, i int) ?(int, int, int) {
	c := text[i]
	if c == `'` {
		mut j := i + 1
		for j < text.len && text[j] != `'` {
			b := text[j]
			if b == `\\` || b == `\n` || b == `"` {
				return none
			}
			j++
		}
		if j >= text.len || !audit_scan_end(text, j + 1) {
			return none
		}
		return i + 1, j, j + 1
	}
	if c == `:` {
		mut j := i + 1
		for j < text.len && audit_scan_name_byte(text[j]) {
			j++
		}
		if !audit_scan_end(text, j) {
			return none
		}
		name := unsafe { tos(text.str + i + 1, j - i - 1) }
		if !store_plain_name(name) || name == 'true' || name == 'false' || name == 'null' {
			return none
		}
		return i + 1, j, j
	}
	mut j := i
	for j < text.len && text[j] != ` ` && text[j] != `]` && text[j] != `\n` {
		j++
	}
	if j == i || !audit_scan_end(text, j) {
		return none
	}
	run := unsafe { tos(text.str + i, j - i) }
	c0 := run[0]
	if c0 == `/` {
		// a path (`/sso/p13/session/7`): no scalar shape leads with a slash, so the parser
		// reads it as a string of these bytes when the rest is a plain run's
		if run.len < 2 || !jrn_pay_plain_run(run[1..]) {
			return none
		}
		return i, j, j
	}
	if !jrn_pay_plain_run(run) {
		return none
	}
	if c0.is_digit() {
		// an int: the parser's value reads back as these digits only when they are canonical
		if !jrn_pay_digits(run) || run.len > 18 || (run.len > 1 && c0 == `0`) {
			return none
		}
	} else if !c0.is_letter() || jrn_pay_autotypes(run) {
		// a letter-led plain run re-types only as true / false / null (jrn_pay_autotypes)
		return none
	}
	return i, j, j
}

// audit_scan_end — a value ends at text[j]: a space, `]` or a newline
@[inline]
fn audit_scan_end(text string, j int) bool {
	return j < text.len && (text[j] == ` ` || text[j] == `]` || text[j] == `\n`)
}

@[inline]
fn audit_scan_name_byte(c u8) bool {
	return c.is_letter() || c.is_digit() || c == `-` || c == `_`
}

// audit_scan_core_index — audit_core's index of the name text[a..b] (-1: not a core name),
// compared in place
fn audit_scan_core_index(text string, a int, b int) int {
	n := b - a
	for k, name in audit_core {
		if name.len == n && unsafe { vmemcmp(text.str + a, name.str, n) } == 0 {
			return k
		}
	}
	return -1
}

// audit_kept_strip — the stripped element a window answers for a hit: a scanned record's is
// built from its text on the first window that answers it and kept with the record (its bytes
// counted in the handle's kept bytes). Call under g_audit_keep_lock.
fn audit_kept_strip(id int, h AuditHit) cx.Node {
	if !h.r.lazy {
		return h.r.strip
	}
	mut st := cx.mk_null()
	mut b := u64(0)
	if p := jrn_run_parse_text(h.r.text) {
		if p.is_element() && p.element().name == 'audit' {
			// the bytes kept: the strip, as the fill counted it (audit_kept_of), not the parse
			a0 := gc_thread_allocated()
			st = audit_strip(p)
			b = gc_thread_allocated() - a0
		}
	}
	mut r := unsafe { &AuditKept(voidptr(h.r)) }
	r.strip = st
	r.lazy = false
	audit_keep_note_bytes(id, h.stream, h.r.seq, b)
	return st
}

// audit_keep_cap — the handle keeps no more than the cap once a window has answered (the strips
// it built are kept with their records): the oldest runs go, as audit_keep_trim drops them.
// Call under g_audit_keep_lock, with no hit pointing into a kept run.
fn audit_keep_cap(id int) {
	k := audit_keep_state()
	mut h := k.handles[id] or { return }
	if h.bytes <= k.cap {
		return
	}
	for _, mut o in h.streams {
		for h.bytes > k.cap && o.segs.len > 0 {
			b := o.segs[0].bytes
			o.segs.delete(0)
			o.bytes -= b
			h.bytes -= b
		}
	}
}

// audit_keep_note_bytes — `b` more bytes kept by record `seq` of a kept stream (none when
// the record is not in a kept segment: a block built for one query)
fn audit_keep_note_bytes(id int, stream string, seq int, b u64) {
	k := audit_keep_state()
	mut h := k.handles[id] or { return }
	mut ks := h.streams[stream] or { return }
	for mut g in ks.segs {
		if seq >= g.first && seq < g.first + g.recs.len {
			g.bytes += b
			ks.bytes += b
			h.bytes += b
			return
		}
	}
}
