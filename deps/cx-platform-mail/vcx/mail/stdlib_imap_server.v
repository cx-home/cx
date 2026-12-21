module mail

import code {
	sasl_refusal_reason,
	arg_bytes,
	email_stdlib_builtin,
	is_err_value,
	mk_err,
	xpath_string_value,
}
import cx
import encoding.base64

// stdlib_imap_server.v — the PURE state machine of cx-platform/imap
// (spec/03-approved/platform/imap.md §3.6; RULED: 1085-a, 1085-b — #1085).
//
// `server-init` and `server-step` are the module's centre of gravity.
// Every property §5 asserts is a property of these two functions: the
// command grammar, the tag discipline (§5.2), the literal bounds (§5.3),
// the state ordering (§5.1) and the untagged-data rules. That is what
// makes §9's corpus offline and complete — a hostile IMAP session replays
// with no listener, no port and no capability.
//
// ── The store contract, R-IMAP-2 (b) ───────────────────────────────────
// A command that needs the mailbox to answer produces an `[op kind=… ]`
// and NO wire bytes; the driver hands it to #1413's handler, appends the
// `[op-result …]` to the state, and folds again. Every wire byte is
// rendered HERE, in `imap_render_op_result`, which is what keeps the
// renderer singular: #1413's store knows no IMAP syntax at all, and
// #1417's two-process lane measures one emitter rather than two.
//
// ── Why a policy may carry credentials ─────────────────────────────────
// `[credential authcid= secret=]` on the policy is the `smtp` shape RULED:
// 1085-c-3 settled: a VALUE, not a callback, so an authenticating session
// replays in a fixture with no store and no socket. A policy declaring
// NONE authenticates nobody itself — it emits `[op kind=:authenticate]`
// and #1413 answers, which is where account records, password hashes and
// per-account policy actually live.

// ── the policy value (§2.2, §5.3) ───────────────────────────────────────

struct ImapCredential {
	authcid string
	secret  string
}

struct ImapPolicy {
mut:
	hostname                 string
	tls                      string
	max_line_bytes           int
	max_literal_bytes        i64
	max_literals_per_command int
	max_command_bytes        i64
	max_set_cardinality      i64
	max_set_bytes            int
	max_search_depth         int
	max_search_keys          int
	max_fetch_bytes          i64
	max_sync_changes         i64
	max_mailbox_name_bytes   int
	max_commands             int
	max_errors               int
	max_auth_attempts        int
	max_untagged_queue       int
	rate_window              string
	rate_max                 int
	credentials              []ImapCredential
}

fn imap_default_policy() ImapPolicy {
	return ImapPolicy{
		hostname:                 'imap'
		tls:                      'required'
		max_line_bytes:           imap_def_max_line_bytes
		max_literal_bytes:        imap_def_max_literal_bytes
		max_literals_per_command: imap_def_max_literals_per_command
		max_command_bytes:        imap_def_max_literal_bytes + 65536
		max_set_cardinality:      imap_def_max_set_cardinality
		max_set_bytes:            imap_def_max_set_bytes
		max_search_depth:         imap_def_max_search_depth
		max_search_keys:          imap_def_max_search_keys
		max_fetch_bytes:          imap_def_max_fetch_bytes
		max_sync_changes:         imap_def_max_sync_changes
		max_mailbox_name_bytes:   imap_def_max_mailbox_name_bytes
		max_commands:             imap_def_max_commands
		max_errors:               imap_def_max_errors
		max_auth_attempts:        imap_def_max_auth_attempts
		max_untagged_queue:       imap_def_max_untagged_queue
		rate_max:                 0
	}
}

fn imap_policy_int(el cx.Element, name string, def int) int {
	sv := el.attr_val(name) or { return def }
	s := cx.scalar_value_str_public(sv)
	if s == '' {
		return def
	}
	return s.int()
}

fn imap_policy_i64(el cx.Element, name string, def i64) i64 {
	sv := el.attr_val(name) or { return def }
	s := cx.scalar_value_str_public(sv)
	if s == '' {
		return def
	}
	return s.i64()
}

fn imap_read_policy(n_in cx.Node) !ImapPolicy {
	n := imap_unwrap(n_in)
	mut p := imap_default_policy()
	if !n.is_element() {
		return p
	}
	el := *n.element()
	if el.name !in ['imap-policy', 'policy'] {
		return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: expected an [imap-policy …] element (imap.md §2.2); got [${el.name}]')
	}
	if h := el.attr_val('hostname') {
		p.hostname = cx.scalar_value_str_public(h)
	}
	if t := el.attr_val('tls') {
		p.tls = cx.scalar_value_str_public(t).trim_left(':').to_lower()
	}
	p.max_line_bytes = imap_policy_int(el, 'max-line-bytes', p.max_line_bytes)
	p.max_literal_bytes = imap_policy_i64(el, 'max-literal-bytes', p.max_literal_bytes)
	p.max_literals_per_command = imap_policy_int(el, 'max-literals-per-command', p.max_literals_per_command)
	p.max_command_bytes = imap_policy_i64(el, 'max-command-bytes', p.max_literal_bytes + 65536)
	p.max_set_cardinality = imap_policy_i64(el, 'max-set-cardinality', p.max_set_cardinality)
	p.max_set_bytes = imap_policy_int(el, 'max-set-bytes', p.max_set_bytes)
	p.max_search_depth = imap_policy_int(el, 'max-search-depth', p.max_search_depth)
	p.max_search_keys = imap_policy_int(el, 'max-search-keys', p.max_search_keys)
	p.max_fetch_bytes = imap_policy_i64(el, 'max-fetch-bytes', p.max_fetch_bytes)
	p.max_sync_changes = imap_policy_i64(el, 'max-sync-changes', p.max_sync_changes)
	p.max_mailbox_name_bytes = imap_policy_int(el, 'max-mailbox-name-bytes', p.max_mailbox_name_bytes)
	p.max_commands = imap_policy_int(el, 'max-commands', p.max_commands)
	p.max_errors = imap_policy_int(el, 'max-errors', p.max_errors)
	p.max_auth_attempts = imap_policy_int(el, 'max-auth-attempts', p.max_auth_attempts)
	p.max_untagged_queue = imap_policy_int(el, 'max-untagged-queue', p.max_untagged_queue)
	mut creds := []ImapCredential{}
	for it in el.items {
		if it.is_element() && it.element().name == 'credential' {
			ce := *it.element()
			creds << ImapCredential{
				authcid: imap_el_attr_str(ce, 'authcid')
				secret:  imap_el_attr_str(ce, 'secret')
			}
		}
		// §5.4's optional `[rate window=… max=…]`, read exactly as
		// `smtp.md` §5.5's is read: one child, two members, and the same
		// refusal. The two modules should read the same way.
		if it.is_element() && it.element().name == 'rate' {
			re := *it.element()
			p.rate_window = imap_el_attr_str(re, 'window')
			p.rate_max = imap_policy_int(re, 'max', 0)
		}
	}
	p.credentials = creds
	return p
}

// imap_policy_node renders every resolved bound back onto the state, so
// "the wall that refuses a peer" is readable off the value rather than
// inferred from the source (§5.3).
fn imap_policy_node(p ImapPolicy) cx.Node {
	mut attrs := [
		imap_attr('hostname', p.hostname),
		imap_attr_atom('tls', p.tls),
		imap_attr_int('max-line-bytes', p.max_line_bytes),
		imap_attr_int('max-literal-bytes', p.max_literal_bytes),
		imap_attr_int('max-literals-per-command', p.max_literals_per_command),
		imap_attr_int('max-command-bytes', p.max_command_bytes),
		imap_attr_int('max-set-cardinality', p.max_set_cardinality),
		imap_attr_int('max-set-bytes', p.max_set_bytes),
		imap_attr_int('max-search-depth', p.max_search_depth),
		imap_attr_int('max-search-keys', p.max_search_keys),
		imap_attr_int('max-fetch-bytes', p.max_fetch_bytes),
		imap_attr_int('max-sync-changes', p.max_sync_changes),
		imap_attr_int('max-mailbox-name-bytes', p.max_mailbox_name_bytes),
		imap_attr_int('max-commands', p.max_commands),
		imap_attr_int('max-errors', p.max_errors),
		imap_attr_int('max-auth-attempts', p.max_auth_attempts),
		imap_attr_int('max-untagged-queue', p.max_untagged_queue),
	]
	mut items := []cx.Node{}
	// §5.4's rate window is rendered as the CHILD it was authored as, not
	// as a pair of attributes — `smtp_policy_node`'s reason, and it holds
	// here for the same mechanical fact: `server-step` re-reads the policy
	// off the state on every call, so a member the renderer spells
	// differently from the reader survives exactly one fold, and a rate
	// bound that stops existing after the first command is the worst
	// possible failure a rate limit can have.
	if p.rate_max > 0 {
		items << imap_el('rate', [imap_attr('window', p.rate_window),
			imap_attr_int('max', p.rate_max)], [])
	}
	for c in p.credentials {
		items << imap_el('credential', [imap_attr('authcid', c.authcid),
			imap_attr('secret', c.secret)], [])
	}
	return imap_el('policy', attrs, items)
}

// ── the session state (§5.1) ────────────────────────────────────────────

