module cxnet

import code {
	NetHandle,
	ring2_builtin_register,
	ring2_impure_register,
	cap_guard,
	is_err_value,
	mk_err,
	net_close_id,
	net_h_connected,
	net_h_read_step,
	net_h_write,
	net_handle_id,
	net_mut_handle,
}
import cx
import encoding.base64

// flight_sql.v — the Arrow Flight SQL CLIENT, piece one (cx-private#1096;
// RULED: 1096-1 … 1096-5): GetFlightInfo(CommandStatementQuery) + DoGet(Ticket)
// + the Flight authentication exchange Dremio requires (basic credentials on
// the Handshake call's `authorization` header, answered by a bearer token
// that every later call carries).
//
//   [$flight-sql-query URL QUERY OPTS?] -> [rows [schema [field …] …] [row …] …]
//
//   URL   grpc://host:port | grpc+tcp://host:port | grpc+tls://host:port
//   OPTS  {username: password: token: read-deadline: verify:} — every key
//         optional. username+password run the Handshake; token is a bearer
//         token already held (sent as `authorization: Bearer <token>`);
//         read-deadline (ms, default 30000) bounds every read; verify
//         (default true) is the TLS certificate check of a grpc+tls dial.
//
// The answer is `$sql-query`'s shape (db_access.md §6) — `[rows [row [<col>
// value] …] …]` — with a leading `[schema [field name= type= nullable=] …]`,
// so an empty result still says what it would have held; each value is the
// TYPED scalar its Arrow column carries (flight_ipc.v), and a null is the
// column element with no value.
//
// The transport is this module's own HTTP/2 framing and HPACK (h2_frame.v,
// hpack.v) as libraries (RULED: 1096-3): ONE connection, one h2 stream per
// call (Handshake, GetFlightInfo, then DoGet per endpoint), the client's
// receive windows opened wide and topped up as DATA arrives so a large DoGet
// never stalls. The store's gRPC transport (cx-platform-store) keeps its
// CxStore-only paths; nothing is hoisted out of it (1096-3's follow-up).
//
// THE CAPABILITY is `net`, charged on the URL at the effect point before any
// dial (security.md §2.1's guard, as `$sql-open` charges a networked URL);
// the dial itself is net-dial-tcp / net-dial-tls, so the §4.5 SSRF guard and
// the deny set apply exactly as they do to any socket.
//
// ERRORS are db_access.md §6's three, because this is a data client:
//   CXER0108 E_ARG                         a missing URL or query
//   CXER0100 E_OPERAND_KIND                a URL, query or option of the wrong kind
//   CXER1101 E_STORE_BACKEND_UNREACHABLE   a URL that is not a Flight location, the
//                                          dial, a write, or a connection that closed
//                                          before the call's trailer (a DENIED dial —
//                                          CXER0271, CXER4504 — stays the network's)
//   CXER1120 E_FLIGHT_SQL                  everything at run time: a non-OK gRPC status
//                                          (the element carries grpc-status=N, the
//                                          backend's own code, as a db error carries
//                                          its state code), a malformed reply, an
//                                          Arrow type outside the mapped set

pub const flight_gated_prims = ['flight-sql-query', 'flight-sql-exec', 'flight-sql-catalog', 'flight-sql-connect',
	'flight-sql-begin', 'flight-sql-commit', 'flight-sql-rollback', 'flight-sql-close']

const flight_service = '/arrow.flight.protocol.FlightService/'
const flight_default_deadline_ms = i64(30000)
// the largest gRPC message the client accepts (a DoGet batch): 256 MiB.
const flight_max_message = 256 << 20
// the receive window the client advertises per stream and tops the connection
// up to: RFC 7540's maximum, 2^31-1.
const flight_window = u32(0x7fffffff)

// flight_ring2_register — the verb's purity class and its env-free
// dispatcher, called from net_ring2_register (this repository's family). Like
// `$sql-open` (cx-platform-db sql_register.v's FLAG), it charges `net` at its
// guard site and carries no security.md §2.1 mirror row: that table is
// NORMATIVE and CLOSED (RULED: tables-1a), and its row lands with the spec.
pub fn flight_ring2_register() {
	ring2_impure_register(flight_gated_prims)
	ring2_builtin_register(flight_stdlib_builtin, 'flight')
}

pub fn flight_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	return match name {
		'flight-sql-query' { flight_sql_query(args) }
		'flight-sql-exec' { flight_sql_exec(args) }
		'flight-sql-catalog' { flight_sql_catalog(args) }
		'flight-sql-connect' { flight_sql_connect(args) }
		'flight-sql-begin' { flight_sql_begin(args) }
		'flight-sql-commit' { flight_sql_end(args, 1) }
		'flight-sql-rollback' { flight_sql_end(args, 2) }
		'flight-sql-close' { flight_sql_close(args) }
		else { none }
	}
}

fn flight_err(msg string) cx.Node {
	return mk_err('cx-err:CXER1120', 'E_FLIGHT_SQL: ${msg}')
}

fn flight_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return v.string_value()
		}
	}
	return none
}

fn flight_opt_str(opts cx.Node, key string) ?string {
	if !opts.is_map_node() {
		return none
	}
	v := opts.map_get(key) or { return none }
	return flight_str(v)
}

