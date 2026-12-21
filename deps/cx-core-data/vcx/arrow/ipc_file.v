module arrow

import cx
import os

// ipc_file.v — Arrow IPC files and the columnar layout (cx-core-data#78; design
// spec/02-working/columnar.md §4.4, §4.5). The IPC format is the layout, so:
//
// - map_ipc_file maps a file and answers a shaped record list whose columns read the mapping in
//   place (foreign columns, as import_stream's). The mapping is unmapped once every column made
//   over it is collected (release_collected).
// - write_ipc_file writes a list as an IPC file: a schema, one dictionary batch per dictionary
//   field, one record batch per chunk, the footer.
//
// The types mapped are the layout's flat ones: Int (signed 8–64 bits), FloatingPoint (double),
// Utf8, Bool, and a dictionary of Utf8 with 8-, 16- or 32-bit indices. Any other type, a
// compressed body, a big-endian schema or a dictionary delta is refused by name.

fn C.mmap(addr voidptr, len usize, prot int, flags int, fd int, off i64) voidptr
fn C.munmap(addr voidptr, len usize) int

// ── flatbuffers: a reader over a byte view and a front-to-back builder ──────

struct FbBuf {
	b []u8
}

fn (f FbBuf) need(p int, n int) ! {
	if p < 0 || n < 0 || p + n > f.b.len {
		return error('arrow ipc: a read of ${n} byte(s) at ${p} runs past the buffer (${f.b.len})')
	}
}

fn (f FbBuf) u8_at(p int) !u8 {
	f.need(p, 1)!
	return f.b[p]
}

fn (f FbBuf) u16_at(p int) !u16 {
	f.need(p, 2)!
	return u16(f.b[p]) | u16(f.b[p + 1]) << 8
}

fn (f FbBuf) u32_at(p int) !u32 {
	f.need(p, 4)!
	return u32(f.b[p]) | u32(f.b[p + 1]) << 8 | u32(f.b[p + 2]) << 16 | u32(f.b[p + 3]) << 24
}

fn (f FbBuf) i64_at(p int) !i64 {
	f.need(p, 8)!
	mut v := u64(0)
	for i in 0 .. 8 {
		v |= u64(f.b[p + i]) << (8 * u32(i))
	}
	return i64(v)
}

fn (f FbBuf) root(at int) !int {
	return at + int(f.u32_at(at)!)
}

fn (f FbBuf) slot(t int, slot int) !int {
	so := i32(f.u32_at(t)!)
	vt := t - int(so)
	vtsize := int(f.u16_at(vt)!)
	at := 4 + 2 * slot
	if at + 2 > vtsize {
		return -1
	}
	off := int(f.u16_at(vt + at)!)
	if off == 0 {
		return -1
	}
	return t + off
}

fn (f FbBuf) deref(p int) !int {
	return p + int(f.u32_at(p)!)
}

fn (f FbBuf) str_at(p int) !string {
	n := int(f.u32_at(p)!)
	f.need(p + 4, n)!
	return f.b[p + 4..p + 4 + n].bytestr()
}

fn (f FbBuf) field_u8(t int, slot int, dflt u8) !u8 {
	p := f.slot(t, slot)!
	return if p < 0 { dflt } else { f.u8_at(p)! }
}

fn (f FbBuf) field_i16(t int, slot int, dflt i16) !i16 {
	p := f.slot(t, slot)!
	return if p < 0 { dflt } else { i16(f.u16_at(p)!) }
}

fn (f FbBuf) field_i32(t int, slot int, dflt i32) !i32 {
	p := f.slot(t, slot)!
	return if p < 0 { dflt } else { i32(f.u32_at(p)!) }
}

fn (f FbBuf) field_i64(t int, slot int, dflt i64) !i64 {
	p := f.slot(t, slot)!
	return if p < 0 { dflt } else { f.i64_at(p)! }
}

fn (f FbBuf) field_ref(t int, slot int) !int {
	p := f.slot(t, slot)!
	return if p < 0 { -1 } else { f.deref(p)! }
}

// vec answers a vector field's (element position, count), or (-1, 0) when absent.
fn (f FbBuf) vec(t int, slot int) !(int, int) {
	v := f.field_ref(t, slot)!
	if v < 0 {
		return -1, 0
	}
	return v + 4, int(f.u32_at(v)!)
}

