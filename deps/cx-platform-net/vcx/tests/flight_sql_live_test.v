module main

import os
import net
import time
import math
import encoding.base64
import cxnet
import testenv

// flight_sql_live_test.v — `[$flight-sql-query]`, the Arrow Flight SQL client
// (vcx/cxnet/flight_sql.v; cx-private#1096, RULED: 1096-1 … 1096-5), against
// the LOOPBACK Flight endpoint 1096-1 asks for: a TEST FIXTURE built here,
// never a shipped verb, booted on 127.0.0.1 at a port the kernel picks.
//
// The fixture is an HTTP/2 + gRPC server speaking FlightService's three calls
// piece one needs — Handshake (basic credentials on `authorization`, answered
// by a bearer token), GetFlightInfo (a CMD descriptor carrying
// CommandStatementQuery in google.protobuf.Any) and DoGet (a Ticket) — and
// its Arrow IPC is written by an encoder of its OWN (the flatbuffer layout of
// Message / Schema / Field / RecordBatch built here, front to back), so the
// client's reader (vcx/cxnet/flight_ipc.v) is graded against bytes it did
// not write. The client runs as it ships: a cx program in a child process,
// `--allow-net=127.0.0.1` (net.md §4.5 denies loopback to a bare grant).
//
// What it holds:
//   - auth: the Handshake mints a bearer every later call carries; a wrong
//     password is the server's UNAUTHENTICATED, an err carrying grpc-status=16
//   - the round trip: two record batches over one endpoint land as typed rows
//     in schema order — int64, utf8 (a null among them), float64, bool,
//     date32, timestamp[ns, UTC], binary — under a leading [schema]
//   - a server status (INVALID_ARGUMENT on a bad statement) is CXER1120 with
//     its grpc-status and message
//   - a column outside arrow.v's set (uint32) refuses CXER1120 naming it
//   - flow control: a 40 000-row batch (320 KB, five times the default h2
//     window) arrives whole, so the client hands its windows back
//   - the capability: no grant, no dial (CXER0271)

// ── a flatbuffer builder, front to back ─────────────────────────────────────

struct FbF {
	slot  int
	size  int // 1, 2, 4, 8 for a scalar; 0 for a reference
	val   u64
	child FbObj = FbNone{}
}

struct FbNone {}

struct FbTable {
	fields []FbF
}

struct FbStr {
	s string
}

struct FbTables {
	items []FbTable
}

struct FbStructs {
	raw [][]u8 // each one struct's bytes; 8-aligned
}

type FbObj = FbNone | FbStr | FbStructs | FbTable | FbTables

struct FbW {
mut:
	b []u8
}

fn (mut w FbW) pad_to(align int) {
	for w.b.len % align != 0 {
		w.b << 0
	}
}

fn (mut w FbW) put(v u64, n int) {
	for i in 0 .. n {
		w.b << u8(v >> (8 * u32(i)))
	}
}

fn (mut w FbW) patch_u32(at int, v u32) {
	for i in 0 .. 4 {
		w.b[at + i] = u8(v >> (8 * u32(i)))
	}
}