struct ImapState {
mut:
	phase         string // greeting · not-authenticated · authenticated · selected · logout
	greeted       bool
	tls           bool
	tls_version   string
	tls_cipher    string
	peer_address  string
	auth_id       string
	auth_mech     string
	auth_attempts int
	commands      int
	rate_commands int // §5.4 — commands counted inside the CURRENT rate window
	errors        int
	mailbox       string
	read_only     bool
	rev2_enabled  bool
	condstore     bool
	utf8_accept   bool
	idling        bool
	idle_tag      string // the tag of the IDLE this session is inside; DONE completes it
	untagged      int
	buf           []u8
	cont_at       int // buffer offset whose sync literal has been prompted, -1 when none
	seen_tags     []string
	pending_tag   string
	pending_kind  string
	policy        ImapPolicy
	op_result     ?cx.Node
}

// can_upgrade reports whether `STARTTLS` is on offer on THIS connection: the
// connection is not already protected and the listener's policy is not the
// explicitly cleartext `tls=:none` (RULED: 1421-a). It is one predicate and
// not two readings, because the advertisement and the command's acceptance
// must agree — a server that advertises what it then refuses is the failure
// §6.2 is about.
fn (s ImapState) can_upgrade() bool {
	return !s.tls && s.policy.tls != 'none'
}

fn imap_state_node(s ImapState) cx.Node {
	mut attrs := [
		imap_attr('phase', s.phase),
		imap_attr_bool('greeted', s.greeted),
		imap_attr_bool('tls', s.tls),
		imap_attr_int('commands', s.commands),
		imap_attr_int('rate-commands', s.rate_commands),
		imap_attr_int('errors', s.errors),
		imap_attr_int('auth-attempts', s.auth_attempts),
		imap_attr_int('untagged-queued', s.untagged),
		imap_attr_bool('rev2-enabled', s.rev2_enabled),
		imap_attr_bool('condstore', s.condstore),
		imap_attr_bool('utf8-accept', s.utf8_accept),
		imap_attr_bool('idling', s.idling),
		imap_attr_bool('read-only', s.read_only),
		imap_attr_int('cont-at', s.cont_at),
	]
	if s.auth_id != '' {
		attrs << imap_attr('auth-id', s.auth_id)
	}
	if s.auth_mech != '' {
		attrs << imap_attr('auth-mechanism', s.auth_mech)
	}
	if s.mailbox != '' {
		attrs << imap_attr('mailbox', s.mailbox)
	}
	// The IDLE's own tag rides the state because `DONE` carries none and the
	// fold is called once per chunk: a tag held only in a local would not
	// survive to the fold that has to echo it (RFC 9051 §6.3.13).
	if s.idle_tag != '' {
		attrs << imap_attr('idle-tag', s.idle_tag)
	}
	if s.pending_tag != '' {
		attrs << imap_attr('pending-tag', s.pending_tag)
		attrs << imap_attr('pending-kind', s.pending_kind)
	}
	if s.tls_version != '' {
		attrs << imap_attr('tls-version', s.tls_version)
	}
	if s.peer_address != '' {
		attrs << imap_attr('peer', s.peer_address)
	}
	mut items := [imap_policy_node(s.policy)]
	if s.buf.len > 0 {
		items << imap_el('buf', [], [cx.mk_string(s.buf.bytestr())])
	}
	for t in s.seen_tags {
		items << imap_text_el('seen-tag', t)
	}
	// The element is named `state` — the name §3.6's `[imap-step [state …]]`
	// uses, and the name `smtp` gives the same value, so `$step/state` is
	// one spelling on both sides of the ring boundary. `imap_read_state`
	// also accepts `[imap-state …]`, which is what a fixture writes when it
	// constructs a session state directly rather than folding to it.
	return imap_el('state', attrs, items)
}

fn imap_state_child_str(el cx.Element, name string) string {
	for it in el.items {
		if it.is_element() && it.element().name == name {
			return xpath_string_value(it)
		}
	}
	return ''
}

fn imap_bool_attr(el cx.Element, name string, def bool) bool {
	sv := el.attr_val(name) or { return def }
	return cx.scalar_value_str_public(sv) == 'true'
}

fn imap_read_state(n_in cx.Node) !ImapState {
	n := imap_unwrap(n_in)
	if !n.is_element() || n.element().name !in ['imap-state', 'state'] {
		return imap_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: server-step expects the [imap-state …] value server-init returned (imap.md §3.6)')
	}
	el := *n.element()
	mut s := ImapState{
		phase:   'greeting'
		cont_at: -1
		policy:  imap_default_policy()
	}
	for it in el.items {
		if it.is_element() && it.element().name in ['policy', 'imap-policy'] {
			s.policy = imap_read_policy(it)!
		}
	}
	if p := el.attr_val('phase') {
		s.phase = cx.scalar_value_str_public(p)
	}
	s.greeted = imap_bool_attr(el, 'greeted', false)
	s.tls = imap_bool_attr(el, 'tls', false)
	s.rev2_enabled = imap_bool_attr(el, 'rev2-enabled', false)
	s.condstore = imap_bool_attr(el, 'condstore', false)
	s.utf8_accept = imap_bool_attr(el, 'utf8-accept', false)
	s.idling = imap_bool_attr(el, 'idling', false)
	s.read_only = imap_bool_attr(el, 'read-only', false)
	s.commands = imap_policy_int(el, 'commands', 0)
	s.rate_commands = imap_policy_int(el, 'rate-commands', 0)
	s.errors = imap_policy_int(el, 'errors', 0)
	s.auth_attempts = imap_policy_int(el, 'auth-attempts', 0)
	s.untagged = imap_policy_int(el, 'untagged-queued', 0)
	s.cont_at = imap_policy_int(el, 'cont-at', -1)
	s.auth_id = imap_el_attr_str(el, 'auth-id')
	s.auth_mech = imap_el_attr_str(el, 'auth-mechanism')
	s.mailbox = imap_el_attr_str(el, 'mailbox')
	s.idle_tag = imap_el_attr_str(el, 'idle-tag')
	s.pending_tag = imap_el_attr_str(el, 'pending-tag')
	s.pending_kind = imap_el_attr_str(el, 'pending-kind')
	s.tls_version = imap_el_attr_str(el, 'tls-version')
	s.peer_address = imap_el_attr_str(el, 'peer')
	s.buf = imap_state_child_str(el, 'buf').bytes()
	mut tags := []string{}
	for it in el.items {
		if it.is_element() && it.element().name == 'seen-tag' {
			tags << xpath_string_value(it)
		}
		// §3.6 — "the handler answers `[op-result …]` OR an `[err]`", so BOTH
		// are the store's answer to the one question this module asked. A
		// reader that took only the first shape dropped every handler
		// failure on the floor: the operation stayed pending, the fold wrote
		// nothing, and the client saw the connection close instead of the
		// tagged NO §3.6 promises.
		if it.is_element() && it.element().name in ['op-result', 'err'] {
			s.op_result = it
		}
	}
	s.seen_tags = tags
	return s
}

// ── §3.6 server-init ────────────────────────────────────────────────────

fn imap_server_init(policy cx.Node, opts cx.Node) cx.Node {
	p := imap_read_policy(policy) or { return imap_err_node(err) }
	mut s := ImapState{
		phase:   'greeting'
		cont_at: -1
		policy:  p
	}
	// `opts.tls` is how the DRIVER reports a connection that is already
	// protected — what a `tls://` bind supplies. It is the only way the
	// pure machine can know, because a pure function cannot ask a socket.
	if t := imap_opt_node(opts, 'tls') {
		s.tls = true
		s.tls_version = imap_attr_of(t, 'version')
		s.tls_cipher = imap_attr_of(t, 'cipher')
	}
	if pr := imap_opt_node(opts, 'peer') {
		s.peer_address = imap_attr_of(pr, 'address')
	}
	// `opts.upgraded` (RULED: 1421-a) — this session is the CONTINUATION of a
	// connection that just completed a STARTTLS handshake.
	//
	// RFC 9051 §6.2.1 requires the server to discard every piece of knowledge
	// it obtained from the client before the handshake; a fresh `server-init`
	// does that by construction, which is why the driver resumes with one
	// rather than mutating the state it held. What it must NOT do is greet
	// again: a second `* OK` would be read as a second connection and would
	// desynchronize every tagged response after it. So the resumed session
	// starts ALREADY greeted, in *not authenticated* — and the client's next
	// `CAPABILITY` (now over TLS) is the only capability list it may trust.
	if imap_opt_str(opts, 'upgraded') == 'true' {
		s.greeted = true
		s.phase = 'not-authenticated'
	}
	return imap_state_node(s)
}

// ── the response value ──────────────────────────────────────────────────

struct ImapOut {
mut:
	tag    string
	status string // ok · no · bad · bye · data · continue · preauth
	code   string // the bracketed IMAP response code, rendered verbatim
	text   string
	cxer   string
	cause  string
	causems string
	raw    string // a fully-rendered untagged data line, when it is one
}

fn (o ImapOut) octets() string {
	if o.raw != '' {
		return o.raw
	}
	if o.status == 'continue' {
		return '+ ${o.text}\r\n'
	}
	word := match o.status {
		'ok' { 'OK' }
		'no' { 'NO' }
		'bad' { 'BAD' }
		'bye' { 'BYE' }
		'preauth' { 'PREAUTH' }
		else { 'OK' }
	}
	mut line := '${o.tag} ${word}'
	if o.code != '' {
		line += ' [${o.code}]'
	}
	if o.text != '' {
		line += ' ${o.text}'
	}
	return line + '\r\n'
}

fn (o ImapOut) node() cx.Node {
	mut attrs := [imap_attr('tag', o.tag), imap_attr_atom('status', o.status)]
	if o.code != '' {
		attrs << imap_attr('code', o.code)
	}
	if o.cxer != '' {
		attrs << imap_attr('cxer', o.cxer)
	}
	mut items := [cx.mk_string(o.octets())]
	if o.cause != '' {
		items << imap_el('cause', [imap_attr('code', o.cause), imap_attr('message', o.causems)],
			[])
	}
	return imap_el('write', attrs, items)
}

