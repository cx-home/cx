module mail

import code {
	sasl_refusal_reason,
	arg_bytes,
	email_stdlib_builtin,
	mk_err,
	xpath_string_value,
}
import cx
import encoding.base64

// stdlib_smtp_server.v — the ESMTP receive state machine of
// spec/03-approved/platform/smtp.md §3.5 and §5, as a PURE fold over
// octets. (RULED: 1085-a, 1085-b — #1085.)
//
// §3.5 calls this "the module's centre of gravity", and every property §5
// asserts is a property of the two functions below: the command grammar,
// the state ordering, the bounds, the strictness, the pipelining
// discipline, the path grammar and the one `Received:` header. It reads no
// clock (`opts.now` when a policy needs one), touches no socket, and needs
// no capability — which is why the WHOLE of conformance/platform/smtp.cxd's
// attack corpus is `[$smtp:server-step $state $hostile-bytes]` with no port
// and no grant, and why an implementation that moved any check into the
// driver would be caught by the corpus failing to see it.
//
// ── What the driver still owns, and why that is not a leak ──────────────
// Three things a pure function cannot do, each returned as a VALUE for the
// driver to act on rather than performed here:
//
//   action=:upgrade-tls   wrap the socket (§3.1 step 4)
//   action=:close         close it
//   [delivery …]          call the handler
//
// At end-of-DATA the step carries BOTH a completed `[delivery]` and a
// DEFAULT `250 2.0.0` reply; `serve` (vcx/platform/stdlib_smtp_wire.v)
// replaces that reply with the handler's `[smtp-verdict]`, and the same
// substitution is what `opts.rcpt-handler` does to a `RCPT`'s `250`. The
// default is not a guess about the handler's answer — it is what the
// protocol requires when there is no handler at all, which is exactly the
// case the corpus drives.
//
// ── One deliberate addition to §2.2, recorded here ──────────────────────
// `[smtp-policy]` accepts `[credential authcid="…" secret="…"]` children.
// smtp.md gives the SERVER no way to verify a credential — no handler in
// §3.6's opts table, no store, no policy child — and yet §5.2 bounds
// `max-auth-attempts` at three FAILED attempts and §9.1 pins the fourth.
// Those sentences need a verifier. Rather than invent a callback (§7.1:
// "there are no callbacks, no listeners, no registries"), the credential
// set is a VALUE on the policy, which is the shape everything policy-ish
// takes here (§5.5 says exactly that about greylisting). A policy that
// declares NO credential authenticates NOBODY — fail-closed, so a
// deployment that forgot to configure one cannot accidentally accept
// every password.

// ── §5.2 defaults: RFC 5321 §4.5.3.1's minimums, or larger ─────────────
const smtp_default_max_line_bytes = 1000 // §4.5.3.1.6, incl. CRLF
const smtp_default_max_command_bytes = 512 // §4.5.3.1.4
const smtp_default_max_path_bytes = 256 // §4.5.3.1.3
const smtp_default_max_rcpt = 100 // §4.5.3.1.8
const smtp_default_max_message_bytes = i64(26214400) // 25 MiB, RFC 1870
const smtp_default_max_header_bytes = i64(1048576) // 1 MiB — an attack
const smtp_default_max_headers = 1000
const smtp_default_max_commands = 1000
const smtp_default_max_errors = 10 // the brute-force wall
const smtp_default_max_auth_attempts = 3
const smtp_default_max_null_commands = 10 // the bare-CRLF flood

const smtp_auth_mechs = ['PLAIN', 'LOGIN', 'OAUTHBEARER', 'XOAUTH2']

// The ESMTP parameters this server IMPLEMENTS. RFC 5321 §4.1.1.11 requires
// a server that receives a parameter it does not recognize to answer
// `555 5.5.4` — not to ignore it. Ignoring is worse than it sounds: a
// sender that asked for `REQUIRETLS` or `HOLDFOR` and got a silent 250
// believes a guarantee it was never given, and the guarantee is the whole
// reason it sent the parameter.
const smtp_mail_params_known = ['SIZE', 'BODY', 'SMTPUTF8', 'RET', 'ENVID', 'AUTH']
const smtp_rcpt_params_known = ['NOTIFY', 'ORCPT']

// ── the policy value (§2.2, §5.2) ───────────────────────────────────────

struct SmtpCredential {
	authcid string
	secret  string
}

struct SmtpPolicy {
mut:
	tls               string // required | opportunistic | none
	hostname          string
	max_line_bytes    int
	max_command_bytes int
	max_path_bytes    int
	max_rcpt          int
	max_message_bytes i64
	max_header_bytes  i64
	max_headers       int
	max_commands      int
	max_errors        int
	max_auth_attempts int
	max_null_commands int
	smtputf8          bool
	eightbitmime      bool
	pipelining        bool
	chunking          bool
	dsn               bool
	enhanced          bool
	rate_window       string
	rate_max          int
	credentials       []SmtpCredential
}

fn smtp_default_policy() SmtpPolicy {
	return SmtpPolicy{
		tls:               'required'
		max_line_bytes:    smtp_default_max_line_bytes
		max_command_bytes: smtp_default_max_command_bytes
		max_path_bytes:    smtp_default_max_path_bytes
		max_rcpt:          smtp_default_max_rcpt
		max_message_bytes: smtp_default_max_message_bytes
		max_header_bytes:  smtp_default_max_header_bytes
		max_headers:       smtp_default_max_headers
		max_commands:      smtp_default_max_commands
		max_errors:        smtp_default_max_errors
		max_auth_attempts: smtp_default_max_auth_attempts
		max_null_commands: smtp_default_max_null_commands
		smtputf8:          true
		eightbitmime:      true
		pipelining:        true
		chunking:          true
		dsn:               true
		enhanced:          true
		rate_max:          0
	}
}

// smtp_policy_child reads a `[key true]` / `[key false]` toggle child. The
// toggles are children rather than attributes because §2.2 writes them
// that way (`[smtputf8 true]`), and because an advertisement switch that
// reads like an attribute invites a deployment to spell it as one on a
// value assembled from a document.
fn smtp_policy_toggle(el cx.Element, name string, def bool) bool {
	for it in el.items {
		if it.is_element() && it.element().name == name {
			return xpath_string_value(it).trim_space().to_lower() != 'false'
		}
	}
	if sv := el.attr_val(name) {
		return cx.scalar_value_str_public(sv).to_lower() != 'false'
	}
	return def
}

fn smtp_policy_int(el cx.Element, name string, def int) int {
	sv := el.attr_val(name) or { return def }
	s := cx.scalar_value_str_public(sv).trim_space()
	if s == '' {
		return def
	}
	return s.int()
}

fn smtp_policy_i64(el cx.Element, name string, def i64) i64 {
	sv := el.attr_val(name) or { return def }
	s := cx.scalar_value_str_public(sv).trim_space()
	if s == '' {
		return def
	}
	return s.i64()
}

fn smtp_read_policy(n_in cx.Node) !SmtpPolicy {
	n := smtp_unwrap(n_in)
	mut p := smtp_default_policy()
	if !n.is_element() {
		return error('${smtp_err_arg_invalid}|E_SMTP_ARG_INVALID: expected an [smtp-policy …] element (smtp.md §2.2)')
	}
	el := *n.element()
	if el.name !in ['smtp-policy', 'policy'] {
		return error('${smtp_err_arg_invalid}|E_SMTP_ARG_INVALID: expected an [smtp-policy …] element, got [${el.name} …]')
	}
	tls := smtp_el_attr_str(el, 'tls').trim_space().trim_left(':').to_lower()
	if tls != '' {
		if tls !in ['required', 'opportunistic', 'none'] {
			return error('${smtp_err_arg_invalid}|E_SMTP_ARG_INVALID: tls=:${tls} is not one of :required, :opportunistic or :none (smtp.md §6.2). There is no opts.insecure boolean, no environment variable and no build flag — the opt-out is spelled in the policy VALUE or it does not exist')
		}
		p.tls = tls
	}
	mut creds := []SmtpCredential{}
	for it in el.items {
		if it.is_element() && it.element().name == 'credential' {
			ce := *it.element()
			creds << SmtpCredential{
				authcid: smtp_el_attr_str(ce, 'authcid')
				secret:  smtp_el_attr_str(ce, 'secret')
			}
		}
		if it.is_element() && it.element().name == 'rate' {
			re := *it.element()
			p.rate_window = smtp_el_attr_str(re, 'window')
			p.rate_max = smtp_policy_int(re, 'max', 0)
		}
	}
	return SmtpPolicy{
		tls:               p.tls
		hostname:          smtp_el_attr_str(el, 'hostname')
		max_line_bytes:    smtp_policy_int(el, 'max-line-bytes', p.max_line_bytes)
		max_command_bytes: smtp_policy_int(el, 'max-command-bytes', p.max_command_bytes)
		max_path_bytes:    smtp_policy_int(el, 'max-path-bytes', p.max_path_bytes)
		max_rcpt:          smtp_policy_int(el, 'max-rcpt', p.max_rcpt)
		max_message_bytes: smtp_policy_i64(el, 'max-message-bytes', p.max_message_bytes)
		max_header_bytes:  smtp_policy_i64(el, 'max-header-bytes', p.max_header_bytes)
		max_headers:       smtp_policy_int(el, 'max-headers', p.max_headers)
		max_commands:      smtp_policy_int(el, 'max-commands', p.max_commands)
		max_errors:        smtp_policy_int(el, 'max-errors', p.max_errors)
		max_auth_attempts: smtp_policy_int(el, 'max-auth-attempts', p.max_auth_attempts)
		max_null_commands: smtp_policy_int(el, 'max-null-commands', p.max_null_commands)
		smtputf8:          smtp_policy_toggle(el, 'smtputf8', true)
		eightbitmime:      smtp_policy_toggle(el, '8bitmime', true)
		pipelining:        smtp_policy_toggle(el, 'pipelining', true)
		chunking:          smtp_policy_toggle(el, 'chunking', true)
		dsn:               smtp_policy_toggle(el, 'dsn', true)
		enhanced:          smtp_policy_toggle(el, 'enhancedstatuscodes', true)
		rate_window:       p.rate_window
		rate_max:          p.rate_max
		credentials:       creds
	}
}

