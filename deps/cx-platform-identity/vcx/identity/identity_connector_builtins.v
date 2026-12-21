@[has_globals]
module identity

import code {
	mk_err,
}
import cx
import sync

// identity_connector_builtins.v — the credential half of what was
// `cx-platform/connector`'s native code, moved DOWN into identity as named
// builtins so the kit above is pure CX (RULED: RS-6; #1589's
// cx-platform-connector row, #1591 item 9).
//
// WHAT MOVED AND WHY THIS MODULE. RS-6 names four things: the secret handle,
// the token store, the spend ledger and the cap guard. A module lives with its
// highest verb, and the highest verb of every builtin in this file is a
// CREDENTIAL verb — it mints, caches, partitions or resolves material that
// proves who is asking:
//
//   • the CREDENTIAL BINDING (`session-binding-open` / `-close` / `-doc` /
//     `-client`) is the live `(deployment, binding, tenant)` row the token cache and the
//     deployment's own credential rows hang on. It is not the kit's decision
//     table and it is not a store: it is a per-tenant identity a process holds
//     open, which is identity's noun. The token cache below has no other home,
//     and splitting the container from what it contains would put a lock and a
//     lifetime across two modules for no gain.
//   • the TOKEN STORE (`session-token-get` / `-put` / `-mint-count`) is RS-6's
//     second thing verbatim. A bearer token is credential material with a
//     lifetime, minted against a gateway for one tenant; two tenants of one
//     binding never share one, which is the isolation any record of "who
//     asked" rests on.
//   • the SECRET HANDLE, RS-6's first thing, is no longer here: its resolution
//     is cx-platform/secrets' ONE seam since SEC-1 (an authz check, an audit
//     record, the value consumed at the effect point), and the builtin that
//     read CX_CONNECTOR_SECRET_<SLUG> with no `env` capability was retired with
//     its last consumer (cx-private#1678).
//
// The spend ledger and the capability guard are NOT here: their highest verb
// is admission, not identity, and they are in `store_connector_builtins.v`.
//
// WHAT THIS FILE DOES NOT DECIDE. Freshness, the mint bound, the budget
// arithmetic, every refusal and every classification stay in the CX half
// (`stdlib/connector.cx`). Only the STORING is native: process-scoped state
// with a lifetime longer than one evaluation, which CX has no expression for.

// id_err_binding is the arity refusal these builtins answer when a caller
// passes too few arguments. It keeps CXER6320 verbatim: no CX caller can reach
// it (the kit always passes full arity), and re-coding it to an identity code
// would move a registered code for a path nothing takes.
const id_err_binding = 'cx-err:CXER6320'

// IdCredentialBinding — one live `(binding, tenant)` credential binding.
struct IdCredentialBinding {
mut:
	id       int
	name     string
	tenant   string
	// deployment: the deployment the binding was opened for — the third part of
	// the key (connector.md §6.2: `open` is idempotent per (deployment, feature,
	// tenant); keyed by (feature, tenant) alone, a second deployment's open
	// answered the first's session, bindings and fabric — connector#6).
	deployment string
	open     bool
	source   cx.Node // the declared source stack, validated by the caller
	bindings cx.Node // this deployment's own credential rows for it
	doc      cx.Node // the document it was opened over
	client   cx.Node // the one client, dialed lazily by whoever owns the dial
	tokens   map[string]cx.Node
	mints    map[string][]string
}

// IdCredentialRegistry — the process's open bindings. One struct behind one
// voidptr, the `audit` binding's own shape (RULED: 1422-a), because a global
// map needs a home a cast can reach.
struct IdCredentialRegistry {
mut:
	bindings map[int]&IdCredentialBinding
	next_id  int
}

__global (
	g_id_credential_reg voidptr
)

const g_id_credential_lock = &sync.Mutex(sync.new_mutex())

fn id_credential_reg() &IdCredentialRegistry {
	if g_id_credential_reg == unsafe { nil } {
		r := &IdCredentialRegistry{}
		g_id_credential_reg = voidptr(r)
	}
	return unsafe { &IdCredentialRegistry(g_id_credential_reg) }
}

fn id_attr(name string, value string) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(value)
	}
}

fn id_attr_int(name string, value i64) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(value)
	}
}

fn id_arg_str(n cx.Node) string {
	if n.is_string() {
		return n.string_value()
	}
	if n.is_int() {
		return n.int_value().str()
	}
	if n.is_element() {
		el := n.element()
		if el.items.len == 1 {
			return id_arg_str(el.items[0])
		}
	}
	return ''
}

