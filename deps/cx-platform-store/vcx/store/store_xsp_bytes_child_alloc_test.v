module store

import cx
import encoding.hex

// cx-platform-store#61 (store-perf stage meter, 11-24: a wire read's client stages on the
// store-compare arm's document): reading a reply's `[body::bytes 0x…]` child allocated ~5x the
// body (1,837 B a read for a 364 B body) — the hex image was sliced past its `0x` (a copy),
// that slice copied again by .bytes(), and only then decoded. The body's octets are decoded
// straight from the scalar's text: the read allocates the body once.
fn bca_reply(n int) (cx.Node, []u8) {
	mut t := '[order id=1'
	for i in 0 .. n {
		t += ' [item sku=s${i} qty=${i % 7} note="a line of text for item ${i}"]'
	}
	t += ']'
	doc := (cx.parse(t) or { panic('p') }).elements[0]
	bin := cx.emit_ast_bin(cx.Document{
		elements: [doc]
	})
	r := cx.parse('[doc hash="h" present=true [body::bytes 0x${bin.hex()}]]') or { panic('r') }
	return r.elements[0], bin
}

fn test_a_reply_body_read_allocates_the_body_once() {
	r, bin := bca_reply(2000)
	_ := sx_bytes_child(r.element(), 'body') or { panic('warm') }
	a0 := gc_total_allocated()
	got := sx_bytes_child(r.element(), 'body') or { panic('body') }
	a1 := gc_total_allocated()
	assert got == bin
	spent := a1 - a0
	assert spent <= u64(bin.len) + 256, 'reading a ${bin.len} B body allocated ${spent} B (${f64(spent) / f64(bin.len):.2f}x the body)'
}

// the image decoder answers what encoding.hex answered for every image it took
fn test_hex_image_answers_as_before() {
	for img in ['0x', '0x00', '0xff10ab', '0xFF10AB', '0x0aBc', '0xabc', '0x0x12', '0xzz', '0x1g',
		'12', '', '0X12', '0x7'] {
		want := if img.starts_with('0x') {
			hex.decode(img[2..]) or { []u8{len: 1, init: 0xee} }
		} else {
			[]u8{len: 1, init: 0xee}
		}
		got := sx_hex_image(img) or { []u8{len: 1, init: 0xee} }
		assert got == want, 'image ${img}'
	}
}