// FlightTarget is a parsed Flight URL.
struct FlightTarget {
	tls  bool
	host string
	port int
}

fn flight_parse_url(url string) !FlightTarget {
	i := url.index('://') or { return error('`${url}` names no scheme — a Flight URL is grpc://, grpc+tcp:// or grpc+tls:// host:port') }
	scheme := url[..i]
	tls := match scheme {
		'grpc', 'grpc+tcp' { false }
		'grpc+tls' { true }
		else { return error('scheme `${scheme}` is not a Flight scheme (grpc, grpc+tcp, grpc+tls)') }
	}
	mut rest := url[i + 3..]
	if j := rest.index('/') {
		rest = rest[..j]
	}
	k := rest.last_index(':') or { return error('`${url}` names no port') }
	mut host := rest[..k]
	if host.starts_with('[') && host.ends_with(']') {
		host = host[1..host.len - 1]
	}
	port := rest[k + 1..].int()
	if host == '' || port <= 0 || port > 65535 {
		return error('`${url}` is not host:port')
	}
	return FlightTarget{
		tls:  tls
		host: host
		port: port
	}
}

// ── one HTTP/2 connection carrying the calls ────────────────────────────────

@[heap]
struct FlightConn {
mut:
	ch       &NetHandle = unsafe { nil }
	reader   H2FrameReader
	dec      HpackDecoder
	next_sid u32 = 1
	target   FlightTarget
	buf      []u8 = []u8{len: 65536}
	// a header block a HEADERS frame opened and CONTINUATION frames extend
	cont_sid   u32
	cont_block []u8
	cont_end   bool
	// the credential every call after the Handshake carries: an
	// `authorization` header value, and/or a token for `auth-token-bin`
	auth      string
	token_bin string
}

struct FlightCall {
mut:
	headers      map[string]string
	messages     [][]u8
	grpc_status  int = -1
	grpc_message string
	done         bool
	lpm          []u8 // gRPC length-prefixed bytes not yet a whole message
}

fn (mut c FlightConn) write(b []u8) ! {
	net_h_write(mut c.ch, b) or { return error('write: ${err.msg()}') }
}

fn (mut c FlightConn) open() ! {
	mut b := []u8{}
	b << h2_preface.bytes()
	b << h2_frame_encode(h2_settings_frame([
		H2Setting{h2_settings_enable_push, 0},
		H2Setting{h2_settings_initial_window_size, flight_window},
		H2Setting{h2_settings_max_frame_size, 1 << 14},
	]))
	// the connection window is only ever moved by WINDOW_UPDATE (RFC 7540 §6.9.2)
	b << h2_frame_encode(flight_window_update(0, flight_window - 65535))
	c.write(b)!
}

fn flight_window_update(sid u32, inc u32) H2Frame {
	return H2Frame{
		typ:       h2_window_update
		stream_id: sid
		payload:   [u8(inc >> 24) & 0x7f, u8(inc >> 16), u8(inc >> 8), u8(inc)]
	}
}

fn flight_lpm(msg []u8) []u8 {
	mut b := []u8{cap: 5 + msg.len}
	b << u8(0)
	n := u32(msg.len)
	b << u8(n >> 24)
	b << u8(n >> 16)
	b << u8(n >> 8)
	b << u8(n)
	b << msg
	return b
}

// call issues one gRPC call carrying one request message.
fn (mut c FlightConn) call(method string, msg []u8, auth string) !FlightCall {
	return c.call_msgs(method, [msg], auth)
}

// call_msgs issues one gRPC call on a fresh stream — its request messages in
// order, then END_STREAM (a client stream such as DoPut's sends several) —
// and reads until its trailer.
fn (mut c FlightConn) call_msgs(method string, msgs [][]u8, auth string) !FlightCall {
	sid := c.next_sid
	c.next_sid += 2
	mut hdrs := [
		HpackHeader{':method', 'POST'},
		HpackHeader{':scheme', if c.target.tls { 'https' } else { 'http' }},
		HpackHeader{':path', flight_service + method},
		HpackHeader{':authority', '${c.target.host}:${c.target.port}'},
		HpackHeader{'content-type', 'application/grpc'},
		HpackHeader{'te', 'trailers'},
		HpackHeader{'user-agent', 'cx-flight-sql'},
	]
	if auth != '' {
		hdrs << HpackHeader{'authorization', auth}
	}
	if c.token_bin != '' {
		hdrs << HpackHeader{'auth-token-bin', c.token_bin}
	}
	mut b := []u8{}
	b << h2_frame_encode(H2Frame{
		typ:       h2_headers
		flags:     h2_flag_end_headers
		stream_id: sid
		payload:   hpack_encode_header_list(hdrs)
	})
	mut body := []u8{}
	for m in msgs {
		body << flight_lpm(m)
	}
	// a request body larger than the peer's default frame size goes in pieces
	mut off := 0
	for {
		end := if off + 16384 < body.len { off + 16384 } else { body.len }
		b << h2_frame_encode(H2Frame{
			typ:       h2_data
			flags:     if end == body.len { h2_flag_end_stream } else { u8(0) }
			stream_id: sid
			payload:   body[off..end]
		})
		off = end
		if off >= body.len {
			break
		}
	}
	c.write(b)!
	mut res := FlightCall{}
	for !res.done {
		if !net_h_connected(c.ch) {
			return error('the connection closed before ${method} answered')
		}
		kind, n := net_h_read_step(mut c.ch, mut c.buf)
		if kind == .eof {
			return error('the server closed the connection before ${method}\'s trailer')
		}
		if kind == .timeout {
			return error('no answer to ${method} within the read deadline')
		}
		if n <= 0 {
			continue
		}
		c.reader.feed(c.buf[..n].clone())
		for {
			if c.reader.oversized_frame() {
				return error('the server sent a frame larger than ${h2_max_frame_size} bytes')
			}
			f := c.reader.next() or { break }
			c.frame(f, sid, mut res)!
		}
	}
	return res
}