// smtp_policy_node renders the RESOLVED policy back onto the state. Every
// default is therefore visible in the value rather than hiding in this
// file: an operator (and smtp.cxd's smtp-032) can read the bound that
// refused a peer off the state itself, which is the reader-bounds
// discipline `saml` established and #1417's matrix depends on.
fn smtp_policy_node(p SmtpPolicy) cx.Node {
	mut attrs := [
		smtp_attr_atom('tls', p.tls),
		smtp_attr('hostname', p.hostname),
		smtp_attr_int('max-line-bytes', p.max_line_bytes),
		smtp_attr_int('max-command-bytes', p.max_command_bytes),
		smtp_attr_int('max-path-bytes', p.max_path_bytes),
		smtp_attr_int('max-rcpt', p.max_rcpt),
		smtp_attr_int('max-message-bytes', p.max_message_bytes),
		smtp_attr_int('max-header-bytes', p.max_header_bytes),
		smtp_attr_int('max-headers', p.max_headers),
		smtp_attr_int('max-commands', p.max_commands),
		smtp_attr_int('max-errors', p.max_errors),
		smtp_attr_int('max-auth-attempts', p.max_auth_attempts),
		smtp_attr_int('max-null-commands', p.max_null_commands),
		smtp_attr_bool('smtputf8', p.smtputf8),
		smtp_attr_bool('8bitmime', p.eightbitmime),
		smtp_attr_bool('pipelining', p.pipelining),
		smtp_attr_bool('chunking', p.chunking),
		smtp_attr_bool('dsn', p.dsn),
		smtp_attr_bool('enhancedstatuscodes', p.enhanced),
	]
	mut items := []cx.Node{}
	// The rate window is rendered as the CHILD it was authored as, not as
	// a pair of attributes: `server-step` re-reads the policy off the state
	// on every call, so a member the renderer spells differently from the
	// reader is a member that survives exactly one fold. A round trip that
	// silently drops a bound is a bound that stops existing after the first
	// command, which is the worst possible failure for a rate limit.
	if p.rate_max > 0 {
		items << smtp_el('rate', [smtp_attr('window', p.rate_window),
			smtp_attr_int('max', p.rate_max)], [])
	}
	for c in p.credentials {
		// The credential set rides the rendered policy INCLUDING its
		// secret, and that is a deliberate trade recorded rather than
		// hidden. `server-step` is a pure fold: the whole session lives in
		// the state value and NOTHING else, so a policy member dropped on
		// the way out is a policy member the next step does not have — and
		// a credential the server cannot see is a credential that
		// authenticates nobody, which would make §5.2's max-auth-attempts
		// unreachable and AUTH permanently broken.
		//
		// What follows from that: a `[state …]` value is as sensitive as
		// the policy the deployment handed in, and a driver that logs one
		// logs the credential set. That is the SAME sensitivity the policy
		// already had — this module neither adds nor removes a secret —
		// but it is worth saying out loud, because a state value looks like
		// a debugging artifact and is not one.
		items << smtp_el('credential', [smtp_attr('authcid', c.authcid),
			smtp_attr('secret', c.secret)], [])
	}
	return smtp_el('policy', attrs, items)
}

// ── the session state ───────────────────────────────────────────────────

struct SmtpRcpt {
	mailbox string
	params  []SmtpParam
}

struct SmtpState {
mut:
	policy        SmtpPolicy
	phase         string // greeting | ehlo | mail | rcpt | data | data-discard | bdat | bdat-discard | closed
	ehlo_name     string
	esmtp         bool // EHLO (true) vs HELO (false)
	tls_version   string
	tls_cipher    string
	auth_id       string
	auth_mech     string
	auth_stage    int
	peer_address  string
	peer_port     string
	now           string
	commands      int
	errors        int
	auth_attempts int
	null_commands int
	transactions  int
	buf           []u8
	mail_set      bool
	mail_from     string
	mail_params   []SmtpParam
	mail_size     i64
	rcpts         []SmtpRcpt
	body          []u8
	msg_bytes     i64
	header_bytes  i64
	headers       int
	in_headers    bool
	bdat_remain   i64
	bdat_last     bool
}

fn (s SmtpState) tls_active() bool {
	return s.tls_version != ''
}

fn (s SmtpState) proto() string {
	// RFC 3848 §2: SMTP / ESMTP / ESMTPA / ESMTPS / ESMTPSA.
	mut p := if s.esmtp { 'ESMTP' } else { 'SMTP' }
	if s.tls_active() {
		p += 'S'
	}
	if s.auth_id != '' {
		p += 'A'
	}
	return p
}

fn smtp_state_node(s SmtpState) cx.Node {
	mut attrs := [
		smtp_attr('phase', s.phase),
		smtp_attr('ehlo-name', s.ehlo_name),
		smtp_attr_bool('esmtp', s.esmtp),
		smtp_attr('tls-version', s.tls_version),
		smtp_attr('tls-cipher', s.tls_cipher),
		smtp_attr('auth-id', s.auth_id),
		smtp_attr('auth-mech', s.auth_mech),
		smtp_attr_int('auth-stage', s.auth_stage),
		smtp_attr('peer-address', s.peer_address),
		smtp_attr('peer-port', s.peer_port),
		smtp_attr('now', s.now),
		smtp_attr_int('commands', s.commands),
		smtp_attr_int('errors', s.errors),
		smtp_attr_int('auth-attempts', s.auth_attempts),
		smtp_attr_int('null-commands', s.null_commands),
		smtp_attr_int('transactions', s.transactions),
		smtp_attr_bool('mail-set', s.mail_set),
		smtp_attr_int('message-bytes', s.msg_bytes),
		smtp_attr_int('header-bytes', s.header_bytes),
		smtp_attr_int('headers', s.headers),
		smtp_attr_bool('in-headers', s.in_headers),
		smtp_attr_int('bdat-remaining', s.bdat_remain),
		smtp_attr_bool('bdat-last', s.bdat_last),
	]
	mut items := [smtp_policy_node(s.policy), smtp_envelope_node(s)]
	items << smtp_el('buf', [], [smtp_bytes(s.buf)])
	items << smtp_el('partial', [], [smtp_bytes(s.body)])
	return smtp_el('state', attrs, items)
}

fn smtp_envelope_node(s SmtpState) cx.Node {
	mut items := []cx.Node{}
	if s.mail_set {
		mut kids := []cx.Node{cap: s.mail_params.len + 1}
		kids << cx.mk_string(s.mail_from)
		for p in s.mail_params {
			kids << smtp_param_node(p)
		}
		items << smtp_el('mail-from', [], kids)
	}
	for r in s.rcpts {
		mut kids := []cx.Node{cap: r.params.len + 1}
		kids << cx.mk_string(r.mailbox)
		for p in r.params {
			kids << smtp_param_node(p)
		}
		items << smtp_el('rcpt-to', [], kids)
	}
	return smtp_el('envelope', [], items)
}

fn smtp_state_child_bytes(el cx.Element, name string) []u8 {
	for it in el.items {
		if it.is_element() && it.element().name == name {
			ce := it.element()
			if ce.items.len > 0 && ce.items[0].is_scalar_node() {
				v := ce.items[0].scalar_value()
				if v.is_string() {
					return code.scalar_octets(ce.items[0], v)
				}
			}
		}
	}
	return []u8{}
}

