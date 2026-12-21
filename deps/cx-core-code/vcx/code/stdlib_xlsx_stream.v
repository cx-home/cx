@[has_globals]
module code

// stdlib_xlsx_stream.v — the streaming machinery of cx-stdlib/xlsx
// (xlsx.md §3.3, §3.4, §5): pure byte plumbing, no cx values.
//
//   XlsxInflater  — resumable raw-DEFLATE (RFC 1951) decoding with a PULL
//                   API over a chunked byte source: the worksheet part is
//                   inflated through a fixed window as rows are pulled.
//   XlsxDeflater  — chunked raw-DEFLATE emission for a stream whose end is
//                   not known in advance: one independent block per 64 KB
//                   of input, then a final empty block.
//   XlsxZipWriter — a streaming PKWARE zip writer: local headers with the
//                   data-descriptor flag, payloads emitted as they arrive,
//                   the central directory at the end.
//   xlsx_crc_update — the module's one CRC-32: slicing by 8, resumable, for
//                   the read path, the streamed worksheet, emit and the zip
//                   writer alike.
//
// Sources and sinks are small interfaces, not closures: a V closure is a
// code trampoline wasm32 cannot execute (see close_by_kind in eval.v), and
// an interface lets the io layer plug a file-backed implementation in from
// its own file without touching this one.
//
// The bit-level codec follows the fork's pure-V compress.deflate
// (vlib/compress/deflate: deflate_inflate.v's BitReader, HuffTree and block
// decoders; deflate_compress.v's hash3 / find_lz_match / BitWriter /
// length_code_info / dist_code_info and the fixed code tables;
// deflate_dynamic.v's dynamic-block emitter). Those are private to that
// module, so the pieces needed here are re-derived below.

import compress.deflate
import encoding.binary
import hash.huffman
import sync
import sync.stdatomic

// ── byte sources and sinks ──────────────────────────────────────────────────

// XlsxByteSource yields the next bytes of a stream into `buf` (up to its
// length) and answers how many it wrote; 0 means the end of the stream.
interface XlsxByteSource {
mut:
	read(mut buf []u8) !int
}

// XlsxByteSink takes the next bytes of an output stream. The slice is only
// valid for the duration of the call: a sink that keeps bytes copies them.
interface XlsxByteSink {
mut:
	write(data []u8) !
}

// XlsxSliceSource reads an in-memory byte slice as a source.
struct XlsxSliceSource {
	data []u8
mut:
	pos int
}

fn xlsx_slice_source(data []u8) &XlsxSliceSource {
	return &XlsxSliceSource{
		data: data
	}
}

fn (mut s XlsxSliceSource) read(mut buf []u8) !int {
	mut n := s.data.len - s.pos
	if n > buf.len {
		n = buf.len
	}
	if n <= 0 {
		return 0
	}
	copy(mut buf, s.data[s.pos..s.pos + n])
	s.pos += n
	return n
}

// XlsxBufferSink collects everything written to it.
struct XlsxBufferSink {
mut:
	data []u8
}

fn (mut s XlsxBufferSink) write(data []u8) ! {
	s.data << data
}

// ── CRC-32 ──────────────────────────────────────────────────────────────────

// XlsxFixedTables — the module's fixed tables: the CRC-32 (IEEE) tables for
// slicing by 8 and the fixed DEFLATE code tables (RFC 1951 §3.2.6) the
// inflater and the deflater share. Built once per process at their first use
// (xlsx_fixed), not at start-up (cx-private#1934): as module constants every
// cx process built them before main, ~1.06 M instructions, whether or not the
// program touches a workbook.
struct XlsxFixedTables {
	crc        []u32 // xlsx_crc_build
	ll_table   []u32 // the inflater's fixed lit/len lookup table
	dist_table []u32 // the inflater's fixed distance lookup table
	len_emit   []u32 // xlsx_len_codes
	dist_sym   []u8  // xlsx_dist_syms
	dist_codes []u32 // xlsx_fixed_dist_codes
	ll_lens    []int // the fixed lit/len code lengths, as emit_block prices them
	ll_emit    []u32 // the fixed lit/len codes as emit_tokens takes them
	d_lens     []int // the fixed distance code lengths (all 5)
	len_sym    []u8  // xlsx_len_syms
}

// g_xlsx_fixed is built at the first xlsx_fixed; g_xlsx_fixed_mu is made in
// init() (stdlib_codec.v), before any thread exists; g_xlsx_fixed_built
// counts the builds (the start-up test, xlsx_tables_lazy_test.v, reads it).
__global (
	g_xlsx_fixed       &XlsxFixedTables
	g_xlsx_fixed_done  u64
	g_xlsx_fixed_mu    &sync.Mutex
	g_xlsx_fixed_built u64
)

// xlsx_fixed answers the module's fixed tables, built at the first call.
// They are never written after the build, so readers share them freely.
fn xlsx_fixed() &XlsxFixedTables {
	if stdatomic.load_u64(&g_xlsx_fixed_done) == 1 {
		return g_xlsx_fixed
	}
	if isnil(g_xlsx_fixed_mu) {
		// before init() made the mutex: module initialisation, one thread
		g_xlsx_fixed = xlsx_fixed_build()
		stdatomic.store_u64(&g_xlsx_fixed_done, 1)
		return g_xlsx_fixed
	}
	g_xlsx_fixed_mu.@lock()
	if g_xlsx_fixed_done == 0 {
		g_xlsx_fixed = xlsx_fixed_build()
		stdatomic.store_u64(&g_xlsx_fixed_done, 1)
	}
	g_xlsx_fixed_mu.unlock()
	return g_xlsx_fixed
}

fn xlsx_fixed_build() &XlsxFixedTables {
	stdatomic.add_u64(&g_xlsx_fixed_built, 1)
	ll_lens := xlsx_fixed_litlen_lengths()
	d_lens := []int{len: 30, init: 5}
	return &XlsxFixedTables{
		crc:        xlsx_crc_build()
		ll_table:   xlsx_flat_table_or_panic(ll_lens, 9)
		dist_table: xlsx_flat_table_or_panic(d_lens, 5)
		len_emit:   xlsx_len_codes()
		dist_sym:   xlsx_dist_syms()
		dist_codes: xlsx_fixed_dist_codes()
		ll_lens:    ll_lens
		ll_emit:    xlsx_fixed_ll_emits(xlsx_fixed_ll_codes(), ll_lens)
		d_lens:     d_lens
		len_sym:    xlsx_len_syms()
	}
}

fn xlsx_crc_build() []u32 {
	mut t := []u32{len: 8 * 256}
	for i in 0 .. 256 {
		mut c := u32(i)
		for _ in 0 .. 8 {
			c = if c & 1 != 0 { (c >> 1) ^ u32(0xedb88320) } else { c >> 1 }
		}
		t[i] = c
	}
	for i in 0 .. 256 {
		for k in 1 .. 8 {
			prev := t[(k - 1) * 256 + i]
			t[k * 256 + i] = (prev >> 8) ^ t[int(prev & 0xff)]
		}
	}
	return t
}

