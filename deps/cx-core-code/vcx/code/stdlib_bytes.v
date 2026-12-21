@[has_globals]
module code

import cx
import strconv
import encoding.hex
import encoding.base64
import encoding.base32
import encoding.base58
import compress.gzip
import compress.zstd
import compress.deflate
import compress.bzip2
import math
import os

// stdlib_bytes.v — native primitives backing the cx-stdlib/bytes module
// (spec/03-approved/stdlib/bytes.md). Operates on the CXDM `bytes` scalar kind, which
// is carried as a `string` ScalarValue holding the raw byte buffer with
// `data_type: .bytes_type` (see vcx/cx/data_bin.v:526, parser.v:3469).
//
// The bundle's [?def] bodies (vcx/code/stdlib_bundle.v :: stdlib_src_bytes)
// call these primitives under unique `bytes-*` names so they never collide
// with the language-core `invoke_builtin` set (which already owns `length`,
// `slice`, `head`, `tail`, `concat`, `contains`, `find`, etc.).
//
// Error model: spec §5 typed errors are returned as catchable err-values
// (`[err :code … :message …]` via mk_err) — a normal cx.Node result, not a
// thrown EvalError — matching the rest of the evaluator's §9 model.

// CXER codes per spec/03-approved/stdlib/bytes.md §5.
const bytes_err_index_oob    = 'cx-err:CXER2300'
const bytes_err_invalid_hex  = 'cx-err:CXER2301'
const bytes_err_invalid_b64  = 'cx-err:CXER2302'
const bytes_err_invalid_utf8 = 'cx-err:CXER2303'
const bytes_err_decompress   = 'cx-err:CXER2304'
const bytes_err_pack_format  = 'cx-err:CXER2305'
const bytes_err_pack_length  = 'cx-err:CXER2306'
const bytes_err_length_exc   = 'cx-err:CXER2307'

// 2^32-1 byte length ceiling (§2 / §4.4).
const bytes_length_ceiling = i64(4294967295)

// The default `inflate-raw` output bound (bytes.md §3.6.1, RULED: 1402-b).
// 1 MiB, the same number saml's reader takes for `max-bytes`: the caller who
// forgets to set a bound is exactly the caller the bound defends, so the
// default has to be a real one rather than "unbounded".
const bytes_inflate_default_max = i64(1048576)

// #1088 (RULED: 1088-a) — bzip2-decompress's default ceiling. SIXTEEN MiB, not
// inflate-raw's one: that bound defends an unauthenticated SSO redirect carrying a
// deflated SAML request, where a megabyte is already absurd, while this verb reads
// ordinary archives and a one-megabyte default would refuse the common case. It is
// still a real number rather than "unbounded", because bzip2 is the classic
// decompression-bomb format and the caller who forgets to set a bound is exactly
// the caller a bound is for.
const bytes_bzip2_default_max = i64(16777216)

// ── value helpers ───────────────────────────────────────────────────────────

// bytes_node wraps a raw byte buffer as a CXDM bytes scalar.
//
// cx-core-code#77 (with cx-core-data#56, RULED: STREAM-1): a bytes value has
// ONE in-memory form, the `0x…` lower-case hex IMAGE — the form every data
// text reader holds (`[c::bytes 0x41ff]`), the program reader's `0x41ff::bytes`
// literal holds, and every emitter writes. The evaluator used to hold the RAW
// octets here, so a value it built and a value a reader built were two
// representations of one kind: `[$cx:canonical [x [$bytes:from-hex "41ff"]]]`
// emitted the octets verbatim (CXER4100 on re-read), and a parsed bytes value
// read by a bytes verb answered its image's characters (`$bytes:length` 6, not
// 2). Every producer goes through here (or bytes_image), every reader through
// scalar_octets / scalar_text, so the octets exist only inside a verb.
pub fn bytes_node(buf []u8) cx.Node {
	return cx.mk_scalar(.bytes_type, cx.sv_string(bytes_image(buf)))
}

// bytes_value_image answers N's image when N is a bytes value whose image
// reads — `0x` (or `0X`) and an even count of hex digits, what
// bytes_image_octets decodes — none otherwise (a string, a payload that is
// not an image: the readers' octet path, scalar_octets, takes those).
fn bytes_value_image(n cx.Node) ?string {
	if !n.is_scalar_node() || n.scalar_kind() != .bytes_type {
		return none
	}
	v := n.scalar_value()
	if !v.is_string() || v.is_octets() {
		// a value held as its octets has no image at hand: the octet path reads it
		return none
	}
	s := v.string_value()
	if s.len < 2 || s[0] != `0` || (s[1] != `x` && s[1] != `X`) || s.len % 2 != 0 {
		return none
	}
	for k in 2 .. s.len {
		if !s[k].is_hex_digit() {
			return none
		}
	}
	return s
}

fn bytes_hex_nibble(c u8) u8 {
	return if c <= `9` { c - `0` } else if c >= `a` { c - `a` + 10 } else { c - `A` + 10 }
}

// bytes_concat_images is bytes-concat over parts that are all bytes values
// whose image reads (bytes_image_octets would decode it): the answer's image
// is `0x` + each part's hex digits, lower-cased, written once into one
// buffer sized up front — no part decoded, no octet buffer (cx-examples#249:
// mandelbrot's block of 1,024 rows decoded each row and built the block's
// octets and then its image; 48 parts of 1 MB peaked at 349 MB). The same
// image bytes_node gives the concatenated octets, and the same ceiling err.
// None — the octet path — when any part is a string or not an image.
fn bytes_concat_images(items []cx.Node) ?cx.Node {
	mut total := i64(0)
	mut imgs := []string{cap: items.len}
	for it in items {
		s := bytes_value_image(it) or { return none }
		imgs << s
		total += i64((s.len - 2) / 2)
		if total > bytes_length_ceiling {
			return mk_err(bytes_err_length_exc,
				'bytes/concat: result would exceed the 2^32-1 byte ceiling')
		}
	}
	n := int(2 * total + 2)
	mut img := []u8{len: n + 1}
	img[0] = `0`
	img[1] = `x`
	mut j := 2
	for s in imgs {
		for k in 2 .. s.len {
			c := s[k]
			img[j] = if c >= `A` && c <= `F` { c + 32 } else { c }
			j++
		}
	}
	img[n] = 0
	return cx.mk_scalar(.bytes_type, cx.sv_string(unsafe { tos(&u8(img.data), n) }))
}

// bytes_image is a buffer's bytes image: `0x` + lower-case hex.
//
// cx-core-code#140: ONE allocation, sized up front — `0x`, the two hex digits
// of every byte, the NUL V strings carry — and the string takes that buffer
// as its own (tos: no copy). `'0x' + hex.encode(buf)` was four: hex.encode
// grows an unsized array byte by byte (its doublings allocate ~4x the image),
// copies it into a string, and the concatenation copies that once more — a
// 1 MB read-file-bytes cost +11.2 MB of resident memory where the image is
// 2 MB. The image is the value's one in-memory form (above), so this is the
// whole cost of building a bytes value from octets; the octets the caller
// read are garbage once this returns.
pub fn bytes_image(buf []u8) string {
	n := 2 * buf.len + 2
	unsafe {
		mut p := malloc_noscan(n + 1)
		bytes_image_into(p, &u8(buf.data), buf.len)
		p[n] = 0
		return tos(p, n)
	}
}

// bytes_image_into writes `0x` and the two lower-case digits of each of the
// LEN octets at SRC into P (2 * LEN + 2 bytes; no NUL).
@[unsafe]
fn bytes_image_into(p &u8, src &u8, len int) {
	unsafe {
		mut q := p
		q[0] = `0`
		q[1] = `x`
		bytes_digits_into(q + 2, src, len)
	}
}

// the digits of octets and back, sixteen octets a step (cx_hex_kernels.c)
#include "cx_hex_kernels.c"

fn C.cx_hex_digits(dst &u8, src &u8, n usize)
fn C.cx_hex_octets(dst &u8, src &u8, n usize) int

// bytes_digits_into writes the two lower-case digits of each of the LEN octets
// at SRC into P (2 * LEN bytes) — sixteen octets a step, by arithmetic on the
// bytes (cx_hex_digits; it was a table lookup a digit through a pointer
// (https://github.com/cx-home/cx-private/issues/2052: `img[j] = …` was an
// array_set and a memmove a digit before that, 38 % of a native read-bytes
// loop). SRC may be P + LEN or further (the octets read into the digits' own
// tail): cx_hex_digits copies a block's octets out before it writes their
// digits, which end at or before the next block's octets.
@[unsafe]
fn bytes_digits_into(p &u8, src &u8, len int) {
	if len > 0 {
		C.cx_hex_digits(p, src, usize(len))
	}
}

const bytes_hex_lower = '0123456789abcdef'

// bytes_image_of_file is the bytes image of PATH's octets, built WITHOUT the
// octets ever being whole in memory (cx-core-code#140): the image is sized
// once from the file's size (`0x` + two digits a byte) and the file is read
// through one 64 KB chunk straight into it, so a read's peak over the floor
// is the image plus one chunk — not the image plus a file-sized buffer. A
// file whose size cannot be read up front (a pipe, a special file, size 0)
// is slurped and imaged the plain way. A file that shrinks under the read
// yields the image of what was read; one that grows is read to its size at
// the open. A stream (a pipe, FIFO or socket: /dev/stdin under
// `producer | cx …`) is read to its end (cx-core-code#241: a pipe's st_size
// is the bytes buffered in it, at most 64 KB, and was taken for its size).
pub fn bytes_image_of_file(path string) !string {
	if file_is_stream(path) {
		return bytes_image(read_stream_to_end(path)!)
	}
	size := os.file_size(path)
	if size == 0 || size > u64(max_int / 2 - 2) {
		buf := os.read_bytes(path)!
		return bytes_image(buf)
	}
	mut f := os.open(path)!
	defer {
		f.close()
	}
	n := int(2 * size + 2)
	mut img := []u8{len: n + 1}
	img[0] = `0`
	img[1] = `x`
	mut chunk := []u8{len: bytes_image_chunk}
	mut j := 2
	for j < n {
		mut want := (n - j) / 2
		if want > chunk.len {
			want = chunk.len
		}
		got := f.read_into_ptr(chunk.data, want) or { break }
		if got <= 0 {
			break
		}
		unsafe { bytes_digits_into(&u8(img.data) + j, &u8(chunk.data), got) }
		j += 2 * got
	}
	img[j] = 0
	return unsafe { tos(&u8(img.data), j) }
}