fn smtp_read_state(n_in cx.Node) !SmtpState {
	n := smtp_unwrap(n_in)
	if !n.is_element() || n.element().name != 'state' {
		return error('${smtp_err_arg_invalid}|E_SMTP_ARG_INVALID: server-step expects the [state …] value server-init returned (smtp.md §3.5)')
	}
	el := *n.element()
	mut pol := smtp_default_policy()
	for it in el.items {
		if it.is_element() && it.element().name == 'policy' {
			pol = smtp_read_policy(it)!
		}
	}
	mut st := SmtpState{
		policy:        pol
		phase:         smtp_el_attr_str(el, 'phase')
		ehlo_name:     smtp_el_attr_str(el, 'ehlo-name')
		esmtp:         smtp_el_attr_str(el, 'esmtp') == 'true'
		tls_version:   smtp_el_attr_str(el, 'tls-version')
		tls_cipher:    smtp_el_attr_str(el, 'tls-cipher')
		auth_id:       smtp_el_attr_str(el, 'auth-id')
		auth_mech:     smtp_el_attr_str(el, 'auth-mech')
		auth_stage:    smtp_policy_int(el, 'auth-stage', 0)
		peer_address:  smtp_el_attr_str(el, 'peer-address')
		peer_port:     smtp_el_attr_str(el, 'peer-port')
		now:           smtp_el_attr_str(el, 'now')
		commands:      smtp_policy_int(el, 'commands', 0)
		errors:        smtp_policy_int(el, 'errors', 0)
		auth_attempts: smtp_policy_int(el, 'auth-attempts', 0)
		null_commands: smtp_policy_int(el, 'null-commands', 0)
		transactions:  smtp_policy_int(el, 'transactions', 0)
		buf:           smtp_state_child_bytes(el, 'buf')
		mail_set:      smtp_el_attr_str(el, 'mail-set') == 'true'
		msg_bytes:     smtp_policy_i64(el, 'message-bytes', 0)
		header_bytes:  smtp_policy_i64(el, 'header-bytes', 0)
		headers:       smtp_policy_int(el, 'headers', 0)
		in_headers:    smtp_el_attr_str(el, 'in-headers') == 'true'
		bdat_remain:   smtp_policy_i64(el, 'bdat-remaining', 0)
		bdat_last:     smtp_el_attr_str(el, 'bdat-last') == 'true'
		body:          smtp_state_child_bytes(el, 'partial')
	}
	for it in el.items {
		if it.is_element() && it.element().name == 'envelope' {
			for ch in it.element().items {
				if !ch.is_element() {
					continue
				}
				ce := *ch.element()
				mut mailbox := ''
				mut params := []SmtpParam{}
				for k in ce.items {
					if k.is_scalar_node() {
						mailbox = xpath_string_value(k)
					} else if k.is_element() && k.element().name == 'param' {
						pe := *k.element()
						mut has_value := false
						mut value := ''
						if sv := pe.attr_val('value') {
							has_value = true
							value = cx.scalar_value_str_public(sv)
						}
						params << SmtpParam{
							name:  smtp_el_attr_str(pe, 'name')
							value: value
							bare:  !has_value
						}
					}
				}
				if ce.name == 'mail-from' {
					st.mail_from = mailbox
					st.mail_params = params
				} else if ce.name == 'rcpt-to' {
					st.rcpts << SmtpRcpt{
						mailbox: mailbox
						params:  params
					}
				}
			}
		}
	}
	return st
}

// ── §3.5 server-init ────────────────────────────────────────────────────

fn smtp_server_init(policy cx.Node, opts cx.Node) cx.Node {
	pol := smtp_read_policy(policy) or { return err_node_of(err) }
	mut st := SmtpState{
		policy: pol
		phase:  'greeting'
	}
	st.now = smtp_opt_str(opts, 'now')
	if tls := smtp_opt_node(opts, 'tls') {
		if tls.is_element() {
			te := *tls.element()
			st.tls_version = smtp_el_attr_str(te, 'version')
			st.tls_cipher = smtp_el_attr_str(te, 'cipher')
		}
	}
	if peer := smtp_opt_node(opts, 'peer') {
		if peer.is_element() {
			pe := *peer.element()
			st.peer_address = smtp_el_attr_str(pe, 'address')
			st.peer_port = smtp_el_attr_str(pe, 'port')
		}
	}
	// `opts.upgraded` (RULED: 1421-a) — this session is the CONTINUATION of a
	// connection that just completed a STARTTLS handshake, not a new one.
	//
	// RFC 3207 §4.2 requires the server to discard every piece of knowledge it
	// obtained from the client before the handshake, which a fresh `server-init`
	// does by construction — that is why the driver resumes with one rather
	// than mutating the state it had. What it must NOT do is re-greet: the
	// client is waiting to send its second `EHLO`, not for a second banner, and
	// a second 220 would desynchronize the reply/command pairing for the rest of
	// the session. So the resumed session starts in the `ehlo` phase, the phase
	// the greeting would have moved it to.
	if smtp_opt_str(opts, 'upgraded') == 'true' {
		st.phase = 'ehlo'
	}
	return smtp_state_node(st)
}

// ── the reply value ─────────────────────────────────────────────────────

struct SmtpOut {
mut:
	code     int
	enhanced string
	lines    []string
	cxer     string
	verb     string // the command this reply answers, or '' for the greeting
	cause    string // the CXER code of a carried [cause], or ''
	cause_ms string
}

fn (o SmtpOut) node() cx.Node {
	return o.named('reply')
}

// named renders the reply under the role name its container gives it:
// `reply` inside a `[smtp-step …]` (§3.5) or a `[smtp-result …]` (§3.1),
// `smtp-reply` standing alone (§2.2). The SHAPE is one shape — code,
// enhanced, lines — and both names are the spec's own.
fn (o SmtpOut) named(name string) cx.Node {
	mut attrs := [smtp_attr_int('code', o.code)]
	if o.enhanced != '' {
		attrs << smtp_attr('enhanced', o.enhanced)
	}
	// The command this reply answers. RFC 2920 matches replies to commands
	// BY POSITION and this attribute changes none of that — it carries no
	// octets and crosses no wire. It exists so the DRIVER can substitute
	// the one reply §3.6 lets it substitute (a RCPT's 250, for
	// opts.rcpt-handler) without re-deriving which reply that was, which
	// would be a second reading of the command grammar in the driver.
	if o.verb != '' {
		attrs << smtp_attr('verb', o.verb)
	}
	if o.cxer != '' {
		attrs << smtp_attr('cxer', o.cxer)
	}
	mut items := []cx.Node{}
	for l in o.lines {
		// The enhanced code rides the LINE TEXT as well as the attribute,
		// because that is where it goes on the wire (RFC 3463 §2) and
		// because parse-reply on the other side keeps the text verbatim:
		// if it were only an attribute our own client would read a reply
		// our own server never sent.
		items << smtp_el('line', [], [cx.mk_string(l)])
	}
	if o.cause != '' {
		items << smtp_el('cause', [], [smtp_cause_err(o.cause, o.cause_ms)])
	}
	return smtp_el(name, attrs, items)
}

// smtp_cause_err builds an `[err …]` VALUE for embedding as a `[cause]`
// WITHOUT firing the §9.6 raise-stage observe: no err is being raised here
// — a refusal is being explained inside a reply the peer will receive as
// three digits. Announcing a raise for a value that never propagates would
// put a phantom on the error pipeline for every refused command.
fn smtp_cause_err(err_code string, msg string) cx.Node {
	return smtp_el('err', [smtp_attr('code', err_code), smtp_attr('message', msg)],
		[])
}

// smtp_reply_octets is THE reply serializer (§1: one codec, two drivers).
// RFC 5321 §4.2.1: every line of a group but the last carries `<code>-`
// and the last carries `<code> `.
fn smtp_reply_octets(o SmtpOut) []u8 {
	mut out := []u8{}
	if o.lines.len == 0 {
		out << '${o.code}\r\n'.bytes()
		return out
	}
	for i, l in o.lines {
		sep := if i == o.lines.len - 1 { ' ' } else { '-' }
		if l == '' {
			out << '${o.code}${sep}\r\n'.bytes()
		} else {
			out << '${o.code}${sep}${l}\r\n'.bytes()
		}
	}
	return out
}

fn smtp_reply(reply_code int, enhanced string, text string) SmtpOut {
	line := if enhanced == '' { text } else { '${enhanced} ${text}' }
	return SmtpOut{
		code:     reply_code
		enhanced: enhanced
		lines:    [line]
	}
}

fn smtp_refuse(reply_code int, enhanced string, text string, cxer string) SmtpOut {
	mut o := smtp_reply(reply_code, enhanced, text)
	o.cxer = cxer
	return o
}

// ── §3.5 server-step ────────────────────────────────────────────────────

struct SmtpStep {
mut:
	state     SmtpState
	replies   []SmtpOut
	action    string // continue | upgrade-tls | close
	delivery  cx.Node
	has_deliv bool
}