// xlsx_crc_update continues a CRC-32 (IEEE, hash.crc32's checksum) over the
// next bytes, eight bytes a step: `crc` is the checksum of the bytes before,
// 0 at the start, so a whole buffer's is xlsx_crc_update(0, data). Every CRC
// of the module runs here: the read path's parts, the streamed worksheet as
// its window refills, emit's parts and the zip writer's entries.
@[direct_array_access]
fn xlsx_crc_update(crc u32, data []u8) u32 {
	t := xlsx_fixed().crc
	mut c := ~crc
	mut i := 0
	n := data.len
	for i + 8 <= n {
		lo := c ^ (u32(data[i]) | (u32(data[i + 1]) << 8) | (u32(data[i + 2]) << 16) | (u32(data[
			i + 3]) << 24))
		c = t[7 * 256 + int(lo & 0xff)] ^ t[6 * 256 + int((lo >> 8) & 0xff)] ^ t[5 * 256 +
			int((lo >> 16) & 0xff)] ^ t[4 * 256 + int(lo >> 24)] ^ t[3 * 256 + int(data[i + 4])] ^ t[
			2 * 256 + int(data[i + 5])] ^ t[256 + int(data[i + 6])] ^ t[int(data[i + 7])]
		i += 8
	}
	for i < n {
		c = t[int((c ^ u32(data[i])) & 0xff)] ^ (c >> 8)
		i++
	}
	return ~c
}

// ── shared DEFLATE tables (RFC 1951 §3.2.5, §3.2.6) ─────────────────────────

const xlsx_len_base = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59,
	67, 83, 99, 115, 131, 163, 195, 227, 258]
const xlsx_len_extra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4,
	5, 5, 5, 5, 0]
const xlsx_dist_base = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385,
	513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577]
const xlsx_dist_extra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10,
	10, 11, 11, 12, 12, 13, 13]
const xlsx_cl_order = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

const xlsx_huff_invalid = u32(0xffff_ffff)

fn xlsx_fixed_litlen_lengths() []int {
	mut lens := []int{len: 288}
	for s in 0 .. 288 {
		lens[s] = if s < 144 {
			8
		} else if s < 256 {
			9
		} else if s < 280 {
			7
		} else {
			8
		}
	}
	return lens
}

fn xlsx_flat_table_or_panic(lengths []int, max_bits int) []u32 {
	return huffman.flat_table(lengths: lengths, max_bits: max_bits, bit_order: .lsb_first) or {
		panic('xlsx: the fixed Huffman table failed to build: ${err}')
	}
}

// ── XlsxInflater: resumable pull inflate ────────────────────────────────────

const xlsx_in_chunk = 65536
const xlsx_history = 32768
// The window buffer holds 32 KB of history plus room for one decode run;
// it slides (the last 32 KB to the front) once less than 32 KB is free.
const xlsx_win_cap = 131072
// A literal/length + distance pair spends at most 15 + 5 + 15 + 13 bits.
const xlsx_pair_bits = 48

enum XlsxInflateState {
	header
	stored
	huffman
	done
	failed
}

@[heap]
struct XlsxInflater {
mut:
	src      XlsxByteSource
	inbuf    []u8
	inpos    int
	inlen    int
	in_total i64 // bytes pulled from the source
	src_eof  bool
	bits     u64 // bit accumulator, LSB first
	nbits    int
	win      []u8
	rpos     int // next byte of win to deliver
	wpos     int // next byte of win to decode into
	state    XlsxInflateState
	last     bool // the current block carries BFINAL
	left     int  // bytes left in the current stored block
	ll       []u32
	ll_bits  int
	dt       []u32
	dt_bits  int
	err_msg  string
}

// xlsx_inflater_new starts inflating the raw DEFLATE stream `src` yields.
// Memory is bounded by the caller's `out` buffer, the 128 KB window and one
// 64 KB input chunk, whatever the stream's size.
fn xlsx_inflater_new(src XlsxByteSource) &XlsxInflater {
	return &XlsxInflater{
		src:   src
		inbuf: []u8{len: xlsx_in_chunk}
		win:   []u8{len: xlsx_win_cap}
		state: .header
	}
}

// consumed answers how many compressed bytes the decoder has used: after the
// end of the stream, the stream's exact length (its last partial byte
// counted), so a caller can find what follows it.
fn (i &XlsxInflater) consumed() i64 {
	return i.in_total - i64(i.inlen - i.inpos) - i64(i.nbits >> 3)
}

// read fills `out` (up to its length) with the next inflated bytes and
// answers how many; 0 at the end of the stream (or for an empty `out`). A
// malformed or truncated stream is an error, and stays one on later calls.
fn (mut i XlsxInflater) read(mut out []u8) !int {
	if i.state == .failed {
		return error(i.err_msg)
	}
	mut n := 0
	for n < out.len {
		if i.rpos == i.wpos {
			if i.state == .done {
				break
			}
			if i.win.len - i.wpos < xlsx_history {
				unsafe { vmemcpy(&i.win[0], &i.win[i.wpos - xlsx_history], xlsx_history) }
				i.wpos = xlsx_history
				i.rpos = xlsx_history
			}
			i.fill() or {
				i.state = .failed
				i.err_msg = err.msg()
				return err
			}
			continue
		}
		mut take := i.wpos - i.rpos
		if take > out.len - n {
			take = out.len - n
		}
		unsafe { vmemcpy(&out[n], &i.win[i.rpos], take) }
		n += take
		i.rpos += take
	}
	return n
}

fn xlsx_inflate_err(msg string) IError {
	return error('${xlsx_err_malformed}|xlsx: deflate stream ${msg}')
}

// load_chunk pulls the next input chunk; false at the source's end.
fn (mut i XlsxInflater) load_chunk() !bool {
	if i.src_eof {
		return false
	}
	n := i.src.read(mut i.inbuf)!
	if n <= 0 {
		i.src_eof = true
		return false
	}
	if n > i.inbuf.len {
		return error('${xlsx_err_malformed}|xlsx: byte source over-reported a read')
	}
	i.inpos = 0
	i.inlen = n
	i.in_total += n
	return true
}

// refill tops the accumulator up to at least 56 bits, short only at the
// source's end. Bits above nbits are always zero.
@[direct_array_access]
fn (mut i XlsxInflater) refill() ! {
	for i.nbits <= 56 {
		if i.inpos + 8 <= i.inlen {
			v := binary.little_endian_u64_at(i.inbuf, i.inpos)
			k := (63 - i.nbits) >> 3
			i.bits |= v << u64(i.nbits)
			i.inpos += k
			i.nbits += k * 8
			i.bits &= (u64(1) << u64(i.nbits)) - 1
			return
		}
		if i.inpos < i.inlen {
			i.bits |= u64(i.inbuf[i.inpos]) << u64(i.nbits)
			i.inpos++
			i.nbits += 8
		} else if !i.load_chunk()! {
			return
		}
	}
}

fn (mut i XlsxInflater) getbits(n int) !u32 {
	if i.nbits < n {
		i.refill()!
		if i.nbits < n {
			return xlsx_inflate_err('is truncated')
		}
	}
	v := u32(i.bits & ((u64(1) << u64(n)) - 1))
	i.bits >>= u64(n)
	i.nbits -= n
	return v
}

@[direct_array_access]
fn (mut i XlsxInflater) decode_sym(table []u32, tbits int) !int {
	if i.nbits < tbits {
		i.refill()!
	}
	e := table[int(i.bits & ((u64(1) << u64(tbits)) - 1))]
	if e == xlsx_huff_invalid {
		if i.nbits < tbits {
			return xlsx_inflate_err('is truncated')
		}
		return xlsx_inflate_err('has an invalid Huffman code')
	}
	l := int(e & 0x1f)
	if l > i.nbits {
		return xlsx_inflate_err('is truncated')
	}
	i.bits >>= u64(l)
	i.nbits -= l
	return int(e >> 5)
}