const bytes_image_chunk = 65536

// file_is_stream: PATH (followed through links: /dev/stdin is one) names a
// pipe, FIFO or socket — content with no size up front, whose size probe
// fails (fseek on a pipe) or answers only what is buffered (a pipe's st_size)
// (spec/03-approved/stdlib/io.md §1; cx-core-code#241). A character device is
// not one here: /dev/null and a redirected tty read as before, and /dev/zero
// is never read to an end that does not come.
pub fn file_is_stream(path string) bool {
	st := os.stat(path) or { return false }
	return st.get_filetype() in [.fifo, .socket]
}

// read_stream_to_end is the octets of the stream PATH from where it stands to
// its end, read in 64 KB chunks (the whole-file reads of io.md §1 over a
// stream: file_is_stream).
pub fn read_stream_to_end(path string) ![]u8 {
	mut f := os.open(path)!
	defer {
		f.close()
	}
	mut out := []u8{cap: bytes_image_chunk}
	mut chunk := []u8{len: bytes_image_chunk}
	for {
		got := f.read_into_ptr(chunk.data, chunk.len) or {
			if err is os.Eof {
				break
			}
			return err
		}
		if got <= 0 {
			break
		}
		unsafe { out.push_many(chunk.data, got) }
	}
	return out
}

// bytes_node_of_image wraps an image bytes_image / bytes_image_of_file built
// as the bytes value it is (the image IS the value's in-memory form).
pub fn bytes_node_of_image(img string) cx.Node {
	return cx.mk_scalar(.bytes_type, cx.sv_string(img))
}

// g_bytes_octets_text counts the to-string-utf8 answers that were a value's own octets (a test's).
__global g_bytes_octets_text = u64(0)

// bytes_val is what a bytes verb answers for the octets it made: a value held as those octets,
// copied once into a block of their own (bytes_node_of_octets) — not their image, two digits an
// octet, which the next verb decoded again
// (https://github.com/cx-home/cx-private/issues/2052: mandelbrot's rows and blocks). A reader of
// the string gets the image rendered then, as for a read's value.
fn bytes_val(buf []u8) cx.Node {
	return bytes_node_of_octets(buf.bytestr())
}

// g_bytes_concat_octets counts the concats that joined parts held as octets (a test's).
__global g_bytes_concat_octets = u64(0)

// bytes_concat_octets is bytes-concat over parts that are all values held as their octets: the
// answer holds those octets end to end, written once into one block sized up front — no part
// copied out first, no digit written. The same ceiling err. None when any part is not held so
// (an image, a string): the image path or the octet path answers.
fn bytes_concat_octets(items []cx.Node) ?cx.Node {
	if r := par_sink_image_of(items) {
		// F1 (https://github.com/cx-home/cx-private/issues/2119): a [par] map's rows written in
		// place — their image whole, nothing copied (par_sink_image.v)
		return r
	}
	mut total := i64(0)
	mut nparts := 0
	for it in items {
		if p := it.bytes_parts() {
			// a part list (https://github.com/cx-home/cx-private/issues/2119 M1): its parts,
			// never joined for a concat
			total += i64(p.total)
			nparts += p.parts.len
		} else {
			o := it.bytes_octets() or { return none }
			total += i64(o.len)
			nparts++
		}
		if total > bytes_length_ceiling {
			return mk_err(bytes_err_length_exc,
				'bytes/concat: result would exceed the 2^32-1 byte ceiling')
		}
	}
	if items.len == 0 {
		return none
	}
	if total >= g_bytes_parts_min && bytes_parts_on() {
		// M1: at or above CX_BYTES_PARTS_MIN the answer is the parts themselves
		// (bytes_parts.v) — a write takes them where they lie, no second image
		return bytes_concat_parts(items, total, nparts)
	}
	unsafe {
		mut p := str_buf_unfilled(int(total) + 1)
		mut w := 0
		for it in items {
			if q := it.bytes_parts() {
				for o in q.parts {
					vmemcpy(p + w, o.str, o.len)
					w += o.len
				}
				continue
			}
			o := it.bytes_octets() or { return none }
			vmemcpy(p + w, o.str, o.len)
			w += o.len
		}
		p[w] = 0
		g_bytes_concat_octets++
		return bytes_node_of_octets(tos(p, w))
	}
}

// bytes_node_of_octets wraps octets its caller wrote into a block of their own (ended by a NUL,
// never written again) as a bytes value held as those octets (cx-core-data's sv_octets): a reader
// that wants octets takes them, any other gets the `0x…` image rendered when it asks — the one
// form every reader holds (cx-core-code#77), as before
// (https://github.com/cx-home/cx-private/issues/2052).
pub fn bytes_node_of_octets(o string) cx.Node {
	return cx.mk_scalar(.bytes_type, cx.sv_octets(o))
}

// bytes_image_octets decodes a bytes image (`0x` / `0X` + an even run of hex
// digits, either case); none for any text that is not one.
pub fn bytes_image_octets(s string) ?[]u8 {
	if s.len < 2 || s[0] != `0` || (s[1] != `x` && s[1] != `X`) || s.len % 2 != 0 {
		return none
	}
	if s.len == 2 {
		return []u8{}
	}
	// a lookup a digit into one buffer, the octets' own, NUL after them (to-string-utf8 takes
	// it as its string) — https://github.com/cx-home/cx-private/issues/2052: encoding.hex's
	// decode copied the digits, then called char2nibble and pushed a byte at a time (56 % of a
	// native read-bytes + to-string-utf8 loop)
	m := (s.len - 2) / 2
	unsafe {
		mut p := str_buf_unfilled(m + 1)
		sp := s.str + 2
		// sixteen octets a step, by arithmetic on the digits (cx_hex_octets: it was a lookup
		// an octet for a long image, two for a short one)
		if C.cx_hex_octets(p, sp, usize(m)) != 0 {
			return none
		}
		p[m] = 0
		return p.vbytes(m)
	}
}

// scalar_octets reads a string-payload scalar as octets: a bytes value is
// its image decoded, a string its UTF-8. A bytes payload that is not an image
// is taken as the octets themselves — the bridge for a producer outside this
// repository that has not moved to bytes_node yet (cx-core-code#77).
pub fn scalar_octets(n cx.Node, v cx.ScalarValue) []u8 {
	// a value held as its octets (a read's, bytes_node_of_octets): a copy of them, the
	// caller's own to change — no image is rendered to be decoded
	if o := v.octets() {
		return o.bytes()
	}
	s := v.string_value()
	if n.scalar_kind() == .bytes_type {
		if b := bytes_image_octets(s) {
			return b
		}
	}
	return s.bytes()
}

// attr_octets reads attribute `name` of el as octets: a bytes-ascribed
// attribute is its image decoded (cx-core-code#77), any other its text's UTF-8.
pub fn attr_octets(el cx.Element, name string) ?[]u8 {
	for a in el.attrs {
		if a.name == name {
			s := cx.scalar_value_str_public(a.value)
			if (a.data_type() or { '' }) == 'bytes' {
				if b := bytes_image_octets(s) {
					return b
				}
			}
			return s.bytes()
		}
	}
	return none
}

// scalar_text reads a string-payload scalar as text: a bytes value is its
// image decoded (the octets as a V string, as the raw form used to read), a
// string itself. The readers of a "string or bytes" operand call it.
pub fn scalar_text(n cx.Node, v cx.ScalarValue) string {
	if o := v.octets() {
		return o
	}
	s := v.string_value()
	if n.scalar_kind() == .bytes_type {
		if b := bytes_image_octets(s) {
			return b.bytestr()
		}
	}
	return s
}

// bytes_encode_base64 is THE base64 encoder in this tree — RFC 4648 §4,
// standard alphabet, PADDED (bytes.md §3.4). `bytes-to-base64` is its
// original caller; it is named and exported so cx-stdlib/sasl can reach it
// rather than defining a second encoder (spec/03-approved/stdlib/sasl.md
// §3.4: "a second base64 in the tree is the duplication that module was
// created to prevent"). Extracting the call is the whole change — the arm
// above encodes exactly as it did.
pub fn bytes_encode_base64(b []u8) string {
	return base64.encode(b)
}

// string_node wraps a string as a CXDM string scalar.
pub fn bytes_string_node(s string) cx.Node {
	return cx.mk_string(s)
}

// int_node wraps an i64 as a CXDM int scalar.
pub fn bytes_int_node(n i64) cx.Node {
	return cx.mk_int(n)
}

// bool_node wraps a bool as a CXDM bool scalar.
fn bytes_bool_node(b bool) cx.Node {
	return cx.mk_bool(b)
}

// arg_bytes_ro is arg_bytes for a verb that only READS its operand: a value held as its octets
// is answered as a view of them where they lie, never copied, so a read of a few octets of a
// long value costs those octets, not the value's length
// (https://github.com/cx-home/cx-private/issues/2170: arg_bytes's copy made a decoder's walk of
// an n-byte value n^2 bytes). The caller must not change the answer; any other value is
// arg_bytes's own answer.
pub fn arg_bytes_ro(n cx.Node) ?[]u8 {
	if o := n.bytes_octets() {
		return unsafe { o.str.vbytes(o.len) }
	}
	return arg_bytes(n)
}