fn smtp_server_step(state_arg cx.Node, octets cx.Node) cx.Node {
	st := smtp_read_state(state_arg) or { return err_node_of(err) }
	feed := arg_bytes(octets) or {
		return mk_err(smtp_err_arg_invalid, 'E_SMTP_ARG_INVALID: server-step expects the received octets as bytes (smtp.md §3.5)')
	}
	mut step := SmtpStep{
		state:  st
		action: 'continue'
	}
	// §5.1's first state. ANY step in the `greeting` phase emits the
	// banner first and then processes whatever octets came with it, so a
	// driver that writes nothing until it has read something still gets a
	// greeting to write — and the banner is emitted exactly once, because
	// the phase moves.
	if step.state.phase == 'greeting' {
		step.replies << smtp_reply(220, '', '${smtp_server_name(step.state)} ESMTP ready')
		step.state.phase = 'ehlo'
	}
	if step.state.phase == 'closed' {
		// A closed session consumes nothing. The driver was told :close;
		// octets that arrive afterwards are the peer not having read the
		// answer yet, not a new session.
		step.action = 'close'
		return smtp_step_node(step)
	}
	step.state.buf << feed
	smtp_drive(mut step)
	return smtp_step_node(step)
}

fn smtp_server_name(s SmtpState) string {
	if s.policy.hostname != '' {
		return s.policy.hostname
	}
	return 'localhost'
}

fn smtp_step_node(step SmtpStep) cx.Node {
	mut items := [smtp_state_node(step.state)]
	mut octets := []u8{}
	for o in step.replies {
		items << o.node()
		octets << smtp_reply_octets(o)
	}
	if octets.len > 0 {
		items << smtp_el('emit', [], [smtp_bytes(octets)])
	}
	if step.has_deliv {
		items << step.delivery
	}
	return smtp_el('smtp-step', [smtp_attr_atom('action', step.action)], items)
}

// smtp_drive consumes as much of the buffer as forms complete units.
//
// The loop is what makes a PIPELINED batch answer one reply per command in
// command order (§4.3): the whole write arrives as one feed, every command
// in it is executed in turn, and every reply is appended in turn. A driver
// that read one line per socket read would produce the same answers; a
// server that coalesced or reordered would desynchronize every pipelining
// client on the internet, which is a response-confusion vulnerability and
// not a performance bug.
fn smtp_drive(mut step SmtpStep) {
	for {
		if step.state.phase == 'closed' {
			step.action = 'close'
			step.state.buf = []u8{}
			return
		}
		if step.state.phase == 'bdat' {
			if !smtp_consume_bdat(mut step) {
				return
			}
			continue
		}
		if step.state.phase == 'bdat-discard' {
			if i64(step.state.buf.len) < step.state.bdat_remain {
				step.state.bdat_remain -= i64(step.state.buf.len)
				step.state.buf = []u8{}
				return
			}
			step.state.buf = step.state.buf[int(step.state.bdat_remain)..].clone()
			step.state.bdat_remain = 0
			step.state.phase = 'mail'
			continue
		}
		ln := smtp_next_line(step.state.buf, 0)
		match ln.status {
			.incomplete {
				return
			}
			.bare_lf {
				smtp_fatal_line_ending(mut step, 'a bare LF')
				return
			}
			.bare_cr {
				smtp_fatal_line_ending(mut step, 'a bare CR')
				return
			}
			.ok {}
		}
		raw_len := ln.next
		step.state.buf = step.state.buf[ln.next..].clone()
		if step.state.phase == 'data' {
			if !smtp_data_line(mut step, ln.text, raw_len) {
				return
			}
			continue
		}
		if step.state.phase == 'data-discard' {
			// the rest of a refused transaction's data (smtp.md §5.2): read
			// through the terminator and dropped, never read as commands.
			if ln.text == '.' {
				step.state.phase = 'mail'
			}
			continue
		}
		if !smtp_command_line(mut step, ln.text, raw_len) {
			return
		}
	}
}

// smtp_fatal_line_ending is §5.3.1/§5.3.2: a bare LF or a bare CR, in a
// command or inside DATA, is CXER5703 and the session is CLOSED — not
// normalized. A sender whose messages contain bare LF is broken, and
// telling it so is the service; normalizing is precisely how the sender
// and the receiver come to disagree about where a message ends, which is
// the whole SMTP-smuggling class.
fn smtp_fatal_line_ending(mut step SmtpStep, what string) {
	step.replies << smtp_refuse(500, '5.5.2', '${what} is not a line terminator; every line ends CRLF (RFC 5321 §2.3.8)',
		smtp_err_line_ending)
	step.state.phase = 'closed'
	step.state.buf = []u8{}
	step.action = 'close'
}

// smtp_note_error counts a refusal against §5.2's `max-errors` wall and
// replaces the reply with a `421` when the wall is reached. A peer that has
// been told ten times is not being told an eleventh.
fn smtp_note_error(mut step SmtpStep, o SmtpOut) {
	step.state.errors++
	if step.state.errors > step.state.policy.max_errors {
		smtp_hard_limit(mut step, 'too many errors on this session (${step.state.policy.max_errors})')
		return
	}
	step.replies << o
}

// smtp_hard_limit is §5.2's and §5.5's shared answer: a TEMPORARY refusal
// and a close. Temporary because a count bound is a statement about this
// peer right now, and answering 5xx would tell a legitimate sender to give
// up permanently.
fn smtp_hard_limit(mut step SmtpStep, why string) {
	step.replies << smtp_refuse(421, '4.7.0', '${why}; closing connection', smtp_err_limit)
	step.state.phase = 'closed'
	step.state.buf = []u8{}
	step.action = 'close'
}

// ── the command line (§5.1, §5.2) ───────────────────────────────────────

fn smtp_command_line(mut step SmtpStep, text string, raw_len int) bool {
	p := step.state.policy
	if raw_len > p.max_command_bytes {
		smtp_note_error(mut step, smtp_refuse(500, '5.5.2', 'command line of ${raw_len} octets exceeds the ${p.max_command_bytes}-octet bound (RFC 5321 §4.5.3.1.4)',
			smtp_err_syntax))
		return step.state.phase != 'closed'
	}
	if raw_len > p.max_line_bytes {
		smtp_note_error(mut step, smtp_refuse(500, '5.5.2', 'line of ${raw_len} octets exceeds the ${p.max_line_bytes}-octet bound (RFC 5321 §4.5.3.1.6)',
			smtp_err_syntax))
		return step.state.phase != 'closed'
	}
	if text.trim_space() == '' {
		// §5.2's `max-null-commands`: a bare CRLF is a syntactically valid
		// empty command that costs a server a round trip and costs the
		// sender nothing, so it needs its OWN counter — folding it into
		// max-errors would let a flood hide behind a legitimate error
		// budget.
		step.state.null_commands++
		if step.state.null_commands > p.max_null_commands {
			smtp_hard_limit(mut step, 'too many empty command lines (${p.max_null_commands})')
			return false
		}
		step.replies << smtp_refuse(500, '5.5.2', 'empty command line', smtp_err_syntax)
		return true
	}
	// An AUTH continuation line is not a command: it is the base64 the
	// `334` asked for, and reading it as a command would let `QUIT` in the
	// middle of an exchange mean two different things.
	if step.state.auth_stage > 0 {
		smtp_auth_continue(mut step, text)
		return step.state.phase != 'closed'
	}
	step.state.commands++
	if step.state.commands > p.max_commands {
		smtp_hard_limit(mut step, 'too many commands on this session (${p.max_commands})')
		return false
	}
	mut verb := text
	mut arg := ''
	if sp := text.index(' ') {
		verb = text[..sp]
		arg = text[sp + 1..].trim_left(' ')
	}
	uv := verb.to_upper()
	// §5.1 — "every command is refused 503 5.5.1 outside its state, and the
	// ordering is checked BEFORE the argument is parsed. That ordering
	// matters: a MAIL FROM with a malformed address before EHLO is a STATE
	// error, not a syntax error, and a server that parses first tells an
	// unauthenticated peer which of its addresses parse."
	if !smtp_verb_allowed(step.state, uv) {
		smtp_note_error(mut step, smtp_refuse(503, '5.5.1', 'bad sequence of commands', smtp_err_sequence))
		return step.state.phase != 'closed'
	}
	before := step.replies.len
	match uv {
		'EHLO', 'HELO' { smtp_do_helo(mut step, uv == 'EHLO', arg) }
		'STARTTLS' { smtp_do_starttls(mut step, arg) }
		'AUTH' { smtp_do_auth(mut step, arg) }
		'MAIL' { smtp_do_mail(mut step, arg) }
		'RCPT' { smtp_do_rcpt(mut step, arg) }
		'DATA' { smtp_do_data(mut step, arg) }
		'BDAT' { smtp_do_bdat(mut step, arg) }
		'RSET' { smtp_do_rset(mut step) }
		'NOOP' { step.replies << smtp_reply(250, '2.0.0', 'OK') }
		'QUIT' { smtp_do_quit(mut step) }
		'VRFY' {
			// §1.2 — answered, never disclosed. RFC 5321 §3.5.3's
			// "cannot VRFY but will accept and attempt delivery" is the
			// reply that is honest without being an enumeration oracle,
			// and the queried address is NOT echoed: echoing it back is
			// half of what an attacker wanted.
			step.replies << smtp_reply(252, '2.5.2', 'cannot VRFY user, but will accept message and attempt delivery')
		}
		'EXPN' {
			smtp_note_error(mut step, smtp_refuse(502, '5.5.1', 'EXPN is not supported',
				smtp_err_syntax))
		}
		else {
			smtp_note_error(mut step, smtp_refuse(500, '5.5.2', 'command not recognized',
				smtp_err_syntax))
		}
	}
	for i in before .. step.replies.len {
		step.replies[i].verb = uv
	}
	return step.state.phase != 'closed'
}

