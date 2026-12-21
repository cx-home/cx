module code

import cx

// bytes_row_once_unit_test.v — https://github.com/cx-home/cx-private/issues/2119 M4 'a garbage-free
// row' (design-private2119f RULED 07:39 ET 12-05). A [par] bytes map's rows live once, but each
// row made about its own size again in garbage (bytes_pack_ints built a []u8, then bytes_val
// copied it into the value's block; the format's runs were parsed into a fresh array a row), so
// the collector's headroom — which climbs to 32 MB as the rows' live set grows — filled with it:
// the test analogue's map alone peaked ~66 MB for 34 MB of rows on box-1. A row now writes its
// octets once, into the block its value holds; a format's runs are read once (a published
// cache); bytes-repeat and bytes-from-string-utf8 write their octets once too.
// CX_BYTES_ROW_ONCE=0 is the arm before. Read here as the collector counts it: what N calls
// allocate (bytes_since_gc, no collection between) minus the N answers' own octets.

fn bro_seq(vals []int) cx.Node {
	mut items := []cx.Node{cap: vals.len}
	for v in vals {
		items << cx.mk_int(v)
	}
	return cx.mk_sequence_node(cx.SequenceNode{ items: items })
}

// bro_garbage: the bytes F's N calls allocate beyond their answers' octets, per call (-1: a
// collection ran between every try)
fn bro_garbage(n int, keep int, f fn () cx.Node) i64 {
	mut kept := []cx.Node{cap: n}
	for _ in 0 .. 5 {
		kept.clear()
		c0 := gc_cycles()
		a0 := i64(gc_heap_usage().bytes_since_gc)
		for _ in 0 .. n {
			kept << f()
		}
		a1 := i64(gc_heap_usage().bytes_since_gc)
		if gc_cycles() == c0 && a1 >= a0 {
			return (a1 - a0) / i64(n) - i64(keep)
		}
	}
	return -1
}

const bro_vals = []i64{len: 250, init: index % 256}

fn bro_pack() cx.Node {
	return bytes_pack_ints('250B', unsafe { &i64(bro_vals.data) }, 250) or { panic('no pack') }
}

fn test_a_packed_row_allocates_only_its_octets() {
	defer {
		g_bytes_row_once = -1
	}
	// the answers as before
	g_bytes_row_once = 1
	a := bro_pack()
	g_bytes_row_once = 0
	b := bro_pack()
	assert a.bytes_octets() or { '' } == b.bytes_octets() or { 'x' }
	g_bytes_row_once = 1
	on := bro_garbage(200, 251, bro_pack)
	g_bytes_row_once = 0
	off := bro_garbage(200, 251, bro_pack)
	println('bytes_row_once: pack 250B garbage a row: ${on} B written once, ${off} B CX_BYTES_ROW_ONCE=0')
	assert on >= 0 && off > 0, 'no quiet read (on ${on}, off ${off})'
	assert on * 5 <= off, 'a packed row leaves ${on} B of garbage, ${off} B before (bar: 80 % less)'
}

fn test_repeat_and_from_string_write_their_octets_once() {
	defer {
		g_bytes_row_once = -1
	}
	unit := bytes_node_of_octets('7;'.clone())
	rep := fn [unit] () cx.Node {
		return bytes_stdlib_builtin('bytes-repeat', [unit, cx.mk_int(400)]) or { panic('no repeat') }
	}
	text := cx.mk_string('row 17 '.repeat(40))
	fs := fn [text] () cx.Node {
		return bytes_stdlib_builtin('bytes-from-string-utf8', [text]) or { panic('no from-string') }
	}
	g_bytes_row_once = 1
	r1 := rep()
	f1 := fs()
	ron := bro_garbage(200, 801, rep)
	fon := bro_garbage(200, 281, fs)
	g_bytes_row_once = 0
	r0 := rep()
	f0 := fs()
	roff := bro_garbage(200, 801, rep)
	foff := bro_garbage(200, 281, fs)
	assert r1.string_value() == r0.string_value() && f1.string_value() == f0.string_value()
	println('bytes_row_once: repeat 800 B garbage ${ron} vs ${roff}; from-string-utf8 280 B garbage ${fon} vs ${foff}')
	assert ron >= 0 && fon >= 0 && roff > 0 && foff > 0
	assert ron * 5 <= roff, 'bytes-repeat leaves ${ron} B, ${roff} before'
	assert fon * 5 <= foff, 'bytes-from-string-utf8 leaves ${fon} B, ${foff} before'
}
