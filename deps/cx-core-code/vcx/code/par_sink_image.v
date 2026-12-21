@[has_globals]
module code

import cx
import os

// par_sink_image.v — https://github.com/cx-home/cx-private/issues/2119 F1 'rows written in place'
// (design-private2119c, design addendum 3 section 4, PIECES 13:34 ET 12-05). A [par] map of
// bytes rows under [$bytes:concat ([?splice …])] made one value a row (a 2,001-byte block at
// 16,000, 32 MB of them), a node list at the join, another at the splice and a part list at the
// concat — three collections inside the call. Now a worker writes each row's octets straight into
// ONE image at slot i x len (native_par_sink_notd_wasm32_emcc.v: the length is the first packed
// row's; a row of another length takes the path before) and the row's value views its slot; a
// concat whose parts are the slots of that image end to end, covering it whole, answers the image
// itself — one block, nothing copied. Anything else is the concat as before. CX_NATIVE_PAR_SINK=0:
// the arm before (every row a block of its own).

// g_par_sink_mode: -1 unread, 0 off (CX_NATIVE_PAR_SINK=0), 1 on
__global g_par_sink_mode = int(-1)

// g_par_sink_last: the newest sink image (&ParSinkImg), published whole by a compare-free store
// once its first row is written; a concat reads it (bytes_concat_octets)
__global g_par_sink_last = voidptr(0)

// g_par_sink_answers counts the concats answered as a sink image (a test's)
__global g_par_sink_answers = u64(0)

// g_par_sink_holds / g_par_sink_releases count the trigger holds a sink image took and gave
// back (a test's)
__global g_par_sink_holds = u64(0)
__global g_par_sink_releases = u64(0)

// native_par_sink_max: the image size a sink takes at most (a larger map keeps its rows' blocks)
const native_par_sink_max = i64(1) << 30

fn native_par_sink_on() bool {
	if g_par_sink_mode < 0 {
		g_par_sink_mode = if os.getenv('CX_NATIVE_PAR_SINK') == '0' { 0 } else { 1 }
	}
	return g_par_sink_mode == 1
}

// ParSinkImg: a sink's image — P its first octet, LEN its octets (n rows x len; a NUL after them)
struct ParSinkImg {
	p   &u8 = unsafe { nil }
	len i64
}

// par_sink_image_of answers the concat of ITEMS when they are the slots of the newest sink image
// end to end, covering it whole: the image itself, one block, nothing copied. None for any other
// items (the concat's path before answers them).
fn par_sink_image_of(items []cx.Node) ?cx.Node {
	if items.len < 2 || !native_par_sink_on() {
		return none
	}
	rp := C.atomic_load_ptr(unsafe { &g_par_sink_last })
	if rp == unsafe { nil } {
		return none
	}
	img := unsafe { &ParSinkImg(rp) }
	if img.len <= 0 || isnil(img.p) {
		return none
	}
	mut at := u64(voidptr(img.p))
	end := at + u64(img.len)
	for it in items {
		if _ := it.bytes_parts() {
			return none
		}
		o := it.bytes_octets() or { return none }
		if u64(voidptr(o.str)) != at || o.len <= 0 || at + u64(o.len) > end {
			return none
		}
		at += u64(o.len)
	}
	if at != end {
		return none
	}
	// the image is the answer's now: the note lets it go (a second concat of the same rows copies)
	C.atomic_store_ptr(unsafe { &g_par_sink_last }, unsafe { nil })
	g_par_sink_answers++
	return bytes_node_of_octets(unsafe { tos(img.p, int(img.len)) })
}