fn id_arg_int(n cx.Node) int {
	if n.is_int() {
		return int(n.int_value())
	}
	return id_arg_str(n).int()
}

fn id_empty() cx.Node {
	return cx.mk_element(cx.Element{ name: 'empty' })
}

// id_empty_answer is the one `[empty]` the token store's reads answer for an
// absent token: a value, never changed, so a read allocates none for it
// (https://github.com/cx-home/cx-core-code/issues/443: `session-token-get`
// built a new element every call).
const id_empty_answer = id_empty()

// ── the credential binding registry ───────────────────────────────────────

// identity_binding_open answers the live binding for `(deployment, name, tenant)`,
// the deployment the optional seventh argument (the empty name when absent), creating
// it on the first call and answering the SAME one afterwards. That idempotence
// is what makes a three-line apply correct rather than wasteful: a second open
// answers the same live binding with the same token cache and the same client.
// Every refusal that precedes it — an unbound credential, a value written into
// a declaration, an invalid gateway, a raised bound — is the caller's and has
// already been taken, so a binding that exists is one whose declaration and
// deployment rows both validated.
fn identity_binding_open(args []cx.Node) cx.Node {
	if args.len < 5 {
		return mk_err(id_err_binding,
			'E_CONNECTOR_BINDING: open expects (binding, tenant, source, rows, document)')
	}
	name := id_arg_str(args[0])
	tenant := id_arg_str(args[1])
	deployment := if args.len > 6 { id_arg_str(args[6]) } else { '' }
	mut l := unsafe { g_id_credential_lock }
	l.@lock()
	mut reg := id_credential_reg()
	for _, existing in reg.bindings {
		if existing.open && existing.name == name && existing.tenant == tenant
			&& existing.deployment == deployment {
			id := existing.id
			l.unlock()
			return identity_binding_value(id, name, tenant)
		}
	}
	reg.next_id++
	id := reg.next_id
	h := &IdCredentialBinding{
		id:       id
		name:     name
		tenant:   tenant
		deployment: deployment
		open:     true
		source:   args[2]
		bindings: args[3]
		doc:      args[4]
		client:   id_empty()
	}
	reg.bindings[id] = h
	l.unlock()
	return identity_binding_value(id, name, tenant)
}

// identity_binding_value is the handle element the caller carries. It holds the
// id, the name, the tenant and the deployment's own credential rows — never a
// credential VALUE, which is resolved at the effect point and exists for the
// duration of one request (I-5). The element name is the kit's `[connector …]`
// and stays that way: it is the caller's value, not this module's, and the
// corpus that grades the kit reads it.
fn identity_binding_value(id int, name string, tenant string) cx.Node {
	mut items := []cx.Node{}
	mut l := unsafe { g_id_credential_lock }
	l.@lock()
	reg := id_credential_reg()
	if h := reg.bindings[id] {
		items << h.bindings
	}
	l.unlock()
	return cx.mk_element(cx.Element{
		name:  'connector'
		attrs: [
			id_attr_int('id', i64(id)),
			id_attr('feature', name),
			id_attr('tenant', tenant),
		]
		items: items
	})
}

fn identity_binding_lookup(id int) ?&IdCredentialBinding {
	reg := id_credential_reg()
	if h := reg.bindings[id] {
		if h.open {
			return h
		}
	}
	return none
}

// identity_binding_find is identity_binding_lookup for the token store's hot
// reads: an absent or closed binding is nil, with nothing allocated
// (https://github.com/cx-home/cx-core-code/issues/443). The map is read without
// an `or` block: V builds an error object for a missing key to hand to the block,
// 24 B a call. Read this way a missing key is the pointer's zero, nil. The caller
// holds the lock.
@[inline]
fn identity_binding_find(id int) &IdCredentialBinding {
	reg := id_credential_reg()
	h := unsafe { reg.bindings[id] }
	if h == unsafe { nil } || !h.open {
		return unsafe { nil }
	}
	return h
}

// identity_binding_close releases the binding, its token cache and its client.
// Idempotent: closing a closed binding is `null`, never an error — the `io`/
// `net` posture.
fn identity_binding_close(args []cx.Node) cx.Node {
	if args.len < 1 {
		return cx.mk_null()
	}
	id := id_arg_int(args[0])
	mut l := unsafe { g_id_credential_lock }
	l.@lock()
	mut reg := id_credential_reg()
	if mut h := reg.bindings[id] {
		h.open = false
		h.tokens.clear()
		h.mints.clear()
		h.client = id_empty()
	}
	l.unlock()
	return cx.mk_null()
}

