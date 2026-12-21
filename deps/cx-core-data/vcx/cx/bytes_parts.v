module cx

// bytes_parts.v — a bytes value held as its parts (https://github.com/cx-home/cx-private/issues/2119
// M1, 'no second image'). A concat of many values held as their octets (a [par] map's rows,
// 32 MB of them at mandelbrot's 16,000) copied every part into one block of its own while the
// parts were still held: the rows and their image at once, 83 MB against the Go twin's 37.7,
// though the only reader was the write after it. A BytesParts is the parts end to end, not
// copied: a writer writes them where they are; a concat of one is a longer part list; any
// other reader asks for the octets and gets them joined once (the first reader joins, every
// later one — on any thread — takes the same block).

// BytesParts — the parts of one bytes value, in order, and their total length. `flat` is the
// joined octets once a reader has asked (0 before), set once with a compare-and-swap.
@[heap]
pub struct BytesParts {
pub:
	parts []string
	total int
mut:
	flat voidptr
}

// new_bytes_parts holds `parts` (each a value's octets, never written again) as one bytes
// value of `total` octets; the caller sums them.
pub fn new_bytes_parts(parts []string, total int) &BytesParts {
	return &BytesParts{
		parts: parts
		total: total
	}
}

// octets answers the parts joined, end to end, in one block of their own ended by a NUL —
// made the first time a reader asks; a reader that loses the race takes the winner's block.
pub fn (p &BytesParts) octets() string {
	f := C.atomic_load_ptr(unsafe { &p.flat })
	if f != unsafe { nil } {
		return unsafe { tos(&u8(f), p.total) }
	}
	unsafe {
		mut buf := malloc_noscan(p.total + 1)
		mut w := 0
		for s in p.parts {
			vmemcpy(buf + w, s.str, s.len)
			w += s.len
		}
		buf[w] = 0
		mut expected := voidptr(nil)
		gc_store_barrier(&p.flat)
		if C.atomic_compare_exchange_strong_ptr(&p.flat, &expected, isize(buf)) {
			gc_store_barrier(&p.flat)
			return tos(buf, w)
		}
		return tos(&u8(expected), p.total)
	}
}

// joined reports whether a reader has asked for the octets joined (a test's).
pub fn (p &BytesParts) joined() bool {
	return C.atomic_load_ptr(unsafe { &p.flat }) != unsafe { nil }
}

// sv_parts builds a bytes value held as its parts (BytesParts): a string-kind value, oct
// beside parts, whose octets are the parts joined and whose `0x…` image is rendered on
// string_value(). mk_scalar keeps the parts under the bytes ascription only.
pub fn sv_parts(p &BytesParts) ScalarValue {
	return ScalarValue{
		vkind: .string_kind
		oct:   true
		parts: true
		u:     ScalarPayload{
			p_parts: p
		}
	}
}

// mk_bytes_parts is the bytes scalar held as `p`'s parts (node_flag_oct | node_flag_parts).
pub fn mk_bytes_parts(p &BytesParts) Node {
	return mk_scalar(.bytes_type, sv_parts(p))
}