fn (mut c FlightConn) frame(f H2Frame, sid u32, mut res FlightCall) ! {
	match f.typ {
		h2_settings {
			if !f.has_flag(h2_flag_ack) {
				c.write(h2_frame_encode(h2_settings_ack()))!
			}
		}
		h2_ping {
			if !f.has_flag(h2_flag_ack) {
				c.write(h2_frame_encode(H2Frame{
					typ:     h2_ping
					flags:   h2_flag_ack
					payload: f.payload
				}))!
			}
		}
		h2_goaway {
			code_ := if f.payload.len >= 8 {
				u32(f.payload[4]) << 24 | u32(f.payload[5]) << 16 | u32(f.payload[6]) << 8 | u32(f.payload[7])
			} else {
				u32(0)
			}
			if f.payload.len >= 4 {
				last := (u32(f.payload[0]) << 24 | u32(f.payload[1]) << 16 | u32(f.payload[2]) << 8 | u32(f.payload[3])) & 0x7fffffff
				if last >= sid && code_ == 0 {
					return // a graceful GOAWAY that still covers this stream
				}
			}
			return error('the server sent GOAWAY (error ${code_})')
		}
		h2_rst_stream {
			if f.stream_id == sid {
				ec := if f.payload.len >= 4 {
					u32(f.payload[0]) << 24 | u32(f.payload[1]) << 16 | u32(f.payload[2]) << 8 | u32(f.payload[3])
				} else {
					u32(0)
				}
				return error('the server reset the stream (error ${ec})')
			}
		}
		h2_headers, h2_continuation {
			mut payload := f.payload.clone()
			if f.typ == h2_headers {
				payload = flight_headers_fragment(f)!
				c.cont_sid = f.stream_id
				c.cont_block = []u8{}
				c.cont_end = f.has_flag(h2_flag_end_stream)
			} else if f.stream_id != c.cont_sid {
				return error('a CONTINUATION frame for stream ${f.stream_id} outside its header block')
			}
			c.cont_block << payload
			if c.cont_block.len > int(h2_max_header_list_size) {
				return error('a header block larger than ${h2_max_header_list_size} bytes')
			}
			if !f.has_flag(h2_flag_end_headers) {
				return
			}
			// HPACK state is the CONNECTION's: every block is decoded, in order
			hs := c.dec.decode(c.cont_block) or { return error('an HPACK block the decoder refused') }
			if c.cont_sid == sid {
				for h in hs {
					res.headers[h.name] = h.value
					if h.name == 'grpc-status' {
						res.grpc_status = h.value.int()
					} else if h.name == 'grpc-message' {
						res.grpc_message = h.value
					}
				}
				if c.cont_end || res.grpc_status >= 0 {
					res.done = res.grpc_status >= 0 || c.cont_end
				}
			}
		}
		h2_data {
			if f.payload.len > 0 {
				// hand the bytes back to both windows at once
				mut b := h2_frame_encode(flight_window_update(0, u32(f.payload.len)))
				if f.stream_id == sid && !f.has_flag(h2_flag_end_stream) {
					b << h2_frame_encode(flight_window_update(sid, u32(f.payload.len)))
				}
				c.write(b)!
			}
			if f.stream_id != sid {
				return
			}
			data := flight_data_fragment(f)!
			res.lpm << data
			for res.lpm.len >= 5 {
				if res.lpm[0] != 0 {
					return error('a compressed gRPC message — the client negotiates identity encoding only')
				}
				n := int(u32(res.lpm[1]) << 24 | u32(res.lpm[2]) << 16 | u32(res.lpm[3]) << 8 | u32(res.lpm[4]))
				if n < 0 || n > flight_max_message {
					return error('a gRPC message of ${n} bytes (the client takes at most ${flight_max_message})')
				}
				if res.lpm.len < 5 + n {
					break
				}
				res.messages << res.lpm[5..5 + n].clone()
				res.lpm = res.lpm[5 + n..].clone()
			}
			if f.has_flag(h2_flag_end_stream) {
				res.done = true
			}
		}
		else {}
	}
}

// flight_headers_fragment strips a HEADERS frame's padding and priority fields.
fn flight_headers_fragment(f H2Frame) ![]u8 {
	mut p := f.payload.clone()
	mut pad := 0
	if f.has_flag(h2_flag_padded) {
		if p.len < 1 {
			return error('a padded HEADERS frame with no pad length')
		}
		pad = int(p[0])
		p = p[1..].clone()
	}
	if f.has_flag(h2_flag_priority) {
		if p.len < 5 {
			return error('a HEADERS frame too short for its priority fields')
		}
		p = p[5..].clone()
	}
	if pad > p.len {
		return error('a HEADERS frame whose padding exceeds it')
	}
	return p[..p.len - pad].clone()
}