struct FbwField {
	slot  int
	size  int // 1, 2, 4, 8 for a scalar; 0 for a reference
	val   u64
	child FbwObj = FbwNone{}
}

struct FbwNone {}

struct FbwTable {
	fields []FbwField
}

struct FbwStr {
	s string
}

struct FbwTables {
	items []FbwTable
}

struct FbwStructs {
	raw [][]u8
}

type FbwObj = FbwNone | FbwStr | FbwStructs | FbwTable | FbwTables

struct FbWriter {
mut:
	b []u8
}

fn (mut w FbWriter) pad_to(align int) {
	for w.b.len % align != 0 {
		w.b << 0
	}
}

fn (mut w FbWriter) put(v u64, n int) {
	for i in 0 .. n {
		w.b << u8(v >> (8 * u32(i)))
	}
}

fn (mut w FbWriter) patch_u32(at int, v u32) {
	for i in 0 .. 4 {
		w.b[at + i] = u8(v >> (8 * u32(i)))
	}
}

fn (mut w FbWriter) emit(o FbwObj) int {
	match o {
		FbwNone {
			return -1
		}
		FbwStr {
			w.pad_to(4)
			p := w.b.len
			w.put(u64(o.s.len), 4)
			w.b << o.s.bytes()
			w.b << 0
			return p
		}
		FbwStructs {
			for w.b.len % 8 != 4 {
				w.b << 0
			}
			p := w.b.len
			w.put(u64(o.raw.len), 4)
			for r in o.raw {
				w.b << r
			}
			return p
		}
		FbwTables {
			w.pad_to(4)
			p := w.b.len
			w.put(u64(o.items.len), 4)
			mut slots := []int{}
			for _ in o.items {
				slots << w.b.len
				w.put(0, 4)
			}
			for i, t in o.items {
				tp := w.emit(FbwObj(t))
				w.patch_u32(slots[i], u32(tp - slots[i]))
			}
			return p
		}
		FbwTable {
			mut maxslot := -1
			for f in o.fields {
				if f.slot > maxslot {
					maxslot = f.slot
				}
			}
			mut layout := []int{len: maxslot + 1}
			mut off := 4
			mut sorted := o.fields.clone()
			sorted.sort(a.slot < b.slot)
			for f in sorted {
				sz := if f.size == 0 { 4 } else { f.size }
				for off % sz != 0 {
					off++
				}
				layout[f.slot] = off
				off += sz
			}
			for off % 4 != 0 {
				off++
			}
			w.pad_to(2)
			vt := w.b.len
			w.put(u64(4 + 2 * (maxslot + 1)), 2)
			w.put(u64(off), 2)
			for s in 0 .. maxslot + 1 {
				w.put(u64(layout[s]), 2)
			}
			w.pad_to(8)
			t := w.b.len
			w.b << []u8{len: off}
			w.patch_u32(t, u32(t - vt))
			mut refs := []FbwField{}
			for f in sorted {
				p := t + layout[f.slot]
				if f.size == 0 {
					refs << f
					continue
				}
				for i in 0 .. f.size {
					w.b[p + i] = u8(f.val >> (8 * u32(i)))
				}
			}
			for f in refs {
				p := t + layout[f.slot]
				cp := w.emit(f.child)
				w.patch_u32(p, u32(cp - p))
			}
			return t
		}
	}
}

fn fbw_finish(root FbwTable) []u8 {
	mut w := FbWriter{
		b: []u8{len: 8}
	}
	t := w.emit(FbwObj(root))
	w.patch_u32(0, u32(t))
	return w.b
}

fn fbw_sc(slot int, size int, v u64) FbwField {
	return FbwField{
		slot: slot
		size: size
		val:  v
	}
}

fn fbw_ref(slot int, o FbwObj) FbwField {
	return FbwField{
		slot:  slot
		child: o
	}
}

fn le(v u64, n int) []u8 {
	mut b := []u8{cap: n}
	for i in 0 .. n {
		b << u8(v >> (8 * u32(i)))
	}
	return b
}

// ── Arrow's schema tags ──────────────────────────────────────────────────────

