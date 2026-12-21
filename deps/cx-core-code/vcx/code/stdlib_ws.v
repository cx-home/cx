module code

import cx
import encoding.base64

// stdlib_ws.v — the V backing for `cx-stdlib/ws`, the Ring 1 PURE WebSocket
// frame codec (spec/03-approved/stdlib/ws.md; issue #1086/#1461, RULED: INT-17,
// INT-19, 1430-e).
//
// Eleven primitives, eleven pure. A frame is self-describing and
// self-delimiting, so `decode` answers exactly what `encode` consumed plus the
// octet count it took — which is what lets a caller read a byte stream
// incrementally as a VALUE rather than through a handle, and what keeps a
// module with no connection honest about where a frame ends.
//
// IT IS NOT THE HANDSHAKE AND IT IS NOT A CONNECTION. The upgrade exchange is
// `cx-platform/http` §3.7's; the ONE value that exchange computes lives here as
// `accept`, over `crypto_sha1_sum` and `base64` — never a second digest and
// never a second encoder.
//
// Every bound is checked against the DECLARED length and before the buffer is
// read, which is the only order that makes a bound worth having: a frame header
// may declare 2^63-1 octets, and a reader that believed it would allocate
// before it counted.
//
// Band CXER6900–CXER6999 (governance.md §9.6), allocated 6900–6911.

const ws_e_frame = '6900' // E_WS_FRAME_INVALID
const ws_e_opcode = '6901' // E_WS_OPCODE
const ws_e_truncated = '6902' // E_WS_TRUNCATED
const ws_e_length = '6903' // E_WS_LENGTH
const ws_e_mask = '6904' // E_WS_MASK
const ws_e_control = '6905' // E_WS_CONTROL_INVALID
const ws_e_fragment = '6906' // E_WS_FRAGMENT
const ws_e_text = '6907' // E_WS_TEXT_INVALID
const ws_e_close = '6908' // E_WS_CLOSE_INVALID
const ws_e_reserved = '6909' // E_WS_RESERVED_BITS
const ws_e_message = '6910' // E_WS_MESSAGE_BOUND
const ws_e_key = '6911' // E_WS_HANDSHAKE_KEY

// ── §5: every bound is a ceiling a caller lowers and may not raise.
const ws_max_payload_bytes = 16777216 // 16 MiB
const ws_max_message_bytes = 67108864 // 64 MiB
const ws_max_fragments = 1024
const ws_max_frames = 4096
const ws_control_payload_max = 125

// The RFC 6455 §1.3 GUID, and it is the protocol's rather than a choice.
const ws_guid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'

// ── error plumbing ───────────────────────────────────────────────────────────

fn ws_fail(ecode string, msg string) IError {
	return error('${ecode}|${msg}')
}

fn ws_err_of(e IError) cx.Node {
	m := e.msg()
	idx := m.index('|') or { return mk_err('cx-err:CXER${ws_e_frame}', m) }
	return mk_err('cx-err:CXER${m[..idx]}', m[idx + 1..])
}

// ── node helpers ─────────────────────────────────────────────────────────────

fn ws_a(name string, v string) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(v)
	}
}

fn ws_a_atom(name string, v string) cx.Attribute {
	return cx.Attribute{
		name:      name
		value:     cx.sv_string(v)
		has_dtype: true
		dtype:     .atom_type
	}
}

fn ws_a_bool(name string, v bool) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_bool(v)
	}
}

fn ws_a_int(name string, v i64) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_int(v)
	}
}

fn ws_el(name string, attrs []cx.Attribute, items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  name
		attrs: attrs
		items: items
	})
}

fn ws_map_get(n cx.Node, key string) ?cx.Node {
	if !n.is_map_node() {
		return none
	}
	for entry in n.map_entries() {
		if !entry.is_decl() && entry.key_image_is(key) {
			return entry.value
		}
	}
	return none
}

fn ws_text(n cx.Node) string {
	match n.kind() {
		.scalar_node { return cx.scalar_value_str_public(n.scalar_value()) }
		.text_node { return n.text_node().value }
		else { return '' }
	}
}