fn xlsx_table_for(lengths []int) !([]u32, int) {
	mut max_bits := 0
	for l in lengths {
		if l > max_bits {
			max_bits = l
		}
	}
	if max_bits == 0 {
		return [xlsx_huff_invalid], 0
	}
	t := huffman.flat_table(lengths: lengths, max_bits: max_bits, bit_order: .lsb_first) or {
		return xlsx_inflate_err('has an over-subscribed Huffman code')
	}
	return t, max_bits
}

// read_dynamic reads a dynamic block's code-length header (RFC 1951 §3.2.7).
fn (mut i XlsxInflater) read_dynamic() ! {
	hlit := int(i.getbits(5)!) + 257
	hdist := int(i.getbits(5)!) + 1
	hclen := int(i.getbits(4)!) + 4
	if hlit > 286 || hdist > 30 {
		return xlsx_inflate_err('declares too many codes')
	}
	mut cl := []int{len: 19}
	for k in 0 .. hclen {
		cl[xlsx_cl_order[k]] = int(i.getbits(3)!)
	}
	cl_table, cl_bits := xlsx_table_for(cl)!
	if cl_bits == 0 {
		return xlsx_inflate_err('has an empty code-length code')
	}
	total := hlit + hdist
	mut lens := []int{len: total}
	mut k := 0
	for k < total {
		sym := i.decode_sym(cl_table, cl_bits)!
		if sym < 16 {
			lens[k] = sym
			k++
			continue
		}
		mut rep := 0
		mut val := 0
		if sym == 16 {
			if k == 0 {
				return xlsx_inflate_err('repeats a code length with no history')
			}
			val = lens[k - 1]
			rep = int(i.getbits(2)!) + 3
		} else if sym == 17 {
			rep = int(i.getbits(3)!) + 3
		} else {
			rep = int(i.getbits(7)!) + 11
		}
		if k + rep > total {
			return xlsx_inflate_err('repeats code lengths past the table')
		}
		for _ in 0 .. rep {
			lens[k] = val
			k++
		}
	}
	if lens[256] == 0 {
		return xlsx_inflate_err('has no end-of-block code')
	}
	i.ll, i.ll_bits = xlsx_table_for(lens[..hlit])!
	i.dt, i.dt_bits = xlsx_table_for(lens[hlit..])!
}

// fill decodes from the current position until the window has no room for
// another run, the stream ends, or an error.
fn (mut i XlsxInflater) fill() ! {
	for {
		match i.state {
			.header {
				i.last = i.getbits(1)! == 1
				btype := i.getbits(2)!
				match btype {
					0 {
						i.getbits(i.nbits & 7)!
						len_ := i.getbits(16)!
						nlen := i.getbits(16)!
						if len_ != (~nlen & 0xffff) {
							return xlsx_inflate_err('has a bad stored-block length')
						}
						i.left = int(len_)
						i.state = .stored
					}
					1 {
						fx := xlsx_fixed()
						i.ll = fx.ll_table
						i.ll_bits = 9
						i.dt = fx.dist_table
						i.dt_bits = 5
						i.state = .huffman
					}
					2 {
						i.read_dynamic()!
						i.state = .huffman
					}
					else {
						return xlsx_inflate_err('uses the reserved block type')
					}
				}
			}
			.stored {
				if i.copy_stored()! {
					return
				}
				i.state = if i.last { XlsxInflateState.done } else { XlsxInflateState.header }
			}
			.huffman {
				if !i.inflate_codes()! {
					return
				}
				i.state = if i.last { XlsxInflateState.done } else { XlsxInflateState.header }
			}
			.done, .failed {
				return
			}
		}
	}
}

// copy_stored moves a stored block's bytes into the window; true when the
// window filled before the block ended.
@[direct_array_access]
fn (mut i XlsxInflater) copy_stored() !bool {
	for i.left > 0 {
		if i.wpos >= i.win.len {
			return true
		}
		if i.nbits >= 8 {
			i.win[i.wpos] = u8(i.bits)
			i.bits >>= 8
			i.nbits -= 8
			i.wpos++
			i.left--
			continue
		}
		i.bits = 0
		i.nbits = 0
		if i.inpos >= i.inlen {
			if !i.load_chunk()! {
				return xlsx_inflate_err('is truncated')
			}
		}
		mut n := i.left
		if n > i.win.len - i.wpos {
			n = i.win.len - i.wpos
		}
		if n > i.inlen - i.inpos {
			n = i.inlen - i.inpos
		}
		unsafe { vmemcpy(&i.win[i.wpos], &i.inbuf[i.inpos], n) }
		i.wpos += n
		i.inpos += n
		i.left -= n
	}
	return false
}

// inflate_codes decodes a Huffman block's symbols; true at its end-of-block,
// false when the window has no room for another 258-byte match. The hot
// loop runs on locals (a byte store may alias any field) and writes them
// back before every call that reads the fields.
@[direct_array_access]
fn (mut i XlsxInflater) inflate_codes() !bool {
	ll := i.ll
	dt := i.dt
	llmask := (u64(1) << u64(i.ll_bits)) - 1
	dmask := (u64(1) << u64(i.dt_bits)) - 1
	mut win := unsafe { i.win }
	inbuf := i.inbuf
	limit := win.len - 258
	mut bits := i.bits
	mut nbits := i.nbits
	mut wpos := i.wpos
	for wpos <= limit {
		if nbits < xlsx_pair_bits {
			if i.inpos + 8 <= i.inlen {
				v := binary.little_endian_u64_at(inbuf, i.inpos)
				k := (63 - nbits) >> 3
				bits |= v << u64(nbits)
				i.inpos += k
				nbits += k * 8
				bits &= (u64(1) << u64(nbits)) - 1
			} else {
				i.bits = bits
				i.nbits = nbits
				i.wpos = wpos
				i.refill()!
				if i.nbits < xlsx_pair_bits {
					// Near the source's end: one symbol, every read checked.
					if i.decode_one_checked()! {
						return true
					}
					bits = i.bits
					nbits = i.nbits
					wpos = i.wpos
					continue
				}
				bits = i.bits
				nbits = i.nbits
			}
		}
		e := ll[int(bits & llmask)]
		if e == xlsx_huff_invalid {
			i.bits = bits
			i.nbits = nbits
			i.wpos = wpos
			return xlsx_inflate_err('has an invalid Huffman code')
		}
		l := int(e & 0x1f)
		bits >>= u64(l)
		nbits -= l
		sym := int(e >> 5)
		if sym < 256 {
			win[wpos] = u8(sym)
			wpos++
			continue
		}
		if sym == 256 {
			i.bits = bits
			i.nbits = nbits
			i.wpos = wpos
			return true
		}
		li := sym - 257
		if li >= 29 {
			i.wpos = wpos
			return xlsx_inflate_err('has an invalid length symbol')
		}
		eb := xlsx_len_extra[li]
		length := xlsx_len_base[li] + int(bits & ((u64(1) << u64(eb)) - 1))
		bits >>= u64(eb)
		nbits -= eb
		de := dt[int(bits & dmask)]
		if de == xlsx_huff_invalid {
			i.wpos = wpos
			return xlsx_inflate_err('has an invalid distance code')
		}
		dl := int(de & 0x1f)
		bits >>= u64(dl)
		nbits -= dl
		ds := int(de >> 5)
		if ds >= 30 {
			i.wpos = wpos
			return xlsx_inflate_err('has an invalid distance symbol')
		}
		db := xlsx_dist_extra[ds]
		dist := xlsx_dist_base[ds] + int(bits & ((u64(1) << u64(db)) - 1))
		bits >>= u64(db)
		nbits -= db
		if dist > wpos {
			i.wpos = wpos
			return xlsx_inflate_err('refers back past its start')
		}
		mut from := wpos - dist
		if dist >= length {
			unsafe { vmemcpy(&win[wpos], &win[from], length) }
			wpos += length
		} else {
			for _ in 0 .. length {
				win[wpos] = win[from]
				wpos++
				from++
			}
		}
	}
	i.bits = bits
	i.nbits = nbits
	i.wpos = wpos
	return false
}