fn flight_data_fragment(f H2Frame) ![]u8 {
	if !f.has_flag(h2_flag_padded) {
		return f.payload
	}
	if f.payload.len < 1 || int(f.payload[0]) >= f.payload.len {
		return error('a padded DATA frame whose padding exceeds it')
	}
	return f.payload[1..f.payload.len - int(f.payload[0])].clone()
}

// flight_status_err is a call's non-OK gRPC status as the db error it is.
fn flight_status_err(method string, r FlightCall) cx.Node {
	msg := if r.grpc_message != '' { ': ' + r.grpc_message } else { '' }
	return code.mk_err_attrs('cx-err:CXER1120', 'E_FLIGHT_SQL: ${method}: gRPC status ${r.grpc_status}${msg}',
		[cx.Attribute{
		name:  'grpc-status'
		value: cx.sv_of(i64(r.grpc_status))
	}])
}

// ── the verbs ───────────────────────────────────────────────────────────────

// FlightDial is one dialed, opened connection — or the err the dial answered.
struct FlightDial {
mut:
	c    &FlightConn = unsafe { nil }
	conn cx.Node
	err  cx.Node
	ok   bool
	// a SESSION's connection (flight_session.v) outlives the call: close()
	// leaves it to `$flight-sql-close`
	session bool
	txn     []u8 // the session's open transaction id, empty when none
}

fn (d FlightDial) close() {
	if d.ok && !d.session {
		if id := net_handle_id(d.conn) {
			net_close_id(id)
		}
	}
}

fn flight_deadline(opts cx.Node) i64 {
	if v := opts.map_get('read-deadline') {
		if v.is_scalar_node() && v.scalar_value().is_int() {
			return v.scalar_value().int_value()
		}
	}
	return flight_default_deadline_ms
}

// flight_dial parses `url`, dials it through net's own dial (the §4.5 guard and
// the deny set apply) and opens the HTTP/2 connection. The capability is the
// CALLER's to charge, before this.
fn flight_dial(verb string, url string, opts cx.Node) FlightDial {
	target := flight_parse_url(url) or {
		return FlightDial{
			err: mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: ${verb} ${err.msg()}')
		}
	}
	mut dopts := [cx.mk_entry('read-deadline', cx.mk_int(flight_deadline(opts)))]
	if v := opts.map_get('verify') {
		dopts << cx.mk_entry('tls', cx.mk_map([cx.mk_entry('verify', v)]))
	}
	dial := if target.tls { 'net-dial-tls' } else { 'net-dial-tcp' }
	conn := net_dial_impl(dial, [
		cx.mk_string('${if target.tls { 'tls' } else { 'tcp' }}://${net_join_host(target.host)}:${target.port}'),
		cx.mk_map(dopts),
	])
	if is_err_value(conn) {
		// the dial's refusal: a denial (the capability, the §4.5 deny set)
		// stays the network's own answer; a connect that failed is db_access.md
		// §6's CXER1101, the net message carried through
		ecode := if conn.is_element() { code.http_attr(conn.element(), 'code') or { '' } } else { '' }
		if ecode in ['cx-err:CXER0271', 'cx-err:CXER4504'] {
			return FlightDial{
				err: conn // E_CAP_DENIED, E_NET_FORBIDDEN_ADDRESS (net.md §4.5)
			}
		}
		emsg := if conn.is_element() { code.http_attr(conn.element(), 'message') or { ecode } } else { ecode }
		return FlightDial{
			err: mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: ${verb} ${url}: ${emsg}')
		}
	}
	ch := net_mut_handle(conn) or {
		return FlightDial{
			err: mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: ${verb} ${url}: no connection handle')
		}
	}
	mut c := &FlightConn{
		ch:     ch
		dec:    new_hpack_decoder(4096)
		target: target
	}
	hpack_huffman_init()
	mut d := FlightDial{
		c:    c
		conn: conn
		ok:   true
	}
	c.open() or {
		d.close()
		return FlightDial{
			err: mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: ${verb} ${url}: ${err.msg()}')
		}
	}
	return d
}

fn flight_unreachable(verb string, url string, msg string) cx.Node {
	return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: ${verb} ${url}: ${msg}')
}