// ws_opt_negotiated_rsv reads the reserved bits an extension negotiated in the
// handshake. Its DEFAULT is zero — nothing negotiated — and its ceiling is the
// three bits the frame header carries; a bound's default and a bound's ceiling
// are the same number for every OTHER key here and are not for this one.
fn ws_opt_negotiated_rsv(opts cx.Node) !u8 {
	v := ws_map_get(opts, 'rsv-negotiated') or { return u8(0) }
	if !(v.is_scalar_node() && v.scalar_value().is_int()) {
		return ws_fail(ws_e_reserved, 'ws: rsv-negotiated is an integer of the three reserved bits')
	}
	n := int(v.scalar_value().int_value())
	if n < 0 || n > 7 {
		return ws_fail(ws_e_reserved, 'ws: rsv-negotiated=${n} is outside the three reserved bits')
	}
	return u8(n)
}

fn ws_opt_bound(opts cx.Node, key string, ceiling int, ecode string) !int {
	v := ws_map_get(opts, key) or { return ceiling }
	if !(v.is_scalar_node() && v.scalar_value().is_int()) {
		return ws_fail(ecode, 'ws: the ${key} bound must be an integer')
	}
	n := int(v.scalar_value().int_value())
	if n < 0 {
		return ws_fail(ecode, 'ws: the ${key} bound may not be negative')
	}
	if n > ceiling {
		return ws_fail(ecode, 'ws: ${key}=${n} raises the bound above its ceiling ${ceiling}; a bound is a ceiling a caller lowers and never raises')
	}
	return n
}

fn ws_opt_atom(opts cx.Node, key string) string {
	v := ws_map_get(opts, key) or { return '' }
	s := ws_text(v)
	if s.starts_with(':') {
		return s[1..]
	}
	return s
}

// ws_child_bytes reads an element's `[payload …]` child as raw octets. A string
// item and a bytes item both carry a string ScalarValue, so a caller may write
// either and the codec reads the same octets.
fn ws_child_bytes(el cx.Element, name string) []u8 {
	for c in el.items {
		if c.is_element() && c.element_head().name == name {
			ce := c.element()
			mut out := []u8{}
			for it in ce.items {
				// cx-core-code#77: a bytes item is its image decoded.
				out << ws_bytes_of(it) or { ws_text(it).bytes() }
			}
			return out
		}
	}
	return []u8{}
}

fn ws_has_child(el cx.Element, name string) bool {
	for c in el.items {
		if c.is_element() && c.element_head().name == name {
			return true
		}
	}
	return false
}

fn ws_bytes_of(n cx.Node) ?[]u8 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_octets(n, v)
		}
	}
	if n.is_text_node() {
		return n.text_node().value.bytes()
	}
	return none
}

// ── opcodes, a CLOSED set of six ─────────────────────────────────────────────

fn ws_opcode_name(n u8) ?string {
	return match n {
		0 { 'continuation' }
		1 { 'text' }
		2 { 'binary' }
		8 { 'close' }
		9 { 'ping' }
		10 { 'pong' }
		else { none }
	}
}

fn ws_opcode_num(s0 string) ?u8 {
	mut s := s0
	if s.starts_with(':') {
		s = s[1..]
	}
	return match s {
		'continuation' { u8(0) }
		'text' { u8(1) }
		'binary' { u8(2) }
		'close' { u8(8) }
		'ping' { u8(9) }
		'pong' { u8(10) }
		else { none }
	}
}

fn ws_is_control(op u8) bool {
	return op >= 8
}

fn ws_hex(b []u8) string {
	digits := '0123456789abcdef'
	mut out := []u8{cap: b.len * 2}
	for x in b {
		out << digits[x >> 4]
		out << digits[x & 0x0f]
	}
	return out.bytestr()
}

fn ws_unhex(s string) ?[]u8 {
	if s.len % 2 != 0 {
		return none
	}
	mut out := []u8{cap: s.len / 2}
	for i := 0; i < s.len; i += 2 {
		hi := ws_hex_digit(s[i]) or { return none }
		lo := ws_hex_digit(s[i + 1]) or { return none }
		out << u8(hi * 16 + lo)
	}
	return out
}

fn ws_hex_digit(c u8) ?int {
	if c >= `0` && c <= `9` {
		return int(c - `0`)
	}
	if c >= `a` && c <= `f` {
		return int(c - `a`) + 10
	}
	if c >= `A` && c <= `F` {
		return int(c - `A`) + 10
	}
	return none
}

// ── the masking transform (§2.2) ─────────────────────────────────────────────
//
// XOR with the four-octet key repeating. It is its own inverse, which is why it
// is a def rather than a detail hidden inside decode: a caller can state the
// property and a reader can check it.

