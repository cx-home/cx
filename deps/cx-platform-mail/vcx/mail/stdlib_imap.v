module mail

import code {
	sasl_stdlib_builtin,
	arg_bytes,
	arg_items,
	arg_string,
	bytes_node,
	bytes_stdlib_builtin,
	email_stdlib_builtin,
	mk_err,
	secret_consume,
	xpath_string_value,
}
import cx
import encoding.base64

// stdlib_imap.v — the PURE half of cx-platform/imap: the response/command
// codec of spec/03-approved/platform/imap.md §3.5, the values §2.2 names,
// and the RFC 9051 §9 token grammar both drivers read through.
// (RULED: 1085-a, 1085-b — #1085, Lane M item M1.)
//
// The server state machine is stdlib_imap_server.v (same module, same
// purity); the impure client and serve loop are
// vcx/platform/stdlib_imap_wire.v, because they are the only parts that
// touch a socket and `net` is Ring 2.
//
// ── Why the split is where it is (§2.1) ─────────────────────────────────
// IMAP is a tagged-command protocol with untagged server data that can
// arrive at any time, plus literals that make it NOT line-oriented.
// Everything that decides MEANING is here and is pure: what a response
// says, whether a command is well-formed, where a literal ends, what a
// sequence set contains. Everything that touches a socket does NOTHING
// but move octets. That is what makes conformance/platform/imap.cxd
// possible — every hostile input in that corpus is a `bytes` argument to
// a function in this file or its sibling, with no listener, no port and
// no capability.
//
// ── ONE token scanner, two directions (§1) ─────────────────────────────
// `imap_scan_value` is the ONLY reader of the RFC 9051 §9 grammar, and
// `imap_format_command` the only writer. A client and a server written
// against two readings of that grammar disagree exactly where literals
// are framed and where a quoted string ends — which is where the whole
// smuggling and injection surface lives — so there is one of each and
// #1417's two-process lane measures the agreement per commit.
//
// ── The bound before the allocation, restated (§5.3) ────────────────────
// "A literal's length is validated BEFORE it is honored, and that is the
// single most important line in this section." `{4294967295}` costs one
// refusal, not four gigabytes. Every bound in §5.3 is checked at the
// announcement, never after the read.

// ── §8 error codes, band CXER5800–5899 (governance.md §9.6) ────────────
const imap_err_greeting = 'cx-err:CXER5800' // E_IMAP_GREETING_INVALID
const imap_err_sequence = 'cx-err:CXER5801' // E_IMAP_SEQUENCE
const imap_err_syntax = 'cx-err:CXER5802' // E_IMAP_SYNTAX
const imap_err_bodystructure = 'cx-err:CXER5803' // E_IMAP_BODYSTRUCTURE_INVALID
const imap_err_tag = 'cx-err:CXER5804' // E_IMAP_TAG_INVALID
const imap_err_refused = 'cx-err:CXER5805' // E_IMAP_REFUSED
const imap_err_tls_required = 'cx-err:CXER5806' // E_IMAP_TLS_REQUIRED
const imap_err_connection_lost = 'cx-err:CXER5807' // E_IMAP_CONNECTION_LOST
const imap_err_auth_failed = 'cx-err:CXER5808' // E_IMAP_AUTH_FAILED
const imap_err_auth_unavailable = 'cx-err:CXER5809' // E_IMAP_AUTH_UNAVAILABLE
const imap_err_capability = 'cx-err:CXER5810' // E_IMAP_CAPABILITY_MISSING
const imap_err_size = 'cx-err:CXER5811' // E_IMAP_SIZE_EXCEEDED
const imap_err_limit = 'cx-err:CXER5812' // E_IMAP_LIMIT
const imap_err_uidvalidity = 'cx-err:CXER5813' // E_IMAP_UIDVALIDITY_CHANGED
const imap_err_handler = 'cx-err:CXER5814' // E_IMAP_HANDLER_FAILED
const imap_err_arg_invalid = 'cx-err:CXER5815' // E_IMAP_ARG_INVALID

// ── §5.3 defaults ───────────────────────────────────────────────────────
const imap_def_max_line_bytes = 8192
const imap_def_max_literal_bytes = i64(26214400) // 25 MiB
const imap_def_max_literals_per_command = 16
const imap_def_max_set_cardinality = i64(100000)
const imap_def_max_set_bytes = 8192
const imap_def_max_search_depth = 32
const imap_def_max_search_keys = 256
const imap_def_max_fetch_bytes = i64(67108864) // 64 MiB
const imap_def_max_sync_changes = i64(100000)
const imap_def_max_mailbox_name_bytes = 512
const imap_def_max_commands = 10000
const imap_def_max_errors = 10
const imap_def_max_auth_attempts = 3
const imap_def_max_untagged_queue = 4096

// RFC 7888 §4 — a non-synchronizing literal is capped, because the server
// has no chance to refuse it: the octets follow immediately.
const imap_literal_minus_cap = i64(4096)

// The longest tag this module will echo. RFC 9051 §9 places no bound on
// `tag`, and an unbounded identifier a server must repeat on every
// response is an amplification primitive.
const imap_max_tag_bytes = 64

// ── dispatch ────────────────────────────────────────────────────────────
// The pure names. The impure ones are registered from
// vcx/platform/ring2_register.v — they need `net`, and Ring 1 may not
// import Ring 2 (cx_partition.md §3).
fn imap_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'imap-parse-response' {
			if args.len < 1 {
				return none
			}
			return imap_parse_response(args[0])
		}
		'imap-format-command' {
			if args.len < 3 {
				return none
			}
			opts := if args.len > 3 { args[3] } else { cx.mk_element(cx.Element{}) }
			return imap_format_command(args[0], args[1], args[2], opts)
		}
		'imap-parse-bodystructure' {
			if args.len < 1 {
				return none
			}
			return imap_parse_bodystructure(args[0])
		}
		'imap-sequence-set' {
			if args.len < 1 {
				return none
			}
			return imap_sequence_set_verb(args[0])
		}
		'imap-format-sequence-set' {
			if args.len < 1 {
				return none
			}
			return imap_format_sequence_set_verb(args[0])
		}
		'imap-search-query' {
			if args.len < 1 {
				return none
			}
			return imap_search_query(args[0])
		}
		'imap-mailbox-encode' {
			if args.len < 1 {
				return none
			}
			opts := if args.len > 1 { args[1] } else { cx.mk_element(cx.Element{}) }
			return imap_mailbox_encode_verb(args[0], opts)
		}
		'imap-mailbox-decode' {
			if args.len < 1 {
				return none
			}
			opts := if args.len > 1 { args[1] } else { cx.mk_element(cx.Element{}) }
			return imap_mailbox_decode_verb(args[0], opts)
		}
		'imap-capabilities' {
			if args.len < 1 {
				return none
			}
			return imap_capabilities(args[0])
		}
		'imap-server-init' {
			if args.len < 1 {
				return none
			}
			opts := if args.len > 1 { args[1] } else { cx.mk_element(cx.Element{}) }
			return imap_server_init(args[0], opts)
		}
		'imap-server-step' {
			if args.len < 2 {
				return none
			}
			return imap_server_step(args[0], args[1])
		}
		else {
			return none
		}
	}
}

// ── a credential from the secrets seam ──────────────────────────────────
//
// mail_sasl_unseal — a [sasl-auth] whose secret or token is the secrets
// seam's SECRET (RULED: SEC-1) is carried with it as a CHILD —
// `[sasl-auth mechanism= authcid= [secret <seam secret>]]` — because an
// attribute holds a scalar and a seam secret is not one. It is CONSUMED
// here, at the effect point that writes it to the wire, into the plain
// [sasl-auth] sasl.md §2 reads, and that credential lives in this module's
// dialogue and nowhere else: no verb hands it back. A deployment binds ONE
// handle for a password mechanism, naming the pair `user:secret`, so with no
// authcid= the pair is split at its first colon where it is consumed
// (cx-home/cx-platform-connector#13). A credential with no sealed member is
// answered unchanged.
pub fn mail_sasl_unseal(auth cx.Node) cx.Node {
	if !auth.is_element() || auth.element().name != 'sasl-auth' {
		return auth
	}
	el := auth.element()
	mut secret := ''
	mut token := ''
	mut sealed := false
	for it in el.items {
		if !it.is_element() {
			continue
		}
		ce := it.element()
		if ce.name != 'secret' && ce.name != 'token' {
			continue
		}
		for v in ce.items {
			if inner := secret_consume(v) {
				sealed = true
				if ce.name == 'secret' {
					secret = xpath_string_value(inner)
				} else {
					token = xpath_string_value(inner)
				}
			}
		}
	}
	if !sealed {
		return auth
	}
	mut authcid := imap_attr_of(auth, 'authcid')
	if secret != '' && authcid == '' {
		if i := secret.index(':') {
			authcid = secret[..i]
			secret = secret[i + 1..]
		}
	}
	mut attrs := []cx.Attribute{}
	for a in el.attrs {
		if a.name !in ['authcid', 'secret', 'token'] {
			attrs << a
		}
	}
	if authcid != '' {
		attrs << imap_attr('authcid', authcid)
	}
	if secret != '' {
		attrs << imap_attr('secret', secret)
	}
	if token != '' {
		attrs << imap_attr('token', token)
	}
	return imap_el('sasl-auth', attrs, [])
}

// ── value builders ──────────────────────────────────────────────────────

fn imap_attr(name string, v string) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_string(v)
	}
}

fn imap_attr_int(name string, v i64) cx.Attribute {
	return cx.Attribute{
		name:      name
		value:     cx.sv_of(v)
		has_dtype: true
		dtype:     .int_type
	}
}

fn imap_attr_bool(name string, v bool) cx.Attribute {
	return cx.Attribute{
		name:      name
		value:     cx.sv_of(v)
		has_dtype: true
		dtype:     .bool_type
	}
}

// imap_attr_atom writes an ATOM-typed attribute. The atom's stored value
// carries no leading `:`, which is what makes `[$string $op@kind]` render
// `fetch` and not `:fetch`.
fn imap_attr_atom(name string, v string) cx.Attribute {
	return cx.Attribute{
		name:      name
		value:     cx.sv_string(v)
		has_dtype: true
		dtype:     .atom_type
	}
}

fn imap_el(name string, attrs []cx.Attribute, items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  name
		attrs: attrs
		items: items
	})
}

fn imap_text_el(name string, text string) cx.Node {
	return imap_el(name, [], [cx.mk_string(text)])
}

// imap_absence returns the CX absence channel `()`. `parse-response`
// yields THIS on a partial feed (§3.5): "no complete response has arrived
// yet" and "the empty response" are different facts, and a caller
// branching on the second is branching on a value the peer never sent.
fn imap_absence() cx.Node {
	return cx.mk_element(cx.Element{ name: '__cx_seq__' })
}

fn imap_bytes(b []u8) cx.Node {
	return bytes_node(b)
}

// imap_unwrap peels a one-node NODE-SET down to the node itself — `$r/state`
// evaluates to a node-set, not to a bare element, and the documented call
// shape must not be a CXER5815. A set of MORE than one node is left alone:
// that is genuinely ambiguous and the refusal is the right answer.
fn imap_unwrap(n cx.Node) cx.Node {
	if !n.is_element() {
		return n
	}
	el := n.element()
	if el.name != '__cx_seq__' && el.name != '' {
		return n
	}
	if el.items.len == 1 {
		return imap_unwrap(el.items[0])
	}
	return n
}

fn imap_opt_node(opts cx.Node, key string) ?cx.Node {
	for e in opts.map_entries() {
		if !e.is_decl() && e.key_image_is(key) {
			return e.value
		}
	}
	if opts.is_element() {
		for it in opts.element().items {
			if it.is_element() && it.element().name == key {
				return it
			}
		}
	}
	return none
}

fn imap_opt_str(opts cx.Node, key string) string {
	for e in opts.map_entries() {
		if !e.is_decl() && e.key_image_is(key) && e.value.is_scalar_node() {
			return cx.scalar_value_str_public(e.value.scalar_value())
		}
	}
	if opts.is_element() {
		if sv := opts.element().attr_val(key) {
			return cx.scalar_value_str_public(sv)
		}
	}
	return ''
}

