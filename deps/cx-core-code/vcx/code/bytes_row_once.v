@[has_globals]
module code

import cx
import os

// bytes_row_once.v — https://github.com/cx-home/cx-private/issues/2119 M4 'a garbage-free row'
// (design-private2119f RULED 07:39 ET 12-05). A [par] bytes map's rows live once, but each row
// made about its own size again in garbage, and the collector's headroom (32 MB once the rows'
// live set grows) filled with it: the map alone peaked at about twice its rows. A row the bytes
// verbs make now allocates only its octets, written once into the block its value holds:
// bytes-pack (the native [par] row's pack: bytes_pack_ints) with its format's runs read once,
// bytes-repeat and bytes-from-string-utf8. CX_BYTES_ROW_ONCE=0: the arm before.

// g_bytes_row_once: -1 unread, 0 off (CX_BYTES_ROW_ONCE=0), 1 on
__global g_bytes_row_once = int(-1)

// g_pack_runs_last: the last format's runs (&PackRunsOne), published whole by a compare-free
// store; a reader takes it or parses its own (never written after it is published)
__global g_pack_runs_last = voidptr(0)

fn bytes_row_once_on() bool {
	if g_bytes_row_once < 0 {
		g_bytes_row_once = if os.getenv('CX_BYTES_ROW_ONCE') == '0' { 0 } else { 1 }
	}
	return g_bytes_row_once == 1
}

struct PackRunsOne {
	fmt    string
	be     bool
	runs   []PackField
	needed int
	width  int
	ok     bool // integer fields and pad bytes only (what bytes_pack_ints writes)
}

// pack_runs_once: FORMAT's runs, read once while it is the last format packed — a [par] map's
// rows share one format, so a row parses none
fn pack_runs_once(format string) ?&PackRunsOne {
	p := C.atomic_load_ptr(unsafe { &g_pack_runs_last })
	if p != unsafe { nil } {
		c := unsafe { &PackRunsOne(p) }
		if c.fmt == format {
			return c
		}
	}
	be, runs, perr := parse_pack_runs(format, 'bytes/pack')
	if _ := perr {
		return none
	}
	mut needed := 0
	mut width := 0
	mut ok := true
	for f in runs {
		if f.star || f.is_str || (!f.is_pad && f.ch in [`f`, `d`, `?`]) {
			ok = false
		}
		if !f.is_pad {
			needed += f.count
		}
		width += f.count * f.size
	}
	c := &PackRunsOne{
		fmt:    format.clone()
		be:     be
		runs:   runs
		needed: needed
		width:  width
		ok:     ok
	}
	C.atomic_store_ptr(unsafe { &g_pack_runs_last }, voidptr(c))
	return c
}

// bytes_pack_ints_once is bytes_pack_ints with the octets written once, into the block the
// answer holds — no []u8 beside it, no runs parsed for a format packed last. The same answer,
// none in the same cases.
fn bytes_pack_ints_once(format string, vals &i64, n int) ?cx.Node {
	c := pack_runs_once(format) or { return none }
	if !c.ok || c.needed != n {
		return none
	}
	unsafe {
		mut p := str_buf_unfilled(c.width + 1)
		if !bytes_pack_runs_into(c, vals, p) {
			return none
		}
		p[c.width] = 0
		return bytes_node_of_octets(tos(p, c.width))
	}
}

// bytes_pack_runs_into writes the C.width octets of VALS packed by C's runs (an integer-fields
// format, C.ok, C.needed values) at P; false when a value lies outside its field's range
// (bytes_pack_ints' err), P then partly written
fn bytes_pack_runs_into(c &PackRunsOne, vals &i64, dst &u8) bool {
	unsafe {
		mut p := dst
		mut w := 0
		mut vi := 0
		for f in c.runs {
			for _ in 0 .. f.count {
				if f.is_pad {
					p[w] = 0
					w++
					continue
				}
				iv := vals[vi]
				vi++
				bitsv, rerr := pack_int_checked(f, vi, iv)
				if _ := rerr {
					return false
				}
				if c.be {
					for k := f.size - 1; k >= 0; k-- {
						p[w] = u8((bitsv >> (u32(k) * 8)) & 0xFF)
						w++
					}
				} else {
					for k in 0 .. f.size {
						p[w] = u8((bitsv >> (u32(k) * 8)) & 0xFF)
						w++
					}
				}
			}
		}
	}
	return true
}

// bytes_repeat_once: N copies of B's octets end to end, written once into the answer's block
fn bytes_repeat_once(b cx.Node, n i64) ?cx.Node {
	o := b.bytes_octets() or { return none }
	total := i64(o.len) * n
	if total > bytes_length_ceiling {
		return mk_err(bytes_err_length_exc, 'bytes/repeat: result would exceed the 2^32-1 byte ceiling')
	}
	unsafe {
		mut p := str_buf_unfilled(int(total) + 1)
		mut w := 0
		for _ in 0 .. n {
			vmemcpy(p + w, o.str, o.len)
			w += o.len
		}
		p[w] = 0
		return bytes_node_of_octets(tos(p, w))
	}
}

// bytes_of_string_once: S's UTF-8 as a bytes value, copied once into the answer's block
fn bytes_of_string_once(s string) cx.Node {
	unsafe {
		mut p := str_buf_unfilled(s.len + 1)
		vmemcpy(p, s.str, s.len)
		p[s.len] = 0
		return bytes_node_of_octets(tos(p, s.len))
	}
}