fn ws_mask_bytes(payload []u8, key []u8) ![]u8 {
	if key.len != 4 {
		return ws_fail(ws_e_mask, 'ws: a masking key is four octets and this one is ${key.len}')
	}
	mut out := []u8{cap: payload.len}
	for i, b in payload {
		out << b ^ key[i % 4]
	}
	return out
}

// ── decode (§2.1) ────────────────────────────────────────────────────────────

struct WsFrame {
mut:
	fin      bool
	rsv      u8
	opcode   u8
	masked   bool
	key      []u8
	payload  []u8
	consumed int
}

// ws_decode_at reads ONE frame starting at `off`. `truncated` distinguishes the
// two readings of the same short buffer: CXER6902 when it is all there is, and
// a [remainder] when more is coming (§2.3).
fn ws_decode_at(buf []u8, off int, max_payload int, from string, rsv_negotiated u8) !WsFrame {
	if off + 2 > buf.len {
		return ws_fail(ws_e_truncated, 'ws: the buffer holds ${buf.len - off} octets and a frame header is at least two')
	}
	b0 := buf[off]
	b1 := buf[off + 1]
	mut f := WsFrame{}
	f.fin = (b0 & 0x80) != 0
	f.rsv = (b0 >> 4) & 0x07
	f.opcode = b0 & 0x0f
	f.masked = (b1 & 0x80) != 0
	// A reserved bit no negotiated extension claimed gets its OWN code: an
	// operator reading "frame invalid" for a missing extension negotiation
	// looks in the wrong place.
	if (f.rsv & ~rsv_negotiated) != 0 {
		return ws_fail(ws_e_reserved, 'ws: reserved bit(s) 0x${f.rsv:x} are set and no negotiated extension claimed them')
	}
	ws_opcode_name(f.opcode) or {
		return ws_fail(ws_e_opcode, 'ws: opcode ${f.opcode} is outside RFC 6455\'s assigned six')
	}
	len7 := b1 & 0x7f
	mut payload_len := i64(len7)
	mut cursor := off + 2
	if len7 == 126 {
		if cursor + 2 > buf.len {
			return ws_fail(ws_e_truncated, 'ws: the sixteen-bit length field is not complete')
		}
		payload_len = (i64(buf[cursor]) << 8) | i64(buf[cursor + 1])
		cursor += 2
		// The minimal length form is the only admitted one: two encodings of
		// one length are two readings of one frame (W-3).
		if payload_len < 126 {
			return ws_fail(ws_e_frame, 'ws: a payload of ${payload_len} octets is written in the seven-bit form, not the sixteen-bit one')
		}
	} else if len7 == 127 {
		if cursor + 8 > buf.len {
			return ws_fail(ws_e_truncated, 'ws: the sixty-four-bit length field is not complete')
		}
		if (buf[cursor] & 0x80) != 0 {
			return ws_fail(ws_e_length, 'ws: the sixty-four-bit length has its high bit set, which RFC 6455 §5.2 forbids')
		}
		mut v := i64(0)
		for i in 0 .. 8 {
			v = (v << 8) | i64(buf[cursor + i])
		}
		payload_len = v
		cursor += 8
		if payload_len < 65536 {
			return ws_fail(ws_e_frame, 'ws: a payload of ${payload_len} octets is not written in the sixty-four-bit form')
		}
	}
	// The bound is checked against the DECLARED length and before the buffer is
	// read, which is the only order that makes it worth having.
	if payload_len > i64(max_payload) {
		return ws_fail(ws_e_length, 'ws: the frame declares ${payload_len} payload octets, over the bound ${max_payload}')
	}
	if ws_is_control(f.opcode) {
		if !f.fin {
			return ws_fail(ws_e_control, 'ws: a control frame carries FIN set — a fragmented control frame is a heartbeat that cannot be answered')
		}
		if payload_len > ws_control_payload_max {
			return ws_fail(ws_e_control, 'ws: a control payload is at most ${ws_control_payload_max} octets and this one declares ${payload_len}')
		}
	}
	if f.masked {
		if cursor + 4 > buf.len {
			return ws_fail(ws_e_truncated, 'ws: the masking key is not complete')
		}
		f.key = buf[cursor..cursor + 4].clone()
		cursor += 4
	}
	// The role rule, applied only when the caller SAID who sent the frame: a
	// program reading a captured stream from a file knows neither role, and a
	// codec that guessed would refuse half of every capture.
	if from == 'client' && !f.masked {
		return ws_fail(ws_e_mask, 'ws: a frame sent by a client is masked and this one is not')
	}
	if from == 'server' && f.masked {
		return ws_fail(ws_e_mask, 'ws: a frame sent by a server is not masked and this one is')
	}
	end := cursor + int(payload_len)
	if end > buf.len {
		return ws_fail(ws_e_truncated, 'ws: the frame declares ${payload_len} payload octets and the buffer holds ${buf.len - cursor}')
	}
	raw := buf[cursor..end].clone()
	// The [payload] child is ALWAYS the unmasked octets: a caller that had to
	// unmask is a caller that can forget to.
	f.payload = if f.masked { ws_mask_bytes(raw, f.key)! } else { raw }
	f.consumed = end - off
	return f
}