fn imap_ok(tag string, resp_code string, text string) ImapOut {
	return ImapOut{
		tag:    tag
		status: 'ok'
		code:   resp_code
		text:   text
	}
}

fn imap_refuse(tag string, status string, resp_code string, text string, cxer string) ImapOut {
	return ImapOut{
		tag:    tag
		status: status
		code:   resp_code
		text:   text
		cxer:   cxer
	}
}

fn imap_data(line string) ImapOut {
	return ImapOut{
		tag:    '*'
		status: 'data'
		raw:    '* ${line}\r\n'
	}
}

// ── §3.6 server-step ────────────────────────────────────────────────────

struct ImapStep {
mut:
	state  ImapState
	writes []ImapOut
	ops    []cx.Node
	action string
}

fn imap_server_step(state_arg cx.Node, octets cx.Node) cx.Node {
	st := imap_read_state(state_arg) or { return imap_err_node(err) }
	chunk := arg_bytes(octets) or {
		return mk_err(imap_err_arg_invalid, 'E_IMAP_ARG_INVALID: server-step expects the received octets as bytes (imap.md §3.6)')
	}
	mut step := ImapStep{
		state:  st
		action: 'continue'
	}
	// The greeting is the first fold's output, over zero octets: §5.1's
	// first state, written once.
	if !step.state.greeted {
		step.state.greeted = true
		step.state.phase = 'not-authenticated'
		step.writes << ImapOut{
			tag:    '*'
			status: 'ok'
			code:   'CAPABILITY ${imap_capability_line(step.state)}'
			text:   '${step.state.policy.hostname} IMAP4rev2 ready'
		}
	}
	// An `[op-result …]` spliced onto the state by the driver answers the
	// operation the previous fold emitted (§3.6). It is not a second
	// message model: it is the store's answer to the one question this
	// module asked, and every wire byte of it is rendered here.
	if res := step.state.op_result {
		imap_apply_result(mut step, res)
	}
	step.state.buf << chunk
	imap_drive(mut step)
	return imap_step_node(step)
}

fn imap_step_node(step ImapStep) cx.Node {
	mut items := [imap_state_node(step.state)]
	for w in step.writes {
		items << w.node()
	}
	for o in step.ops {
		items << o
	}
	return imap_el('imap-step', [imap_attr_atom('action', step.action)], items)
}

// imap_capability_line is §3.1's list, in a FIXED order (§4) so the
// greeting is byte-pinnable: a list assembled from a map would reorder
// between runs and #1417's transcripts could not be diffed.
//
// On an UNPROTECTED connection it is short on purpose: §1.2 refuses
// credentials there under every `tls=` setting, so advertising a mechanism
// would advertise something we refuse to perform. It DOES carry `STARTTLS`
// there whenever this listener can perform the upgrade (RULED: 1421-a) —
// which is exactly when the policy is not `tls=:none`, because a `tcp://`
// bind under any other policy is refused unless it carries the `cert`/`key`
// the upgrade presents. An upgrade that will not be performed is still never
// advertised: §6.2's failed upgrade does not fall back to cleartext, and the
// client has already committed by then.
fn imap_capability_line(s ImapState) string {
	if !s.tls {
		if s.can_upgrade() {
			return 'IMAP4rev2 LITERAL- STARTTLS ENABLE LOGINDISABLED'
		}
		return 'IMAP4rev2 LITERAL- ENABLE LOGINDISABLED'
	}
	return 'IMAP4rev2 LITERAL- SASL-IR ENABLE IDLE NAMESPACE UIDPLUS MOVE UNSELECT ESEARCH SEARCHRES LIST-EXTENDED LIST-STATUS CONDSTORE QRESYNC UTF8=ACCEPT AUTH=PLAIN AUTH=OAUTHBEARER AUTH=XOAUTH2'
}

fn imap_note_error(mut step ImapStep, o ImapOut) {
	step.writes << o
	step.state.errors++
	if step.state.errors > step.state.policy.max_errors {
		imap_hard_limit(mut step, 'too many protocol errors (${step.state.policy.max_errors})')
	}
}

// imap_hard_limit is §5.4's refusal: `* BYE` and a close, never a silent
// drop — "a client that is told to back off does, and a client that sees a
// TCP reset reconnects immediately".
fn imap_hard_limit(mut step ImapStep, why string) {
	step.writes << ImapOut{
		tag:    '*'
		status: 'bye'
		text:   '${why}; closing connection'
		cxer:   imap_err_limit
	}
	step.state.phase = 'logout'
	step.action = 'close'
}

// ── the framing pass (§5.3) ─────────────────────────────────────────────

enum ImapFrameKind {
	complete
	incomplete
	continuation
}

struct ImapFrame {
mut:
	kind    ImapFrameKind
	end     int // exclusive, past the terminating CRLF
	cont_at int
}

// imap_frame_command walks one command, literals included, WITHOUT
// interpreting it. Every §5.3 bound that governs an allocation is checked
// here — at the announcement, before a byte is read — which is why a
// hostile literal costs one refusal and not four gigabytes.
fn imap_frame_command(buf []u8, from int, p ImapPolicy) !ImapFrame {
	mut i := from
	mut in_quote := false
	mut nonlit := 0
	mut total := i64(0)
	mut literals := 0
	for {
		if i >= buf.len {
			return ImapFrame{
				kind:    .incomplete
				cont_at: -1
			}
		}
		c := buf[i]
		nonlit++
		total++
		if nonlit > p.max_line_bytes {
			return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a non-literal command line longer than max-line-bytes (${p.max_line_bytes}); a line that long is an attack, not a command (imap.md §5.3)')
		}
		if total > p.max_command_bytes {
			return imap_err(imap_err_size, 'E_IMAP_SIZE_EXCEEDED: a command longer than max-command-bytes (${p.max_command_bytes}); the SUM of a command\'s parts, so sixteen literals just under the per-literal bound cannot add up (imap.md §5.3)')
		}
		if in_quote {
			if c == `\\` {
				i += 2
				total++
				nonlit++
				continue
			}
			if c == `"` {
				in_quote = false
				i++
				continue
			}
			if c == `\r` || c == `\n` || c == 0 {
				return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a quoted string carries a bare CR, LF or NUL and is therefore unterminated (RFC 9051 §9 QUOTED-CHAR); the CRLF-injection case — refused rather than closed at the line end, because closing it is exactly how an injected second command becomes real (imap.md §3.5, §9.1)')
			}
			i++
			continue
		}
		if c == `"` {
			in_quote = true
			i++
			continue
		}
		if c == `\n` {
			return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a bare LF ends no IMAP line (RFC 9051 §2.2 terminates every line with CRLF)')
		}
		if c == `\r` {
			if i + 1 >= buf.len {
				return ImapFrame{
					kind:    .incomplete
					cont_at: -1
				}
			}
			if buf[i + 1] != `\n` {
				return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a bare CR in a command line')
			}
			return ImapFrame{
				kind:    .complete
				end:     i + 2
				cont_at: -1
			}
		}
		if c == `{` {
			n, non_sync, after := imap_read_literal_head(buf, i, p)!
			literals++
			if literals > p.max_literals_per_command {
				return imap_err(imap_err_size, 'E_IMAP_SIZE_EXCEEDED: more than max-literals-per-command (${p.max_literals_per_command}) literals in one command; the bound that matters is the COUNT, because sixteen literals each just under the size bound add up (imap.md §5.3)')
			}
			if after < 0 {
				return ImapFrame{
					kind:    .incomplete
					cont_at: -1
				}
			}
			if i64(buf.len - after) < n {
				if non_sync {
					// RFC 7888 — the octets follow immediately; there is no
					// continuation to send and nothing to do but wait.
					return ImapFrame{
						kind:    .incomplete
						cont_at: -1
					}
				}
				return ImapFrame{
					kind:    .continuation
					cont_at: after
				}
			}
			total += n
			if total > p.max_command_bytes {
				return imap_err(imap_err_size, 'E_IMAP_SIZE_EXCEEDED: a command longer than max-command-bytes (${p.max_command_bytes}) (imap.md §5.3)')
			}
			i = after + int(n)
			nonlit = 0
			continue
		}
		i++
	}
	return ImapFrame{
		kind:    .incomplete
		cont_at: -1
	}
}