// imap_opt_bool reads a boolean option with an explicit default, so
// `opts.peek` can default to TRUE (§3.4's most important default) without
// its absence being read as `false`.
fn imap_opt_bool(opts cx.Node, key string, def bool) bool {
	s := imap_opt_str(opts, key)
	if s == '' {
		return def
	}
	return s == 'true'
}

fn imap_opt_items(opts cx.Node, key string) []cx.Node {
	for e in opts.map_entries() {
		if !e.is_decl() && e.key_image_is(key) {
			if items := arg_items(e.value) {
				return items
			}
			return [e.value]
		}
	}
	return []cx.Node{}
}

fn imap_el_attr_str(el cx.Element, name string) string {
	sv := el.attr_val(name) or { return '' }
	return cx.scalar_value_str_public(sv)
}

fn imap_el_attr_i64(el cx.Element, name string) ?i64 {
	sv := el.attr_val(name) or { return none }
	return cx.scalar_value_str_public(sv).i64()
}

// imap_quote_diag renders a hostile token for a diagnostic without letting
// its own control octets reach the log line that reports it.
fn imap_quote_diag(s string) string {
	mut out := []u8{}
	for i in 0 .. s.len {
		c := s[i]
		if c == `\r` {
			out << '\\r'.bytes()
		} else if c == `\n` {
			out << '\\n'.bytes()
		} else if c < 0x20 || c == 0x7f {
			out << '\\x'.bytes()
			out << '0123456789abcdef'[c >> 4]
			out << '0123456789abcdef'[c & 0x0f]
		} else {
			out << c
		}
	}
	if out.len > 120 {
		return out[..120].bytestr() + '…'
	}
	return out.bytestr()
}

fn imap_has_ctl(s string) bool {
	for i in 0 .. s.len {
		c := s[i]
		if c == `\r` || c == `\n` || c == 0 {
			return true
		}
	}
	return false
}

fn imap_err(err_code string, msg string) IError {
	return error('${err_code}|${msg}')
}

// imap_err_node converts the `<code>|<message>` carrier a reader raises
// back into an err VALUE at the dispatch boundary — the oidc/sasl/smtp
// convention, so a refusal deep in a reader still reaches the caller as a
// catchable value rather than a thrown EvalError.
fn imap_err_node(e IError) cx.Node {
	msg := e.msg()
	idx := msg.index('|') or { return mk_err(imap_err_syntax, msg) }
	return mk_err(msg[..idx], msg[idx + 1..])
}

// ══════════════════════════════════════════════════════════════════════
// The RFC 9051 §9 token grammar — ONE reader (§1)
// ══════════════════════════════════════════════════════════════════════

// ImapVal is one parsed token. `kind` is the grammar's own distinction and
// not a convenience: a `NIL` is not the string "NIL", a quoted string is
// not an atom, and a parser that collapsed them would accept a `NIL` where
// RFC 9051 §7.5.2 requires a body — imap-042's case.
struct ImapVal {
mut:
	kind  u8 // `a` atom · `q` quoted · `l` literal · `n` NIL · `#` number · `(` list
	text  string
	num   i64
	items []ImapVal
}

fn (v ImapVal) is_str() bool {
	return v.kind == `q` || v.kind == `l` || v.kind == `a` || v.kind == `#`
}

fn (v ImapVal) str_or_empty() string {
	if v.kind == `#` {
		return v.num.str()
	}
	return v.text
}

// ImapScan is the cursor. `limits` are §5.3's, carried so the SAME reader
// enforces them for the client (`parse-response`) and the server
// (`server-step`) rather than each enforcing its own.
struct ImapScan {
	buf []u8
mut:
	pos           int
	max_literal   i64
	max_literals  int
	literals_seen int
	depth         int
	max_depth     int
}

fn (mut s ImapScan) skip_spaces() {
	for s.pos < s.buf.len && s.buf[s.pos] == ` ` {
		s.pos++
	}
}

fn (s &ImapScan) at_crlf() bool {
	return s.pos + 1 < s.buf.len && s.buf[s.pos] == `\r` && s.buf[s.pos + 1] == `\n`
}

fn (s &ImapScan) eof() bool {
	return s.pos >= s.buf.len
}

// imap_incomplete is the sentinel a reader raises when the buffer does not
// yet carry a whole response or command. It is NOT an error: §3.5 requires
// the absence channel on a partial feed, and §3.6 requires a state and no
// response — "never a hang and never a guess".
const imap_incomplete_marker = 'cx-imap-incomplete'

fn imap_incomplete() IError {
	return error(imap_incomplete_marker)
}

fn imap_is_incomplete(e IError) bool {
	return e.msg() == imap_incomplete_marker
}

// scan_value reads ONE grammar token, consuming literals inline.
fn (mut s ImapScan) scan_value() !ImapVal {
	s.skip_spaces()
	if s.eof() {
		return imap_incomplete()
	}
	c := s.buf[s.pos]
	if c == `\r` || c == `\n` {
		return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a value was expected and the line ended')
	}
	if c == `(` || c == `[` {
		closer := if c == `(` { u8(`)`) } else { u8(`]`) }
		s.pos++
		s.depth++
		if s.depth > s.max_depth {
			return imap_err(imap_err_bodystructure, 'E_IMAP_BODYSTRUCTURE_INVALID: parenthesized nesting deeper than ${s.max_depth}; the depth bound is checked on the way DOWN, because a parser that built the tree and then measured it has already paid for the attack (imap.md §5.3, §9.1)')
		}
		mut items := []ImapVal{}
		for {
			s.skip_spaces()
			if s.eof() {
				return imap_incomplete()
			}
			if s.buf[s.pos] == closer {
				s.pos++
				s.depth--
				return ImapVal{
					kind:  `(`
					items: items
				}
			}
			if s.buf[s.pos] == `\r` || s.buf[s.pos] == `\n` {
				return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a parenthesized list was left unclosed at the end of the line — a truncated list is a truncated WRITE, not a malformed body (imap.md §9.1)')
			}
			items << s.scan_value()!
		}
	}
	if c == `"` {
		return s.scan_quoted()!
	}
	if c == `{` {
		return s.scan_literal()!
	}
	return s.scan_atom()!
}

fn (mut s ImapScan) scan_quoted() !ImapVal {
	s.pos++ // the opening quote
	mut out := []u8{}
	for {
		if s.eof() {
			return imap_incomplete()
		}
		c := s.buf[s.pos]
		if c == `"` {
			s.pos++
			return ImapVal{
				kind: `q`
				text: out.bytestr()
			}
		}
		if c == `\r` || c == `\n` {
			// RFC 9051 §9's QUOTED-CHAR admits no CR and no LF, so a quoted
			// string carrying one is UNTERMINATED — which is the whole
			// CRLF-injection defense (imap-060): the second line never
			// becomes a command, because the first was never a command.
			return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a quoted string carries a bare CR or LF and is therefore unterminated (RFC 9051 §9 QUOTED-CHAR); refused rather than closed at the line end, because closing it is exactly how an injected second command becomes real (imap.md §3.5)')
		}
		if c == `\\` {
			if s.pos + 1 >= s.buf.len {
				return imap_incomplete()
			}
			n := s.buf[s.pos + 1]
			if n != `"` && n != `\\` {
				return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: `\\${n.ascii_str()}` is not a quoted-specials escape (RFC 9051 §9 admits only `\\"` and `\\\\`)')
			}
			out << n
			s.pos += 2
			continue
		}
		if c == 0 {
			return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a quoted string carries a NUL')
		}
		out << c
		s.pos++
	}
	return imap_err(imap_err_syntax, 'unreachable')
}

// scan_literal is §5.3's most important line, executable: the announced
// length is validated BEFORE a byte is read or allocated.
fn (mut s ImapScan) scan_literal() !ImapVal {
	start := s.pos
	s.pos++ // `{`
	mut digits := []u8{}
	for s.pos < s.buf.len && s.buf[s.pos] >= `0` && s.buf[s.pos] <= `9` {
		digits << s.buf[s.pos]
		s.pos++
		if digits.len > 20 {
			return imap_err(imap_err_size, 'E_IMAP_SIZE_EXCEEDED: a literal length of more than 20 digits cannot be a number64 (RFC 9051 §9) and does not fit in a 64-bit count; refused at the ANNOUNCEMENT, before a byte is read (imap.md §5.3)')
		}
	}
	if digits.len == 0 {
		return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: `${imap_quote_diag(s.buf[start..].bytestr())}` is not a literal announcement — RFC 9051 §9 is `"{" number64 ["+"] "}" CRLF`, so a sign, a radix prefix or an empty count is not a shorter literal, it is a grammar this module declines to guess at')
	}
	mut non_sync := false
	if s.pos < s.buf.len && s.buf[s.pos] == `+` {
		non_sync = true
		s.pos++
	}
	if s.pos >= s.buf.len {
		return imap_incomplete()
	}
	if s.buf[s.pos] != `}` {
		return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a literal announcement with no closing `}` (RFC 9051 §9)')
	}
	s.pos++
	// The digits are read as a big decimal by hand: `.i64()` saturates, and
	// a saturating read of `18446744073709551616` would compute a SMALL
	// length from a huge announcement — the same bug with the sign reversed.
	mut n := i64(0)
	mut overflow := digits.len > 18
	if !overflow {
		for d in digits {
			n = n * 10 + i64(d - `0`)
		}
	}
	if overflow || n > s.max_literal {
		return imap_err(imap_err_size, 'E_IMAP_SIZE_EXCEEDED: a literal announcing ${digits.bytestr()} octets exceeds max-literal-bytes (${s.max_literal}); refused AT THE ANNOUNCEMENT, before a byte is read or allocated — `{4294967295}` must cost one refusal, not four gigabytes (imap.md §5.3)')
	}
	if non_sync && n > imap_literal_minus_cap {
		return imap_err(imap_err_size, 'E_IMAP_SIZE_EXCEEDED: a NON-SYNCHRONIZING literal of ${n} octets exceeds RFC 7888 §4\'s ${imap_literal_minus_cap}-octet cap; the octets follow immediately, so there is no round trip in which to refuse them (imap.md §1.2)')
	}
	s.literals_seen++
	if s.literals_seen > s.max_literals {
		return imap_err(imap_err_size, 'E_IMAP_SIZE_EXCEEDED: more than max-literals-per-command (${s.max_literals}) literals in one command; the bound that matters here is the COUNT, because sixteen literals each just under the size bound add up (imap.md §5.3)')
	}
	if s.pos + 1 >= s.buf.len {
		return imap_incomplete()
	}
	if s.buf[s.pos] != `\r` || s.buf[s.pos + 1] != `\n` {
		return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a literal announcement must be followed by CRLF (RFC 9051 §9)')
	}
	s.pos += 2
	if i64(s.buf.len - s.pos) < n {
		return imap_incomplete()
	}
	text := s.buf[s.pos..s.pos + int(n)].bytestr()
	s.pos += int(n)
	return ImapVal{
		kind: `l`
		text: text
	}
}

fn (mut s ImapScan) scan_atom() !ImapVal {
	start := s.pos
	mut out := []u8{}
	for s.pos < s.buf.len {
		c := s.buf[s.pos]
		if c == ` ` || c == `\r` || c == `\n` || c == `(` || c == `)` {
			break
		}
		if c == `]` && out.len > 0 {
			// A `]` closing an enclosing response code, not part of the atom.
			break
		}
		if c == `[` {
			// `BODY[…]`, `BODY[HEADER.FIELDS (Subject From)]<0.100>` — the
			// bracketed section is part of ONE atom, spaces and parentheses
			// included, and the balance is what ends it.
			mut depth := 0
			for s.pos < s.buf.len {
				b := s.buf[s.pos]
				if b == `\r` || b == `\n` {
					return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: an unbalanced `[` in a fetch item')
				}
				out << b
				s.pos++
				if b == `[` {
					depth++
				} else if b == `]` {
					depth--
					if depth == 0 {
						break
					}
				}
			}
			continue
		}
		out << c
		s.pos++
	}
	if out.len == 0 {
		return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: `${imap_quote_diag(s.buf[start..].bytestr())}` is not a token')
	}
	text := out.bytestr()
	if text == 'NIL' {
		return ImapVal{
			kind: `n`
			text: 'NIL'
		}
	}
	if imap_all_digits(text) && text.len < 19 {
		return ImapVal{
			kind: `#`
			num:  text.i64()
			text: text
		}
	}
	return ImapVal{
		kind: `a`
		text: text
	}
}

