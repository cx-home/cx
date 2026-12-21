module mail

import code {
	sasl_stdlib_builtin,
	arg_bytes,
	arg_items,
	arg_string,
	bytes_node,
	bytes_stdlib_builtin,
	mk_err,
	xpath_string_value,
}
import cx

// stdlib_smtp.v — the PURE half of cx-platform/smtp: the command/response
// codec of spec/03-approved/platform/smtp.md §3.4, the values §2.2 names,
// and the RFC 5321 §4.1.2 path grammar the state machine reads through.
// (RULED: 1085-a, 1085-b — #1085, Lane M item M1.)
//
// The state machine itself is stdlib_smtp_server.v (same module, same
// purity); the impure client and serve loop are
// vcx/platform/stdlib_smtp_wire.v, because they are the only parts that
// touch a socket and `net` is Ring 2.
//
// ── Why the split is where it is (§2.1) ─────────────────────────────────
// Everything that decides MEANING is here and is pure: what a reply line
// means, whether a command line is well-formed, where a body ends.
// Everything that touches a socket does NOTHING but move octets between
// this core and `net`. That is oidc's offline seam applied to a wire
// protocol, and it is what makes conformance/platform/smtp.cxd possible:
// every hostile input in that corpus is a `bytes` argument to a function
// in this file or its sibling, with no listener, no port and no
// capability. An implementation that moved any check into the driver
// would be caught by the corpus failing to see it.
//
// ── ONE codec, two drivers (§1) ─────────────────────────────────────────
// A client and a server written against two separate readings of RFC 5321
// disagree at exactly the places that matter — line-length limits,
// dot-stuffing, bare LF, the enhanced-status grammar — and the
// disagreement is invisible until a third party's mail is silently
// corrupted. `smtp_reply_octets` here is the ONLY reply serializer and
// `smtp_parse_reply` the only reply parser, so our client reads what our
// server writes by construction and #1417's two-process lane measures the
// agreement per commit rather than assuming it.
//
// ── Strictness, restated because it is the whole defense (§5.3) ─────────
// A bare LF and a bare CR are CXER5703 in BOTH directions. This is
// stricter than "be liberal in what you accept", and deliberately: the
// entire SMTP-smuggling class is two implementations disagreeing about
// which byte sequence ends a message. Normalizing is precisely how they
// come to disagree.

// ── §8 error codes, band CXER5700–5799 (governance.md §9.6) ─────────────
const smtp_err_greeting = 'cx-err:CXER5700' // E_SMTP_GREETING_INVALID
const smtp_err_sequence = 'cx-err:CXER5701' // E_SMTP_SEQUENCE
const smtp_err_syntax = 'cx-err:CXER5702' // E_SMTP_SYNTAX
const smtp_err_line_ending = 'cx-err:CXER5703' // E_SMTP_LINE_ENDING
const smtp_err_refused = 'cx-err:CXER5704' // E_SMTP_REFUSED
const smtp_err_connection_lost = 'cx-err:CXER5705' // E_SMTP_CONNECTION_LOST
const smtp_err_tls_required = 'cx-err:CXER5706' // E_SMTP_TLS_REQUIRED
const smtp_err_tls_policy = 'cx-err:CXER5707' // E_SMTP_TLS_POLICY
const smtp_err_auth_failed = 'cx-err:CXER5708' // E_SMTP_AUTH_FAILED
const smtp_err_auth_unavailable = 'cx-err:CXER5709' // E_SMTP_AUTH_UNAVAILABLE
const smtp_err_arg_invalid = 'cx-err:CXER5710' // E_SMTP_ARG_INVALID
const smtp_err_size_exceeded = 'cx-err:CXER5711' // E_SMTP_SIZE_EXCEEDED
const smtp_err_utf8_unsupported = 'cx-err:CXER5712' // E_SMTP_UTF8_UNSUPPORTED
const smtp_err_limit = 'cx-err:CXER5713' // E_SMTP_LIMIT
const smtp_err_handler_failed = 'cx-err:CXER5714' // E_SMTP_HANDLER_FAILED

// ── dispatch ────────────────────────────────────────────────────────────
// The pure names. The impure ones (submit/connect/send/reset/quit/serve/
// listen/accept-iter/exchange-delivery/respond/stop) are registered from
// vcx/platform/ring2_register.v — they need `net`, and Ring 1 may not
// import Ring 2 (cx_partition.md §3).
fn smtp_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'smtp-parse-reply' {
			if args.len < 1 {
				return none
			}
			return smtp_parse_reply(args[0])
		}
		'smtp-format-command' {
			if args.len < 2 {
				return none
			}
			opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{}) }
			return smtp_format_command(args[0], args[1], opts)
		}
		'smtp-parse-ehlo' {
			if args.len < 1 {
				return none
			}
			return smtp_parse_ehlo(args[0])
		}
		'smtp-enhanced-status' {
			if args.len < 1 {
				return none
			}
			return smtp_enhanced_status(args[0])
		}
		'smtp-dot-stuff' {
			if args.len < 1 {
				return none
			}
			return smtp_dot_transform(args[0], true)
		}
		'smtp-dot-unstuff' {
			if args.len < 1 {
				return none
			}
			return smtp_dot_transform(args[0], false)
		}
		'smtp-server-init' {
			if args.len < 1 {
				return none
			}
			opts := if args.len > 1 { args[1] } else { cx.mk_element(cx.Element{}) }
			return smtp_server_init(args[0], opts)
		}
		'smtp-server-step' {
			if args.len < 2 {
				return none
			}
			return smtp_server_step(args[0], args[1])
		}
		'smtp-capabilities' {
			if args.len < 1 {
				return none
			}
			return smtp_capabilities(args[0])
		}
		else {
			return none
		}
	}
}

