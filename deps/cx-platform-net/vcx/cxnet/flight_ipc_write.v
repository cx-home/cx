module cxnet

import cx
import code
import math

// flight_ipc_write.v — the Arrow IPC stream WRITER the client needs to send
// one batch of statement parameters (cx-private#1096 piece three): a Schema
// message and one RecordBatch, over exactly the type set flight_ipc.v reads
// (RULED: 1096-2 — int8..64 signed, float64, bool, utf8, binary, date32,
// timestamp[ns, UTC]). The flatbuffer is laid out FRONT TO BACK — a root
// uoffset, then each table after its vtable, each child after the table that
// names it — which keeps every uoffset forward, as flatbuffers requires.

// ── a flatbuffer builder, front to back ─────────────────────────────────────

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

// ── Arrow messages ──────────────────────────────────────────────────────────

// arrow_type_table answers a column kind's (Type union tag, Type table).
fn arrow_type_table(kind string) (u8, FbwTable) {
	return match kind {
		'int8' { u8(2), FbwTable{[fbw_sc(0, 4, 8), fbw_sc(1, 1, 1)]} }
		'int16' { u8(2), FbwTable{[fbw_sc(0, 4, 16), fbw_sc(1, 1, 1)]} }
		'int32' { u8(2), FbwTable{[fbw_sc(0, 4, 32), fbw_sc(1, 1, 1)]} }
		'float64' { u8(3), FbwTable{[fbw_sc(0, 2, 2)]} }
		'bool' { u8(6), FbwTable{} }
		'utf8' { u8(5), FbwTable{} }
		'binary' { u8(4), FbwTable{} }
		'date32' { u8(8), FbwTable{[fbw_sc(0, 2, 0)]} }
		'timestamp-ns-utc' { u8(10), FbwTable{[fbw_sc(0, 2, 3), fbw_ref(1, FbwStr{'UTC'})]} }
		else { u8(2), FbwTable{[fbw_sc(0, 4, 64), fbw_sc(1, 1, 1)]} } // int64
	}
}

// arrow_write_schema is one encapsulation-free Schema Message (FlightData's
// data_header).
fn arrow_write_schema(cols []ArrowCol) []u8 {
	mut fields := []FbwTable{}
	for c in cols {
		tt, ty := arrow_type_table(c.kind)
		fields << FbwTable{[fbw_ref(0, FbwStr{c.name}), fbw_sc(1, 1, u64(c.nullable)),
			fbw_sc(2, 1, u64(tt)), fbw_ref(3, ty), fbw_ref(5, FbwTables{})]}
	}
	// Message { version: V5 (4), header_type: Schema, header, bodyLength: 0 }
	return fbw_finish(FbwTable{[fbw_sc(0, 2, 4), fbw_sc(1, 1, 1), fbw_ref(2, FbwTable{[
		fbw_ref(1, FbwTables{fields}),
	]}), fbw_sc(3, 8, 0)]})
}

fn le_bytes(v u64, n int) []u8 {
	mut b := []u8{cap: n}
	for i in 0 .. n {
		b << u8(v >> (8 * u32(i)))
	}
	return b
}

// arrow_kind_of_value infers a column kind for a parameter the server's
// parameter schema did not type.
fn arrow_kind_of_value(v cx.Node) string {
	if v.is_scalar_node() {
		sv := v.scalar_value()
		if sv.is_int() {
			return 'int64'
		}
		if sv.is_float() {
			return 'float64'
		}
		if sv.is_bool() {
			return 'bool'
		}
		t := v.scalar_node().data_type
		if t == .bytes_type {
			return 'binary'
		}
		if t == .date_type {
			return 'date32'
		}
		if t == .datetime_type {
			return 'timestamp-ns-utc'
		}
	}
	return 'utf8'
}

fn arrow_value_bytes_of(v cx.Node) string {
	if v.is_scalar_node() {
		sv := v.scalar_value()
		if sv.is_string() {
			return sv.string_value()
		}
		return cx.scalar_value_str_public(sv)
	}
	return ''
}

// arrow_write_batch is one RecordBatch Message — its metadata (FlightData's
// data_header) and its body (data_body) — holding ONE row: the parameter
// values, each encoded as its column's kind. A null is a validity bit 0.
fn arrow_write_batch(cols []ArrowCol, vals []cx.Node) !([]u8, []u8) {
	mut body := []u8{}
	mut nodes := [][]u8{}
	mut bufs := [][]u8{}
	for ci, c in cols {
		v := if ci < vals.len { vals[ci] } else { cx.mk_null() }
		null := v.is_null()
		mut node := le_bytes(1, 8)
		node << le_bytes(u64(if null { 1 } else { 0 }), 8)
		nodes << node
		mut parts := [][]u8{}
		parts << if null { [u8(0)] } else { []u8{} }
		match c.kind {
			'utf8', 'binary' {
				s := if null { '' } else { arrow_value_bytes_of(v) }
				mut offs := le_bytes(0, 4)
				offs << le_bytes(u64(s.len), 4)
				parts << offs
				parts << s.bytes()
			}
			'bool' {
				b := !null && v.is_scalar_node() && v.scalar_value().is_bool()
					&& v.scalar_value().bool_value()
				parts << [u8(if b { 1 } else { 0 })]
			}
			'float64' {
				f := if null { 0.0 } else if v.scalar_value().is_float() {
					v.scalar_value().float_value()
				} else if v.scalar_value().is_int() {
					f64(v.scalar_value().int_value())
				} else {
					return error('parameter ${ci + 1} is not a number for float64 column `${c.name}`')
				}
				parts << le_bytes(math.f64_bits(f), 8)
			}
			'date32' {
				mut days := i64(0)
				if !null {
					dt := code.decode_datetime(cx.mk_scalar(.datetime_type, cx.sv_string(arrow_value_bytes_of(v) +
						'T00:00:00Z'))) or {
						return error('parameter ${ci + 1} is not a date for date32 column `${c.name}`')
					}
					days = dt.instant_ns() / 86_400_000_000_000
				}
				parts << le_bytes(u64(u32(i32(days))), 4)
			}
			'timestamp-ns-utc' {
				mut ns := i64(0)
				if !null {
					dt := code.decode_datetime(v) or {
						return error('parameter ${ci + 1} is not a datetime for timestamp column `${c.name}`')
					}
					ns = dt.instant_ns()
				}
				parts << le_bytes(u64(ns), 8)
			}
			else {
				iv := if null {
					i64(0)
				} else if v.is_scalar_node() && v.scalar_value().is_int() {
					v.scalar_value().int_value()
				} else {
					return error('parameter ${ci + 1} is not an integer for ${c.kind} column `${c.name}`')
				}
				width := match c.kind {
					'int8' { 1 }
					'int16' { 2 }
					'int32' { 4 }
					else { 8 }
				}
				parts << le_bytes(u64(iv), width)
			}
		}
		for p in parts {
			for body.len % 8 != 0 {
				body << 0
			}
			mut bf := le_bytes(u64(body.len), 8)
			bf << le_bytes(u64(p.len), 8)
			bufs << bf
			body << p
		}
	}
	for body.len % 8 != 0 {
		body << 0
	}
	meta := fbw_finish(FbwTable{[fbw_sc(0, 2, 4), fbw_sc(1, 1, 3), fbw_ref(2, FbwTable{[
		fbw_sc(0, 8, 1),
		fbw_ref(1, FbwStructs{nodes}),
		fbw_ref(2, FbwStructs{bufs}),
	]}), fbw_sc(3, 8, u64(body.len))]})
	return meta, body
}