// smtp_verb_allowed is §5.1's ordering rule:
//   greeting → ehlo ⇄ (starttls → ehlo) → (auth → ehlo-or-mail)
//            → mail → rcpt+ → data → [body] → mail | quit
// NOOP and QUIT are legal in every state; RSET returns to `ehlo` from
// anywhere but `data`.
fn smtp_verb_allowed(s SmtpState, verb string) bool {
	if verb in ['NOOP', 'QUIT', 'RSET'] {
		return true
	}
	return match verb {
		'EHLO', 'HELO' { s.phase in ['ehlo', 'mail', 'rcpt'] }
		'STARTTLS' { s.phase == 'mail' && !s.tls_active() }
		'AUTH' { s.phase == 'mail' && s.auth_id == '' }
		'MAIL' { s.phase == 'mail' }
		'RCPT' { s.phase == 'rcpt' }
		'DATA' { s.phase == 'rcpt' && s.rcpts.len > 0 }
		'BDAT' { s.phase == 'rcpt' && s.rcpts.len > 0 }
		'VRFY', 'EXPN' { true }
		else { true } // an unknown verb is a SYNTAX fault, not a state one
	}
}

fn smtp_do_helo(mut step SmtpStep, esmtp bool, arg string) {
	name := arg.trim_space()
	if name == '' {
		smtp_note_error(mut step, smtp_refuse(501, '5.5.4', '${if esmtp { "EHLO" } else { "HELO" }} requires a domain (RFC 5321 §4.1.1.1)',
			smtp_err_syntax))
		return
	}
	if smtp_has_bare_crlf(name) || smtp_has_nul(name) {
		smtp_note_error(mut step, smtp_refuse(501, '5.5.4', 'the EHLO name carries a CR, an LF or a NUL',
			smtp_err_syntax))
		return
	}
	step.state.ehlo_name = name
	step.state.esmtp = esmtp
	// A re-EHLO resets the transaction (RFC 5321 §4.1.1.1).
	smtp_reset_transaction(mut step.state)
	step.state.phase = 'mail'
	if !esmtp {
		step.replies << smtp_reply(250, '', smtp_server_name(step.state))
		return
	}
	step.replies << SmtpOut{
		code:  250
		lines: smtp_ehlo_lines(step.state)
	}
}

// smtp_ehlo_lines is §4.1's advertisement, and the ORDER is fixed so the
// group is byte-stable for the corpus and for #1417's diff.
//
// Two rows are conditional and both are security properties, not features:
// STARTTLS is offered only while the connection is unprotected AND the
// policy is not `:none` (§6.2 — "never advertise" under `:none`, because a
// server that advertises an upgrade it will not perform makes a
// `:required` client fail at the handshake instead of at the
// advertisement, which is the harder failure to read); and AUTH is offered
// ONLY on a protected connection (§1.2 — a server that advertises AUTH in
// cleartext has invited every client that trusts advertisements to send a
// password before the upgrade).
fn smtp_ehlo_lines(s SmtpState) []string {
	p := s.policy
	mut lines := [smtp_server_name(s)]
	if p.pipelining {
		lines << 'PIPELINING'
	}
	lines << 'SIZE ${p.max_message_bytes}'
	if p.eightbitmime {
		lines << '8BITMIME'
	}
	if p.smtputf8 {
		lines << 'SMTPUTF8'
	}
	if p.chunking {
		lines << 'CHUNKING'
	}
	if p.dsn {
		lines << 'DSN'
	}
	if p.enhanced {
		lines << 'ENHANCEDSTATUSCODES'
	}
	if !s.tls_active() && p.tls != 'none' {
		lines << 'STARTTLS'
	}
	// RULED: 1085-c-3 — AUTH is advertised only on a protected connection
	// AND only when the policy declares at least one credential. A policy
	// declaring none authenticates NOBODY, so advertising AUTH would invite
	// every client to send a password into a `535`. That is the safe
	// default: a server whose credential list is empty because the operator
	// has not configured one must not look like a server that can accept
	// mail as authenticated.
	if s.tls_active() && s.policy.credentials.len > 0 {
		lines << 'AUTH ' + smtp_auth_mechs.join(' ')
	}
	return lines
}

fn smtp_reset_transaction(mut s SmtpState) {
	s.mail_set = false
	s.mail_from = ''
	s.mail_params = []SmtpParam{}
	s.mail_size = 0
	s.rcpts = []SmtpRcpt{}
	s.body = []u8{}
	s.msg_bytes = 0
	s.header_bytes = 0
	s.headers = 0
	s.in_headers = false
	s.bdat_remain = 0
	s.bdat_last = false
}

fn smtp_do_rset(mut step SmtpStep) {
	if step.state.phase == 'data' {
		smtp_note_error(mut step, smtp_refuse(503, '5.5.1', 'bad sequence of commands',
			smtp_err_sequence))
		return
	}
	smtp_reset_transaction(mut step.state)
	if step.state.phase != 'ehlo' {
		step.state.phase = 'mail'
	}
	step.replies << smtp_reply(250, '2.0.0', 'OK')
}

fn smtp_do_quit(mut step SmtpStep) {
	step.replies << smtp_reply(221, '2.0.0', '${smtp_server_name(step.state)} closing connection')
	step.state.phase = 'closed'
	step.state.buf = []u8{}
	step.action = 'close'
}

// ── STARTTLS (§4.3, §6.2, CVE-2011-0411) ────────────────────────────────

fn smtp_do_starttls(mut step SmtpStep, arg string) {
	if arg.trim_space() != '' {
		smtp_note_error(mut step, smtp_refuse(501, '5.5.4', 'STARTTLS takes no argument (RFC 3207 §4)',
			smtp_err_syntax))
		return
	}
	if step.state.policy.tls == 'none' {
		smtp_note_error(mut step, smtp_refuse(454, '4.7.0', 'TLS not available', smtp_err_tls_required))
		return
	}
	// §4.3 — "the server discards any buffered input at STARTTLS … buffered
	// plaintext that arrives before an upgrade is not carried across it —
	// it is discarded and, if non-empty, the session is refused CXER5706."
	//
	// This is the CVE-2011-0411 class. Octets sent after STARTTLS and
	// before the 220 are plaintext an attacker injected into the stream;
	// carried across the upgrade they execute INSIDE the encrypted session
	// with the authenticated client's authority. Discarding alone is not
	// enough — a client that legitimately pipelined across the
	// synchronization point is a broken client and is told so, because
	// "silently dropped some of your commands" is the failure nobody
	// notices.
	leftover := step.state.buf.len
	step.replies << smtp_reply(220, '', 'Ready to start TLS')
	if leftover > 0 {
		step.state.buf = []u8{}
		step.replies << smtp_refuse(554, '5.7.0', '${leftover} octet(s) of plaintext arrived after STARTTLS and before the handshake; discarded and session refused (RFC 3207 §4, CVE-2011-0411)',
			smtp_err_tls_required)
		step.state.phase = 'closed'
		step.action = 'close'
		return
	}
	// The pre-upgrade capability list was attacker-controlled, so it is
	// discarded with everything else: §3.1 step 4's SECOND EHLO is not a
	// politeness, it is the only list that can be trusted.
	step.state.ehlo_name = ''
	step.state.esmtp = false
	smtp_reset_transaction(mut step.state)
	step.state.phase = 'ehlo'
	step.action = 'upgrade-tls'
}

// ── AUTH (§1.2, §3.3, §5.2) ─────────────────────────────────────────────