// identity_binding_doc answers the document this binding was opened over, which
// is how a caller resolves a verb and its gateway without re-reading the
// deployment. An id no open ever minted is ABSENCE, not an error.
fn identity_binding_doc(args []cx.Node) cx.Node {
	if args.len < 1 {
		return id_empty()
	}
	mut l := unsafe { g_id_credential_lock }
	l.@lock()
	defer { l.unlock() }
	h := identity_binding_lookup(id_arg_int(args[0])) or { return id_empty() }
	return h.doc
}

// identity_binding_client answers the binding's ONE client, built on first use.
// The client is the caller's own value: this module builds no client of its own.
fn identity_binding_client(args []cx.Node) cx.Node {
	if args.len < 1 {
		return id_empty()
	}
	mut l := unsafe { g_id_credential_lock }
	l.@lock()
	defer { l.unlock() }
	mut h := identity_binding_lookup(id_arg_int(args[0])) or { return id_empty() }
	if args.len > 1 && h.client.is_element() && h.client.element().name == 'empty' {
		h.client = args[1]
	}
	return h.client
}

// ── the token store ───────────────────────────────────────────────────────

fn id_token_key(gateway string, tenant string) string {
	return '${gateway}\x1f${tenant}'
}

fn identity_token_get(args []cx.Node) cx.Node {
	if args.len < 2 {
		return id_empty()
	}
	id := id_arg_int(args[0])
	mut l := unsafe { g_id_credential_lock }
	l.@lock()
	h := identity_binding_find(id)
	if h == unsafe { nil } {
		l.unlock()
		return id_empty_answer
	}
	key := id_token_key(id_arg_str(args[1]), h.tenant)
	t := h.tokens[key] or {
		l.unlock()
		return id_empty_answer
	}
	l.unlock()
	return t
}

fn identity_token_put(args []cx.Node) cx.Node {
	if args.len < 3 {
		return cx.mk_null()
	}
	mut l := unsafe { g_id_credential_lock }
	l.@lock()
	defer { l.unlock() }
	mut h := identity_binding_lookup(id_arg_int(args[0])) or { return cx.mk_null() }
	h.tokens[id_token_key(id_arg_str(args[1]), h.tenant)] = args[2]
	return cx.mk_null()
}

// identity_token_mint_count answers how many token mints this
// `(gateway, tenant)` has taken in the last minute, INCLUDING the one being
// asked for — the bound that stops a token endpoint outage from becoming a mint
// storm. The caller owns the bound; this answers the count.
fn identity_token_mint_count(args []cx.Node) cx.Node {
	if args.len < 3 {
		return cx.mk_int(0)
	}
	mut l := unsafe { g_id_credential_lock }
	l.@lock()
	defer { l.unlock() }
	mut h := identity_binding_lookup(id_arg_int(args[0])) or { return cx.mk_int(0) }
	key := id_token_key(id_arg_str(args[1]), h.tenant)
	at := id_arg_str(args[2])
	mut mints := h.mints[key] or { []string{} }
	// The window is compared on the RFC 3339 minute prefix, which is exact for
	// a per-minute bound and needs no clock of its own: this module reads no
	// clock, the instant is always an argument.
	minute := if at.len >= 16 { at[..16] } else { at }
	mut n := 1
	for m in mints {
		if m.len >= 16 && m[..16] == minute {
			n++
		}
	}
	mints << at
	if mints.len > 64 {
		mints = mints[mints.len - 64..].clone()
	}
	h.mints[key] = mints
	return cx.mk_int(n)
}

// ── dispatch ──────────────────────────────────────────────────────────────

fn identity_credential_ring2_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'session-binding-open' {
			return identity_binding_open(args)
		}
		'session-binding-close' {
			return identity_binding_close(args)
		}
		'session-binding-doc' {
			return identity_binding_doc(args)
		}
		'session-binding-client' {
			return identity_binding_client(args)
		}
		'session-token-get' {
			return identity_token_get(args)
		}
		'session-token-put' {
			return identity_token_put(args)
		}
		'session-token-mint-count' {
			return identity_token_mint_count(args)
		}
		else {
			return none
		}
	}

	return none
}
