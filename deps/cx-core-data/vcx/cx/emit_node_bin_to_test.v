module cx

// emit_node_bin_to_test.v — https://github.com/cx-home/cx-platform-store/issues/174: node_bin_len is
// emit_node_bin's length; emit_node_bin_to appends emit_node_bin's bytes behind what `out` holds,
// writing in place (no buffer allocated) when `out` has the room, and growing it once when not.

fn enbt_nodes() []Node {
	d := parse('[at identity="vendor/records/100001" address="sha256:0f3a9c1000000001b7e1" at="2026-12-09T22:00:01Z"] [index count=3 [a x=1] "text" [b [c y=true]]] [e]') or {
		panic(err)
	}
	mut ns := d.elements.clone()
	ns << mk_string('a sole string')
	ns << mk_int(42)
	return ns
}

fn test_emit_node_bin_to_writes_emit_node_bins_bytes_174() {
	for n in enbt_nodes() {
		want := emit_node_bin(n)
		assert node_bin_len(n) == want.len
		// behind a header, with the room
		mut out := []u8{cap: 4 + want.len}
		out << [u8(9), 8, 7, 6]
		emit_node_bin_to(mut out, n)
		assert out[..4] == [u8(9), 8, 7, 6]
		assert out[4..] == want
		// with no room: grown, the header kept
		mut small := [u8(1), 2]
		emit_node_bin_to(mut small, n)
		assert small[..2] == [u8(1), 2]
		assert small[2..] == want
		assert small.cap == small.len
	}
}

fn test_emit_node_bin_to_allocates_no_buffer_with_the_room_174() {
	$if !vgc ? {
		return
	}
	ns := enbt_nodes()
	mut lens := 0
	for n in ns {
		lens += node_bin_len(n)
	}
	gc_collect()
	mut a0 := gc_total_allocated()
	for n in ns {
		_ = emit_node_bin(n)
	}
	a_emit := gc_total_allocated() - a0
	mut out := []u8{cap: 4096}
	gc_collect()
	a0 = gc_total_allocated()
	for n in ns {
		emit_node_bin_to(mut out, n)
	}
	a := gc_total_allocated() - a0
	// what encode itself allocates is the same either way; emit_node_bin adds each node's buffer
	assert a + u64(lens) <= a_emit, 'emit_node_bin_to allocated ${a} B with the room; emit_node_bin ${a_emit} B for ${lens} B of bytes'
}