const ipc_type_int = u8(2)
const ipc_type_float = u8(3)
const ipc_type_utf8 = u8(5)
const ipc_type_bool = u8(6)
const ipc_hdr_schema = u8(1)
const ipc_hdr_dictionary = u8(2)
const ipc_hdr_batch = u8(3)
const ipc_magic = 'ARROW1'

// IpcField is one field as the file's schema declares it.
struct IpcField {
	name    string
	typ     u8
	bits    int  // Int: bit width
	signed  bool // Int
	dict    bool
	dict_id i64
	ibits   int // a dictionary's index bit width
}

fn ipc_type_name(t u8) string {
	names := ['NONE', 'Null', 'Int', 'FloatingPoint', 'Binary', 'Utf8', 'Bool', 'Decimal', 'Date',
		'Time', 'Timestamp', 'Interval', 'List', 'Struct', 'Union', 'FixedSizeBinary',
		'FixedSizeList', 'Map', 'Duration', 'LargeBinary', 'LargeUtf8', 'LargeList', 'RunEndEncoded',
		'BinaryView', 'Utf8View', 'ListView', 'LargeListView']
	return if int(t) < names.len { names[t] } else { 'type ${t}' }
}

fn ipc_read_fields(f FbBuf, schema int) ![]IpcField {
	if f.field_i16(schema, 0, 0)! != 0 {
		return error('arrow ipc: a big-endian schema is not mapped')
	}
	at, n := f.vec(schema, 1)!
	mut out := []IpcField{cap: n}
	for i in 0 .. n {
		ft := f.deref(at + 4 * i)!
		np := f.field_ref(ft, 0)!
		name := if np < 0 { 'f${i}' } else { f.str_at(np)! }
		typ := f.field_u8(ft, 2, 0)!
		tt := f.field_ref(ft, 3)!
		mut bits := 0
		mut signed := false
		match typ {
			ipc_type_int {
				bits = int(f.field_i32(tt, 0, 0)!)
				signed = f.field_u8(tt, 1, 0)! != 0
			}
			ipc_type_float {
				if f.field_i16(tt, 0, 0)! != 2 {
					return error('arrow ipc: field `${name}`: only double floats are mapped')
				}
			}
			ipc_type_utf8, ipc_type_bool {}
			else {
				return error('arrow ipc: field `${name}` is ${ipc_type_name(typ)}, which is not mapped')
			}
		}

		_, nch := f.vec(ft, 5)!
		if nch > 0 {
			return error('arrow ipc: field `${name}` has children; nested fields are not mapped')
		}
		de := f.field_ref(ft, 4)!
		mut dict := false
		mut id := i64(0)
		mut ibits := 0
		if de >= 0 {
			if typ != ipc_type_utf8 {
				return error('arrow ipc: field `${name}`: only a dictionary of Utf8 is mapped')
			}
			dict = true
			id = f.field_i64(de, 0, 0)!
			it := f.field_ref(de, 1)!
			ibits = if it < 0 { 32 } else { int(f.field_i32(it, 0, 32)!) }
			if ibits !in [8, 16, 32] {
				return error('arrow ipc: field `${name}`: dictionary indices of ${ibits} bits are not mapped')
			}
		} else if typ == ipc_type_int && (!signed || bits !in [8, 16, 32, 64]) {
			return error('arrow ipc: field `${name}`: only signed 8–64-bit Int is mapped')
		}
		out << IpcField{
			name:    name
			typ:     typ
			bits:    bits
			signed:  signed
			dict:    dict
			dict_id: id
			ibits:   ibits
		}
	}
	return out
}

// IpcBatch is one record batch's nodes and buffers, the buffers' offsets made absolute.
struct IpcBatch {
	rows  i64
	nodes [][]i64 // [length, null_count]
	bufs  [][]i64 // [offset, length]
}

fn ipc_read_batch(f FbBuf, rb int, body i64) !IpcBatch {
	if f.field_ref(rb, 3)! >= 0 {
		return error('arrow ipc: a compressed record batch is not mapped')
	}
	rows := f.field_i64(rb, 0, 0)!
	na, nn := f.vec(rb, 1)!
	mut nodes := [][]i64{cap: nn}
	for i in 0 .. nn {
		nodes << [f.i64_at(na + 16 * i)!, f.i64_at(na + 16 * i + 8)!]
	}
	ba, bn := f.vec(rb, 2)!
	mut bufs := [][]i64{cap: bn}
	for i in 0 .. bn {
		bufs << [body + f.i64_at(ba + 16 * i)!, f.i64_at(ba + 16 * i + 8)!]
	}
	return IpcBatch{
		rows:  rows
		nodes: nodes
		bufs:  bufs
	}
}

