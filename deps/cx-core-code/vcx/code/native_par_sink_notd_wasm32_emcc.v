module code

import cx
import sync

// native_par_sink_notd_wasm32_emcc.v — https://github.com/cx-home/cx-private/issues/2119 F1 'rows
// written in place' (par_sink_image.v says why). native_par_run's host branch makes one NParSink
// a [par] map of opaque items (CX_NATIVE_PAR_SINK != 0); each worker's NIn holds it and the slots
// of the chunk it runs ([slo, shi), native_par_part_hc), and its row pack (native_bytes_pack, a
// bpack site) writes the row at slot slo + sk — the chunk's items run in order, one row an item —
// into the image, n x len octets made by the first row packed (len its width). A pack of another
// width, or past the chunk's slots, makes its own block as before; a slot is written by one pack
// at most, so a value never sees its octets change.

// NParSink: one [par] call's image — N rows, LEN the first packed row's width (0 not yet, -1 no
// image: too large, or an empty row), IMG published by a compare-free store once made
@[heap]
struct NParSink {
mut:
	n   i64
	w   i64
	len i64
	img voidptr
	mu  &sync.Mutex = sync.new_mutex()
	// hold: the collector's trigger held from the image's allocation to the call's end
	// (par_sink_release) — the image is one block of n x len octets, and without the hold its
	// allocation crossed the trigger and a collection stopped every worker inside the call
	hold   GcTriggerHold
	held   bool
	// a0: gc_total_allocated() at the hold — its release charges the call's bytes, the image's
	// among them, to the next collection (native_par_gc_release: one rule for both holds)
	a0 u64
	// jbase: where the sink stands in the opaque list of the call that took it in at its join
	// (the index of the one value appended for it, native_par_join_opqs) — a trim of that
	// list back past it lets the sink go (NIn.sinks_drop); -1 before the join
	jbase int = -1
}

// native_par_sink_hold_mb: what the hold leaves over the image for the call's own small blocks
// (the workers' value lists and the join's: 0.8 MB at 16,000 rows)
const native_par_sink_hold_mb = 4

fn new_par_sink(n i64, w i64) &NParSink {
	return &NParSink{
		n: n
		w: w
	}
}

// par_sink_release gives back the trigger S's image held (the call's end, the caller's thread,
// every worker done); nothing for no sink or no image
fn par_sink_release(sp &NParSink) {
	if isnil(sp) {
		return
	}
	mut s := unsafe { sp }
	s.mu.lock()
	if s.held {
		s.held = false
		native_par_gc_release(s.hold, s.a0)
		g_par_sink_releases++
	}
	s.mu.unlock()
}

// slot: where a row of WIDTH octets at SLOT is written — nil for a row of another width, a slot
// out of the map, or no image. The first row asks for the image (made once, under the lock).
fn (mut s NParSink) slot(width int, slot i64) &u8 {
	mut p := C.atomic_load_ptr(unsafe { &s.img })
	if p == unsafe { nil } {
		s.mu.lock()
		if s.img == unsafe { nil } && s.len == 0 {
			total := s.n * i64(width)
			if width > 0 && s.n > 0 && total < native_par_sink_max {
				// F1 condition (4): no collection starts on the image's allocation
				s.a0 = gc_total_allocated()
				s.hold = gc_hold_trigger_mb(int(total >> 20) + native_par_sink_hold_mb)
				s.held = true
				g_par_sink_holds++
				unsafe {
					mut buf := str_buf_unfilled(int(total) + 1)
					buf[int(total)] = 0
					s.len = width
					C.atomic_store_ptr(&g_par_sink_last, voidptr(&ParSinkImg{
						p:   buf
						len: total
					}))
					C.atomic_store_ptr(&s.img, voidptr(buf))
				}
			} else {
				s.len = -1
			}
		}
		s.mu.unlock()
		p = C.atomic_load_ptr(unsafe { &s.img })
		if p == unsafe { nil } {
			return unsafe { nil }
		}
	}
	if i64(width) != s.len || slot < 0 || slot >= s.n {
		return unsafe { nil }
	}
	return unsafe { &u8(p) + int(slot * i64(width)) }
}

// native_sink_pack: a worker's [$bytes:pack FORMAT V] (N values at VALS) written into its call's
// image at the chunk's next slot, answered as a value viewing that slot; none — the pack's path
// before — for a format that is not integer fields, a row of another width, a pack past the
// chunk's slots or a value out of its field's range (its slot is then never viewed)
fn native_sink_pack(mut ni NIn, format string, vals &i64, n int) ?cx.Node {
	c := pack_runs_once(format) or { return none }
	if !c.ok || c.needed != n {
		return none
	}
	slot := ni.slo + ni.sk
	// every pack of the chunk takes the next slot, written or not: the K-th row of a chunk is
	// its item slo + K
	ni.sk++
	if slot >= ni.shi {
		return none
	}
	mut s := ni.sink
	p := s.slot(c.width, slot)
	if isnil(p) {
		return none
	}
	if !bytes_pack_runs_into(c, vals, p) {
		return none
	}
	return bytes_node_of_octets(unsafe { tos(p, c.width) })
}

// par_sink_slot_of: the slot of S's image that the bytes value A views whole — its octets are
// exactly one slot's (first octet at a slot's start, the row's width) — or -1 for any other
// value (F1b: such a value joins its caller as the slot's handle, native_par_join_opqs)
fn par_sink_slot_of(s &NParSink, a cx.Node) i64 {
	p := C.atomic_load_ptr(unsafe { &s.img })
	if p == unsafe { nil } || s.len <= 0 {
		return -1
	}
	if _ := a.bytes_parts() {
		return -1
	}
	o := a.bytes_octets() or { return -1 }
	if i64(o.len) != s.len {
		return -1
	}
	at := u64(voidptr(o.str))
	b := u64(p)
	if at < b || at >= b + u64(s.n * s.len) {
		return -1
	}
	off := at - b
	if off % u64(s.len) != 0 {
		return -1
	}
	return i64(off / u64(s.len))
}