// imap_read_literal_head validates the `{n}` / `{n+}` announcement. It
// returns the octet count, whether it is non-synchronizing, and the buffer
// offset the octets start at (-1 when the announcement itself is not yet
// complete). EVERY bound is checked here.
fn imap_read_literal_head(buf []u8, at int, p ImapPolicy) !(i64, bool, int) {
	mut i := at + 1
	mut digits := []u8{}
	for i < buf.len && buf[i] >= `0` && buf[i] <= `9` {
		digits << buf[i]
		i++
		if digits.len > 20 {
			return imap_err(imap_err_size, 'E_IMAP_SIZE_EXCEEDED: a literal length of more than 20 digits is not a number64 (RFC 9051 §9) and does not fit in a 64-bit count; refused at the ANNOUNCEMENT (imap.md §5.3)')
		}
	}
	if digits.len == 0 {
		return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a literal announcement is `"{" number64 ["+"] "}" CRLF` (RFC 9051 §9); a sign, a radix prefix or an empty count is not a shorter literal but a grammar this module declines to guess at')
	}
	mut non_sync := false
	if i < buf.len && buf[i] == `+` {
		non_sync = true
		i++
	}
	if i >= buf.len {
		return i64(0), non_sync, -1
	}
	if buf[i] != `}` {
		return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a literal announcement with no closing `}` (RFC 9051 §9)')
	}
	i++
	mut n := i64(0)
	overflow := digits.len > 18
	if !overflow {
		for d in digits {
			n = n * 10 + i64(d - `0`)
		}
	}
	if overflow || n > p.max_literal_bytes {
		return imap_err(imap_err_size, 'E_IMAP_SIZE_EXCEEDED: a literal announcing ${digits.bytestr()} octets exceeds max-literal-bytes (${p.max_literal_bytes}). Refused AT THE ANNOUNCEMENT, before a byte is read or allocated — `A001 LOGIN {4294967295}` must cost one refusal, not four gigabytes of allocation (imap.md §5.3)')
	}
	if non_sync && n > imap_literal_minus_cap {
		return imap_err(imap_err_size, 'E_IMAP_SIZE_EXCEEDED: a NON-SYNCHRONIZING literal of ${n} octets exceeds RFC 7888 §4\'s ${imap_literal_minus_cap}-octet cap; its octets follow immediately, so there is no round trip in which to refuse them (imap.md §1.2)')
	}
	if i + 1 >= buf.len {
		return n, non_sync, -1
	}
	if buf[i] != `\r` || buf[i + 1] != `\n` {
		return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: a literal announcement must be followed by CRLF (RFC 9051 §9)')
	}
	return n, non_sync, i + 2
}

// ── the drive loop ──────────────────────────────────────────────────────

// ── STARTTLS (RFC 9051 §6.2.1, imap.md §6.2, CVE-2011-0411) ─────────────
//
// The three answers this command has, and why each is the one it is:
//
//   * on an ALREADY-PROTECTED connection — `BAD`, CXER5801. There is nothing
//     to upgrade, and a second TLS layer is a caller bug rather than a
//     degraded success. `STARTTLS` is a *not authenticated* state command
//     and this connection was born protected (a `tls://` bind) or upgraded
//     already, so the sequence, not the policy, is what is wrong.
//   * on a `tls=:none` listener — `NO`, CXER5806. That listener is
//     EXPLICITLY cleartext: it advertises no `STARTTLS` and performs none.
//   * otherwise — a tagged `OK` (the last cleartext octets on this
//     connection) and `action=:upgrade-tls`, with every piece of state the
//     cleartext half established discarded.
fn imap_do_starttls(mut step ImapStep, tag string) {
	if step.state.tls {
		imap_note_error(mut step, imap_refuse(tag, 'bad', '', 'this connection is already protected; STARTTLS has nothing to upgrade and a second TLS layer is a caller bug, not a degraded success (RFC 9051 §6.2.1, imap.md §6.2)',
			imap_err_sequence))
		return
	}
	if !step.state.can_upgrade() {
		imap_note_error(mut step, imap_refuse(tag, 'no', '', 'STARTTLS is not offered on this listener (tls=:none) and is not advertised; bind tls:// for implicit TLS (RFC 8314) or a listener whose policy is not :none (imap.md §6.2)',
			imap_err_tls_required))
		return
	}
	// RFC 9051 §6.2.1: "the client MUST NOT send any further commands after
	// STARTTLS until the handshake completes". Octets that arrive behind it
	// are plaintext an attacker injected into the stream; carried across the
	// upgrade they would execute INSIDE the encrypted session with the
	// authenticated client's authority (CVE-2011-0411). Discarding them
	// silently is not enough — "we dropped some of your commands" is the
	// failure nobody notices — so the SESSION is refused, before any `OK`
	// that would start a handshake.
	leftover := step.state.buf.len
	if leftover > 0 {
		step.state.buf = []u8{}
		step.writes << ImapOut{
			tag:    '*'
			status: 'bye'
			text:   '${leftover} octet(s) of plaintext arrived after STARTTLS and before the handshake; discarded and session refused (RFC 9051 §6.2.1, CVE-2011-0411)'
			cxer:   imap_err_tls_required
		}
		step.state.errors++
		step.state.phase = 'logout'
		step.action = 'close'
		return
	}
	// The tagged OK is written BEFORE the handshake because the client is
	// waiting for it before it starts one (§6.2.1), and it is the last
	// cleartext octet this connection carries.
	step.writes << imap_ok(tag, '', 'Begin TLS negotiation now')
	// "The server MUST discard any knowledge obtained from the client" —
	// the driver resumes the session with a fresh `server-init` under
	// `{upgraded: true}`, which discards it by construction. The state
	// reset here is the half this fold owns: nothing learned in the
	// cleartext phase may outlive it.
	step.state.rev2_enabled = false
	step.state.condstore = false
	step.state.utf8_accept = false
	step.state.auth_id = ''
	step.state.auth_mech = ''
	step.state.mailbox = ''
	step.state.read_only = false
	step.state.phase = 'not-authenticated'
	step.action = 'upgrade-tls'
}

fn imap_drive(mut step ImapStep) {
	for {
		if step.action == 'close' {
			step.state.buf = []u8{}
			return
		}
		if step.action == 'upgrade-tls' {
			// Nothing after STARTTLS is folded: the next octets on this
			// connection are a ClientHello, not a command. (The buffer is
			// already empty — a non-empty one refused the session above —
			// and this is the structural guarantee rather than the
			// incidental one.)
			return
		}
		if step.state.pending_tag != '' {
			// A store operation is outstanding; nothing else is folded until
			// the driver answers it. Pipelining past an unanswered command is
			// not something this module invents on the store's behalf.
			return
		}
		if step.state.buf.len == 0 {
			return
		}
		frame := imap_frame_command(step.state.buf, 0, step.state.policy) or {
			// A malformed or over-bound literal leaves the stream
			// UNSYNCHRONIZED: for a `{n+}` the octets are already in flight,
			// and for any of them there is no honest resynchronization point.
			// So the refusal closes, rather than guessing where the next
			// command begins.
			tag := imap_peek_tag(step.state.buf)
			e := imap_split_err(err)
			step.writes << imap_refuse(tag, 'bad', '', e.text, e.code)
			step.state.errors++
			step.action = 'close'
			step.state.buf = []u8{}
			return
		}
		match frame.kind {
			.incomplete {
				return
			}
			.continuation {
				if step.state.cont_at != frame.cont_at {
					step.state.cont_at = frame.cont_at
					step.writes << ImapOut{
						tag:    '+'
						status: 'continue'
						text:   'Ready for literal data'
					}
				}
				return
			}
			.complete {}
		}
		raw := step.state.buf[..frame.end].clone()
		step.state.buf = step.state.buf[frame.end..].clone()
		step.state.cont_at = -1
		imap_command(mut step, raw)
	}
}

struct ImapSplitErr {
	code string
	text string
}

fn imap_split_err(e IError) ImapSplitErr {
	msg := e.msg()
	idx := msg.index('|') or {
		return ImapSplitErr{
			code: imap_err_syntax
			text: msg
		}
	}
	return ImapSplitErr{
		code: msg[..idx]
		text: msg[idx + 1..]
	}
}

// imap_peek_tag reads the tag off a raw command without parsing the rest,
// so a refusal raised during FRAMING can still be attributed to the
// command that caused it.
fn imap_peek_tag(buf []u8) string {
	mut i := 0
	mut out := []u8{}
	for i < buf.len && buf[i] != ` ` && buf[i] != `\r` && buf[i] != `\n` {
		out << buf[i]
		i++
		if out.len > imap_max_tag_bytes {
			return '*'
		}
	}
	t := out.bytestr()
	if !imap_tag_ok(t) {
		return '*'
	}
	return t
}

fn imap_tag_ok(t string) bool {
	if t.len == 0 || t.len > imap_max_tag_bytes {
		return false
	}
	for i in 0 .. t.len {
		c := t[i]
		if c <= 0x20 || c >= 0x7f {
			return false
		}
		if c in [u8(`+`), `*`, `(`, `)`, `{`, `%`, `"`, `\\`, `]`] {
			return false
		}
	}
	return true
}

// ── one command (§5.1, §5.2) ────────────────────────────────────────────