// arg_bytes extracts the raw byte buffer from a bytes-or-string scalar arg.
// Accepts both .bytes_type and .string_type payloads (both carry a string
// ScalarValue) so a string literal can stand in for a bytes value in
// composition. Returns none for non-scalar or non-string-payload nodes.
pub fn arg_bytes(n cx.Node) ?[]u8 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_octets(n, v)
		}
	}
	// R-A8 (#955). These four readers are SHARED (bytes + diagram), so the
	// owning module is left blank and recovered from the primitive's own
	// leading segment at the chain head (stdlib_operand_fault.v).
	note_operand_fault('', '', 'bytes', n)
	return none
}

// arg_string extracts a UTF-8 string from a string/bytes scalar arg.
pub fn arg_string(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_text(n, v)
		}
	}
	note_operand_fault('', '', 'string', n)
	return none
}

// arg_int extracts an i64 from an int scalar arg.
pub fn arg_int(n cx.Node) ?i64 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_int() {
			return v.int_value()
		}
	}
	if v := index_from_bigint(n) {
		return v
	}
	note_operand_fault('', '', 'int', n)
	return none
}

// arg_items returns the element list of a sequence / array arg, or none.
//
// cx-core-code#18: a comprehension's value is a Sequence (code.md §7) carried
// as the unnamed envelope element, so the unnamed name reads as a sequence
// too, as iterate() reads it — a [?for] argument packs as its literal twin.
pub fn arg_items(n_in cx.Node) ?[]cx.Node {
	n := meta_unwrap(n_in)
	match n.kind() {
		.sequence_node { return n.sequence_node().items }
		.array_node { return n.array_items() }
		// cx-private#1821 §9 (gap-285, RULED: GAPS-2): a comprehension's
		// sequence arrives as the ANONYMOUS multi-result element (name '') or
		// as a lazy iterator; both are sequences, as strings:join, math:sum and
		// a `::[sequence any]` [?def] already read them. They used to be
		// refused "expects sequence, got a 2-item sequence" — a refusal that
		// contradicted itself.
		.iterator_node { return iterate(n) }
		.element {
			n_el := n.element()
			if n_el.name == '' || n_el.name == '__cx_seq__' || n_el.name == '__cx_arr__' {
				return n_el.items
			}
			note_operand_fault('', '', 'sequence', n)
			return none
		}
		else {
			note_operand_fault('', '', 'sequence', n)
			return none
		}
	}
}

// bytes_seq_value is the plain sequence a `(…)` literal builds at runtime —
// the `__cx_seq__` marker element (eval.v seq_marker_name), the carrier every
// sequence reader takes ($count, `=`, sequence patterns, strings:format). A
// bare cx.SequenceNode is the PARSED shape: answered from a native it printed
// as a sequence but counted as one item and compared unequal to the sequence
// it printed as (cx-private#1818 §10).
fn bytes_seq_value(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{ name: seq_marker_name, items: items })
}

// seq_node builds a paren-sequence value from a list of byte buffers.
fn bytes_seq_node(parts [][]u8) cx.Node {
	mut items := []cx.Node{cap: parts.len}
	for p in parts {
		items << bytes_node(p)
	}
	return bytes_seq_value(items)
}

// ── dispatch ──────────────────────────────────────────────────────────────

// bytes_bound_opt_keys is the closed option key set of inflate-raw and
// bzip2-decompress (bytes.md §3.6.1, §3.6.2: `max-bytes`); any other key is refused by
// name (README §4.1, cx-private#1812, case bytes-077; RULED: GAPS-1).
const bytes_bound_opt_keys = ['max-bytes']