// flight_open checks a verb's (URL, string, opts?) operands, charges `net` on
// the URL at the effect point (security.md §2.1, as `$sql-open` charges a
// networked URL), dials, and runs the authentication exchange.
fn flight_open(verb string, args []cx.Node, second string) (FlightDial, string, string, cx.Node) {
	mut d := FlightDial{}
	if args.len < 2 {
		d.err = mk_err('cx-err:CXER0108', 'E_ARG: ${verb} expects (\$url, \$${second}, \$opts?)')
		return d, '', '', cx.mk_empty_map()
	}
	if sid := flight_handle_of(args[0]) {
		// a [flight-sql] SESSION (flight_session.v): its connection, credential
		// and open transaction; the authority was taken at its connect
		val := flight_str(args[1]) or {
			d.err = mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: ${verb}\'s ${second} is a string')
			return d, '', '', cx.mk_empty_map()
		}
		opts := if args.len > 2 { args[2] } else { cx.mk_empty_map() }
		if !opts.is_map_node() {
			d.err = mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: ${verb}\'s options are a map {params: …}')
			return d, '', '', cx.mk_empty_map()
		}
		sess := flight_session_get(sid) or {
			d.err = flight_err('unknown flight-sql session ${sid} — closed, or never connected')
			return d, '', '', opts
		}
		return FlightDial{
			c:       sess.d.c
			conn:    sess.d.conn
			ok:      true
			session: true
			txn:     sess.txn.clone()
		}, sess.url, val, opts
	}
	url := flight_str(args[0]) or {
		d.err = mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: ${verb}\'s URL is a string — grpc://host:port, grpc+tls://host:port — or a [flight-sql] session')
		return d, '', '', cx.mk_empty_map()
	}
	val := flight_str(args[1]) or {
		d.err = mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: ${verb}\'s ${second} is a string')
		return d, '', '', cx.mk_empty_map()
	}
	opts := if args.len > 2 { args[2] } else { cx.mk_empty_map() }
	if !opts.is_map_node() {
		d.err = mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: ${verb}\'s options are a map {username: password: token: read-deadline: verify: …}')
		return d, '', '', cx.mk_empty_map()
	}
	if g := cap_guard('net', url) {
		d.err = g
		return d, '', '', opts
	}
	d = flight_dial(verb, url, opts)
	if !d.ok {
		return d, url, val, opts
	}
	auth, aerr, aok := flight_auth(mut d.c, verb, url, opts)
	if !aok {
		d.close()
		return FlightDial{
			err: aerr
		}, url, val, opts
	}
	d.c.auth = auth
	return d, url, val, opts
}

// flight_basic_auth is Flight's BasicAuth message { username = 2; password = 3 }.
fn flight_basic_auth(user string, pass string) []u8 {
	mut b := []u8{}
	flpb_len(mut b, 2, user.bytes())
	flpb_len(mut b, 3, pass.bytes())
	return b
}

// flight_auth runs the authentication exchange and answers the header every
// later call carries. `token` is a bearer already held. `username` and
// `password` run the Handshake on BOTH of Flight's paths at once: the
// `authorization: Basic …` header Dremio reads, and the BasicAuth message in
// the HandshakeRequest payload Arrow's own servers read. The server's answer
// says which it took — an `authorization` response header (a bearer) is
// carried as `authorization`; a HandshakeResponse payload (a token) rides the
// `auth-token-bin` header, gRPC's binary metadata, base64 on the wire.
fn flight_auth(mut c FlightConn, verb string, url string, opts cx.Node) (string, cx.Node, bool) {
	mut auth := ''
	if tok := flight_opt_str(opts, 'token') {
		auth = 'Bearer ${tok}'
	}
	user := flight_opt_str(opts, 'username') or { return auth, cx.mk_null(), true }
	pass := flight_opt_str(opts, 'password') or { '' }
	basic := 'Basic ' + base64.encode_str('${user}:${pass}')
	hs := c.call('Handshake', flight_handshake_request(flight_basic_auth(user, pass)), basic) or {
		return '', flight_unreachable(verb, url, err.msg()), false
	}
	if hs.grpc_status != 0 {
		return '', flight_status_err('Handshake', hs), false
	}
	if bearer := hs.headers['authorization'] {
		if bearer != '' {
			return bearer, cx.mk_null(), true
		}
	}
	for m in hs.messages {
		for f in flpb_fields(m) or { []FlPbField{} } {
			if f.num == 2 && f.wire == 2 && f.data.len > 0 {
				c.token_bin = base64.encode(f.data)
				return '', cx.mk_null(), true
			}
		}
	}
	return '', flight_err('Handshake: the server answered neither an `authorization` header nor a token payload — no credential to carry'),
		false
}

fn flight_sql_query(args []cx.Node) cx.Node {
	mut d, url, query, opts := flight_open('flight-sql-query', args, 'query')
	if !d.ok {
		return d.err
	}
	defer {
		d.close()
	}
	if params := flight_params(opts) {
		// a statement with parameters is a PREPARED statement (§1a): created,
		// its parameters bound by DoPut, queried, and closed — in this call
		mut ps := flight_prepare(mut d.c, 'flight-sql-query', url, query, params, d.txn)
		if !ps.ok {
			return ps.err
		}
		put, berr, bok := flight_bind(mut d.c, 'flight-sql-query', url, 'CommandPreparedStatementQuery',
			ps, params)
		if !bok {
			flight_close_prepared(mut d.c, ps.handle)
			return berr
		}
		h := flight_rebound(put, ps.handle)
		r := flight_rows(mut d.c, 'flight-sql-query', url, flight_any(flight_sql_type_prefix +
			'CommandPreparedStatementQuery', flight_handle_msg(h)), opts)
		flight_close_prepared(mut d.c, h)
		return r
	}
	return flight_rows(mut d.c, 'flight-sql-query', url, flight_statement_query_txn(query, d.txn), opts)
}

