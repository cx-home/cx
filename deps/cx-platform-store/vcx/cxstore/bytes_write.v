module cxstore

// The byte writers of the refs, lineage and digest images (cx-platform-store#26).
// An array push or element store calls the collector's write barrier
// (vgc_wb_store, V's builtin array.v) whatever the element type, and a bulk
// load's level images were written one push a byte: a u64 field cost eight
// barriers, a digest thirty-two. These grow the buffer once for a field and
// write its bytes through the buffer's pointer. A byte holds no pointer, so a
// store of one carries no barrier (cgen gen_cm_write_barrier). The bytes are
// the ones the pushes wrote.

// bytes_reserve grows `b` by `n` bytes and answers the offset of the first. A
// slice of another buffer is copied to a buffer of its own first, as a push
// onto it would be, so the parent's bytes past the slice stay untouched.
@[inline]
pub fn bytes_reserve(mut b []u8, n int) int {
	if b.flags.has(.is_slice) {
		b = b.clone()
	}
	at := b.len
	unsafe { b.grow_len(n) }
	return at
}

// bytes_put appends the `n` bytes at `p`.
@[inline]
pub fn bytes_put_ptr(mut b []u8, p &u8, n int) {
	if n <= 0 {
		return
	}
	at := bytes_reserve(mut b, n)
	unsafe { vmemcpy(&u8(b.data) + at, p, n) }
}

// bytes_put appends `d`.
@[inline]
pub fn bytes_put(mut b []u8, d []u8) {
	if d.len > 0 {
		bytes_put_ptr(mut b, unsafe { &u8(d.data) }, d.len)
	}
}

// bytes_put_u8 appends one byte.
@[inline]
pub fn bytes_put_u8(mut b []u8, v u8) {
	at := bytes_reserve(mut b, 1)
	unsafe {
		p := &u8(b.data)
		p[at] = v
	}
}

// bytes_put_le appends the low `n` bytes of `v`, least significant first.
@[inline]
pub fn bytes_put_le(mut b []u8, v u64, n int) {
	at := bytes_reserve(mut b, n)
	unsafe {
		p := &u8(b.data)
		for i in 0 .. n {
			p[at + i] = u8(v >> (8 * i))
		}
	}
}

// bytes_set_le writes the low `n` bytes of `v`, least significant first, over
// b[at..at + n] (which must be within b).
@[inline]
pub fn bytes_set_le(mut b []u8, at int, v u64, n int) {
	if at < 0 || at + n > b.len {
		panic('cxstore.bytes_set_le: ${at}..${at + n} is outside the buffer of ${b.len}')
	}
	unsafe {
		p := &u8(b.data)
		for i in 0 .. n {
			p[at + i] = u8(v >> (8 * i))
		}
	}
}