fn imap_command(mut step ImapStep, raw []u8) {
	step.state.commands++
	step.state.rate_commands++
	if step.state.commands > step.state.policy.max_commands {
		imap_hard_limit(mut step, 'too many commands in one session (${step.state.policy.max_commands})')
		return
	}
	// §5.4's optional `[rate window=… max=…]`. The COUNT is this pure
	// function's and the CLOCK is the driver's (§4 — no verb reads the
	// clock): the driver rolls `rate-commands` back to zero when the
	// configured window has elapsed against its `now`, and what the fold
	// sees is how many commands arrived inside the window still running.
	// The refusal is §5.4's own — `* BYE` with CXER5812, never a silent
	// close, "because a client that is told to back off does, and a client
	// that sees a TCP reset reconnects immediately" — and it is the same
	// refusal `smtp` gives its own rate window, one module over.
	if step.state.policy.rate_max > 0
		&& step.state.rate_commands > step.state.policy.rate_max {
		imap_hard_limit(mut step, 'too many commands in ${step.state.policy.rate_window} (${step.state.policy.rate_max})')
		return
	}
	// RFC 9051 §6.3.13 — `DONE` ends an IDLE. It is not a command: it
	// carries no tag, so it is read BEFORE the tag scan, and what it
	// completes is the IDLE's own tag, held on the state since the fold
	// that answered `+ idling`. A server that read it as a tagged command
	// answered `BAD` and left `idling` true, which leaves the session's
	// budget on `idle-timeout` (§3.7) until the server ends it — the peer
	// can no longer end its own IDLE, which is the whole point of the
	// continuation (#1428).
	//
	// Only a session that IS idling gets this reading: outside an IDLE
	// there is no continuation for `DONE` to complete, so it stays the
	// `BAD` a line with a tag and no verb has always been.
	if step.state.idling && step.state.idle_tag != ''
		&& raw.bytestr().trim_space().to_upper() == 'DONE' {
		step.writes << imap_ok(step.state.idle_tag, '', 'IDLE terminated')
		step.state.idling = false
		step.state.idle_tag = ''
		return
	}
	mut sc := ImapScan{
		buf:          raw
		max_literal:  step.state.policy.max_literal_bytes
		max_literals: step.state.policy.max_literals_per_command
		max_depth:    step.state.policy.max_search_depth
	}
	tag_tok := sc.scan_value() or {
		step.writes << imap_refuse('*', 'bad', '', 'unparseable command', imap_err_syntax)
		step.action = 'close'
		return
	}
	tag := tag_tok.str_or_empty()
	// §5.2 — a tag is unique within a session and the server echoes it
	// exactly. A tag it cannot echo, or one it has already completed, is
	// answered UNTAGGED: echoing an invalid tag would make our own
	// response indistinguishable from server data.
	if !imap_tag_ok(tag) {
		imap_note_error(mut step, imap_refuse('*', 'bad', '', 'invalid tag: RFC 9051 §9 admits neither `*` nor `+` nor a tag of more than ${imap_max_tag_bytes} octets, because a tag the server must echo on every response is an amplification primitive',
			imap_err_tag))
		step.action = 'close'
		return
	}
	if tag in step.state.seen_tags {
		imap_note_error(mut step, imap_refuse(tag, 'bad', '', 'tag ${tag} has already been used in this session; a response mis-attributed to the wrong command is a NO read as an OK (imap.md §5.2)',
			imap_err_tag))
		return
	}
	step.state.seen_tags << tag
	verb_tok := sc.scan_value() or {
		imap_note_error(mut step, imap_refuse(tag, 'bad', '', 'a command carries a verb after its tag',
			imap_err_syntax))
		return
	}
	mut verb := verb_tok.str_or_empty().to_upper()
	mut uid_mode := false
	if verb == 'UID' {
		inner := sc.scan_value() or {
			imap_note_error(mut step, imap_refuse(tag, 'bad', '', 'UID takes a command',
				imap_err_syntax))
			return
		}
		verb = inner.str_or_empty().to_upper()
		uid_mode = true
	}
	// §5.1 — every command is refused BAD outside its state, checked
	// BEFORE the arguments are parsed: a server that parses first tells an
	// unauthenticated peer which of its mailbox names exist.
	if !imap_verb_known(verb) {
		imap_note_error(mut step, imap_refuse(tag, 'bad', '', 'unrecognized command ${imap_quote_diag(verb)}',
			imap_err_syntax))
		return
	}
	if !imap_verb_allowed(step.state, verb) {
		imap_note_error(mut step, imap_refuse(tag, 'bad', '', '${verb} is not permitted in the ${step.state.phase} state (RFC 9051 §3); the arguments are not parsed, so this refusal discloses nothing about which mailboxes exist (imap.md §5.1)',
			imap_err_sequence))
		return
	}
	mut args := []ImapVal{}
	for {
		sc.skip_spaces()
		if sc.pos >= sc.buf.len {
			break
		}
		if sc.buf[sc.pos] == `\r` {
			break
		}
		v := sc.scan_value() or {
			e := imap_split_err(err)
			imap_note_error(mut step, imap_refuse(tag, 'bad', '', e.text, e.code))
			return
		}
		args << v
	}
	imap_dispatch(mut step, tag, verb, uid_mode, args)
}

const imap_known_verbs = ['CAPABILITY', 'NOOP', 'LOGOUT', 'STARTTLS', 'LOGIN', 'AUTHENTICATE',
	'ENABLE', 'SELECT', 'EXAMINE', 'CREATE', 'DELETE', 'RENAME', 'SUBSCRIBE', 'UNSUBSCRIBE',
	'LIST', 'LSUB', 'STATUS', 'APPEND', 'IDLE', 'UNSELECT', 'CLOSE', 'FETCH', 'STORE', 'SEARCH',
	'COPY', 'MOVE', 'EXPUNGE', 'NAMESPACE']

fn imap_verb_known(v string) bool {
	return v in imap_known_verbs
}

fn imap_verb_allowed(s ImapState, verb string) bool {
	// §5.1 — "CAPABILITY, NOOP and LOGOUT are legal in every state."
	if verb in ['CAPABILITY', 'NOOP', 'LOGOUT'] {
		return true
	}
	match s.phase {
		'not-authenticated' {
			return verb in ['STARTTLS', 'LOGIN', 'AUTHENTICATE']
		}
		'authenticated' {
			return verb in ['ENABLE', 'SELECT', 'EXAMINE', 'CREATE', 'DELETE', 'RENAME',
				'SUBSCRIBE', 'UNSUBSCRIBE', 'LIST', 'LSUB', 'STATUS', 'APPEND', 'IDLE',
				'NAMESPACE']
		}
		'selected' {
			return verb !in ['STARTTLS', 'LOGIN', 'AUTHENTICATE']
		}
		else {
			return false
		}
	}
}

fn imap_dispatch(mut step ImapStep, tag string, verb string, uid_mode bool, args []ImapVal) {
	match verb {
		'CAPABILITY' {
			step.writes << imap_data('CAPABILITY ${imap_capability_line(step.state)}')
			step.writes << imap_ok(tag, '', 'CAPABILITY completed')
		}
		'NOOP' {
			step.writes << imap_ok(tag, '', 'NOOP completed')
		}
		'LOGOUT' {
			step.writes << ImapOut{
				tag:    '*'
				status: 'bye'
				text:   'IMAP4rev2 server logging out'
			}
			step.writes << imap_ok(tag, '', 'LOGOUT completed')
			step.state.phase = 'logout'
			step.action = 'close'
		}
		'STARTTLS' {
			imap_do_starttls(mut step, tag)
		}
		'LOGIN' {
			imap_do_login(mut step, tag, args)
		}
		'AUTHENTICATE' {
			imap_do_authenticate(mut step, tag, args)
		}
		'ENABLE' {
			mut enabled := []string{}
			for a in args {
				name := a.str_or_empty().to_upper()
				match name {
					'IMAP4REV2' {
						step.state.rev2_enabled = true
						enabled << 'IMAP4rev2'
					}
					'CONDSTORE', 'QRESYNC' {
						step.state.condstore = true
						enabled << name
					}
					'UTF8=ACCEPT' {
						step.state.utf8_accept = true
						enabled << name
					}
					else {}
				}
			}
			if enabled.len > 0 {
				step.writes << imap_data('ENABLED ${enabled.join(' ')}')
			}
			step.writes << imap_ok(tag, '', 'ENABLE completed')
		}
		'UNSELECT', 'CLOSE' {
			// §3.3 — there is no `close` VERB on the client for the reason
			// `CLOSE`'s implicit expunge is too surprising to hide. The
			// server still accepts the command, because rev2 keeps it.
			step.state.phase = 'authenticated'
			step.state.mailbox = ''
			step.writes << imap_ok(tag, '', '${verb} completed')
		}
		'IDLE' {
			step.state.idling = true
			step.state.idle_tag = tag
			step.writes << ImapOut{
				tag:    '+'
				status: 'continue'
				text:   'idling'
			}
		}
		'NAMESPACE' {
			step.writes << imap_data('NAMESPACE (("" "/")) NIL NIL')
			step.writes << imap_ok(tag, '', 'NAMESPACE completed')
		}
		else {
			imap_emit_op(mut step, tag, verb, uid_mode, args)
		}
	}
}

// ── LOGIN / AUTHENTICATE (§1.2, §3.2, §6.2) ─────────────────────────────

// imap_credential_wall is §1.2, executable: LOGIN and AUTHENTICATE are
// refused on an unprotected connection under EVERY `tls=` setting.
// "Turning off the TLS requirement does not turn on cleartext
// credentials", which for IMAP means the opt-out is only usable for an
// anonymous or pre-authenticated session.
fn imap_credential_wall(mut step ImapStep, tag string, verb string) bool {
	if step.state.tls {
		return false
	}
	imap_note_error(mut step, imap_refuse(tag, 'no', 'PRIVACYREQUIRED', '${verb} never crosses an unprotected connection under any tls= setting; LOGINDISABLED is advertised for exactly this reason (imap.md §1.2, §6.2)',
		imap_err_tls_required))
	return true
}

fn imap_count_auth_attempt(mut step ImapStep) bool {
	step.state.auth_attempts++
	if step.state.auth_attempts > step.state.policy.max_auth_attempts {
		imap_hard_limit(mut step, 'too many authentication attempts (${step.state.policy.max_auth_attempts})')
		return true
	}
	return false
}

fn imap_do_login(mut step ImapStep, tag string, args []ImapVal) {
	if imap_credential_wall(mut step, tag, 'LOGIN') {
		return
	}
	if imap_count_auth_attempt(mut step) {
		return
	}
	if args.len < 2 {
		imap_note_error(mut step, imap_refuse(tag, 'bad', '', 'LOGIN takes a user and a password (RFC 9051 §6.2.3)',
			imap_err_syntax))
		return
	}
	imap_auth_decide(mut step, tag, 'LOGIN', args[0].str_or_empty(), args[1].str_or_empty())
}