// ipc_message answers a block's message: (header type, header table, body start), over `f`.
fn ipc_message(f FbBuf, off i64, meta_len int) !(u8, int, i64) {
	mut p := int(off)
	mut n := int(f.u32_at(p)!)
	if n == -1 || u32(n) == 0xFFFFFFFF {
		p += 4
		n = int(f.u32_at(p)!)
	}
	msg := f.root(p + 4)!
	ht := f.field_u8(msg, 1, 0)!
	h := f.field_ref(msg, 2)!
	return ht, h, off + i64(meta_len)
}

// map_ipc_file maps the Arrow IPC file at `path` (see the file comment).
pub fn map_ipc_file(path string) !&cx.ShapedRecordList {
	zc_init()
	release_collected()
	size := os.file_size(path)
	if size < 18 {
		return error('arrow ipc: `${path}` is too short to be an Arrow file')
	}
	mut fh := os.open(path)!
	base := C.mmap(unsafe { nil }, usize(size), 1, 2, fh.fd, 0) // PROT_READ, MAP_PRIVATE
	fh.close()
	if base == unsafe { nil } || i64(base) == -1 {
		return error('arrow ipc: `${path}` could not be mapped')
	}
	return ipc_map_view(base, i64(size), '`${path}`') or {
		C.munmap(base, usize(size))
		return err
	}
}