fn imap_all_digits(s string) bool {
	if s.len == 0 {
		return false
	}
	for i in 0 .. s.len {
		if s[i] < `0` || s[i] > `9` {
			return false
		}
	}
	return true
}

// scan_line_rest returns the remainder of the current line as text and
// consumes the CRLF.
fn (mut s ImapScan) scan_line_rest() !string {
	mut out := []u8{}
	for {
		if s.pos >= s.buf.len {
			return imap_incomplete()
		}
		if s.buf[s.pos] == `\r` {
			if s.pos + 1 >= s.buf.len {
				return imap_incomplete()
			}
			if s.buf[s.pos + 1] != `\n` {
				return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a bare CR in a response line')
			}
			s.pos += 2
			return out.bytestr()
		}
		if s.buf[s.pos] == `\n` {
			return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a bare LF ends no IMAP line (RFC 9051 §2.2: CRLF)')
		}
		out << s.buf[s.pos]
		s.pos++
	}
	return imap_err(imap_err_syntax, 'unreachable')
}

fn (mut s ImapScan) expect_crlf() ! {
	s.skip_spaces()
	if s.pos >= s.buf.len {
		return imap_incomplete()
	}
	if s.buf[s.pos] == `\r` {
		if s.pos + 1 >= s.buf.len {
			return imap_incomplete()
		}
		if s.buf[s.pos + 1] != `\n` {
			return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a bare CR where CRLF was expected')
		}
		s.pos += 2
		return
	}
	return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: trailing octets where the line should have ended: `${imap_quote_diag(s.buf[s.pos..].bytestr())}`')
}

fn imap_new_scan(buf []u8) ImapScan {
	return ImapScan{
		buf:          buf
		max_literal:  imap_def_max_literal_bytes
		max_literals: imap_def_max_literals_per_command
		max_depth:    imap_def_max_search_depth
	}
}

// ══════════════════════════════════════════════════════════════════════
// §3.5 parse-response
// ══════════════════════════════════════════════════════════════════════

// imap_parse_response reads ONE complete server response — tagged,
// untagged or a continuation, literals included — and reports how many
// octets it consumed.
//
// It does NOT refuse trailing octets, and that is a deliberate difference
// from `smtp:parse-reply`, which does. SMTP matches replies to commands BY
// POSITION, so a surplus reply shifts the alignment; IMAP matches by TAG
// and interleaves untagged data with everything (§5.2), so "exactly one
// response per buffer" is not a rule the protocol admits. `consumed=` is
// what the driver frames the next response with.
fn imap_parse_response(arg cx.Node) cx.Node {
	raw := arg_bytes(arg) or {
		return mk_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: parse-response expects the response octets as bytes (imap.md §3.5)')
	}
	r := imap_parse_response_bytes(raw) or {
		if imap_is_incomplete(err) {
			return imap_absence()
		}
		return imap_err_node(err)
	}
	return r
}

fn imap_parse_response_bytes(raw []u8) !cx.Node {
	mut s := imap_new_scan(raw)
	first := s.scan_value()!
	if first.kind == `a` && first.text == '+' {
		text := s.scan_line_rest()!
		return imap_el('imap-response', [imap_attr('tag', '+'), imap_attr_int('consumed',
			s.pos)], [imap_text_el('text', text.trim_space())])
	}
	if first.kind == `a` && first.text == '*' {
		return imap_parse_untagged(mut s)!
	}
	if !first.is_str() {
		return imap_err(imap_err_tag, 'E_IMAP_TAG_INVALID: a response must begin with a tag, `*` or `+`')
	}
	tag := first.str_or_empty()
	return imap_parse_status(mut s, tag, '')!
}

fn imap_parse_untagged(mut s ImapScan) !cx.Node {
	v := s.scan_value()!
	if v.kind == `#` {
		// `* 5 EXISTS` / `* 1 FETCH (…)` / `* 3 EXPUNGE` / `* 5 RECENT`
		name_tok := s.scan_value()!
		name := name_tok.str_or_empty().to_upper()
		return imap_parse_numbered(mut s, v.num, name)!
	}
	word := v.str_or_empty().to_upper()
	if word in ['OK', 'NO', 'BAD', 'BYE', 'PREAUTH'] {
		return imap_parse_status(mut s, '*', word)!
	}
	return imap_parse_data(mut s, word)!
}

fn imap_parse_numbered(mut s ImapScan, n i64, name string) !cx.Node {
	mut attrs := [imap_attr('tag', '*'), imap_attr('name', name), imap_attr_int('number', n)]
	mut items := []cx.Node{}
	if name == 'FETCH' {
		body := s.scan_value()!
		if body.kind != `(` {
			return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a FETCH response carries a parenthesized item list (RFC 9051 §7.5.2)')
		}
		items << imap_msg_of(body, n)!
	} else if name == 'RECENT' {
		// §5.5 — RFC 9051 removed `RECENT`. Tolerate and DISCARD: parse it,
		// do not surface it, do not error. `[mailbox]` has no `recent`
		// attribute in any dialect, so no caller can come to depend on one
		// and then silently stop working the day the provider ships rev2.
		attrs << imap_attr_bool('discarded', true)
	}
	s.expect_crlf()!
	attrs << imap_attr_int('consumed', s.pos)
	return imap_el('imap-response', attrs, items)
}

fn imap_parse_status(mut s ImapScan, tag string, untagged_word string) !cx.Node {
	mut word := untagged_word
	if word == '' {
		w := s.scan_value()!
		word = w.str_or_empty().to_upper()
		if word !in ['OK', 'NO', 'BAD'] {
			return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a tagged response carries OK, NO or BAD (RFC 9051 §7.1), not `${imap_quote_diag(word)}`')
		}
	}
	mut attrs := [imap_attr('tag', tag), imap_attr_atom('status', word.to_lower())]
	mut items := []cx.Node{}
	s.skip_spaces()
	if s.pos < s.buf.len && s.buf[s.pos] == `[` {
		code_tok := s.scan_value()!
		code_name, code_items, discarded := imap_response_code(code_tok)!
		if code_name != '' {
			attrs << imap_attr_atom('code', code_name)
		}
		if discarded {
			attrs << imap_attr_bool('discarded', true)
		}
		items << code_items
	}
	text := s.scan_line_rest()!
	items << imap_text_el('text', text.trim_space())
	attrs << imap_attr_int('consumed', s.pos)
	return imap_el('imap-response', attrs, items)
}

// imap_response_code reads the `[CODE args]` an OK/NO/BAD/BYE/PREAUTH may
// carry. §8: "the wire-facing IMAP response code is A VALUE this module
// returns, not a competing code space".
fn imap_response_code(v ImapVal) !(string, []cx.Node, bool) {
	if v.kind != `(` || v.items.len == 0 {
		return '', []cx.Node{}, false
	}
	name := v.items[0].str_or_empty().to_upper()
	rest := v.items[1..]
	mut items := []cx.Node{}
	mut discarded := false
	match name {
		'CAPABILITY' {
			mut caps := []string{}
			for c in rest {
				caps << c.str_or_empty()
			}
			items << imap_caps_node(caps)
		}
		'APPENDUID' {
			if rest.len >= 2 {
				items << imap_el('appenduid', [imap_attr_int('uidvalidity', rest[0].num),
					imap_attr_int('uid', rest[1].num)], [])
			}
		}
		'COPYUID' {
			if rest.len >= 3 {
				items << imap_el('copyuid', [imap_attr_int('uidvalidity', rest[0].num),
					imap_attr('from', rest[1].str_or_empty()),
					imap_attr('to', rest[2].str_or_empty())], [])
			}
		}
		'PERMANENTFLAGS' {
			if rest.len >= 1 && rest[0].kind == `(` {
				for f in rest[0].items {
					t := f.str_or_empty()
					if t == '\\Recent' {
						continue
					}
					items << imap_text_el('permanent-flag', t)
				}
			}
		}
		'UNSEEN' {
			// §5.5 — rev2 removed the `[UNSEEN n]` SELECT response code.
			// Discarded the same way `\Recent` is.
			discarded = true
		}
		else {
			for a in rest {
				if a.kind == `(` {
					for inner in a.items {
						items << imap_text_el('arg', inner.str_or_empty())
					}
				} else {
					items << imap_text_el('arg', a.str_or_empty())
				}
			}
		}
	}
	return name.to_lower(), items, discarded
}

fn imap_caps_node(caps []string) cx.Node {
	mut rev2 := false
	mut items := []cx.Node{}
	for c in caps {
		if c == '' {
			continue
		}
		if c.to_upper() == 'IMAP4REV2' {
			rev2 = true
		}
		items << imap_text_el('cap', c)
		if c.to_upper().starts_with('AUTH=') {
			items << imap_text_el('mech', c[5..])
		}
	}
	return imap_el('imap-caps', [imap_attr_bool('rev2', rev2)], items)
}

fn imap_parse_data(mut s ImapScan, name string) !cx.Node {
	mut attrs := [imap_attr('tag', '*'), imap_attr('name', name)]
	mut items := []cx.Node{}
	match name {
		'CAPABILITY' {
			mut caps := []string{}
			for {
				s.skip_spaces()
				if s.at_crlf() || s.eof() {
					break
				}
				v := s.scan_value()!
				caps << v.str_or_empty()
			}
			items << imap_caps_node(caps)
		}
		'LIST', 'LSUB', 'XLIST' {
			attr_list := s.scan_value()!
			delim := s.scan_value()!
			name_val := s.scan_value()!
			mut mb_attrs := [imap_attr('name', name_val.str_or_empty())]
			if delim.kind != `n` {
				mb_attrs << imap_attr('delimiter', delim.str_or_empty())
			}
			mut mb_items := []cx.Node{}
			if attr_list.kind == `(` {
				for a in attr_list.items {
					mb_items << imap_text_el('attr', a.str_or_empty())
				}
			}
			items << imap_el('mailbox', mb_attrs, mb_items)
		}
		'STATUS' {
			name_val := s.scan_value()!
			pairs := s.scan_value()!
			mut mb_attrs := [imap_attr('name', name_val.str_or_empty())]
			if pairs.kind == `(` {
				mut i := 0
				for i + 1 < pairs.items.len {
					key := pairs.items[i].str_or_empty().to_upper()
					val := pairs.items[i + 1].num
					match key {
						'MESSAGES' { mb_attrs << imap_attr_int('messages', val) }
						'UIDNEXT' { mb_attrs << imap_attr_int('uidnext', val) }
						'UIDVALIDITY' { mb_attrs << imap_attr_int('uidvalidity', val) }
						'UNSEEN' { mb_attrs << imap_attr_int('unseen', val) }
						'SIZE' { mb_attrs << imap_attr_int('size', val) }
						'DELETED' { mb_attrs << imap_attr_int('deleted', val) }
						'HIGHESTMODSEQ' { mb_attrs << imap_attr_int('highest-modseq', val) }
						else {}
					}
					i += 2
				}
			}
			items << imap_el('mailbox', mb_attrs, [])
		}
		'SEARCH' {
			// §5.6 arm 2/5 — the rev1 untagged SEARCH response yields the
			// SAME `[search-result]` value ESEARCH does. One vocabulary,
			// one value model, a dialect adapter at the byte layer.
			mut uids := []cx.Node{}
			for {
				s.skip_spaces()
				if s.at_crlf() || s.eof() {
					break
				}
				v := s.scan_value()!
				if v.kind == `(` {
					// rev1 CONDSTORE appends `(MODSEQ n)`.
					continue
				}
				uids << imap_el('uid', [], [cx.mk_string(v.str_or_empty())])
			}
			items << imap_el('search-result', [], uids)
		}
		'ESEARCH' {
			mut tag_attr := ''
			mut is_uid := false
			mut result_attrs := []cx.Attribute{}
			mut uids := []cx.Node{}
			for {
				s.skip_spaces()
				if s.at_crlf() || s.eof() {
					break
				}
				v := s.scan_value()!
				if v.kind == `(` {
					if v.items.len >= 2 && v.items[0].str_or_empty().to_upper() == 'TAG' {
						tag_attr = v.items[1].str_or_empty()
					}
					continue
				}
				key := v.str_or_empty().to_upper()
				if key == 'UID' {
					is_uid = true
					continue
				}
				val := s.scan_value()!
				match key {
					'ALL' {
						set := imap_parse_set(val.str_or_empty(), imap_def_max_set_cardinality,
							imap_def_max_set_bytes)!
						for rg in set.ranges {
							if rg.star {
								continue
							}
							mut u := rg.low
							for u <= rg.high {
								uids << imap_el('uid', [], [cx.mk_string(u.str())])
								u++
							}
						}
					}
					'MIN' { result_attrs << imap_attr_int('min', val.num) }
					'MAX' { result_attrs << imap_attr_int('max', val.num) }
					'COUNT' { result_attrs << imap_attr_int('count', val.num) }
					'MODSEQ' { result_attrs << imap_attr_int('modseq', val.num) }
					else {}
				}
			}
			if tag_attr != '' {
				result_attrs << imap_attr('tag', tag_attr)
			}
			result_attrs << imap_attr_bool('uid', is_uid)
			items << imap_el('search-result', result_attrs, uids)
		}
		'FLAGS' {
			list := s.scan_value()!
			if list.kind == `(` {
				for f in list.items {
					t := f.str_or_empty()
					// §5.5 — `\Recent` is dropped from every flag list.
					if t == '\\Recent' {
						continue
					}
					items << imap_text_el('flag', t)
				}
			}
		}
		'VANISHED' {
			mut earlier := false
			s.skip_spaces()
			if s.pos < s.buf.len && s.buf[s.pos] == `(` {
				mods := s.scan_value()!
				for m in mods.items {
					if m.str_or_empty().to_upper() == 'EARLIER' {
						earlier = true
					}
				}
			}
			set_tok := s.scan_value()!
			set := imap_parse_set(set_tok.str_or_empty(), imap_def_max_set_cardinality,
				imap_def_max_set_bytes)!
			for rg in set.ranges {
				if rg.star {
					continue
				}
				mut u := rg.low
				for u <= rg.high {
					items << imap_el('vanished', [imap_attr_int('uid', u)], [])
					u++
				}
			}
			if earlier {
				attrs << imap_attr_bool('earlier', true)
			}
		}
		else {
			mut data := []cx.Node{}
			for {
				s.skip_spaces()
				if s.at_crlf() || s.eof() {
					break
				}
				v := s.scan_value()!
				data << imap_val_node(v)
			}
			if data.len > 0 {
				items << imap_el('data', [], data)
			}
		}
	}
	s.expect_crlf()!
	attrs << imap_attr_int('consumed', s.pos)
	return imap_el('imap-response', attrs, items)
}