fn imap_do_authenticate(mut step ImapStep, tag string, args []ImapVal) {
	if imap_credential_wall(mut step, tag, 'AUTHENTICATE') {
		return
	}
	if args.len < 1 {
		imap_note_error(mut step, imap_refuse(tag, 'bad', '', 'AUTHENTICATE takes a mechanism (RFC 9051 §6.2.2)',
			imap_err_syntax))
		return
	}
	mech := args[0].str_or_empty().to_upper()
	// §1.2's permanently refused set. The refusal itself is the REGISTRY's
	// — sasl.md §5's CXER5901, read from sasl's own table rather than
	// re-decided here — so it is decided once for both transports (§3.2).
	reason := sasl_refusal_reason(mech)
	if reason != '' {
		if imap_count_auth_attempt(mut step) {
			return
		}
		mut o := imap_refuse(tag, 'no', 'AUTHENTICATIONFAILED', 'unsupported authentication mechanism ${mech}',
			imap_err_auth_unavailable)
		o.cause = 'cx-err:CXER5901'
		o.causems = 'E_SASL_MECHANISM_UNAVAILABLE: ${mech} is permanently refused (sasl.md §5) — ${reason}'
		imap_note_error(mut step, o)
		return
	}
	if mech !in ['PLAIN', 'LOGIN', 'OAUTHBEARER', 'XOAUTH2'] {
		if imap_count_auth_attempt(mut step) {
			return
		}
		mut o := imap_refuse(tag, 'no', 'AUTHENTICATIONFAILED', 'unsupported authentication mechanism ${mech}',
			imap_err_auth_unavailable)
		o.cause = 'cx-err:CXER5901'
		o.causems = 'E_SASL_MECHANISM_UNAVAILABLE: ${mech} is not one of the four v1 mechanisms (PLAIN, LOGIN, OAUTHBEARER, XOAUTH2 — sasl.md §1)'
		imap_note_error(mut step, o)
		return
	}
	if args.len < 2 {
		// RFC 4959's SASL-IR is what our own client always sends; a peer
		// that withholds it would need a `+` round trip this fold cannot
		// carry without a second entry point, so it is refused rather than
		// half-implemented.
		if imap_count_auth_attempt(mut step) {
			return
		}
		imap_note_error(mut step, imap_refuse(tag, 'no', '', 'this server requires the RFC 4959 SASL initial response on the AUTHENTICATE line (SASL-IR is advertised)',
			imap_err_auth_unavailable))
		return
	}
	if imap_count_auth_attempt(mut step) {
		return
	}
	raw := base64.decode(args[1].str_or_empty())
	user, secret := imap_sasl_identity(mech, raw)
	// R-IMAP-2 (b) — a policy declaring no `[credential]` hands the
	// credential to #1413 as an `[op]`; the store is where account records,
	// password hashes and per-account policy live.
	if step.state.policy.credentials.len == 0 {
		mut a := [imap_attr_atom('mechanism', mech.to_lower())]
		if user != '' {
			a << imap_attr('authcid', user)
		}
		auth := imap_el('sasl-auth', a, [])
		step.state.pending_tag = tag
		step.state.pending_kind = 'authenticate'
		step.ops << imap_el('op', [imap_attr_atom('kind', 'authenticate'), imap_attr('tag', tag)],
			[auth])
		return
	}
	step.state.auth_mech = mech
	imap_auth_decide(mut step, tag, mech, user, secret)
}

// imap_sasl_identity lifts the one pair a SERVER needs out of the
// mechanism's framing. The gs2 header and the %x01 separators are sasl's
// business (sasl.md §7.1); this reads what they carry.
fn imap_sasl_identity(mech string, raw []u8) (string, string) {
	match mech {
		'PLAIN' {
			// RFC 4616 §2: `[authzid] NUL authcid NUL passwd`.
			parts := raw.bytestr().split('\0')
			if parts.len != 3 {
				return '', ''
			}
			return parts[1], parts[2]
		}
		'OAUTHBEARER', 'XOAUTH2' {
			mut user := ''
			mut token := ''
			for field in raw.bytestr().split('\x01') {
				if field.starts_with('user=') {
					user = field[5..]
				}
				if field.starts_with('auth=Bearer ') {
					token = field[12..]
				}
			}
			return user, token
		}
		else {
			return '', ''
		}
	}
}

// imap_auth_decide is the fail-closed verdict. A policy that declares NO
// credential authenticates NOBODY, so a deployment that forgot to
// configure one cannot accidentally accept every password — the opposite
// failure to the one a default-accept would produce.
fn imap_auth_decide(mut step ImapStep, tag string, mech string, user string, secret string) {
	mut ok := false
	if user != '' {
		for c in step.state.policy.credentials {
			if c.authcid == user && c.secret == secret {
				ok = true
				break
			}
		}
	}
	if !ok {
		imap_note_error(mut step, imap_refuse(tag, 'no', 'AUTHENTICATIONFAILED', 'authentication failed',
			imap_err_auth_failed))
		return
	}
	step.state.auth_id = user
	step.state.auth_mech = mech
	step.state.phase = 'authenticated'
	step.writes << imap_ok(tag, 'CAPABILITY ${imap_capability_line(step.state)}', 'authenticated')
}

// ── the store operations (§3.6, R-IMAP-2 (b)) ───────────────────────────

fn imap_emit_op(mut step ImapStep, tag string, verb string, uid_mode bool, args []ImapVal) {
	// §7's last paragraph, made structural: an agent under a "may read, may
	// not modify" grant issues EXAMINE, and the SERVER then refuses a
	// STORE — "so the restriction is enforced by the protocol as well as by
	// the PEP, and a bug in one does not defeat the other". `COPY` is not
	// on this list: it reads the selected mailbox and writes another one,
	// which read-only does not forbid.
	if step.state.read_only && verb in ['STORE', 'EXPUNGE', 'MOVE'] {
		imap_note_error(mut step, imap_refuse(tag, 'no', 'CANNOT', '${verb} is refused: this mailbox was opened READ-ONLY with EXAMINE (imap.md §3.3, §7)',
			imap_err_sequence))
		return
	}
	op := imap_build_op(step.state, tag, verb, uid_mode, args) or {
		e := imap_split_err(err)
		imap_note_error(mut step, imap_refuse(tag, 'bad', '', e.text, e.code))
		return
	}
	if imap_attr_of(op, 'kind') == 'select' {
		// The requested mode is remembered now, because the store's answer
		// carries what the MAILBOX is and not what the client asked for.
		step.state.read_only = imap_attr_of(op, 'read-only') == 'true'
	}
	step.state.pending_tag = tag
	step.state.pending_kind = imap_attr_of(op, 'kind')
	step.ops << op
}