fn ws_frame_node(f WsFrame) cx.Node {
	mut attrs := [ws_a_bool('fin', f.fin), ws_a_int('rsv', i64(f.rsv)),
		ws_a_atom('opcode', ws_opcode_name(f.opcode) or { 'continuation' }),
		ws_a_bool('masked', f.masked)]
	if f.masked {
		attrs << ws_a('key', ws_hex(f.key))
	}
	attrs << ws_a_int('consumed', i64(f.consumed))
	return ws_el('frame', attrs, [ws_el('payload', [], [bytes_node(f.payload)])])
}

fn ws_decode(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER${ws_e_frame}', 'ws: decode takes the octets')
	}
	buf := ws_bytes_of(args[0]) or {
		return mk_err('cx-err:CXER${ws_e_frame}', 'ws: decode takes the octets as bytes')
	}
	opts := ws_arg(args, 1)
	max_payload := ws_opt_bound(opts, 'max-payload-bytes', ws_max_payload_bytes, ws_e_length) or {
		return ws_err_of(err)
	}
	rsv_neg := ws_opt_negotiated_rsv(opts) or { return ws_err_of(err) }
	from := ws_opt_atom(opts, 'from')
	if from != '' && from != 'client' && from != 'server' {
		return mk_err('cx-err:CXER${ws_e_mask}', 'ws: opts.from names who SENT the frame — :client or :server')
	}
	f := ws_decode_at(buf, 0, max_payload, from, rsv_neg) or { return ws_err_of(err) }
	return ws_frame_node(f)
}

fn ws_decode_all(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER${ws_e_frame}', 'ws: decode-all takes the octets')
	}
	buf := ws_bytes_of(args[0]) or {
		return mk_err('cx-err:CXER${ws_e_frame}', 'ws: decode-all takes the octets as bytes')
	}
	opts := ws_arg(args, 1)
	max_payload := ws_opt_bound(opts, 'max-payload-bytes', ws_max_payload_bytes, ws_e_length) or {
		return ws_err_of(err)
	}
	max_frames := ws_opt_bound(opts, 'max-frames', ws_max_frames, ws_e_length) or {
		return ws_err_of(err)
	}
	rsv_neg := ws_opt_negotiated_rsv(opts) or { return ws_err_of(err) }
	from := ws_opt_atom(opts, 'from')
	mut items := []cx.Node{}
	mut off := 0
	mut n := 0
	for off < buf.len {
		f := ws_decode_at(buf, off, max_payload, from, rsv_neg) or {
			if err.msg().starts_with('${ws_e_truncated}|') {
				// A remainder is not a truncation: more is coming, and the
				// caller's own read is what says so.
				break
			}
			return ws_err_of(err)
		}
		n++
		if n > max_frames {
			return mk_err('cx-err:CXER${ws_e_length}', 'ws: the buffer carries more than ${max_frames} frames')
		}
		items << ws_frame_node(f)
		off += f.consumed
	}
	if off < buf.len {
		items << ws_el('remainder', [ws_a_int('bytes', i64(buf.len - off))], [])
	}
	return ws_el('frames', [], items)
}

// ── encode (§3.2) ────────────────────────────────────────────────────────────