// decode_one_checked decodes one symbol with every bit read checked (the
// accumulator may hold fewer bits than a pair needs); true at end-of-block.
@[direct_array_access]
fn (mut i XlsxInflater) decode_one_checked() !bool {
	sym := i.decode_sym(i.ll, i.ll_bits)!
	if sym < 256 {
		i.win[i.wpos] = u8(sym)
		i.wpos++
		return false
	}
	if sym == 256 {
		return true
	}
	li := sym - 257
	if li >= 29 {
		return xlsx_inflate_err('has an invalid length symbol')
	}
	length := xlsx_len_base[li] + int(i.getbits(xlsx_len_extra[li])!)
	if i.dt_bits == 0 {
		return xlsx_inflate_err('has an invalid distance code')
	}
	ds := i.decode_sym(i.dt, i.dt_bits)!
	if ds >= 30 {
		return xlsx_inflate_err('has an invalid distance symbol')
	}
	dist := xlsx_dist_base[ds] + int(i.getbits(xlsx_dist_extra[ds])!)
	if dist > i.wpos {
		return xlsx_inflate_err('refers back past its start')
	}
	mut from := i.wpos - dist
	for _ in 0 .. length {
		i.win[i.wpos] = i.win[from]
		i.wpos++
		from++
	}
	return false
}

// ── XlsxDeflater: chunked raw-DEFLATE emission ──────────────────────────────

const xlsx_defl_block = 65536
const xlsx_defl_hash_bits = 15
const xlsx_defl_hash_size = 1 << xlsx_defl_hash_bits
const xlsx_defl_max_chain = 64

fn xlsx_bit_reverse(v u32, n int) u32 {
	mut r := u32(0)
	mut x := v
	for _ in 0 .. n {
		r = (r << 1) | (x & 1)
		x >>= 1
	}
	return r
}

// xlsx_fixed_ll_codes: the fixed lit/len codes (RFC 1951 §3.2.6), bit-reversed
// for the LSB-first writer.
fn xlsx_fixed_ll_codes() []u32 {
	mut c := []u32{len: 288}
	for s in 0 .. 288 {
		c[s] = if s < 144 {
			xlsx_bit_reverse(u32(0x30 + s), 8)
		} else if s < 256 {
			xlsx_bit_reverse(u32(0x190 + s - 144), 9)
		} else if s < 280 {
			xlsx_bit_reverse(u32(s - 256), 7)
		} else {
			xlsx_bit_reverse(u32(0xc0 + s - 280), 8)
		}
	}
	return c
}

// xlsx_len_codes maps a match length (3..258) to its whole fixed-code
// emission: (bits << 5) | bit count, the reversed code with the extra bits
// above it.
fn xlsx_len_codes() []u32 {
	codes := xlsx_fixed_ll_codes()
	mut out := []u32{len: 259}
	for l in 3 .. 259 {
		mut li := 28
		for li > 0 && xlsx_len_base[li] > l {
			li--
		}
		sym := 257 + li
		clen := if sym < 280 { 7 } else { 8 }
		v := codes[sym] | (u32(l - xlsx_len_base[li]) << u32(clen))
		out[l] = (v << 5) | u32(clen + xlsx_len_extra[li])
	}
	return out
}

// xlsx_dist_sym maps a distance to its code: index d-1 for d <= 256, else
// 256 + (d-1) >> 7 (zlib's two-range table).
fn xlsx_dist_syms() []u8 {
	mut out := []u8{len: 512}
	for d in 1 .. 32769 {
		idx := if d <= 256 { d - 1 } else { 256 + ((d - 1) >> 7) }
		mut ds := 29
		for ds > 0 && xlsx_dist_base[ds] > d {
			ds--
		}
		out[idx] = u8(ds)
	}
	return out
}

fn xlsx_fixed_dist_codes() []u32 {
	mut c := []u32{len: 30}
	for d in 0 .. 30 {
		c[d] = xlsx_bit_reverse(u32(d), 5)
	}
	return c
}

// xlsx_fixed_ll_emits: the fixed lit/len codes as emit_tokens takes them.
fn xlsx_fixed_ll_emits(lit_codes []u32, ll_lens []int) []u32 {
	mut out := []u32{len: 257}
	for s in 0 .. 257 {
		out[s] = (lit_codes[s] << 5) | u32(ll_lens[s])
	}
	return out
}

// xlsx_len_sym maps a match length (3..258) to its length code index 0..28
// (lit/len symbol 257 + index).
fn xlsx_len_syms() []u8 {
	mut out := []u8{len: 259}
	for l in 3 .. 259 {
		mut li := 28
		for li > 0 && xlsx_len_base[li] > l {
			li--
		}
		out[l] = u8(li)
	}
	return out
}

// ── dynamic Huffman blocks (RFC 1951 §3.2.7) ────────────────────────────────
//
// After the fork's deflate_dynamic.v (huff_lengths_from_freqs,
// rle_code_lengths, emit_dynamic_block), private to that module and so
// re-derived here; the length limit is miniz's Kraft repair
// (tdefl_huffman_enforce_max_code_size). Every tie breaks on the symbol
// index, so the codes are a function of the counts alone.

// the extra bits of the code-length symbols 16, 17 and 18
const xlsx_cl_extra = [2, 3, 7]

// XlsxDynPlan is one block's dynamic code: the lit/len, distance and
// code-length code lengths and (bit-reversed) codes, the run-length coded
// lengths as sent (symbol | extra << 5), the header counts, and the bits the
// block costs without the length and distance extra bits.
struct XlsxDynPlan {
	ll_lens  []int
	ll_codes []u32
	d_lens   []int
	d_codes  []u32
	cl_lens  []int
	cl_codes []u32
	cl_toks  []u32
	hlit     int
	hdist    int
	hclen    int
	bits     i64
}

fn xlsx_dyn_plan(ll_freq []int, d_freq []int) XlsxDynPlan {
	ll_lens := xlsx_huff_lengths(ll_freq, 15)
	mut d_lens := xlsx_huff_lengths(d_freq, 15)
	// A block without matches still sends one distance code (as zlib does).
	if d_lens.all(it == 0) {
		d_lens[0] = 1
	}
	mut hlit := 286
	for hlit > 257 && ll_lens[hlit - 1] == 0 {
		hlit--
	}
	mut hdist := 30
	for hdist > 1 && d_lens[hdist - 1] == 0 {
		hdist--
	}
	mut both := []int{cap: hlit + hdist}
	both << ll_lens[..hlit]
	both << d_lens[..hdist]
	cl_toks := xlsx_rle_lengths(both)
	mut cl_freq := []int{len: 19}
	for t in cl_toks {
		cl_freq[int(t & 0x1f)]++
	}
	// Lit/len lengths always include the end-of-block code and another, so
	// the code-length code has at least two symbols: a complete code, which
	// zlib's inflate requires of it.
	cl_lens := xlsx_huff_lengths(cl_freq, 7)
	mut hclen := 19
	for hclen > 4 && cl_lens[xlsx_cl_order[hclen - 1]] == 0 {
		hclen--
	}
	mut bits := i64(3 + 5 + 5 + 4 + 3 * hclen)
	for t in cl_toks {
		sym := int(t & 0x1f)
		bits += i64(cl_lens[sym])
		if sym >= 16 {
			bits += i64(xlsx_cl_extra[sym - 16])
		}
	}
	for s in 0 .. 286 {
		bits += i64(ll_freq[s]) * i64(ll_lens[s])
	}
	for s in 0 .. 30 {
		bits += i64(d_freq[s]) * i64(d_lens[s])
	}
	return XlsxDynPlan{
		ll_lens:  ll_lens
		ll_codes: xlsx_canonical_codes(ll_lens)
		d_lens:   d_lens
		d_codes:  xlsx_canonical_codes(d_lens)
		cl_lens:  cl_lens
		cl_codes: xlsx_canonical_codes(cl_lens)
		cl_toks:  cl_toks
		hlit:     hlit
		hdist:    hdist
		hclen:    hclen
		bits:     bits
	}
}