// ── value builders ──────────────────────────────────────────────────────

fn smtp_attr(name string, v string) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_string(v)
	}
}

fn smtp_attr_int(name string, v i64) cx.Attribute {
	return cx.Attribute{
		name:      name
		value:     cx.sv_of(v)
		has_dtype: true
		dtype:     .int_type
	}
}

fn smtp_attr_bool(name string, v bool) cx.Attribute {
	return cx.Attribute{
		name:      name
		value:     cx.sv_of(v)
		has_dtype: true
		dtype:     .bool_type
	}
}

// smtp_attr_atom writes an ATOM-typed attribute. The atom's stored value
// carries no leading `:` (cx/atom_test.v), which is what makes
// `[$string $step@action]` render `continue` and not `:continue`.
fn smtp_attr_atom(name string, v string) cx.Attribute {
	return cx.Attribute{
		name:      name
		value:     cx.sv_string(v)
		has_dtype: true
		dtype:     .atom_type
	}
}

fn smtp_el(name string, attrs []cx.Attribute, items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  name
		attrs: attrs
		items: items
	})
}

// smtp_absence returns the CX absence channel `()`. `enhanced-status`
// yields THIS and not an empty element when the reply carries no enhanced
// code (§3.4): "no enhanced status was stated" and "the enhanced status is
// the empty string" are different facts, and a caller branching on the
// second is branching on a value the peer never sent.
fn smtp_absence() cx.Node {
	return cx.mk_element(cx.Element{ name: '__cx_seq__' })
}

fn smtp_bytes(b []u8) cx.Node {
	return bytes_node(b)
}

// smtp_unwrap peels a one-node NODE-SET down to the node itself.
//
// It exists because `$step/state` — the only way a CX caller can reach the
// state out of a `[smtp-step …]`, and the way §3.5's own example reads —
// evaluates to a node-set, not to a bare element. A reader that demanded a
// bare element would make the documented call shape a CXER5710, which is
// the kind of "correct but unusable" seam a corpus catches and a spec
// cannot. A set of MORE than one node is left alone: that is genuinely
// ambiguous and the refusal is the right answer.
fn smtp_unwrap(n cx.Node) cx.Node {
	if !n.is_element() {
		return n
	}
	el := n.element()
	if el.name != '__cx_seq__' && el.name != '' {
		return n
	}
	if el.items.len == 1 {
		return smtp_unwrap(el.items[0])
	}
	return n
}