// ipc_map_view answers the shaped record list of the Arrow IPC file at `base[0..size]`, a mapping
// it owns from here: unmapped once every column made over it is collected (release_collected). On
// a refusal the caller unmaps it. `what` names the file in a refusal.
fn ipc_map_view(base voidptr, size i64, what string) !&cx.ShapedRecordList {
	view := unsafe { (&u8(base)).vbytes(int(size)) }
	f := FbBuf{
		b: view
	}
	if size < 18 || view[0..6].bytestr() != ipc_magic || view[int(size) - 6..].bytestr() != ipc_magic {
		return error('arrow ipc: ${what} does not open and close with ARROW1')
	}
	flen := int(f.u32_at(int(size) - 10)!)
	fstart := int(size) - 10 - flen
	footer := f.root(fstart)!
	schema := f.field_ref(footer, 1)!
	if schema < 0 {
		return error('arrow ipc: the footer names no schema')
	}
	fields := ipc_read_fields(f, schema)!
	names := fields.map(it.name)
	// the dictionaries, by id
	mut dicts := map[i64]&cx.Column{}
	mut colsets := []usize{}
	mut colmarks := []usize{}
	da, dn := f.vec(footer, 2)!
	for i in 0 .. dn {
		boff := f.i64_at(da + 24 * i)!
		mlen := int(f.u32_at(da + 24 * i + 8)!)
		ht, h, body := ipc_message(f, boff, mlen)!
		if ht != ipc_hdr_dictionary {
			return error('arrow ipc: a dictionary block that is not a dictionary batch')
		}
		if f.field_u8(h, 2, 0)! != 0 {
			return error('arrow ipc: a dictionary delta is not mapped')
		}
		id := f.field_i64(h, 0, 0)!
		rb := f.field_ref(h, 1)!
		b := ipc_read_batch(f, rb, body)!
		if b.bufs.len < 3 || b.nodes.len < 1 {
			return error('arrow ipc: dictionary ${id} is not one Utf8 column')
		}
		n := int(b.rows)
		dc := cx.column_over(cx.ColumnOver{
			kind:   .utf8
			stype:  .string_type
			rows:   n
			data:   unsafe { &u8(base) + b.bufs[1][0] }
			data_n: (n + 1) * 4
			bytes:  unsafe { &u8(base) + b.bufs[2][0] }
			nbytes: int(b.bufs[2][1])
		})
		dicts[id] = dc
		colsets << ~usize(voidptr(dc))
		colmarks << ~cx.column_over_mark_at(usize(voidptr(dc)))
	}
	mut chunks := []&cx.Chunk{}
	ra, rn := f.vec(footer, 3)!
	for i in 0 .. rn {
		boff := f.i64_at(ra + 24 * i)!
		mlen := int(f.u32_at(ra + 24 * i + 8)!)
		ht, h, body := ipc_message(f, boff, mlen)!
		if ht != ipc_hdr_batch {
			return error('arrow ipc: a record batch block that is not a record batch')
		}
		b := ipc_read_batch(f, h, body)!
		if b.nodes.len != fields.len {
			return error('arrow ipc: a record batch of ${b.nodes.len} fields, not ${fields.len}')
		}
		mut s := i64(0)
		for s < b.rows {
			n := int(if b.rows - s > cx.chunk_rows_max { i64(cx.chunk_rows_max) } else { b.rows - s })
			mut cols := []&cx.Column{cap: fields.len}
			mut bi := 0
			for j, fd in fields {
				nulls := b.nodes[j][1]
				vbuf := b.bufs[bi]
				mut valid := unsafe { nil }
				if nulls != 0 && vbuf[1] != 0 {
					valid = unsafe { voidptr(&u8(base) + vbuf[0] + s / 8) }
				}
				mut nn := 0
				if valid != unsafe { nil } {
					for r in 0 .. n {
						if unsafe { (&u8(valid))[r / 8] } & u8(1 << (r % 8)) == 0 {
							nn++
						}
					}
				}
				c := if fd.dict {
					w := fd.ibits / 8
					dc := dicts[fd.dict_id] or {
						return error('arrow ipc: field `${fd.name}` names dictionary ${fd.dict_id}, which the file does not hold')
					}
					bi += 2
					cx.column_over(cx.ColumnOver{
						kind:   .dict
						stype:  .string_type
						width:  w
						rows:   n
						data:   unsafe { &u8(base) + b.bufs[bi - 1][0] + s * w }
						data_n: n * w
						valid:  valid
						nulls:  nn
						dict:   dc
					})
				} else {
					match fd.typ {
						ipc_type_int {
							w := fd.bits / 8
							bi += 2
							cx.column_over(cx.ColumnOver{
								kind:   .integer
								stype:  .int_type
								width:  w
								rows:   n
								data:   unsafe { &u8(base) + b.bufs[bi - 1][0] + s * w }
								data_n: n * w
								valid:  valid
								nulls:  nn
							})
						}
						ipc_type_float {
							bi += 2
							cx.column_over(cx.ColumnOver{
								kind:   .float64
								stype:  .float_type
								rows:   n
								data:   unsafe { &u8(base) + b.bufs[bi - 1][0] + s * 8 }
								data_n: n * 8
								valid:  valid
								nulls:  nn
							})
						}
						ipc_type_bool {
							bi += 2
							cx.column_over(cx.ColumnOver{
								kind:   .boolean
								stype:  .bool_type
								rows:   n
								data:   unsafe { &u8(base) + b.bufs[bi - 1][0] + s / 8 }
								data_n: (n + 7) / 8
								valid:  valid
								nulls:  nn
							})
						}
						else {
							// Utf8
							bi += 3
							offs := unsafe { &u8(base) + b.bufs[bi - 2][0] + s * 4 }
							cx.column_over(cx.ColumnOver{
								kind:   .utf8
								stype:  .string_type
								rows:   n
								data:   offs
								data_n: (n + 1) * 4
								bytes:  unsafe { &u8(base) + b.bufs[bi - 1][0] }
								nbytes: int(b.bufs[bi - 1][1])
								valid:  valid
								nulls:  nn
							})
						}
					}
				}
				cols << c
				colsets << ~usize(voidptr(c))
				colmarks << ~cx.column_over_mark_at(usize(voidptr(c)))
			}
			ch := cx.chunk_over(names, cols, n) or {
				return error('arrow ipc: the field names make no record shape')
			}
			chunks << ch
			s += n
		}
	}
	g_zc_mu.@lock()
	g_zc_imports << ZcImport{
		seq:     g_zc_next
		cols:    colsets
		marks:   colmarks
		map_at:  base
		map_len: usize(size)
	}
	g_zc_next++
	g_zc_mu.unlock()
	return cx.list_of_chunks(chunks)
}

// ── writing ──────────────────────────────────────────────────────────────────