fn imap_build_op(s ImapState, tag string, verb string, uid_mode bool, args []ImapVal) !cx.Node {
	mut attrs := [imap_attr('tag', tag)]
	mut items := []cx.Node{}
	mut kind := ''
	match verb {
		'SELECT', 'EXAMINE' {
			kind = 'select'
			if args.len < 1 {
				return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: ${verb} takes a mailbox name')
			}
			attrs << imap_attr('mailbox', imap_mailbox_arg(args[0])!)
			attrs << imap_attr_bool('read-only', verb == 'EXAMINE')
			for a in args[1..] {
				if a.kind == `(` && a.items.len >= 2
					&& a.items[0].str_or_empty().to_upper() == 'QRESYNC' {
					inner := a.items[1]
					if inner.kind == `(` && inner.items.len >= 2 {
						attrs << imap_attr_int('uidvalidity', inner.items[0].num)
						attrs << imap_attr_int('modseq', inner.items[1].num)
					}
				}
			}
		}
		'CREATE' {
			kind = 'create'
			attrs << imap_attr('mailbox', imap_mailbox_arg_at(args, 0, verb)!)
		}
		'DELETE' {
			kind = 'delete'
			attrs << imap_attr('mailbox', imap_mailbox_arg_at(args, 0, verb)!)
		}
		'RENAME' {
			kind = 'rename'
			attrs << imap_attr('mailbox', imap_mailbox_arg_at(args, 0, verb)!)
			attrs << imap_attr('to', imap_mailbox_arg_at(args, 1, verb)!)
		}
		'SUBSCRIBE', 'UNSUBSCRIBE' {
			kind = 'subscribe'
			attrs << imap_attr('mailbox', imap_mailbox_arg_at(args, 0, verb)!)
			attrs << imap_attr_bool('subscribe', verb == 'SUBSCRIBE')
		}
		'LIST', 'LSUB' {
			kind = 'list'
			mut ref_idx := 0
			mut selectors := []string{}
			if args.len > 0 && args[0].kind == `(` {
				for sel in args[0].items {
					selectors << sel.str_or_empty().to_upper()
				}
				ref_idx = 1
			}
			if args.len < ref_idx + 2 {
				return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: ${verb} takes a reference and a pattern')
			}
			attrs << imap_attr('reference', args[ref_idx].str_or_empty())
			attrs << imap_attr('pattern', args[ref_idx + 1].str_or_empty())
			attrs << imap_attr_bool('subscribed', verb == 'LSUB' || 'SUBSCRIBED' in selectors)
			attrs << imap_attr_bool('special-use', 'SPECIAL-USE' in selectors)
			for a in args[ref_idx + 2..] {
				if a.kind == `(` {
					for it in a.items {
						if it.kind == `(` {
							for sub in it.items {
								items << imap_text_el('item', sub.str_or_empty().to_upper())
							}
						}
					}
				}
			}
		}
		'STATUS' {
			kind = 'status'
			attrs << imap_attr('mailbox', imap_mailbox_arg_at(args, 0, verb)!)
			if args.len < 2 || args[1].kind != `(` {
				return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: STATUS takes a parenthesized item list (RFC 9051 §6.3.11)')
			}
			for it in args[1].items {
				items << imap_text_el('item', it.str_or_empty().to_upper())
			}
		}
		'APPEND' {
			kind = 'append'
			attrs << imap_attr('mailbox', imap_mailbox_arg_at(args, 0, verb)!)
			mut idx := 1
			if idx < args.len && args[idx].kind == `(` {
				for f in args[idx].items {
					items << imap_text_el('flag', f.str_or_empty())
				}
				idx++
			}
			if idx < args.len && args[idx].kind == `q` && idx + 1 < args.len {
				attrs << imap_attr('internal-date', args[idx].text)
				idx++
			}
			if idx >= args.len {
				return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: APPEND takes the message octets as a literal (RFC 9051 §6.3.12)')
			}
			octets := args[idx].str_or_empty()
			items << imap_text_el('body', octets)
			// §2.5's one message model: the parse happens ONCE, here, rather
			// than in every store implementation.
			if parsed := email_stdlib_builtin('email-parse', [cx.mk_string(octets)]) {
				if parsed.is_element() && parsed.element().name == 'message' {
					items << parsed
				}
			}
		}
		'FETCH' {
			kind = 'fetch'
			if args.len < 2 {
				return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: FETCH takes a sequence set and an item list')
			}
			attrs << imap_attr('mailbox', s.mailbox)
			attrs << imap_attr_bool('uid', uid_mode)
			items << imap_set_arg(args[0], s.policy)!
			items << imap_items_arg(args[1])
			for a in args[2..] {
				if a.kind == `(` && a.items.len >= 2
					&& a.items[0].str_or_empty().to_upper() == 'CHANGEDSINCE' {
					attrs << imap_attr_int('changed-since', a.items[1].num)
				}
			}
		}
		'STORE' {
			kind = 'store'
			if args.len < 3 {
				return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: STORE takes a sequence set, an operation and a flag list')
			}
			attrs << imap_attr('mailbox', s.mailbox)
			attrs << imap_attr_bool('uid', uid_mode)
			items << imap_set_arg(args[0], s.policy)!
			mut idx := 1
			if args[idx].kind == `(` && args[idx].items.len >= 2
				&& args[idx].items[0].str_or_empty().to_upper() == 'UNCHANGEDSINCE' {
				attrs << imap_attr_int('unchanged-since', args[idx].items[1].num)
				idx++
			}
			if idx + 1 >= args.len {
				return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: STORE takes an operation and a flag list')
			}
			op_word := args[idx].str_or_empty().to_upper()
			name := match true {
				op_word.starts_with('+FLAGS') { 'flags-add' }
				op_word.starts_with('-FLAGS') { 'flags-remove' }
				op_word.starts_with('FLAGS') { 'flags-set' }
				else { '' }
			}
			if name == '' {
				return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: STORE takes FLAGS, +FLAGS or -FLAGS (RFC 9051 §6.4.6)')
			}
			mut flags := []cx.Node{}
			if args[idx + 1].kind == `(` {
				for f in args[idx + 1].items {
					flags << imap_text_el('flag', f.str_or_empty())
				}
			} else {
				flags << imap_text_el('flag', args[idx + 1].str_or_empty())
			}
			items << imap_el(name, [imap_attr_bool('silent', op_word.ends_with('.SILENT'))],
				flags)
		}
		'SEARCH' {
			kind = 'search'
			attrs << imap_attr('mailbox', s.mailbox)
			attrs << imap_attr_bool('uid', uid_mode)
			mut save := false
			mut keys := []ImapVal{}
			mut i := 0
			for i < args.len {
				w := args[i].str_or_empty().to_upper()
				if w == 'RETURN' && i + 1 < args.len && args[i + 1].kind == `(` {
					for r in args[i + 1].items {
						if r.str_or_empty().to_upper() == 'SAVE' {
							save = true
						}
					}
					i += 2
					continue
				}
				keys << args[i]
				i++
			}
			attrs << imap_attr_bool('save', save)
			items << imap_el('search', [], imap_search_nodes(keys))
		}
		'COPY', 'MOVE' {
			kind = verb.to_lower()
			if args.len < 2 {
				return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: ${verb} takes a sequence set and a mailbox')
			}
			attrs << imap_attr('mailbox', s.mailbox)
			attrs << imap_attr('to', imap_mailbox_arg(args[1])!)
			attrs << imap_attr_bool('uid', uid_mode)
			items << imap_set_arg(args[0], s.policy)!
		}
		'EXPUNGE' {
			kind = 'expunge'
			attrs << imap_attr('mailbox', s.mailbox)
			attrs << imap_attr_bool('uid', uid_mode)
			if args.len > 0 {
				items << imap_set_arg(args[0], s.policy)!
			}
		}
		else {
			return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: ${verb} is not a store operation')
		}
	}
	mut all := [imap_attr_atom('kind', kind)]
	all << attrs
	return imap_el('op', all, items)
}

fn imap_mailbox_arg(v ImapVal) !string {
	name := v.str_or_empty()
	imap_mailbox_check(name, false)!
	return name
}

fn imap_mailbox_arg_at(args []ImapVal, idx int, verb string) !string {
	if idx >= args.len {
		return imap_err(imap_err_syntax, 'E_IMAP_SYNTAX: ${verb} takes a mailbox name')
	}
	return imap_mailbox_arg(args[idx])!
}

fn imap_set_arg(v ImapVal, p ImapPolicy) !cx.Node {
	set := imap_parse_set(v.str_or_empty(), p.max_set_cardinality, p.max_set_bytes)!
	return imap_set_node(set)
}

fn imap_items_arg(v ImapVal) cx.Node {
	mut items := []cx.Node{}
	if v.kind == `(` {
		for it in v.items {
			items << imap_text_el('item', it.str_or_empty())
		}
	} else {
		items << imap_text_el('item', v.str_or_empty())
	}
	return imap_el('items', [], items)
}

// imap_search_nodes carries the peer's search keys through as values. The
// store decides what they mean; this module decides only that they ARE
// values and never a string the store would have to re-tokenize.
fn imap_search_nodes(keys []ImapVal) []cx.Node {
	mut out := []cx.Node{}
	mut i := 0
	for i < keys.len {
		w := keys[i].str_or_empty()
		up := w.to_upper()
		match up {
			'UNSEEN' {
				out << imap_el('not', [], [imap_text_el('flag', '\\Seen')])
				i++
			}
			'SEEN', 'ANSWERED', 'FLAGGED', 'DELETED', 'DRAFT' {
				out << imap_text_el('flag', '\\' + up[0..1] + up[1..].to_lower())
				i++
			}
			'ALL', 'NEW', 'OLD' {
				out << imap_el(up.to_lower(), [], [])
				i++
			}
			'NOT' {
				if i + 1 < keys.len {
					out << imap_el('not', [], imap_search_nodes([keys[i + 1]]))
					i += 2
				} else {
					i++
				}
			}
			'KEYWORD', 'UNKEYWORD' {
				if i + 1 < keys.len {
					leaf := imap_text_el('flag', keys[i + 1].str_or_empty())
					out << if up == 'KEYWORD' {
						leaf
					} else {
						imap_el('not', [], [leaf])
					}
					i += 2
				} else {
					i++
				}
			}
			else {
				if i + 1 < keys.len && keys[i + 1].is_str() {
					out << imap_text_el(up.to_lower(), keys[i + 1].str_or_empty())
					i += 2
				} else {
					out << imap_el(up.to_lower(), [], [])
					i++
				}
			}
		}
	}
	return out
}

// ── rendering the store's answer (§3.6) ─────────────────────────────────
// Every wire byte comes from here. That is what keeps #1413's store free
// of IMAP syntax, and what makes #1417's two-process lane meaningful:
// every byte our server emits came from one place.