// imap_val_node renders a token tree verbatim for responses this module
// has no higher reading of. Carried rather than dropped, for the reason
// `smtp:parse-ehlo` carries an unknown extension: filtering is how a
// client quietly loses the thing it should have used.
fn imap_val_node(v ImapVal) cx.Node {
	match v.kind {
		`(` {
			mut items := []cx.Node{}
			for it in v.items {
				items << imap_val_node(it)
			}
			return imap_el('list', [], items)
		}
		`n` {
			return imap_el('nil', [], [])
		}
		`#` {
			return imap_el('num', [], [cx.mk_string(v.text)])
		}
		`q` {
			return imap_el('qstr', [], [cx.mk_string(v.text)])
		}
		`l` {
			return imap_el('literal', [], [cx.mk_string(v.text)])
		}
		else {
			return imap_el('atom', [], [cx.mk_string(v.text)])
		}
	}
}

// imap_msg_of folds a FETCH item list into §2.2's `[msg]`.
fn imap_msg_of(list ImapVal, seq i64) !cx.Node {
	mut attrs := []cx.Attribute{}
	mut items := []cx.Node{}
	mut body_octets := ''
	mut have_body := false
	mut i := 0
	for i < list.items.len {
		key := list.items[i].str_or_empty().to_upper()
		if i + 1 >= list.items.len {
			return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: the FETCH item `${imap_quote_diag(key)}` has no value')
		}
		val := list.items[i + 1]
		i += 2
		if key == 'UID' {
			attrs << imap_attr_int('uid', val.num)
		} else if key == 'RFC822.SIZE' {
			attrs << imap_attr_int('size', val.num)
		} else if key == 'INTERNALDATE' {
			attrs << imap_attr('internal-date', val.str_or_empty())
		} else if key == 'MODSEQ' {
			if val.kind == `(` && val.items.len > 0 {
				attrs << imap_attr_int('modseq', val.items[0].num)
			} else {
				attrs << imap_attr_int('modseq', val.num)
			}
		} else if key == 'FLAGS' {
			if val.kind == `(` {
				for f in val.items {
					t := f.str_or_empty()
					if t == '\\Recent' {
						continue
					}
					items << imap_text_el('flag', t)
				}
			}
		} else if key == 'ENVELOPE' {
			items << imap_envelope_of(val)
		} else if key == 'BODYSTRUCTURE' || key == 'BODY' {
			items << imap_bodystructure_of(val, '')!
		} else if key.starts_with('BODY[') || key.starts_with('BINARY[') {
			body_octets = val.str_or_empty()
			have_body = true
		}
	}
	attrs << imap_attr_int('seq', seq)
	if have_body {
		items << imap_text_el('body', body_octets)
		// §2.5 — "`fetch` with a `BODY[]` item yields an `[msg]` carrying
		// `[message …]`, parsed by `email:parse`, the SAME element
		// `smtp:serve`'s handler receives. There is no IMAP message shape."
		// The parse happens ONCE, here, rather than in every caller.
		// #1427-d moved the codec to vcx/code (Ring 1), so this reaches it
		// DIRECTLY rather than through the Ring-2 registry — which is what
		// lets the pure imap half parse a message in an artifact built
		// without the platform half at all.
		if parsed := email_stdlib_builtin('email-parse', [cx.mk_string(body_octets)]) {
			if parsed.is_element() && parsed.element().name == 'message' {
				items << parsed
			}
		}
	}
	return imap_el('msg', attrs, items)
}

// imap_envelope_of reads RFC 9051 §7.5.2's ten-field ENVELOPE.
fn imap_envelope_of(v ImapVal) cx.Node {
	if v.kind != `(` {
		return imap_el('envelope', [], [])
	}
	names := ['date', 'subject', 'from', 'sender', 'reply-to', 'to', 'cc', 'bcc',
		'in-reply-to', 'message-id']
	mut attrs := []cx.Attribute{}
	mut items := []cx.Node{}
	for idx, field in v.items {
		if idx >= names.len {
			break
		}
		if field.kind == `n` {
			continue
		}
		if field.kind == `(` {
			for addr in field.items {
				if addr.kind != `(` || addr.items.len < 4 {
					continue
				}
				mut a := [imap_attr('role', names[idx])]
				if addr.items[0].kind != `n` {
					a << imap_attr('name', addr.items[0].str_or_empty())
				}
				if addr.items[2].kind != `n` && addr.items[3].kind != `n` {
					a << imap_attr('address', '${addr.items[2].str_or_empty()}@${addr.items[3].str_or_empty()}')
				}
				items << imap_el('address', a, [])
			}
			continue
		}
		attrs << imap_attr(names[idx], field.str_or_empty())
	}
	return imap_el('envelope', attrs, items)
}

// ══════════════════════════════════════════════════════════════════════
// §3.5 parse-bodystructure
// ══════════════════════════════════════════════════════════════════════

fn imap_parse_bodystructure(arg_in cx.Node) cx.Node {
	arg := imap_unwrap(arg_in)
	if !arg.is_element() || arg.element().name != 'imap-response' {
		return mk_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: parse-bodystructure expects the [imap-response …] element parse-response returned for a FETCH (imap.md §3.5)')
	}
	for it in arg.element().items {
		if it.is_element() && it.element().name == 'msg' {
			for sub in it.element().items {
				if sub.is_element() && sub.element().name == 'bodystructure' {
					return sub
				}
			}
		}
	}
	return mk_err(imap_err_bodystructure, 'E_IMAP_BODYSTRUCTURE_INVALID: the response carries no BODYSTRUCTURE item')
}

// imap_bodystructure_of is the recursive reader. Its own code (5803)
// because it is the one response a client parses RECURSIVELY, and
// therefore the one where depth and arity attacks land.
fn imap_bodystructure_of(v ImapVal, section string) !cx.Node {
	if v.kind != `(` {
		return imap_err(imap_err_bodystructure, 'E_IMAP_BODYSTRUCTURE_INVALID: a body is a parenthesized list (RFC 9051 §7.5.2); a `${v.text}` here is a NIL or an atom standing where a body must be, which a parser that read it as "absent, carry on" would accept')
	}
	if v.items.len == 0 {
		return imap_err(imap_err_bodystructure, 'E_IMAP_BODYSTRUCTURE_INVALID: an empty body list')
	}
	if v.items[0].kind == `(` {
		// body-type-mpart = 1*body SP media-subtype
		mut parts := []cx.Node{}
		mut n := 0
		for it in v.items {
			if it.kind != `(` {
				break
			}
			n++
			child_section := if section == '' { n.str() } else { '${section}.${n}' }
			parts << imap_bodystructure_of(it, child_section)!
		}
		if n == 0 {
			return imap_err(imap_err_bodystructure, 'E_IMAP_BODYSTRUCTURE_INVALID: a multipart with no parts; RFC 9051 §7.5.2\'s body-type-mpart is `1*body SP media-subtype`, so this is not a shorter multipart — it is a shape the grammar does not admit')
		}
		if n >= v.items.len {
			return imap_err(imap_err_bodystructure, 'E_IMAP_BODYSTRUCTURE_INVALID: a multipart with no media-subtype after its parts')
		}
		subtype := v.items[n].str_or_empty()
		mut attrs := [imap_attr('type', 'multipart'), imap_attr('subtype', subtype.to_lower())]
		if section != '' {
			attrs << imap_attr('section', section)
		}
		name := if section == '' { 'bodystructure' } else { 'part' }
		return imap_el(name, attrs, parts)
	}
	// body-type-1part
	if v.items.len < 7 {
		return imap_err(imap_err_bodystructure, 'E_IMAP_BODYSTRUCTURE_INVALID: a single-part body carries at least seven fields (type, subtype, params, id, description, encoding, size) — RFC 9051 §7.5.2; ${v.items.len} were given')
	}
	mtype := v.items[0].str_or_empty().to_lower()
	subtype := v.items[1].str_or_empty().to_lower()
	mut attrs := [imap_attr('type', mtype), imap_attr('subtype', subtype)]
	mut items := []cx.Node{}
	// body-fld-param = "(" string SP string *(SP string SP string) ")" / nil
	if v.items[2].kind == `(` {
		if v.items[2].items.len % 2 != 0 {
			return imap_err(imap_err_bodystructure, 'E_IMAP_BODYSTRUCTURE_INVALID: a parameter list of odd length (${v.items[2].items.len}); RFC 9051 §7.5.2 pairs name with value, and a parser that zipped an odd list would attribute the NEXT parameter\'s name as this one\'s value')
		}
		mut k := 0
		for k + 1 < v.items[2].items.len {
			items << imap_el('param', [imap_attr('name', v.items[2].items[k].str_or_empty()),
				imap_attr('value', v.items[2].items[k + 1].str_or_empty())], [])
			k += 2
		}
	} else if v.items[2].kind != `n` {
		return imap_err(imap_err_bodystructure, 'E_IMAP_BODYSTRUCTURE_INVALID: the parameter field is a list or NIL')
	}
	if v.items[5].kind != `n` {
		attrs << imap_attr('encoding', v.items[5].str_or_empty())
	}
	attrs << imap_attr_int('size', v.items[6].num)
	sec := if section == '' { '1' } else { section }
	attrs << imap_attr('section', sec)
	if mtype == 'message' && subtype == 'rfc822' {
		// RFC 9051 §7.5.2: envelope, body, lines. The parts of the message
		// INSIDE a message/rfc822 part at section 2 are 2.1, 2.2 — the
		// embedded message neither restarts the numbering nor adds a level.
		if v.items.len < 9 {
			return imap_err(imap_err_bodystructure, 'E_IMAP_BODYSTRUCTURE_INVALID: a message/rfc822 part carries its envelope, its body and its line count (RFC 9051 §7.5.2)')
		}
		items << imap_envelope_of(v.items[7])
		inner := imap_bodystructure_of(v.items[8], sec)!
		if inner.is_element() && inner.element().name == 'part'
			&& imap_el_attr_str(*inner.element(), 'type') == 'multipart' {
			// A multipart INSIDE a message/rfc822 does not add a level
			// either: its children already carry `sec.N`.
			for sub in inner.element().items {
				items << sub
			}
		} else {
			items << imap_renumber_part(inner, '${sec}.1')
		}
	} else if mtype == 'text' {
		if v.items.len > 7 {
			attrs << imap_attr_int('lines', v.items[7].num)
		}
	}
	name := if section == '' { 'bodystructure' } else { 'part' }
	if section == '' {
		// A singlepart message still carries ONE `[part section="1"]`, so
		// section numbering is uniform and a caller never has to
		// special-case "the message is the part".
		mut part_attrs := []cx.Attribute{}
		for a in attrs {
			part_attrs << a
		}
		return imap_el(name, [imap_attr('type', mtype), imap_attr('subtype', subtype)],
			[imap_el('part', part_attrs, items)])
	}
	return imap_el(name, attrs, items)
}