pub fn bytes_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		// §3.1 inspection
		'bytes-length' {
			if args.len != 1 { return none }
			if o := args[0].bytes_octets() {
				// a value held as its octets: their count
				return bytes_int_node(i64(o.len))
			}
			if img := bytes_value_image(args[0]) {
				// a bytes value's length read off its image, not decoded
				// (cx-examples#249)
				return bytes_int_node(i64((img.len - 2) / 2))
			}
			b := arg_bytes(args[0]) or { return none }
			return bytes_int_node(i64(b.len))
		}
		'bytes-at' {
			if args.len != 2 { return none }
			if o := args[0].bytes_octets() {
				// a value held as its octets: the octet read where it lies — arg_bytes answers
				// a copy of all of them, which made a decoder's walk of an n-byte value n^2
				// bytes (https://github.com/cx-home/cx-private/issues/2170)
				i := arg_int(args[1]) or { return none }
				if i < 0 || i >= i64(o.len) {
					return mk_err(bytes_err_index_oob,
						'bytes/at: index ${i} out of range for length ${o.len}')
				}
				return bytes_int_node(i64(unsafe { o.str[i] }))
			}
			b := arg_bytes(args[0]) or { return none }
			i := arg_int(args[1]) or { return none }
			if i < 0 || i >= i64(b.len) {
				return mk_err(bytes_err_index_oob,
					'bytes/at: index ${i} out of range for length ${b.len}')
			}
			return bytes_int_node(i64(b[i]))
		}
		'bytes-octets' {
			// gap-252 (#1818 §33): the octets as a sequence of ints, 0 … 255
			// (Python's list(b)) — every hash starts from them.
			if args.len != 1 { return none }
			b := arg_bytes_ro(args[0]) or { return none }
			mut items := []cx.Node{cap: b.len}
			for octet in b {
				items << bytes_int_node(i64(octet))
			}
			// The sequence a literal builds (bytes_seq_value), as unpack's: a
			// SequenceNode counted as ONE item ([$count] of the octets of
			// '0102' was 1, of '' was 1 — red on the wave-2 union).
			return bytes_seq_value(items)
		}
		'bytes-is-empty' {
			if args.len != 1 { return none }
			b := arg_bytes_ro(args[0]) or { return none }
			return bytes_bool_node(b.len == 0)
		}
		'bytes-equals' {
			if args.len != 2 { return none }
			a := arg_bytes_ro(args[0]) or { return none }
			b := arg_bytes_ro(args[1]) or { return none }
			return bytes_bool_node(a == b)
		}
		'bytes-ct-equals' {
			if args.len != 2 { return none }
			a := arg_bytes_ro(args[0]) or { return none }
			b := arg_bytes_ro(args[1]) or { return none }
			// §3.1 / §4.5: different length → false via fast path; the
			// constant-time guarantee holds only over equal-length inputs
			// (matches Python hmac.compare_digest).
			if a.len != b.len {
				return bytes_bool_node(false)
			}
			mut diff := u8(0)
			for i in 0 .. a.len {
				diff |= a[i] ^ b[i]
			}
			return bytes_bool_node(diff == 0)
		}
		// §3.2 slicing + search
		'bytes-slice' {
			if args.len != 3 { return none }
			if o := args[0].bytes_octets() {
				// a value held as its octets: the answer is a copy of the slice alone, never
				// of the whole value first (https://github.com/cx-home/cx-private/issues/2170)
				start := arg_int(args[1]) or { return none }
				end := arg_int(args[2]) or { return none }
				n := i64(o.len)
				mut s := if start < 0 { start + n } else { start }
				mut e := if end < 0 { end + n } else { end }
				if s < 0 { s = 0 }
				if e < 0 { e = 0 }
				if s > n { s = n }
				if e > n { e = n }
				if s >= e {
					return bytes_val([]u8{})
				}
				unsafe {
					m := int(e - s)
					mut p := str_buf_unfilled(m + 1)
					vmemcpy(p, o.str + int(s), m)
					p[m] = 0
					return bytes_node_of_octets(tos(p, m))
				}
			}
			b := arg_bytes(args[0]) or { return none }
			start := arg_int(args[1]) or { return none }
			end := arg_int(args[2]) or { return none }
			n := i64(b.len)
			// §4.1 — Python-style negative indices + clamp to length.
			mut s := if start < 0 { start + n } else { start }
			mut e := if end < 0 { end + n } else { end }
			if s < 0 { s = 0 }
			if e < 0 { e = 0 }
			if s > n { s = n }
			if e > n { e = n }
			if s >= e {
				return bytes_val([]u8{})
			}
			return bytes_val(b[s..e].clone())
		}
		'bytes-head' {
			if args.len != 2 { return none }
			b := arg_bytes_ro(args[0]) or { return none }
			n := arg_int(args[1]) or { return none }
			mut k := if n < 0 { i64(0) } else { n }
			if k > i64(b.len) { k = i64(b.len) }
			return bytes_val(b[..k].clone())
		}
		'bytes-tail' {
			if args.len != 2 { return none }
			b := arg_bytes_ro(args[0]) or { return none }
			n := arg_int(args[1]) or { return none }
			mut k := if n < 0 { i64(0) } else { n }
			if k > i64(b.len) { k = i64(b.len) }
			return bytes_val(b[i64(b.len) - k..].clone())
		}
		'bytes-concat' {
			if args.len != 1 { return none }
			items := arg_items(args[0]) or { return none }
			if r := bytes_concat_octets(items) {
				return r
			}
			if r := bytes_concat_images(items) {
				return r
			}
			// §4.4 — ceiling check before allocation.
			mut total := i64(0)
			mut bufs := [][]u8{cap: items.len}
			for it in items {
				p := arg_bytes(it) or { return none }
				total += i64(p.len)
				if total > bytes_length_ceiling {
					return mk_err(bytes_err_length_exc,
						'bytes/concat: result would exceed the 2^32-1 byte ceiling')
				}
				bufs << p
			}
			mut out := []u8{cap: int(total)}
			for p in bufs {
				out << p
			}
			return bytes_val(out)
		}
		'bytes-repeat' {
			if args.len != 2 { return none }
			if bytes_row_once_on() {
				// M4 (https://github.com/cx-home/cx-private/issues/2119): written once
				if k := arg_int(args[1]) {
					if k > 0 {
						if r := bytes_repeat_once(args[0], k) {
							return r
						}
					}
				}
			}
			b := arg_bytes(args[0]) or { return none }
			n := arg_int(args[1]) or { return none }
			if n <= 0 {
				return bytes_val([]u8{})
			}
			// §4.4 — ceiling check before allocation.
			total := i64(b.len) * n
			if total > bytes_length_ceiling {
				return mk_err(bytes_err_length_exc,
					'bytes/repeat: result would exceed the 2^32-1 byte ceiling')
			}
			mut out := []u8{cap: int(total)}
			for _ in 0 .. n {
				out << b
			}
			return bytes_val(out)
		}
		'bytes-find' {
			if args.len != 2 { return none }
			hay := arg_bytes_ro(args[0]) or { return none }
			needle := arg_bytes_ro(args[1]) or { return none }
			return bytes_int_node(i64(bytes_index_of(hay, needle)))
		}
		'bytes-contains' {
			if args.len != 2 { return none }
			hay := arg_bytes_ro(args[0]) or { return none }
			needle := arg_bytes_ro(args[1]) or { return none }
			return bytes_bool_node(bytes_index_of(hay, needle) >= 0)
		}
		'bytes-starts-with' {
			if args.len != 2 { return none }
			b := arg_bytes_ro(args[0]) or { return none }
			prefix := arg_bytes_ro(args[1]) or { return none }
			if prefix.len > b.len {
				return bytes_bool_node(false)
			}
			return bytes_bool_node(b[..prefix.len] == prefix)
		}
		'bytes-ends-with' {
			if args.len != 2 { return none }
			b := arg_bytes_ro(args[0]) or { return none }
			suffix := arg_bytes_ro(args[1]) or { return none }
			if suffix.len > b.len {
				return bytes_bool_node(false)
			}
			return bytes_bool_node(b[b.len - suffix.len..] == suffix)
		}
		'bytes-split' {
			if args.len != 2 { return none }
			b := arg_bytes_ro(args[0]) or { return none }
			sep := arg_bytes_ro(args[1]) or { return none }
			return bytes_seq_node(bytes_split(b, sep))
		}
		// §3.3 hex
		'bytes-to-hex' {
			if args.len != 1 { return none }
			b := arg_bytes_ro(args[0]) or { return none }
			return bytes_string_node(hex.encode(b))
		}
		'bytes-to-hex-upper' {
			if args.len != 1 { return none }
			b := arg_bytes_ro(args[0]) or { return none }
			return bytes_string_node(hex.encode(b).to_upper())
		}
		'bytes-from-hex' {
			if args.len != 1 { return none }
			s := arg_string(args[0]) or { return none }
			// An odd number of hex digits is not a byte string (cx-private#1818 §8):
			// refused, never decoded as if a zero nibble preceded it (V's hex.decode
			// would). An optional `0x` prefix is two characters, so the parity of
			// the whole string is the parity of its digits.
			if s.len % 2 != 0 {
				return mk_err(bytes_err_invalid_hex,
					'bytes/from-hex: invalid hex input — an odd number of hex digits (${s.len}) is not a byte string (bytes.md §3.3)')
			}
			buf := hex.decode(s) or {
				return mk_err(bytes_err_invalid_hex,
					'bytes/from-hex: invalid hex input')
			}
			return bytes_val(buf)
		}
		// §3.4 base64
		'bytes-to-base64' {
			if args.len != 1 { return none }
			b := arg_bytes_ro(args[0]) or { return none }
			return bytes_string_node(bytes_encode_base64(b))
		}
		'bytes-to-base64-url' {
			if args.len != 1 { return none }
			b := arg_bytes_ro(args[0]) or { return none }
			// RFC 4648 §5 URL-safe alphabet, UNPADDED (JWT/web default).
			enc := base64.url_encode(b)
			return bytes_string_node(enc.trim_right('='))
		}
		'bytes-from-base64' {
			if args.len != 1 { return none }
			s := arg_string(args[0]) or { return none }
			buf := base64_decode_tolerant(s, false) or {
				return mk_err(bytes_err_invalid_b64,
					'bytes/from-base64: malformed base64 input')
			}
			return bytes_val(buf)
		}
		'bytes-from-base64-url' {
			if args.len != 1 { return none }
			s := arg_string(args[0]) or { return none }
			buf := base64_decode_tolerant(s, true) or {
				return mk_err(bytes_err_invalid_b64,
					'bytes/from-base64-url: malformed base64 input')
			}
			return bytes_val(buf)
		}
		// §3.5 base32
		'bytes-to-base32' {
			if args.len != 1 { return none }
			b := arg_bytes_ro(args[0]) or { return none }
			return bytes_string_node(base32.encode_to_string(b))
		}
		'bytes-from-base32' {
			if args.len != 1 { return none }
			s := arg_string(args[0]) or { return none }
			buf := base32.decode(s.bytes()) or {
				return mk_err(bytes_err_invalid_b64,
					'bytes/from-base32: malformed base32 input')
			}
			return bytes_val(buf)
		}
		// §3.5 base58 (multibase base58btc, Bitcoin alphabet) — backs did:key
		'bytes-to-base58' {
			if args.len != 1 { return none }
			b := arg_bytes_ro(args[0]) or { return none }
			return bytes_string_node(base58.encode_bytes(b).bytestr())
		}
		'bytes-from-base58' {
			if args.len != 1 { return none }
			s := arg_string(args[0]) or { return none }
			buf := base58.decode_bytes(s.bytes()) or {
				return mk_err(bytes_err_invalid_b64,
					'bytes/from-base58: malformed base58 input')
			}
			return bytes_val(buf)
		}
		// §3.6.2 bzip2 — DECOMPRESS ONLY (#1088, RULED: 1088-a).
		//
		// The fork vendors a pure-V bzip2 (`compress.bzip2`), so this costs no
		// pin bump and no C dependency: the shipped binary carries its codecs.
		// The decoder validates the `BZh` magic, the 1..9 block-size marker,
		// each block's CRC and the stream CRC, and refuses trailing non-zero
		// bits — so a truncated stream, a bad magic and a corrupted block are
		// all refusals rather than partial output.
		//
		// BOUNDED, the `inflate-raw` precedent in this same module: bzip2 is
		// the classic decompression-bomb format. `opts.max-bytes` is the
		// caller's ceiling and the refusal NAMES which bound is in force, so a
		// caller learns the knob from the message rather than from the docs.
		// Honest about what the bound is NOT: the vlib decoder answers a whole
		// buffer, so the check happens after the allocation — it refuses the
		// RESULT, it does not cap the work. Capping the work needs a streaming
		// decoder, which is a different deliverable and is said here rather
		// than implied by the word "bounded".
		'bytes-bzip2-decompress' {
			if args.len < 1 || args.len > 2 {
				return none
			}
			b := arg_bytes(args[0]) or { return none }
			if args.len == 2 && args[1].is_map_node() {
				if e := opts_refuse_unknown('[\$bytes:bzip2-decompress]', 'cx-err:CXER0100', args[1],
					bytes_bound_opt_keys)
				{
					return e
				}
			}
			mut max_bytes := bytes_bzip2_default_max
			mut bound_is_default := true
			if args.len == 2 && args[1].is_map_node() {
				opts := crypto_opts(args[1])
				if n := opts['max-bytes'] {
					v := arg_int(n) or { return none }
					if v <= 0 {
						return none
					}
					max_bytes = v
					bound_is_default = false
				}
			}
			out := bzip2.decompress(b, verify_crc: true) or {
				return mk_err(bytes_err_decompress, 'bytes/bzip2-decompress: ${err.msg()}')
			}
			if i64(out.len) > max_bytes {
				whose := if bound_is_default {
					'the ${max_bytes}-byte default bound (set opts.max-bytes to raise it)'
				} else {
					'the ${max_bytes}-byte opts.max-bytes this caller set'
				}
				return mk_err(bytes_err_length_exc, 'bytes/bzip2-decompress: the stream decompresses to ${out.len} bytes, past ${whose}')
			}
			return bytes_val(out)
		}
		// §3.6 compression
		'bytes-gzip-compress' {
			if args.len != 1 { return none }
			b := arg_bytes(args[0]) or { return none }
			out := gzip.compress(b) or {
				return mk_err(bytes_err_decompress,
					'bytes/gzip-compress: compression failed')
			}
			return bytes_val(out)
		}
		'bytes-gzip-decompress' {
			if args.len != 1 { return none }
			b := arg_bytes(args[0]) or { return none }
			out := gzip.decompress(b) or {
				// §4.3 — a valid empty-payload gzip frame (header + empty
				// DEFLATE body + trailer, ~20 bytes) must round-trip to
				// empty. V's gzip.decompress errors on a zero-length output,
				// so detect the empty case via the ISIZE trailer (last 4
				// bytes, little-endian uncompressed size) on an otherwise
				// well-formed frame and return empty bytes.
				if gzip_frame_isize_zero(b) {
					return bytes_val([]u8{})
				}
				return mk_err(bytes_err_decompress,
					'bytes/gzip-decompress: malformed gzip input')
			}
			return bytes_val(out)
		}
		'bytes-zstd-compress' {
			if args.len != 1 { return none }
			b := arg_bytes(args[0]) or { return none }
			out := zstd.compress(b, compression_level: 3) or {
				return mk_err(bytes_err_decompress,
					'bytes/zstd-compress: compression failed')
			}
			return bytes_val(out)
		}
		'bytes-zstd-compress-level' {
			if args.len != 2 { return none }
			b := arg_bytes(args[0]) or { return none }
			level := arg_int(args[1]) or { return none }
			out := zstd.compress(b, compression_level: int(level)) or {
				return mk_err(bytes_err_decompress,
					'bytes/zstd-compress-with-level: compression failed')
			}
			return bytes_val(out)
		}
		'bytes-zstd-decompress' {
			if args.len != 1 { return none }
			b := arg_bytes(args[0]) or { return none }
			out := zstd.decompress(b) or {
				return mk_err(bytes_err_decompress,
					'bytes/zstd-decompress: malformed zstd input')
			}
			return bytes_val(out)
		}
		// §3.6.1 raw DEFLATE (RULED: 1402-b) — RFC 1951 with no zlib
		// header, no gzip frame and no checksum. It is here because the
		// SAML HTTP-Redirect binding is defined over it (saml.md §3.2)
		// and because the inflater already exists in V: hand-rolling a
		// second one in CX was refused with the decision.
		'bytes-deflate-raw' {
			if args.len != 1 { return none }
			b := arg_bytes(args[0]) or { return none }
			out := deflate.compress_raw(b) or {
				return mk_err(bytes_err_decompress,
					'bytes/deflate-raw: compression failed')
			}
			return bytes_val(out)
		}
		'bytes-inflate-raw' {
			if args.len < 1 || args.len > 2 { return none }
			b := arg_bytes(args[0]) or { return none }
			if args.len == 2 && args[1].is_map_node() {
				if e := opts_refuse_unknown('[\$bytes:inflate-raw]', 'cx-err:CXER0100', args[1],
					bytes_bound_opt_keys)
				{
					return e
				}
			}
			mut max_bytes := bytes_inflate_default_max
			mut bound_is_default := true
			if args.len == 2 && args[1].is_map_node() {
				opts := crypto_opts(args[1])
				if n := opts['max-bytes'] {
					v := arg_int(n) or { return none }
					if v <= 0 {
						return none
					}
					max_bytes = v
					bound_is_default = false
				}
			}
			res := deflate.decompress_raw_with_consumed(b) or {
				return mk_err(bytes_err_decompress,
					'bytes/inflate-raw: malformed raw DEFLATE stream')
			}
			if res.consumed != b.len {
				return mk_err(bytes_err_decompress,
					'bytes/inflate-raw: ${b.len - res.consumed} trailing byte(s) after the DEFLATE stream')
			}
			if i64(res.decoded.len) > max_bytes {
				whose := if bound_is_default {
					'the ${max_bytes}-byte default bound (set opts.max-bytes to raise it)'
				} else {
					'the ${max_bytes}-byte opts.max-bytes this caller set'
				}
				return mk_err(bytes_err_length_exc,
					'bytes/inflate-raw: the stream inflates to ${res.decoded.len} bytes, past ${whose} — a compression ratio is not a size the sender gets to choose (bytes.md §3.6.1)')
			}
			return bytes_val(res.decoded)
		}
		// §3.7 binary packing
		'bytes-pack' {
			if args.len != 2 { return none }
			format := arg_string(args[0]) or { return none }
			if is_err_value(args[1]) {
				return args[1]
			}
			items := arg_items(args[1]) or { return none }
			return bytes_pack(format, items)
		}
		'bytes-unpack' {
			if args.len != 2 { return none }
			format := arg_string(args[0]) or { return none }
			b := arg_bytes_ro(args[1]) or { return none }
			return bytes_unpack(format, b)
		}
		// §3.8 string conversion
		'bytes-from-string-utf8' {
			if args.len != 1 { return none }
			s := arg_string(args[0]) or { return none }
			if bytes_row_once_on() {
				// M4 (https://github.com/cx-home/cx-private/issues/2119): copied once
				return bytes_of_string_once(s)
			}
			return bytes_val(s.bytes())
		}
		'bytes-to-string-utf8' {
			if args.len != 1 { return none }
			a0 := args[0]
			if o := a0.bytes_octets() {
				// a value held as its octets (a read's): checked where they are, and the text
				// is those octets — nothing decoded, nothing copied
				// (https://github.com/cx-home/cx-private/issues/2052: each 1 MiB chunk's image
				// was written at the read and decoded here, ~50 ms of 127 MB)
				// ASCII asked sixty-four bytes a step first; only a text past ASCII is decoded
				// whole, and an ASCII one carries its index (str_idx_note_ascii)
				ascii := str_all_ascii(o)
				if !ascii && !utf8_validate(unsafe { o.str.vbytes(o.len) }) {
					return mk_err(bytes_err_invalid_utf8,
						'bytes/to-string-utf8: invalid UTF-8 sequence')
				}
				g_bytes_octets_text++
				if ascii {
					str_idx_note_ascii(o)
				}
				return bytes_string_node(o)
			}
			if a0.is_scalar_node() && a0.scalar_kind() == .bytes_type && a0.scalar_value().is_string() {
				// an image decodes once, into the string's own buffer (bytes_image_octets ends it
				// with a NUL): no copy of the octets (https://github.com/cx-home/cx-private/issues/2052)
				if o := bytes_image_octets(a0.scalar_value().string_value()) {
					if !utf8_validate(o) {
						return mk_err(bytes_err_invalid_utf8,
							'bytes/to-string-utf8: invalid UTF-8 sequence')
					}
					return bytes_string_node(if o.len == 0 { '' } else { unsafe { tos(&u8(o.data), o.len) } })
				}
			}
			b := arg_bytes(a0) or { return none }
			if !utf8_validate(b) {
				return mk_err(bytes_err_invalid_utf8,
					'bytes/to-string-utf8: invalid UTF-8 sequence')
			}
			return bytes_string_node(b.bytestr())
		}
		'bytes-to-string-utf8-lossy' {
			if args.len != 1 { return none }
			b := arg_bytes_ro(args[0]) or { return none }
			return bytes_string_node(utf8_lossy(b))
		}
		'bytes-from-string-latin1' {
			if args.len != 1 { return none }
			s := arg_string(args[0]) or { return none }
			// Each codepoint 0..255 → one byte (byte-clean round-trip). Latin-1
			// encodes nothing past U+00FF: such a character is refused, naming it
			// and its 1-based position, never encoded as its code point's low byte
			// (cx-private#1818 §9). CXER2303 is the module's text-encoding refusal.
			mut out := []u8{cap: s.len}
			for i, r in s.runes() {
				cpv := u32(r)
				if cpv > 0xFF {
					cp := '${cpv:04x}'.to_upper()
					return mk_err(bytes_err_invalid_utf8,
						'bytes/from-string-latin1: character ${i + 1} (${r.str()}, U+${cp}) is past U+00FF — Latin-1 cannot encode it (bytes.md §3.8)')
				}
				out << u8(cpv)
			}
			return bytes_val(out)
		}
		'bytes-to-string-latin1' {
			if args.len != 1 { return none }
			b := arg_bytes_ro(args[0]) or { return none }
			// Each byte → its Latin-1 codepoint (always valid).
			mut sb := []rune{cap: b.len}
			for c in b {
				sb << rune(c)
			}
			return bytes_string_node(sb.string())
		}
		else { return none }
	}
}