fn ws_encode_frame(n cx.Node, opts cx.Node) ![]u8 {
	if !n.is_element() || n.element_head().name != 'frame' {
		return ws_fail(ws_e_frame, 'ws: encode takes a [frame …]')
	}
	max_payload := ws_opt_bound(opts, 'max-payload-bytes', ws_max_payload_bytes, ws_e_length)!
	el := *n.element()
	op := ws_opcode_num(el.attr('opcode')) or {
		return ws_fail(ws_e_opcode, 'ws: opcode `${el.attr('opcode')}` is outside RFC 6455\'s assigned six')
	}
	fin := el.attr('fin') != 'false'
	mut rsv := u8(0)
	if el.attr('rsv') != '' {
		rsv = u8(el.attr('rsv').int())
	}
	payload := ws_child_bytes(el, 'payload')
	if payload.len > max_payload {
		return ws_fail(ws_e_length, 'ws: the payload is ${payload.len} octets, over the bound ${max_payload}')
	}
	if ws_is_control(op) {
		if !fin {
			return ws_fail(ws_e_control, 'ws: a control frame carries FIN set')
		}
		if payload.len > ws_control_payload_max {
			return ws_fail(ws_e_control, 'ws: a control payload is at most ${ws_control_payload_max} octets and this one is ${payload.len}')
		}
	}
	mut key := []u8{}
	if el.attr('key') != '' {
		key = ws_unhex(el.attr('key')) or {
			return ws_fail(ws_e_mask, 'ws: key=`${el.attr('key')}` is not a hex string')
		}
		if key.len != 4 {
			return ws_fail(ws_e_mask, 'ws: a masking key is four octets and this one is ${key.len}')
		}
	}
	mut out := []u8{}
	mut b0 := rsv << 4 | op
	if fin {
		b0 |= 0x80
	}
	out << b0
	mask_bit := if key.len == 4 { u8(0x80) } else { u8(0) }
	// The MINIMAL length form, always: two encodings of one length are two
	// readings of one frame.
	if payload.len <= 125 {
		out << (mask_bit | u8(payload.len))
	} else if payload.len <= 65535 {
		out << (mask_bit | u8(126))
		out << u8((payload.len >> 8) & 0xff)
		out << u8(payload.len & 0xff)
	} else {
		out << (mask_bit | u8(127))
		for i := 7; i >= 0; i-- {
			out << u8((i64(payload.len) >> (i * 8)) & 0xff)
		}
	}
	if key.len == 4 {
		out << key
		out << ws_mask_bytes(payload, key)!
	} else {
		out << payload
	}
	return out
}

// ── fragmentation and assembly (§2.4) ────────────────────────────────────────

fn ws_fragment(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err('cx-err:CXER${ws_e_fragment}', 'ws: fragment takes a message and a bound')
	}
	m := args[0]
	if !m.is_element() {
		return mk_err('cx-err:CXER${ws_e_fragment}', 'ws: fragment takes a [message …]')
	}
	el := *m.element()
	if !(args[1].is_scalar_node() && args[1].scalar_value().is_int()) {
		return mk_err('cx-err:CXER${ws_e_fragment}', 'ws: the fragment bound is an integer')
	}
	bound := int(args[1].scalar_value().int_value())
	if bound <= 0 {
		return mk_err('cx-err:CXER${ws_e_fragment}', 'ws: the fragment bound is a positive integer')
	}
	opts := ws_arg(args, 2)
	max_fragments := ws_opt_bound(opts, 'max-fragments', ws_max_fragments, ws_e_fragment) or {
		return ws_err_of(err)
	}
	opcode := if el.attr('opcode') == '' { 'text' } else { el.attr('opcode') }
	ws_opcode_num(opcode) or {
		return mk_err('cx-err:CXER${ws_e_opcode}', 'ws: opcode `${opcode}` is outside RFC 6455\'s assigned six')
	}
	payload := ws_child_bytes(el, 'payload')
	mut pieces := (payload.len + bound - 1) / bound
	if pieces == 0 {
		pieces = 1
	}
	if pieces > max_fragments {
		return mk_err('cx-err:CXER${ws_e_fragment}', 'ws: ${pieces} fragments is over the bound ${max_fragments}')
	}
	mut items := []cx.Node{}
	for i in 0 .. pieces {
		lo := i * bound
		mut hi := lo + bound
		if hi > payload.len {
			hi = payload.len
		}
		last := i == pieces - 1
		// The first frame carries the message's opcode and every later one
		// :continuation; a message under the bound yields ONE frame with FIN
		// set, never one frame plus an empty terminator.
		name := if i == 0 { opcode.trim_left(':') } else { 'continuation' }
		items << ws_el('frame', [ws_a_bool('fin', last), ws_a_int('rsv', 0),
			ws_a_atom('opcode', name), ws_a_bool('masked', false)],
			[ws_el('payload', [], [bytes_node(payload[lo..hi].clone())])])
	}
	return ws_el('frames', [], items)
}

fn ws_frames_of(n cx.Node) []cx.Element {
	mut out := []cx.Element{}
	if !n.is_element() {
		return out
	}
	for c in n.element().items {
		if c.is_element() && c.element_head().name == 'frame' {
			out << *c.element()
		}
	}
	return out
}