fn imap_apply_result(mut step ImapStep, res cx.Node) {
	tag := step.state.pending_tag
	kind := step.state.pending_kind
	step.state.pending_tag = ''
	step.state.pending_kind = ''
	step.state.op_result = none
	if tag == '' {
		return
	}
	if is_err_value(res) || (res.is_element() && res.element().name == 'err') {
		// §3.6 — "an `[err]` becomes a tagged NO with the store's own code
		// as text". A panic is 5814 and never a BAD: BAD tells the client
		// its command was malformed and invites it to retry differently,
		// which is a lie when the fault is ours.
		step.writes << imap_refuse(tag, 'no', '', imap_attr_of(res, 'message'), imap_err_handler)
		return
	}
	if !res.is_element() || res.element().name != 'op-result' {
		step.writes << imap_refuse(tag, 'no', 'SERVERBUG', 'the store handler returned no [op-result]; the operation was NOT performed (imap.md §3.6)',
			imap_err_handler)
		return
	}
	match kind {
		'select' {
			imap_render_select(mut step, tag, res)
		}
		'list' {
			for mb in imap_children(res, 'mailbox') {
				step.writes << imap_data(imap_list_line(mb))
			}
			step.writes << imap_ok(tag, '', 'LIST completed')
		}
		'status' {
			for mb in imap_children(res, 'mailbox') {
				step.writes << imap_data(imap_status_line(mb))
			}
			step.writes << imap_ok(tag, '', 'STATUS completed')
		}
		'fetch' {
			for m in imap_children(res, 'msg') {
				step.writes << imap_data(imap_fetch_line(m))
			}
			step.writes << imap_ok(tag, '', 'FETCH completed')
		}
		'search' {
			step.writes << imap_data(imap_search_line(tag, res))
			step.writes << imap_ok(tag, '', 'SEARCH completed')
		}
		'store' {
			for m in imap_children(res, 'msg') {
				step.writes << imap_data(imap_fetch_line(m))
			}
			mut failed := []string{}
			for f in imap_children(res, 'failed') {
				failed << imap_attr_of(f, 'uid')
			}
			if failed.len > 0 {
				// CONDSTORE's conditional store: the failed UIDs come back in
				// the result rather than being silently overwritten (§3.4).
				step.writes << imap_ok(tag, 'MODIFIED ${failed.join(',')}', 'STORE completed')
			} else {
				step.writes << imap_ok(tag, '', 'STORE completed')
			}
		}
		'expunge' {
			mut uids := []string{}
			for v in imap_children(res, 'vanished') {
				uids << imap_attr_of(v, 'uid')
			}
			if uids.len > 0 {
				step.writes << imap_data('VANISHED ${uids.join(',')}')
			}
			step.writes << imap_ok(tag, '', 'EXPUNGE completed')
		}
		'copy', 'move' {
			if cu := imap_child(res, 'copyuid') {
					copy_code := 'COPYUID ${imap_attr_of(cu, 'uidvalidity')} ${imap_attr_of(cu, 'from')} ${imap_attr_of(cu, 'to')}'
				step.writes << imap_ok(tag, copy_code, '${kind.to_upper()} completed')
			} else {
				step.writes << imap_ok(tag, '', '${kind.to_upper()} completed')
			}
		}
		'append' {
			if au := imap_child(res, 'appenduid') {
				append_code := 'APPENDUID ${imap_attr_of(au, 'uidvalidity')} ${imap_attr_of(au, 'uid')}'
				step.writes << imap_ok(tag, append_code, 'APPEND completed')
			} else {
				step.writes << imap_ok(tag, '', 'APPEND completed')
			}
		}
		'authenticate' {
			identity := imap_attr_of(res, 'identity')
			if identity == '' {
				imap_note_error(mut step, imap_refuse(tag, 'no', 'AUTHENTICATIONFAILED',
					'authentication failed', imap_err_auth_failed))
				return
			}
			step.state.auth_id = identity
			step.state.phase = 'authenticated'
			step.writes << imap_ok(tag, 'CAPABILITY ${imap_capability_line(step.state)}',
				'authenticated')
		}
		else {
			step.writes << imap_ok(tag, '', '${kind.to_upper()} completed')
		}
	}
}

fn imap_render_select(mut step ImapStep, tag string, res cx.Node) {
	mb := imap_child(res, 'mailbox') or {
		step.writes << imap_refuse(tag, 'no', '', 'no such mailbox', imap_err_handler)
		return
	}
	exists := imap_attr_of(mb, 'exists')
	step.writes << imap_data('${if exists == '' { '0' } else { exists }} EXISTS')
	mut flags := []string{}
	for f in imap_children(mb, 'flag') {
		flags << xpath_string_value(f)
	}
	if flags.len == 0 {
		flags = ['\\Answered', '\\Flagged', '\\Deleted', '\\Seen', '\\Draft']
	}
	step.writes << imap_data('FLAGS (${flags.join(' ')})')
	mut perm := []string{}
	for f in imap_children(mb, 'permanent-flag') {
		perm << xpath_string_value(f)
	}
	if perm.len == 0 {
		perm = ['\\*']
	}
	step.writes << ImapOut{
		tag:    '*'
		status: 'ok'
		code:   'PERMANENTFLAGS (${perm.join(' ')})'
		text:   'limited'
	}
	for pair in [['uidvalidity', 'UIDVALIDITY'], ['uidnext', 'UIDNEXT'],
		['highest-modseq', 'HIGHESTMODSEQ']] {
		v := imap_attr_of(mb, pair[0])
		if v != '' {
			step.writes << ImapOut{
				tag:    '*'
				status: 'ok'
				code:   '${pair[1]} ${v}'
				text:   'ok'
			}
		}
	}
	step.state.phase = 'selected'
	step.state.mailbox = imap_attr_of(mb, 'name')
	ro := imap_attr_of(mb, 'read-only') == 'true' || step.state.read_only
	step.writes << imap_ok(tag, if ro { 'READ-ONLY' } else { 'READ-WRITE' }, 'SELECT completed')
}

fn imap_list_line(mb cx.Node) string {
	mut attrs := []string{}
	for a in imap_children(mb, 'attr') {
		attrs << xpath_string_value(a)
	}
	delim := imap_attr_of(mb, 'delimiter')
	d := if delim == '' { 'NIL' } else { '"${delim}"' }
	return 'LIST (${attrs.join(' ')}) ${d} ${imap_quote_astring(imap_attr_of(mb, 'name'))}'
}

fn imap_status_line(mb cx.Node) string {
	mut parts := []string{}
	for pair in [['messages', 'MESSAGES'], ['uidnext', 'UIDNEXT'], ['uidvalidity', 'UIDVALIDITY'],
		['unseen', 'UNSEEN'], ['size', 'SIZE'], ['deleted', 'DELETED'],
		['highest-modseq', 'HIGHESTMODSEQ']] {
		v := imap_attr_of(mb, pair[0])
		if v != '' {
			parts << '${pair[1]} ${v}'
		}
	}
	return 'STATUS ${imap_quote_astring(imap_attr_of(mb, 'name'))} (${parts.join(' ')})'
}

fn imap_fetch_line(m cx.Node) string {
	mut parts := []string{}
	seq := imap_attr_of(m, 'seq')
	uid := imap_attr_of(m, 'uid')
	if uid != '' {
		parts << 'UID ${uid}'
	}
	mut flags := []string{}
	for f in imap_children(m, 'flag') {
		flags << xpath_string_value(f)
	}
	if flags.len > 0 {
		parts << 'FLAGS (${flags.join(' ')})'
	}
	size := imap_attr_of(m, 'size')
	if size != '' {
		parts << 'RFC822.SIZE ${size}'
	}
	date := imap_attr_of(m, 'internal-date')
	if date != '' {
		parts << 'INTERNALDATE "${date}"'
	}
	modseq := imap_attr_of(m, 'modseq')
	if modseq != '' {
		parts << 'MODSEQ (${modseq})'
	}
	if b := imap_child(m, 'body') {
		octets := xpath_string_value(b)
		parts << 'BODY[] {${octets.len}}\r\n${octets}'
	}
	n := if seq == '' { '1' } else { seq }
	return '${n} FETCH (${parts.join(' ')})'
}

fn imap_search_line(tag string, res cx.Node) string {
	sr := imap_child(res, 'search-result') or {
		return 'ESEARCH (TAG "${tag}") UID'
	}
	mut uids := []string{}
	for u in imap_children(sr, 'uid') {
		uids << xpath_string_value(u)
	}
	mut line := 'ESEARCH (TAG "${tag}") UID'
	if uids.len > 0 {
		line += ' ALL ${uids.join(',')}'
	}
	return line
}

fn imap_quote_astring(s string) string {
	if imap_is_atom(s) {
		return s
	}
	mut out := []u8{}
	out << `"`
	for i in 0 .. s.len {
		c := s[i]
		if c == `"` || c == `\\` {
			out << `\\`
		}
		out << c
	}
	out << `"`
	return out.bytestr()
}

// ── the Ring-2 seam for the driver ──────────────────────────────────────

// imap_state_with_result appends the store's `[op-result …]` to a state so
// the next `server-step` renders it. The splice is the driver's ONE way
// back into the fold, and it keeps the public surface at the two verbs
// §3.6 declares.
pub fn imap_state_with_result(state cx.Node, result cx.Node) cx.Node {
	if !state.is_element() {
		return state
	}
	el := state.element()
	mut items := []cx.Node{}
	for it in el.items {
		if it.is_element() && it.element().name in ['op-result', 'err'] {
			continue
		}
		items << it
	}
	items << result
	return cx.mk_element(cx.Element{
		name:  el.name
		attrs: el.attrs
		items: items
	})
}

// imap_state_window_rolled is §5.4's rate window seen from the DRIVER.
// §4 says no verb reads the clock, so the pure machine holds the COUNT and
// the refusal and the driver holds the `now` the window is measured
// against; when the configured window has elapsed the driver rolls the
// counter to zero and the next window starts. Nothing else on the state
// changes, so a rolled state folds exactly as the one it replaced.
pub fn imap_state_window_rolled(state cx.Node) cx.Node {
	if !state.is_element() {
		return state
	}
	el := state.element()
	mut attrs := []cx.Attribute{}
	for a in el.attrs {
		if a.name == 'rate-commands' {
			continue
		}
		attrs << a
	}
	attrs << imap_attr_int('rate-commands', 0)
	return cx.mk_element(cx.Element{
		name:  el.name
		attrs: attrs
		items: el.items
	})
}

// imap_untagged_push renders a `notify` event as the untagged data every
// session with that mailbox selected must receive (§3.7).
pub fn imap_notify_lines(event cx.Node, mailbox string) []string {
	if !event.is_element() || event.element().name != 'mailbox-changed' {
		return []string{}
	}
	if imap_attr_of(event, 'name') != mailbox {
		return []string{}
	}
	mut out := []string{}
	exists := imap_attr_of(event, 'exists')
	if exists != '' {
		out << '* ${exists} EXISTS\r\n'
	}
	ms := imap_attr_of(event, 'highest-modseq')
	if ms != '' {
		out << '* OK [HIGHESTMODSEQ ${ms}] mailbox changed\r\n'
	}
	un := imap_attr_of(event, 'uidnext')
	if un != '' {
		out << '* OK [UIDNEXT ${un}] mailbox changed\r\n'
	}
	return out
}

pub fn imap_step_write_octets(step cx.Node) []u8 {
	mut out := []u8{}
	for w in imap_children(step, 'write') {
		out << xpath_string_value(w).bytes()
	}
	return out
}