// ── search / split helpers ──────────────────────────────────────────────────

// bytes_index_of returns the first index of needle in hay, or -1.
// §4.2 — an empty needle matches at index 0 (even in an empty haystack).
fn bytes_index_of(hay []u8, needle []u8) int {
	if needle.len == 0 {
		return 0
	}
	if needle.len > hay.len {
		return -1
	}
	for i := 0; i <= hay.len - needle.len; i++ {
		mut ok := true
		for j in 0 .. needle.len {
			if hay[i + j] != needle[j] {
				ok = false
				break
			}
		}
		if ok {
			return i
		}
	}
	return -1
}

// bytes_split splits hay on each non-overlapping occurrence of sep.
// An empty separator yields the whole buffer as a single segment.
fn bytes_split(hay []u8, sep []u8) [][]u8 {
	mut out := [][]u8{}
	if sep.len == 0 {
		out << hay.clone()
		return out
	}
	mut start := 0
	for i := 0; i <= hay.len - sep.len; {
		mut hit := true
		for j in 0 .. sep.len {
			if hay[i + j] != sep[j] {
				hit = false
				break
			}
		}
		if hit {
			out << hay[start..i].clone()
			i += sep.len
			start = i
		} else {
			i++
		}
	}
	out << hay[start..].clone()
	return out
}

// gzip_frame_isize_zero reports whether b looks like a well-formed gzip
// frame (magic 0x1f 0x8b, DEFLATE method 0x08) whose ISIZE trailer (the
// last 4 bytes, little-endian original-data size mod 2^32) is zero — i.e.
// an empty-payload frame. Used to recover the §4.3 empty round-trip that
// V's gzip.decompress rejects.
fn gzip_frame_isize_zero(b []u8) bool {
	if b.len < 18 {
		return false
	}
	if b[0] != 0x1f || b[1] != 0x8b || b[2] != 0x08 {
		return false
	}
	orig_size := u32(b[b.len - 4]) | (u32(b[b.len - 3]) << 8) |
		(u32(b[b.len - 2]) << 16) | (u32(b[b.len - 1]) << 24)
	return orig_size == 0
}

// ── base64 padding-tolerant decode ──────────────────────────────────────────