fn smtp_do_auth(mut step SmtpStep, arg string) {
	// §1.2 / §6.2 point 3 — AUTH never crosses an unprotected connection,
	// under EVERY tls= setting. `opts.allow-cleartext-auth` does not exist:
	// turning off the TLS requirement does not turn on cleartext passwords.
	if !step.state.tls_active() {
		smtp_note_error(mut step, smtp_refuse(530, '5.7.0', 'must issue a STARTTLS command first; AUTH never crosses an unprotected connection under any tls= setting (smtp.md §1.2)',
			smtp_err_tls_required))
		return
	}
	step.state.auth_attempts++
	if step.state.auth_attempts > step.state.policy.max_auth_attempts {
		smtp_hard_limit(mut step, 'too many authentication attempts (${step.state.policy.max_auth_attempts})')
		return
	}
	words := arg.split(' ').filter(it != '')
	if words.len == 0 {
		smtp_note_error(mut step, smtp_refuse(501, '5.5.4', 'AUTH requires a mechanism (RFC 4954 §4)',
			smtp_err_syntax))
		return
	}
	mech := words[0].to_upper()
	// §1.2's permanently refused set. The refusal itself is the REGISTRY's
	// — sasl.md §5's CXER5901, read from sasl's own table rather than
	// re-decided here — so it is decided once for both transports (§3.3).
	reason := sasl_refusal_reason(mech)
	if reason != '' {
		mut o := smtp_refuse(504, '5.5.4', 'unrecognized authentication type', smtp_err_auth_unavailable)
		o.cause = 'cx-err:CXER5901'
		o.cause_ms = 'E_SASL_MECHANISM_UNAVAILABLE: ${mech} is permanently refused (sasl.md §5) — ${reason}'
		smtp_note_error(mut step, o)
		return
	}
	if mech !in smtp_auth_mechs {
		mut o := smtp_refuse(504, '5.5.4', 'unrecognized authentication type', smtp_err_auth_unavailable)
		o.cause = 'cx-err:CXER5901'
		o.cause_ms = 'E_SASL_MECHANISM_UNAVAILABLE: ${mech} is not one of the four v1 mechanisms (PLAIN, LOGIN, OAUTHBEARER, XOAUTH2 — sasl.md §1)'
		smtp_note_error(mut step, o)
		return
	}
	step.state.auth_mech = mech
	if words.len > 1 {
		smtp_auth_verify(mut step, words[1])
		return
	}
	if mech == 'LOGIN' {
		step.state.auth_stage = 1
		step.replies << SmtpOut{
			code:  334
			lines: [base64.encode('Username:'.bytes())]
		}
		return
	}
	step.state.auth_stage = 2
	step.replies << SmtpOut{
		code:  334
		lines: ['']
	}
}

fn smtp_auth_continue(mut step SmtpStep, text string) {
	stage := step.state.auth_stage
	if step.state.auth_mech == 'LOGIN' && stage == 1 {
		decoded := base64.decode(text)
		step.state.auth_id = decoded.bytestr()
		step.state.auth_stage = 3
		step.replies << SmtpOut{
			code:  334
			lines: [base64.encode('Password:'.bytes())]
		}
		return
	}
	if step.state.auth_mech == 'LOGIN' && stage == 3 {
		user := step.state.auth_id
		step.state.auth_id = ''
		step.state.auth_stage = 0
		smtp_auth_decide(mut step, user, base64.decode(text).bytestr())
		return
	}
	step.state.auth_stage = 0
	smtp_auth_verify(mut step, text)
}

fn smtp_auth_verify(mut step SmtpStep, b64 string) {
	step.state.auth_stage = 0
	raw := base64.decode(b64)
	match step.state.auth_mech {
		'PLAIN' {
			// RFC 4616 §2: `[authzid] NUL authcid NUL passwd`.
			parts := raw.bytestr().split('\0')
			if parts.len != 3 {
				smtp_auth_decide(mut step, '', '')
				return
			}
			smtp_auth_decide(mut step, parts[1], parts[2])
		}
		'OAUTHBEARER', 'XOAUTH2' {
			// The token is the `auth=Bearer <token>` kvpair's value in both
			// framings (RFC 7628 §3.1; XOAUTH2's own). The gs2 header and
			// the %x01 separators are sasl's business, and this is the one
			// field a SERVER needs out of them.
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
			smtp_auth_decide(mut step, user, token)
		}
		else {
			smtp_auth_decide(mut step, '', '')
		}
	}
}

// smtp_auth_decide is the fail-closed verdict. A policy that declares NO
// credential authenticates NOBODY, so a deployment that forgot to
// configure one cannot accidentally accept every password — the opposite
// failure to the one a default-accept would produce.
fn smtp_auth_decide(mut step SmtpStep, user string, secret string) {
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
		step.state.auth_mech = ''
		smtp_note_error(mut step, smtp_refuse(535, '5.7.8', 'authentication credentials invalid',
			smtp_err_auth_failed))
		return
	}
	step.state.auth_id = user
	step.replies << smtp_reply(235, '2.7.0', 'authentication successful')
}

// ── MAIL / RCPT (§5.2, §5.4, §6.2) ──────────────────────────────────────

fn smtp_do_mail(mut step SmtpStep, arg string) {
	p := step.state.policy
	// §6.2's table, server column: under `:required`, MAIL FROM before
	// STARTTLS is 530 5.7.0 / CXER5706. This is the server-side half of
	// the stripping defense — an attacker who deleted `250-STARTTLS` from
	// our advertisement still cannot get mail past us in cleartext.
	if p.tls == 'required' && !step.state.tls_active() {
		smtp_note_error(mut step, smtp_refuse(530, '5.7.0', 'must issue a STARTTLS command first',
			smtp_err_tls_required))
		return
	}
	// §5.5's rate window, checked against opts.now — the state machine
	// never reads a clock (§4).
	if p.rate_max > 0 && step.state.transactions >= p.rate_max {
		smtp_hard_limit(mut step, 'too many transactions in ${p.rate_window} (${p.rate_max})')
		return
	}
	path := smtp_parse_path(arg, 'FROM:', true, p.max_path_bytes) or {
		smtp_note_error(mut step, smtp_path_refusal(err))
		return
	}
	if !p.smtputf8 && !smtp_is_ascii(path.mailbox) {
		smtp_note_error(mut step, smtp_refuse(550, '5.6.7', 'non-ASCII addresses are not accepted here; SMTPUTF8 (RFC 6531) is not advertised',
			smtp_err_utf8_unsupported))
		return
	}
	mut size_claim := i64(0)
	for prm in path.params {
		if !smtp_esmtp_keyword_ok(prm.name) {
			smtp_note_error(mut step, smtp_refuse(501, '5.5.4', 'malformed ESMTP parameter (RFC 5321 §4.1.2 esmtp-keyword)',
				smtp_err_syntax))
			return
		}
		if prm.name.to_upper() !in smtp_mail_params_known {
			smtp_note_error(mut step, smtp_refuse(555, '5.5.4', '${prm.name} is not a MAIL parameter this server implements (RFC 5321 §4.1.1.11)',
				smtp_err_syntax))
			return
		}
		if prm.name.to_upper() == 'SIZE' {
			// §9.1's integer-overflow row. RFC 1870 §6's
			// `size-value = 1*20DIGIT` — DIGIT, so `-1` and `0x10` are not
			// sizes, and twenty nines is above 2^64. A parser that wrapped
			// would compare a NEGATIVE size against the bound and accept.
			v := smtp_parse_decimal(prm.value) or {
				smtp_note_error(mut step, smtp_refuse(501, '5.5.4', 'SIZE= is not a decimal octet count in range (RFC 1870 §6: size-value = 1*20DIGIT)',
					smtp_err_syntax))
				return
			}
			size_claim = v
		}
	}
	// §5.2 — "enforced TWICE: at MAIL FROM:<…> SIZE=n (refused before a
	// byte of body is read, which is the whole value of the extension) and
	// again by counting, because SIZE= is a CLAIM by the sender and a claim
	// is not a bound."
	if size_claim > p.max_message_bytes {
		smtp_note_error(mut step, smtp_refuse(552, '5.3.4', 'message size ${size_claim} exceeds the fixed maximum of ${p.max_message_bytes} (RFC 1870)',
			smtp_err_size_exceeded))
		return
	}
	smtp_reset_transaction(mut step.state)
	step.state.mail_set = true
	step.state.mail_from = path.mailbox
	step.state.mail_params = path.params
	step.state.mail_size = size_claim
	step.state.transactions++
	step.state.phase = 'rcpt'
	step.replies << smtp_reply(250, '2.1.0', 'OK')
}

fn smtp_do_rcpt(mut step SmtpStep, arg string) {
	p := step.state.policy
	if step.state.rcpts.len >= p.max_rcpt {
		// §5.2 — 452 4.5.3 and CXER5713, a TEMPORARY refusal: the sender
		// may legitimately split the message and retry, and a 5xx would
		// tell it to give up. CXER5713 and not CXER5711 because §8 splits
		// "this message is too big" from "this peer is doing too much",
		// and only the second is a reputation signal.
		smtp_note_error(mut step, smtp_refuse(452, '4.5.3', 'too many recipients (${p.max_rcpt}; RFC 5321 §4.5.3.1.8)',
			smtp_err_limit))
		return
	}
	path := smtp_parse_path(arg, 'TO:', false, p.max_path_bytes) or {
		smtp_note_error(mut step, smtp_path_refusal(err))
		return
	}
	if !p.smtputf8 && !smtp_is_ascii(path.mailbox) {
		smtp_note_error(mut step, smtp_refuse(550, '5.6.7', 'non-ASCII addresses are not accepted here; SMTPUTF8 (RFC 6531) is not advertised',
			smtp_err_utf8_unsupported))
		return
	}
	for prm in path.params {
		if !smtp_esmtp_keyword_ok(prm.name) {
			smtp_note_error(mut step, smtp_refuse(501, '5.5.4', 'malformed ESMTP parameter (RFC 5321 §4.1.2 esmtp-keyword)',
				smtp_err_syntax))
			return
		}
		if prm.name.to_upper() !in smtp_rcpt_params_known {
			smtp_note_error(mut step, smtp_refuse(555, '5.5.4', '${prm.name} is not a RCPT parameter this server implements (RFC 5321 §4.1.1.11)',
				smtp_err_syntax))
			return
		}
	}
	step.state.rcpts << SmtpRcpt{
		mailbox: path.mailbox
		params:  path.params
	}
	step.replies << smtp_reply(250, '2.1.5', 'OK')
}