// xlsx_huff_lengths computes Huffman code lengths of at most `max_bits` for
// the symbols with a nonzero count; a lone symbol gets length 1. The tree is
// built from two sorted queues (leaves by (count, symbol), then the merged
// nodes in the order made), depths past max_bits are cut to it, and the
// over-full code is repaired by moving codes one level down until the Kraft
// sum is exact. The rarest symbols take the longest lengths.
@[direct_array_access]
fn xlsx_huff_lengths(freqs []int, max_bits int) []int {
	mut lens := []int{len: freqs.len}
	mut keys := []u64{cap: freqs.len}
	for s, f in freqs {
		if f > 0 {
			keys << ((u64(f) << 16) | u64(s))
		}
	}
	m := keys.len
	if m == 0 {
		return lens
	}
	if m == 1 {
		lens[int(keys[0] & 0xffff)] = 1
		return lens
	}
	keys.sort()
	total := 2 * m - 1
	mut weight := []u64{len: total}
	mut parent := []int{len: total}
	for i in 0 .. m {
		weight[i] = keys[i] >> 16
	}
	mut lq := 0 // the next leaf, in [0, m)
	mut iq := m // the next merged node, in [m, next)
	mut next := m
	for next < total {
		mut pair := [0, 0]!
		for j in 0 .. 2 {
			if lq < m && (iq >= next || weight[lq] <= weight[iq]) {
				pair[j] = lq
				lq++
			} else {
				pair[j] = iq
				iq++
			}
		}
		weight[next] = weight[pair[0]] + weight[pair[1]]
		parent[pair[0]] = next
		parent[pair[1]] = next
		next++
	}
	// A node's parent has a larger index: depths fill from the root down.
	mut depth := []int{len: total}
	for i := total - 2; i >= 0; i-- {
		depth[i] = depth[parent[i]] + 1
	}
	mut bl_count := []int{len: max_bits + 1}
	for i in 0 .. m {
		b := if depth[i] > max_bits { max_bits } else { depth[i] }
		bl_count[b]++
	}
	mut kraft := u64(0)
	for b in 1 .. max_bits + 1 {
		kraft += u64(bl_count[b]) << u64(max_bits - b)
	}
	for kraft > u64(1) << u64(max_bits) {
		bl_count[max_bits]--
		for b := max_bits - 1; b > 0; b-- {
			if bl_count[b] > 0 {
				bl_count[b]--
				bl_count[b + 1] += 2
				break
			}
		}
		kraft--
	}
	mut k := 0
	for b := max_bits; b >= 1; b-- {
		for _ in 0 .. bl_count[b] {
			lens[int(keys[k] & 0xffff)] = b
			k++
		}
	}
	return lens
}

// xlsx_canonical_codes assigns the canonical codes of RFC 1951 §3.2.2 to
// `lens`, bit-reversed for the LSB-first writer.
fn xlsx_canonical_codes(lens []int) []u32 {
	mut bl_count := []int{len: 16}
	for l in lens {
		bl_count[l]++
	}
	bl_count[0] = 0
	mut next_code := []u32{len: 16}
	mut c := u32(0)
	for b in 1 .. 16 {
		c = (c + u32(bl_count[b - 1])) << 1
		next_code[b] = c
	}
	mut codes := []u32{len: lens.len}
	for s, l in lens {
		if l > 0 {
			codes[s] = xlsx_bit_reverse(next_code[l], l)
			next_code[l]++
		}
	}
	return codes
}

// xlsx_rle_lengths run-length codes a code-length sequence with the symbols
// 16 (repeat the previous 3..6 times), 17 (3..10 zeros) and 18 (11..138
// zeros), each token symbol | extra << 5.
fn xlsx_rle_lengths(lens []int) []u32 {
	mut out := []u32{cap: lens.len}
	mut i := 0
	for i < lens.len {
		l := lens[i]
		mut run := 1
		for i + run < lens.len && lens[i + run] == l {
			run++
		}
		mut left := run
		if l == 0 {
			for left >= 11 {
				take := if left > 138 { 138 } else { left }
				out << (18 | u32(take - 11) << 5)
				left -= take
			}
			if left >= 3 {
				out << (17 | u32(left - 3) << 5)
				left = 0
			}
		} else {
			out << u32(l)
			left--
			for left >= 3 {
				take := if left > 6 { 6 } else { left }
				out << (16 | u32(take - 3) << 5)
				left -= take
			}
		}
		for _ in 0 .. left {
			out << u32(l)
		}
		i += run
	}
	return out
}

// XlsxBitWriter is an LSB-first bit writer over a byte buffer whose first
// `n` bytes are written; callers reserve room before a run of puts.
struct XlsxBitWriter {
mut:
	buf   []u8
	n     int
	bits  u64
	nbits int
}

fn (mut w XlsxBitWriter) reserve(extra int) {
	if w.n + extra + 8 > w.buf.len {
		mut nb := []u8{len: (w.n + extra + 8) * 2}
		if w.n > 0 {
			unsafe { vmemcpy(&nb[0], &w.buf[0], w.n) }
		}
		w.buf = nb
	}
}

@[direct_array_access; inline]
fn (mut w XlsxBitWriter) put(v u32, nbits int) {
	w.bits |= u64(v) << u64(w.nbits)
	w.nbits += nbits
	if w.nbits >= 32 {
		x := u32(w.bits)
		w.buf[w.n] = u8(x)
		w.buf[w.n + 1] = u8(x >> 8)
		w.buf[w.n + 2] = u8(x >> 16)
		w.buf[w.n + 3] = u8(x >> 24)
		w.n += 4
		w.bits >>= 32
		w.nbits -= 32
	}
}

// whole_bytes moves every complete byte of the accumulator into the buffer.
@[direct_array_access]
fn (mut w XlsxBitWriter) whole_bytes() {
	for w.nbits >= 8 {
		w.buf[w.n] = u8(w.bits)
		w.n++
		w.bits >>= 8
		w.nbits -= 8
	}
}

// align pads the accumulator to a byte boundary with zero bits and moves it
// into the buffer.
fn (mut w XlsxBitWriter) align() {
	if w.nbits & 7 != 0 {
		w.nbits += 8 - (w.nbits & 7)
	}
	w.whole_bytes()
}