fn imap_renumber_part(n cx.Node, section string) cx.Node {
	if !n.is_element() {
		return n
	}
	el := n.element()
	mut attrs := []cx.Attribute{}
	for a in el.attrs {
		if a.name == 'section' {
			continue
		}
		attrs << a
	}
	attrs << imap_attr('section', section)
	return imap_el(el.name, attrs, el.items)
}

// ══════════════════════════════════════════════════════════════════════
// §3.5 sequence-set / format-sequence-set
// ══════════════════════════════════════════════════════════════════════

struct ImapRange {
mut:
	low  i64
	high i64
	star bool // the high end is `*` — the largest, never expanded
}

struct ImapSet {
mut:
	ranges    []ImapRange
	unbounded bool
	card      i64
}

// imap_parse_set is §3.5's refusal, BEFORE expansion. "`1:4294967295` is
// refused by CARDINALITY, not expanded and then counted — which is the
// whole defense, since expanding it IS the attack."
fn imap_parse_set(spec string, max_card i64, max_bytes int) !ImapSet {
	if spec.len > max_bytes {
		return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a sequence set of ${spec.len} octets exceeds max-set-bytes (${max_bytes}); the TEXTUAL bound fires before cardinality does, because 200 000 repetitions of `1,` describe a set of ONE element and a cardinality-only bound would let them through (imap.md §5.3)')
	}
	if spec.trim_space() == '' {
		return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: an empty sequence set. An empty set is not "every message"; it is a caller error, and a verb that read it as `1:*` would delete a mailbox on an empty variable')
	}
	mut raw := []ImapRange{}
	for part in spec.split(',') {
		p := part.trim_space()
		if p == '' {
			return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: an empty element in a sequence set')
		}
		if p.contains(':') {
			halves := p.split(':')
			if halves.len != 2 {
				return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: `${imap_quote_diag(p)}` is not a range (RFC 9051 §9: seq-range = seq-number ":" seq-number)')
			}
			lo, lo_star := imap_seq_number(halves[0])!
			hi, hi_star := imap_seq_number(halves[1])!
			if lo_star && hi_star {
				raw << ImapRange{
					low:  1
					high: 0
					star: true
				}
				continue
			}
			if lo_star {
				// RFC 9051 §9 — `*:1` and `1:*` are the same set.
				raw << ImapRange{
					low:  hi
					high: 0
					star: true
				}
				continue
			}
			if hi_star {
				raw << ImapRange{
					low:  lo
					high: 0
					star: true
				}
				continue
			}
			// RFC 9051 §9 — "a range 5:1 is the same as 1:5". Normalized,
			// never refused (imap.md §9.1's own fixture).
			if lo > hi {
				raw << ImapRange{
					low:  hi
					high: lo
				}
			} else {
				raw << ImapRange{
					low:  lo
					high: hi
				}
			}
			continue
		}
		n, star := imap_seq_number(p)!
		if star {
			raw << ImapRange{
				low:  0
				high: 0
				star: true
			}
			continue
		}
		raw << ImapRange{
			low:  n
			high: n
		}
	}
	// Sort and coalesce: a set is a set, so `7,3,1` and `1,3,7` are one
	// value, and `1,2,3` is `1:3`.
	mut finite := []ImapRange{}
	mut stars := []ImapRange{}
	for r in raw {
		if r.star {
			stars << r
		} else {
			finite << r
		}
	}
	finite.sort_with_compare(fn (a &ImapRange, b &ImapRange) int {
		if a.low < b.low {
			return -1
		}
		if a.low > b.low {
			return 1
		}
		if a.high < b.high {
			return -1
		}
		if a.high > b.high {
			return 1
		}
		return 0
	})
	mut merged := []ImapRange{}
	for r in finite {
		if merged.len > 0 && r.low <= merged[merged.len - 1].high + 1 {
			if r.high > merged[merged.len - 1].high {
				merged[merged.len - 1].high = r.high
			}
			continue
		}
		merged << r
	}
	mut card := i64(0)
	for r in merged {
		card += r.high - r.low + 1
		if card > max_card {
			return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a sequence set of more than max-set-cardinality (${max_card}) messages, refused BEFORE expansion — `1:4294967295` must cost one refusal, because expanding it is the attack (imap.md §3.5)')
		}
	}
	mut out := merged.clone()
	mut lowest_star := i64(0)
	mut have_star := false
	for r in stars {
		if !have_star || r.low < lowest_star {
			lowest_star = r.low
			have_star = true
		}
	}
	if have_star {
		out << ImapRange{
			low:  lowest_star
			high: 0
			star: true
		}
	}
	return ImapSet{
		ranges:    out
		unbounded: have_star
		card:      card
	}
}

// imap_seq_number reads RFC 9051 §9's `seq-number = nz-number / "*"`.
fn imap_seq_number(s string) !(i64, bool) {
	t := s.trim_space()
	if t == '*' {
		return i64(0), true
	}
	if !imap_all_digits(t) || t.len > 18 {
		return error('${imap_err_syntax}|E_IMAP_SYNTAX: `${imap_quote_diag(t)}` is not a message number (RFC 9051 §9: nz-number or `*`)')
	}
	n := t.i64()
	if n <= 0 {
		return error('${imap_err_syntax}|E_IMAP_SYNTAX: `0` is not a message number in any context (RFC 9051 §9: seq-number = nz-number / "*")')
	}
	return n, false
}

fn imap_set_node(set ImapSet) cx.Node {
	mut items := []cx.Node{}
	for r in set.ranges {
		if r.star {
			// `low=0` is the BARE `*` — the largest message, with no lower
			// bound at all — and it is carried as 0 rather than coerced to
			// 1 so the value round-trips: `sequence-set "*"` through
			// `format-sequence-set` must read back `*`, not `1:*`, because
			// those are different sets in a mailbox whose first UID is not
			// 1.
			items << imap_el('range', [imap_attr_int('low', r.low), imap_attr('high', '*')],
				[])
			continue
		}
		items << imap_el('range', [imap_attr_int('low', r.low), imap_attr_int('high', r.high)],
			[])
	}
	return imap_el('uid-set', [imap_attr_int('cardinality', set.card),
		imap_attr_bool('unbounded', set.unbounded), imap_attr('text', imap_format_set(set))],
		items)
}

fn imap_format_set(set ImapSet) string {
	mut parts := []string{}
	for r in set.ranges {
		if r.star {
			if r.low == 0 {
				parts << '*'
			} else {
				parts << '${r.low}:*'
			}
			continue
		}
		if r.low == r.high {
			parts << r.low.str()
		} else {
			parts << '${r.low}:${r.high}'
		}
	}
	return parts.join(',')
}

fn imap_read_set(n_in cx.Node) !ImapSet {
	n := imap_unwrap(n_in)
	if !n.is_element() || n.element().name !in ['uid-set', 'set'] {
		return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: expected the [uid-set …] element sequence-set returned (imap.md §3.5)')
	}
	mut ranges := []ImapRange{}
	mut unbounded := false
	mut card := i64(0)
	for it in n.element().items {
		if !it.is_element() || it.element().name != 'range' {
			continue
		}
		el := *it.element()
		low := imap_el_attr_i64(el, 'low') or { i64(0) }
		high_s := imap_el_attr_str(el, 'high')
		if high_s == '*' {
			unbounded = true
			ranges << ImapRange{
				low:  low
				high: 0
				star: true
			}
			continue
		}
		high := high_s.i64()
		card += high - low + 1
		ranges << ImapRange{
			low:  low
			high: high
		}
	}
	if ranges.len == 0 {
		return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: a [uid-set] with no [range] children')
	}
	return ImapSet{
		ranges:    ranges
		unbounded: unbounded
		card:      card
	}
}

fn imap_sequence_set_verb(arg cx.Node) cx.Node {
	spec := arg_string(arg) or {
		return mk_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: sequence-set expects the set as a string (imap.md §3.5)')
	}
	set := imap_parse_set(spec, imap_def_max_set_cardinality, imap_def_max_set_bytes) or {
		return imap_err_node(err)
	}
	return imap_set_node(set)
}

fn imap_format_sequence_set_verb(arg cx.Node) cx.Node {
	set := imap_read_set(arg) or { return imap_err_node(err) }
	return cx.mk_string(imap_format_set(set))
}

// ══════════════════════════════════════════════════════════════════════
// §3.5 search-query — a filter is an ELEMENT, because it is a tree
// ══════════════════════════════════════════════════════════════════════

// The `scim.md` §2.2 posture, and the reason §3.5 accepts no string query
// anywhere: a string search key composed from user input is IMAP's
// injection vector, and every string that reaches the wire from an AST
// leaf is quoted or sent as a literal by `format-command`.
fn imap_search_flag_of_key(key string) string {
	return match key {
		'seen', 'unseen' { '\\Seen' }
		'answered', 'unanswered' { '\\Answered' }
		'flagged', 'unflagged' { '\\Flagged' }
		'deleted', 'undeleted' { '\\Deleted' }
		'draft', 'undraft' { '\\Draft' }
		else { '' }
	}
}

const imap_search_negated = ['unseen', 'unanswered', 'unflagged', 'undeleted', 'undraft']

// ImapKeyCount carries §5.3's `max-search-keys` across the recursion. V
// admits `mut` only on arrays, maps, pointers, structs and interfaces, so
// the counter is a struct rather than a bare int.
struct ImapKeyCount {
mut:
	n int
}

fn imap_search_query(arg cx.Node) cx.Node {
	mut ctr := ImapKeyCount{}
	node := imap_search_of_map(arg, 1, mut ctr) or { return imap_err_node(err) }
	return imap_el('search', [], [node])
}

fn imap_search_of_map(arg cx.Node, depth int, mut ctr ImapKeyCount) !cx.Node {
	if depth > imap_def_max_search_depth {
		return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a search query nested deeper than max-search-depth (${imap_def_max_search_depth}); the query-bomb class — nesting is the cheap axis for a sender and the expensive one for a server (imap.md §5.3)')
	}
	entries := arg.map_entries()
	if entries.len == 0 {
		return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: search-query expects a map of search keys (imap.md §3.5)')
	}
	mut terms := []cx.Node{}
	for e in entries {
		if e.is_decl() {
			continue
		}
		ctr.n++
		if ctr.n > imap_def_max_search_keys {
			return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: more than max-search-keys (${imap_def_max_search_keys}) search keys (imap.md §5.3)')
		}
		key := e.key_str().to_lower()
		if key == 'not' {
			terms << imap_el('not', [], [imap_search_of_map(e.value, depth + 1, mut ctr)!])
			continue
		}
		if key == 'or' || key == 'and' {
			mut kids := []cx.Node{}
			for b in imap_branch_nodes(e.value) {
				kids << imap_search_of_map(b, depth + 1, mut ctr)!
			}
			if kids.len == 0 {
				return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: the `${key}` search key takes a sequence of maps')
			}
			terms << imap_el(key, [], kids)
			continue
		}
		flag := imap_search_flag_of_key(key)
		if flag != '' {
			want := if key in imap_search_negated {
				false
			} else {
				imap_node_is_true(e.value)
			}
			leaf := imap_text_el('flag', flag)
			terms << if want { leaf } else { imap_el('not', [], [leaf]) }
			continue
		}
		if e.value.is_scalar_node() {
			terms << imap_text_el(key, cx.scalar_value_str_public(e.value.scalar_value()))
			continue
		}
		return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: the search key `${key}` takes a scalar value')
	}
	if terms.len == 0 {
		return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: search-query expects at least one search key')
	}
	if terms.len == 1 {
		return terms[0]
	}
	return imap_el('and', [], terms)
}