// smtp_path_refusal maps a path reader's `<code>|<message>` carrier onto
// the wire reply §5.2 names for it. A path fault is `501 5.1.3` and not
// `500 5.5.2`, because §5.2 gives every bound its own row and an operator
// must be able to tell a long command from a long address.
fn smtp_path_refusal(e IError) SmtpOut {
	msg := e.msg()
	mut body := msg
	if idx := msg.index('|') {
		body = msg[idx + 1..]
	}
	return smtp_refuse(501, '5.1.3', body, smtp_err_syntax)
}

fn smtp_is_ascii(s string) bool {
	for i in 0 .. s.len {
		if s[i] > 0x7f {
			return false
		}
	}
	return true
}

// smtp_esmtp_keyword_ok is RFC 5321 §4.1.2:
//   esmtp-keyword = (ALPHA / DIGIT) *(ALPHA / DIGIT / "-")
// It is what stops `RCPT TO:<c@d>>` from storing a parameter named `>`:
// the trailing bracket of an injection attempt is not a keyword, and
// accepting it would leave attacker-chosen text on the envelope.
fn smtp_esmtp_keyword_ok(name string) bool {
	if name.len == 0 {
		return false
	}
	c0 := name[0]
	if !((c0 >= `A` && c0 <= `Z`) || (c0 >= `a` && c0 <= `z`) || (c0 >= `0` && c0 <= `9`)) {
		return false
	}
	for i in 1 .. name.len {
		c := name[i]
		if !((c >= `A` && c <= `Z`) || (c >= `a` && c <= `z`) || (c >= `0` && c <= `9`)
			|| c == `-`) {
			return false
		}
	}
	return true
}

// smtp_parse_decimal reads a bounded non-negative decimal. Every rejection
// here is a size-bomb defense: an unbounded integer read into a chunk
// length is an allocation primitive (§4.4), and a wrapped one compares
// negative against every bound.
fn smtp_parse_decimal(s string) ?i64 {
	if s.len == 0 || s.len > 20 {
		return none
	}
	mut v := i64(0)
	for i in 0 .. s.len {
		c := s[i]
		if c < `0` || c > `9` {
			return none
		}
		d := i64(c - `0`)
		if v > (i64(9223372036854775807) - d) / 10 {
			return none
		}
		v = v * 10 + d
	}
	return v
}

// ── DATA (§5.3) ─────────────────────────────────────────────────────────

fn smtp_do_data(mut step SmtpStep, arg string) {
	if arg.trim_space() != '' {
		smtp_note_error(mut step, smtp_refuse(501, '5.5.4', 'DATA takes no argument (RFC 5321 §4.1.1.4)',
			smtp_err_syntax))
		return
	}
	step.state.phase = 'data'
	step.state.in_headers = true
	step.state.body = []u8{}
	step.state.msg_bytes = 0
	step.state.header_bytes = 0
	step.state.headers = 0
	// RFC 3463 §2 defines enhanced codes for 2xx/4xx/5xx only, so the 354
	// intermediate carries none.
	step.replies << SmtpOut{
		code:  354
		lines: ['Start mail input; end with <CRLF>.<CRLF>']
	}
}

// smtp_data_line folds ONE received DATA line into the transaction.
//
// The order of the three things it does is the §5.3 contract:
//   1. the counters of §5.2 measure the octets AS RECEIVED, before
//      dot-unstuffing, so a body that expands under unstuffing cannot slip
//      a bound;
//   2. `CRLF.CRLF` — a line that is exactly `.` — is the terminator and
//      ONLY that, so a lone `.` is never an empty line;
//   3. a line beginning with `.` is unstuffed by removing exactly one.
fn smtp_data_line(mut step SmtpStep, text string, raw_len int) bool {
	p := step.state.policy
	if raw_len > p.max_line_bytes {
		smtp_note_error(mut step, smtp_refuse(500, '5.5.2', 'text line of ${raw_len} octets exceeds the ${p.max_line_bytes}-octet bound (RFC 5321 §4.5.3.1.6)',
			smtp_err_syntax))
		smtp_discard_data(mut step)
		return step.state.phase != 'closed'
	}
	if text == '.' {
		smtp_finish_message(mut step)
		return step.state.phase != 'closed'
	}
	step.state.msg_bytes += raw_len
	if step.state.msg_bytes > p.max_message_bytes {
		smtp_note_error(mut step, smtp_refuse(552, '5.3.4', 'message exceeds the fixed maximum of ${p.max_message_bytes} octets; the SIZE= a sender declares is a claim, and a claim is not a bound (smtp.md §5.2)',
			smtp_err_size_exceeded))
		smtp_discard_data(mut step)
		return step.state.phase != 'closed'
	}
	if step.state.in_headers {
		if text == '' {
			step.state.in_headers = false
		} else {
			step.state.headers++
			step.state.header_bytes += raw_len
			if step.state.headers > p.max_headers {
				smtp_note_error(mut step, smtp_refuse(552, '5.3.4', 'more than ${p.max_headers} header lines',
					smtp_err_size_exceeded))
				smtp_discard_data(mut step)
				return step.state.phase != 'closed'
			}
			if step.state.header_bytes > p.max_header_bytes {
				smtp_note_error(mut step, smtp_refuse(552, '5.3.4', 'the header block exceeds ${p.max_header_bytes} octets; a header block that large is an attack (smtp.md §5.2)',
					smtp_err_size_exceeded))
				smtp_discard_data(mut step)
				return step.state.phase != 'closed'
			}
		}
	}
	mut line := text
	if line.starts_with('.') {
		line = line[1..]
	}
	step.state.body << line.bytes()
	step.state.body << '\r\n'.bytes()
	return true
}

// smtp_discard_data ends a DATA transaction a bound refused (smtp.md §5.2):
// the one refusal is the transaction's answer, and the sender, which is
// still streaming the message, is read through its `CRLF.CRLF` terminator
// without a further reply — the rest of the message is not a run of
// commands (RFC 5321 §4.1.1.4: the reply to the data comes once).
fn smtp_discard_data(mut step SmtpStep) {
	smtp_reset_transaction(mut step.state)
	if step.state.phase != 'closed' {
		step.state.phase = 'data-discard'
	}
}

fn smtp_abort_transaction(mut step SmtpStep) {
	smtp_reset_transaction(mut step.state)
	if step.state.phase != 'closed' {
		step.state.phase = 'mail'
	}
}

// ── BDAT (§4.4, RFC 3030) ───────────────────────────────────────────────
// The server accepts BDAT and the client never sends it (R-SMTP-3 (a)).
// Receive it because real senders send it — Exchange PREFERS it when it is
// offered — and a server that did not accept it would fail an
// Exchange-fronted sender to our MX.

fn smtp_do_bdat(mut step SmtpStep, arg string) {
	if !step.state.policy.chunking {
		smtp_note_error(mut step, smtp_refuse(500, '5.5.2', 'command not recognized; CHUNKING is not advertised',
			smtp_err_syntax))
		return
	}
	words := arg.split(' ').filter(it != '')
	if words.len == 0 || words.len > 2 {
		smtp_note_error(mut step, smtp_refuse(501, '5.5.4', 'BDAT takes a chunk size and an optional LAST (RFC 3030 §2)',
			smtp_err_syntax))
		return
	}
	n := smtp_parse_decimal(words[0]) or {
		smtp_note_error(mut step, smtp_refuse(501, '5.5.4', 'the BDAT chunk size is not a decimal octet count (RFC 3030 §2: chunk-size = 1*DIGIT); an unbounded chunk length is an allocation primitive',
			smtp_err_syntax))
		return
	}
	mut last := false
	if words.len == 2 {
		if words[1].to_upper() != 'LAST' {
			smtp_note_error(mut step, smtp_refuse(501, '5.5.4', 'the only BDAT modifier is LAST (RFC 3030 §2)',
				smtp_err_syntax))
			return
		}
		last = true
	}
	if step.state.msg_bytes + n > step.state.policy.max_message_bytes {
		smtp_note_error(mut step, smtp_refuse(552, '5.3.4', 'message exceeds the fixed maximum of ${step.state.policy.max_message_bytes} octets',
			smtp_err_size_exceeded))
		smtp_abort_transaction(mut step)
		// the refused chunk's n octets still follow on the stream (RFC 3030
		// §2): they are read and dropped, never parsed as commands.
		if step.state.phase != 'closed' {
			step.state.bdat_remain = n
			step.state.phase = 'bdat-discard'
		}
		return
	}
	step.state.bdat_remain = n
	step.state.bdat_last = last
	step.state.phase = 'bdat'
}