@[heap]
struct XlsxDeflater {
mut:
	sink      XlsxByteSink
	pending   []u8
	w         XlsxBitWriter
	head      []i32
	prev      []i32
	tokens    []u32 // the block's LZ77 tokens (see tokenize)
	ll_freq   []int // the block's lit/len symbol counts, 0..285
	d_freq    []int // the block's distance symbol counts, 0..29
	in_total  i64   // uncompressed bytes taken
	out_total i64   // compressed bytes handed to the sink
	finished  bool
}

// xlsx_deflater_new starts a raw DEFLATE stream written to `sink`.
fn xlsx_deflater_new(sink XlsxByteSink) &XlsxDeflater {
	return &XlsxDeflater{
		sink:    sink
		pending: []u8{cap: xlsx_defl_block}
		head:    []i32{len: xlsx_defl_hash_size}
		prev:    []i32{len: xlsx_defl_block}
		tokens:  []u32{len: xlsx_defl_block}
		ll_freq: []int{len: 286}
		d_freq:  []int{len: 30}
	}
}

// write buffers `data`; every full 64 KB is emitted as one non-final block.
fn (mut d XlsxDeflater) write(data []u8) ! {
	if d.finished {
		return error('${xlsx_err_writer_state}|xlsx: deflate stream written after finish')
	}
	mut off := 0
	for off < data.len {
		mut take := xlsx_defl_block - d.pending.len
		if take > data.len - off {
			take = data.len - off
		}
		d.pending << data[off..off + take]
		off += take
		if d.pending.len == xlsx_defl_block {
			d.emit_block()!
		}
	}
	d.in_total += data.len
}

// finish emits the buffered input as a block, then the final empty fixed
// block (BFINAL=1), and flushes the bit writer. The stream is complete.
fn (mut d XlsxDeflater) finish() ! {
	if d.finished {
		return error('${xlsx_err_writer_state}|xlsx: deflate stream finished twice')
	}
	if d.pending.len > 0 {
		d.emit_block()!
	}
	d.w.reserve(16)
	d.w.put(1, 1) // BFINAL
	d.w.put(1, 2) // BTYPE=01 fixed
	d.w.put(0, 7) // end-of-block (code 0000000)
	d.w.align()
	d.drain()!
	d.finished = true
}

fn (mut d XlsxDeflater) drain() ! {
	d.w.whole_bytes()
	if d.w.n > 0 {
		d.sink.write(d.w.buf[..d.w.n])!
		d.out_total += d.w.n
		d.w.n = 0
	}
}

// emit_block encodes the pending input as one non-final block: LZ77
// matches found within the block, coded with the block's own dynamic
// Huffman codes or the fixed ones, whichever costs fewer bits, or stored
// when that is smaller still (incompressible input); then hands the whole
// bytes to the sink. Every choice is a function of the block's bytes alone.
fn (mut d XlsxDeflater) emit_block() ! {
	fx := xlsx_fixed()
	data := d.pending
	nt := d.tokenize(data)
	mut extra := i64(0)
	mut fixed_bits := i64(3)
	for s in 0 .. 286 {
		fixed_bits += i64(d.ll_freq[s]) * i64(fx.ll_lens[s])
	}
	for i in 0 .. 29 {
		extra += i64(d.ll_freq[257 + i]) * i64(xlsx_len_extra[i])
	}
	for ds in 0 .. 30 {
		fixed_bits += i64(d.d_freq[ds]) * 5
		extra += i64(d.d_freq[ds]) * i64(xlsx_dist_extra[ds])
	}
	fixed_bits += extra
	dy := xlsx_dyn_plan(d.ll_freq, d.d_freq)
	dyn_bits := dy.bits + extra
	n_stored := (data.len + 65534) / 65535
	stored_bits := i64(n_stored) * (3 + 7 + 32) + i64(data.len) * 8
	if dyn_bits < fixed_bits && dyn_bits <= stored_bits {
		d.w.reserve(int(dyn_bits / 8) + 64)
		d.w.put(0, 1) // BFINAL=0
		d.w.put(2, 2) // BTYPE=10 dynamic
		d.w.put(u32(dy.hlit - 257), 5)
		d.w.put(u32(dy.hdist - 1), 5)
		d.w.put(u32(dy.hclen - 4), 4)
		for k in 0 .. dy.hclen {
			d.w.put(u32(dy.cl_lens[xlsx_cl_order[k]]), 3)
		}
		for t in dy.cl_toks {
			sym := int(t & 0x1f)
			d.w.put(dy.cl_codes[sym], dy.cl_lens[sym])
			if sym >= 16 {
				d.w.put(t >> 5, xlsx_cl_extra[sym - 16])
			}
		}
		mut ll_emit := []u32{len: 286}
		for s in 0 .. 286 {
			ll_emit[s] = (dy.ll_codes[s] << 5) | u32(dy.ll_lens[s])
		}
		mut len_emit := []u32{len: 259}
		for l in 3 .. 259 {
			li := int(fx.len_sym[l])
			cl := dy.ll_lens[257 + li]
			v := dy.ll_codes[257 + li] | (u32(l - xlsx_len_base[li]) << u32(cl))
			len_emit[l] = (v << 5) | u32(cl + xlsx_len_extra[li])
		}
		d.emit_tokens(nt, ll_emit, len_emit, dy.d_codes, dy.d_lens)
	} else if fixed_bits <= stored_bits {
		d.w.reserve(int(fixed_bits / 8) + 64)
		d.w.put(0, 1) // BFINAL=0
		d.w.put(1, 2) // BTYPE=01 fixed
		d.emit_tokens(nt, fx.ll_emit, fx.len_emit, fx.dist_codes, fx.d_lens)
	} else {
		d.w.reserve(data.len + n_stored * 8 + 16)
		mut off := 0
		for off < data.len {
			mut n := data.len - off
			if n > 65535 {
				n = 65535
			}
			d.w.put(0, 1) // BFINAL=0
			d.w.put(0, 2) // BTYPE=00 stored
			d.w.align()
			d.w.put(u32(n), 16)
			d.w.put(u32(~n & 0xffff), 16)
			d.w.whole_bytes()
			unsafe { vmemcpy(&d.w.buf[d.w.n], &data[off], n) }
			d.w.n += n
			off += n
		}
	}
	d.pending.clear()
	d.drain()!
}

// emit_tokens writes the first `n` tokens and the end-of-block code with the
// given codes: ll_emit and len_emit packed (bits << 5) | bit count as
// xlsx_len_codes packs them, a distance as its code then its extra bits.
@[direct_array_access]
fn (mut d XlsxDeflater) emit_tokens(n int, ll_emit []u32, len_emit []u32, d_codes []u32, d_lens []int) {
	dist_sym := xlsx_fixed().dist_sym
	toks := d.tokens
	for k in 0 .. n {
		t := toks[k]
		l := t >> 16
		if l == 0 {
			e := ll_emit[int(t)]
			d.w.put(e >> 5, int(e & 0x1f))
		} else {
			le := len_emit[l]
			d.w.put(le >> 5, int(le & 0x1f))
			off := int(t & 0xffff)
			didx := if off <= 256 { off - 1 } else { 256 + ((off - 1) >> 7) }
			ds := int(dist_sym[didx])
			dl := d_lens[ds]
			d.w.put(d_codes[ds] | (u32(off - xlsx_dist_base[ds]) << u32(dl)), dl +
				xlsx_dist_extra[ds])
		}
	}
	e := ll_emit[256]
	d.w.put(e >> 5, int(e & 0x1f))
}