// base64_alphabet_ok reports whether every byte of s belongs to the RFC 4648
// alphabet the decode was asked for — §4 (`+`, `/`) or §5 (`-`, `_`). There is
// no cross-alphabet tolerance: accepting one encoder's two characters under the
// other's decoder is exactly how a URL-safe image decodes silently against the
// standard alphabet. `=` is in neither: padding is trimmed before this runs, so
// an `=` still present sits in a non-trailing position and is malformed.
fn base64_alphabet_ok(s string, url bool) bool {
	for c in s {
		if (c >= `A` && c <= `Z`) || (c >= `a` && c <= `z`) || (c >= `0` && c <= `9`) {
			continue
		}
		in_alphabet := if url { c == `-` || c == `_` } else { c == `+` || c == `/` }
		if !in_alphabet {
			return false
		}
	}
	return true
}

// base64_decode_tolerant decodes standard or URL-safe base64, accepting both
// padded and unpadded input (§3.4 — decoders are padding-tolerant in both
// directions). Returns none on malformed input.
fn base64_decode_tolerant(s string, url bool) ?[]u8 {
	mut norm := s.trim_right('=')
	// §3.4: malformed input raises CXER2302, and a byte outside the alphabet is
	// malformed. Read before the length class, so a non-alphabet byte is refused
	// for what it is rather than decoded as a garbage sextet (#1419).
	if !base64_alphabet_ok(norm, url) {
		return none
	}
	// Re-pad to a multiple of 4 so the underlying decoder (which expects
	// canonical padded input) accepts unpadded forms.
	rem := norm.len % 4
	if rem == 1 {
		// A length ≡ 1 mod 4 is never a valid base64 encoding.
		return none
	}
	if rem != 0 {
		norm += '='.repeat(4 - rem)
	}
	if url {
		out := base64.url_decode(norm)
		if out.len == 0 && norm.trim_right('=').len != 0 {
			return none
		}
		return out
	}
	out := base64.decode(norm)
	if out.len == 0 && norm.trim_right('=').len != 0 {
		return none
	}
	return out
}

// ── UTF-8 validation + lossy decode ─────────────────────────────────────────

// utf8_validate reports whether b is a well-formed UTF-8 byte sequence,
// rejecting overlong encodings, surrogates, and out-of-range codepoints.
pub fn utf8_validate(b []u8) bool {
	mut i := 0
	for i < b.len {
		// eight ASCII bytes at a step (cx-examples#249: a 254 MB text read
		// whole was walked a byte at a time)
		for i + 8 <= b.len {
			mut w8 := u64(0)
			unsafe { vmemcpy(&w8, &u8(b.data) + i, 8) }
			if w8 & u64(0x8080808080808080) != 0 {
				break
			}
			i += 8
		}
		if i >= b.len {
			break
		}
		c0 := b[i]
		if c0 < 0x80 {
			i++
			continue
		}
		mut size := 0
		mut cp := u32(0)
		mut min := u32(0)
		if c0 & 0xE0 == 0xC0 {
			size = 2
			cp = u32(c0 & 0x1F)
			min = 0x80
		} else if c0 & 0xF0 == 0xE0 {
			size = 3
			cp = u32(c0 & 0x0F)
			min = 0x800
		} else if c0 & 0xF8 == 0xF0 {
			size = 4
			cp = u32(c0 & 0x07)
			min = 0x10000
		} else {
			return false
		}
		if i + size > b.len {
			return false
		}
		for k in 1 .. size {
			cc := b[i + k]
			if cc & 0xC0 != 0x80 {
				return false
			}
			cp = (cp << 6) | u32(cc & 0x3F)
		}
		if cp < min || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF) {
			return false
		}
		i += size
	}
	return true
}

// utf8_lossy decodes b as UTF-8, replacing each maximal invalid run with
// U+FFFD (matches Rust String::from_utf8_lossy). §3.8 — never raises.
fn utf8_lossy(b []u8) string {
	replacement := [u8(0xEF), 0xBF, 0xBD]  // U+FFFD in UTF-8
	mut out := []u8{cap: b.len + 1}
	mut i := 0
	for i < b.len {
		c0 := b[i]
		if c0 < 0x80 {
			// cx-core-code#369: an ASCII run is copied as one block — found
			// eight bytes at a time — not pushed a byte at a time (a 50 MB
			// http body took 172 ms here on the release build).
			mut j := i + 1
			for j + 8 <= b.len {
				mut w := u64(0)
				unsafe { vmemcpy(&w, &b[j], 8) }
				if w & u64(0x8080808080808080) != 0 {
					break
				}
				j += 8
			}
			for j < b.len && b[j] < 0x80 {
				j++
			}
			unsafe { out.push_many(&b[i], j - i) }
			i = j
			continue
		}
		mut size := 0
		mut cp := u32(0)
		mut min := u32(0)
		if c0 & 0xE0 == 0xC0 {
			size = 2
			cp = u32(c0 & 0x1F)
			min = 0x80
		} else if c0 & 0xF0 == 0xE0 {
			size = 3
			cp = u32(c0 & 0x0F)
			min = 0x800
		} else if c0 & 0xF8 == 0xF0 {
			size = 4
			cp = u32(c0 & 0x07)
			min = 0x10000
		} else {
			out << replacement
			i++
			continue
		}
		if i + size > b.len {
			out << replacement
			i++
			continue
		}
		mut valid := true
		for k in 1 .. size {
			cc := b[i + k]
			if cc & 0xC0 != 0x80 {
				valid = false
				break
			}
			cp = (cp << 6) | u32(cc & 0x3F)
		}
		if !valid || cp < min || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF) {
			out << replacement
			i++
			continue
		}
		unsafe { out.push_many(&b[i], size) }
		i += size
	}
	// the block is the string's own (never written again): no second copy
	n := out.len
	out << 0
	return unsafe { tos(out.data, n) }
}

// ── binary packing (§3.7, struct-inspired, CX-owned format-char table) ───────

struct PackField {
mut:
	ch     u8
	count  int  // repeat count for s (byte string length) / generic prefix
	size   int  // bytes consumed per value
	signed bool
	is_pad bool
	is_str bool
	star   bool // a repeat-to-end count `*` (unpack only; gap-252, #1818 §33)
}

// parse_pack_format parses the format string into a byte-order flag and a
// field list. Returns an err-value on any unsupported / malformed char.
fn parse_pack_format(format string) (bool, []PackField, ?cx.Node) {
	return parse_pack_format_verb(format, 'bytes/pack')
}

// parse_pack_format_verb is parse_pack_runs with every counted numeric field
// and counted pad written out as that many fields of one; its refusals name
// `verb` — bytes/unpack refuses its own format by its own name (gap-252).
fn parse_pack_format_verb(format string, verb string) (bool, []PackField, ?cx.Node) {
	big_endian, runs, perr := parse_pack_runs(format, verb)
	if e := perr {
		return big_endian, runs, e
	}
	mut fields := []PackField{cap: runs.len}
	for f in runs {
		if f.is_str || f.star {
			fields << f
			continue
		}
		for _ in 0 .. f.count {
			fields << PackField{
				ch:     f.ch
				count:  1
				size:   f.size
				signed: f.signed
				is_pad: f.is_pad
			}
		}
	}
	return big_endian, fields, none
}

// pack_run_reps: the fields a run stands for — a counted numeric field or a
// counted pad its count (`2000B` is one run of 2,000 `B` fields), anything
// else one (cx-examples#249: mandelbrot's row format `2000B` made 2,000
// PackField values a row, ~64 KB of garbage per pack)
fn pack_run_reps(f PackField) int {
	return if f.is_str || f.star { 1 } else { f.count }
}

// parse_pack_runs parses the format string into a byte-order flag and its
// runs: a numeric char or a pad with a count is ONE run carrying the count
// (pack_run_reps), an `s` one field of its length. Returns an err-value on any
// unsupported / malformed char.
fn parse_pack_runs(format string, verb string) (bool, []PackField, ?cx.Node) {
	mut big_endian := false
	mut fields := []PackField{}
	mut i := 0
	if format.len > 0 {
		c := format[0]
		match c {
			`<` { big_endian = false  i = 1 }
			`>` { big_endian = true   i = 1 }
			`!` { big_endian = true   i = 1 }
			`=` { big_endian = false  i = 1 }  // native byte order (LE on supported targets)
			`@` { big_endian = false  i = 1 }  // native byte order, no alignment padding
			else {}
		}
	}
	for i < format.len {
		c := format[i]
		if c == ` ` {
			i++
			continue
		}
		// Optional decimal count prefix.
		mut count := 0
		mut had_count := false
		for i < format.len && format[i] >= `0` && format[i] <= `9` {
			count = count * 10 + int(format[i] - `0`)
			had_count = true
			i++
		}
		if i >= format.len {
			return big_endian, fields, mk_err(bytes_err_pack_format,
				'${verb}: dangling count in format string')
		}
		fc := format[i]
		i++
		mut f := PackField{ ch: fc, count: if had_count { count } else { 1 } }
		match fc {
			`b` { f.size = 1  f.signed = true }
			`B` { f.size = 1 }
			`h` { f.size = 2  f.signed = true }
			`H` { f.size = 2 }
			`i` { f.size = 4  f.signed = true }
			`I` { f.size = 4 }
			`q` { f.size = 8  f.signed = true }
			`Q` { f.size = 8 }
			`f` { f.size = 4 }
			`d` { f.size = 8 }
			`?` { f.size = 1 }
			`s` { f.is_str = true  f.size = if had_count { count } else { 1 } }
			`x` { f.is_pad = true  f.size = 1 }
			else {
				// §3.7 — out-of-scope chars (p / P / e / others) rejected.
				return big_endian, fields, mk_err(bytes_err_pack_format,
					'${verb}: unsupported format char `${fc.ascii_str()}`')
			}
		}
		// A repeat-to-end count — `*` after a numeric char, as Perl's and
		// Ruby's unpack take it (`B*` is every octet) — marks ONE field the
		// unpack expands to fill the bytes the fixed fields leave (gap-252,
		// #1818 §33). Beside a count, on s / x, or twice, it refuses.
		if i < format.len && format[i] == `*` {
			i++
			if had_count || f.is_str || f.is_pad {
				return big_endian, fields, mk_err(bytes_err_pack_format,
					'${verb}: a repeat-to-end `*` follows one numeric format char, never a count, s or x')
			}
			for prev in fields {
				if prev.star {
					return big_endian, fields, mk_err(bytes_err_pack_format,
						'${verb}: a format carries at most one repeat-to-end `*`')
				}
			}
			f.star = true
			fields << f
			continue
		}
		// a numeric char or a pad with an explicit count is one run of
		// `count` fields (parse_pack_format_verb writes them out)
		fields << f
	}
	return big_endian, fields, none
}

