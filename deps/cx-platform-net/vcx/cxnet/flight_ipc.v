module cxnet

import cx
import code
import math

// flight_ipc.v — the Arrow IPC STREAM reader a Flight payload needs
// (cx-private#1096; RULED: 1096-2). Flight carries a headerless stream of IPC
// messages: each FlightData's `data_header` is one flatbuffer-encoded
// `Message` (Schema, RecordBatch, …) and its `data_body` the message body.
// The in-tree IPC reader (cx-core-data's libcx_arrow shim) reads the FILE
// format, behind an optional dlopen; this one is V, in the DEFAULT build.
//
// SCOPE, exactly as 1096-2 bounds it:
//   - the flatbuffer decoder covers Arrow's Message / Schema / Field /
//     RecordBatch metadata only — a hand-rolled reader for that fixed subset,
//     never a flatbuffers runtime;
//   - the column types are exactly the set cx-core-data's arrow.v maps onto
//     CXCol: int8/16/32/64 (signed), float64, bool, utf8, binary, date32
//     (days) and timestamp[ns, UTC]. Any other Arrow type — unsigned, float32,
//     decimal, date64, a timestamp of another unit or zone, a nested or
//     dictionary-encoded column, a compressed body, a big-endian schema —
//     refuses with a named CXER1120, never a partial table.
//
// A batch lands as CX rows the way `$sql-query`'s do (db_access.md §6):
// `[row [<column> value] …]`, columns in schema order — but TYPED, because an
// Arrow column carries its type: int / float / bool / string / bytes / date /
// datetime scalars. A null is the column element with no value, `[<column>]`.

// ── the flatbuffer subset ───────────────────────────────────────────────────

struct FbBuf {
	b []u8
}