@[inline]
fn xlsx_hash3(data []u8, pos int) int {
	v := u32(data[pos]) | (u32(data[pos + 1]) << 8) | (u32(data[pos + 2]) << 16)
	return int((v * u32(2654435761)) >> u32(32 - xlsx_defl_hash_bits))
}

// tokenize runs greedy LZ77 over hash chains (max chain 64, distances
// within 32 KB and the block) on `data`, records the tokens in d.tokens —
// a literal as its byte, a match as (length << 16) | distance — and counts
// the lit/len and distance symbols (the end-of-block code once) into
// d.ll_freq and d.d_freq. It answers the token count.
@[direct_array_access]
fn (mut d XlsxDeflater) tokenize(data []u8) int {
	fx := xlsx_fixed()
	len_sym := fx.len_sym
	dist_sym := fx.dist_sym
	mut head := unsafe { d.head }
	mut prev := unsafe { d.prev }
	mut toks := unsafe { d.tokens }
	mut ll_freq := unsafe { d.ll_freq }
	mut d_freq := unsafe { d.d_freq }
	for k in 0 .. head.len {
		head[k] = -1
	}
	for k in 0 .. ll_freq.len {
		ll_freq[k] = 0
	}
	for k in 0 .. d_freq.len {
		d_freq[k] = 0
	}
	ll_freq[256] = 1
	mut nt := 0
	n := data.len
	mut pos := 0
	for pos < n {
		mut best_len := 0
		mut best_off := 0
		if pos + 3 <= n {
			h := xlsx_hash3(data, pos)
			mut cand := int(head[h])
			prev[pos] = head[h]
			head[h] = i32(pos)
			max_len := if n - pos < 258 { n - pos } else { 258 }
			mut chain := 0
			for cand >= 0 && chain < xlsx_defl_max_chain {
				off := pos - cand
				if off > xlsx_history {
					break
				}
				if data[cand + best_len] == data[pos + best_len] && data[cand] == data[pos] {
					mut l := 1
					for l < max_len && data[cand + l] == data[pos + l] {
						l++
					}
					if l > best_len {
						best_len = l
						best_off = off
						if l == max_len {
							break
						}
					}
				}
				cand = int(prev[cand])
				chain++
			}
		}
		if best_len >= 3 {
			toks[nt] = (u32(best_len) << 16) | u32(best_off)
			nt++
			ll_freq[257 + int(len_sym[best_len])]++
			didx := if best_off <= 256 { best_off - 1 } else { 256 + ((best_off - 1) >> 7) }
			d_freq[int(dist_sym[didx])]++
			end := pos + best_len
			pos++
			for pos < end {
				if pos + 3 <= n {
					h := xlsx_hash3(data, pos)
					prev[pos] = head[h]
					head[h] = i32(pos)
				}
				pos++
			}
		} else {
			b := data[pos]
			toks[nt] = u32(b)
			nt++
			ll_freq[b]++
			pos++
		}
	}
	return nt
}

// ── XlsxZipWriter: streaming zip ────────────────────────────────────────────

const xlsx_zip_sig_dd = u32(0x08074b50)
const xlsx_zip_u32_max = i64(0xffff_ffff)

struct XlsxZipRecord {
	name       string
	method     u32
	crc        u32
	csz        i64
	usz        i64
	offset     i64
	descriptor bool // the entry's sizes and CRC follow it in a data descriptor
}

@[heap]
struct XlsxZipWriter {
mut:
	sink       XlsxByteSink
	offset     i64 // bytes handed to the sink so far
	records    []XlsxZipRecord
	names      map[string]bool
	open       bool
	finished   bool
	cur_name   string
	cur_method u32
	cur_offset i64
	cur_crc    u32
	cur_usz    i64
	cur_csz    i64
	defl       &XlsxDeflater = unsafe { nil }
}

// xlsx_zip_writer_new starts an archive written to `sink`.
fn xlsx_zip_writer_new(sink XlsxByteSink) &XlsxZipWriter {
	return &XlsxZipWriter{
		sink: sink
	}
}

fn (mut z XlsxZipWriter) put(data []u8) ! {
	z.sink.write(data)!
	z.offset += data.len
}

fn (mut z XlsxZipWriter) check_new_name(name string) ! {
	if z.finished {
		return error('${xlsx_err_writer_state}|xlsx: zip entry begun after finish')
	}
	if z.open {
		return error('${xlsx_err_writer_state}|xlsx: zip entry "${name}" begun while "${z.cur_name}" is open')
	}
	if !zip_name_ok(name) || name.len > 0xffff {
		return error('${xlsx_err_invalid}|xlsx: unsafe zip entry name "${name}"')
	}
	if name in z.names {
		return error('${xlsx_err_invalid}|xlsx: duplicate zip entry name "${name}"')
	}
}

fn xlsx_zip_local_header(name string, method u32, flags u32, crc u32, csz u32, usz u32) []u8 {
	dos_time, dos_date := zip_unix_to_dos(zip_dos_epoch_unix)
	mut h := []u8{cap: 30 + name.len}
	zip_put_u32(mut h, zip_sig_lfh)
	zip_put_u16(mut h, 20) // version needed
	zip_put_u16(mut h, flags)
	zip_put_u16(mut h, method)
	zip_put_u16(mut h, dos_time)
	zip_put_u16(mut h, dos_date)
	zip_put_u32(mut h, crc)
	zip_put_u32(mut h, csz)
	zip_put_u32(mut h, usz)
	zip_put_u16(mut h, u32(name.len))
	zip_put_u16(mut h, 0) // extra length
	h << name.bytes()
	return h
}

// begin_entry writes an entry's local header (data-descriptor flag set,
// CRC and sizes zero, the DOS epoch) and opens it for `write`: deflated
// (method 8) when `deflated`, else stored (method 0).
fn (mut z XlsxZipWriter) begin_entry(name string, deflated bool) ! {
	z.check_new_name(name)!
	method := if deflated { u32(8) } else { u32(0) }
	z.cur_name = name
	z.cur_method = method
	z.cur_offset = z.offset
	z.cur_crc = 0
	z.cur_usz = 0
	z.cur_csz = 0
	z.names[name] = true
	z.put(xlsx_zip_local_header(name, method, 0x0808, 0, 0, 0))!
	if deflated {
		z.defl = xlsx_deflater_new(z.sink)
	}
	z.open = true
}

// write appends `data` to the open entry, updating its CRC-32 and size.
fn (mut z XlsxZipWriter) write(data []u8) ! {
	if !z.open {
		return error('${xlsx_err_writer_state}|xlsx: zip data written with no entry open')
	}
	z.cur_crc = xlsx_crc_update(z.cur_crc, data)
	z.cur_usz += data.len
	if z.cur_method == 8 {
		mut d := z.defl
		d.write(data)!
	} else if data.len > 0 {
		z.put(data)!
		z.cur_csz += data.len
	}
}

// end_entry finishes the open entry's payload and writes its data
// descriptor (the zip64 form when a size reaches 2^32-1).
fn (mut z XlsxZipWriter) end_entry() ! {
	if !z.open {
		return error('${xlsx_err_writer_state}|xlsx: zip entry ended with none open')
	}
	if z.cur_method == 8 {
		mut d := z.defl
		d.finish()!
		z.cur_csz = d.out_total
		z.offset += d.out_total
		z.defl = unsafe { nil }
	}
	z.put(xlsx_zip_descriptor(z.cur_crc, z.cur_csz, z.cur_usz))!
	z.records << XlsxZipRecord{
		name:       z.cur_name
		method:     z.cur_method
		crc:        z.cur_crc
		csz:        z.cur_csz
		usz:        z.cur_usz
		offset:     z.cur_offset
		descriptor: true
	}
	z.open = false
}