// put_uint writes an unsigned integer of `size` bytes in the chosen order.
fn put_uint(mut out []u8, v u64, size int, big_endian bool) {
	if big_endian {
		for k := size - 1; k >= 0; k-- {
			out << u8((v >> (u32(k) * 8)) & 0xFF)
		}
	} else {
		for k in 0 .. size {
			out << u8((v >> (u32(k) * 8)) & 0xFF)
		}
	}
}

// get_uint reads an unsigned integer of `size` bytes in the chosen order.
fn get_uint(b []u8, off int, size int, big_endian bool) u64 {
	mut v := u64(0)
	if big_endian {
		for k in 0 .. size {
			v = (v << 8) | u64(b[off + k])
		}
	} else {
		for k := size - 1; k >= 0; k-- {
			v = (v << 8) | u64(b[off + k])
		}
	}
	return v
}

// sign_extend reinterprets the low `size` bytes of v as a signed i64.
fn sign_extend(v u64, size int) i64 {
	bitsz := u32(size) * 8
	sign_bit := u64(1) << (bitsz - 1)
	if v & sign_bit != 0 {
		mask := (u64(1) << bitsz) - 1
		return i64(v) - i64(mask + 1)
	}
	return i64(v)
}

// pack_int_range renders the inclusive range an integer field holds.
fn pack_int_range(f PackField) string {
	bits := u32(f.size) * 8
	if f.signed {
		hi := if bits == 64 { u64(max_i64) } else { (u64(1) << (bits - 1)) - 1 }
		return '-${hi + 1} … ${hi}'
	}
	hi := if bits == 64 { u64(0xffffffffffffffff) } else { (u64(1) << bits) - 1 }
	return '0 … ${hi}'
}

// pack_range_err is the refusal of a value an integer field cannot hold
// (cx-private#1818 §7): it names the field — its 1-based position among the
// value fields, its char, its signedness, width and range — and the value.
fn pack_range_err(f PackField, pos int, value string) cx.Node {
	kind := if f.signed { 'signed' } else { 'unsigned' }
	return mk_err(bytes_err_pack_length,
		'bytes/pack: field ${pos} `${f.ch.ascii_str()}` (${kind} ${f.size * 8}-bit, ${pack_int_range(f)}) cannot hold ${value} — a value outside its field is refused, never wrapped (bytes.md §3.7)')
}

// pack_int_checked answers the bit pattern of an i64 the field holds, or the
// range refusal. A signed field holds -2^(w-1) … 2^(w-1)-1, an unsigned one
// 0 … 2^w-1; the 64-bit signed field holds every i64.
fn pack_int_checked(f PackField, pos int, iv i64) (u64, ?cx.Node) {
	bits := u32(f.size) * 8
	if f.signed {
		if bits < 64 {
			hi := (i64(1) << (bits - 1)) - 1
			lo := -hi - 1
			if iv < lo || iv > hi {
				return u64(0), pack_range_err(f, pos, iv.str())
			}
		}
		return u64(iv), none
	}
	if iv < 0 {
		return u64(0), pack_range_err(f, pos, iv.str())
	}
	if bits < 64 && u64(iv) > (u64(1) << bits) - 1 {
		return u64(0), pack_range_err(f, pos, iv.str())
	}
	return u64(iv), none
}

// pack_int_bits answers the bit pattern an integer field packs for `val`, or
// the refusal (cx-private#1818 §7): a value outside the field's range is
// refused with CXER2306 naming the field and the value, never reduced modulo
// the width. An int and a bool are checked against the range. A bigint is an
// int when its image round-trips through i64 (strconv saturates, so a bare
// parse cannot decide fitting, as exact_int_or_bigint says) and otherwise
// fits only the unsigned 64-bit field, through 2^64-1. A float packs its
// value only when that value is an integer inside the range: a fraction, an
// infinity or a NaN is refused rather than truncated or saturated.
fn pack_int_bits(f PackField, pos int, val cx.Node) (u64, ?cx.Node) {
	if !val.is_scalar_node() {
		return u64(0), mk_err(bytes_err_pack_length, 'bytes/pack: integer field `${f.ch.ascii_str()}` takes an int, got ${pack_got_desc(val)}${pack_bridge_hint(val, ':int')}')
	}
	bits := u32(f.size) * 8
	v := val.scalar_value()
	if val.scalar_kind() == cx.ScalarType.bigint_type && v.is_string() {
		img := v.string_value()
		if iv := strconv.parse_int(img, 10, 64) {
			if iv.str() == img {
				return pack_int_checked(f, pos, iv)
			}
		}
		if !f.signed && bits == 64 {
			if uv := strconv.parse_uint(img, 10, 64) {
				if uv.str() == img {
					return uv, none
				}
			}
		}
		return u64(0), pack_range_err(f, pos, img)
	}
	if v.is_int() {
		return pack_int_checked(f, pos, v.int_value())
	}
	if v.is_bool() {
		if v.bool_value() {
			return u64(1), none
		}
		return u64(0), none
	}
	if v.is_float() {
		fv := v.float_value()
		// 2^(w-1), exact in an f64 at every width.
		half := math.pow(2.0, f64(bits - 1))
		lo := if f.signed { -half } else { 0.0 }
		hi := if f.signed { half } else { half * 2.0 }
		if math.is_nan(fv) || fv < lo || fv >= hi || math.trunc(fv) != fv {
			return u64(0), pack_range_err(f, pos, '${fv}')
		}
		if f.signed {
			return u64(i64(fv)), none
		}
		return u64(fv), none
	}
	return u64(0), mk_err(bytes_err_pack_length, 'bytes/pack: integer field `${f.ch.ascii_str()}` takes an int, got ${pack_got_desc(val)}${pack_bridge_hint(val, ':int')}')
}

// bytes_uint_node answers an unsigned field's value: an int while it fits
// int64, the bigint it is past 2^63 − 1 (a `Q` field read whole, gap-251).
fn bytes_uint_node(u u64) cx.Node {
	if u <= u64(9223372036854775807) {
		return cx.mk_int(i64(u))
	}
	return cx.mk_scalar(.bigint_type, cx.sv_string(u.str()))
}

// pack_got_desc names what a pack field was handed (cx-private#1821 §12,
// gap-288; RULED: GAPS-2): an exact number by kind AND value ("the decimal
// 4.1"), anything else by its kind — the old "requires a number" was false
// for a decimal, which IS a number.
fn pack_got_desc(n cx.Node) string {
	if n.is_scalar_node() {
		k := n.scalar_kind()
		if k == cx.ScalarType.decimal_type || k == cx.ScalarType.bigint_type {
			kname := if k == cx.ScalarType.decimal_type { 'decimal' } else { 'bigint' }
			return 'the ${kname} ${cx.scalar_value_str_public(n.scalar_value())}'
		}
	}
	return operand_kind_label(n)
}

// pack_bridge_hint names the [cast] bridge for an exact operand (the
// arithmetic refusal's own advice, L44), or nothing.
fn pack_bridge_hint(n cx.Node, target string) string {
	if n.is_scalar_node() {
		k := n.scalar_kind()
		if k == cx.ScalarType.decimal_type || k == cx.ScalarType.bigint_type {
			return ' — [cast … ${target}] is the bridge'
		}
	}
	return ''
}

fn pack_as_f64(n cx.Node) ?f64 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		match v.kind() {
			.float_kind { return v.float_value() }
			.int_kind   { return f64(v.int_value()) }
			else        { return none }
		}
	}
	return none
}

fn pack_as_bool(n cx.Node) ?bool {
	if n.is_scalar_node() {
		v := n.scalar_value()
		match v.kind() {
			.bool_kind { return v.bool_value() }
			.int_kind  { return v.int_value() != 0 }
			else       { return none }
		}
	}
	return none
}