fn (f FbBuf) need(p int, n int) ! {
	if p < 0 || n < 0 || p + n > f.b.len {
		return error('flatbuffer read of ${n} byte(s) at ${p} runs past the buffer (${f.b.len})')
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

// root is the root table's position: the buffer's first uoffset.
fn (f FbBuf) root() !int {
	return int(f.u32_at(0)!)
}

// slot is the absolute position of field `slot` of the table at `t`, or -1
// when the vtable does not carry it (the field takes its default).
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

// deref follows the uoffset stored at `p` to the table, vector or string it
// names.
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

// field_ref is the target position of an offset field, -1 when absent.
fn (f FbBuf) field_ref(t int, slot int) !int {
	p := f.slot(t, slot)!
	return if p < 0 { -1 } else { f.deref(p)! }
}

// ── Arrow Message / Schema / RecordBatch ────────────────────────────────────

// MessageHeader union tags (Message.fbs).
const arrow_hdr_schema = u8(1)
const arrow_hdr_dictionary_batch = u8(2)
const arrow_hdr_record_batch = u8(3)

// Type union tags (Schema.fbs) the reader names in a refusal.
const arrow_type_names = ['NONE', 'Null', 'Int', 'FloatingPoint', 'Binary', 'Utf8', 'Bool',
	'Decimal', 'Date', 'Time', 'Timestamp', 'Interval', 'List', 'Struct', 'Union',
	'FixedSizeBinary', 'FixedSizeList', 'Map', 'Duration', 'LargeBinary', 'LargeUtf8',
	'LargeList', 'RunEndEncoded', 'BinaryView', 'Utf8View', 'ListView', 'LargeListView']

// ArrowCol is one schema field, resolved to a kind of the mapped set.
struct ArrowCol {
	name     string
	nullable bool
	kind     string // int8 int16 int32 int64 float64 bool utf8 binary date32 timestamp-ns-utc
}

struct ArrowMessage {
	fb       FbBuf
	hdr_type u8
	hdr      int // the header table's position in fb
	body_len i64
}

fn arrow_type_name(tag u8) string {
	return if int(tag) < arrow_type_names.len { arrow_type_names[int(tag)] } else { 'type-${tag}' }
}

fn arrow_parse_message(header []u8) !ArrowMessage {
	f := FbBuf{
		b: header
	}
	t := f.root()!
	ht := f.field_u8(t, 1, 0)!
	h := f.field_ref(t, 2)!
	if h < 0 {
		return error('an IPC message with no header')
	}
	return ArrowMessage{
		fb:       f
		hdr_type: ht
		hdr:      h
		body_len: f.field_i64(t, 3, 0)!
	}
}

// arrow_col_of resolves one Field table to a column of the mapped set, or
// refuses naming the column and its Arrow type.
fn arrow_col_of(f FbBuf, ft int) !ArrowCol {
	np := f.field_ref(ft, 0)!
	name := if np < 0 { '' } else { f.str_at(np)! }
	nullable := f.field_u8(ft, 1, 0)! != 0
	tt := f.field_u8(ft, 2, 0)!
	ty := f.field_ref(ft, 3)!
	if f.field_ref(ft, 4)! >= 0 {
		return error('column `${name}` is dictionary-encoded — not in the type set arrow.v maps (RULED: 1096-2)')
	}
	kind := match tt {
		2 { // Int
			bw := if ty < 0 { i32(0) } else { f.field_i32(ty, 0, 0)! }
			signed := if ty < 0 { false } else { f.field_u8(ty, 1, 0)! != 0 }
			if !signed || bw !in [i32(8), 16, 32, 64] {
				return error('column `${name}` is ${if signed { '' } else { 'un' }}signed int${bw} — not in the type set arrow.v maps (int8/16/32/64 signed; RULED: 1096-2)')
			}
			'int${bw}'
		}
		3 { // FloatingPoint
			prec := if ty < 0 { i16(0) } else { f.field_i16(ty, 0, 0)! }
			if prec != 2 {
				return error('column `${name}` is a ${if prec == 1 { 'float32' } else { 'float16' }} — not in the type set arrow.v maps (float64; RULED: 1096-2)')
			}
			'float64'
		}
		4 {
			'binary'
		}
		5 {
			'utf8'
		}
		6 {
			'bool'
		}
		8 { // Date
			unit := if ty < 0 { i16(1) } else { f.field_i16(ty, 0, 1)! }
			if unit != 0 {
				return error('column `${name}` is date64 (milliseconds) — not in the type set arrow.v maps (date32; RULED: 1096-2)')
			}
			'date32'
		}
		10 { // Timestamp
			unit := if ty < 0 { i16(0) } else { f.field_i16(ty, 0, 0)! }
			tzp := if ty < 0 { -1 } else { f.field_ref(ty, 1)! }
			tz := if tzp < 0 { '' } else { f.str_at(tzp)! }
			if unit != 3 || tz != 'UTC' {
				units := ['s', 'ms', 'us', 'ns']
				u := if int(unit) >= 0 && int(unit) < units.len { units[int(unit)] } else { '?' }
				return error('column `${name}` is timestamp[${u}, ${if tz == '' { 'no zone' } else { tz }}] — not in the type set arrow.v maps (timestamp[ns, UTC]; RULED: 1096-2)')
			}
			'timestamp-ns-utc'
		}
		else {
			return error('column `${name}` is Arrow ${arrow_type_name(tt)} — not in the type set arrow.v maps (RULED: 1096-2)')
		}
	}
	cp := f.field_ref(ft, 5)!
	if cp >= 0 && int(f.u32_at(cp)!) > 0 {
		return error('column `${name}` carries child fields — a nested column is not in the type set arrow.v maps (RULED: 1096-2)')
	}
	return ArrowCol{
		name:     name
		nullable: nullable
		kind:     kind
	}
}

fn arrow_schema_cols(m ArrowMessage) ![]ArrowCol {
	if m.hdr_type != arrow_hdr_schema {
		return error('expected a Schema message, got header type ${m.hdr_type}')
	}
	f := m.fb
	if f.field_i16(m.hdr, 0, 0)! != 0 {
		return error('a big-endian schema — the reader takes little-endian IPC only')
	}
	vp := f.field_ref(m.hdr, 1)!
	if vp < 0 {
		return []ArrowCol{}
	}
	n := int(f.u32_at(vp)!)
	mut cols := []ArrowCol{cap: n}
	for i in 0 .. n {
		cols << arrow_col_of(f, f.deref(vp + 4 + 4 * i)!)!
	}
	return cols
}

// arrow_schema_of_ipc reads FlightInfo.schema: an ENCAPSULATED message — an
// optional 0xFFFFFFFF continuation token, an int32 metadata length, then the
// flatbuffer Message whose header is the Schema.
fn arrow_schema_of_ipc(enc []u8) ![]ArrowCol {
	if enc.len == 0 {
		return []ArrowCol{}
	}
	mut p := 0
	f := FbBuf{
		b: enc
	}
	if f.u32_at(0)! == 0xffffffff {
		p = 4
	}
	n := int(i32(f.u32_at(p)!))
	f.need(p + 4, n)!
	return arrow_schema_cols(arrow_parse_message(enc[p + 4..p + 4 + n])!)!
}

struct ArrowBuf {
	off i64
	len i64
}

struct ArrowNode {
	length     i64
	null_count i64
}

// arrow_batch_rows decodes one RecordBatch message against its schema into
// row elements.
fn arrow_batch_rows(cols []ArrowCol, m ArrowMessage, body []u8) ![]cx.Node {
	if m.hdr_type == arrow_hdr_dictionary_batch {
		return error('a DictionaryBatch — dictionary-encoded columns are not in the type set arrow.v maps (RULED: 1096-2)')
	}
	if m.hdr_type != arrow_hdr_record_batch {
		return error('expected a RecordBatch message, got header type ${m.hdr_type}')
	}
	f := m.fb
	t := m.hdr
	if f.field_ref(t, 3)! >= 0 {
		return error('a compressed RecordBatch body — the reader takes uncompressed IPC only (RULED: 1096-2)')
	}
	length := f.field_i64(t, 0, 0)!
	np := f.field_ref(t, 1)!
	bp := f.field_ref(t, 2)!
	mut nodes := []ArrowNode{}
	if np >= 0 {
		for i in 0 .. int(f.u32_at(np)!) {
			q := np + 4 + 16 * i
			nodes << ArrowNode{
				length:     f.i64_at(q)!
				null_count: f.i64_at(q + 8)!
			}
		}
	}
	mut bufs := []ArrowBuf{}
	if bp >= 0 {
		for i in 0 .. int(f.u32_at(bp)!) {
			q := bp + 4 + 16 * i
			bufs << ArrowBuf{
				off: f.i64_at(q)!
				len: f.i64_at(q + 8)!
			}
		}
	}
	if nodes.len != cols.len {
		return error('the batch carries ${nodes.len} field node(s) for a schema of ${cols.len} column(s)')
	}
	if length < 0 || length > 2147483648 {
		return error('a batch length of ${length} rows')
	}
	n := int(length)
	mut values := [][]cx.Node{len: cols.len}
	mut bi := 0
	for ci, c in cols {
		nb := if c.kind in ['utf8', 'binary'] { 3 } else { 2 }
		if bi + nb > bufs.len {
			return error('column `${c.name}` needs ${nb} buffer(s); the batch has ${bufs.len - bi} left')
		}
		mut slices := [][]u8{}
		for k in 0 .. nb {
			b := bufs[bi + k]
			if b.off < 0 || b.len < 0 || b.off + b.len > i64(body.len) {
				return error('column `${c.name}` buffer ${k} [${b.off}, +${b.len}) runs past the body (${body.len})')
			}
			slices << body[int(b.off)..int(b.off + b.len)]
		}
		bi += nb
		if nodes[ci].length != length {
			return error('column `${c.name}` has ${nodes[ci].length} row(s) in a batch of ${length}')
		}
		values[ci] = arrow_column_values(c, n, nodes[ci].null_count, slices)!
	}
	mut rows := []cx.Node{cap: n}
	for r in 0 .. n {
		mut items := []cx.Node{cap: cols.len}
		for ci, c in cols {
			v := values[ci][r]
			items << cx.mk_element(cx.Element{
				name:  c.name
				items: if v.is_null() { []cx.Node{} } else { [v] }
			})
		}
		rows << cx.mk_element(cx.Element{
			name:  'row'
			items: items
		})
	}
	return rows
}

fn arrow_valid(validity []u8, null_count i64, i int) bool {
	if null_count == 0 || validity.len == 0 {
		return true
	}
	return validity[i >> 3] & (u8(1) << u8(i & 7)) != 0
}

fn arrow_le(b []u8, p int, n int) !u64 {
	if p < 0 || p + n > b.len {
		return error('a value read of ${n} byte(s) at ${p} runs past its buffer (${b.len})')
	}
	mut v := u64(0)
	for i in 0 .. n {
		v |= u64(b[p + i]) << (8 * u32(i))
	}
	return v
}

fn arrow_date_string(days i64) string {
	dt := code.dt_from_instant(days * 86_400_000_000_000, 0)
	y := '${dt.year}'
	ys := if dt.year >= 0 && y.len < 4 { '0'.repeat(4 - y.len) + y } else { y }
	return '${ys}-${dt.month:02}-${dt.day:02}'
}

fn arrow_column_values(c ArrowCol, n int, null_count i64, s [][]u8) ![]cx.Node {
	validity := s[0]
	if null_count > 0 && validity.len < (n + 7) / 8 {
		return error('column `${c.name}` carries ${null_count} null(s) and a validity bitmap of ${validity.len} byte(s) for ${n} row(s)')
	}
	mut out := []cx.Node{cap: n}
	for i in 0 .. n {
		if !arrow_valid(validity, null_count, i) {
			out << cx.mk_null()
			continue
		}
		v := match c.kind {
			'int8' {
				cx.mk_int(i64(i8(u8(arrow_le(s[1], i, 1)!))))
			}
			'int16' {
				cx.mk_int(i64(i16(u16(arrow_le(s[1], 2 * i, 2)!))))
			}
			'int32' {
				cx.mk_int(i64(i32(u32(arrow_le(s[1], 4 * i, 4)!))))
			}
			'int64' {
				cx.mk_int(i64(arrow_le(s[1], 8 * i, 8)!))
			}
			'float64' {
				cx.mk_float(math.f64_from_bits(arrow_le(s[1], 8 * i, 8)!))
			}
			'bool' {
				if (i >> 3) >= s[1].len {
					return error('column `${c.name}` bit ${i} runs past its buffer (${s[1].len})')
				}
				cx.mk_bool(s[1][i >> 3] & (u8(1) << u8(i & 7)) != 0)
			}
			'date32' {
				days := i64(i32(u32(arrow_le(s[1], 4 * i, 4)!)))
				cx.mk_scalar(.date_type, cx.sv_string(arrow_date_string(days)))
			}
			'timestamp-ns-utc' {
				ns := i64(arrow_le(s[1], 8 * i, 8)!)
				code.time_datetime_node(code.dt_from_instant(ns, 0).datetime_string())
			}
			'utf8', 'binary' {
				a := int(i32(u32(arrow_le(s[1], 4 * i, 4)!)))
				z := int(i32(u32(arrow_le(s[1], 4 * (i + 1), 4)!)))
				if a < 0 || z < a || z > s[2].len {
					return error('column `${c.name}` row ${i} offsets [${a}, ${z}) run outside its data (${s[2].len})')
				}
				if c.kind == 'utf8' {
					cx.mk_string(s[2][a..z].bytestr())
				} else {
					cx.mk_scalar(.bytes_type, cx.sv_string(s[2][a..z].bytestr()))
				}
			}
			else {
				return error('column `${c.name}`: kind ${c.kind}')
			}
		}
		out << v
	}
	return out
}