// imap_branch_nodes reads the branch list of an `or`/`and` key. A sequence
// value is not an `arg_items` list on every shape it can arrive in — a
// `[?for … [yield {…}]]` comprehension hands over a sequence NODE — so the
// element items are the fallback rather than wrapping the sequence itself,
// which would hand the recursion a value with no map entries and report the
// caller's nesting as a missing map.
fn imap_branch_nodes(v cx.Node) []cx.Node {
	if items := arg_items(v) {
		if items.len > 0 {
			return items
		}
	}
	if v.is_element() {
		mut out := []cx.Node{}
		for it in v.element().items {
			out << it
		}
		if out.len > 0 {
			return out
		}
	}
	return [v]
}

fn imap_node_is_true(n cx.Node) bool {
	if n.is_scalar_node() {
		return cx.scalar_value_str_public(n.scalar_value()) != 'false'
	}
	return true
}

// ══════════════════════════════════════════════════════════════════════
// §3.5 mailbox-encode / mailbox-decode — modified UTF-7 (RFC 3501 §5.1.3)
// ══════════════════════════════════════════════════════════════════════

fn imap_mailbox_check(name string, pattern bool) ! {
	if imap_has_ctl(name) {
		return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a mailbox name carries a CR, an LF or a NUL. Refused where the value is ACCEPTED rather than where it is written, because the same octet reaches a CREATE, a log line and a LIST response (imap.md §3.5)')
	}
	if name.len > imap_def_max_mailbox_name_bytes {
		return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a mailbox name of ${name.len} octets exceeds max-mailbox-name-bytes (${imap_def_max_mailbox_name_bytes}) (imap.md §5.3)')
	}
	if !pattern && (name.contains('%') || name.contains('*')) {
		return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a mailbox name carries a `%` or `*` wildcard outside a `list` pattern; under opts.pattern the same name is admitted, because that is the one place a wildcard means itself (imap.md §3.5)')
	}
}

fn imap_mailbox_encode_verb(arg cx.Node, opts cx.Node) cx.Node {
	name := arg_string(arg) or {
		return mk_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: mailbox-encode expects the name as a string (imap.md §3.5)')
	}
	pattern := imap_opt_bool(opts, 'pattern', false)
	imap_mailbox_check(name, pattern) or { return imap_err_node(err) }
	if !imap_opt_bool(opts, 'utf7', false) {
		return cx.mk_string(name)
	}
	return cx.mk_string(imap_utf7_encode(name))
}

fn imap_mailbox_decode_verb(arg cx.Node, opts cx.Node) cx.Node {
	wire := arg_string(arg) or {
		return mk_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: mailbox-decode expects the wire name as a string (imap.md §3.5)')
	}
	mut out := wire
	if imap_opt_bool(opts, 'utf7', false) {
		out = imap_utf7_decode(wire) or { return imap_err_node(err) }
	}
	// §9.1's inbound direction: a server is not trusted with the names it
	// reports. The same octet that would have been injection on the way out
	// is injection on the way in.
	imap_mailbox_check(out, imap_opt_bool(opts, 'pattern', false)) or { return imap_err_node(err) }
	return cx.mk_string(out)
}

// imap_utf7_encode is RFC 3501 §5.1.3's modified UTF-7: base64 over
// UTF-16BE with `,` for `/`, no padding, `&` shifted in and `-` shifting
// out, and a literal `&` written `&-`.
fn imap_utf7_encode(s string) string {
	runes := s.runes()
	mut out := []u8{}
	mut i := 0
	for i < runes.len {
		r := runes[i]
		if u32(r) == 0x26 {
			out << '&-'.bytes()
			i++
			continue
		}
		if u32(r) >= 0x20 && u32(r) <= 0x7e {
			out << u8(u32(r))
			i++
			continue
		}
		mut units := []u8{}
		for i < runes.len {
			c := u32(runes[i])
			if c >= 0x20 && c <= 0x7e {
				break
			}
			if c >= 0x10000 {
				v := c - 0x10000
				hi := u16(0xd800 + (v >> 10))
				lo := u16(0xdc00 + (v & 0x3ff))
				units << u8(hi >> 8)
				units << u8(hi & 0xff)
				units << u8(lo >> 8)
				units << u8(lo & 0xff)
			} else {
				units << u8(c >> 8)
				units << u8(c & 0xff)
			}
			i++
		}
		enc := base64.encode(units).trim_right('=').replace('/', ',')
		out << `&`
		out << enc.bytes()
		out << `-`
	}
	return out.bytestr()
}

fn imap_utf7_decode(s string) !string {
	mut out := []rune{}
	mut i := 0
	for i < s.len {
		if s[i] != `&` {
			out << rune(s[i])
			i++
			continue
		}
		i++
		if i < s.len && s[i] == `-` {
			out << rune(`&`)
			i++
			continue
		}
		mut enc := []u8{}
		for i < s.len && s[i] != `-` {
			enc << s[i]
			i++
		}
		if i >= s.len {
			return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: an unterminated modified-UTF-7 shift (RFC 3501 §5.1.3 ends one with `-`)')
		}
		i++ // the `-`
		mut b64 := enc.bytestr().replace(',', '/')
		for b64.len % 4 != 0 {
			b64 += '='
		}
		units := base64.decode(b64)
		if units.len % 2 != 0 {
			return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a modified-UTF-7 run that is not a whole number of UTF-16 code units')
		}
		mut k := 0
		for k + 1 < units.len {
			cu := u32(units[k]) << 8 | u32(units[k + 1])
			k += 2
			if cu >= 0xd800 && cu <= 0xdbff && k + 1 < units.len {
				lo := u32(units[k]) << 8 | u32(units[k + 1])
				k += 2
				out << rune(0x10000 + ((cu - 0xd800) << 10) + (lo - 0xdc00))
				continue
			}
			out << rune(cu)
		}
	}
	return out.string()
}

// ══════════════════════════════════════════════════════════════════════
// §3.5 format-command — the ONE writer (§4)
// ══════════════════════════════════════════════════════════════════════

// ImapEmit accumulates the command line plus the literal blocks it must
// interleave. A literal is not an escape: its length frames the octets
// exactly, which is why a value carrying a CR goes out as one rather than
// through a quoted-string escape that has no escape for CR.
struct ImapEmit {
mut:
	out      []u8
	literals bool
}

fn (mut e ImapEmit) raw(s string) {
	e.out << s.bytes()
}

fn (mut e ImapEmit) sp() {
	e.out << ` `
}

// astring writes a value by §4's fixed rule: atom when it is an IMAP
// atom, quoted when it is 7-bit, <= 1024 octets and free of `"`/`\`/CR/LF,
// literal otherwise. Fixed, so an equal command yields byte-identical
// octets and §9 can pin them.
fn (mut e ImapEmit) astring(s string) {
	if imap_is_atom(s) {
		e.raw(s)
		return
	}
	if imap_is_escapable_quotable(s) {
		e.out << `"`
		e.out << s.bytes()
		e.out << `"`
		return
	}
	e.raw('{${s.len}+}\r\n')
	e.raw(s)
	e.literals = true
}

fn imap_is_atom(s string) bool {
	if s.len == 0 {
		return false
	}
	for i in 0 .. s.len {
		c := s[i]
		if c <= 0x20 || c >= 0x7f {
			return false
		}
		if c in [u8(`(`), `)`, `{`, `%`, `*`, `"`, `\\`, `]`] {
			return false
		}
	}
	return true
}

// imap_is_list_atom admits the `%` and `*` wildcards an RFC 9051 §9
// `list-mailbox` may carry bare.
fn imap_is_list_atom(s string) bool {
	if s.len == 0 {
		return false
	}
	for i in 0 .. s.len {
		c := s[i]
		if c <= 0x20 || c >= 0x7f {
			return false
		}
		if c in [u8(`(`), `)`, `{`, `"`, `\\`, `]`] {
			return false
		}
	}
	return true
}

fn imap_is_quotable(s string) bool {
	if s.len > 1024 {
		return false
	}
	for i in 0 .. s.len {
		c := s[i]
		if c == `\r` || c == `\n` || c == 0 || c >= 0x80 {
			return false
		}
	}
	return true
}

// imap_is_escapable_quotable is §4's rule in full: a quoted string is 7-bit,
// at most 1024 octets AND free of `"`/`\`/CR/LF. A value carrying a quote or
// a backslash goes out as a LITERAL, whose length frames it exactly, rather
// than through an escape — one encoder, one rule, no second place to get the
// escaping wrong.
fn imap_is_escapable_quotable(s string) bool {
	if !imap_is_quotable(s) {
		return false
	}
	return !s.contains('"') && !s.contains('\\')
}

// qstring is the SEARCH-leaf writer. §3.5: "every string that reaches the
// wire from an AST leaf is quoted or sent as a literal; it is NEVER
// concatenated" — so a leaf is never written as a bare atom even when the
// grammar would admit one, because the atom path is the one a caller could
// smuggle a space or a parenthesis through.
fn (mut e ImapEmit) qstring(s string) {
	if imap_is_escapable_quotable(s) {
		e.out << `"`
		e.out << s.bytes()
		e.out << `"`
		return
	}
	e.raw('{${s.len}+}\r\n')
	e.raw(s)
	e.literals = true
}

fn imap_caps_have(caps cx.Node, want string) bool {
	// No capability list supplied at all — an absent `opts.caps` reads as an
	// EMPTY element, not as a non-element — means "assume rev2" (§5.6): the
	// module's single internal vocabulary, with the shim engaged only when a
	// list is present and says the peer is rev1.
	if !caps.is_element() || caps.element().name != 'imap-caps' {
		return true
	}
	for it in caps.element().items {
		if it.is_element() && it.element().name == 'cap' {
			if xpath_string_value(it).to_upper() == want.to_upper() {
				return true
			}
		}
	}
	return false
}

fn imap_caps_rev2(caps cx.Node) bool {
	if !caps.is_element() {
		return true
	}
	return imap_caps_have(caps, 'IMAP4rev2')
}

// imap_caps_or_rev2 answers "can the peer do this rev2-mandatory thing" —
// either it advertises rev2, or it advertises the extension rev2 folded in.
fn imap_caps_or_rev2(caps cx.Node, ext string) bool {
	return imap_caps_rev2(caps) || imap_caps_have(caps, ext)
}

fn imap_format_command(tag_arg cx.Node, verb_arg cx.Node, args_arg cx.Node, opts cx.Node) cx.Node {
	tag := arg_string(tag_arg) or {
		return mk_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: format-command expects the tag as a string (imap.md §3.5)')
	}
	verb_in := arg_string(verb_arg) or {
		return mk_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: format-command expects the verb as a string')
	}
	// The client-side mirror of §5.4: a CR, an LF or a NUL in our OWN
	// output is command injection into our own stream — the caller's
	// mailbox name becomes the attacker's second command. Refused rather
	// than escaped: an escaping encoder is a second place to get the
	// escaping wrong.
	for pair in [['tag', tag], ['verb', verb_in]] {
		if imap_has_ctl(pair[1]) {
			return mk_err(imap_err_syntax, 'E_IMAP_SYNTAX: the ${pair[0]} carries a CR, an LF or a NUL, which would end this command line and start another one the caller did not write (imap.md §3.5, §5.4)')
		}
	}
	args := imap_unwrap(args_arg)
	if !args.is_element() || args.element().name != 'args' {
		return mk_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: format-command expects an [args …] element carrying the command arguments (imap.md §3.5)')
	}
	caps := imap_opt_node(opts, 'caps') or { cx.mk_element(cx.Element{}) }
	b := imap_render_command(tag, verb_in.to_upper(), args, opts, caps) or {
		return imap_err_node(err)
	}
	return imap_bytes(b)
}