// flight_params reads OPTS `params:` — a sequence or array of the statement's
// parameter values, in order.
fn flight_params(opts cx.Node) ?[]cx.Node {
	v := opts.map_get('params') or { return none }
	return flight_items(v)
}

// flight_items reads one value or a sequence / array of them — a `(…)` literal
// arrives at run time as the `__cx_seq__` carrier element, which arg_items
// reads as every sequence reader does.
fn flight_items(v cx.Node) []cx.Node {
	if v.is_scalar_node() {
		return [v]
	}
	if items := code.arg_items(v) {
		return items
	}
	return [v]
}

fn flight_handle_msg(handle []u8) []u8 {
	mut m := []u8{}
	flpb_len(mut m, 1, handle)
	return m
}

// flight_action runs one DoAction — Action { string type = 1; bytes body = 2; }
// — and answers its Result bodies (Result { bytes body = 1; }).
fn flight_action(mut c FlightConn, typ string, body []u8) !([][]u8, FlightCall) {
	mut a := []u8{}
	flpb_len(mut a, 1, typ.bytes())
	flpb_len(mut a, 2, body)
	r := c.call('DoAction', a, c.auth)!
	mut out := [][]u8{}
	for m in r.messages {
		for f in flpb_fields(m)! {
			if f.num == 1 && f.wire == 2 {
				out << f.data
			}
		}
	}
	return out, r
}

// flight_any_value unwraps google.protobuf.Any to its value bytes.
fn flight_any_value(b []u8) ![]u8 {
	for f in flpb_fields(b)! {
		if f.num == 2 && f.wire == 2 {
			return f.data
		}
	}
	return []u8{}
}

struct FlightPrepared {
mut:
	handle []u8
	pcols  []ArrowCol
	err    cx.Node
	ok     bool
}

// flight_prepare creates a prepared statement (CreatePreparedStatement:
// ActionCreatePreparedStatementRequest { query = 1 } → Result(Any(
// ActionCreatePreparedStatementResult { handle = 1; dataset_schema = 2;
// parameter_schema = 3 }))) and answers its handle and parameter columns —
// typed as the server's parameter schema types them, or, where the server
// declares none, as each value's own CX type maps (§2).
fn flight_prepare(mut c FlightConn, verb string, url string, query string, params []cx.Node, txn []u8) FlightPrepared {
	mut req := []u8{}
	flpb_len(mut req, 1, query.bytes())
	if txn.len > 0 {
		flpb_len(mut req, 2, txn)
	}
	bodies, r := flight_action(mut c, 'CreatePreparedStatement', flight_any(flight_sql_type_prefix +
		'ActionCreatePreparedStatementRequest', req)) or {
		return FlightPrepared{
			err: flight_unreachable(verb, url, err.msg())
		}
	}
	if r.grpc_status != 0 {
		return FlightPrepared{
			err: flight_status_err('CreatePreparedStatement', r)
		}
	}
	if bodies.len == 0 {
		return FlightPrepared{
			err: flight_err('CreatePreparedStatement answered no result')
		}
	}
	mut handle := []u8{}
	mut pschema := []u8{}
	res := flight_any_value(bodies[0]) or { return FlightPrepared{
		err: flight_err('CreatePreparedStatement: ${err.msg()}')
	} }
	for f in flpb_fields(res) or { return FlightPrepared{
		err: flight_err('CreatePreparedStatement: ${err.msg()}')
	} } {
		if f.wire != 2 {
			continue
		}
		if f.num == 1 {
			handle = f.data.clone()
		} else if f.num == 3 {
			pschema = f.data.clone()
		}
	}
	mut pcols := arrow_schema_of_ipc(pschema) or {
		flight_close_prepared(mut c, handle)
		return FlightPrepared{
			err: flight_err('the parameter schema: ${err.msg()}')
		}
	}
	if pcols.len == 0 {
		for i, v in params {
			pcols << ArrowCol{
				name:     'p${i + 1}'
				nullable: true
				kind:     arrow_kind_of_value(v)
			}
		}
	}
	if pcols.len != params.len {
		flight_close_prepared(mut c, handle)
		return FlightPrepared{
			err: mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: ${verb}: the statement takes ${pcols.len} parameter(s); params: holds ${params.len}')
		}
	}
	return FlightPrepared{
		handle: handle
		pcols:  pcols
		ok:     true
	}
}

// flight_bind sends the parameters: one DoPut whose descriptor carries `cmd`
// (CommandPreparedStatementQuery binds them for a later GetFlightInfo;
// CommandPreparedStatementUpdate executes the statement with them) and whose
// stream is the parameter Schema and ONE RecordBatch row (flight_ipc_write.v),
// each value encoded as the parameter column's kind.
fn flight_bind(mut c FlightConn, verb string, url string, cmd string, ps FlightPrepared, params []cx.Node) (FlightCall, cx.Node, bool) {
	meta, body := arrow_write_batch(ps.pcols, params) or {
		return FlightCall{}, mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: ${verb}: ${err.msg()}'), false
	}
	mut first := []u8{}
	flpb_len(mut first, 1, flight_descriptor_cmd(flight_any(flight_sql_type_prefix + cmd,
		flight_handle_msg(ps.handle))))
	flpb_len(mut first, 2, arrow_write_schema(ps.pcols))
	mut batch := []u8{}
	flpb_len(mut batch, 2, meta)
	flpb_len(mut batch, 1000, body)
	put := c.call_msgs('DoPut', [first, batch], c.auth) or {
		return FlightCall{}, flight_unreachable(verb, url, err.msg()), false
	}
	if put.grpc_status != 0 {
		return put, flight_status_err('DoPut', put), false
	}
	return put, cx.mk_null(), true
}