// ipc_body appends `p[0..n]` to the body, padded to 8 bytes, and answers its Buffer struct.
fn ipc_body(mut body []u8, p voidptr, n int) []u8 {
	off := body.len
	if n > 0 {
		unsafe { body.push_many(&u8(p), n) }
	}
	for body.len % 8 != 0 {
		body << 0
	}
	mut r := le(u64(off), 8)
	r << le(u64(n), 8)
	return r
}

fn ipc_encapsulate(meta []u8) []u8 {
	mut m := meta.clone()
	for (m.len + 8) % 8 != 0 {
		m << 0
	}
	mut out := le(0xFFFFFFFF, 4)
	out << le(u64(m.len), 4)
	out << m
	return out
}

fn ipc_block(off i64, meta int, body int) []u8 {
	mut b := le(u64(off), 8)
	b << le(u64(meta), 4)
	b << le(0, 4)
	b << le(u64(body), 8)
	return b
}

// write_ipc_file writes `l` as an Arrow IPC file at `path` and answers its size.
pub fn write_ipc_file(l &cx.ShapedRecordList, path string) !int {
	out := ipc_file_bytes(l)!
	os.write_file_array(path, out)!
	return out.len
}

// ipc_file_bytes answers the Arrow IPC file write_ipc_file writes for `l`.
pub fn ipc_file_bytes(l &cx.ShapedRecordList) ![]u8 {
	fields := zc_fields(l)!
	// a dictionary field: the chunks' dictionaries must be prefixes of the last (the list's
	// dictionary as it grew); any other dictionary field is written as Utf8
	mut dict_of := []&cx.Column{len: fields.len, init: unsafe { nil }}
	for j, fd in fields {
		if fd.kind != .dict {
			continue
		}
		mut big := unsafe { &cx.Column(nil) }
		for ch in l.chunks {
			c := ch.col(j)
			if c.kind() == .dict {
				d := c.dictionary() or { continue }
				if isnil(big) || d.len() > big.len() {
					big = d
				}
			}
		}
		mut prefix := !isnil(big)
		for ch in l.chunks {
			c := ch.col(j)
			if c.kind() != .dict {
				prefix = false
				break
			}
			d := c.dictionary() or {
				prefix = false
				break
			}
			for x in 0 .. d.len() {
				if d.text_at(x) != big.text_at(x) {
					prefix = false
					break
				}
			}
			if !prefix {
				break
			}
		}
		if prefix {
			dict_of[j] = big
		}
	}
	mut sfields := []FbwTable{}
	for j, fd in fields {
		mut tt := ipc_type_utf8
		mut ty := FbwTable{}
		match fd.kind {
			.integer {
				tt = ipc_type_int
				ty = FbwTable{[fbw_sc(0, 4, u64(fd.width * 8)),
					fbw_sc(1, 1, 1)]}
			}
			.float64 {
				tt = ipc_type_float
				ty = FbwTable{[fbw_sc(0, 2, 2)]}
			}
			.boolean {
				tt = ipc_type_bool
			}
			.utf8, .dict {}
			else {
				return error('arrow ipc: field `${fd.name}` (${fd.kind}) is not written')
			}
		}

		mut fl := [fbw_ref(0, FbwStr{fd.name}), fbw_sc(1, 1, 1),
			fbw_sc(2, 1, u64(tt)), fbw_ref(3, ty), fbw_ref(5, FbwTables{})]
		if !isnil(dict_of[j]) {
			fl << fbw_ref(4, FbwTable{[fbw_sc(0, 8, u64(j)),
				fbw_ref(1, FbwTable{[fbw_sc(0, 4, u64(fd.width * 8)),
					fbw_sc(1, 1, 0)]})]})
		}
		sfields << FbwTable{fl}
	}
	schema_tbl := FbwTable{[fbw_ref(1, FbwTables{sfields})]}
	mut out := ipc_magic.bytes()
	out << [u8(0), 0]
	out << ipc_encapsulate(fbw_finish(FbwTable{[fbw_sc(0, 2, 4),
		fbw_sc(1, 1, u64(ipc_hdr_schema)), fbw_ref(2, schema_tbl),
		fbw_sc(3, 8, 0)]}))
	mut dblocks := [][]u8{}
	for j, d in dict_of {
		if isnil(d) {
			continue
		}
		mut body := []u8{}
		mut bufs := [][]u8{}
		bufs << ipc_body(mut body, unsafe { nil }, 0)
		bufs << ipc_body(mut body, d.values_ptr(), (d.len() + 1) * 4)
		bufs << ipc_body(mut body, d.bytes_ptr(), d.bytes_len())
		mut node := le(u64(d.len()), 8)
		node << le(0, 8)
		rb := FbwTable{[fbw_sc(0, 8, u64(d.len())), fbw_ref(1, FbwStructs{[node]}),
			fbw_ref(2, FbwStructs{bufs})]}
		meta := ipc_encapsulate(fbw_finish(FbwTable{[fbw_sc(0, 2, 4),
			fbw_sc(1, 1, u64(ipc_hdr_dictionary)),
			fbw_ref(2, FbwTable{[
				fbw_sc(0, 8, u64(j)),
				fbw_ref(1, rb),
			]}),
			fbw_sc(3, 8, u64(body.len))]}))
		for out.len % 8 != 0 {
			out << 0
		}
		dblocks << ipc_block(out.len, meta.len, body.len)
		out << meta
		out << body
	}
	mut rblocks := [][]u8{}
	for ch in l.chunks {
		if ch.rows == 0 {
			continue
		}
		mut body := []u8{}
		mut bufs := [][]u8{}
		mut nodes := [][]u8{}
		mut st := ZcExport{}
		mut h := ZcHold{}
		for j, fd in fields {
			c := ch.col(j)
			n := c.len()
			mut node := le(u64(n), 8)
			node << le(u64(c.null_count() + c.absent_count()), 8)
			nodes << node
			vp := c.valid_ptr()
			bufs << ipc_body(mut body, vp, if vp == unsafe { nil } { 0 } else { (n + 7) / 8 })
			if c.kind() == .null_col {
				return error('arrow ipc: field `${fd.name}` has an all-null chunk, which is not written')
			}
			match fd.kind {
				.integer {
					bufs << ipc_body(mut body, zc_widen(c, fd.width, true, mut h, mut st),
						n * fd.width)
				}
				.float64 {
					bufs << ipc_body(mut body, c.values_ptr(), n * 8)
				}
				.boolean {
					bufs << ipc_body(mut body, c.values_ptr(), (n + 7) / 8)
				}
				.utf8 {
					bufs << ipc_body(mut body, c.values_ptr(), (n + 1) * 4)
					bufs << ipc_body(mut body, c.bytes_ptr(), c.bytes_len())
				}
				.dict {
					if !isnil(dict_of[j]) {
						bufs << ipc_body(mut body, zc_widen(c, fd.width, false, mut h, mut st),
							n * fd.width)
					} else {
						// the dictionary's strings, written out as Utf8
						d := c.dictionary() or {
							return error('a dictionary column without its dictionary')
						}
						mut offs := []u8{cap: (n + 1) * 4}
						mut bytes := []u8{}
						offs << le(0, 4)
						for i in 0 .. n {
							t := d.text_at(c.dict_index(i))
							bytes << t.bytes()
							offs << le(u64(bytes.len), 4)
						}
						bufs << ipc_body(mut body, offs.data, offs.len)
						bufs << ipc_body(mut body, bytes.data, bytes.len)
					}
				}
				else {}
			}
		}
		for p in h.allocs {
			unsafe { C.free(p) }
		}
		rb := FbwTable{[fbw_sc(0, 8, u64(ch.rows)), fbw_ref(1, FbwStructs{nodes}),
			fbw_ref(2, FbwStructs{bufs})]}
		meta := ipc_encapsulate(fbw_finish(FbwTable{[fbw_sc(0, 2, 4),
			fbw_sc(1, 1, u64(ipc_hdr_batch)), fbw_ref(2, rb),
			fbw_sc(3, 8, u64(body.len))]}))
		for out.len % 8 != 0 {
			out << 0
		}
		rblocks << ipc_block(out.len, meta.len, body.len)
		out << meta
		out << body
	}
	footer := fbw_finish(FbwTable{[fbw_sc(0, 2, 4), fbw_ref(1, schema_tbl),
		fbw_ref(2, FbwStructs{dblocks}), fbw_ref(3, FbwStructs{rblocks})]})
	for out.len % 8 != 0 {
		out << 0
	}
	out << footer
	out << le(u64(footer.len), 4)
	out << ipc_magic.bytes()
	return out
}