// smtp_opt_node reads one key off an `$opts::map {}` argument, as a NODE
// (the element-valued options: `tls`, `peer`, `params`, `policy`). The
// attribute form is accepted for the same reason http_map_entry_str
// accepts it: an options value assembled from a document arrives as an
// element, not as a map literal.
fn smtp_opt_node(opts cx.Node, key string) ?cx.Node {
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

// smtp_opt_str reads one SCALAR option. It is written here rather than
// borrowed from `http` deliberately: `http_map_entry_str` lives in the
// http-client PACK file, which a `-d cx_no_pack_http_client` profile
// compiles out — and the pure half of this module must be reachable in
// every profile, because §9.1's whole corpus runs against it. A pure codec
// that stopped existing when a network pack was excluded would be a purity
// claim that is only true when nothing else changes.
fn smtp_opt_str(opts cx.Node, key string) string {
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

// smtp_opt_of_map exposes the same reader to the Ring-2 driver, so an
// option means the same thing on both sides of the ring boundary.
pub fn smtp_opt_of_map(opts cx.Node, key string) string {
	return smtp_opt_str(opts, key)
}

// ── §5.3 the line scanner ───────────────────────────────────────────────
// Every line in this module — command and DATA alike — comes through
// here, which is how "CRLF and only CRLF" is ONE rule with ONE
// implementation rather than a rule restated at four call sites.

enum SmtpLineStatus {
	ok
	incomplete
	bare_lf
	bare_cr
}

struct SmtpLine {
	text   string
	next   int
	status SmtpLineStatus
}

// smtp_next_line reads one CRLF-terminated line out of `buf` starting at
// `from`.
//
// A trailing lone `\r` at the very END of the buffer is `incomplete`, NOT
// a bare CR: the CRLF pair may be split across feeds, and §3.5 says
// octets "may split a line, a literal, or a `CRLF` pair". That single
// branch is the whole fragmentation defense — a scanner that judged the
// `\r` before seeing what follows it refuses the conforming sender whose
// TCP segment happened to end there, and one that buffers indefinitely
// never terminates. conformance/platform/smtp.cxd smtp-007 is the pin.
fn smtp_next_line(buf []u8, from int) SmtpLine {
	mut i := from
	for i < buf.len {
		c := buf[i]
		if c == `\n` {
			// A `\n` reached here has no `\r` before it (the `\r` branch
			// below consumes the pair), so it is a bare LF.
			return SmtpLine{
				text:   ''
				next:   i + 1
				status: .bare_lf
			}
		}
		if c == `\r` {
			if i + 1 >= buf.len {
				return SmtpLine{
					text:   ''
					next:   from
					status: .incomplete
				}
			}
			if buf[i + 1] == `\n` {
				return SmtpLine{
					text:   buf[from..i].bytestr()
					next:   i + 2
					status: .ok
				}
			}
			return SmtpLine{
				text:   ''
				next:   i + 1
				status: .bare_cr
			}
		}
		i++
	}
	return SmtpLine{
		text:   ''
		next:   from
		status: .incomplete
	}
}

fn smtp_has_bare_crlf(s string) bool {
	return s.contains('\r') || s.contains('\n')
}

fn smtp_has_nul(s string) bool {
	for i in 0 .. s.len {
		if s[i] == 0 {
			return true
		}
	}
	return false
}

// ── §3.4 parse-reply ────────────────────────────────────────────────────

// smtp_parse_reply reads ONE complete reply — a single `250 text` line or
// a `250-…`/`250 …` multiline group — out of EXACTLY the octets it was
// given.
//
// "Exactly" is the pipelining defense (§4.3). Replies are matched to
// commands BY POSITION in the group, so a buffer carrying MORE than one
// complete reply is the sixth reply in a group of five and a buffer
// carrying less than one is the missing fifth — each shifts the alignment
// by one and turns a `250` meant for one recipient into the answer for
// another. Both are CXER5702 rather than a best-effort parse, because a
// best-effort parse is how the shift becomes invisible.
fn smtp_parse_reply(arg cx.Node) cx.Node {
	raw := arg_bytes(arg) or {
		return mk_err(smtp_err_syntax, 'E_SMTP_SYNTAX: parse-reply expects the reply octets as bytes (smtp.md §3.4)')
	}
	mut pos := 0
	mut group_code := -1
	mut lines := []string{}
	for {
		ln := smtp_next_line(raw, pos)
		match ln.status {
			.bare_lf {
				return mk_err(smtp_err_line_ending, 'E_SMTP_LINE_ENDING: a reply line ended with a bare LF; RFC 5321 §4.2 terminates every reply line with CRLF and §5.3 refuses the alternative in both directions rather than normalizing it')
			}
			.bare_cr {
				return mk_err(smtp_err_line_ending, 'E_SMTP_LINE_ENDING: a reply line carries a bare CR')
			}
			.incomplete {
				if lines.len == 0 {
					return mk_err(smtp_err_syntax, 'E_SMTP_SYNTAX: the reply octets do not carry one complete CRLF-terminated reply — a group of N commands answered with fewer than N replies is a pipelining desync (smtp.md §4.3), not a short read to be retried')
				}
				return mk_err(smtp_err_syntax, 'E_SMTP_SYNTAX: the reply group is unterminated — every line but the last carries `<code>-` and the last carries `<code> ` (RFC 5321 §4.2.1)')
			}
			.ok {}
		}
		// §5.2's line bound applies to a reply exactly as to a command:
		// RFC 5321 §4.5.3.1.6 is 1000 octets INCLUDING the CRLF.
		if ln.next - pos > smtp_default_max_line_bytes {
			return mk_err(smtp_err_syntax, 'E_SMTP_SYNTAX: a reply line of ${ln.next - pos} octets exceeds the ${smtp_default_max_line_bytes}-octet bound of RFC 5321 §4.5.3.1.6')
		}
		text := ln.text
		if text.len < 3 {
			return mk_err(smtp_err_syntax, 'E_SMTP_SYNTAX: a reply line shorter than its three-digit code: "${smtp_quote(text)}"')
		}
		for k in 0 .. 3 {
			if text[k] < `0` || text[k] > `9` {
				return mk_err(smtp_err_syntax, 'E_SMTP_SYNTAX: "${smtp_quote(text)}" does not begin with a three-digit reply code (RFC 5321 §4.2: Reply-code = %x32-35 %x30-35 %x30-39) — a leading space, a non-digit or a shifted line is exactly how an injected reply hides')
			}
		}
		this_code := text[..3].int()
		if this_code < 200 || this_code > 599 {
			return mk_err(smtp_err_syntax, 'E_SMTP_SYNTAX: reply code ${this_code} is outside 200-599; RFC 5321 §4.2.1 defines 2yz through 5yz and nothing else')
		}
		if group_code == -1 {
			group_code = this_code
		} else if this_code != group_code {
			return mk_err(smtp_err_syntax, 'E_SMTP_SYNTAX: a multiline reply group changed code mid-group (${group_code} then ${this_code}); RFC 5321 §4.2.1 requires every line of one group to carry the same code, and a group that does not is either a broken server or an injected line')
		}
		mut more := false
		mut body := ''
		if text.len == 3 {
			// `250<CRLF>` — legal: RFC 5321 §4.2's textstring is optional.
			body = ''
		} else if text[3] == ` ` {
			body = text[4..]
		} else if text[3] == `-` {
			more = true
			body = text[4..]
		} else {
			return mk_err(smtp_err_syntax, 'E_SMTP_SYNTAX: "${smtp_quote(text)}" separates its code from its text with neither a space nor a hyphen (RFC 5321 §4.2.1)')
		}
		lines << body
		pos = ln.next
		if !more {
			break
		}
	}
	if pos != raw.len {
		return mk_err(smtp_err_syntax, 'E_SMTP_SYNTAX: ${raw.len - pos} octet(s) follow the complete reply — a second reply where one was expected shifts every later reply onto the wrong command (smtp.md §4.3), and an unsolicited reply before any command is the same octets arriving where nothing was asked')
	}
	mut items := []cx.Node{}
	for l in lines {
		items << smtp_el('line', [], [cx.mk_string(l)])
	}
	return smtp_el('smtp-reply', [smtp_attr_int('code', group_code)], items)
}

// smtp_quote renders a hostile line for a diagnostic without letting its
// own control octets reach the log line that reports it.
fn smtp_quote(s string) string {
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

// ── §3.4 enhanced-status ────────────────────────────────────────────────

// smtp_enhanced_status lifts RFC 3463's `class.subject.detail` out of the
// first text word.
//
// §3.4 phrases the rule as "when the server advertised
// ENHANCEDSTATUSCODES", and a PURE verb handed one reply cannot see an
// advertisement. The only honest reading it CAN make is the one it has the
// evidence for: the first word is an enhanced code when it parses as one
// AND its class digit agrees with the reply's first digit. `4.1.1` on a
// `550` is not an enhanced status — it is a message that happens to start
// with a version number — and believing it would tell a caller a permanent
// failure was temporary, which is the one mistake that turns an
// undeliverable address into an infinite retry loop.
fn smtp_enhanced_status(arg_in cx.Node) cx.Node {
	arg := smtp_unwrap(arg_in)
	// A reply value is named `smtp-reply` standing alone (§2.2) and `reply`
	// where it rides a container — `[smtp-step … [reply …]]` (§3.5) and
	// `[smtp-result … [reply …]]` (§3.1). One value, two role names, both
	// written into the spec; reading either is not dual-accept.
	if !arg.is_element() || arg.element().name !in ['smtp-reply', 'reply'] {
		return mk_err(smtp_err_arg_invalid, 'E_SMTP_ARG_INVALID: enhanced-status expects an [smtp-reply …] element (smtp.md §3.4)')
	}
	el := *arg.element()
	reply_code := smtp_el_attr_int(el, 'code') or { return smtp_absence() }
	mut first := ''
	for it in el.items {
		if it.is_element() && it.element().name == 'line' {
			first = xpath_string_value(it)
			break
		}
	}
	word := first.all_before(' ')
	parts := word.split('.')
	if parts.len != 3 {
		return smtp_absence()
	}
	for p in parts {
		if p.len == 0 || p.len > 3 {
			return smtp_absence()
		}
		for i in 0 .. p.len {
			if p[i] < `0` || p[i] > `9` {
				return smtp_absence()
			}
		}
	}
	// RFC 3463 §2: only 2, 4 and 5 are defined classes, and the class must
	// agree with the reply's own first digit.
	if parts[0] !in ['2', '4', '5'] {
		return smtp_absence()
	}
	if parts[0][0] != u8(`0`) + u8(reply_code / 100) {
		return smtp_absence()
	}
	return smtp_el('enhanced', [
		smtp_attr('code', word),
		smtp_attr('class', parts[0]),
		smtp_attr('subject', parts[1]),
		smtp_attr('detail', parts[2]),
	], [])
}

fn smtp_el_attr_int(el cx.Element, name string) ?int {
	sv := el.attr_val(name) or { return none }
	return cx.scalar_value_str_public(sv).int()
}

fn smtp_el_attr_str(el cx.Element, name string) string {
	sv := el.attr_val(name) or { return '' }
	return cx.scalar_value_str_public(sv)
}

// ── §3.4 parse-ehlo ─────────────────────────────────────────────────────

// smtp_parse_ehlo reads the `250` group an `EHLO` was answered with into
// `[smtp-caps domain= size= [ext name=… …] …]`.
//
// §4.1: "the client's behavior is a pure function of it — no extension is
// used that was not advertised, and no extension's absence is worked
// around silently". So an ext this module has never heard of is carried
// VERBATIM rather than filtered: filtering is how a client quietly loses
// the mechanism it should have picked, and the Gmail row of the corpus
// (two Google-private AUTH mechanisms) is what measures that it does not.
fn smtp_parse_ehlo(arg_in cx.Node) cx.Node {
	arg := smtp_unwrap(arg_in)
	if !arg.is_element() || arg.element().name !in ['smtp-reply', 'reply'] {
		return mk_err(smtp_err_arg_invalid, 'E_SMTP_ARG_INVALID: parse-ehlo expects an [smtp-reply …] element from parse-reply (smtp.md §3.4)')
	}
	el := *arg.element()
	reply_code := smtp_el_attr_int(el, 'code') or { 0 }
	if reply_code != 250 {
		return mk_err(smtp_err_syntax, 'E_SMTP_SYNTAX: parse-ehlo was handed a ${reply_code} reply; an EHLO answered with anything but 250 is a refusal to be surfaced (CXER5700 on a greeting, CXER5704 on a command), not a capability list to read extensions out of')
	}
	mut lines := []string{}
	for it in el.items {
		if it.is_element() && it.element().name == 'line' {
			lines << xpath_string_value(it)
		}
	}
	mut attrs := []cx.Attribute{}
	mut exts := []cx.Node{}
	if lines.len > 0 {
		// RFC 5321 §4.1.1.1: the first line of the EHLO response is the
		// server's own domain, optionally followed by greeting text.
		attrs << smtp_attr('domain', lines[0].trim_space().all_before(' '))
	}
	mut size_attr := ''
	for i in 1 .. lines.len {
		raw := lines[i].trim_space()
		if raw == '' {
			continue
		}
		// RFC 5321 §4.1.1.1's ehlo-line = ehlo-keyword *( SP ehlo-param ).
		// The keyword is case-insensitive (§2.4), so it is folded up; the
		// PARAMS are not and are carried verbatim.
		words := raw.split(' ').filter(it != '')
		name := words[0].to_upper()
		params := words[1..].clone()
		if name == 'SIZE' && params.len > 0 {
			size_attr = params[0]
		}
		mut kids := []cx.Node{}
		if name == 'AUTH' {
			// RFC 4954 §4 spells it `AUTH PLAIN LOGIN`; a long-deployed
			// broken form spells it `AUTH=PLAIN LOGIN` on the SAME line.
			// Both are read here because both are on the wire, and the
			// alternative is losing the mechanism list against the servers
			// that still emit the second.
			mut mechs := []string{}
			for p in params {
				mechs << p
			}
			if words[0].contains('=') {
				mechs.prepend(words[0].all_after('='))
			}
			for m in mechs {
				if m != '' {
					kids << smtp_el('mech', [], [cx.mk_string(m)])
				}
			}
		} else {
			for p in params {
				kids << smtp_el('param', [], [cx.mk_string(p)])
			}
		}
		exts << smtp_el('ext', [smtp_attr('name', name.all_before('='))], kids)
	}
	if size_attr != '' {
		attrs << smtp_attr('size', size_attr)
	}
	return smtp_el('smtp-caps', attrs, exts)
}

// ── §3.4 format-command ─────────────────────────────────────────────────

// smtp_esmtp_param is one `[param name= value=]`.
struct SmtpParam {
	name  string
	value string
	bare  bool // no `=value` at all (RFC 6531's SMTPUTF8)
}

// smtp_mail_param_order / smtp_rcpt_param_order are §4's deterministic
// orders. They exist so an equal envelope yields BYTE-IDENTICAL command
// lines: without them a diff in #1417's two-process lane could be a map
// iteration order rather than a real difference, and a byte pin in the
// corpus could not be written at all.
const smtp_mail_param_order = ['SIZE', 'BODY', 'SMTPUTF8', 'RET', 'ENVID']
const smtp_rcpt_param_order = ['NOTIFY', 'ORCPT']

fn smtp_format_command(verb_arg cx.Node, arg_arg cx.Node, opts cx.Node) cx.Node {
	verb := arg_string(verb_arg) or {
		return mk_err(smtp_err_arg_invalid, 'E_SMTP_ARG_INVALID: format-command expects the verb as a string (smtp.md §3.4)')
	}
	arg := arg_string(arg_arg) or {
		return mk_err(smtp_err_arg_invalid, 'E_SMTP_ARG_INVALID: format-command expects the argument as a string; pass "" for a bare verb')
	}
	// The client-side mirror of §5.4. A CR, an LF or a NUL anywhere in our
	// OWN output is command injection into our own stream — the caller's
	// address becomes the attacker's second command. Refused rather than
	// escaped: an escaping encoder is a second place to get the escaping
	// wrong, which is the argument sasl.md §7.1 makes for the gs2 header.
	for pair in [['verb', verb], ['argument', arg]] {
		if smtp_has_bare_crlf(pair[1]) || smtp_has_nul(pair[1]) {
			return mk_err(smtp_err_syntax, 'E_SMTP_SYNTAX: the ${pair[0]} carries a CR, an LF or a NUL, which would end this command line and start another one the caller did not write (smtp.md §5.4)')
		}
	}
	params := smtp_read_params(opts) or { return err_node_of(err) }
	order := match verb.to_upper() {
		'MAIL' { smtp_mail_param_order }
		'RCPT' { smtp_rcpt_param_order }
		else { []string{} }
	}
	mut line := verb
	if arg != '' {
		line += ' ' + arg
	}
	mut emitted := []bool{len: params.len}
	for want in order {
		for i, p in params {
			if !emitted[i] && p.name.to_upper() == want {
				line += ' ' + smtp_param_image(p)
				emitted[i] = true
			}
		}
	}
	// "then caller extras in input order" (§4).
	for i, p in params {
		if !emitted[i] {
			line += ' ' + smtp_param_image(p)
			emitted[i] = true
		}
	}
	return smtp_bytes((line + '\r\n').bytes())
}

fn smtp_param_image(p SmtpParam) string {
	if p.bare {
		return p.name
	}
	return '${p.name}=${p.value}'
}

// smtp_read_params reads `opts.params` — a sequence of `[param name=
// value=]` elements, the same children `[envelope [mail-from …]]` carries,
// so a caller never re-shapes an envelope to format a command from it.
fn smtp_read_params(opts cx.Node) ![]SmtpParam {
	mut out := []SmtpParam{}
	node := smtp_opt_node(opts, 'params') or { return out }
	items := arg_items(node) or { [node] }
	for it in items {
		if !it.is_element() || it.element().name != 'param' {
			continue
		}
		el := *it.element()
		name := smtp_el_attr_str(el, 'name')
		if name == '' {
			return error('${smtp_err_syntax}|E_SMTP_SYNTAX: a [param …] with no name=')
		}
		if smtp_has_bare_crlf(name) || smtp_has_nul(name) {
			return error('${smtp_err_syntax}|E_SMTP_SYNTAX: an ESMTP parameter name carries a CR, an LF or a NUL')
		}
		mut has_value := false
		mut value := ''
		if sv := el.attr_val('value') {
			has_value = true
			value = cx.scalar_value_str_public(sv)
		}
		if smtp_has_bare_crlf(value) || smtp_has_nul(value) {
			return error('${smtp_err_syntax}|E_SMTP_SYNTAX: the ESMTP parameter ${name} carries a CR, an LF or a NUL in its value')
		}
		out << SmtpParam{
			name:  name
			value: value
			bare:  !has_value
		}
	}
	return out
}

// err_node_of converts the `<code>|<message>` carrier a reader raises back
// into an err VALUE at the dispatch boundary — the oidc/sasl convention,
// so a refusal deep in a reader still reaches the caller as a catchable
// value rather than a thrown EvalError.
fn err_node_of(e IError) cx.Node {
	msg := e.msg()
	idx := msg.index('|') or { return mk_err(smtp_err_syntax, msg) }
	return mk_err(msg[..idx], msg[idx + 1..])
}

// ── §3.4 / §5.3 dot-stuff and dot-unstuff ───────────────────────────────

// smtp_dot_transform implements RFC 5321 §4.5.2 transparency in both
// directions: stuffing prepends exactly ONE `.` to every line already
// beginning with one, and unstuffing removes exactly one.
//
// "Exactly one" is what makes the two functions an EXACT inverse pair
// (§5.3.6), and the pair being exact is the whole reason the verbs are
// public: a client and a server that disagree about transparency corrupt
// every message with a dot-led line, silently, in a way neither side can
// see. A body carrying a bare CR or LF is CXER5703 before either
// transformation runs, which is both §1.2's rule and the precondition that
// makes the inverse exact rather than approximately exact.
//
// The FINAL line need not be CRLF-terminated and is still a line: a
// stuffer that keyed on the following CRLF would leave the one dot that
// ends the transmission unprotected, which is the bug in its most
// expensive form.
fn smtp_dot_transform(arg cx.Node, stuff bool) cx.Node {
	body := arg_bytes(arg) or {
		verb := if stuff { 'dot-stuff' } else { 'dot-unstuff' }
		return mk_err(smtp_err_arg_invalid, 'E_SMTP_ARG_INVALID: ${verb} expects the body octets as bytes (smtp.md §3.4)')
	}
	mut out := []u8{cap: body.len + 16}
	mut i := 0
	mut at_line_start := true
	for i < body.len {
		c := body[i]
		if c == `\r` {
			if i + 1 >= body.len || body[i + 1] != `\n` {
				return mk_err(smtp_err_line_ending, 'E_SMTP_LINE_ENDING: the body carries a bare CR at octet ${i}; RFC 5321 §2.3.8 admits CR and LF only as the CRLF pair, and smtp.md §5.3 refuses rather than normalizes because normalizing is how a sender and a receiver come to disagree about where the message ends')
			}
			out << `\r`
			out << `\n`
			i += 2
			at_line_start = true
			continue
		}
		if c == `\n` {
			return mk_err(smtp_err_line_ending, 'E_SMTP_LINE_ENDING: the body carries a bare LF at octet ${i}; see smtp.md §5.3')
		}
		if at_line_start && c == `.` {
			if stuff {
				out << `.`
				out << `.`
			}
			// unstuffing DROPS this one dot and copies the rest.
			i++
			at_line_start = false
			continue
		}
		out << c
		i++
		at_line_start = false
	}
	return smtp_bytes(out)
}

// ── §5.4 the path grammar (RFC 5321 §4.1.2, NOT RFC 5322) ──────────────

// SmtpPath is a parsed reverse- or forward-path.
struct SmtpPath {
	mailbox string
	params  []SmtpParam
}

// smtp_parse_path reads `FROM:<…>` / `TO:<…>` plus its ESMTP parameters.
//
// RFC 5321 §4.1.2's path grammar and RFC 5322's address grammar are NOT
// the same language, which is why reusing `email:parse-address` here would
// be wrong (§5.4): a path has no display name, no comments, no folding and
// no group syntax, and a parser that admitted those would admit an address
// the next hop reads differently.
//
// Every refusal below happens BEFORE the value is stored anywhere — a
// `RCPT TO` value that reaches a log, a `Received:` header or a DSN
// carrying a newline is header injection with a different entry point.
fn smtp_parse_path(arg string, keyword string, allow_empty bool, max_path int) !SmtpPath {
	up := arg.to_upper()
	if !up.starts_with(keyword) {
		return error('${smtp_err_syntax}|E_SMTP_SYNTAX: expected `${keyword}<…>` (RFC 5321 §4.1.1.2/§4.1.1.3), got "${smtp_quote(arg)}"')
	}
	rest := arg[keyword.len..].trim_left(' ')
	if !rest.starts_with('<') {
		return error('${smtp_err_syntax}|E_SMTP_SYNTAX: a path must be bracketed `<…>` (RFC 5321 §4.1.2); "${smtp_quote(rest)}" is not')
	}
	close := rest.index('>') or {
		return error('${smtp_err_syntax}|E_SMTP_SYNTAX: unbalanced angle bracket in a path — a missing `>` is not a shorter address, it is a grammar this module declines to guess at (smtp.md §5.4)')
	}
	// The whole `<…>` token, brackets included, is what RFC 5321
	// §4.5.3.1.3's 256-octet minimum measures.
	if close + 1 > max_path {
		return error('${smtp_err_syntax}|E_SMTP_SYNTAX: a path of ${close + 1} octets exceeds the ${max_path}-octet bound (RFC 5321 §4.5.3.1.3)')
	}
	mut mailbox := rest[1..close]
	tail := rest[close + 1..]
	if smtp_has_bare_crlf(mailbox) || smtp_has_nul(mailbox) {
		return error('${smtp_err_syntax}|E_SMTP_SYNTAX: a path carries a CR, an LF or a NUL; refused BEFORE it is stored anywhere, because a path that reaches a log, a Received: header or a DSN carrying a newline is header injection with a different entry point (smtp.md §5.4)')
	}
	if mailbox.contains('<') || mailbox.contains('>') {
		return error('${smtp_err_syntax}|E_SMTP_SYNTAX: a path carries a nested angle bracket')
	}
	// RFC 5321 §3.6.1 — the source route `@a,@b:user@c` is parsed and
	// DISCARDED with the final hop kept. Honoring it is how an open relay
	// is built by accident: the route names the hops the SENDER wants used.
	if mailbox.starts_with('@') {
		colon := mailbox.index(':') or {
			return error('${smtp_err_syntax}|E_SMTP_SYNTAX: a source route with no `:` separating it from the mailbox (RFC 5321 §4.1.2)')
		}
		mailbox = mailbox[colon + 1..]
	}
	if mailbox == '' && !allow_empty {
		return error('${smtp_err_syntax}|E_SMTP_SYNTAX: an empty forward-path — RFC 5321 §4.1.1.3 admits `<>` as a reverse-path only. A recipient nobody can deliver to is a bounce nobody can address')
	}
	if mailbox != '' && !allow_empty {
		// RFC 5321 §4.1.1.3: `Postmaster` with no domain is REQUIRED to be
		// accepted, and is the one address every server must answer at.
		if !mailbox.contains('@') && mailbox.to_lower() != 'postmaster' {
			return error('${smtp_err_syntax}|E_SMTP_SYNTAX: a forward-path with no domain; RFC 5321 §4.1.1.3 admits only `<Postmaster>` in that form')
		}
	}
	mut params := []SmtpParam{}
	for tok in tail.split(' ') {
		t := tok.trim_space()
		if t == '' {
			continue
		}
		if t.contains('=') {
			params << SmtpParam{
				name:  t.all_before('=')
				value: t.all_after_first('=')
			}
		} else {
			params << SmtpParam{
				name: t
				bare: true
			}
		}
	}
	return SmtpPath{
		mailbox: mailbox
		params:  params
	}
}

// smtp_param_node renders one parsed parameter back as a value child.
fn smtp_param_node(p SmtpParam) cx.Node {
	mut attrs := [smtp_attr('name', p.name)]
	if !p.bare {
		attrs << smtp_attr('value', p.value)
	}
	return smtp_el('param', attrs, [])
}

// ── §3.2 capabilities (pure) ────────────────────────────────────────────

// smtp_capabilities reads the `[smtp-caps]` off a session value.
//
// It is PURE by design (§3.2): the capability list was read at EHLO time
// and lives on the session, so a caller branching on `PIPELINING` does not
// touch the socket to ask — and cannot, because asking twice is how a
// client and a server come to hold two different capability lists for one
// connection.
fn smtp_capabilities(arg_in cx.Node) cx.Node {
	arg := smtp_unwrap(arg_in)
	if !arg.is_element() || arg.element().name != 'smtp-session' {
		return mk_err(smtp_err_arg_invalid, 'E_SMTP_ARG_INVALID: capabilities expects the [smtp-session …] value connect returned (smtp.md §3.2)')
	}
	for it in arg.element().items {
		if it.is_element() && it.element().name == 'smtp-caps' {
			return it
		}
	}
	return smtp_el('smtp-caps', [], [])
}

// ── the Ring-1 → Ring-2 seam ────────────────────────────────────────────
// The impure half (vcx/platform/stdlib_smtp_wire.v) is Ring 2 because it
// needs `net`, and Ring 1 may not import Ring 2 (cx_partition.md §3) — but
// Ring 2 MAY import Ring 1. These three exports are the WHOLE surface it
// reaches down through, which keeps §1's "one command/response codec" a
// property of the build and not of anybody's discipline: the driver has no
// way to parse a reply or fold a command of its own.

// smtp_pure_call runs one PURE smtp or sasl primitive by name. `sasl` is
// reachable here rather than duplicated because §3.3 is explicit that the
// octets inside an `AUTH` line are the registry's and not this module's.
pub fn smtp_pure_call(name string, args []cx.Node) ?cx.Node {
	if r := smtp_stdlib_builtin(name, args) {
		return r
	}
	if r := sasl_stdlib_builtin(name, args) {
		return r
	}
	// `bytes` too, for the ONE thing the driver needs off it: decoding the
	// base64 of an RFC 4954 `334` challenge before handing it to
	// `sasl:step`, which takes ALREADY-DECODED octets (sasl.md §3.2). The
	// alternative is a second base64 decoder in the driver, which is the
	// duplication cx-stdlib/sasl was created to prevent.
	if r := bytes_stdlib_builtin(name, args) {
		return r
	}
	return none
}

// smtp_code names one §8 code. A short name rather than fifteen exported
// consts, so the band has exactly one definition site (governance.md §9.6
// registers it, this file spells it, and nothing else does).
pub fn smtp_code(short string) string {
	return match short {
		'greeting' { smtp_err_greeting }
		'sequence' { smtp_err_sequence }
		'syntax' { smtp_err_syntax }
		'line-ending' { smtp_err_line_ending }
		'refused' { smtp_err_refused }
		'connection-lost' { smtp_err_connection_lost }
		'tls-required' { smtp_err_tls_required }
		'tls-policy' { smtp_err_tls_policy }
		'auth-failed' { smtp_err_auth_failed }
		'auth-unavailable' { smtp_err_auth_unavailable }
		'arg-invalid' { smtp_err_arg_invalid }
		'size-exceeded' { smtp_err_size_exceeded }
		'utf8-unsupported' { smtp_err_utf8_unsupported }
		'limit' { smtp_err_limit }
		'handler-failed' { smtp_err_handler_failed }
		else { smtp_err_arg_invalid }
	}
}

// smtp_value_helpers — the element/attribute constructors, exported so the
// driver builds `[smtp-result]`, `[smtp-session]` and `[smtp-server]` with
// the SAME builders the codec uses rather than a second set that drifts.
pub fn smtp_mk(name string, attrs [][]string, items []cx.Node) cx.Node {
	mut a := []cx.Attribute{cap: attrs.len}
	for pair in attrs {
		if pair.len == 2 {
			a << smtp_attr(pair[0], pair[1])
		}
	}
	return smtp_el(name, a, items)
}

pub fn smtp_mk_atom(name string, atom_key string, atom_val string, attrs [][]string, items []cx.Node) cx.Node {
	mut a := [smtp_attr_atom(atom_key, atom_val)]
	for pair in attrs {
		if pair.len == 2 {
			a << smtp_attr(pair[0], pair[1])
		}
	}
	return smtp_el(name, a, items)
}

pub fn smtp_mk_bytes(b []u8) cx.Node {
	return smtp_bytes(b)
}

pub fn smtp_mk_absence() cx.Node {
	return smtp_absence()
}

// smtp_child reads one named child element off a value (the driver walks
// `[smtp-step]`, `[state]`, `[smtp-reply]` and `[delivery]`).
pub fn smtp_child(n cx.Node, name string) ?cx.Node {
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

pub fn smtp_children(n cx.Node, name string) []cx.Node {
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

pub fn smtp_attr_of(n cx.Node, name string) string {
	if !n.is_element() {
		return ''
	}
	return smtp_el_attr_str(*n.element(), name)
}

// smtp_text_bytes reads the octets an element carries as its single scalar
// body — the shape `[emit …]`, `[body …]` and `[buf …]` use.
pub fn smtp_text_bytes(n cx.Node) []u8 {
	if !n.is_element() {
		return []u8{}
	}
	el := n.element()
	if el.items.len > 0 && el.items[0].is_scalar_node() {
		v := el.items[0].scalar_value()
		if v.is_string() {
			return code.scalar_octets(el.items[0], v)
		}
	}
	return []u8{}
}

pub fn smtp_text_str(n cx.Node) string {
	return xpath_string_value(n)
}

// smtp_child_of_opts exposes the `$opts::map {}` element-valued reader to
// the driver, so `opts.policy`, `opts.tls`, `opts.peer` and
// `opts.rcpt-handler` are read by ONE function on both sides of the ring
// boundary rather than by two that can disagree about what an option is.
pub fn smtp_child_of_opts(opts cx.Node, key string) ?cx.Node {
	return smtp_opt_node(opts, key)
}