fn imap_args_child(args cx.Node, name string) ?cx.Node {
	for it in args.element().items {
		if it.is_element() && it.element().name == name {
			return it
		}
	}
	return none
}

fn imap_args_children(args cx.Node, name string) []cx.Node {
	mut out := []cx.Node{}
	for it in args.element().items {
		if it.is_element() && it.element().name == name {
			out << it
		}
	}
	return out
}

fn imap_render_command(tag string, verb string, args cx.Node, opts cx.Node, caps cx.Node) ![]u8 {
	mut e := ImapEmit{}
	uid := imap_opt_bool(opts, 'uid', false)
	mut effective := verb
	// §5.6's shim, arm by arm — the list is EXHAUSTIVE, and each arm is a
	// named fixture so "thin" is measured rather than asserted.
	if verb == 'LIST' && imap_opt_bool(opts, 'subscribed', false)
		&& !imap_caps_or_rev2(caps, 'LIST-EXTENDED') {
		effective = 'LSUB'
	}
	if verb in ['MOVE', 'EXPUNGE'] {
		ext := if verb == 'MOVE' { 'MOVE' } else { 'UIDPLUS' }
		if verb == 'MOVE' && !imap_caps_or_rev2(caps, ext) {
			return imap_err(imap_err_capability, 'E_IMAP_CAPABILITY_MISSING: the server offers neither IMAP4rev2 nor MOVE, and there is no copy-then-delete fallback in this module: that sequence is not atomic, it loses messages on a disconnect, and a `move` verb that sometimes duplicates and sometimes deletes is worse than a refusal (imap.md §3.4, §5.6)')
		}
		if verb == 'EXPUNGE' && uid && !imap_caps_or_rev2(caps, 'UIDPLUS') {
			return imap_err(imap_err_capability, 'E_IMAP_CAPABILITY_MISSING: the server offers neither IMAP4rev2 nor UIDPLUS, so `UID EXPUNGE` — expunging exactly the named set rather than everything flagged \\Deleted — cannot be performed (imap.md §5.6)')
		}
	}
	e.raw(tag)
	e.sp()
	if uid && effective in ['FETCH', 'STORE', 'SEARCH', 'COPY', 'MOVE', 'EXPUNGE'] {
		e.raw('UID ')
	}
	e.raw(effective)
	match effective {
		'SELECT', 'EXAMINE' {
			mb := imap_args_child(args, 'mailbox') or {
				return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: ${effective} takes a [mailbox …] argument')
			}
			e.sp()
			imap_emit_mailbox(mut e, mb, false)!
			if st := imap_args_child(args, 'sync-state') {
				el := *st.element()
				uv := imap_el_attr_i64(el, 'uidvalidity') or { i64(0) }
				ms := imap_el_attr_i64(el, 'modseq') or { i64(0) }
				e.raw(' (QRESYNC (${uv} ${ms}))')
			}
		}
		'CREATE', 'DELETE', 'SUBSCRIBE', 'UNSUBSCRIBE', 'STATUS' {
			mb := imap_args_child(args, 'mailbox') or {
				return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: ${effective} takes a [mailbox …] argument')
			}
			e.sp()
			imap_emit_mailbox(mut e, mb, false)!
			if effective == 'STATUS' {
				items := imap_args_child(args, 'items') or {
					return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: STATUS takes an [items …] argument')
				}
				e.raw(' (')
				e.raw(imap_status_items(items).join(' '))
				e.raw(')')
			}
		}
		'RENAME' {
			mbs := imap_args_children(args, 'mailbox')
			if mbs.len < 2 {
				return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: RENAME takes two [mailbox …] arguments')
			}
			e.sp()
			imap_emit_mailbox(mut e, mbs[0], false)!
			e.sp()
			imap_emit_mailbox(mut e, mbs[1], false)!
		}
		'LIST', 'LSUB' {
			mbs := imap_args_children(args, 'mailbox')
			if mbs.len < 2 {
				return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: ${effective} takes a reference and a pattern as two [mailbox …] arguments')
			}
			if effective == 'LIST' {
				mut sel := []string{}
				if imap_opt_bool(opts, 'subscribed', false) {
					sel << 'SUBSCRIBED'
				}
				if imap_opt_bool(opts, 'special-use', false) {
					sel << 'SPECIAL-USE'
				}
				if sel.len > 0 {
					e.raw(' (${sel.join(' ')})')
				}
			}
			e.sp()
			imap_emit_mailbox(mut e, mbs[0], true)!
			e.sp()
			imap_emit_mailbox(mut e, mbs[1], true)!
			if effective == 'LIST' {
				mut ret := []string{}
				if items := imap_args_child(args, 'items') {
					if imap_caps_or_rev2(caps, 'LIST-STATUS') {
						ret << 'STATUS (${imap_status_items(items).join(' ')})'
					}
				}
				if imap_opt_bool(opts, 'special-use', false) {
					ret << 'SPECIAL-USE'
				}
				if ret.len > 0 {
					e.raw(' RETURN (${ret.join(' ')})')
				}
			}
		}
		'FETCH' {
			set := imap_read_set(imap_args_child(args, 'uid-set') or {
				return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: FETCH takes a [uid-set …] argument (imap.md §3.4)')
			})!
			items := imap_args_child(args, 'items') or {
				return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: FETCH takes an [items …] argument')
			}
			e.sp()
			e.raw(imap_format_set(set))
			e.sp()
			e.raw('(')
			e.raw(imap_fetch_items(items, imap_opt_bool(opts, 'peek', true))!.join(' '))
			e.raw(')')
			cs := imap_opt_str(opts, 'changed-since')
			if cs != '' {
				if imap_opt_bool(opts, 'vanished', false) {
					e.raw(' (CHANGEDSINCE ${cs} VANISHED)')
				} else {
					e.raw(' (CHANGEDSINCE ${cs})')
				}
			}
		}
		'STORE' {
			set := imap_read_set(imap_args_child(args, 'uid-set') or {
				return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: STORE takes a [uid-set …] argument')
			})!
			e.sp()
			e.raw(imap_format_set(set))
			us := imap_opt_str(opts, 'unchanged-since')
			if us != '' {
				e.raw(' (UNCHANGEDSINCE ${us})')
			}
			mut op_name := ''
			mut op_node := cx.mk_element(cx.Element{})
			for spelling in [['flags-add', '+FLAGS'], ['flags-remove', '-FLAGS'],
				['flags-set', 'FLAGS']] {
				if n := imap_args_child(args, spelling[0]) {
					op_name = spelling[1]
					op_node = n
					break
				}
			}
			if op_name == '' {
				return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: STORE takes a [flags-add …], [flags-remove …] or [flags-set …] argument (imap.md §3.4)')
			}
			e.sp()
			e.raw(op_name)
			e.raw(' (')
			mut flags := []string{}
			for f in op_node.element().items {
				if f.is_element() && f.element().name == 'flag' {
					flags << xpath_string_value(f)
				}
			}
			e.raw(flags.join(' '))
			e.raw(')')
		}
		'COPY', 'MOVE' {
			set := imap_read_set(imap_args_child(args, 'uid-set') or {
				return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: ${effective} takes a [uid-set …] argument')
			})!
			mb := imap_args_child(args, 'mailbox') or {
				return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: ${effective} takes a [mailbox …] argument')
			}
			e.sp()
			e.raw(imap_format_set(set))
			e.sp()
			imap_emit_mailbox(mut e, mb, false)!
		}
		'EXPUNGE' {
			if s := imap_args_child(args, 'uid-set') {
				set := imap_read_set(s)!
				e.sp()
				e.raw(imap_format_set(set))
			}
		}
		'SEARCH' {
			q := imap_args_child(args, 'search') or {
				return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: SEARCH takes a [search …] AST argument; a STRING query is not accepted anywhere in this module (imap.md §3.5)')
			}
			if imap_opt_bool(opts, 'save', false) {
				e.raw(' RETURN (SAVE)')
			}
			e.sp()
			imap_emit_search(mut e, q, 0)!
		}
		'APPEND' {
			mb := imap_args_child(args, 'mailbox') or {
				return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: APPEND takes a [mailbox …] argument')
			}
			e.sp()
			imap_emit_mailbox(mut e, mb, false)!
			flags := imap_args_children(args, 'flag')
			if flags.len > 0 {
				mut fs := []string{}
				for f in flags {
					fs << xpath_string_value(f)
				}
				e.raw(' (${fs.join(' ')})')
			}
			if d := imap_args_child(args, 'internal-date') {
				e.sp()
				e.astring(xpath_string_value(d))
			}
			body := imap_args_child(args, 'body') or {
				return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: APPEND takes a [body …] argument carrying the message octets')
			}
			octets := xpath_string_value(body)
			e.raw(' {${octets.len}+}\r\n')
			e.raw(octets)
		}
		'ENABLE' {
			mut want := []string{}
			for name in ['IMAP4rev2', 'CONDSTORE', 'QRESYNC', 'UTF8=ACCEPT'] {
				if name == 'IMAP4rev2' {
					if imap_caps_have(caps, name) {
						want << name
					}
					continue
				}
				if imap_caps_have(caps, name) {
					want << name
				}
			}
			if want.len == 0 {
				want << 'IMAP4rev2'
			}
			e.sp()
			e.raw(want.join(' '))
		}
		'AUTHENTICATE' {
			mech := imap_args_child(args, 'mechanism') or {
				return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: AUTHENTICATE takes a [mechanism …] argument')
			}
			e.sp()
			e.raw(xpath_string_value(mech).to_upper())
			if ir := imap_args_child(args, 'initial-response') {
				e.sp()
				e.raw(xpath_string_value(ir))
			}
		}
		'CAPABILITY', 'NOOP', 'LOGOUT', 'UNSELECT', 'CLOSE', 'IDLE', 'DONE', 'STARTTLS' {
			// no arguments
		}
		else {
			for it in args.element().items {
				if !it.is_element() {
					continue
				}
				el := *it.element()
				match el.name {
					'atom' {
						e.sp()
						e.raw(xpath_string_value(it))
					}
					'string', 'mailbox' {
						e.sp()
						e.astring(xpath_string_value(it))
					}
					'number' {
						e.sp()
						e.raw(xpath_string_value(it))
					}
					else {}
				}
			}
		}
	}
	e.raw('\r\n')
	return e.out
}

fn imap_emit_mailbox(mut e ImapEmit, node cx.Node, pattern bool) ! {
	name := xpath_string_value(node)
	imap_mailbox_check(name, pattern)!
	if name == '' {
		e.raw('""')
		return
	}
	if pattern && imap_is_list_atom(name) {
		e.raw(name)
		return
	}
	e.astring(name)
}

fn imap_status_items(items cx.Node) []string {
	mut out := []string{}
	for it in items.element().items {
		mut key := ''
		if it.is_element() {
			key = it.element().name
		} else if it.is_scalar_node() {
			key = cx.scalar_value_str_public(it.scalar_value())
		}
		if key == '' {
			continue
		}
		out << key.to_upper().replace('-', '')
	}
	return out
}

// imap_fetch_items renders §3.4's item vocabulary. `peek` is TRUE by
// default and the rendering is where that promise is kept: a fetch that
// silently sets `\Seen` is the single most-complained-about bug in mail
// agents.
fn imap_fetch_items(items cx.Node, peek bool) ![]string {
	mut out := []string{}
	for it in items.element().items {
		if it.is_scalar_node() {
			key := cx.scalar_value_str_public(it.scalar_value()).to_upper()
			out << match key {
				'SIZE' { 'RFC822.SIZE' }
				'INTERNAL-DATE' { 'INTERNALDATE' }
				else { key.replace('-', '') }
			}
			continue
		}
		if !it.is_element() {
			continue
		}
		el := *it.element()
		match el.name {
			'body', 'binary' {
				base := if el.name == 'body' { 'BODY' } else { 'BINARY' }
				head := if peek { '${base}.PEEK' } else { base }
				sec := imap_el_attr_str(el, 'section')
				mut inside := sec
				mut fields := []string{}
				for f in el.items {
					if f.is_element() && f.element().name == 'field' {
						fields << xpath_string_value(f)
					}
				}
				if fields.len > 0 {
					inside = '${sec} (${fields.join(' ')})'
				}
				mut s := '${head}[${inside}]'
				off := imap_el_attr_str(el, 'offset')
				length := imap_el_attr_str(el, 'length')
				if off != '' && length != '' {
					s += '<${off}.${length}>'
				}
				out << s
			}
			else {
				out << el.name.to_upper().replace('-', '')
			}
		}
	}
	if out.len == 0 {
		return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: an empty [items …] list')
	}
	return out
}