// emit writes `o` at the end of the buffer and answers its position (the
// position a uoffset names).
fn (mut w FbW) emit(o FbObj) int {
	match o {
		FbNone {
			return -1
		}
		FbStr {
			w.pad_to(4)
			p := w.b.len
			w.put(u64(o.s.len), 4)
			w.b << o.s.bytes()
			w.b << 0
			return p
		}
		FbStructs {
			// the length sits 4 bytes before an 8-aligned element run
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
		FbTables {
			w.pad_to(4)
			p := w.b.len
			w.put(u64(o.items.len), 4)
			mut slots := []int{}
			for _ in o.items {
				slots << w.b.len
				w.put(0, 4)
			}
			for i, t in o.items {
				tp := w.emit(FbObj(t))
				w.patch_u32(slots[i], u32(tp - slots[i]))
			}
			return p
		}
		FbTable {
			mut maxslot := -1
			for f in o.fields {
				if f.slot > maxslot {
					maxslot = f.slot
				}
			}
			// lay the table out first, to know its size and field offsets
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
			// the vtable, then the table 8-aligned after it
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
			w.patch_u32(t, u32(t - vt)) // soffset: the vtable is t - soffset
			mut refs := []FbF{}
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

fn fb_finish(root FbTable) []u8 {
	mut w := FbW{
		b: []u8{len: 8}
	}
	t := w.emit(FbObj(root))
	w.patch_u32(0, u32(t))
	return w.b
}

fn sc(slot int, size int, v u64) FbF {
	return FbF{
		slot: slot
		size: size
		val:  v
	}
}

fn rf(slot int, o FbObj) FbF {
	return FbF{
		slot:  slot
		child: o
	}
}

// ── Arrow IPC (Schema.fbs / Message.fbs) ────────────────────────────────────

struct Col {
	name     string
	nullable bool
	tt       u8      // Type union tag
	ty       FbTable // the Type table
	kind     string
}

fn col_int64(n string) Col {
	return Col{n, false, 2, FbTable{[sc(0, 4, 64), sc(1, 1, 1)]}, 'int64'}
}

fn col_uint32(n string) Col {
	return Col{n, false, 2, FbTable{[sc(0, 4, 32), sc(1, 1, 0)]}, 'uint32'}
}

fn col_utf8(n string, nullable bool) Col {
	return Col{n, nullable, 5, FbTable{}, 'utf8'}
}

fn col_f64(n string) Col {
	return Col{n, false, 3, FbTable{[sc(0, 2, 2)]}, 'float64'}
}

fn col_bool(n string) Col {
	return Col{n, false, 6, FbTable{}, 'bool'}
}

fn col_date(n string) Col {
	return Col{n, false, 8, FbTable{[sc(0, 2, 0)]}, 'date32'}
}

fn col_ts(n string) Col {
	return Col{n, false, 10, FbTable{[sc(0, 2, 3), rf(1, FbStr{'UTC'})]}, 'ts'}
}

fn col_bin(n string) Col {
	return Col{n, false, 4, FbTable{}, 'binary'}
}

fn schema_message(cols []Col) []u8 {
	mut fields := []FbTable{}
	for c in cols {
		fields << FbTable{[rf(0, FbStr{c.name}), sc(1, 1, u64(c.nullable)),
			sc(2, 1, u64(c.tt)), rf(3, c.ty), rf(5, FbTables{})]}
	}
	return fb_finish(FbTable{[sc(0, 2, 4), sc(1, 1, 1), rf(2, FbTable{[
		rf(1, FbTables{fields}),
	]}), sc(3, 8, 0)]})
}

// Val is one cell: absent (null) or its value.
struct Val {
	null bool
	i    i64
	f    f64
	b    bool
	s    string
}

fn le(v u64, n int) []u8 {
	mut b := []u8{}
	for i in 0 .. n {
		b << u8(v >> (8 * u32(i)))
	}
	return b
}

fn pad8(mut b []u8) {
	for b.len % 8 != 0 {
		b << 0
	}
}

// batch_message builds one RecordBatch: its metadata flatbuffer and its body.
fn batch_message(cols []Col, rows [][]Val) ([]u8, []u8) {
	n := rows.len
	mut body := []u8{}
	mut nodes := [][]u8{}
	mut bufs := [][]u8{}
	for ci, c in cols {
		mut nulls := 0
		mut validity := []u8{len: (n + 7) / 8}
		for r in 0 .. n {
			if rows[r][ci].null {
				nulls++
			} else {
				validity[r >> 3] |= u8(1) << u8(r & 7)
			}
		}
		mut node := le(u64(n), 8)
		node << le(u64(nulls), 8)
		nodes << node
		mut parts := [][]u8{}
		parts << if nulls > 0 { validity } else { []u8{} }
		match c.kind {
			'utf8', 'binary' {
				mut offs := []u8{}
				mut data := []u8{}
				offs << le(0, 4)
				for r in 0 .. n {
					data << rows[r][ci].s.bytes()
					offs << le(u64(data.len), 4)
				}
				parts << offs
				parts << data
			}
			'bool' {
				mut bits := []u8{len: (n + 7) / 8}
				for r in 0 .. n {
					if rows[r][ci].b {
						bits[r >> 3] |= u8(1) << u8(r & 7)
					}
				}
				parts << bits
			}
			'float64' {
				mut d := []u8{}
				for r in 0 .. n {
					d << le(math.f64_bits(rows[r][ci].f), 8)
				}
				parts << d
			}
			'date32', 'uint32' {
				mut d := []u8{}
				for r in 0 .. n {
					d << le(u64(u32(i32(rows[r][ci].i))), 4)
				}
				parts << d
			}
			else { // int64, ts
				mut d := []u8{}
				for r in 0 .. n {
					d << le(u64(rows[r][ci].i), 8)
				}
				parts << d
			}
		}
		for p in parts {
			pad8(mut body)
			mut bf := le(u64(body.len), 8)
			bf << le(u64(p.len), 8)
			bufs << bf
			body << p
		}
	}
	pad8(mut body)
	meta := fb_finish(FbTable{[sc(0, 2, 4), sc(1, 1, 3), rf(2, FbTable{[
		sc(0, 8, u64(n)),
		rf(1, FbStructs{nodes}),
		rf(2, FbStructs{bufs}),
	]}), sc(3, 8, u64(body.len))]})
	return meta, body
}

// ── protobuf, the fixture's own ─────────────────────────────────────────────

fn pv(mut b []u8, v u64) {
	mut x := v
	for x >= 0x80 {
		b << u8(x & 0x7f) | 0x80
		x >>= 7
	}
	b << u8(x)
}

fn pbytes(mut b []u8, field int, d []u8) {
	pv(mut b, u64(field) << 3 | 2)
	pv(mut b, u64(d.len))
	b << d
}

// pfields answers each length-delimited field of a message by number.
fn pfields(b []u8) map[int][]u8 {
	mut out := map[int][]u8{}
	mut p := 0
	for p < b.len {
		mut key := u64(0)
		mut sh := u32(0)
		for {
			c := b[p]
			p++
			key |= u64(c & 0x7f) << sh
			sh += 7
			if c & 0x80 == 0 {
				break
			}
		}
		wt := int(key & 7)
		if wt == 0 {
			for b[p] & 0x80 != 0 {
				p++
			}
			p++
			continue
		}
		mut l := u64(0)
		sh = 0
		for {
			c := b[p]
			p++
			l |= u64(c & 0x7f) << sh
			sh += 7
			if c & 0x80 == 0 {
				break
			}
		}
		out[int(key >> 3)] = b[p..p + int(l)].clone()
		p += int(l)
	}
	return out
}

fn flight_data(header []u8, body []u8) []u8 {
	mut b := []u8{}
	pbytes(mut b, 2, header)
	if body.len > 0 {
		pbytes(mut b, 1000, body)
	}
	return b
}

fn encapsulated(meta []u8) []u8 {
	mut b := le(0xffffffff, 4)
	b << le(u64(meta.len), 4)
	b << meta
	return b
}

// ── the datasets ────────────────────────────────────────────────────────────

struct Dataset {
	cols    []Col
	batches [][][]Val
}

fn dataset(query string) ?Dataset {
	if query == 'SELECT * FROM orders' {
		cols := [col_int64('id'), col_utf8('customer', true), col_f64('total'), col_bool('paid'),
			col_date('day'), col_ts('at'), col_bin('tag')]
		b1 := [
			[Val{i: 1}, Val{s: 'ada'}, Val{f: 41.5}, Val{b: true}, Val{i: 20709},
				Val{i: 1789304400000000000}, Val{s: 'x1'}],
			[Val{i: 2}, Val{null: true}, Val{f: 12.25}, Val{b: false}, Val{i: 20710},
				Val{i: 1789390800123456789}, Val{s: ''}],
		]
		b2 := [
			[Val{i: -3}, Val{s: 'grace'}, Val{f: 0.5}, Val{b: true}, Val{i: 0}, Val{i: 0},
				Val{s: 'z'}],
		]
		return Dataset{cols, [b1, b2]}
	}
	if query.starts_with('ps:SELECT * FROM orders WHERE id = ?|') {
		want := query.all_after_last('|').i64()
		full := dataset('SELECT * FROM orders') or { return none }
		mut rows := [][]Val{}
		for b in full.batches {
			for r in b {
				if r[0].i == want {
					rows << r
				}
			}
		}
		return Dataset{full.cols, [rows]}
	}
	if query.starts_with('ps:SELECT ? AS echo|') {
		return Dataset{[col_utf8('echo', false)], [[[Val{s: query.all_after_last('|')}]]]}
	}
	if query == 'SELECT * FROM remote' {
		return dataset('SELECT * FROM orders')
	}
	if query.starts_with('txn:') {
		id := query.all_after('txn:')
		return Dataset{[col_utf8('txn', false)], [[[Val{s: if id == '' { 'none' } else { id }}]]]}
	}
	if query == 'catalogs' {
		return Dataset{[col_utf8('catalog_name', false)], [[[Val{s: 'dremio'}], [Val{s: 'samples'}]]]}
	}
	if query.starts_with('schemas:') {
		cat := query.all_after('schemas:')
		return Dataset{[col_utf8('catalog_name', true), col_utf8('db_schema_name', false)], [[
			[Val{s: if cat == '' { 'dremio' } else { cat }}, Val{s: 'sales'}],
		]]}
	}
	if query.starts_with('tables:') {
		return Dataset{[col_utf8('catalog_name', true), col_utf8('db_schema_name', true),
			col_utf8('table_name', false), col_utf8('table_type', false)], [[
			[Val{s: 'dremio'}, Val{s: 'sales'}, Val{s: query.all_after('tables:').replace('%', 'orders')},
				Val{s: 'TABLE'}],
		]]}
	}
	if query == 'SELECT u FROM t' {
		return Dataset{[col_uint32('u')], [[[Val{i: 7}]]]}
	}
	if query == 'SELECT n FROM big' {
		mut rows := [][]Val{}
		for i in 0 .. 40000 {
			rows << [Val{i: i64(i)}]
		}
		return Dataset{[col_int64('n')], [rows]}
	}
	return none
}

// ── the HTTP/2 + gRPC loopback endpoint ─────────────────────────────────────

const user = 'dana'
const pass = 's3cret'
const token = 'tok-1096'

struct Reply {
mut:
	headers  []cxnet.HpackHeader
	messages [][]u8
	status   int
	message  string
}

// Cfg is one fixture endpoint's behaviour: which Handshake path it takes
// (`header`: Dremio's authorization-header exchange; `payload`: Arrow's own,
// BasicAuth in the request payload and a token back in the response payload,
// carried after as `auth-token-bin`), and where its `SELECT * FROM remote`
// endpoint lives (another endpoint's URL, or '' for this one).
struct Cfg {
	mode  string
	other string
}

const token_bin = 'tok-bin-1096'

fn authed(cfg Cfg, hdrs map[string]string) bool {
	if cfg.mode == 'payload' {
		return (hdrs['auth-token-bin'] or { '' }) == base64.encode_str(token_bin)
	}
	return (hdrs['authorization'] or { '' }) == 'Bearer ${token}'
}

// cmd_of reads a FlightDescriptor's CMD as (Any type name, Any value).
fn cmd_of(desc []u8) (string, []u8) {
	any := pfields(pfields(desc)[2] or { []u8{} })
	tu := (any[1] or { []u8{} }).bytestr()
	return tu.all_after_last('.'), any[2] or { []u8{} }
}

// stmt_key is a statement's dataset key; `SELECT txn` answers the transaction
// id the statement carried (CommandStatementQuery's field 2), '' outside one.
fn stmt_key(val []u8) string {
	f := pfields(val)
	q := (f[1] or { []u8{} }).bytestr()
	if q == 'SELECT txn' {
		return 'txn:' + (f[2] or { []u8{} }).bytestr()
	}
	return q
}

fn handle(cfg Cfg, path string, hdrs map[string]string, msg []u8, msgs [][]u8) Reply {
	if path.ends_with('/Handshake') {
		if cfg.mode == 'payload' {
			ba := pfields(pfields(msg)[2] or { []u8{} })
			if (ba[2] or { []u8{} }).bytestr() != user || (ba[3] or { []u8{} }).bytestr() != pass {
				return Reply{
					status:  16
					message: 'bad payload credentials'
				}
			}
			mut hr := []u8{}
			pbytes(mut hr, 2, token_bin.bytes())
			return Reply{
				messages: [hr]
			}
		}
		if (hdrs['authorization'] or { '' }) != 'Basic ' + base64.encode_str('${user}:${pass}') {
			return Reply{
				status:  16
				message: 'bad credentials'
			}
		}
		return Reply{
			headers:  [cxnet.HpackHeader{'authorization', 'Bearer ${token}'}]
			messages: [[]u8{}]
		}
	}
	if !authed(cfg, hdrs) {
		return Reply{
			status:  16
			message: 'no credential'
		}
	}
	if path.ends_with('/GetFlightInfo') {
		kind, val := cmd_of(msg)
		key := match kind {
			'CommandStatementQuery' { stmt_key(val) }
			'CommandGetCatalogs' { 'catalogs' }
			'CommandGetDbSchemas' { 'schemas:' + (pfields(val)[1] or { []u8{} }).bytestr() }
			'CommandGetTables' { 'tables:' + (pfields(val)[3] or { []u8{} }).bytestr() }
			'CommandPreparedStatementQuery' { (pfields(val)[1] or { []u8{} }).bytestr() }
			else { '?' + kind }
		}
		ds := dataset(key) or {
			return Reply{
				status:  3
				message: 'syntax error at `${key}`'
			}
		}
		mut ticket := []u8{}
		pbytes(mut ticket, 1, key.bytes())
		mut ep := []u8{}
		pbytes(mut ep, 1, ticket)
		if key == 'SELECT * FROM remote' && cfg.other != '' {
			mut loc := []u8{}
			pbytes(mut loc, 1, cfg.other.bytes())
			pbytes(mut ep, 2, loc)
		}
		mut info := []u8{}
		pbytes(mut info, 1, encapsulated(schema_message(ds.cols)))
		pbytes(mut info, 3, ep)
		return Reply{
			messages: [info]
		}
	}
	if path.ends_with('/DoGet') {
		key := (pfields(msg)[1] or { []u8{} }).bytestr()
		if key == 'SELECT * FROM remote' && cfg.other != '' {
			return Reply{
				status:  5
				message: 'this endpoint lives at ${cfg.other}'
			}
		}
		ds := dataset(key) or { return Reply{
			status: 5
		} }
		mut ms := [][]u8{}
		ms << flight_data(schema_message(ds.cols), []u8{})
		for b in ds.batches {
			meta, body := batch_message(ds.cols, b)
			ms << flight_data(meta, body)
		}
		return Reply{
			messages: ms
		}
	}
	if path.ends_with('/DoAction') {
		act := pfields(msg)
		typ := (act[1] or { []u8{} }).bytestr()
		any := pfields(act[2] or { []u8{} })
		if typ == 'ClosePreparedStatement' {
			return Reply{}
		}
		if typ == 'BeginTransaction' {
			mut res := []u8{}
			pbytes(mut res, 1, 'txn-1096'.bytes())
			mut any_out := []u8{}
			pbytes(mut any_out, 1, 'type.googleapis.com/arrow.flight.protocol.sql.ActionBeginTransactionResult'.bytes())
			pbytes(mut any_out, 2, res)
			mut result := []u8{}
			pbytes(mut result, 1, any_out)
			return Reply{
				messages: [result]
			}
		}
		if typ == 'EndTransaction' {
			end := pfields(any[2] or { []u8{} })
			if (end[1] or { []u8{} }).bytestr() != 'txn-1096' {
				return Reply{
					status:  5
					message: 'no such transaction'
				}
			}
			return Reply{}
		}
		if typ != 'CreatePreparedStatement' {
			return Reply{
				status: 12
			}
		}
		q := (pfields(any[2] or { []u8{} })[1] or { []u8{} }).bytestr()
		mut res := []u8{}
		pbytes(mut res, 1, 'ps:${q}'.bytes())
		if q.contains('id = ?') {
			pbytes(mut res, 3, encapsulated(schema_message([col_int64('id')])))
		}
		mut any_out := []u8{}
		pbytes(mut any_out, 1, 'type.googleapis.com/arrow.flight.protocol.sql.ActionCreatePreparedStatementResult'.bytes())
		pbytes(mut any_out, 2, res)
		mut result := []u8{}
		pbytes(mut result, 1, any_out)
		return Reply{
			messages: [result]
		}
	}
	if path.ends_with('/DoPut') && msgs.len >= 2 {
		// a prepared statement's parameters: the second FlightData's body holds
		// one row; this fixture reads its first column's value where the
		// client's writer lays it (validity empty when non-null, then the data)
		kind, val := cmd_of(pfields(msgs[0])[1] or { []u8{} })
		h := (pfields(val)[1] or { []u8{} }).bytestr()
		body := pfields(msgs[1])[1000] or { []u8{} }
		mut bound := ''
		if h.contains('id = ?') {
			mut id := u64(0)
			for k in 0 .. 8 {
				id |= u64(body[k]) << (8 * u32(k))
			}
			bound = '${i64(id)}'
		} else {
			// a utf8 parameter: offsets [0, n] then the bytes
			n := int(u32(body[4]) | u32(body[5]) << 8 | u32(body[6]) << 16 | u32(body[7]) << 24)
			bound = body[8..8 + n].bytestr()
		}
		if kind == 'CommandPreparedStatementUpdate' {
			mut ur := []u8{}
			pv(mut ur, 1 << 3)
			pv(mut ur, u64(bound.int()))
			mut put := []u8{}
			pbytes(mut put, 1, ur)
			return Reply{
				messages: [put]
			}
		}
		// a query binding answers a NEW handle carrying the bound value
		mut nh := []u8{}
		pbytes(mut nh, 1, '${h}|${bound}'.bytes())
		mut put := []u8{}
		pbytes(mut put, 1, nh)
		return Reply{
			messages: [put]
		}
	}
	if path.ends_with('/DoPut') {
		kind, val := cmd_of(pfields(msg)[1] or { []u8{} })
		q := (pfields(val)[1] or { []u8{} }).bytestr()
		if kind != 'CommandStatementUpdate' || !q.starts_with('UPDATE') {
			return Reply{
				status:  3
				message: 'not an update: `${kind}` `${q}`'
			}
		}
		mut ur := []u8{}
		pv(mut ur, 1 << 3)
		pv(mut ur, 3) // record_count = 3
		mut put := []u8{}
		pbytes(mut put, 1, ur)
		return Reply{
			messages: [put]
		}
	}
	return Reply{
		status: 12
	}
}

fn lpm(m []u8) []u8 {
	mut b := [u8(0)]
	b << u8(m.len >> 24)
	b << u8(m.len >> 16)
	b << u8(m.len >> 8)
	b << u8(m.len)
	b << m
	return b
}

fn hframe(sid u32, typ u8, flags u8, payload []u8) []u8 {
	return cxnet.h2_frame_encode(cxnet.H2Frame{
		typ:       typ
		flags:     flags
		stream_id: sid
		payload:   payload
	})
}

fn serve_conn(cfg Cfg, mut c net.TcpConn) {
	c.set_read_timeout(10 * time.second)
	mut dec := cxnet.new_hpack_decoder(4096)
	mut r := cxnet.H2FrameReader{}
	mut buf := []u8{len: 65536}
	mut pre := []u8{}
	for pre.len < 24 {
		n := c.read(mut buf) or { return }
		pre << buf[..n]
	}
	r.feed(pre[24..])
	c.write(hframe(0, cxnet.h2_settings, 0, []u8{})) or { return }
	mut hdrs := map[u32]map[string]string{}
	mut data := map[u32][]u8{}
	for {
		for {
			f := r.next() or { break }
			if f.typ == cxnet.h2_settings && !f.has_flag(cxnet.h2_flag_ack) {
				c.write(hframe(0, cxnet.h2_settings, cxnet.h2_flag_ack, []u8{})) or { return }
			} else if f.typ == cxnet.h2_headers {
				mut m := map[string]string{}
				for h in dec.decode(f.payload) or { []cxnet.HpackHeader{} } {
					m[h.name] = h.value
				}
				hdrs[f.stream_id] = m.clone()
			} else if f.typ == cxnet.h2_data {
				mut d := data[f.stream_id] or { []u8{} }
				d << f.payload
				data[f.stream_id] = d
				if f.has_flag(cxnet.h2_flag_end_stream) {
					sid := f.stream_id
					h := (hdrs[sid] or { map[string]string{} }).clone()
					all := data[sid] or { []u8{} }
					mut msgs := [][]u8{}
					mut q := 0
					for q + 5 <= all.len {
						n := int(u32(all[q + 1]) << 24 | u32(all[q + 2]) << 16 | u32(all[q + 3]) << 8 | u32(all[q + 4]))
						msgs << all[q + 5..q + 5 + n].clone()
						q += 5 + n
					}
					msg := if msgs.len > 0 { msgs[0] } else { []u8{} }
					rep := handle(cfg, h[':path'] or { '' }, h, msg, msgs)
					mut out := []u8{}
					mut rh := [cxnet.HpackHeader{':status', '200'},
						cxnet.HpackHeader{'content-type', 'application/grpc'}]
					rh << rep.headers
					if rep.status != 0 {
						// trailers-only: one HEADERS frame ends the stream
						rh << cxnet.HpackHeader{'grpc-status', '${rep.status}'}
						rh << cxnet.HpackHeader{'grpc-message', rep.message}
						out << hframe(sid, cxnet.h2_headers, cxnet.h2_flag_end_headers | cxnet.h2_flag_end_stream,
							cxnet.hpack_encode_header_list(rh))
					} else {
						out << hframe(sid, cxnet.h2_headers, cxnet.h2_flag_end_headers,
							cxnet.hpack_encode_header_list(rh))
						for m in rep.messages {
							b := lpm(m)
							mut off := 0
							for off < b.len {
								end := if off + 16384 < b.len { off + 16384 } else { b.len }
								out << hframe(sid, cxnet.h2_data, 0, b[off..end])
								off = end
							}
						}
						out << hframe(sid, cxnet.h2_headers, cxnet.h2_flag_end_headers | cxnet.h2_flag_end_stream,
							cxnet.hpack_encode_header_list([
							cxnet.HpackHeader{'grpc-status', '0'},
						]))
					}
					c.write(out) or { return }
				}
			}
		}
		n := c.read(mut buf) or { return }
		if n <= 0 {
			return
		}
		r.feed(buf[..n].clone())
	}
}

fn serve(cfg Cfg, mut l net.TcpListener) {
	for {
		mut c := l.accept() or { return }
		spawn fn (cfg Cfg, mut c net.TcpConn) {
			serve_conn(cfg, mut c)
			c.close() or {}
		}(cfg, mut c)
	}
}

fn start_cfg(cfg Cfg) int {
	cxnet.hpack_huffman_init()
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err}') }
	port := l.addr() or { panic(err) }.port() or { panic(err) }
	spawn serve(cfg, mut l)
	return int(port)
}

fn start() int {
	return start_cfg(Cfg{
		mode: 'header'
	})
}

fn run_cx(name string, prog string, grant string) string {
	p := os.join_path(os.temp_dir(), 'cx_flight_${os.getpid()}_${name}.cx')
	os.write_file(p, prog) or { panic(err) }
	defer {
		os.rm(p) or {}
	}
	return os.execute('${testenv.cx_bin()} ${grant} ${p}').output
}

fn query(port int, q string, opts string) string {
	return '[\$flight-sql-query "grpc://127.0.0.1:${port}" "${q}" ${opts}]'
}

const creds = '{username: "dana" password: "s3cret"}'

fn test_handshake_then_two_batches_land_as_typed_rows() {
	port := start()
	out := run_cx('happy', query(port, 'SELECT * FROM orders', creds), '--allow-net=127.0.0.1')
	assert out.contains("[schema [field name=id type=int64 nullable=false] [field name=customer type=utf8 nullable=true]"), out
	assert out.contains('[row [id 1] [customer ada] [total 4.15e1] [paid true] [day 2026-09-13] [at 2026-09-13T13:00:00Z]'), out
	assert out.contains('[row [id 2] [customer] [total 1.225e1] [paid false] [day 2026-09-14] [at 2026-09-14T13:00:00.123456789Z]'), out
	assert out.contains('[row [id -3] [customer grace] [total 5.0e-1] [paid true] [day 1970-01-01] [at 1970-01-01T00:00:00Z]'), out
}

fn test_a_bearer_already_held_skips_the_handshake() {
	port := start()
	out := run_cx('token', query(port, 'SELECT u FROM t', '{token: "nope"}'), '--allow-net=127.0.0.1')
	assert out.contains('cx-err:CXER1120') && out.contains('grpc-status=16'), out
}

fn test_a_wrong_password_is_the_servers_unauthenticated() {
	port := start()
	out := run_cx('badpass', query(port, 'SELECT * FROM orders', '{username: "dana" password: "nope"}'),
		'--allow-net=127.0.0.1')
	assert out.contains('cx-err:CXER1120') && out.contains('grpc-status=16')
		&& out.contains('Handshake'), out
}

fn test_a_server_status_is_cxer1120_with_its_code() {
	port := start()
	out := run_cx('status', query(port, 'SELEKT 1', creds), '--allow-net=127.0.0.1')
	assert out.contains('cx-err:CXER1120') && out.contains('grpc-status=3')
		&& out.contains('syntax error'), out
}

fn test_a_column_outside_the_mapped_set_refuses_naming_it() {
	port := start()
	out := run_cx('uint', query(port, 'SELECT u FROM t', creds), '--allow-net=127.0.0.1')
	assert out.contains('cx-err:CXER1120') && out.contains('column `u` is unsigned int32'), out
}

fn test_a_batch_five_windows_long_arrives_whole() {
	port := start()
	out := run_cx('big', '[?let [= \$r ${query(port, 'SELECT n FROM big', creds)}] [n [\$count \$r/row]]]',
		'--allow-net=127.0.0.1')
	assert out.contains('[n 40000]'), out
}

fn test_no_grant_no_dial() {
	port := start()
	out := run_cx('nogrant', query(port, 'SELECT * FROM orders', creds), '')
	assert out.contains('cx-err:CXER0271'), out
}

fn test_a_payload_handshake_carries_its_token_as_auth_token_bin() {
	port := start_cfg(Cfg{
		mode: 'payload'
	})
	out := run_cx('payload', query(port, 'SELECT * FROM orders', creds), '--allow-net=127.0.0.1')
	assert out.contains('[row [id 1] [customer ada]'), out
}

fn test_exec_is_doput_with_its_record_count() {
	port := start()
	out := run_cx('exec', '[\$flight-sql-exec "grpc://127.0.0.1:${port}" "UPDATE orders SET paid = true" ${creds}]',
		'--allow-net=127.0.0.1')
	assert out.contains('[result changes=3]'), out
	bad := run_cx('exec-bad', '[\$flight-sql-exec "grpc://127.0.0.1:${port}" "SELEKT" ${creds}]',
		'--allow-net=127.0.0.1')
	assert bad.contains('cx-err:CXER1120') && bad.contains('grpc-status=3'), bad
}

fn test_catalog_metadata_rides_getflightinfo_and_doget() {
	port := start()
	url := 'grpc://127.0.0.1:${port}'
	cats := run_cx('cats', '[\$flight-sql-catalog "${url}" "catalogs" ${creds}]', '--allow-net=127.0.0.1')
	assert cats.contains('[row [catalog_name dremio]] [row [catalog_name samples]]'), cats
	sch := run_cx('schemas', '[\$flight-sql-catalog "${url}" "schemas" {username: "dana" password: "s3cret" catalog: "samples"}]',
		'--allow-net=127.0.0.1')
	assert sch.contains('[row [catalog_name samples] [db_schema_name sales]]'), sch
	tbl := run_cx('tables', '[\$flight-sql-catalog "${url}" "tables" {username: "dana" password: "s3cret" table-pattern: "%" table-types: ("TABLE", "VIEW")}]',
		'--allow-net=127.0.0.1')
	assert tbl.contains('[table_name orders] [table_type TABLE]'), tbl
}

fn test_an_endpoint_at_another_location_is_read_there() {
	p2 := start()
	p1 := start_cfg(Cfg{
		mode:  'header'
		other: 'grpc://127.0.0.1:${p2}'
	})
	out := run_cx('remote', query(p1, 'SELECT * FROM remote', creds), '--allow-net=127.0.0.1')
	assert out.contains('[row [id -3] [customer grace]'), out
}

fn test_params_make_a_prepared_statement_typed_by_the_servers_schema() {
	port := start()
	out := run_cx('ps', '[\$flight-sql-query "grpc://127.0.0.1:${port}" "SELECT * FROM orders WHERE id = ?" {username: "dana" password: "s3cret" params: (2,)}]',
		'--allow-net=127.0.0.1')
	assert out.contains('[row [id 2] [customer]') && !out.contains('[id 1]'), out
}

fn test_params_the_server_does_not_type_take_their_own() {
	port := start()
	out := run_cx('ps-echo', '[\$flight-sql-query "grpc://127.0.0.1:${port}" "SELECT ? AS echo" {username: "dana" password: "s3cret" params: ("hi there",)}]',
		'--allow-net=127.0.0.1')
	assert out.contains('[row [echo hi there]]'), out
}

fn test_a_prepared_update_counts_what_its_parameters_changed() {
	port := start()
	out := run_cx('ps-exec', '[\$flight-sql-exec "grpc://127.0.0.1:${port}" "UPDATE orders SET paid = true WHERE id = ?" {username: "dana" password: "s3cret" params: (7,)}]',
		'--allow-net=127.0.0.1')
	assert out.contains('[result changes=7]'), out
}

fn test_a_session_holds_a_transaction_across_statements() {
	port := start()
	prog := '[?let [= \$s [\$flight-sql-connect "grpc://127.0.0.1:${port}" ${creds}]]\n' +
		'      [= \$b [\$flight-sql-begin \$s]]\n' +
		'      [= \$q [\$flight-sql-query \$s "SELECT txn"]]\n' +
		'      [= \$c [\$flight-sql-commit \$s]]\n' +
		'      [= \$q2 [\$flight-sql-query \$s "SELECT txn"]]\n' +
		'      [= \$again [?match [\$flight-sql-commit \$s] [case [err @code=\$e] \$e] [else :ok]]]\n' +
		'      [= \$x [\$flight-sql-close \$s]]\n' +
		'      [= \$gone [?match [\$flight-sql-query \$s "SELECT txn"] [case [err @code=\$e] \$e] [else :ok]]]\n' +
		'  [txn in=[\$string [\$first \$q/row/txn]] after=[\$string [\$first \$q2/row/txn]] again=\$again gone=\$gone]]'
	out := run_cx('txn', prog, '--allow-net=127.0.0.1')
	assert out.contains('[txn in=txn-1096 after=none again=cx-err:CXER1120 gone=cx-err:CXER1120]'), out
}