// flight_rebound reads a DoPutPreparedStatementResult { handle = 1 } off a
// query binding's PutResult: a server that answers a NEW handle wants it used.
fn flight_rebound(put FlightCall, handle []u8) []u8 {
	mut h := handle.clone()
	for m in put.messages {
		for pr in flpb_fields(m) or { []FlPbField{} } {
			if pr.num == 1 && pr.wire == 2 {
				for f in flpb_fields(pr.data) or { []FlPbField{} } {
					if f.num == 1 && f.wire == 2 && f.data.len > 0 {
						h = f.data.clone()
					}
				}
			}
		}
	}
	return h
}

// flight_close_prepared releases a prepared statement (ClosePreparedStatement:
// ActionClosePreparedStatementRequest { handle = 1 }). Its answer is not read:
// the call's own answer is already decided, and a server that has already
// dropped the handle is not an error of the statement's.
fn flight_close_prepared(mut c FlightConn, handle []u8) {
	if handle.len == 0 {
		return
	}
	flight_action(mut c, 'ClosePreparedStatement', flight_any(flight_sql_type_prefix +
		'ActionClosePreparedStatementRequest', flight_handle_msg(handle))) or {}
}

// flight_sql_exec — `[$flight-sql-exec URL SQL OPTS?] -> [result changes=N]`,
// `$sql-exec`'s answer: DoPut with a CMD descriptor carrying
// CommandStatementUpdate, answered by one PutResult whose app_metadata is a
// DoPutUpdateResult { int64 record_count = 1 }. The put carries the
// descriptor and no batch — the statement is the whole request.
fn flight_sql_exec(args []cx.Node) cx.Node {
	mut d, url, stmt, opts := flight_open('flight-sql-exec', args, 'sql')
	if !d.ok {
		return d.err
	}
	defer {
		d.close()
	}
	mut r := FlightCall{}
	if params := flight_params(opts) {
		// a statement with parameters: prepared, then executed by the DoPut of
		// CommandPreparedStatementUpdate that carries them, and closed
		mut ps := flight_prepare(mut d.c, 'flight-sql-exec', url, stmt, params, d.txn)
		if !ps.ok {
			return ps.err
		}
		put, berr, bok := flight_bind(mut d.c, 'flight-sql-exec', url, 'CommandPreparedStatementUpdate',
			ps, params)
		flight_close_prepared(mut d.c, ps.handle)
		if !bok {
			return berr
		}
		r = put
	} else {
		mut fd := []u8{}
		flpb_len(mut fd, 1, flight_descriptor_cmd(flight_statement_update_txn(stmt, d.txn)))
		r = d.c.call('DoPut', fd, d.c.auth) or {
			return flight_unreachable('flight-sql-exec', url, err.msg())
		}
	}
	if r.grpc_status != 0 {
		return flight_status_err('DoPut', r)
	}
	mut changes := i64(-1)
	for m in r.messages {
		for pr in flpb_fields(m) or { return flight_err('DoPut: ${err.msg()}') } {
			if pr.num == 1 && pr.wire == 2 {
				for u in flpb_fields(pr.data) or { return flight_err('DoPut: ${err.msg()}') } {
					if u.num == 1 && u.wire == 0 {
						changes = i64(u.val)
					}
				}
			}
		}
	}
	if changes < 0 {
		return flight_err('DoPut answered no DoPutUpdateResult — the statement\'s record count is unknown')
	}
	return cx.mk_element(cx.Element{
		name:  'result'
		attrs: [cx.Attribute{
			name:  'changes'
			value: cx.sv_of(changes)
		}]
	})
}