// smtp_consume_bdat takes the declared octet count VERBATIM — RFC 3030 §3
// carries a byte count, so there is no dot transparency and no line rule
// on this path, and a leading `.` is just a `.`. Returns false when the
// chunk is not yet complete.
fn smtp_consume_bdat(mut step SmtpStep) bool {
	want := step.state.bdat_remain
	if i64(step.state.buf.len) < want {
		step.state.body << step.state.buf
		step.state.msg_bytes += i64(step.state.buf.len)
		step.state.bdat_remain -= i64(step.state.buf.len)
		step.state.buf = []u8{}
		return false
	}
	take := int(want)
	step.state.body << step.state.buf[..take]
	step.state.msg_bytes += want
	step.state.buf = step.state.buf[take..].clone()
	step.state.bdat_remain = 0
	if step.state.bdat_last {
		smtp_finish_message(mut step)
		return step.state.phase != 'closed'
	}
	step.state.phase = 'rcpt'
	step.replies << smtp_reply(250, '2.0.0', '${take} octets received')
	return true
}

// ── the completed delivery (§5.6, §6.4) ─────────────────────────────────

fn smtp_finish_message(mut step SmtpStep) {
	mut items := []cx.Node{}
	if step.state.peer_address != '' || step.state.peer_port != '' {
		items << smtp_el('peer', [
			smtp_attr('address', step.state.peer_address),
			smtp_attr('port', step.state.peer_port),
		], [])
	}
	if step.state.tls_active() {
		items << smtp_el('tls', [
			smtp_attr('version', step.state.tls_version),
			smtp_attr('cipher', step.state.tls_cipher),
		], [])
	}
	if step.state.auth_id != '' {
		items << smtp_el('auth', [
			smtp_attr('identity', step.state.auth_id),
			smtp_attr('mechanism', step.state.auth_mech),
		], [])
	}
	items << smtp_envelope_node(step.state)
	// §5.6 / §6.4 — the server core PREPENDS exactly one `Received:` header
	// and nothing else, so the octets the handler receives differ from the
	// octets the sender wrote by exactly that one line (§9.2's
	// byte-equality invariant, and the whole DKIM story of #1415: a
	// transport that reordered a header, refolded whitespace, re-encoded a
	// body or synthesized a `Message-ID` would invalidate a signature, and
	// a transport that invalidates signatures makes deliverability
	// unfixable).
	//
	// The same line ALSO rides its own `[received]` child. That is not a
	// second copy of a decision — it is the one line this module wrote,
	// named, so §5.6's shape can be graded without slicing a body and so a
	// handler can read the hop it was given without re-parsing the message
	// it is about to hand to `email:parse`.
	recv := smtp_received_header(step.state)
	items << smtp_el('received', [], [cx.mk_string(recv)])
	mut delivered := recv.bytes()
	delivered << step.state.body
	// RULED: 1085-d — the delivery carries BOTH shapes, and they are not a
	// "raw plus parsed" pair of two message models: they are ONE message
	// (`email`'s, §2.3) plus the octets it arrived as (§6.4).
	//
	// The parse happens HERE, once, in the state machine, rather than in
	// `serve` or in every handler: §2.3 promises the handler `email:parse`'s
	// element, and a handler that had to parse for itself would be a second
	// place where "what this message says" is decided — the disagreement
	// §2.1 exists to prevent. The corpus reaches the same child through
	// `server-step` with no socket, which is what makes the promise gradable
	// offline.
	//
	// The octets stay because the parsed element cannot stand in for them:
	// §6.4's byte-equality invariant is stated over octets, and a relay
	// (#1414) or a DKIM verifier (#1415) must forward EXACTLY what arrived —
	// re-emitting a signed message from the parse breaks its signature.
	//
	// A message whose header block is not RFC 5322 parseable carries NO
	// `[message]` child rather than a synthesized or an `[err]` one: the
	// octets are still exact, the handler can still refuse, and inventing a
	// message shape for input `email:parse` rejected would be the one
	// "helpful" transformation §6.4 forbids.
	if parsed := email_stdlib_builtin('email-parse', [cx.mk_string(delivered.bytestr())]) {
		if parsed.is_element() && parsed.element().name == 'message' {
			items << parsed
		}
	}
	items << smtp_el('body', [], [smtp_bytes(delivered)])
	step.delivery = smtp_el('delivery', [], items)
	step.has_deliv = true
	// The DEFAULT answer. `serve` replaces it with the handler's verdict
	// (§3.6); the corpus, which has no handler, pins what the protocol
	// requires when there is none.
	step.replies << smtp_reply(250, '2.0.0', 'OK')
	smtp_reset_transaction(mut step.state)
	step.state.phase = 'mail'
}

// smtp_received_header is §5.6: exactly ONE `Received:` per RFC 5321 §4.4,
// and NOTHING else. No other header is added, removed or rewritten (§6.4)
// — that is what keeps a DKIM signature valid, and a transport that
// invalidates signatures makes deliverability unfixable.
//
// Every value that came from the peer reached here through §5.4's
// validation, so none of them can carry a CR or an LF: a `Received:`
// header is the classic injection sink and the check belongs where the
// value is ACCEPTED, not where it is written.
//
// `for <…>` appears only when there is exactly one recipient. That is a
// privacy property, not a formatting one — RFC 5321 §4.4 notes that
// listing every recipient discloses the Bcc list to all of them.
fn smtp_received_header(s SmtpState) string {
	mut from := 'from ${s.ehlo_name}'
	if s.peer_address != '' {
		from += ' ([${s.peer_address}])'
	}
	mut by := 'by ${smtp_server_name(s)} with ${s.proto()}'
	if s.tls_active() {
		by += ' (${s.tls_version}:${s.tls_cipher})'
	}
	mut parts := [from, by]
	if s.auth_id != '' {
		parts << '(authenticated as ${s.auth_id})'
	}
	if s.rcpts.len == 1 {
		mut tail := 'for <${s.rcpts[0].mailbox}>'
		if s.now != '' {
			tail += '; ${s.now}'
		}
		parts << tail
	} else if s.now != '' {
		parts[parts.len - 1] = parts[parts.len - 1] + ';'
		parts << s.now
	}
	return 'Received: ' + parts.join('\r\n\t') + '\r\n'
}


// smtp_state_rcpt_count and smtp_state_append_rcpt exist for ONE caller:
// `serve`'s `opts.rcpt-handler` (R-SMTP-2 (a)). §3.6 says that handler is
// called "once per `RCPT TO`" with the **envelope-so-far** — and under
// PIPELINING (§4.3) a single fold answers MAIL + every RCPT + DATA at
// once, so the post-fold state already holds EVERY recipient of the group.
// Handing that state to the handler asks it about the last recipient while
// answering the first, which silently attaches the wrong verdict to the
// wrong address: the exact confusion §4.3 says position-matching exists to
// prevent, on the server side.
//
// So the driver replays the group one recipient at a time: it asks about
// the recipients accepted so far PLUS the k-th candidate, and keeps only
// the ones the handler accepted. Both halves live here rather than in the
// driver because the state's shape is defined here — a driver reaching
// into an envelope would be a second place that knows what an envelope
// is.
pub fn smtp_state_rcpt_count(state cx.Node) int {
	st := smtp_read_state(state) or { return 0 }
	return st.rcpts.len
}

// smtp_state_select_rcpts returns `state` with its envelope reduced to the
// recipients at `indices`, in the order given. An index outside the
// envelope is ignored — a driver that miscounted must not invent a
// recipient. EVERYTHING ELSE about the state is preserved, which is the
// point: the driver is correcting one list after a fold, not rewinding the
// fold, and a state that lost its phase would put the session back before
// the `DATA` it has already answered `354` to.
pub fn smtp_state_select_rcpts(state cx.Node, indices []int) cx.Node {
	mut st := smtp_read_state(state) or { return state }
	src := st.rcpts.clone()
	mut sel := []SmtpRcpt{}
	for i in indices {
		if i >= 0 && i < src.len {
			sel << src[i]
		}
	}
	st.rcpts = sel.clone()
	return smtp_state_node(st)
}

// smtp_envelope_of_state exposes the envelope-so-far, which is the first
// argument opts.rcpt-handler takes.
pub fn smtp_envelope_of_state(state cx.Node) cx.Node {
	st := smtp_read_state(state) or {
		return smtp_el('envelope', [], [])
	}
	return smtp_envelope_node(st)
}
