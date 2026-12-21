module cxnet

// flight_proto.v — the Arrow Flight / Flight SQL protobuf messages the client
// speaks (cx-private#1096; RULED: 1096-4). A Flight-OWNED codec over the four
// wire primitives (varint, tag, length-delimited, fixed64) — the store's
// codec (cx-platform-store store_grpc_proto.v) states a flat-message invariant
// ("no nested messages, no repeated fields") that Flight breaks, so this file
// does not reach into it; the primitives are re-spelled here (~40 lines), and
// they move to a shared file at their third consumer (1096-4).
//
// Messages, by their field numbers in Flight.proto / FlightSql.proto:
//   HandshakeRequest   { uint64 protocol_version = 1; bytes payload = 2; }
//   FlightDescriptor   { DescriptorType type = 1 (CMD = 2); bytes cmd = 2; repeated string path = 3; }
//   FlightInfo         { bytes schema = 1; FlightDescriptor flight_descriptor = 2;
//                        repeated FlightEndpoint endpoint = 3; int64 total_records = 4;
//                        int64 total_bytes = 5; bool ordered = 6; bytes app_metadata = 7; }
//   FlightEndpoint     { Ticket ticket = 1; repeated Location location = 2; ... }
//   Ticket             { bytes ticket = 1; }
//   Location           { string uri = 1; }
//   FlightData         { FlightDescriptor flight_descriptor = 1; bytes data_header = 2;
//                        bytes app_metadata = 3; bytes data_body = 1000; }
//   google.protobuf.Any { string type_url = 1; bytes value = 2; }
//   CommandStatementQuery { string query = 1; optional bytes transaction_id = 2; }
//
// Unknown fields are skipped by wire type, as protobuf requires: a server that
// grows a field never breaks this reader.

pub const flight_sql_type_prefix = 'type.googleapis.com/arrow.flight.protocol.sql.'
pub const flight_sql_statement_query_type_url = flight_sql_type_prefix + 'CommandStatementQuery'

// ── the four primitives ─────────────────────────────────────────────────────

fn flpb_varint(mut b []u8, v u64) {
	mut x := v
	for x >= 0x80 {
		b << u8(x & 0x7f) | 0x80
		x >>= 7
	}
	b << u8(x)
}

fn flpb_tag(mut b []u8, field int, wire int) {
	flpb_varint(mut b, (u64(field) << 3) | u64(wire))
}

fn flpb_len(mut b []u8, field int, data []u8) {
	flpb_tag(mut b, field, 2)
	flpb_varint(mut b, u64(data.len))
	b << data
}

fn flpb_uint(mut b []u8, field int, v u64) {
	flpb_tag(mut b, field, 0)
	flpb_varint(mut b, v)
}

// FlPbField is one decoded field: its number, its wire type and its payload —
// the varint value for wire 0 and 1/5's fixed bytes read as an integer, the
// raw bytes for wire 2.
struct FlPbField {
	num  int
	wire int
	val  u64
	data []u8
}

fn flpb_read_varint(buf []u8, pos int) !(u64, int) {
	mut x := u64(0)
	mut shift := u32(0)
	mut p := pos
	for {
		if p >= buf.len {
			return error('truncated varint at ${pos}')
		}
		c := buf[p]
		p++
		if shift >= 64 {
			return error('varint longer than 10 bytes at ${pos}')
		}
		x |= u64(c & 0x7f) << shift
		if c & 0x80 == 0 {
			break
		}
		shift += 7
	}
	return x, p
}

// flpb_fields decodes one message's top-level fields in wire order. A wire
// type outside 0/1/2/5 (the deprecated groups 3/4) refuses: no Flight message
// carries one, so meeting one means the bytes are not the message asked for.
fn flpb_fields(buf []u8) ![]FlPbField {
	mut out := []FlPbField{}
	mut p := 0
	for p < buf.len {
		key, np := flpb_read_varint(buf, p)!
		p = np
		num := int(key >> 3)
		wire := int(key & 7)
		if num <= 0 {
			return error('field number 0 at ${p}')
		}
		match wire {
			0 {
				v, q := flpb_read_varint(buf, p)!
				p = q
				out << FlPbField{
					num:  num
					wire: 0
					val:  v
				}
			}
			1 {
				if p + 8 > buf.len {
					return error('truncated fixed64 field ${num}')
				}
				mut v := u64(0)
				for i in 0 .. 8 {
					v |= u64(buf[p + i]) << (8 * u32(i))
				}
				p += 8
				out << FlPbField{
					num:  num
					wire: 1
					val:  v
				}
			}
			2 {
				l, q := flpb_read_varint(buf, p)!
				p = q
				if l > u64(buf.len - p) {
					return error('length-delimited field ${num} runs past the message (${l} > ${buf.len - p})')
				}
				out << FlPbField{
					num:  num
					wire: 2
					data: buf[p..p + int(l)].clone()
				}
				p += int(l)
			}
			5 {
				if p + 4 > buf.len {
					return error('truncated fixed32 field ${num}')
				}
				v := u64(buf[p]) | u64(buf[p + 1]) << 8 | u64(buf[p + 2]) << 16 | u64(buf[p + 3]) << 24
				p += 4
				out << FlPbField{
					num:  num
					wire: 5
					val:  v
				}
			}
			else {
				return error('wire type ${wire} (field ${num}) is not one a Flight message carries')
			}
		}
	}
	return out
}

