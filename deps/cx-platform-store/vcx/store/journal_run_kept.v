@[has_globals]
module store

import cx
import sync
import crypto.sha256
import code { render_canonical }

// journal_run_kept.v — https://github.com/cx-home/cx-platform-connector/issues/55 P10, the
// text-kept payload. A published event reaches the journal as a node its reader built from the
// request's text (the fabric daemon's publish scan), and the run lane then wrote that node back
// into its strict-canonical text to hash it (jrn_run_payload's writer: ~1.8 us of a 1 KB publish
// on box-p, pc55-p14c's split). Where the received text already IS that canonical text, a reader
// keeps it beside the node (jrn_payload_keep, before its append; jrn_payload_drop after it) and
// the lane hashes those bytes as they are: the same text, LF-ended, and the same address, with no
// walk of the node and no render.
//
// What the keeper promises: `text` is the event's strict-canonical text without its one final
// LF — the bytes the run lane's writer (or the node lane) would write for this node. The lane
// does not take that on trust alone: the first kept answer and one in 256 after it are checked
// against jrn_run_payload_node (as the direct writer's are), and a difference turns the kept
// lane off for the process (the node path answers from then on: never a wrong address).
// g_jrn_run_exp bit 16 turns it off too.
//
// The table is keyed by the event element's address (a cx.Node copy shares it): one slot a
// publish in flight, a handful at most (one a publishing reader), under a lock taken only when a
// keeper has a slot live (g_jrn_kept_live, read unlocked: 0 = no keeper, no lock).

struct JrnKeptSlot {
mut:
	el   voidptr
	text string
}

struct JrnKeptTab {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	slots []JrnKeptSlot
}

const jrn_kept_tab = &JrnKeptTab{}

// g_jrn_kept_live — the kept texts in the table (no lookup while 0)
__global g_jrn_kept_live = int(0)

// g_jrn_kept_n — the payloads answered from a kept text (journal_run_kept_55_test.v)
__global g_jrn_kept_n = u64(0)

// g_jrn_kept_seen — kept answers made (the one-in-256 check's count)
__global g_jrn_kept_seen = u32(0)

// g_jrn_kept_off — a kept answer differed from the node lane's: the kept lane is off
__global g_jrn_kept_off = false

// jrn_payload_keep — keep `text`, the received strict-canonical text of `event` (no final LF),
// for the event's append; false: not an element, or the kept lane is off (nothing kept)
pub fn jrn_payload_keep(event cx.Node, text string) bool {
	if !event.is_element() || g_jrn_kept_off || g_jrn_run_exp & 16 != 0 || text.len == 0 {
		return false
	}
	el := voidptr(event.element())
	mut t := unsafe { jrn_kept_tab }
	t.mu.@lock()
	for i in 0 .. t.slots.len {
		if t.slots[i].el == unsafe { nil } {
			t.slots[i] = JrnKeptSlot{
				el:   el
				text: text
			}
			g_jrn_kept_live++
			t.mu.unlock()
			return true
		}
	}
	t.slots << JrnKeptSlot{
		el:   el
		text: text
	}
	g_jrn_kept_live++
	t.mu.unlock()
	return true
}

// jrn_payload_drop — forget the kept text of `event` (after its append, answered or not)
pub fn jrn_payload_drop(event cx.Node) {
	if g_jrn_kept_live == 0 || !event.is_element() {
		return
	}
	el := voidptr(event.element())
	mut t := unsafe { jrn_kept_tab }
	t.mu.@lock()
	for i in 0 .. t.slots.len {
		if t.slots[i].el == el {
			t.slots[i] = JrnKeptSlot{}
			g_jrn_kept_live--
			break
		}
	}
	t.mu.unlock()
}

// jrn_kept_text — the kept text of `event`, or none
fn jrn_kept_text(event cx.Node) ?string {
	if g_jrn_kept_live == 0 || g_jrn_kept_off || g_jrn_run_exp & 16 != 0
		|| !event.is_element() {
		return none
	}
	el := voidptr(event.element())
	mut t := unsafe { jrn_kept_tab }
	t.mu.@lock()
	for i in 0 .. t.slots.len {
		if t.slots[i].el == el {
			s := t.slots[i].text
			t.mu.unlock()
			return s
		}
	}
	t.mu.unlock()
	return none
}

// jrn_kept_sha256 — the SHA-256 state of `kt` and one LF: the kept bytes' whole blocks hashed
// where they lie, then a tail block of the rest, the LF, 0x80 and the bit length (two when the
// rest is 55 bytes or more); crypto.sha256 where the ARMv8 step is not this machine's
fn jrn_kept_sha256(kt string) [8]u32 {
	tl := kt.len + 1
	full := kt.len / 64
	rest := kt.len - full * 64
	nb := if rest + 1 + 1 + 8 <= 64 { 1 } else { 2 }
	mut tail := [128]u8{}
	unsafe {
		if rest > 0 {
			vmemcpy(&tail[0], kt.str + full * 64, rest)
		}
		tail[rest] = `\n`
		tail[rest + 1] = 0x80
		bits := jrn_pay_be64(u64(tl) << 3)
		vmemcpy(&tail[nb * 64 - 8], &bits, 8)
	}
	mut st := [u32(0x6A09E667), 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C,
		0x1F83D9AB, 0x5BE0CD19]!
	if (full > 0 && !jrn_sha256_blocks(&st[0], kt.str, usize(full)))
		|| !jrn_sha256_blocks(&st[0], &tail[0], usize(nb)) {
		d := sha256.sum256((kt + '\n').bytes())
		for i in 0 .. 8 {
			st[i] = (u32(d[4 * i]) << 24) | (u32(d[4 * i + 1]) << 16) | (u32(d[4 * i + 2]) << 8) | u32(d[
				4 * i + 3])
		}
	}
	return st
}