// flight_sql_catalog — `[$flight-sql-catalog URL WHAT OPTS?]`, the catalog
// metadata Flight SQL serves through the same GetFlightInfo + DoGet as a
// statement: WHAT is `catalogs` (CommandGetCatalogs), `schemas`
// (CommandGetDbSchemas: OPTS catalog:, schema-pattern:) or `tables`
// (CommandGetTables: catalog:, schema-pattern:, table-pattern:, table-types:
// a sequence of strings). The answer is the rows of the command's fixed
// schema (FlightSql.proto), utf8 columns all — `[rows [schema …] [row …] …]`.
// (CommandGetSqlInfo answers a dense-union value column, outside arrow.v's
// type set, so it is not a WHAT here.)
fn flight_sql_catalog(args []cx.Node) cx.Node {
	if args.len >= 2 {
		if w := flight_str(args[1]) {
			if w !in ['catalogs', 'schemas', 'tables'] {
				return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: flight-sql-catalog\'s WHAT is `catalogs`, `schemas` or `tables`, not `${w}`')
			}
		}
	}
	mut d, url, what, opts := flight_open('flight-sql-catalog', args, 'what')
	if !d.ok {
		return d.err
	}
	defer {
		d.close()
	}
	mut cmd := []u8{}
	match what {
		'catalogs' {
			cmd = flight_any(flight_sql_type_prefix + 'CommandGetCatalogs', []u8{})
		}
		'schemas' {
			mut m := []u8{}
			if v := flight_opt_str(opts, 'catalog') {
				flpb_len(mut m, 1, v.bytes())
			}
			if v := flight_opt_str(opts, 'schema-pattern') {
				flpb_len(mut m, 2, v.bytes())
			}
			cmd = flight_any(flight_sql_type_prefix + 'CommandGetDbSchemas', m)
		}
		else {
			mut m := []u8{}
			if v := flight_opt_str(opts, 'catalog') {
				flpb_len(mut m, 1, v.bytes())
			}
			if v := flight_opt_str(opts, 'schema-pattern') {
				flpb_len(mut m, 2, v.bytes())
			}
			if v := flight_opt_str(opts, 'table-pattern') {
				flpb_len(mut m, 3, v.bytes())
			}
			if tt := opts.map_get('table-types') {
				for t in flight_strings(tt) {
					flpb_len(mut m, 4, t.bytes())
				}
			}
			cmd = flight_any(flight_sql_type_prefix + 'CommandGetTables', m)
		}
	}
	return flight_rows(mut d.c, 'flight-sql-catalog', url, cmd, opts)
}

// flight_strings reads a string or a sequence/array of strings.
fn flight_strings(n cx.Node) []string {
	mut out := []string{}
	for it in flight_items(n) {
		if s := flight_str(it) {
			out << s
		}
	}
	return out
}

// flight_rows runs GetFlightInfo on `cmd` and DoGet on every endpoint, and
// answers the rows. An endpoint naming no location, this server, or Flight's
// reuse-connection URI is read on this connection; one at ANOTHER location is
// dialed there (its URL charged `net` like the first), under the same
// credential, and read on that connection.
fn flight_rows(mut c FlightConn, verb string, url string, cmd []u8, opts cx.Node) cx.Node {
	gi := c.call('GetFlightInfo', flight_descriptor_cmd(cmd), c.auth) or {
		return flight_unreachable(verb, url, err.msg())
	}
	if gi.grpc_status != 0 {
		return flight_status_err('GetFlightInfo', gi)
	}
	if gi.messages.len != 1 {
		return flight_err('GetFlightInfo answered ${gi.messages.len} messages; a FlightInfo is one')
	}
	info := flight_decode_info(gi.messages[0]) or { return flight_err('GetFlightInfo: ${err.msg()}') }
	mut cols := arrow_schema_of_ipc(info.schema) or { return flight_err('the FlightInfo schema: ${err.msg()}') }
	mut have_schema := info.schema.len > 0
	mut rows := []cx.Node{}
	for ep in info.endpoints {
		mut here := ep.locations.len == 0
		for loc in ep.locations {
			if loc == url || loc.starts_with('arrow-flight-reuse-connection:') {
				here = true
			}
		}
		mut dg := FlightCall{}
		if here {
			dg = c.call('DoGet', flight_ticket_message(ep.ticket), c.auth) or {
				return flight_unreachable(verb, url, err.msg())
			}
		} else {
			loc := ep.locations[0]
			if g := cap_guard('net', loc) {
				return g
			}
			mut od := flight_dial(verb, loc, opts)
			if !od.ok {
				return od.err
			}
			od.c.auth = c.auth
			od.c.token_bin = c.token_bin
			dg = od.c.call('DoGet', flight_ticket_message(ep.ticket), c.auth) or {
				od.close()
				return flight_unreachable(verb, loc, err.msg())
			}
			od.close()
		}
		if dg.grpc_status != 0 {
			return flight_status_err('DoGet', dg)
		}
		for m in dg.messages {
			fd := flight_decode_data(m) or { return flight_err('DoGet: ${err.msg()}') }
			if fd.data_header.len == 0 {
				continue // app_metadata only
			}
			am := arrow_parse_message(fd.data_header) or { return flight_err('DoGet: ${err.msg()}') }
			if am.hdr_type == arrow_hdr_schema {
				cols = arrow_schema_cols(am) or { return flight_err('DoGet schema: ${err.msg()}') }
				have_schema = true
				continue
			}
			if !have_schema {
				return flight_err('DoGet: a record batch before any schema')
			}
			rows << arrow_batch_rows(cols, am, fd.data_body) or { return flight_err('DoGet: ${err.msg()}') }
		}
	}
	mut items := []cx.Node{cap: rows.len + 1}
	mut fields := []cx.Node{cap: cols.len}
	for col in cols {
		fields << cx.mk_element(cx.Element{
			name:  'field'
			attrs: [
				cx.Attribute{
					name:  'name'
					value: cx.sv_of(col.name)
				},
				cx.Attribute{
					name:  'type'
					value: cx.sv_of(col.kind)
				},
				cx.Attribute{
					name:  'nullable'
					value: cx.sv_of(col.nullable)
				},
			]
		})
	}
	items << cx.mk_element(cx.Element{
		name:  'schema'
		items: fields
	})
	items << rows
	return cx.mk_element(cx.Element{
		name:  'rows'
		items: items
	})
}

fn net_join_host(h string) string {
	return if h.contains(':') { '[${h}]' } else { h }
}