// imap_emit_search renders the `[search]` AST. Every string leaf is quoted
// or sent as a LITERAL — never concatenated, which is the injection the
// AST-only design exists to close (§3.5).
fn imap_emit_search(mut e ImapEmit, node cx.Node, depth int) ! {
	if depth > imap_def_max_search_depth {
		return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a search AST nested deeper than max-search-depth (${imap_def_max_search_depth})')
	}
	if !node.is_element() {
		return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: a [search …] AST node must be an element')
	}
	el := *node.element()
	match el.name {
		'search' {
			mut first := true
			for kid in el.items {
				if !kid.is_element() {
					continue
				}
				if !first {
					e.sp()
				}
				first = false
				imap_emit_search(mut e, kid, depth + 1)!
			}
		}
		'and' {
			mut first := true
			for kid in el.items {
				if !kid.is_element() {
					continue
				}
				if !first {
					e.sp()
				}
				first = false
				imap_emit_search(mut e, kid, depth + 1)!
			}
		}
		'or' {
			mut kids := []cx.Node{}
			for kid in el.items {
				if kid.is_element() {
					kids << kid
				}
			}
			if kids.len < 2 {
				return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: an [or] search node takes two branches (RFC 9051 §6.4.4)')
			}
			// RFC 9051's OR is binary; a wider fan-out folds right.
			for i in 0 .. kids.len - 1 {
				if i > 0 {
					e.sp()
				}
				e.raw('OR')
				e.sp()
				imap_emit_search(mut e, kids[i], depth + 1)!
			}
			e.sp()
			imap_emit_search(mut e, kids[kids.len - 1], depth + 1)!
		}
		'not' {
			e.raw('NOT')
			e.sp()
			mut done := false
			for kid in el.items {
				if kid.is_element() && !done {
					imap_emit_search(mut e, kid, depth + 1)!
					done = true
				}
			}
			if !done {
				return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: a [not] search node takes one branch')
			}
		}
		'flag' {
			flag := xpath_string_value(node)
			key := imap_search_flag_key(flag)
			if key != '' {
				e.raw(key)
			} else {
				// A KEYWORD's argument is a caller string, so it goes
				// through the same quoted-or-literal writer every other AST
				// leaf does — never concatenated (§3.5).
				e.raw('KEYWORD')
				e.sp()
				e.qstring(flag)
			}
		}
		'since', 'before', 'on', 'sent-since', 'sent-before', 'sent-on' {
			e.raw(el.name.to_upper().replace('-', ''))
			e.sp()
			e.raw(imap_search_date(xpath_string_value(node)))
		}
		'larger', 'smaller', 'modseq', 'uid' {
			e.raw(el.name.to_upper())
			e.sp()
			e.raw(xpath_string_value(node))
		}
		'all', 'new', 'old' {
			e.raw(el.name.to_upper())
		}
		'header' {
			e.raw('HEADER')
			e.sp()
			e.qstring(imap_el_attr_str(el, 'name'))
			e.sp()
			e.qstring(imap_el_attr_str(el, 'value'))
		}
		else {
			e.raw(el.name.to_upper().replace('-', ''))
			e.sp()
			e.qstring(xpath_string_value(node))
		}
	}
}

// imap_search_flag_key maps a flag to RFC 9051 §6.4.4's search key: a
// SYSTEM flag has its own key, a keyword rides `KEYWORD`.
fn imap_search_flag_key(flag string) string {
	return match flag {
		'\\Seen' { 'SEEN' }
		'\\Answered' { 'ANSWERED' }
		'\\Flagged' { 'FLAGGED' }
		'\\Deleted' { 'DELETED' }
		'\\Draft' { 'DRAFT' }
		else { '' }
	}
}

const imap_month_names = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct',
	'Nov', 'Dec']

// imap_search_date renders RFC 9051 §9's `date-text` (`d-mmm-yyyy`) from an
// ISO date. No clock is read: the value comes from the caller (§4).
fn imap_search_date(s string) string {
	parts := s.split('-')
	if parts.len != 3 {
		return s
	}
	m := parts[1].int()
	if m < 1 || m > 12 {
		return s
	}
	d := parts[2].int()
	return '${d}-${imap_month_names[m - 1]}-${parts[0]}'
}

// ══════════════════════════════════════════════════════════════════════
// §3.1 capabilities (pure)
// ══════════════════════════════════════════════════════════════════════

fn imap_capabilities(arg_in cx.Node) cx.Node {
	arg := imap_unwrap(arg_in)
	if !arg.is_element() || arg.element().name != 'imap-session' {
		return mk_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: capabilities expects the [imap-session …] value connect returned (imap.md §3.1)')
	}
	for it in arg.element().items {
		if it.is_element() && it.element().name == 'imap-caps' {
			return it
		}
	}
	return imap_el('imap-caps', [imap_attr_bool('rev2', false)], [])
}

// ══════════════════════════════════════════════════════════════════════
// The Ring-1 → Ring-2 seam
// ══════════════════════════════════════════════════════════════════════
// The impure half (vcx/platform/stdlib_imap_wire.v) is Ring 2 because it
// needs `net`, and Ring 1 may not import Ring 2 (cx_partition.md §3) — but
// Ring 2 MAY import Ring 1. These exports are the WHOLE surface it reaches
// down through, which keeps §1's "one token scanner, one writer" a
// property of the build and not of anybody's discipline: the driver has no
// way to parse a response or render a command of its own.

pub fn imap_pure_call(name string, args []cx.Node) ?cx.Node {
	if r := imap_stdlib_builtin(name, args) {
		return r
	}
	if r := sasl_stdlib_builtin(name, args) {
		return r
	}
	// `bytes` too, for the ONE thing the driver needs off it: base64 for the
	// AUTHENTICATE framing, whose octets are sasl's and whose transport is
	// this module's (§3.2).
	if r := bytes_stdlib_builtin(name, args) {
		return r
	}
	return none
}

// imap_code names one §8 code. A short name rather than sixteen exported
// consts, so the band has exactly one definition site.
pub fn imap_code(short string) string {
	return match short {
		'greeting' { imap_err_greeting }
		'sequence' { imap_err_sequence }
		'syntax' { imap_err_syntax }
		'bodystructure' { imap_err_bodystructure }
		'tag' { imap_err_tag }
		'refused' { imap_err_refused }
		'tls-required' { imap_err_tls_required }
		'connection-lost' { imap_err_connection_lost }
		'auth-failed' { imap_err_auth_failed }
		'auth-unavailable' { imap_err_auth_unavailable }
		'capability' { imap_err_capability }
		'size' { imap_err_size }
		'limit' { imap_err_limit }
		'uidvalidity' { imap_err_uidvalidity }
		'handler' { imap_err_handler }
		else { imap_err_arg_invalid }
	}
}

pub fn imap_mk(name string, attrs [][]string, items []cx.Node) cx.Node {
	mut a := []cx.Attribute{cap: attrs.len}
	for pair in attrs {
		if pair.len == 2 {
			a << imap_attr(pair[0], pair[1])
		}
	}
	return imap_el(name, a, items)
}

pub fn imap_mk_atom(name string, atom_key string, atom_val string, attrs [][]string, items []cx.Node) cx.Node {
	mut a := [imap_attr_atom(atom_key, atom_val)]
	for pair in attrs {
		if pair.len == 2 {
			a << imap_attr(pair[0], pair[1])
		}
	}
	return imap_el(name, a, items)
}

pub fn imap_mk_bytes(b []u8) cx.Node {
	return imap_bytes(b)
}

pub fn imap_mk_string(s string) cx.Node {
	return cx.mk_string(s)
}

pub fn imap_mk_null() cx.Node {
	return cx.mk_element(cx.Element{ name: '__cx_null__' })
}

pub fn imap_mk_absence() cx.Node {
	return imap_absence()
}

pub fn imap_child(n cx.Node, name string) ?cx.Node {
	if !n.is_element() {
		return none
	}
	for it in n.element().items {
		if it.is_element() && it.element().name == name {
			return it
		}
	}
	return none
}

pub fn imap_children(n cx.Node, name string) []cx.Node {
	mut out := []cx.Node{}
	if !n.is_element() {
		return out
	}
	for it in n.element().items {
		if it.is_element() && it.element().name == name {
			out << it
		}
	}
	return out
}

pub fn imap_attr_of(n cx.Node, name string) string {
	if !n.is_element() {
		return ''
	}
	return imap_el_attr_str(*n.element(), name)
}

pub fn imap_text_of(n cx.Node) string {
	return xpath_string_value(n)
}

pub fn imap_opt_of_map(opts cx.Node, key string) string {
	return imap_opt_str(opts, key)
}

pub fn imap_opt_flag(opts cx.Node, key string, def bool) bool {
	return imap_opt_bool(opts, key, def)
}

pub fn imap_child_of_opts(opts cx.Node, key string) ?cx.Node {
	return imap_opt_node(opts, key)
}

pub fn imap_opt_seq(opts cx.Node, key string) []cx.Node {
	return imap_opt_items(opts, key)
}

// imap_parse_one_response is the driver's framing seam: it returns the
// parsed response and the octet count it consumed, or `none` when the
// buffer does not yet carry a whole response. The driver never decides
// where a response ends — that is a grammar question and it belongs here.
pub fn imap_parse_one_response(buf []u8) (cx.Node, int, bool) {
	r := imap_parse_response_bytes(buf) or {
		if imap_is_incomplete(err) {
			return imap_absence(), 0, false
		}
		return imap_err_node(err), buf.len, true
	}
	return r, imap_attr_of(r, 'consumed').int(), true
}

// imap_render_client_command is the driver's ONE way to put octets on the
// wire: it renders through the same writer `format-command` exposes.
pub fn imap_render_client_command(tag string, verb string, args cx.Node, opts cx.Node, caps cx.Node) ![]u8 {
	return imap_render_command(tag, verb.to_upper(), args, opts, caps)!
}

pub fn imap_set_from_spec(spec string) !cx.Node {
	set := imap_parse_set(spec, imap_def_max_set_cardinality, imap_def_max_set_bytes)!
	return imap_set_node(set)
}

pub fn imap_set_text(n cx.Node) !string {
	set := imap_read_set(n)!
	return imap_format_set(set)
}

pub fn imap_mailbox_wire(name string, utf7 bool, pattern bool) !string {
	imap_mailbox_check(name, pattern)!
	if utf7 {
		return imap_utf7_encode(name)
	}
	return name
}

pub fn imap_mailbox_local(wire string, utf7 bool) !string {
	mut out := wire
	if utf7 {
		out = imap_utf7_decode(wire)!
	}
	imap_mailbox_check(out, false)!
	return out
}

pub fn imap_caps_from_list(caps []string) cx.Node {
	return imap_caps_node(caps)
}

pub fn imap_caps_supports(caps cx.Node, want string) bool {
	return imap_caps_have(caps, want)
}

pub fn imap_caps_is_rev2(caps cx.Node) bool {
	return imap_caps_rev2(caps)
}

pub fn imap_err_value(err_code string, msg string) cx.Node {
	return mk_err(err_code, msg)
}

// imap_node_with_child appends one child to an element value. It is the
// ONE way the driver adds anything to a value the codec built — §6.2
// point 4's per-`[msg]` `[tls]` provenance, and nothing else — so there is
// no second element builder on the Ring-2 side to drift from this one.
pub fn imap_node_with_child(n cx.Node, child cx.Node) cx.Node {
	if !n.is_element() {
		return n
	}
	el := n.element()
	mut items := []cx.Node{cap: el.items.len + 1}
	for it in el.items {
		items << it
	}
	items << child
	return cx.mk_element(cx.Element{
		name:  el.name
		attrs: el.attrs
		items: items
	})
}