// bytes_pack implements §3.7 pack.
// The format is read as runs (parse_pack_runs): a counted field is one run,
// never written out field by field (cx-examples#249).
fn bytes_pack(format string, values []cx.Node) cx.Node {
	big_endian, runs, perr := parse_pack_runs(format, 'bytes/pack')
	if e := perr {
		return e
	}
	for f in runs {
		if f.star {
			return mk_err(bytes_err_pack_format,
				'bytes/pack: a repeat-to-end `*` belongs to unpack — pack writes the values it is given, each field counted')
		}
	}
	// Count value-consuming fields (everything but padding).
	mut needed := 0
	mut width := 0
	for f in runs {
		if !f.is_pad {
			needed += pack_run_reps(f)
		}
		width += pack_run_reps(f) * f.size
	}
	if needed != values.len {
		return mk_err(bytes_err_pack_length,
			'bytes/pack: value count ${values.len} != format field count ${needed}')
	}
	mut out := []u8{cap: width}
	mut vi := 0
	for f in runs {
		for _ in 0 .. pack_run_reps(f) {
		if f.is_pad {
			out << u8(0)
			continue
		}
		val := values[vi]
		vi++
		// cx-private#1821 §10 (gap-286, RULED: GAPS-2): an err among the
		// values is answered as itself — it used to be re-blamed "integer
		// field requires a number", the real cause gone.
		if is_err_value(val) {
			return val
		}
		if f.is_str {
			buf := arg_bytes(val) or {
				return mk_err(bytes_err_pack_format,
					'bytes/pack: `s` field requires a bytes/string value')
			}
			// Fixed-width: truncate or zero-pad to f.size.
			for k in 0 .. f.size {
				out << if k < buf.len { buf[k] } else { u8(0) }
			}
			continue
		}
		match f.ch {
			`f` {
				fv := pack_as_f64(val) or {
					return mk_err(bytes_err_pack_length, 'bytes/pack: `f` takes a float or an int, got ${pack_got_desc(val)}${pack_bridge_hint(val, ':float')}')
				}
				put_uint(mut out, u64(math.f32_bits(f32(fv))), 4, big_endian)
			}
			`d` {
				fv := pack_as_f64(val) or {
					return mk_err(bytes_err_pack_length, 'bytes/pack: `d` takes a float or an int, got ${pack_got_desc(val)}${pack_bridge_hint(val, ':float')}')
				}
				put_uint(mut out, math.f64_bits(fv), 8, big_endian)
			}
			`?` {
				bv := pack_as_bool(val) or {
					return mk_err(bytes_err_pack_length, 'bytes/pack: `?` requires a bool')
				}
				out << if bv { u8(1) } else { u8(0) }
			}
			else {
				bitsv, rerr := pack_int_bits(f, vi, val)
				if e := rerr {
					return e
				}
				put_uint(mut out, bitsv, f.size, big_endian)
			}
		}
		}
	}
	return bytes_val(out)
}

// unpack_expand_star replaces a repeat-to-end field (`B*`) with as many of
// its fields as the bytes the fixed fields leave hold (gap-252, #1818 §33);
// a remainder that is not a whole number of them refuses CXER2306.
fn unpack_expand_star(fields []PackField, blen int) ([]PackField, ?cx.Node) {
	mut fixed := 0
	mut star_at := -1
	for k, f in fields {
		if f.star {
			star_at = k
		} else {
			fixed += f.size
		}
	}
	if star_at < 0 {
		return fields, none
	}
	sf := fields[star_at]
	rem := blen - fixed
	if rem < 0 || rem % sf.size != 0 {
		return fields, mk_err(bytes_err_pack_length,
			'bytes/unpack: the ${rem} bytes after the fixed fields are not a whole number of `${sf.ch.ascii_str()}*` fields (${sf.size} bytes each)')
	}
	mut out := []PackField{cap: fields.len + rem / sf.size}
	for k, f in fields {
		if k == star_at {
			for _ in 0 .. rem / sf.size {
				out << PackField{
					ch:     sf.ch
					count:  1
					size:   sf.size
					signed: sf.signed
				}
			}
		} else {
			out << f
		}
	}
	return out, none
}

// bytes_unpack implements §3.7 unpack.
fn bytes_unpack(format string, b []u8) cx.Node {
	big_endian, parsed, perr := parse_pack_format_verb(format, 'bytes/unpack')
	if e := perr {
		return e
	}
	fields, serr := unpack_expand_star(parsed, b.len)
	if e := serr {
		return e
	}
	// Verify the total declared width matches the buffer length.
	mut total := 0
	for f in fields {
		total += f.size
	}
	if total != b.len {
		return mk_err(bytes_err_pack_length,
			'bytes/unpack: buffer length ${b.len} != format width ${total}')
	}
	mut out := []cx.Node{}
	mut off := 0
	for f in fields {
		if f.is_pad {
			off += f.size
			continue
		}
		if f.is_str {
			out << bytes_node(b[off..off + f.size].clone())
			off += f.size
			continue
		}
		match f.ch {
			`f` {
				u := u32(get_uint(b, off, 4, big_endian))
				out << cx.mk_float(f64(math.f32_from_bits(u)))
			}
			`d` {
				u := get_uint(b, off, 8, big_endian)
				out << cx.mk_float(math.f64_from_bits(u))
			}
			`?` {
				out << bytes_bool_node(b[off] != 0)
			}
			else {
				u := get_uint(b, off, f.size, big_endian)
				if f.signed {
					out << bytes_int_node(sign_extend(u, f.size))
				} else {
					out << bytes_uint_node(u)
				}
			}
		}
		off += f.size
	}
	return bytes_seq_value(out)
}

// bytes_pack_ints is bytes_pack over N int values read in place at VALS (the
// native backend's sequence of ints, cx-examples#249): a format whose fields
// are integer fields and pad bytes only, one value per value-consuming field,
// each inside its field's range (pack_int_checked) — the bytes bytes_pack
// answers for the same values as int nodes. None for a `f` / `d` / `?` / `s`
// field or a `*`, a count that does not match, or a value its field refuses:
// the caller takes bytes_pack's own path, whose err names it (§3.7).
fn bytes_pack_ints(format string, vals &i64, n int) ?cx.Node {
	if bytes_row_once_on() {
		// M4 (https://github.com/cx-home/cx-private/issues/2119): the octets written once
		if r := bytes_pack_ints_once(format, vals, n) {
			return r
		}
	}
	big_endian, runs, perr := parse_pack_runs(format, 'bytes/pack')
	if _ := perr {
		return none
	}
	mut needed := 0
	mut width := 0
	for f in runs {
		if f.star || f.is_str || (!f.is_pad && f.ch in [`f`, `d`, `?`]) {
			return none
		}
		if !f.is_pad {
			needed += f.count
		}
		width += f.count * f.size
	}
	if needed != n {
		return none
	}
	mut out := []u8{cap: width}
	mut vi := 0
	for f in runs {
		for _ in 0 .. f.count {
			if f.is_pad {
				out << u8(0)
				continue
			}
			iv := unsafe { vals[vi] }
			vi++
			bitsv, rerr := pack_int_checked(f, vi, iv)
			if _ := rerr {
				return none
			}
			put_uint(mut out, bitsv, f.size, big_endian)
		}
	}
	return bytes_val(out)
}

// PackBlocks holds the blocks a run's packs wrote that the run has given back
// (bytes_pack_ints_to takes one of a size that fits again), for a run that
// knows when a block it packed is read by nothing any more
// (https://github.com/cx-home/cx-private/issues/2052: native code's rows,
// native_backend's NIn.px). last / lcap: the block the last pack wrote and
// its size (nil: the pack answered through bytes_pack_ints).
struct PackBlocks {
mut:
	pool   []voidptr
	caps   []int
	last   voidptr
	lcap   int
	reused u64
	// the last format packed and its runs (fok: read): a run packs row after
	// row under one format, read once
	fmt  string
	runs []PackField
	be   bool
	fok  bool
}

// pack_blocks_max: the blocks a run holds to take again
const pack_blocks_max = 256

// take answers a block of WIDTH + 1 bytes at least and its size: one given
// back (no more than twice the width, so a small pack never holds a large
// block), else a new pointer-free one
fn (mut pk PackBlocks) take(width int) (&u8, int) {
	for i := pk.pool.len - 1; i >= 0; i-- {
		c := pk.caps[i]
		if c > width && c <= 2 * width + 64 {
			p := pk.pool[i]
			pk.pool.delete(i)
			pk.caps.delete(i)
			pk.reused++
			return unsafe { &u8(p) }, c
		}
	}
	return unsafe { malloc_noscan(width + 1) }, width + 1
}

// give takes back a block of C bytes nothing reads any more
fn (mut pk PackBlocks) give(p voidptr, c int) {
	if isnil(p) || pk.pool.len >= pack_blocks_max {
		return
	}
	pk.pool << p
	pk.caps << c
}

// bytes_pack_ints_to is bytes_pack_ints with the octets written ONCE, into a
// block of PK's (taken again or new) that the answer holds as it is — no
// buffer beside the value's own block. The same answer, none in the same
// cases (a block taken for a pack that answers none goes back to PK).
fn bytes_pack_ints_to(format string, vals &i64, n int, mut pk PackBlocks) ?cx.Node {
	pk.last = unsafe { nil }
	if !pk.fok || pk.fmt != format {
		be, rs, perr := parse_pack_runs(format, 'bytes/pack')
		if _ := perr {
			return none
		}
		pk.fmt = format.clone()
		pk.runs = rs
		pk.be = be
		pk.fok = true
	}
	big_endian := pk.be
	runs := pk.runs
	mut needed := 0
	mut width := 0
	for f in runs {
		if f.star || f.is_str || (!f.is_pad && f.ch in [`f`, `d`, `?`]) {
			return none
		}
		if !f.is_pad {
			needed += f.count
			width += f.count * f.size
		} else {
			width += f.count
		}
	}
	if needed != n {
		return none
	}
	if width == 0 {
		return bytes_pack_ints(format, vals, n)
	}
	mut p, c := pk.take(width)
	mut w := 0
	mut vi := 0
	for f in runs {
		for _ in 0 .. f.count {
			if f.is_pad {
				unsafe {
					p[w] = 0
				}
				w++
				continue
			}
			iv := unsafe { vals[vi] }
			vi++
			bitsv, rerr := pack_int_checked(f, vi, iv)
			if _ := rerr {
				pk.give(p, c)
				return none
			}
			if big_endian {
				for k := f.size - 1; k >= 0; k-- {
					unsafe {
						p[w] = u8((bitsv >> (u32(k) * 8)) & 0xFF)
					}
					w++
				}
			} else {
				for k in 0 .. f.size {
					unsafe {
						p[w] = u8((bitsv >> (u32(k) * 8)) & 0xFF)
					}
					w++
				}
			}
		}
	}
	unsafe {
		p[w] = 0
	}
	pk.last = p
	pk.lcap = c
	return bytes_node_of_octets(unsafe { tos(p, w) })
}