fn ws_assemble(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER${ws_e_fragment}', 'ws: assemble takes the frames')
	}
	opts := ws_arg(args, 1)
	max_message := ws_opt_bound(opts, 'max-message-bytes', ws_max_message_bytes, ws_e_message) or {
		return ws_err_of(err)
	}
	max_fragments := ws_opt_bound(opts, 'max-fragments', ws_max_fragments, ws_e_fragment) or {
		return ws_err_of(err)
	}
	frames := ws_frames_of(args[0])
	if frames.len == 0 {
		return mk_err('cx-err:CXER${ws_e_fragment}', 'ws: assemble takes a [frames …] carrying at least one frame')
	}
	mut opcode := ''
	mut payload := []u8{}
	mut open := false
	mut pieces := 0
	mut done := false
	for f in frames {
		op := ws_opcode_num(f.attr('opcode')) or {
			return mk_err('cx-err:CXER${ws_e_opcode}', 'ws: opcode `${f.attr('opcode')}` is outside RFC 6455\'s assigned six')
		}
		// A CONTROL frame between fragments is ADMITTED and does not join the
		// message: a peer that had to wait for a 9 GB message before answering
		// a Ping would be declared dead by its own partner.
		if ws_is_control(op) {
			continue
		}
		fin := f.attr('fin') != 'false'
		if op == 0 {
			if !open {
				return mk_err('cx-err:CXER${ws_e_fragment}', 'ws: a continuation frame with nothing before it')
			}
		} else {
			if open {
				// Two messages interleaved on one connection have no field
				// that says which fragment belongs to which.
				return mk_err('cx-err:CXER${ws_e_fragment}', 'ws: a data frame arrived inside a fragmented message')
			}
			if done {
				return mk_err('cx-err:CXER${ws_e_fragment}', 'ws: a second message in one assembly')
			}
			opcode = f.attr('opcode')
			open = true
		}
		pieces++
		if pieces > max_fragments {
			return mk_err('cx-err:CXER${ws_e_fragment}', 'ws: ${pieces} fragments is over the bound ${max_fragments}')
		}
		part := ws_child_bytes(f, 'payload')
		// The count is kept as the assembly RUNS, never after it: a reader
		// that bounded only the frame would accept an unbounded message one
		// legal piece at a time.
		if payload.len + part.len > max_message {
			return mk_err('cx-err:CXER${ws_e_message}', 'ws: the assembled message passes ${max_message} octets')
		}
		payload << part
		if fin {
			open = false
			done = true
		}
	}
	if !done {
		return mk_err('cx-err:CXER${ws_e_fragment}', 'ws: the frame sequence ends inside a fragmented message')
	}
	return ws_el('message', [ws_a_atom('opcode', opcode.trim_left(':'))], [
		ws_el('payload', [], [bytes_node(payload)]),
	])
}

// ── the control frames and the close code (§2.5) ─────────────────────────────

fn ws_control(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER${ws_e_opcode}', 'ws: control takes the kind')
	}
	kind := ws_text(args[0]).trim_left(':')
	if kind !in ['ping', 'pong', 'close'] {
		return mk_err('cx-err:CXER${ws_e_opcode}', 'ws: `${kind}` is not a control frame — :ping, :pong and :close are the three')
	}
	mut data := []u8{}
	if args.len > 1 {
		if b := ws_bytes_of(args[1]) {
			data = b.clone()
		} else if args[1].is_element() {
			data = ws_child_bytes(*args[1].element(), 'payload')
			if !ws_has_child(*args[1].element(), 'payload') {
				for it in args[1].element().items {
					data << ws_text(it).bytes()
				}
			}
		}
	}
	if data.len > ws_control_payload_max {
		return mk_err('cx-err:CXER${ws_e_control}', 'ws: a control payload is at most ${ws_control_payload_max} octets and this one is ${data.len}')
	}
	return ws_el('frame', [ws_a_bool('fin', true), ws_a_int('rsv', 0),
		ws_a_atom('opcode', kind), ws_a_bool('masked', false)], [
		ws_el('payload', [], [bytes_node(data)]),
	])
}

// ws_close_code_ok — RFC 6455 §7.4.1's sendable set plus the private range.
// 1005 and 1006 are what an API REPORTS and are refused on the wire: a codec
// admitting 1005 makes "the peer said nothing" and "the peer said 1005"
// indistinguishable to everything above it.
fn ws_close_code_ok(c int) bool {
	if c in [1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011] {
		return true
	}
	return c >= 3000 && c <= 4999
}