// jrn_kept_addr — the address of `kt` and its LF (jrn_run_payload_addr's, with no copy of the
// text and the ARMv8 step)
fn jrn_kept_addr(kt string) string {
	st := jrn_kept_sha256(kt)
	tag := cx.cx_default_hash_algo
	al := tag.len + 1 + 64
	unsafe {
		p := &u8(malloc_noscan(isize(al + 1)))
		vmemcpy(p, tag.str, tag.len)
		p[tag.len] = `:`
		mut h := p + tag.len + 1
		for k in 0 .. 8 {
			jrn_pay_hex8(h, st[k])
			h += 8
		}
		p[al] = 0
		return p.vstring_literal_with_len(al)
	}
}

// g_jrn_kept_prep_n — the put preps answered from a kept text (a publish over the run lane's
// bound: the classic append's document, store_put_prep_doc)
__global g_jrn_kept_prep_n = u64(0)

// store_put_prep_kept — a put prep of `d` from its kept text: the canonical text the kept bytes
// and their LF, the address hashed over them (jrn_kept_addr), no node lane and no render. On the
// object graph (mem://, the fabric daemon's store) the tree is the event itself, as the node
// lane's branch hands it on (store_node_textual: a sole string item as the text it renders as);
// not for a columnar table. Checked against the node lane on the first kept answer and one in
// 256, as the run lane's.
fn store_put_prep_kept(ms &MemStore, d cx.Node) ?PutPrep {
	if ms.col != unsafe { nil } {
		return none
	}
	kt := jrn_kept_text(d)?
	canonical := kt + '\n'
	hash := jrn_kept_addr(kt)
	g_jrn_kept_seen++
	if g_jrn_kept_seen & 255 == 1 {
		_, lh, lt := store_node_lane(d)
		ot := if lh != '' { lt } else { cx.cx_text_canonical(render_canonical(d)) or { '' } }
		oh := if lh != '' { lh } else { cx.cx_text_hash(ot) or { '' } }
		if ot != canonical || oh != hash {
			g_jrn_kept_off = true
			return none
		}
	}
	g_jrn_kept_prep_n++
	if store_objgraph_active(ms) && ms.model != 'document' {
		gnode := store_node_textual(d) or { d }
		return PutPrep{
			ok:        true
			canonical: canonical
			hash:      hash
			elems:     [gnode]
			parsed:    true
			// https://github.com/cx-home/cx-platform-fabric/issues/36 L1: the kept text is the node
			// lane's (checked above), so the append keeps its byte count as the lane's prep does
			lane:      true
		}
	}
	return PutPrep{
		ok:        true
		canonical: canonical
		hash:      hash
	}
}

// jrn_run_payload_kept — the payload of `event` from its kept text (none: nothing kept, or
// over the lane bound): the text and its LF carved out of `w`'s block, the address hashed over
// the kept bytes where they lie (whole blocks) and a tail block of the rest, the LF and the
// padding. Checked against the node lane on the first answer and one in 256 after it.
fn jrn_run_payload_kept(mut w JrnPayW, event cx.Node) ?(string, string) {
	kt := jrn_kept_text(event)?
	tl := kt.len + 1
	if tl > jrn_run_payload_max {
		return none
	}
	st := jrn_kept_sha256(kt)
	tag := cx.cx_default_hash_algo
	al := tag.len + 1 + 64
	p := w.take(al + 1)
	if w.more > 0 {
		w.more--
	}
	mut t := ''
	mut a := ''
	unsafe {
		vmemcpy(p, tag.str, tag.len)
		p[tag.len] = `:`
		mut h := p + tag.len + 1
		for k in 0 .. 8 {
			jrn_pay_hex8(h, st[k])
			h += 8
		}
		p[al] = 0
		q := w.take_text(tl + 1)
		vmemcpy(q, kt.str, kt.len)
		q[kt.len] = `\n`
		q[tl] = 0
		t = q.vstring_literal_with_len(tl)
		a = p.vstring_literal_with_len(al)
	}
	g_jrn_kept_seen++
	if g_jrn_kept_seen & 255 == 1 {
		ot, oa := jrn_run_payload_node(event) or {
			g_jrn_kept_off = true
			return none
		}
		if ot != t || oa != a {
			g_jrn_kept_off = true
			return ot, oa
		}
	}
	g_jrn_kept_n++
	return t, a
}

// jrn_payload_counts — the run lane's payload counters, for a reader's tests (fabric's served
// publish, connector#55 P10): the direct writer's walks of a node, the payloads the node lane
// wrote, the payloads answered from a kept text
pub fn jrn_payload_counts() (u64, u64, u64) {
	return g_jrn_pay_walk, g_jrn_pay_node, g_jrn_kept_n
}