// add_entry writes a whole entry whose bytes are in hand: the local header
// carries the real CRC and sizes and no data descriptor follows (the form
// strict readers want for a stored entry, e.g. an ods `mimetype`).
fn (mut z XlsxZipWriter) add_entry(name string, data []u8, deflated bool) ! {
	z.check_new_name(name)!
	method := if deflated { u32(8) } else { u32(0) }
	mut buf := &XlsxBufferSink{}
	if deflated {
		mut d := xlsx_deflater_new(buf)
		d.write(data)!
		d.finish()!
	}
	payload := if deflated { buf.data } else { data }
	if i64(payload.len) >= xlsx_zip_u32_max || i64(data.len) >= xlsx_zip_u32_max {
		return error('${xlsx_err_invalid}|xlsx: zip entry "${name}" is too large to write whole')
	}
	crc := xlsx_crc_update(0, data)
	z.names[name] = true
	offset := z.offset
	z.put(xlsx_zip_local_header(name, method, 0x0800, crc, u32(payload.len), u32(data.len)))!
	z.put(payload)!
	z.records << XlsxZipRecord{
		name:   name
		method: method
		crc:    crc
		csz:    i64(payload.len)
		usz:    i64(data.len)
		offset: offset
	}
}

// xlsx_zip_descriptor builds a data descriptor: signature, CRC-32, then the
// compressed and uncompressed sizes — 8 bytes each (zip64) when either
// reaches 2^32-1, else 4.
fn xlsx_zip_descriptor(crc u32, csz i64, usz i64) []u8 {
	mut b := []u8{cap: 24}
	zip_put_u32(mut b, xlsx_zip_sig_dd)
	zip_put_u32(mut b, crc)
	if csz >= xlsx_zip_u32_max || usz >= xlsx_zip_u32_max {
		zip_put_u64(mut b, u64(csz))
		zip_put_u64(mut b, u64(usz))
	} else {
		zip_put_u32(mut b, u32(csz))
		zip_put_u32(mut b, u32(usz))
	}
	return b
}

// xlsx_zip_cd_record builds one central-directory record; a size or offset
// at or past 2^32-1 rides as the 0xFFFFFFFF sentinel with its value in a
// zip64 extended-information extra field (APPNOTE 4.5.3: uncompressed size,
// compressed size, local-header offset, in that order, only those needed).
fn xlsx_zip_cd_record(r XlsxZipRecord) []u8 {
	big_usz := r.usz >= xlsx_zip_u32_max
	big_csz := r.csz >= xlsx_zip_u32_max
	big_off := r.offset >= xlsx_zip_u32_max
	mut extra := []u8{}
	if big_usz || big_csz || big_off {
		mut fields := []u8{}
		if big_usz {
			zip_put_u64(mut fields, u64(r.usz))
		}
		if big_csz {
			zip_put_u64(mut fields, u64(r.csz))
		}
		if big_off {
			zip_put_u64(mut fields, u64(r.offset))
		}
		zip_put_u16(mut extra, 0x0001)
		zip_put_u16(mut extra, u32(fields.len))
		extra << fields
	}
	version := if extra.len > 0 { u32(45) } else { u32(20) }
	dos_time, dos_date := zip_unix_to_dos(zip_dos_epoch_unix)
	mut b := []u8{cap: 46 + r.name.len + extra.len}
	zip_put_u32(mut b, zip_sig_cdh)
	zip_put_u16(mut b, version) // version made by
	zip_put_u16(mut b, version) // version needed
	zip_put_u16(mut b, if r.descriptor { u32(0x0808) } else { u32(0x0800) })
	zip_put_u16(mut b, r.method)
	zip_put_u16(mut b, dos_time)
	zip_put_u16(mut b, dos_date)
	zip_put_u32(mut b, r.crc)
	zip_put_u32(mut b, if big_csz { u32(0xffff_ffff) } else { u32(r.csz) })
	zip_put_u32(mut b, if big_usz { u32(0xffff_ffff) } else { u32(r.usz) })
	zip_put_u16(mut b, u32(r.name.len))
	zip_put_u16(mut b, u32(extra.len))
	zip_put_u16(mut b, 0) // comment length
	zip_put_u16(mut b, 0) // disk number start
	zip_put_u16(mut b, 0) // internal attributes
	zip_put_u32(mut b, 0) // external attributes
	zip_put_u32(mut b, if big_off { u32(0xffff_ffff) } else { u32(r.offset) })
	b << r.name.bytes()
	b << extra
	return b
}

// finish writes the central directory and the end-of-central-directory
// record (preceded by the zip64 record and locator when the entry count,
// the directory's size or its offset overflow the zip32 fields). The sink
// is not closed.
fn (mut z XlsxZipWriter) finish() ! {
	if z.finished {
		return error('${xlsx_err_writer_state}|xlsx: zip archive finished twice')
	}
	if z.open {
		return error('${xlsx_err_writer_state}|xlsx: zip archive finished while "${z.cur_name}" is open')
	}
	cd_offset := z.offset
	for r in z.records {
		z.put(xlsx_zip_cd_record(r))!
	}
	cd_size := z.offset - cd_offset
	count := i64(z.records.len)
	zip64 := count > 0xffff || cd_size >= xlsx_zip_u32_max || cd_offset >= xlsx_zip_u32_max
	mut t := []u8{cap: 98}
	if zip64 {
		z64_off := z.offset
		zip_put_u32(mut t, zip_sig_z64_eocd)
		zip_put_u64(mut t, u64(44)) // size of the remainder of this record
		zip_put_u16(mut t, 45) // version made by
		zip_put_u16(mut t, 45) // version needed
		zip_put_u32(mut t, 0) // this disk
		zip_put_u32(mut t, 0) // CD start disk
		zip_put_u64(mut t, u64(count))
		zip_put_u64(mut t, u64(count))
		zip_put_u64(mut t, u64(cd_size))
		zip_put_u64(mut t, u64(cd_offset))
		zip_put_u32(mut t, zip_sig_z64_locator)
		zip_put_u32(mut t, 0) // disk holding the EOCD64
		zip_put_u64(mut t, u64(z64_off))
		zip_put_u32(mut t, 1) // total disks
	}
	count_field := if count > 0xffff { u32(0xffff) } else { u32(count) }
	zip_put_u32(mut t, zip_sig_eocd)
	zip_put_u16(mut t, 0) // this disk
	zip_put_u16(mut t, 0) // CD start disk
	zip_put_u16(mut t, count_field)
	zip_put_u16(mut t, count_field)
	zip_put_u32(mut t, if cd_size >= xlsx_zip_u32_max { u32(0xffff_ffff) } else { u32(cd_size) })
	zip_put_u32(mut t, if cd_offset >= xlsx_zip_u32_max {
		u32(0xffff_ffff)
	} else {
		u32(cd_offset)
	})
	zip_put_u16(mut t, 0) // comment length
	z.put(t)!
	z.finished = true
}

// ── the reference codec ─────────────────────────────────────────────────────

// The fork's whole-buffer codec (compress.deflate): the oracle the
// streaming codec is held against in its tests and measurements.
fn xlsx_stream_ref_inflate(data []u8) ![]u8 {
	return deflate.decompress_raw_with_consumed(data)!.decoded
}

fn xlsx_stream_ref_deflate(data []u8) ![]u8 {
	return deflate.compress_raw(data)!
}