fn ws_close(args []cx.Node) cx.Node {
	if args.len < 1 || !(args[0].is_scalar_node() && args[0].scalar_value().is_int()) {
		return mk_err('cx-err:CXER${ws_e_close}', 'ws: close takes the code as an integer')
	}
	ccode := int(args[0].scalar_value().int_value())
	if !ws_close_code_ok(ccode) {
		return mk_err('cx-err:CXER${ws_e_close}', 'ws: ${ccode} is outside the close codes a peer may SEND')
	}
	reason := if args.len > 1 { ws_text(args[1]) } else { '' }
	mut body := [u8((ccode >> 8) & 0xff), u8(ccode & 0xff)]
	body << reason.bytes()
	if body.len > ws_control_payload_max {
		return mk_err('cx-err:CXER${ws_e_control}', 'ws: the close body is ${body.len} octets, over ${ws_control_payload_max}')
	}
	return ws_el('frame', [ws_a_bool('fin', true), ws_a_int('rsv', 0),
		ws_a_atom('opcode', 'close'), ws_a_bool('masked', false)], [
		ws_el('payload', [], [bytes_node(body)]),
	])
}

fn ws_close_of(args []cx.Node) cx.Node {
	if args.len < 1 || !args[0].is_element() {
		return mk_err('cx-err:CXER${ws_e_close}', 'ws: close-of takes the close [frame …]')
	}
	el := *args[0].element()
	if el.attr('opcode') != 'close' {
		return mk_err('cx-err:CXER${ws_e_close}', 'ws: close-of takes a close frame and this one is `${el.attr('opcode')}`')
	}
	body := ws_child_bytes(el, 'payload')
	if body.len == 0 {
		// The peer said nothing about why (W-7).
		return ws_el('close', [ws_a_atom('code', 'absent'), ws_a('reason', '')], [])
	}
	if body.len == 1 {
		// Half a code is how one peer closes with a status the other invented.
		return mk_err('cx-err:CXER${ws_e_close}', 'ws: a close body of one octet is half a code')
	}
	ccode := (int(body[0]) << 8) | int(body[1])
	if !ws_close_code_ok(ccode) {
		return mk_err('cx-err:CXER${ws_e_close}', 'ws: close code ${ccode} is outside the admitted set')
	}
	reason_bytes := body[2..].clone()
	reason := reason_bytes.bytestr()
	if !ws_utf8_ok(reason_bytes) {
		// The CLOSE code and not the text one: the frame is malformed, not the
		// message.
		return mk_err('cx-err:CXER${ws_e_close}', 'ws: the close reason is not valid UTF-8')
	}
	return ws_el('close', [ws_a_int('code', i64(ccode)), ws_a('reason', reason)], [])
}

// ── the UTF-8 rule is the MESSAGE's (§3.4) ───────────────────────────────────

// ws_utf8_ok is a strict UTF-8 check: no overlong form, no value above
// U+10FFFF and NO LONE SURROGATE — the last is the one a permissive decoder
// lets through and the one RFC 6455 §8.1 names.
fn ws_utf8_ok(b []u8) bool {
	mut i := 0
	for i < b.len {
		c := b[i]
		if c < 0x80 {
			i++
			continue
		}
		mut need := 0
		mut cp := u32(0)
		if c >= 0xc2 && c <= 0xdf {
			need = 1
			cp = u32(c & 0x1f)
		} else if c >= 0xe0 && c <= 0xef {
			need = 2
			cp = u32(c & 0x0f)
		} else if c >= 0xf0 && c <= 0xf4 {
			need = 3
			cp = u32(c & 0x07)
		} else {
			return false
		}
		if i + need >= b.len {
			return false
		}
		for k in 1 .. need + 1 {
			cc := b[i + k]
			if cc < 0x80 || cc > 0xbf {
				return false
			}
			cp = (cp << 6) | u32(cc & 0x3f)
		}
		if need == 2 && cp < 0x800 {
			return false
		}
		if need == 3 && cp < 0x10000 {
			return false
		}
		if cp > 0x10ffff {
			return false
		}
		if cp >= 0xd800 && cp <= 0xdfff {
			return false
		}
		i += need + 1
	}
	return true
}