// ── requests ────────────────────────────────────────────────────────────────

// flight_any packs a message as google.protobuf.Any — how every Flight SQL
// command rides FlightDescriptor.cmd.
fn flight_any(type_url string, value []u8) []u8 {
	mut b := []u8{}
	flpb_len(mut b, 1, type_url.bytes())
	flpb_len(mut b, 2, value)
	return b
}

fn flight_statement_query(query string) []u8 {
	mut q := []u8{}
	flpb_len(mut q, 1, query.bytes())
	return flight_any(flight_sql_statement_query_type_url, q)
}

// flight_statement_query_txn / flight_statement_update_txn are the statement
// commands carrying a session's open transaction id (field 2 of both,
// `optional bytes transaction_id`), the bare commands when there is none.
fn flight_statement_query_txn(query string, txn []u8) []u8 {
	if txn.len == 0 {
		return flight_statement_query(query)
	}
	mut q := []u8{}
	flpb_len(mut q, 1, query.bytes())
	flpb_len(mut q, 2, txn)
	return flight_any(flight_sql_statement_query_type_url, q)
}

fn flight_statement_update_txn(stmt string, txn []u8) []u8 {
	if txn.len == 0 {
		return flight_statement_update(stmt)
	}
	mut q := []u8{}
	flpb_len(mut q, 1, stmt.bytes())
	flpb_len(mut q, 2, txn)
	return flight_any(flight_sql_type_prefix + 'CommandStatementUpdate', q)
}

// flight_statement_update is CommandStatementUpdate { string query = 1; } in Any.
fn flight_statement_update(stmt string) []u8 {
	mut q := []u8{}
	flpb_len(mut q, 1, stmt.bytes())
	return flight_any(flight_sql_type_prefix + 'CommandStatementUpdate', q)
}

// flight_descriptor_cmd is a FlightDescriptor of type CMD carrying `cmd`.
fn flight_descriptor_cmd(cmd []u8) []u8 {
	mut b := []u8{}
	flpb_uint(mut b, 1, 2)
	flpb_len(mut b, 2, cmd)
	return b
}

// flight_handshake_request is the one HandshakeRequest the client sends: the
// protocol version 0 is protobuf's default and so is not written; the payload
// is Flight's BasicAuth message (flight_sql.v's flight_auth), which a server
// on the header path ignores.
fn flight_handshake_request(payload []u8) []u8 {
	mut b := []u8{}
	if payload.len > 0 {
		flpb_len(mut b, 2, payload)
	}
	return b
}

// flight_ticket_message wraps ticket bytes as the Ticket message DoGet takes.
fn flight_ticket_message(ticket []u8) []u8 {
	mut b := []u8{}
	flpb_len(mut b, 1, ticket)
	return b
}

// ── responses ───────────────────────────────────────────────────────────────

struct FlightEndpoint {
	ticket    []u8
	locations []string
}

struct FlightInfo {
	schema        []u8
	endpoints     []FlightEndpoint
	total_records i64 = -1
}

fn flight_decode_endpoint(buf []u8) !FlightEndpoint {
	mut ticket := []u8{}
	mut locs := []string{}
	for f in flpb_fields(buf)! {
		if f.num == 1 && f.wire == 2 {
			for t in flpb_fields(f.data)! {
				if t.num == 1 && t.wire == 2 {
					ticket = t.data.clone()
				}
			}
		} else if f.num == 2 && f.wire == 2 {
			for l in flpb_fields(f.data)! {
				if l.num == 1 && l.wire == 2 {
					locs << l.data.bytestr()
				}
			}
		}
	}
	return FlightEndpoint{
		ticket:    ticket
		locations: locs
	}
}

fn flight_decode_info(buf []u8) !FlightInfo {
	mut schema := []u8{}
	mut eps := []FlightEndpoint{}
	mut total := i64(-1)
	for f in flpb_fields(buf)! {
		match f.num {
			1 {
				if f.wire == 2 {
					schema = f.data.clone()
				}
			}
			3 {
				if f.wire == 2 {
					eps << flight_decode_endpoint(f.data)!
				}
			}
			4 {
				if f.wire == 0 {
					total = i64(f.val)
				}
			}
			else {}
		}
	}
	return FlightInfo{
		schema:        schema
		endpoints:     eps
		total_records: total
	}
}

struct FlightData {
	data_header []u8
	data_body   []u8
}

fn flight_decode_data(buf []u8) !FlightData {
	mut h := []u8{}
	mut body := []u8{}
	for f in flpb_fields(buf)! {
		if f.wire != 2 {
			continue
		}
		if f.num == 2 {
			h = f.data.clone()
		} else if f.num == 1000 {
			body = f.data.clone()
		}
	}
	return FlightData{
		data_header: h
		data_body:   body
	}
}