fn ws_text_of(args []cx.Node) cx.Node {
	if args.len < 1 || !args[0].is_element() {
		return mk_err('cx-err:CXER${ws_e_text}', 'ws: text-of takes a [message …] or a [frame …]')
	}
	el := *args[0].element()
	if el.name != 'message' && el.name != 'frame' {
		return mk_err('cx-err:CXER${ws_e_text}', 'ws: text-of takes a [message …] or a [frame …]')
	}
	body := ws_child_bytes(el, 'payload')
	if !ws_utf8_ok(body) {
		return mk_err('cx-err:CXER${ws_e_text}', 'ws: the payload is not valid UTF-8 — a lone surrogate is refused with everything else RFC 6455 §8.1 names')
	}
	return cx.mk_string(body.bytestr())
}

// ── the accept derivation (§3.5) ─────────────────────────────────────────────

fn ws_accept(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER${ws_e_key}', 'ws: accept takes the client key')
	}
	key := ws_text(args[0])
	raw := base64.decode(key)
	// The key is a base64-encoded SIXTEEN-octet nonce and nothing else: a
	// shorter one is a peer that did not follow §4.1, and accepting it would
	// make the handshake's one check decorative.
	if raw.len != 16 || base64.encode(raw) != key.trim_space() {
		return mk_err('cx-err:CXER${ws_e_key}', 'ws: Sec-WebSocket-Key `${key}` is not a base64-encoded sixteen-octet nonce')
	}
	// crypto's SHA-1 and bytes' base64, never a second digest and never a
	// second encoder.
	return cx.mk_string(bytes_encode_base64(crypto_sha1_sum((key + ws_guid).bytes())))
}

// ── the primitives ───────────────────────────────────────────────────────────

fn ws_arg(args []cx.Node, i int) cx.Node {
	if i < args.len {
		return args[i]
	}
	return cx.mk_null()
}

fn ws_encode(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER${ws_e_frame}', 'ws: encode takes a frame')
	}
	out := ws_encode_frame(args[0], ws_arg(args, 1)) or { return ws_err_of(err) }
	return bytes_node(out)
}

fn ws_mask_primitive(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err('cx-err:CXER${ws_e_mask}', 'ws: mask takes the payload and the key')
	}
	p := ws_bytes_of(args[0]) or {
		return mk_err('cx-err:CXER${ws_e_mask}', 'ws: mask takes the payload as bytes')
	}
	k := ws_bytes_of(args[1]) or {
		return mk_err('cx-err:CXER${ws_e_mask}', 'ws: mask takes the key as bytes')
	}
	out := ws_mask_bytes(p, k) or { return ws_err_of(err) }
	return bytes_node(out)
}

// ws_opt_keys answers the closed options key set of each opts-taking def —
// ws.md §4.3's "Read by" column, per def (README §4.1; cx-private#1812
// gap-172, RULED: GAPS-1); [] for a def that takes no opts. http's client
// calls ws_decode / ws_assemble with its own map and never comes through
// here, so the check lives at this dispatch entry only.
fn ws_opt_keys(name string) []string {
	return match name {
		'ws-encode' { ['max-payload-bytes'] }
		'ws-decode' { ['max-payload-bytes', 'from', 'rsv-negotiated'] }
		'ws-decode-all' { ['max-payload-bytes', 'max-frames', 'from', 'rsv-negotiated'] }
		'ws-fragment' { ['max-fragments'] }
		'ws-assemble' { ['max-message-bytes', 'max-fragments'] }
		else { []string{} }
	}
}

// ws_stdlib_builtin — the env-free dispatch entry. Every name is pure.
fn ws_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	keys := ws_opt_keys(name)
	if keys.len > 0 {
		// fragment's opts follow the message and the bound; the rest follow
		// their one subject.
		oi := if name == 'ws-fragment' { 2 } else { 1 }
		if args.len > oi {
			short := name.all_after('ws-')
			verb := '[\$ws:${short}]'
			if e := opts_refuse_unknown(verb, 'cx-err:CXER0100', args[oi], keys) {
				return e
			}
		}
	}
	return match name {
		'ws-encode' { ws_encode(args) }
		'ws-decode' { ws_decode(args) }
		'ws-decode-all' { ws_decode_all(args) }
		'ws-mask' { ws_mask_primitive(args) }
		'ws-fragment' { ws_fragment(args) }
		'ws-assemble' { ws_assemble(args) }
		'ws-control' { ws_control(args) }
		'ws-close' { ws_close(args) }
		'ws-close-of' { ws_close_of(args) }
		'ws-text-of' { ws_text_of(args) }
		'ws-accept' { ws_accept(args) }
		else { none }
	}
}
