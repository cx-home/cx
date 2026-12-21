@[has_globals]
module identity

import store
import code {
	arg_bytes,
	crypto_claim,
	crypto_ct_equal,
	crypto_jwt_leeway_secs,
	crypto_jwt_verify,
	crypto_random_octets,
	decode_datetime,
	did_key_bytes,
	http_attr,
	http_header_impl,
	is_err_value,
	mk_err,
	oidc_claims,
	oidc_complete,
	saml_assertion_verb,
	saml_claims_verb,
	saml_validate_verb,
	saml_verify_verb,
	vc_child_text,
	vc_do_verify,
	vc_find_child,
	xsp_auth_child
xsp_auth_child_text,
}
import xsp {
	xsp_auth_stdlib_builtin,
}

import cx
import encoding.base64
import crypto.sha256
import crypto.ed25519

// stdlib_session.v — native primitives backing the `cx-platform/session`
// module (spec/02-inprogress/xap/stdlib_session.md). The thin (principal,
// tenant) web-session layer: it COMPOSES the already-shipped
// `cx-stdlib/crypto` JWT/JWKS verify (stdlib_crypto.v) for token
// verification and `cx-platform/http` (stdlib_http.v) for the request/header/
// cookie transport — session adds NO crypto and NO transport of its own
// (§0/§2.2/§2.8).
//
// ── CAPABILITY POSTURE (§5) ─────────────────────────────────────────
//   session is itself CAPABILITY-FREE: the only network reach is the JWKS
//   fetch INSIDE crypto, gated by crypto's `net` (and only when `jwks` is a
//   URL — a literal in-memory key-set needs no socket). session therefore
//   adds NO new capability and NO cap_guard of its own; it mirrors http's
//   pure-by-default posture at the purity checker (no effect_alignment
//   entry). When a `jwks` URL is supplied and `net` is ungranted the
//   denial surfaces as the core CXER0271 from crypto's fetch, propagated
//   verbatim — never remapped.
//
// ── FAIL-CLOSED (§2.2/§4.1) ─────────────────────────────────────────
//   attach runs verify → map → bind → mirror-attach all-or-nothing: any
//   verification ambiguity REJECTS (a fault, §2.6) and NEVER establishes a
//   half-session. A token that fails [$crypto:jwt-verify] → CXER4801
//   carrying the verbatim crypto fault as a child. No-tenant → CXER4802,
//   no-principal → CXER4803, non-TLS → CXER4806, no-token → CXER4807.
//
// ── ERROR BAND (§8) — session owns CXER4800–CXER4849 ────────────────
//   4801 token-reject / 4802 no-tenant / 4803 no-principal / 4804
//   invalid-or-detached-session-op / 4805 rebind-refused / 4806
//   insecure-transport / 4807 no-token / 4808 csrf-missing / 4809
//   csrf-mismatch / 4810 cookie-insecure-context / 4811 cookie-unsafe-flags
//   / 4812 anonymous-refused (attach-guest under a policy with no floor,
//   GA-1) / 4813 attach-underspecified (attach-saml handed a `cfg.saml`
//   that leaves a required check unrunnable — §2.2, RULED: 1397-a).
//   Cancellation is the core CXER0260; capability denial the core
//   CXER0271 (both inherited, not session codes).

// ── error codes (§8) ─────────────────────────────────────────────────
const session_err_token_rejected = 'cx-err:CXER4801' // E_SESSION_TOKEN_REJECTED
const session_err_tenant_unresolved = 'cx-err:CXER4802' // E_SESSION_TENANT_UNRESOLVED
const session_err_principal_unresolved = 'cx-err:CXER4803' // E_SESSION_PRINCIPAL_UNRESOLVED
const session_err_invalid = 'cx-err:CXER4804' // E_SESSION_INVALID
const session_err_rebind_refused = 'cx-err:CXER4805' // E_SESSION_REBIND_REFUSED
const session_err_insecure_transport = 'cx-err:CXER4806' // E_SESSION_INSECURE_TRANSPORT
const session_err_no_token = 'cx-err:CXER4807' // E_SESSION_NO_TOKEN
const session_err_csrf_missing = 'cx-err:CXER4808' // E_SESSION_CSRF_MISSING
const session_err_csrf_mismatch = 'cx-err:CXER4809' // E_SESSION_CSRF_MISMATCH
const session_err_cookie_insecure = 'cx-err:CXER4810' // E_SESSION_COOKIE_INSECURE_CONTEXT
const session_err_cookie_unsafe = 'cx-err:CXER4811' // E_SESSION_COOKIE_UNSAFE_FLAGS
const session_err_anonymous_refused = 'cx-err:CXER4812' // E_SESSION_ANONYMOUS_REFUSED (GA-1, §4.7)
const session_err_attach_underspecified = 'cx-err:CXER4813' // E_SESSION_ATTACH_UNDERSPECIFIED (§2.2, RULED: 1397-a)
const session_err_replay = 'cx-err:CXER4814' // E_SESSION_REPLAY (§3.2, RULED: 1405-a)
const session_err_link_refused = 'cx-err:CXER4815' // E_SESSION_LINK_REFUSED (§2.12, RULED: 1394-b)
const session_err_replay_optout = 'cx-err:CXER4816' // E_SESSION_REPLAY_OPTOUT_REFUSED (§3.2, RULED: 1405-a)

// ── server-held session state (§2.1, §9) ─────────────────────────────
//
// The session registry is the process-global tenant-rooted store (§9): a
// map keyed by the opaque session id, holding the (principal, tenant)
// binding, the mirrored-attach client set, the verified claim-set, the
// per-session CSRF synchronizer token (§2.9), and the attach transport
// (`via`) markers. Held behind a nil-default voidptr global lazily
// allocated on first use — the proven stdlib_store.v form (a value
// initializer carrying map fields is not const-evaluable).
@[heap]
struct SessionClient {
mut:
	id          string
	channel     string // http / cx / …
	via         string // bearer / cookie (§2.1) — keys the CSRF exemption (N-SESSION-7)
	attached_at string
	last_seen   string
}

@[heap]
struct SessionRecord {
mut:
	id           string // opaque, high-entropy (§2.8 / N-SESSION-5); the cookie value + store key
	state        string // attached / detached / expired (§2.1)
	principal_id string
	tenant_id    string
	// Session name — the optional label an independent session carries (#24 /
	// xap_identity_model §4.9 `new [name=…]`). Empty for the default (mirror)
	// session. Unique per (principal, tenant); the by_name index enforces it.
	name string
	// Guest marker (GA-1 / #857): true for a session established by
	// attach-guest at the deployment's anonymous floor (xap_identity_model
	// §4.7) — proofless, per-visitor independent (never mirrored by subject),
	// and the one binding a later PROVEN attach may retire via the
	// remint-on-privilege-transition seam (session_rebind_guard).
	guest bool
	established  string // RFC-3339 established-at marker
	// Lifetime anchors (§2.13, RULED: 1394-b). `created_secs` is the attach
	// instant the ABSOLUTE lifetime counts from; `seen_secs` is the last
	// request instant the IDLE lifetime counts from. Both are Unix seconds,
	// 0 when the deployment pinned no clock — in which case that half of the
	// earliest-of rule has no input and is not applied.
	created_secs i64
	seen_secs    i64
	// The retirement record (§2.14): a session the concurrency bound retired
	// keeps its DOCUMENT with state="retired" and these two fields, so the
	// operator view has a record of what happened rather than a hole where a
	// session used to be. `reap` deletes it once its window lapses.
	retired_reason string
	retired_at     i64
	exp_secs     i64    // verified token `exp` (0 = no exp claim)
	now_secs     i64    // attach-time reference clock (Unix secs)
	leeway_secs  i64    // clock-skew tolerance in force at attach (§3.1; #1398)
	claims       cx.Node // the verified [claims …] value (§3.4 `claims`)
	csrf_token   string  // synchronizer CSRF secret (§2.9); '' until a cookie client attaches
	clients      []SessionClient
}

// ── the session store (§9, RULED: 1395-a) ────────────────────────────
//
// The registry is NOT five in-process maps any more: it is a
// `cx-platform/store` DOCUMENT TABLE named by the attach cfg's `store` key —
// a store URL string, or an open `[store]` handle (the 1271-b1 url-OR-handle
// widening; one meaning, "where sessions live"). Absent → `mem://`, which IS
// the pre-#1395 behaviour: per-process, reset at the start of every program,
// capability-free (store.md §15). A `file://` or `cx-store://` store survives
// a restart and is shared by replicas, so a cookie minted by one worker
// resolves at the other — the #1395 consequence closed.
//
// Layout (every key tenant-prefixed; the tenant stays a STRUCTURAL partition):
//   session/<tenant>/<id>              → the [session-record …] document
//   sid/<id>                           → the tenant locator for a bare id
//   subject/<tenant>/<principal>       → the subject's DEFAULT session (§2.7)
//   name/<tenant>/<principal>/<name>   → a named independent session (§4.9)
//   client/<client-id>                 → the owning session
//   token/<sha256-hex>                 → the session a bearer token established
//   pending/<state>                    → the pre-login [auth-request] (1394-a)
//
// The store's alias plane is CONTENT-ADDRESSED (store.md §6.2 — `set-alias`
// rejects a value that is not an existing doc hash), so every index alias
// points at a tiny IMMUTABLE `[session-ref tenant=… id=…]` doc, exactly the
// journal's meta-alias form; only `session/<tenant>/<id>` is repointed on a
// mutation, at the record's fresh hash.
const session_default_store_url = 'mem://'

@[heap]
struct SessionStoreCache {
mut:
	// store URL → the open store handle id. Opened ONCE per distinct URL per
	// process: two `store:open "mem://"` calls are two independent stores, so
	// without this cache an attach and the `of` that follows it would not see
	// each other. A caller-supplied [store] handle is used as-is and never
	// cached (its lifetime is the caller's).
	handles map[string]int
}

__global (
	g_session_reg voidptr
)

// session_reset_state drops the process-global store-handle cache. Called
// from matcher.v::new_env at the start of each evaluated program so the
// DEFAULT (`mem://`) session table never leaks across independent programs —
// the same per-program reset prof uses, and the reason every pre-#1395
// fixture stays green. A `file://`/`cx-store://` table is durable BY DESIGN
// and is unaffected: the cache entry goes, the bytes stay.
pub fn session_reset_state() {
	if g_session_reg == unsafe { nil } {
		return
	}
	mut c := unsafe { &SessionStoreCache(g_session_reg) }
	// CLOSE what this layer opened. The cache is the only reference to these
	// handles (a caller-supplied [store] is never cached, and its lifetime is
	// the caller's), so dropping the map alone would strand an open file
	// handle per program on a `file://` session store — invisible in a
	// one-shot `cx FILE`, an fd leak in a long-lived worker evaluating many
	// programs. The pre-#1395 registry had nothing to close; this one does.
	for _, id in c.handles {
		store.store_stdlib_builtin('store-close', [session_store_handle_of(id)]) or { cx.mk_null() }
	}
	c.handles = map[string]int{}
}

// session_store_handle_of rebuilds the opaque [store] handle value for an id.
fn session_store_handle_of(id int) cx.Node {
	ms := store.store_lookup(id) or {
		return cx.mk_element(cx.Element{
			name:  'store'
			attrs: [session_str_attr('handle', id.str())]
		})
	}
	return store.store_handle_element(id, ms)
}

fn session_store_cache() &SessionStoreCache {
	if g_session_reg == unsafe { nil } {
		c := &SessionStoreCache{
			handles: map[string]int{}
		}
		g_session_reg = voidptr(c)
	}
	return unsafe { &SessionStoreCache(g_session_reg) }
}

// SessionStore is the thin typed face over one open store handle. Every
// registry operation below is a document read/write through it.
struct SessionStore {
	sid int
}

// session_store_of resolves cfg.store → an open store. The second result is
// the [err] to propagate when the store could not be opened — a capability
// denial (the core CXER0271 from store's own effect point, §5) or a bad URL
// (CXER1100) surfaces VERBATIM, never remapped into a session code and never
// swallowed into "no session".
fn session_store_of(cfg map[string]cx.Node) (SessionStore, ?cx.Node) {
	if n := session_opt_node(cfg, 'store') {
		// (handle form) — 1271-b1: an already-open [store] handle is used
		// as-is; no internal open, no cache entry.
		if n.is_element() {
			if id := store.store_handle_of(n) {
				return SessionStore{
					sid: id
				}, none
			}
		}
		if s := session_node_str(n) {
			if s != '' {
				return session_store_open(s)
			}
		}
	}
	return session_store_open(session_default_store_url)
}

// session_store_fault answers the [err] to propagate when `cfg.store` cannot
// be OPENED AT ALL — a capability denial (the core CXER0271 from store's own
// effect point) or a bad URL (CXER1100). §3.1 is unqualified about this: such
// a denial surfaces VERBATIM and is NEVER swallowed into "no session". The
// read verbs need it stated separately from the write verbs, because their
// natural failure answer IS absence: a deployment that forgot --allow-read on
// a `file://` session store would otherwise see every request resolve to "no
// session" — every user silently logged out, with no diagnostic anywhere —
// which is the same fail-quiet shape #1395 was filed about. A store that
// OPENS and simply does not hold the key stays the absence channel (§2.5);
// only the open failure is a fault.
fn session_store_fault(cfg map[string]cx.Node) ?cx.Node {
	_, sterr := session_store_of(cfg)
	if e := sterr {
		return e
	}
	return none
}

fn session_store_open(url string) (SessionStore, ?cx.Node) {
	mut c := session_store_cache()
	if id := c.handles[url] {
		return SessionStore{
			sid: id
		}, none
	}
	res := store.store_stdlib_builtin('store-open', [session_str(url)]) or {
		return SessionStore{}, mk_err(session_err_invalid,
			'E_SESSION_INVALID: could not open the session store at ${url}')
	}
	if is_err_value(res) {
		return SessionStore{}, res
	}
	id := store.store_handle_of(res) or {
		return SessionStore{}, mk_err(session_err_invalid,
			'E_SESSION_INVALID: session store ${url} returned no handle')
	}
	c.handles[url] = id
	return SessionStore{
		sid: id
	}, none
}

fn (s SessionStore) handle() cx.Node {
	return session_store_handle_of(s.sid)
}

// ── raw doc / alias plumbing (the journal's proven shape) ────────────
fn (s SessionStore) put_doc(doc cx.Node) (string, ?cx.Node) {
	r := store.store_stdlib_builtin('store-put-doc', [s.handle(), doc]) or { return '', none }
	if r.is_string() {
		return r.string_value(), none
	}
	if is_err_value(r) {
		return '', r
	}
	return '', none
}

fn (s SessionStore) get_doc(hash string) ?cx.Node {
	r := store.store_stdlib_builtin('store-get-doc', [s.handle(), session_str(hash)]) or { return none }
	if is_err_value(r) {
		return none
	}
	if r.is_element() && r.element().name == '__cx_seq__' {
		return none // absence
	}
	return r
}

fn (s SessionStore) set_alias(name string, hash string) ?cx.Node {
	r := store.store_stdlib_builtin('store-set-alias', [s.handle(),
		session_str(name), session_str(hash)]) or { return none }
	if is_err_value(r) {
		return r
	}
	return none
}

fn (s SessionStore) get_alias(name string) ?string {
	r := store.store_stdlib_builtin('store-get-alias', [s.handle(),
		session_str(name)]) or { return none }
	if r.is_string() {
		v := r.string_value()
		if v == '' {
			return none
		}
		return v
	}
	return none
}

fn (s SessionStore) delete_alias(name string) {
	store.store_stdlib_builtin('store-delete-alias', [s.handle(), session_str(name)]) or { return }
}

// alias_names lists every alias in the table (store.md §6.2 `list-aliases`),
// the enumeration `list` and `reap` walk.
fn (s SessionStore) alias_names() []string {
	mut out := []string{}
	r := store.store_stdlib_builtin('store-list-aliases', [s.handle()]) or { return out }
	if !r.is_element() {
		return out
	}
	for it in r.element().items {
		if it.is_element() && it.element().name == 'alias' {
			n := it.element().attr('name')
			if n != '' {
				out << n
			}
		}
	}
	return out
}

// ── the index plane: an alias → a tiny immutable [session-ref] doc ───
fn session_ref_doc(tenant string, id string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'session-ref'
		attrs: [
			session_str_attr('tenant', tenant),
			session_str_attr('id', id),
		]
	})
}

fn (s SessionStore) set_ref(alias string, tenant string, id string) ?cx.Node {
	h, pe := s.put_doc(session_ref_doc(tenant, id))
	if h == '' {
		if e := pe {
			return e
		}
		return mk_err(session_err_invalid,
			'E_SESSION_INVALID: could not persist the index entry ${alias}')
	}
	if e := s.set_alias(alias, h) {
		return e
	}
	return none
}

// SessionRef is what an index alias resolves to: the tenant-qualified
// address of one session document.
struct SessionRef {
	tenant string
	id     string
}

// get_ref answers the (tenant, id) an index alias points at.
fn (s SessionStore) get_ref(alias string) ?SessionRef {
	h := s.get_alias(alias)?
	doc := s.get_doc(h)?
	if !doc.is_element() || doc.element().name != 'session-ref' {
		return none
	}
	el := doc.element()
	return SessionRef{
		tenant: el.attr('tenant')
		id:     el.attr('id')
	}
}

// ── key builders ─────────────────────────────────────────────────────
fn session_doc_key(tenant string, id string) string {
	return 'session/${tenant}/${id}'
}

fn session_sid_key(id string) string {
	return 'sid/${id}'
}

fn session_subject_alias(tenant string, principal string) string {
	return 'subject/${tenant}/${principal}'
}

fn session_name_alias(tenant string, principal string, name string) string {
	return 'name/${tenant}/${principal}/${name}'
}

fn session_client_alias(client_id string) string {
	return 'client/${client_id}'
}

fn session_token_alias(fp string) string {
	return 'token/${fp}'
}

fn session_pending_alias(state string) string {
	return 'pending/${state}'
}

// ── §2.12 the identity-link table (RULED: 1394-b) ────────────────────
//
// ONE principal across an OIDC (iss, sub), a SAML persistent NameID and a
// SCIM externalId. Two key spaces, both tenant-partitioned exactly as the
// session keys are: the forward index answers `linked-principal`, the
// reverse one enforces "at most one link of each kind per principal".
fn session_link_alias(tenant string, kind string, value string) string {
	return 'link/${tenant}/${kind}/${value}'
}

fn session_principal_link_alias(tenant string, principal string, kind string) string {
	return 'plink/${tenant}/${principal}/${kind}'
}

// ── §3.2 the replay table (RULED: 1405-a) ────────────────────────────
//
// One table, in session's own store seam, for every credential identifier
// that travels as `jti`: the SAML assertion @ID, the OIDC ID token's `jti`
// and the back-channel logout token's. `reap` drops the rows past `exp`.
fn session_replay_alias(jti string) string {
	return 'replay/${jti}'
}

// ── record ⇄ document ────────────────────────────────────────────────
//
// The document IS the record (§9): binding, clients, established, exp/now/
// leeway seconds, the verified claim-set, and the CSRF synchronizer secret.
// §4.7: it carries the CSRF secret and the bearer token's sha256 FINGERPRINT
// (as an index key, never on the record) — never a bearer token, never an ID
// token. A durable store holding it SHOULD be an encrypted one (store.md §9);
// `mem://` has no at-rest bytes.
fn session_record_doc(rec &SessionRecord) cx.Node {
	mut attrs := [
		session_str_attr('id', rec.id),
		session_str_attr('state', rec.state),
		session_str_attr('principal', rec.principal_id),
		session_str_attr('tenant', rec.tenant_id),
		session_str_attr('name', rec.name),
		session_str_attr('guest', rec.guest.str()),
		session_str_attr('established', rec.established),
		session_str_attr('exp', rec.exp_secs.str()),
		session_str_attr('now', rec.now_secs.str()),
		session_str_attr('leeway', rec.leeway_secs.str()),
		session_str_attr('csrf', rec.csrf_token),
		session_str_attr('created', rec.created_secs.str()),
		session_str_attr('seen', rec.seen_secs.str()),
		session_str_attr('retired-reason', rec.retired_reason),
		session_str_attr('retired-at', rec.retired_at.str()),
	]
	mut client_items := []cx.Node{}
	for c in rec.clients {
		client_items << cx.mk_element(cx.Element{
			name:  'client'
			attrs: [
				session_str_attr('id', c.id),
				session_str_attr('channel', c.channel),
				session_str_attr('via', c.via),
				session_str_attr('attached-at', c.attached_at),
				session_str_attr('last-seen', c.last_seen),
			]
		})
	}
	mut items := [
		cx.mk_element(cx.Element{
			name:  'clients'
			items: client_items
		}),
	]
	if rec.claims.is_element() {
		items << cx.mk_element(cx.Element{
			name:  'claim-set'
			items: [rec.claims]
		})
	}
	return cx.mk_element(cx.Element{
		name:  'session-record'
		attrs: attrs
		items: items
	})
}

fn session_record_of_doc(doc cx.Node) ?&SessionRecord {
	if !doc.is_element() {
		return none
	}
	el := doc.element()
	if el.name != 'session-record' {
		return none
	}
	mut rec := &SessionRecord{
		id:           el.attr('id')
		state:        el.attr('state')
		principal_id: el.attr('principal')
		tenant_id:    el.attr('tenant')
		name:         el.attr('name')
		guest:        el.attr('guest') == 'true'
		established:  el.attr('established')
		exp_secs:     el.attr('exp').i64()
		now_secs:     el.attr('now').i64()
		leeway_secs:  el.attr('leeway').i64()
		csrf_token:   el.attr('csrf')
		created_secs: el.attr('created').i64()
		seen_secs:    el.attr('seen').i64()
		retired_reason: el.attr('retired-reason')
		retired_at:     el.attr('retired-at').i64()
		claims:       session_absence()
	}
	for it in el.items {
		if !it.is_element() {
			continue
		}
		child := it.element()
		match child.name {
			'clients' {
				for ci in child.items {
					if !ci.is_element() || ci.element().name != 'client' {
						continue
					}
					ce := ci.element()
					rec.clients << SessionClient{
						id:          ce.attr('id')
						channel:     ce.attr('channel')
						via:         ce.attr('via')
						attached_at: ce.attr('attached-at')
						last_seen:   ce.attr('last-seen')
					}
				}
			}
			'claim-set' {
				if child.items.len > 0 {
					rec.claims = child.items[0]
				}
			}
			else {}
		}
	}
	return rec
}

// ── the record plane ─────────────────────────────────────────────────
//
// save writes the document and repoints `session/<tenant>/<id>` at its fresh
// hash; the `sid/<id>` locator is written once (it is immutable for the life
// of the id). Returns the [err] to propagate on a failure, none on success.
fn (s SessionStore) save(rec &SessionRecord) ?cx.Node {
	h, pe := s.put_doc(session_record_doc(rec))
	if h == '' {
		if e := pe {
			return e
		}
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: could not persist session ${rec.id}')
	}
	if e := s.set_alias(session_doc_key(rec.tenant_id, rec.id), h) {
		return e
	}
	if e := s.set_ref(session_sid_key(rec.id), rec.tenant_id, rec.id) {
		return e
	}
	return none
}

// load reads the record living at a KNOWN (tenant, id). This is the
// tenant-scoped read: a store connection scoped to tenant A never names
// tenant B's key, so the partition is structural, not checked (§9).
fn (s SessionStore) load(tenant string, id string) ?&SessionRecord {
	h := s.get_alias(session_doc_key(tenant, id))?
	doc := s.get_doc(h)?
	return session_record_of_doc(doc)
}

// load_any resolves a BARE session id through the `sid/<id>` locator — the
// cookie/by-id path, which carries no tenant. A caller that DOES know its
// tenant passes it in cfg and gets the strict read above instead.
fn (s SessionStore) load_any(id string) ?&SessionRecord {
	r := s.get_ref(session_sid_key(id))?
	return s.load(r.tenant, r.id)
}

// drop releases a session's document and every index entry pointing at it.
fn (s SessionStore) drop(rec &SessionRecord) {
	for c in rec.clients {
		s.delete_alias(session_client_alias(c.id))
	}
	if rec.name != '' {
		s.delete_alias(session_name_alias(rec.tenant_id, rec.principal_id, rec.name))
	}
	if d := s.get_ref(session_subject_alias(rec.tenant_id, rec.principal_id)) {
		if d.id == rec.id {
			s.delete_alias(session_subject_alias(rec.tenant_id, rec.principal_id))
		}
	}
	s.delete_alias(session_sid_key(rec.id))
	s.delete_alias(session_doc_key(rec.tenant_id, rec.id))
}

// subject_session answers the subject's DEFAULT (mirror) session id (§2.7).
fn (s SessionStore) subject_session(tenant string, principal string) ?string {
	r := s.get_ref(session_subject_alias(tenant, principal))?
	return r.id
}

// ── value builders ───────────────────────────────────────────────────
fn session_str(s string) cx.Node {
	return cx.mk_string(s)
}

fn session_bool(b bool) cx.Node {
	return cx.mk_bool(b)
}

fn session_null() cx.Node {
	return cx.mk_null()
}

fn session_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: items
	})
}

// session_absence is the absence channel (§2.5): an empty node-set. NOT
// null and NOT a fault — the normal "no session established" state.
fn session_absence() cx.Node {
	return session_seq([])
}

fn session_str_attr(name string, s string) cx.Attribute {
	return cx.new_attribute(name, cx.sv_of(s), cx.AttributeMeta{})
}

// ── argument readers ─────────────────────────────────────────────────
fn session_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_node().value
		if v.is_string() {
			return v.string_value()
		}
	}
	code.note_operand_fault('session', 'session-', 'string', n)
	return none
}

// session_opts lifts a map config node into a V map (mirrors crypto_opts).
fn session_opts(n cx.Node) map[string]cx.Node {
	mut m := map[string]cx.Node{}
	for e in n.map_entries() {
		if e.is_decl() {
			continue
		}
		m[e.key_str()] = e.value
	}
	return m
}

fn session_opt_str(m map[string]cx.Node, key string, def string) string {
	n := m[key] or { return def }
	if n.is_scalar_node() {
		v := n.scalar_node().value
		if v.is_string() {
			return v.string_value()
		}
	}
	return def
}

fn session_opt_bool(m map[string]cx.Node, key string, def bool) bool {
	n := m[key] or { return def }
	if n.is_scalar_node() {
		v := n.scalar_node().value
		if v.is_bool() {
			return v.bool_value()
		}
	}
	return def
}

// session_opt_node returns the raw config value (e.g. the `jwks` element,
// or a `now` datetime scalar) or none.
fn session_opt_node(m map[string]cx.Node, key string) ?cx.Node {
	return m[key] or { return none }
}

// ── opaque id / CSRF token minting (§2.8 / §2.9, §9) ──────────────────
//
// ≥128-bit CSPRNG via the same crypto random source the crypto module
// uses (crypto_random_octets) → base64url. The session id is the cookie
// value + store key; the CSRF token is a sibling secret held in the
// session record. NEVER asserted by literal value in fixtures (§10) — the
// entropy is fresh per attach; fixtures pin prefix / length / round-trip.
fn session_mint_id() string {
	octets := crypto_random_octets(18) or { []u8{len: 18} }
	return 's-' + base64.url_encode(octets)
}

fn session_mint_csrf() string {
	octets := crypto_random_octets(32) or { []u8{len: 32} }
	return base64.url_encode(octets)
}

// ── claim mapping (§2.3) ─────────────────────────────────────────────
//
// The pure subject → (principal, tenant) mapping. tenant from
// `tenant-claim` (default "tid"); principal from `principal-claim`
// (default "sub"). Reads the verified [claims …] value via crypto_claim
// (same module). Returns [principal id=… [tenant …]] or a CXER4802 /
// CXER4803 fault on an unresolvable claim-set (§2.3 / N-SESSION-2).
//
// The optional `tenant-map` / `principal-map` callable overrides (§3.1)
// need the evaluator env to apply a user [?def]; they are handled in
// session_stdlib_builtin_env (the env-aware path). The claim-name form
// here is the default and covers the full conformance matrix.
fn session_claim_str(claims cx.Node, name string) ?string {
	// A verified [claims …] value carries registered scalar claims as
	// ATTRIBUTES (iss/sub/aud/jti/exp/nbf/iat — crypto_build_claims) and the
	// full claim-set under a [payload {…}] child (crypto_claim reads
	// that). A hand-built [claims tid=… sub=…] test value carries attrs
	// only. Read attrs first (covers the registered claims + a test
	// element), then fall back to the payload (covers any non-registered
	// claim such as a custom `tid`/`org`).
	if claims.is_element() {
		if av := claims.element().attr_val(name) {
			s := cx.scalar_value_str_public(av)
			if s != '' {
				return s
			}
		}
	}
	v := crypto_claim(claims, name)
	if is_err_value(v) {
		return none
	}
	if v.is_element() && v.element().name == '' && v.element().items.len == 0 {
		return none // absence channel — claim absent
	}
	return session_node_str(v)
}

fn session_node_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_node().value
		match v.kind() {
			.string_kind { return v.string_value() }
			.int_kind { return v.int_value().str() }
			.float_kind { return v.float_value().str() }
			.bool_kind { return v.bool_value().str() }
			else { return none }
		}
	}
	return none
}

// session_map_claims builds the [principal id=… [tenant …]] binding from a
// verified [claims …] value + cfg (the §2.3 / §3.4 pure mapping). FAIL-
// CLOSED: no tenant → CXER4802; no principal → CXER4803.
fn session_map_claims(claims cx.Node, cfg map[string]cx.Node) cx.Node {
	if !claims.is_element() || (claims.element()).name != 'claims' {
		return mk_err(session_err_principal_unresolved, 'E_SESSION_PRINCIPAL_UNRESOLVED: map-claims expects a verified [claims …] value')
	}
	tenant_claim := session_opt_str(cfg, 'tenant-claim', 'tid')
	principal_claim := session_opt_str(cfg, 'principal-claim', 'sub')
	tenant_id := session_claim_str(claims, tenant_claim) or {
		return mk_err(session_err_tenant_unresolved, 'E_SESSION_TENANT_UNRESOLVED: claim "${tenant_claim}" resolves to no tenant')
	}
	if tenant_id == '' {
		return mk_err(session_err_tenant_unresolved, 'E_SESSION_TENANT_UNRESOLVED: claim "${tenant_claim}" is empty')
	}
	principal_id := session_claim_str(claims, principal_claim) or {
		return mk_err(session_err_principal_unresolved, 'E_SESSION_PRINCIPAL_UNRESOLVED: claim "${principal_claim}" resolves to no principal')
	}
	if principal_id == '' {
		return mk_err(session_err_principal_unresolved, 'E_SESSION_PRINCIPAL_UNRESOLVED: claim "${principal_claim}" is empty')
	}
	groups_claim := session_opt_str(cfg, 'groups-claim', 'groups')
	mut extra := []cx.Node{}
	if g := session_groups_child(claims, groups_claim) {
		extra << g
	}
	return session_principal_element_with(principal_id, tenant_id, extra)
}

// ── group claims and the OVERAGE marker (§4.8; RULED: 1406-b) ────────
//
// Entra ID stops emitting `groups` above a threshold and sends
// `_claim_names` / `_claim_sources` pointing at a Graph endpoint instead.
// Read naively, that token says the user is in NO groups — so a tenant
// whose users are in many groups authorizes as though they were in none,
// which is the fail-OPEN direction on the only claim a deployment
// typically maps to authority.
//
// Absence and INDETERMINACY are different answers, so they get different
// values: `[groups …]` when the claim is there, `[groups-overage
// source=…]` and NO `[groups]` when the IdP said it withheld them, and
// neither child when the deployment never asked. Resolving the source is
// the DEPLOYMENT's step (an authenticated Graph call is not something a
// pure mapping can make), deferred with its trigger stated in the
// compatibility matrix; what is NOT deferred is refusing to guess.
fn session_claim_node(claims cx.Node, name string) ?cx.Node {
	v := crypto_claim(claims, name)
	if is_err_value(v) {
		return none
	}
	if v.is_element() && v.element().name == '' && v.element().items.len == 0 {
		return none // absence channel
	}
	return v
}

// session_overage_source reads `_claim_names[name]` → a source id, then
// `_claim_sources[<id>].endpoint` → the URL. The source id is the answer
// when the sources table does not name an endpoint: a marker that says
// WHICH source is still a marker, and dropping the child entirely because
// the second hop was missing would turn indeterminacy back into absence.
fn session_overage_source(claims cx.Node, name string) ?string {
	names := session_claim_node(claims, '_claim_names') or { return none }
	src_n := names.map_get(name) or { return none }
	src := session_node_str(src_n) or { return none }
	if src == '' {
		return none
	}
	if sources := session_claim_node(claims, '_claim_sources') {
		if entry := sources.map_get(src) {
			if ep_n := entry.map_get('endpoint') {
				if ep := session_node_str(ep_n) {
					if ep != '' {
						return ep
					}
				}
			}
		}
	}
	return src
}

fn session_groups_child(claims cx.Node, name string) ?cx.Node {
	if src := session_overage_source(claims, name) {
		return cx.mk_element(cx.Element{
			name:  'groups-overage'
			attrs: [session_str_attr('source', src)]
		})
	}
	gn := session_claim_node(claims, name) or { return none }
	mut items := []cx.Node{}
	if gn.is_element() {
		for it in gn.element().items {
			g := session_node_str(it) or { continue }
			if g == '' {
				continue
			}
			items << cx.mk_element(cx.Element{
				name:  'group'
				attrs: [session_str_attr('id', g)]
			})
		}
	} else if g := session_node_str(gn) {
		if g != '' {
			items << cx.mk_element(cx.Element{
				name:  'group'
				attrs: [session_str_attr('id', g)]
			})
		}
	}
	if items.len == 0 {
		return none
	}
	return cx.mk_element(cx.Element{
		name:  'groups'
		items: items
	})
}

fn session_principal_element(principal_id string, tenant_id string) cx.Node {
	return session_principal_element_with(principal_id, tenant_id, []cx.Node{})
}

fn session_principal_element_with(principal_id string, tenant_id string, extra []cx.Node) cx.Node {
	mut items := [
		cx.mk_element(cx.Element{
			name:  'tenant'
			attrs: [session_str_attr('id', tenant_id)]
		}),
	]
	items << extra
	return cx.mk_element(cx.Element{
		name:  'principal'
		attrs: [session_str_attr('id', principal_id)]
		items: items
	})
}

// ── [session] handle materialization (§2.1) ──────────────────────────
//
// Render the server-held SessionRecord into the homoiconic [session …]
// value the surface returns. The raw token is NEVER carried (§4.6); the
// verified claim-set is carried under [claims] for the resolver/audit.
fn session_materialize(rec &SessionRecord) cx.Node {
	mut attrs := [
		session_str_attr('id', rec.id),
		session_str_attr('state', rec.state),
		session_str_attr('on-close', 'session/detach'),
	]
	// An independent named session (#24 §4.9) surfaces its name so a client can
	// re-select it via `name=`; the default (mirror) session has none.
	if rec.name != '' {
		attrs << session_str_attr('name', rec.name)
	}
	// A guest (anonymous-floor) session surfaces the marker so surfaces and
	// audit read the pre-login state directly (GA-1b / §4.7).
	if rec.guest {
		attrs << session_str_attr('guest', 'true')
	}
	mut items := []cx.Node{}
	items << session_principal_element(rec.principal_id, rec.tenant_id)
	items << cx.mk_element(cx.Element{
		name:  'established-at'
		items: [session_str(rec.established)]
	})
	mut client_items := []cx.Node{}
	for c in rec.clients {
		client_items << cx.mk_element(cx.Element{
			name:  'client'
			attrs: [
				session_str_attr('id', c.id),
				session_str_attr('channel', c.channel),
				session_str_attr('via', c.via),
				session_str_attr('attached-at', c.attached_at),
				session_str_attr('last-seen', c.last_seen),
			]
		})
	}
	items << cx.mk_element(cx.Element{
		name:  'clients'
		items: client_items
	})
	if rec.csrf_token != '' {
		items << cx.mk_element(cx.Element{
			name:  'csrf-token'
			items: [session_str(rec.csrf_token)]
		})
	}
	return cx.mk_element(cx.Element{
		name:  'session'
		attrs: attrs
		items: items
	})
}

// session_default_leeway_secs — the clock-skew tolerance a deployment gets
// when its attach cfg names no `leeway` (session.md §3.1 pins the default at
// `60s`). It is applied HERE and not one layer down on purpose: the pure
// verbs keep their own `0` (crypto.md §3.10 `leeway (0s)`, saml.md §4.5
// "a duration or integer seconds, default `0`"), because a primitive must
// never invent tolerance the caller
// did not ask for. A product surface must, or ordinary NTP drift becomes an
// intermittent login failure in a customer's tenant (#1398). The two
// defaults are a deliberate layering, not a contradiction.
const session_default_leeway_secs = 60

// session_leeway_node yields the cfg `leeway` VERBATIM when the deployment
// supplied one — including an explicit `0`, which means zero tolerance and is
// not overridden — and the documented 60s otherwise. It never returns
// absence: an absent key reaching a pure verb silently means 0 (#1398).
fn session_leeway_node(cfg map[string]cx.Node) cx.Node {
	if lw := session_opt_node(cfg, 'leeway') {
		return lw
	}
	return cx.mk_int(session_default_leeway_secs)
}

// session_cfg_leeway_secs is the same value in seconds, read through crypto's
// own reader so the duration spelling ("60s") and the integer spelling are
// resolved by ONE parser (§3.1).
fn session_cfg_leeway_secs(cfg map[string]cx.Node) i64 {
	return crypto_jwt_leeway_secs({
		'leeway': session_leeway_node(cfg)
	})
}

// session_now_secs reads a cfg `now` datetime (or token-derived clock) into
// Unix seconds; 0 when absent.
fn session_cfg_now_secs(cfg map[string]cx.Node) i64 {
	n := session_opt_node(cfg, 'now') or { return 0 }
	dt := decode_datetime(n) or { return 0 }
	return dt.instant_ns() / code.ns_per_s
}

// ── attach verify pipeline (§2.2/§2.7) ───────────────────────────────
//
// The shared verify → map → bind → mirror-attach engine for the bearer,
// raw-token, and cookie paths. FAIL-CLOSED at every step.
//   token       — the raw bearer token
//   cfg         — the attach config map (§3.1)
//   via         — "bearer" / "cookie"
//   channel     — the client channel marker (http / cx / …)
//   client_id   — caller-supplied client id, or '' to mint one
//   issue_csrf  — mint + store the per-session CSRF token (cookie path)
// Returns the live &SessionRecord (the freshly added client is last) or an
// [err] fault VALUE.
fn session_attach_pipeline(token string, cfg map[string]cx.Node, via string, channel string, client_id string, issue_csrf bool) cx.Node {
	// (verify) — delegate ALL cryptography to crypto's jwt-verify (§2.2,
	// N-SESSION-1). Build the jwt-verify arg vector: token, key (jwks),
	// now (datetime), opts (expected-iss/aud/leeway). A literal in-memory
	// jwks needs no net; a URL string would route through jwks-fetch — but
	// for v1 the cfg supplies a parsed [jwks …] key-set (the air-gapped /
	// test posture, §5) or a [jwks]/[jwk] element directly.
	key := session_opt_node(cfg, 'jwks') or {
		return mk_err(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: attach cfg has no `jwks` verification key-set')
	}
	now_node := session_opt_node(cfg, 'now') or { session_str('') }
	// jwt-verify opts: forward expected iss/aud + leeway.
	mut jwt_opts_items := []cx.MapEntry{}
	issuer := session_opt_str(cfg, 'issuer', '')
	if issuer != '' {
		jwt_opts_items << session_kv('expected-iss', session_str(issuer))
	}
	audience := session_opt_str(cfg, 'audience', '')
	if audience != '' {
		jwt_opts_items << session_kv('expected-aud', session_str(audience))
	}
	// ALWAYS forwarded — the documented 60s when the cfg names none (§3.1).
	// Forwarding only a supplied key made the effective default 0 (#1398).
	jwt_opts_items << session_kv('leeway', session_leeway_node(cfg))
	jwt_opts := cx.mk_map(jwt_opts_items)
	verified := crypto_jwt_verify([session_str(token), key, now_node, jwt_opts])
	if is_err_value(verified) {
		// FAIL-CLOSED: wrap the verbatim crypto JWT fault as a child (§2.6).
		return session_err_with_cause(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: token failed crypto jwt-verify',
			verified)
	}
	return session_establish_from_verified(verified, cfg, via, channel, client_id,
		issue_csrf, token)
}

// session_establish_from_verified runs the post-verification tail shared by
// every attach path (JWT bearer, DID proof-of-control): map the verified
// claim-set → (principal, tenant), then mirror-attach to a live session for
// that subject or mint a new one. `token` is '' for non-bearer paths (the
// bearer token fingerprint index is only written when via == 'bearer').
fn session_establish_from_verified(verified cx.Node, cfg map[string]cx.Node, via string, channel string, client_id string, issue_csrf bool, token string) cx.Node {
	// (map) — verified claim-set → (principal, tenant) (§2.3).
	binding := session_map_claims(verified, cfg)
	if is_err_value(binding) {
		return binding // CXER4802 / CXER4803 propagate as-is
	}
	bel := binding.element()
	principal_id := bel.attr('id')
	mut tenant_id := ''
	for it in bel.items {
		if it.is_element() && it.element().name == 'tenant' {
			tenant_id = it.element().attr('id')
		}
	}
	now_secs := session_cfg_now_secs(cfg)
	exp_secs := session_claims_exp(verified)
	now_marker := session_opt_str(cfg, 'now', '')

	st, sterr := session_store_of(cfg)
	if e := sterr {
		return e // CXER0271 / CXER1100 verbatim (§5) — never a half-session
	}
	// (mirror-attach) — same subject adds a client to the live session
	// (§2.7); a DIFFERENT binding on an existing id is impossible here
	// because the lookup is keyed by (principal, tenant) — a re-key is
	// refused at the by-id path (rotate/explicit). The CXER4805 case is a
	// token re-presented for a DIFFERENT subject against a session the
	// caller already holds — guarded in attach-to-session below.
	if existing_id := st.subject_session(tenant_id, principal_id) {
		if mut rec := st.load(tenant_id, existing_id) {
			if rec.state == 'attached' {
				cid := if client_id != '' { client_id } else { session_mint_client_id() }
				rec.clients << SessionClient{
					id:          cid
					channel:     channel
					via:         via
					attached_at: now_marker
					last_seen:   now_marker
				}
				if issue_csrf && rec.csrf_token == '' {
					rec.csrf_token = session_mint_csrf()
				}
				rec.seen_secs = now_secs // §2.13 — the idle anchor moves
				if e := st.save(rec) {
					return e
				}
				if e := st.set_ref(session_client_alias(cid), tenant_id, existing_id) {
					return e
				}
				if via == 'bearer' {
					if e := st.set_ref(session_token_alias(session_token_fp(token)), tenant_id,
						existing_id)
					{
						return e
					}
				}
				return session_materialize(rec)
			}
		}
	}
	// (mint) — first attach for this subject: a new [session].
	sid := session_mint_id()
	cid := if client_id != '' { client_id } else { session_mint_client_id() }
	mut rec := &SessionRecord{
		id:           sid
		state:        'attached'
		principal_id: principal_id
		tenant_id:    tenant_id
		established:  now_marker
		created_secs: now_secs
		seen_secs:    now_secs
		exp_secs:     exp_secs
		now_secs:     now_secs
		leeway_secs:  session_cfg_leeway_secs(cfg)
		claims:       verified
		csrf_token:   if issue_csrf { session_mint_csrf() } else { '' }
		clients:      [
			SessionClient{
				id:          cid
				channel:     channel
				via:         via
				attached_at: now_marker
				last_seen:   now_marker
			},
		]
	}
	if e := st.save(rec) {
		return e
	}
	if e := st.set_ref(session_subject_alias(tenant_id, principal_id), tenant_id, sid) {
		return e
	}
	// MIRRORED ATTACH UNDER TWO WRITERS (RULED: 1395-a rider 4). The alias
	// plane is LWW single-writer (store.md §6.2), so two replicas attaching
	// the SAME subject at the same instant can both mint: the session
	// documents are content-addressed and never conflict, the `subject/…`
	// alias is the race. Re-read it after our own write; if we LOST, adopt
	// the winner's session — which is mirrored attach's own rule, same
	// subject, same session — and delete our orphan. No new consistency
	// machinery: the race resolves to the §2.7 invariant.
	if winner := st.subject_session(tenant_id, principal_id) {
		if winner != sid {
			if mut live := st.load(tenant_id, winner) {
				if live.state == 'attached' {
					st.drop(rec) // our orphan, never observed by anyone
					live.clients << SessionClient{
						id:          cid
						channel:     channel
						via:         via
						attached_at: now_marker
						last_seen:   now_marker
					}
					if issue_csrf && live.csrf_token == '' {
						live.csrf_token = session_mint_csrf()
					}
					if e := st.save(live) {
						return e
					}
					if e := st.set_ref(session_client_alias(cid), tenant_id, winner) {
						return e
					}
					if via == 'bearer' {
						if e := st.set_ref(session_token_alias(session_token_fp(token)), tenant_id,
							winner)
						{
							return e
						}
					}
					return session_materialize(live)
				}
			}
		}
	}
	if e := st.set_ref(session_client_alias(cid), tenant_id, sid) {
		return e
	}
	// Index the bearer token by its FINGERPRINT so `of` can resolve a later
	// request carrying the same token (§3.3) without re-running crypto verify
	// (it has no key) and without retaining the raw token (§4.6 — only a
	// one-way sha256, never on the [session] value). Cookie sessions resolve
	// via the cookie id, not the token, so they are not indexed here.
	if via == 'bearer' {
		if e := st.set_ref(session_token_alias(session_token_fp(token)), tenant_id, sid) {
			return e
		}
	}
	// §2.14 — the eleventh session retires the oldest and records it.
	session_enforce_bound(st, cfg, tenant_id, principal_id, sid)
	return session_materialize(rec)
}

// session_establish_selected extends establishment with the #24 / §4.9 attach
// selector. `mirror` (the default) is verbatim session_establish_from_verified
// — resolve-or-mint the subject's DEFAULT session and add a client, the §2.7
// behavior. `new` mints an INDEPENDENT session (own client set, surface,
// authority — N-IDENT-4), optionally named. `id`/`name` mirror a SPECIFIC
// existing session, which MUST belong to the same (principal, tenant) — else
// the CXER4805 rebind refusal (§4.2). This is the one place multiplicity lives;
// every other attach path (bearer/cookie/did) keeps the mirror default.
fn session_establish_selected(verified cx.Node, cfg map[string]cx.Node, via string, channel string, client_id string, sel string, sel_name string) cx.Node {
	if sel == '' || sel == 'mirror' {
		return session_establish_from_verified(verified, cfg, via, channel, client_id,
			false, '')
	}
	binding := session_map_claims(verified, cfg)
	if is_err_value(binding) {
		return binding
	}
	bel := binding.element()
	principal_id := bel.attr('id')
	mut tenant_id := ''
	for it in bel.items {
		if it.is_element() && it.element().name == 'tenant' {
			tenant_id = it.element().attr('id')
		}
	}
	now_marker := session_opt_str(cfg, 'now', '')
	st, sterr := session_store_of(cfg)
	if e := sterr {
		return e
	}

	match sel {
		'new' {
			// Independent session; a name (if given) must be unique per subject.
			name_key := session_name_alias(tenant_id, principal_id, sel_name)
			if sel_name != '' {
				if _ := st.get_ref(name_key) {
					return mk_err(session_err_rebind_refused, 'E_SESSION_REBIND_REFUSED: a session named "${sel_name}" already exists for this (principal, tenant)')
				}
			}
			sid := session_mint_id()
			cid := if client_id != '' { client_id } else { session_mint_client_id() }
			mut rec := &SessionRecord{
				id:           sid
				state:        'attached'
				principal_id: principal_id
				tenant_id:    tenant_id
				name:         sel_name
				established:  now_marker
				created_secs: session_cfg_now_secs(cfg)
				seen_secs:    session_cfg_now_secs(cfg)
				exp_secs:     session_claims_exp(verified)
				now_secs:     session_cfg_now_secs(cfg)
				leeway_secs:  session_cfg_leeway_secs(cfg)
				claims:       verified
				clients:      [
					SessionClient{
						id:          cid
						channel:     channel
						via:         via
						attached_at: now_marker
						last_seen:   now_marker
					},
				]
			}
			if e := st.save(rec) {
				return e
			}
			if e := st.set_ref(session_client_alias(cid), tenant_id, sid) {
				return e
			}
			if sel_name != '' {
				if e := st.set_ref(name_key, tenant_id, sid) {
					return e
				}
			}
			// The FIRST session for a subject also becomes the mirror default,
			// so a later selector-less attach mirrors it (§2.7 continuity).
			if _ := st.subject_session(tenant_id, principal_id) {
			} else {
				if e := st.set_ref(session_subject_alias(tenant_id, principal_id), tenant_id, sid) {
					return e
				}
			}
			// §2.14 — an independent session counts against the bound like
			// every other one; this is the path that reaches it.
			session_enforce_bound(st, cfg, tenant_id, principal_id, sid)
			return session_materialize(rec)
		}
		'id', 'name' {
			target := if sel == 'id' {
				sel_name
			} else {
				nref := st.get_ref(session_name_alias(tenant_id, principal_id, sel_name)) or {
					return mk_err(session_err_rebind_refused, 'E_SESSION_REBIND_REFUSED: no session named "${sel_name}" for this (principal, tenant)')
				}
				nref.id
			}
			if mut rec := st.load_any(target) {
				// The selected session MUST belong to the same (principal,
				// tenant) — cross-subject mirror without a delegation is the
				// CXER4805 refusal (§4.9; delegated mirror is a later, grant-
				// gated path).
				if rec.principal_id != principal_id || rec.tenant_id != tenant_id {
					return mk_err(session_err_rebind_refused, 'E_SESSION_REBIND_REFUSED: session ${target} belongs to a different (principal, tenant)')
				}
				if rec.state != 'attached' {
					return mk_err(session_err_rebind_refused, 'E_SESSION_REBIND_REFUSED: session ${target} is ${rec.state}')
				}
				cid := if client_id != '' { client_id } else { session_mint_client_id() }
				rec.clients << SessionClient{
					id:          cid
					channel:     channel
					via:         via
					attached_at: now_marker
					last_seen:   now_marker
				}
				if e := st.save(rec) {
					return e
				}
				if e := st.set_ref(session_client_alias(cid), rec.tenant_id, rec.id) {
					return e
				}
				return session_materialize(rec)
			}
			return mk_err(session_err_rebind_refused, 'E_SESSION_REBIND_REFUSED: no live session ${target}')
		}
		else {
			return mk_err(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: unknown attach selector "${sel}" (mirror | new | id | name)')
		}
	}
}

// session_token_fp is the one-way fingerprint (lowercase sha256 hex) of a raw
// bearer token, used as the of-resolution index key. It is NOT the token and
// is never surfaced on a [session] (§4.6 credential hygiene).
fn session_token_fp(token string) string {
	return sha256.sum256(token.bytes()).hex()
}

// session_kv builds one `{name: v}` map entry — the field every opts /
// attribution / cfg map in this layer is assembled from.
pub fn session_kv(name string, v cx.Node) cx.MapEntry {
	return cx.mk_entry(name, v)
}

// session_mint_client_id — the client id is CSPRNG, from the SAME generator
// the session id uses (§2.8; RULED: 1395-a rider 1). It was a per-process
// monotonic counter, which two replicas sharing one store cannot share: they
// would both mint `c-1` for different clients and the `client/<id>` index
// would collide. A guessable client id is also a weakness the in-process
// design merely never exposed — `by-client` is an admin read keyed by it.
// `by-client`'s MEANING is unchanged.
fn session_mint_client_id() string {
	octets := crypto_random_octets(12) or { []u8{len: 12} }
	return 'c-' + base64.url_encode(octets)
}

// session_claims_exp reads the verified `exp` (Unix secs) off the [claims]
// value (registered as an int attr by crypto_build_claims), 0 if absent.
fn session_claims_exp(claims cx.Node) i64 {
	if claims.is_element() {
		if v := claims.element().attr_val('exp') {
			s := cx.scalar_value_str_public(v)
			return s.i64()
		}
	}
	return 0
}

// session_err_with_cause builds an [err code=… [cause …]] carrying the
// inherited crypto/transport fault verbatim (§2.6/§8).
fn session_err_with_cause(err_code string, message string, cause cx.Node) cx.Node {
	mut e := *mk_err(err_code, message).element()
	e.items << cx.mk_element(cx.Element{
		name:  'cause'
		items: [cause]
	})
	return cx.mk_element(e)
}

// ── TLS precondition (§2.4 / N-SESSION-3) ────────────────────────────
//
// session reads the inherited transport posture; it never wraps TLS. A
// server-form [request] attests TLS ONLY via its transport-derived
// `scheme="https"` (the §9 "inspect the carrying listener bind scheme" note);
// a forgeable caller-set `tls` attr / [tls] child is NOT trusted. FAIL-CLOSED:
// a request that does not attest TLS, and without the dev-only allow-insecure
// opt, refuses (§2.4 → CXER4806; the cookie side → CXER4810).
fn session_request_is_tls(req cx.Node) bool {
	if !req.is_element() {
		return false
	}
	rel := req.element()
	// TRANSPORT-ATTESTED ONLY (§2.4 bright-line). The listener-derived
	// `scheme` is the trustworthy signal: an https/tls/wss request came in
	// over a terminated TLS connection. A caller-set `tls="true"` attr or a
	// bare [tls] child is FORGEABLE on a hand-built [request] — trusting it
	// let any caller bypass the TLS requirement, so both are dropped. (The
	// keyless attach-token path, which carries no request, takes an explicit
	// opts `tls`/`allow-insecure` to vouch for its transport instead.)
	if v := rel.attr_val('scheme') {
		s := cx.scalar_value_str_public(v).to_lower()
		if s == 'https' || s == 'tls' || s == 'wss' {
			return true
		}
	}
	return false
}

// session_read_bearer extracts the bearer token from a [request]'s
// `Authorization: Bearer …` header via the http header accessor (same
// module). Returns the token, or '' when absent / not a Bearer scheme.
fn session_read_bearer(req cx.Node) string {
	h := http_header_impl([req, session_str('Authorization')])
	if h.is_element() && h.element().name == 'header' {
		val := http_attr(h.element(), 'value') or { return '' }
		t := val.trim_space()
		if t.len > 7 && t[..7].to_lower() == 'bearer ' {
			return t[7..].trim_space()
		}
	}
	return ''
}

// session_read_cookie extracts a named cookie value from the [request]'s
// `Cookie` header (RFC 6265 `name=value; name2=value2`). Returns '' when
// the header or the named cookie is absent.
fn session_read_cookie(req cx.Node, cookie_name string) string {
	h := http_header_impl([req, session_str('Cookie')])
	if h.is_element() && h.element().name == 'header' {
		val := http_attr(h.element(), 'value') or { return '' }
		for pair in val.split(';') {
			p := pair.trim_space()
			eq := p.index('=') or { continue }
			if p[..eq].trim_space() == cookie_name {
				return p[eq + 1..].trim_space()
			}
		}
	}
	return ''
}

// session_read_header reads a named request header's value (e.g. the CSRF
// header), '' when absent.
fn session_read_header(req cx.Node, name string) string {
	h := http_header_impl([req, session_str(name)])
	if h.is_element() && h.element().name == 'header' {
		return http_attr(h.element(), 'value') or { return '' }
	}
	return ''
}

// ── cookie directive minting (§2.8 / §2.8.3 / §2.8.4) ────────────────
//
// session CHOOSES the cookie attributes; http owns the wire serialization
// (§1 out-of-scope). We hand back a [set-cookie …] directive element whose
// attributes the http response layer serializes. FAIL-CLOSED refusals:
// non-TLS context → CXER4810; HttpOnly-off / SameSite=None-without-opt →
// CXER4811.
fn session_cookie_flags_ok(cfg map[string]cx.Node) ?cx.Node {
	// HttpOnly is non-negotiable for the session cookie (§2.8.3).
	if !session_opt_bool(cfg, 'cookie-http-only', true) {
		return mk_err(session_err_cookie_unsafe, 'E_SESSION_COOKIE_UNSAFE_FLAGS: HttpOnly cannot be dropped on the session cookie')
	}
	same_site := session_opt_str(cfg, 'cookie-same-site', 'Lax')
	if same_site.to_lower() == 'none' && !session_opt_bool(cfg, 'allow-cross-site-cookie', false) {
		return mk_err(session_err_cookie_unsafe, 'E_SESSION_COOKIE_UNSAFE_FLAGS: SameSite=None requires the explicit allow-cross-site-cookie opt')
	}
	return none
}

fn session_set_cookie_directive(rec &SessionRecord, cfg map[string]cx.Node) cx.Node {
	if e := session_cookie_flags_ok(cfg) {
		return e
	}
	cookie_name := session_opt_str(cfg, 'cookie-name', '__Host-cxsid')
	same_site := session_opt_str(cfg, 'cookie-same-site', 'Lax')
	path := session_opt_str(cfg, 'cookie-path', '/')
	csrf_cookie_name := session_opt_str(cfg, 'csrf-cookie-name', 'cx-csrf')
	mut directives := []cx.Node{}
	// the session cookie — HttpOnly; Secure; SameSite (§2.8 defaults)
	directives << cx.mk_element(cx.Element{
		name:  'set-cookie'
		attrs: [
			session_str_attr('name', cookie_name),
			session_str_attr('value', rec.id),
			session_str_attr('http-only', 'true'),
			session_str_attr('secure', 'true'),
			session_str_attr('same-site', same_site),
			session_str_attr('path', path),
		]
	})
	// the readable CSRF companion cookie — NON-HttpOnly (the front-end
	// must read it to echo it, §2.9)
	if rec.csrf_token != '' {
		directives << cx.mk_element(cx.Element{
			name:  'set-cookie'
			attrs: [
				session_str_attr('name', csrf_cookie_name),
				session_str_attr('value', rec.csrf_token),
				session_str_attr('http-only', 'false'),
				session_str_attr('secure', 'true'),
				session_str_attr('same-site', same_site),
				session_str_attr('path', path),
			]
		})
	}
	return session_seq(directives)
}

fn session_clear_cookie_directive(cfg map[string]cx.Node) cx.Node {
	cookie_name := session_opt_str(cfg, 'cookie-name', '__Host-cxsid')
	path := session_opt_str(cfg, 'cookie-path', '/')
	return session_seq([
		cx.mk_element(cx.Element{
			name:  'set-cookie'
			attrs: [
				session_str_attr('name', cookie_name),
				session_str_attr('value', ''),
				session_str_attr('max-age', '0'),
				session_str_attr('http-only', 'true'),
				session_str_attr('secure', 'true'),
				session_str_attr('path', path),
			]
		}),
	])
}

// ── lookup helpers (§3.3) ────────────────────────────────────────────
//
// Every resolve reads the DOCUMENT through the store on the call (RULED:
// 1395-a rider 5): correct first — on `cx-store://` that is a network hop
// per request, and a read-through cache is an optimisation nobody has
// measured a need for and is deliberately NOT ruled.
//
// TENANT SCOPE. When the cfg names a `tenant`, the read is the STRICT
// `session/<tenant>/<id>` key and the `sid/<id>` locator is never consulted
// — so a reader scoped to tenant A cannot resolve a tenant-B session even
// holding its id. A cfg with no tenant (the single-tenant default, and every
// pre-#1395 fixture) takes the locator, which is the pre-#1395 behaviour.
fn session_rec_by_id(id string, cfg map[string]cx.Node) ?&SessionRecord {
	st, sterr := session_store_of(cfg)
	if sterr != none {
		return none
	}
	tenant := session_opt_str(cfg, 'tenant', '')
	mut rec := &SessionRecord{}
	if tenant != '' {
		rec = st.load(tenant, id)?
	} else {
		rec = st.load_any(id)?
	}
	if rec.state != 'attached' {
		return none // expired/detached/retired resolve to absence (§2.8.2)
	}
	// §2.13 — the EARLIEST-OF rule. The credential's `exp`, `created +
	// absolute-ttl` and `seen + idle-ttl` each bound the session, and the
	// earliest of them ends it. A lapsed session is released here rather
	// than left for the sweep: a read that answered absence while the
	// document stayed takeable would be exactly the fail-quiet shape the
	// store seam was filed about.
	if session_lapsed(rec, cfg) {
		mut lapsed := rec
		lapsed.state = 'expired'
		st.drop(lapsed)
		return none
	}
	return rec
}

// session_rec_by_id_any is the UNSCOPED variant, for the two places that are
// GUARDS rather than reads: the rebind guard (§4.2) and attach-guest's
// live-cookie check (GA-1a). A guard that sees LESS refuses less, which is the
// fail-OPEN direction — a proven session in another tenant must still block a
// guest downgrade over the same cookie, and a token for another subject must
// still be the CXER4805 refusal. The tenant scope of §9 bounds what a reader
// may RESOLVE; it must never narrow what a refusal may notice.
fn session_rec_by_id_any(id string, cfg map[string]cx.Node) ?&SessionRecord {
	mut scoped := cfg.clone()
	scoped.delete('tenant')
	return session_rec_by_id(id, scoped)
}

// session_via_of returns the attach transport recorded on a [session]
// value (the FIRST client's via, with cookie taking precedence — a request
// with both is cookie-auth, N-SESSION-7). '' for a zero-client / unknown
// session. `guest` (GA-1b) classifies as cookie-shaped: a guest session's
// only credential is the ambient session cookie, so it is CSRF-guarded and
// rotate-eligible exactly like a cookie attach — never CSRF-exempt.
fn session_via_of(rec &SessionRecord) string {
	mut via := ''
	for c in rec.clients {
		if c.via == 'cookie' || c.via == 'guest' {
			return 'cookie'
		}
		if via == '' {
			via = c.via
		}
	}
	return via
}

// session_lookup_rec resolves a [session] VALUE arg back to its live
// &SessionRecord by id (the surface passes the materialized value; the
// authoritative state is server-held).
fn session_lookup_rec(arg cx.Node, cfg map[string]cx.Node) ?&SessionRecord {
	if !arg.is_element() {
		return none
	}
	el := arg.element()
	if el.name != 'session' {
		return none
	}
	id := el.attr('id')
	if id == '' {
		return none
	}
	st, sterr := session_store_of(cfg)
	if sterr != none {
		return none
	}
	// The materialized value carries its own tenant, so the strict read is
	// available here without a cfg key — and is the right one: the value IS
	// the caller's claim about which session it holds.
	tenant := session_value_tenant(arg)
	if tenant != '' {
		if rec := st.load(tenant, id) {
			return rec
		}
	}
	return st.load_any(id)
}

// session_value_tenant reads the tenant off a materialized [session] value's
// [principal [tenant id=…]] child.
fn session_value_tenant(arg cx.Node) string {
	if !arg.is_element() {
		return ''
	}
	for it in arg.element().items {
		if it.is_element() && it.element().name == 'principal' {
			for pi in it.element().items {
				if pi.is_element() && pi.element().name == 'tenant' {
					return pi.element().attr('id')
				}
			}
		}
	}
	return ''
}

// session_cfg_at reads the trailing defaulted `$cfg::map {}` at position `i`
// — the store-naming argument every resolve/lifecycle verb gained with
// RULED: 1395-a. Omitted → the empty cfg → the `mem://` default.
fn session_cfg_at(args []cx.Node, i int) map[string]cx.Node {
	if args.len > i {
		return session_opts(args[i])
	}
	return map[string]cx.Node{}
}

// ── primitive dispatch (env-free) ────────────────────────────────────
// ── §2.12 the identity-link table (RULED: 1394-b) ────────────────────
//
// ONE principal across an OIDC `(iss, sub)`, a SAML persistent `NameID` and
// a SCIM `externalId` — the only thing that makes two logins one person
// (`sso.md` §2.6/§3.8). The table lives in `cfg.store`, beside the sessions,
// because a second store is a second thing to configure and a second thing
// to lose. session OWNS the table and its refusals; it does NOT own the
// provisioning policy that reads it: an identity with no row is the ABSENCE
// channel here, and the deployment (`sso`, `CXER6012`) decides whether that
// refuses a login or provisions one.
struct SessionLink {
	principal string
	value     string
}

fn session_link_doc(principal string, value string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'session-link'
		attrs: [
			session_str_attr('principal', principal),
			session_str_attr('value', value),
		]
	})
}

fn (s SessionStore) set_link(alias string, principal string, value string) ?cx.Node {
	h, pe := s.put_doc(session_link_doc(principal, value))
	if h == '' {
		if e := pe {
			return e
		}
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: could not persist the link entry ${alias}')
	}
	if e := s.set_alias(alias, h) {
		return e
	}
	return none
}

fn (s SessionStore) get_link(alias string) ?SessionLink {
	h := s.get_alias(alias)?
	doc := s.get_doc(h)?
	if !doc.is_element() || doc.element().name != 'session-link' {
		return none
	}
	el := doc.element()
	return SessionLink{
		principal: el.attr('principal')
		value:     el.attr('value')
	}
}

// The kinds the table admits, and the ones it refuses OUTRIGHT. `email` is
// refused with no opt-in (`sso.md` §3.8 rule 4): "same address, therefore
// same person" is the merge every link-table takeover is built out of, and
// an address is re-assignable by whoever runs the directory. `upn` and
// `preferred-username` are the same value under other names.
const session_link_kinds = ['oidc', 'saml', 'scim']
const session_link_refused_kinds = ['email', 'mail', 'upn', 'preferred-username',
	'preferred_username', 'username']

// ── §2.13 lifetimes: idle, absolute, and the earliest-of rule ────────
//
// A session's effective expiry is the EARLIEST of four instants (`sso.md`
// §3.6): the credential's own `exp` (plus the leeway in force at attach),
// `created + absolute-ttl`, and `seen + idle-ttl`. An input that does not
// exist — no `exp` claim, no pinned clock, a ttl set to `0` — contributes
// nothing rather than expiring everything: this is a MINIMUM over the
// bounds that are actually stated.
const session_idle_ttl_default_secs = i64(1800) // 30m
const session_absolute_ttl_default_secs = i64(43200) // 12h
const session_max_sessions_default = 10

fn session_ttl_secs(cfg map[string]cx.Node, key string, def i64) i64 {
	n := session_opt_node(cfg, key) or { return def }
	v := crypto_jwt_leeway_secs({
		'leeway': n
	})
	if v < 0 {
		return def
	}
	return v // 0 is a deliberate "no bound", not an absent key
}

// session_effective_exp answers the instant the session lapses, or 0 when
// nothing bounds it.
fn session_effective_exp(rec &SessionRecord, cfg map[string]cx.Node) i64 {
	mut out := i64(0)
	if rec.exp_secs > 0 {
		out = rec.exp_secs + rec.leeway_secs
	}
	abs := session_ttl_secs(cfg, 'absolute-ttl', session_absolute_ttl_default_secs)
	if rec.created_secs > 0 && abs > 0 {
		c := rec.created_secs + abs
		if out == 0 || c < out {
			out = c
		}
	}
	idle := session_ttl_secs(cfg, 'idle-ttl', session_idle_ttl_default_secs)
	if rec.seen_secs > 0 && idle > 0 {
		i := rec.seen_secs + idle
		if out == 0 || i < out {
			out = i
		}
	}
	return out
}

// session_lapsed is the read every resolve path runs BEFORE answering a
// record. A lapsed session answers the absence channel (§2.5) exactly as an
// expired one always has, and the document is released so a durable store
// does not keep a credential nobody may use.
fn session_lapsed(rec &SessionRecord, cfg map[string]cx.Node) bool {
	now := session_cfg_now_secs(cfg)
	if now <= 0 {
		if rec.now_secs <= 0 {
			return false // no clock anywhere: nothing can be judged lapsed
		}
		return false
	}
	e := session_effective_exp(rec, cfg)
	if e <= 0 {
		return false
	}
	return now > e
}

// session_mark_seen refreshes the IDLE anchor on the REQUEST paths (`of`,
// `from-cookie`, `touch`). The admin reads (`by-id`, `by-client`, `list`)
// deliberately do NOT: an operator listing a person's sessions must not
// keep them alive by looking at them.
fn session_mark_seen(rec &SessionRecord, cfg map[string]cx.Node) {
	now := session_cfg_now_secs(cfg)
	if now <= 0 || rec.seen_secs == now {
		return
	}
	st, sterr := session_store_of(cfg)
	if sterr != none {
		return
	}
	// Re-LOAD rather than mutate the caller's value: the record a resolve
	// path is holding is the one it is about to materialize, and writing
	// through it would edit a value the caller already has in hand.
	mut m := st.load(rec.tenant_id, rec.id) or { return }
	m.seen_secs = now
	st.save(m) or { return }
}

// ── §2.14 the concurrent-sessions bound (⚑2 of sso.md §12.2) ─────────
//
// `max-sessions-per-principal` (default 10) bounds the sessions ONE
// (principal, tenant) holds. The eleventh attach RETIRES THE OLDEST and
// records it; it does not refuse the login, because refusing locks a person
// out of a deployment by having sessions open, which operators then work
// around by raising the bound to a number that means nothing.
//
// The retired session keeps its DOCUMENT with `state="retired"`, the reason
// and the instant, so the operator view reads a record rather than a hole.
// It resolves to absence from that moment (every read requires "attached"),
// and `reap` deletes it when its own window lapses.
fn session_enforce_bound(st SessionStore, cfg map[string]cx.Node, tenant string, principal string, keep string) {
	bound := int(session_ttl_secs(cfg, 'max-sessions-per-principal', i64(session_max_sessions_default)))
	if bound <= 0 {
		return // an explicit 0 is "no bound"
	}
	prefix := 'session/${tenant}/'
	mut live := []&SessionRecord{}
	for name in st.alias_names() {
		if !name.starts_with(prefix) {
			continue
		}
		id := name[prefix.len..]
		rec := st.load(tenant, id) or { continue }
		if rec.principal_id != principal || rec.state != 'attached' {
			continue
		}
		live << rec
	}
	if live.len <= bound {
		return
	}
	// Oldest first: the attach instant, with the id as the tie-break so the
	// choice is deterministic on a store whose clock never moved.
	live.sort_with_compare(fn (a &&SessionRecord, b &&SessionRecord) int {
		if a.created_secs != b.created_secs {
			return if a.created_secs < b.created_secs { -1 } else { 1 }
		}
		return compare_strings(a.id, b.id)
	})
	now := session_cfg_now_secs(cfg)
	mut over := live.len - bound
	for rec in live {
		if over <= 0 {
			break
		}
		if rec.id == keep {
			continue // never retire the session this attach just established
		}
		mut r := st.load(rec.tenant_id, rec.id) or { continue }
		r.state = 'retired'
		r.retired_reason = 'max-sessions-per-principal'
		r.retired_at = now
		st.save(r) or { continue }
		for c in r.clients {
			st.delete_alias(session_client_alias(c.id))
		}
		if d := st.get_ref(session_subject_alias(r.tenant_id, r.principal_id)) {
			if d.id == r.id {
				st.delete_alias(session_subject_alias(r.tenant_id, r.principal_id))
			}
		}
		over--
	}
}

// ── §3.2 replay-claim (RULED: 1405-a) ────────────────────────────────
//
// `replay-claim $jti $exp $cfg` records a credential identifier until its
// own expiry (plus the leeway in force) and refuses a SECOND presentation
// inside that window with CXER4814. One table for every path that presents
// one: the SAML assertion `@ID` (projected as `jti` by `saml:claims`), an
// ID token's `jti`, and a back-channel `logout_token`'s.
//
// ON BY DEFAULT. `cfg.replay` defaults to true. `false` is admitted only
// with a store that is not the per-process `mem://` default — a per-process
// table that is empty at every start is not a replay defense, so opting out
// of it while running on it is a configuration that says one thing and does
// another. That refusal is CXER4816, and it is the CALLER's fault: it
// carries no `[cause]`.
fn session_replay_enabled(cfg map[string]cx.Node) bool {
	return session_opt_bool(cfg, 'replay', true)
}

fn session_store_is_mem(cfg map[string]cx.Node) bool {
	n := session_opt_node(cfg, 'store') or { return true }
	if s := session_arg_str(n) {
		return s == '' || s.starts_with('mem://')
	}
	return false // an open [store] handle is the deployment's own
}

fn session_replay_check(jti string, exp_secs i64, cfg map[string]cx.Node) ?cx.Node {
	if jti == '' {
		return none // nothing to remember; the path says so, not this table
	}
	if !session_replay_enabled(cfg) {
		if session_store_is_mem(cfg) {
			return mk_err(session_err_replay_optout, 'E_SESSION_REPLAY_OPTOUT_REFUSED: cfg.replay is false over the per-process `mem://` store — a replay table that is empty at every start is not one a deployment may opt out of; name a durable `store` or leave `replay` on (session.md §3.2)')
		}
		return none
	}
	st, sterr := session_store_of(cfg)
	if e := sterr {
		return e // CXER0271 / CXER1100 verbatim — never a silent pass
	}
	alias := session_replay_alias(jti)
	now := session_cfg_now_secs(cfg)
	leeway := session_cfg_leeway_secs(cfg)
	if h := st.get_alias(alias) {
		if doc := st.get_doc(h) {
			if doc.is_element() && doc.element().name == 'replay' {
				seen_exp := doc.element().attr('exp').i64()
				if seen_exp <= 0 || now <= 0 || now <= seen_exp + leeway {
					return mk_err(session_err_replay, 'E_SESSION_REPLAY: the credential identified by jti `${jti}` has already been presented inside its validity window — a second presentation is a replay (session.md §3.2, RULED: 1405-a)')
				}
				// The row outlived its own window: it is not a replay, and
				// the row is rewritten below rather than read again.
			}
		}
	}
	doc := cx.mk_element(cx.Element{
		name:  'replay'
		attrs: [
			session_str_attr('jti', jti),
			session_str_attr('exp', exp_secs.str()),
			session_str_attr('seen', now.str()),
		]
	})
	h, pe := st.put_doc(doc)
	if h == '' {
		if e := pe {
			return e
		}
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: could not persist the replay row for jti `${jti}`')
	}
	if e := st.set_alias(alias, h) {
		return e
	}
	return none
}

fn session_replay_claim_impl(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: replay-claim expects (jti, exp, cfg)')
	}
	jti := session_arg_str(args[0]) or {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: replay-claim expects the credential identifier as a string')
	}
	if jti == '' {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: replay-claim was handed an empty jti')
	}
	mut exp_secs := i64(0)
	if args.len > 1 {
		if v := session_node_str(args[1]) {
			exp_secs = v.i64()
		}
	}
	cfg := session_cfg_at(args, 2)
	if e := session_replay_check(jti, exp_secs, cfg) {
		return e
	}
	// `exp` and `recorded` are written as an INT and a BOOL rather than as
	// their spellings: a reader that has to strip quotes off "1700003600"
	// before it can compare instants is one that will eventually forget to.
	return cx.mk_element(cx.Element{
		name:  'replay-claim'
		attrs: [
			session_str_attr('jti', jti),
			cx.new_attribute('exp', cx.sv_of(exp_secs), cx.AttributeMeta{}),
			cx.new_attribute('recorded', cx.sv_of(session_replay_enabled(cfg)),
				cx.AttributeMeta{}),
		]
	})
}

// ── §3.2 link / linked-principal / unlink (RULED: 1394-b) ────────────
fn session_link_tenant(cfg map[string]cx.Node) ?string {
	t := session_opt_str(cfg, 'tenant', '')
	if t == '' {
		return none
	}
	return t
}

fn session_link_kind_ok(kind string) ?cx.Node {
	if kind in session_link_refused_kinds {
		return mk_err(session_err_link_refused, 'E_SESSION_LINK_REFUSED: `${kind}` is never an identity-link kind — matching two logins by an address is the "same email, therefore same person" merge the link table exists to refuse, and there is no opt-in (session.md §2.12)')
	}
	if kind !in session_link_kinds {
		return mk_err(session_err_link_refused, 'E_SESSION_LINK_REFUSED: unknown identity-link kind `${kind}` — the table admits ${session_link_kinds.join(', ')}')
	}
	return none
}

fn session_link_impl(args []cx.Node) cx.Node {
	if args.len < 3 {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: link expects (kind, value, principal, cfg)')
	}
	kind := session_arg_str(args[0]) or {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: link expects the kind as a string')
	}
	value := session_arg_str(args[1]) or {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: link expects the identifier as a string')
	}
	principal := session_arg_str(args[2]) or {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: link expects the principal id as a string')
	}
	if value == '' || principal == '' {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: link takes a non-empty identifier and principal')
	}
	if e := session_link_kind_ok(kind) {
		return e
	}
	cfg := session_cfg_at(args, 3)
	tenant := session_link_tenant(cfg) or {
		return mk_err(session_err_tenant_unresolved, 'E_SESSION_TENANT_UNRESOLVED: the identity-link table is partitioned by tenant and cfg names none')
	}
	st, sterr := session_store_of(cfg)
	if e := sterr {
		return e
	}
	fwd := session_link_alias(tenant, kind, value)
	rev := session_principal_link_alias(tenant, principal, kind)
	// (1) A value already bound to ANOTHER principal may not be re-bound.
	// That is the link-table takeover (`sso.md` §7.7) in one line: an
	// attacker who could re-point an existing row would inherit the grants
	// the principal behind it holds.
	if existing := st.get_link(fwd) {
		if existing.principal != principal {
			return mk_err(session_err_link_refused, 'E_SESSION_LINK_REFUSED: the ${kind} identity `${value}` is already linked to principal `${existing.principal}` and may not be re-bound to `${principal}` — unlinking is an operator act (session.md §2.12)')
		}
		return cx.mk_element(cx.Element{
			name:  'link'
			attrs: [
				session_str_attr('kind', kind),
				session_str_attr('value', value),
				session_str_attr('principal', principal),
				session_str_attr('tenant', tenant),
			]
		}) // idempotent: the same row, written again, is the same row
	}
	// (2) A principal holds at most ONE link of each kind unless the
	// deployment opted into `multi-link` (the two-IdPs-of-one-protocol
	// case). A second one silently accepted is how one person becomes two.
	if !session_opt_bool(cfg, 'multi-link', false) {
		if held := st.get_link(rev) {
			if held.value != value {
				return mk_err(session_err_link_refused, 'E_SESSION_LINK_REFUSED: principal `${principal}` already holds a ${kind} identity (`${held.value}`) and cfg does not set `multi-link` — a second one is a different person until someone says otherwise (session.md §2.12)')
			}
		}
	}
	if e := st.set_link(fwd, principal, value) {
		return e
	}
	if e := st.set_link(rev, principal, value) {
		return e
	}
	return cx.mk_element(cx.Element{
		name:  'link'
		attrs: [
			session_str_attr('kind', kind),
			session_str_attr('value', value),
			session_str_attr('principal', principal),
			session_str_attr('tenant', tenant),
		]
	})
}

fn session_linked_principal_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return session_absence()
	}
	kind := session_arg_str(args[0]) or { return session_absence() }
	value := session_arg_str(args[1]) or { return session_absence() }
	if e := session_link_kind_ok(kind) {
		return e
	}
	cfg := session_cfg_at(args, 2)
	tenant := session_link_tenant(cfg) or {
		return mk_err(session_err_tenant_unresolved, 'E_SESSION_TENANT_UNRESOLVED: the identity-link table is partitioned by tenant and cfg names none')
	}
	st, sterr := session_store_of(cfg)
	if e := sterr {
		return e // a store that cannot be OPENED is a fault, never absence
	}
	link := st.get_link(session_link_alias(tenant, kind, value)) or { return session_absence() }
	return session_principal_element(link.principal, tenant)
}

fn session_unlink_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return session_absence()
	}
	kind := session_arg_str(args[0]) or { return session_absence() }
	value := session_arg_str(args[1]) or { return session_absence() }
	if e := session_link_kind_ok(kind) {
		return e
	}
	cfg := session_cfg_at(args, 2)
	tenant := session_link_tenant(cfg) or {
		return mk_err(session_err_tenant_unresolved, 'E_SESSION_TENANT_UNRESOLVED: the identity-link table is partitioned by tenant and cfg names none')
	}
	st, sterr := session_store_of(cfg)
	if e := sterr {
		return e
	}
	fwd := session_link_alias(tenant, kind, value)
	link := st.get_link(fwd) or { return session_absence() }
	st.delete_alias(fwd)
	st.delete_alias(session_principal_link_alias(tenant, link.principal, kind))
	return cx.mk_element(cx.Element{
		name:  'link'
		attrs: [
			session_str_attr('kind', kind),
			session_str_attr('value', value),
			session_str_attr('principal', link.principal),
			session_str_attr('tenant', tenant),
		]
	})
}

// ── §2.15 service identities are principals (RULED: 1292-a / 1394-b) ──
//
// An agent is not a special case: it is a principal with a session, minted
// from the credential a machine client holds — the access token a client
// credentials grant (`oidc:client-credentials`) answered, or any other JWT
// the IdP issued to it. N-SESSION-1 is UNCHANGED: this path runs the same
// `crypto:jwt-verify` every other attach runs, and there is still no verb
// that attaches a claim set it did not verify.
//
// What it adds is the principal SHAPE. A service identity's principal id is
// `service:<id>` or `agent:<id>` (`cfg.service-kind`), so "what did this
// agent do last Tuesday" is a fold over one actor rather than a grep, and
// an authorization rule can name the whole class. The id itself is the
// registered CLIENT id — `cfg.service-id`, else the `azp` / `client_id` /
// `sub` claim, in that order — resolved through the identity-link table
// (§2.12) when the deployment has provisioned one, which is how a machine
// credential and a directory object become one principal (`sso.md` §3.11).
// The client is recorded `via=service`: no cookie, no CSRF synchronizer,
// and the CSRF exemption keys off it exactly as a Bearer client's does.
fn session_service_id_of(claims cx.Node, cfg map[string]cx.Node) string {
	explicit := session_opt_str(cfg, 'service-id', '')
	if explicit != '' {
		return explicit
	}
	for name in ['azp', 'client_id', 'sub'] {
		if v := session_claim_str(claims, name) {
			if v != '' {
				return v
			}
		}
	}
	return ''
}

fn session_attach_service_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(session_err_no_token, 'E_SESSION_NO_TOKEN: attach-service expects (token, cfg)')
	}
	token := session_arg_str(args[0]) or {
		return mk_err(session_err_no_token, 'E_SESSION_NO_TOKEN: attach-service expects the machine access token as a string')
	}
	if token == '' {
		return mk_err(session_err_no_token, 'E_SESSION_NO_TOKEN: empty token')
	}
	cfg := session_opts(args[1])
	allow_insecure := session_opt_bool(cfg, 'allow-insecure', false)
	mut channel := 'cx'
	mut client_id := ''
	mut tls_attested := allow_insecure
	if args.len > 2 {
		cl := session_opts(args[2])
		channel = session_opt_str(cl, 'channel', 'cx')
		client_id = session_opt_str(cl, 'id', '')
		if session_opt_bool(cl, 'tls', false) {
			tls_attested = true
		}
	}
	if !tls_attested {
		return mk_err(session_err_insecure_transport, 'E_SESSION_INSECURE_TRANSPORT: attach-service requires a TLS attestation (allow-insecure or \$client.tls)')
	}
	kind := session_opt_str(cfg, 'service-kind', 'service')
	if kind != 'service' && kind != 'agent' {
		return mk_err(session_err_principal_unresolved, 'E_SESSION_PRINCIPAL_UNRESOLVED: cfg.service-kind is `${kind}`; a service identity is `service:<id>` or `agent:<id>` and nothing else')
	}
	key := session_opt_node(cfg, 'jwks') or {
		return mk_err(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: attach cfg has no `jwks` verification key-set')
	}
	now_node := session_opt_node(cfg, 'now') or { session_str('') }
	mut jwt_opts_items := []cx.MapEntry{}
	issuer := session_opt_str(cfg, 'issuer', '')
	if issuer != '' {
		jwt_opts_items << session_kv('expected-iss', session_str(issuer))
	}
	audience := session_opt_str(cfg, 'audience', '')
	if audience != '' {
		jwt_opts_items << session_kv('expected-aud', session_str(audience))
	}
	jwt_opts_items << session_kv('leeway', session_leeway_node(cfg))
	verified := crypto_jwt_verify([session_str(token), key, now_node, cx.mk_map(jwt_opts_items)])
	if is_err_value(verified) {
		return session_err_with_cause(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: machine token failed crypto jwt-verify',
			verified)
	}
	svc := session_service_id_of(verified, cfg)
	if svc == '' {
		return mk_err(session_err_principal_unresolved, 'E_SESSION_PRINCIPAL_UNRESOLVED: the verified machine token names no client identity — set cfg.service-id, or issue a token carrying azp / client_id / sub')
	}
	tenant := session_opt_str(cfg, 'tenant', '')
	// The link table (§2.12) is consulted when the deployment named a
	// tenant: a provisioned service identity has a `scim` row, and its
	// principal is the DIRECTORY's, not the token's. An unprovisioned one
	// answers absence and the deployment decides (`sso` §3.9's CXER6012).
	mut principal := '${kind}:${svc}'
	if tenant != '' {
		st, sterr := session_store_of(cfg)
		if e := sterr {
			return e
		}
		if link := st.get_link(session_link_alias(tenant, 'scim', svc)) {
			principal = link.principal
		}
	}
	// The principal is FIXED here rather than mapped out of the claims, so
	// a machine token whose `sub` happens to spell a person's id can never
	// bind to that person's session.
	return session_establish_service(verified, cfg, principal, tenant, channel, client_id)
}

// session_establish_service is session_establish_from_verified with the
// binding SUPPLIED rather than mapped. It is the same mirror-attach,
// the same store, the same bound and the same record — only the resolution
// of "who is this" differs, which is the whole of the service-identity case.
fn session_establish_service(verified cx.Node, cfg map[string]cx.Node, principal_id string, tenant_in string, channel string, client_id string) cx.Node {
	mut tenant_id := tenant_in
	if tenant_id == '' {
		if t := session_claim_str(verified, session_opt_str(cfg, 'tenant-claim', 'tid')) {
			tenant_id = t
		}
	}
	if tenant_id == '' {
		return mk_err(session_err_tenant_unresolved, 'E_SESSION_TENANT_UNRESOLVED: a service identity binds to a tenant — set cfg.tenant, or a tenant claim the token carries')
	}
	now_secs := session_cfg_now_secs(cfg)
	now_marker := session_opt_str(cfg, 'now', '')
	st, sterr := session_store_of(cfg)
	if e := sterr {
		return e
	}
	if existing_id := st.subject_session(tenant_id, principal_id) {
		if mut rec := st.load(tenant_id, existing_id) {
			if rec.state == 'attached' {
				cid := if client_id != '' { client_id } else { session_mint_client_id() }
				rec.clients << SessionClient{
					id:          cid
					channel:     channel
					via:         'service'
					attached_at: now_marker
					last_seen:   now_marker
				}
				rec.seen_secs = now_secs
				if e := st.save(rec) {
					return e
				}
				if e := st.set_ref(session_client_alias(cid), tenant_id, existing_id) {
					return e
				}
				return session_materialize(rec)
			}
		}
	}
	sid := session_mint_id()
	cid := if client_id != '' { client_id } else { session_mint_client_id() }
	mut rec := &SessionRecord{
		id:           sid
		state:        'attached'
		principal_id: principal_id
		tenant_id:    tenant_id
		established:  now_marker
		created_secs: now_secs
		seen_secs:    now_secs
		exp_secs:     session_claims_exp(verified)
		now_secs:     now_secs
		leeway_secs:  session_cfg_leeway_secs(cfg)
		claims:       verified
		clients:      [
			SessionClient{
				id:          cid
				channel:     channel
				via:         'service'
				attached_at: now_marker
				last_seen:   now_marker
			},
		]
	}
	if e := st.save(rec) {
		return e
	}
	if e := st.set_ref(session_subject_alias(tenant_id, principal_id), tenant_id, sid) {
		return e
	}
	if e := st.set_ref(session_client_alias(cid), tenant_id, sid) {
		return e
	}
	session_enforce_bound(st, cfg, tenant_id, principal_id, sid)
	return session_materialize(rec)
}

fn session_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if !name.starts_with('session-') {
		return none
	}
	match name {
		'session-attach' {
			return session_attach_impl(args, 'bearer', false)
		}
		'session-attach-cookie' {
			return session_attach_impl(args, 'cookie', true)
		}
		'session-attach-token' {
			return session_attach_token_impl(args)
		}
		'session-attach-did' {
			return session_attach_did_impl(args)
		}
		'session-attach-xsp' {
			return session_attach_xsp_impl(args)
		}
		'session-attach-guest' {
			return session_attach_guest_impl(args)
		}
		'session-attach-saml' {
			return session_attach_saml_impl(args)
		}
		'session-attach-oidc' {
			return session_attach_oidc_impl(args)
		}
		'session-list' {
			return session_list_impl(args)
		}
		'session-by-name' {
			return session_by_name_impl(args)
		}
		'session-present-vc' {
			return session_present_vc_impl(args)
		}
		'session-detach' {
			return session_detach_impl(args)
		}
		'session-detach-client' {
			return session_detach_client_impl(args)
		}
		'session-touch' {
			return session_touch_impl(args)
		}
		'session-of' {
			return session_of_impl(args)
		}
		'session-by-id' {
			return session_by_id_impl(args)
		}
		'session-by-client' {
			return session_by_client_impl(args)
		}
		'session-from-cookie' {
			return session_from_cookie_impl(args)
		}
		'session-principal' {
			return session_principal_impl(args)
		}
		'session-tenant' {
			return session_tenant_impl(args)
		}
		'session-clients' {
			return session_clients_impl(args)
		}
		'session-valid' {
			return session_valid_impl(args)
		}
		'session-claims' {
			return session_claims_impl(args)
		}
		'session-map-claims' {
			return session_map_claims_impl(args)
		}
		'session-set-cookie' {
			return session_set_cookie_impl(args)
		}
		'session-clear-cookie' {
			return session_clear_cookie_impl(args)
		}
		'session-rotate' {
			return session_rotate_impl(args)
		}
		'session-csrf-token' {
			return session_csrf_token_impl(args)
		}
		'session-csrf-verify' {
			return session_csrf_verify_impl(args)
		}
		'session-reap' {
			return session_reap_impl(args)
		}
		'session-pending-put' {
			return session_pending_put_impl(args)
		}
		'session-pending-take' {
			return session_pending_take_impl(args)
		}
		'session-replay-claim' {
			return session_replay_claim_impl(args)
		}
		'session-link' {
			return session_link_impl(args)
		}
		'session-linked-principal' {
			return session_linked_principal_impl(args)
		}
		'session-unlink' {
			return session_unlink_impl(args)
		}
		'session-attach-service' {
			return session_attach_service_impl(args)
		}
		else {
			return none
		}
	}
}

// ── lifecycle (§3.2) ─────────────────────────────────────────────────
//
// attach $req $cfg — the [request]-driven path (bearer / cookie). Reads
// the bearer token off Authorization, enforces TLS, then runs the verify
// pipeline.
// session_rebind_guard enforces the immutable-binding contract (§4.2).
// When the request carries a session cookie naming a live session, the new
// token MUST verify to the SAME (principal, tenant); a different binding →
// CXER4805 (refused, never re-keyed). Returns the [err] on a refusal, none
// otherwise (no existing cookie session, or a matching binding). Verifying
// the token here is cheap (the pipeline re-verifies anyway) and the refusal
// must precede any mint.
fn session_rebind_guard(req cx.Node, token string, cfg map[string]cx.Node) ?cx.Node {
	cookie_name := session_opt_str(cfg, 'cookie-name', '__Host-cxsid')
	mut cid := session_read_cookie(req, cookie_name)
	if cid == '' && cookie_name == '__Host-cxsid' {
		cid = session_read_cookie(req, 'cxsid')
	}
	if cid == '' {
		return none
	}
	existing := session_rec_by_id_any(cid, cfg) or { return none }
	// verify the new token + map → (principal, tenant) for the comparison.
	key := session_opt_node(cfg, 'jwks') or { return none }
	now_node := session_opt_node(cfg, 'now') or { session_str('') }
	// The SAME leeway the pipeline applies (§3.1). Without it this verify
	// answers differently from the one three lines later: a token inside the
	// skew window failed here, returned `none`, and the immutable-binding
	// comparison was SKIPPED for a token the pipeline then accepted — the
	// fail-OPEN direction on a security guard (#1398).
	verified := crypto_jwt_verify([session_str(token), key, now_node, cx.mk_map([
		session_kv('leeway', session_leeway_node(cfg)),
	])])
	if is_err_value(verified) {
		return none // a bad token is the pipeline's CXER4801, not a rebind
	}
	binding := session_map_claims(verified, cfg)
	if is_err_value(binding) {
		return none // unresolvable binding is the pipeline's 4802/4803
	}
	bel := binding.element()
	new_principal := bel.attr('id')
	mut new_tenant := ''
	for it in bel.items {
		if it.is_element() && it.element().name == 'tenant' {
			new_tenant = it.element().attr('id')
		}
	}
	// GA-1 remint-on-privilege-transition (§4.7 / §2.8.4, #857): the cookie
	// names a live GUEST session and the new token has VERIFIED and mapped —
	// the anonymous→proven transition. The pre-login id MUST NOT survive it
	// (fixation defense at the login seam), so the guest session is
	// invalidated server-side here and the pipeline establishes the proven
	// session under a freshly minted id. Fail-closed ordering holds: a token
	// that failed verify/map returned `none` above, leaving the guest
	// session (and the visitor's pre-login state) intact.
	if existing.guest {
		session_guest_invalidate(existing, cfg)
		return none
	}
	if new_principal != existing.principal_id || new_tenant != existing.tenant_id {
		return mk_err(session_err_rebind_refused, 'E_SESSION_REBIND_REFUSED: token resolves to (${new_principal}, ${new_tenant}) but the live session is bound to (${existing.principal_id}, ${existing.tenant_id}) — the binding is immutable')
	}
	return none
}

// session_guest_invalidate retires a live guest session server-side (GA-1):
// clients unindexed, state detached, record dropped — the pre-login id
// resolves to absence from here on. Guest sessions never hold
// by_subject/by_name entries (per-visitor independence), so no default
// pointers need clearing.
fn session_guest_invalidate(rec &SessionRecord, cfg map[string]cx.Node) {
	if !rec.guest {
		return
	}
	st, sterr := session_store_of(cfg)
	if sterr != none {
		return
	}
	st.drop(rec)
}

fn session_attach_impl(args []cx.Node, via string, issue_csrf bool) cx.Node {
	req := args[0]
	cfg := session_opts(args[1])
	allow_insecure := session_opt_bool(cfg, 'allow-insecure', false)
	// TLS precondition (§2.4 / §2.8.3).
	if !session_request_is_tls(req) && !allow_insecure {
		if via == 'cookie' {
			return mk_err(session_err_cookie_insecure, 'E_SESSION_COOKIE_INSECURE_CONTEXT: cannot issue a Secure session cookie over a non-TLS request')
		}
		return mk_err(session_err_insecure_transport, 'E_SESSION_INSECURE_TRANSPORT: attach refused over a non-TLS transport')
	}
	// cookie-flag refusals are evaluated up-front (§2.8.3) so an unsafe
	// config fails before any verification side effect.
	if via == 'cookie' {
		if e := session_cookie_flags_ok(cfg) {
			return e
		}
	}
	token := session_read_bearer(req)
	if token == '' {
		// affirmative attach with no token → CXER4807 (§3.2 / N-SESSION).
		return mk_err(session_err_no_token, 'E_SESSION_NO_TOKEN: attach found no `Authorization: Bearer` token (use `of` for the no-token=unauthenticated posture)')
	}
	// rebind guard (§2.1 / §2.7 / §4.2 → CXER4805): if the request carries a
	// session cookie naming a LIVE session, the re-presented token MUST
	// resolve to the SAME immutable (principal, tenant) binding — a token
	// for a DIFFERENT subject is a refusal, NOT a silent re-key.
	if e := session_rebind_guard(req, token, cfg) {
		return e
	}
	channel := if via == 'cookie' { 'http' } else { 'cx' }
	result := session_attach_pipeline(token, cfg, via, channel, '', issue_csrf)
	if is_err_value(result) {
		return result
	}
	if via == 'cookie' {
		// §2.16 SESSION FIXATION — A NEW SESSION ID AT EVERY ATTACH
		// (`sso.md` §1.2 invariant 4, RULED: 1394-b). A freshly minted
		// session has a fresh id by construction; a mirror attach lands on
		// a session that EXISTED BEFORE this login, and answering its id
		// would hand the caller a cookie value some client already held.
		// So the mirror case rotates: a new opaque id and a fresh CSRF
		// synchronizer, the same (principal, tenant), the same clients.
		// A session this attach just minted carries exactly one client, so
		// the client count is the test, not a guess about the cookie.
		//
		// The consequence is deliberate and not configurable down: the
		// other cookie clients of that session hold an id that no longer
		// resolves and log in again. No identifier survives a login.
		mut rec := session_lookup_rec(result, cfg) or { return result }
		mut value := result
		if rec.clients.len > 1 {
			rotated := session_rotate_impl([result, args[1]])
			if is_err_value(rotated) {
				return rotated
			}
			value = rotated
			rec = session_lookup_rec(rotated, cfg) or { return rotated }
		}
		// pair the [session] with the Set-Cookie directives (§2.8.1).
		return session_seq([value, session_set_cookie_directive(rec, cfg)])
	}
	return result
}

// attach-token $token $cfg $client — the raw-token path (channels/tests).
// TLS is the caller's attestation here (allow-insecure or a transport flag
// on $client) since there is no [request] to inspect.
fn session_attach_token_impl(args []cx.Node) cx.Node {
	token := session_arg_str(args[0]) or {
		return mk_err(session_err_no_token, 'E_SESSION_NO_TOKEN: attach-token expects a token string')
	}
	if token == '' {
		return mk_err(session_err_no_token, 'E_SESSION_NO_TOKEN: empty token')
	}
	cfg := session_opts(args[1])
	allow_insecure := session_opt_bool(cfg, 'allow-insecure', false)
	mut channel := 'cx'
	mut client_id := ''
	mut tls_attested := allow_insecure
	if args.len > 2 {
		cl := session_opts(args[2])
		channel = session_opt_str(cl, 'channel', 'cx')
		client_id = session_opt_str(cl, 'id', '')
		if session_opt_bool(cl, 'tls', false) {
			tls_attested = true
		}
	}
	if !tls_attested {
		return mk_err(session_err_insecure_transport, 'E_SESSION_INSECURE_TRANSPORT: attach-token requires a TLS attestation (allow-insecure or $client.tls)')
	}
	return session_attach_pipeline(token, cfg, 'bearer', channel, client_id, false)
}

// attach-did $did $challenge $sig $cfg $client? — establish a (principal,
// tenant) session by DECENTRALIZED proof-of-control (xap.md R9 / §22.1): the
// client proves it controls the key behind `did` by signing a server-issued
// challenge. Identity is the DID; authority (a VC) is consumed by the PEP
// separately (R9 — DID/VC is the authority-basis transport, not enforcement).
// Mirrors attach-token's posture: TLS-attested, fail-closed, capability-free.
// `cfg` supplies `tenant` (required) and may carry a `vc` (+ `now`, `revoked`)
// that MUST verify valid; the cascade stays identity-agnostic (cx-private#43).
fn session_attach_did_impl(args []cx.Node) cx.Node {
	if args.len < 4 {
		return mk_err(session_err_principal_unresolved, 'E_SESSION_NO_PRINCIPAL: attach-did expects (did, challenge, sig, cfg)')
	}
	did := session_arg_str(args[0]) or {
		return mk_err(session_err_principal_unresolved, 'E_SESSION_NO_PRINCIPAL: attach-did expects a DID string')
	}
	challenge := arg_bytes(args[1]) or {
		return mk_err(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: attach-did challenge must be bytes')
	}
	sig := arg_bytes(args[2]) or {
		return mk_err(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: attach-did signature must be bytes')
	}
	cfg := session_opts(args[3])
	allow_insecure := session_opt_bool(cfg, 'allow-insecure', false)
	mut channel := 'cx'
	mut client_id := ''
	mut tls_attested := allow_insecure
	if args.len > 4 {
		cl := session_opts(args[4])
		channel = session_opt_str(cl, 'channel', 'cx')
		client_id = session_opt_str(cl, 'id', '')
		if session_opt_bool(cl, 'tls', false) {
			tls_attested = true
		}
	}
	if !tls_attested {
		return mk_err(session_err_insecure_transport, 'E_SESSION_INSECURE_TRANSPORT: attach-did requires a TLS attestation (allow-insecure or \$client.tls)')
	}
	// (verify) — proof of DID key control, delegated to cx-stdlib/did
	// (did:key offline). FAIL-CLOSED: any ambiguity rejects (§2.2).
	key := did_key_bytes(did) or {
		return mk_err(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: attach-did cannot recover key for ${did}: ${err.msg()}')
	}
	if sig.len != 64 {
		return mk_err(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: attach-did signature must be 64 bytes')
	}
	ok := ed25519.verify(ed25519.PublicKey(key), challenge, sig) or {
		return mk_err(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: attach-did proof-of-control failed')
	}
	if !ok {
		return mk_err(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: attach-did proof-of-control did not verify')
	}
	// (optional VC) — if cfg carries a credential, it MUST verify valid.
	if vc_node := session_opt_node(cfg, 'vc') {
		now_node := session_opt_node(cfg, 'now') or { session_str('') }
		mut vargs := [vc_node, now_node]
		if r := session_opt_node(cfg, 'revoked') {
			vargs << cx.mk_map([session_kv('revoked', r)])
		}
		verdict := vc_do_verify(vargs)
		status := if verdict.is_element() { (verdict.element()).attr('status') } else { '' }
		if status != 'valid' {
			return session_err_with_cause(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: attach-did credential is not valid (status=${status})',
				verdict)
		}
	}
	tenant := session_opt_str(cfg, 'tenant', '')
	if tenant == '' {
		return mk_err(session_err_tenant_unresolved, 'E_SESSION_NO_TENANT: attach-did cfg has no `tenant`')
	}
	// (map) — the DID is the principal; build a verified claim-set the shared
	// establishment maps via sub/tid (§2.3).
	claims := cx.Element{
		name:  'claims'
		attrs: [
			cx.Attribute{
				name:  'sub'
				value: cx.sv_of(did)
			},
			cx.Attribute{
				name:  'tid'
				value: cx.sv_of(tenant)
			},
		]
	}
	return session_establish_from_verified(cx.mk_element(claims), cfg, 'did', channel, client_id,
		false, '')
}

// attach-saml $xml $keys $cfg $client? — the FIFTH attach transport
// (#1360, RULED: 1360-b): a SAML SP login. An enterprise IdP that speaks
// only SAML ends its flow with a signed ASSERTION, not a JWT, and before
// this there was no path from one to a session principal at all.
//
// Verification is IN-PATH and fail-closed, exactly as attach-token's is:
// saml:verify -> assertion -> validate -> claims -> map-claims -> bind ->
// mirror-attach, refusing at the FIRST fault and minting nothing. What it
// does NOT do is trust a caller-supplied claim set — that would be the one
// entry point a fabricated [claims] could walk through, which is why
// `attach-claims` was refused (§2.2, ledger 1360).
//
// A saml refusal is WRAPPED as the session band's verification-failure
// code CXER4801, carrying the saml fault VERBATIM in [cause] with its own
// CXER54xx code and message intact — exactly the shape attach-token gives a
// crypto jwt-verify fault (§2.6). That parity is the point (RULED: 1360-b,
// clarified 2026-09-08 16:00 ET): a client of the session surface catches
// ONE refusal band across all five attach paths and never has to know which
// IdP format was behind the token, while the specific cause stays fully
// visible one level down for the operator. Faults arising in session's own
// half — insecure transport, unresolved tenant or principal — carry their
// own CXER48xx. Replay defense (saml.md §9) stays the deployment's.
//
// CLOCK SKEW, by contrast, is NOT the deployment's to rediscover here
// (RULED: 1398-a): session.md §3.1's `leeway` default reaches this path too
// — see the injection at the `saml` opts map below.
//
// STRICT, WITH NO OPT-OUT (RULED: 1397-a). This path REFUSES an
// under-configured `cfg.saml` before it runs anything (CXER4813 below), and
// always hands the verbs `strict: true`, under which the saml module refuses
// a document shape that leaves a supplied or required check unrunnable
// rather than skipping it. The pure verbs keep the opts-gated rule: lenient
// composition stays available to a caller that is not establishing a login.
fn session_attach_saml_impl(args []cx.Node) cx.Node {
	if args.len < 3 {
		return mk_err(session_err_principal_unresolved, 'E_SESSION_NO_PRINCIPAL: attach-saml expects (xml, keys, cfg)')
	}
	xml := session_arg_str(args[0]) or {
		return mk_err(session_err_no_token, 'E_SESSION_NO_TOKEN: attach-saml expects the SAML response/assertion XML as a string')
	}
	if xml == '' {
		return mk_err(session_err_no_token, 'E_SESSION_NO_TOKEN: attach-saml was handed an empty document')
	}
	keys := args[1]
	cfg := session_opts(args[2])
	allow_insecure := session_opt_bool(cfg, 'allow-insecure', false)
	mut channel := 'cx'
	mut client_id := ''
	mut tls_attested := allow_insecure
	if args.len > 3 {
		cl := session_opts(args[3])
		channel = session_opt_str(cl, 'channel', 'cx')
		client_id = session_opt_str(cl, 'id', '')
		if session_opt_bool(cl, 'tls', false) {
			tls_attested = true
		}
	}
	if !tls_attested {
		return mk_err(session_err_insecure_transport, 'E_SESSION_INSECURE_TRANSPORT: attach-saml requires a TLS attestation (allow-insecure or \$client.tls)')
	}
	// cfg.saml carries what the saml verbs need and whose SEMANTICS session
	// does not interpret: `now` (validate reads no clock of its own),
	// `issuer`, `audience`, `recipient`, `in-response-to`, `destination`,
	// and `attrs` for the claim projection (RULED: 1360-b). Passing the
	// SAME map to each verb is deliberate — each reads only the keys it
	// names, so a deployment configures the login once instead of three
	// times in three shapes.
	//
	// ONE key session DOES supply: `leeway` (RULED: 1398-a). §3.1 pins a
	// 60s clock-skew default and a deployment configures ONE login, so the
	// top-level `leeway` — or the documented default when there is none —
	// reaches whichever verifier the attach path uses: here validate's
	// Conditions / SubjectConfirmationData window, not only jwt-verify's
	// exp/nbf. Zero tolerance on an enterprise IdP's NotOnOrAfter under
	// ordinary NTP drift is the intermittent-login class #1398 exists to
	// remove. 1360-b keeps session out of SAML SEMANTICS; a skew default
	// is session's own product-surface knob on the other path already.
	// An explicit cfg.saml.leeway — `0` INCLUDED — is left exactly as
	// written: the default fills an ABSENT key and never overrides a
	// deployment's choice, and the inner key beats the outer one.
	// The pure verbs keep their own 0 (saml.md §4.5): a primitive must not
	// invent tolerance its caller did not ask for; a product surface must.
	sopts_given := session_opt_node(cfg, 'saml') or { cx.mk_map([]cx.MapEntry{}) }
	sgiven := session_opts(sopts_given)
	// ── the login envelope, checked BEFORE the pipeline (RULED: 1397-a) ──
	//
	// A `cfg.saml` naming only `now` and `audience` used to mint a session
	// whose Recipient, Issuer and request binding nothing ever checked: the
	// saml verbs check an option the caller NAMES, so the option nobody
	// names is the check nobody runs, and the login is green. That is the
	// defect #1397 measured, and its fault lies with the CALLER, not with
	// the document — so it is session's own CXER4813 and is deliberately NOT
	// wrapped as CXER4801, which means "the presented token failed its
	// verification" and would send an operator to read the IdP's logs.
	//
	// Every missing key is named AT ONCE: an operator who fixes one and
	// re-posts the login must not discover the next one the same way.
	//
	// `destination` is NOT required (most IdPs sign the Assertion only, and
	// Destination lives on the Response) and `Status` stays unread — both
	// §2.2 / saml.md §4.2. `in-response-to` may be answered by an explicit
	// `idp-initiated: true`, because the unsolicited login is a real
	// deployment; explicit, because the DEFAULT has to be the shape that
	// binds the response to a request this SP actually made.
	mut missing := []string{}
	for key in ['issuer', 'audience', 'recipient'] {
		if session_opt_str(sgiven, key, '') == '' {
			missing << key
		}
	}
	if 'now' !in sgiven {
		missing << 'now'
	}
	if !session_opt_bool(sgiven, 'idp-initiated', false)
		&& session_opt_str(sgiven, 'in-response-to', '') == '' {
		missing << 'in-response-to (or an explicit `idp-initiated: true`)'
	}
	if missing.len > 0 {
		return mk_err(session_err_attach_underspecified, 'E_SESSION_ATTACH_UNDERSPECIFIED: attach-saml is strict with no opt-out and cfg.saml names no ${missing.join(', ')} — a login configured with less mints a session nothing checked (session.md §2.2/§3.1)')
	}
	// `strict: true` ALWAYS, overriding whatever the caller wrote: the pure
	// verbs keep the opts-gated rule for lenient composition, and a LOGIN has
	// no honest use for lenient. An opt-out here would be the fail-open knob
	// on a product surface, one line from an operator during an outage —
	// refused as fork (c) of the ruling.
	mut sitems := []cx.MapEntry{}
	for e in sopts_given.map_entries() {
		if !e.is_decl() && e.key_str() == 'strict' {
			continue
		}
		sitems << e
	}
	if 'leeway' !in sgiven {
		sitems << session_kv('leeway', session_leeway_node(cfg))
	}
	sitems << session_kv('strict', cx.mk_bool(true))
	sopts := cx.mk_map(sitems)
	// Record the tolerance ACTUALLY in force on the session record, exactly
	// as the JWT paths do — read back off the map handed to validate, so an
	// inner `leeway` that beat the outer one is the number #1405's replay
	// window arithmetic reads (the ruling's rider).
	mut ecfg := cfg.clone()
	ecfg['leeway'] = cx.mk_int(crypto_jwt_leeway_secs(session_opts(sopts)))

	// (verify) — signature, reference and algorithm, over the octets.
	verified := saml_verify_verb([cx.mk_string(xml), keys, sopts])
	if is_err_value(verified) {
		// FAIL-CLOSED: wrap the verbatim saml fault as a child (§2.6).
		return session_err_with_cause(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: SAML response failed saml verify',
			verified)
	}
	// (assertion) — the single Assertion the verified subtree carries.
	assertion := saml_assertion_verb([verified, sopts])
	if is_err_value(assertion) {
		return session_err_with_cause(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: SAML response failed saml assertion',
			assertion)
	}
	// (validate) — conditions, audience, subject confirmation. This is the
	// step that refuses an expired NotOnOrAfter and a mismatched Audience,
	// and it is why attach-saml cannot be reduced to a claims projection.
	validated := saml_validate_verb([assertion, sopts])
	if is_err_value(validated) {
		return session_err_with_cause(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: SAML response failed saml validate',
			validated)
	}
	// (claims) — the projection onto the very shape jwt-verify yields, so
	// the shared establishment tail below is the same code the bearer path
	// runs (RULED: 1360-a).
	claims := saml_claims_verb([validated, sopts])
	if is_err_value(claims) {
		return session_err_with_cause(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: SAML response failed saml claims',
			claims)
	}
	// (replay) — the assertion's own @ID, projected as `jti` by
	// `saml:claims` (RULED: 1405-a). A signed assertion inside its validity
	// window is a bearer credential: an attacker who captured one POST can
	// replay it until `NotOnOrAfter` unless something REMEMBERS it. The
	// table is session's, in the same store seam the sessions live in, and
	// it is ON by default — the check runs here, AFTER the document proved
	// itself and BEFORE anything binds, so a replayed assertion mints
	// nothing. The refusal is CXER4814 and carries no `[cause]`: the
	// document is valid; the presentation is not.
	if e := session_replay_check(session_claim_str(claims, 'jti') or { '' }, session_claims_exp(claims),
		ecfg)
	{
		return e
	}
	// (map -> bind -> mirror-attach) — session's own half. cfg.tenant-claim
	// and cfg.principal-claim keep their meaning; a SAML deployment points
	// tenant-claim at whatever claim `saml.attrs` mapped the tenant into.
	// The token fingerprint index is bearer-only, so '' is passed.
	return session_establish_from_verified(claims, ecfg, 'saml', channel, client_id,
		false, '')
}

// attach-oidc $config $request $callback $client-auth $now $cfg $client? —
// the SIXTH attach transport (#1394, RULED: 1394-a rider 2): an OpenID
// Connect relying party's callback.
//
// An OIDC callback arrives carrying an authorization CODE, not a token.
// Redeeming it is a round trip to the provider's token endpoint, and the ID
// token that comes back must be validated in full — issuer, audience, azp,
// the nonce binding, at_hash, auth_time — before anything is bound. So this
// path runs `oidc:complete` IN-PATH, exactly as attach-saml runs the saml
// pipeline in-path, then `oidc:claims`, then the IDENTICAL mapping, binding
// and mirror-attach every other path runs (§2.3, §2.7).
//
// N-SESSION-1 is the reason it lives HERE rather than in the route that
// mounts it. If `cx-platform/sso` called `oidc:complete` itself and then handed
// the claims to some `attach-claims`, that verb would be the one entry point
// a fabricated claim set walks through — which is exactly why `attach-claims`
// was refused at #1360 and is still not introduced.
//
// An oidc fault is WRAPPED as the session band's CXER4801 carrying the
// CXER5300…CXER5399 verbatim in [cause], the same shape attach-token gives a
// crypto jwt-verify fault and attach-saml gives a CXER54xx, so a client of
// this surface catches ONE band across all six paths. The `state` mismatch a
// forged callback produces is refused by `complete` BEFORE the code is spent
// (CXER5305) and arrives here wrapped like any other.
//
// It answers [oidc-attached [session …] [tokens …]] — the attach-xsp shape
// (§2.10), because the caller needs BOTH halves: the session to set a cookie
// from, and the tokens, whose `refresh` is what RFC 7009 revocation revokes
// at logout. Returning only the session would have made the revocation
// unimplementable without a second round trip.
fn session_attach_oidc_impl(args []cx.Node) cx.Node {
	if args.len < 5 {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: attach-oidc expects (config, request, callback, client-auth, now, cfg)')
	}
	cfg := if args.len > 5 { session_opts(args[5]) } else { map[string]cx.Node{} }
	allow_insecure := session_opt_bool(cfg, 'allow-insecure', false)
	mut channel := 'http'
	mut client_id := ''
	mut tls_attested := allow_insecure
	if args.len > 6 {
		cl := session_opts(args[6])
		channel = session_opt_str(cl, 'channel', 'http')
		client_id = session_opt_str(cl, 'id', '')
		if session_opt_bool(cl, 'tls', false) {
			tls_attested = true
		}
	}
	if !tls_attested {
		return mk_err(session_err_insecure_transport, 'E_SESSION_INSECURE_TRANSPORT: attach-oidc requires a TLS attestation (allow-insecure or \$client.tls)')
	}
	// (complete) — the token exchange AND the full ID-token validation, in
	// one call, refusing at the first fault and minting nothing.
	tokens := oidc_complete([args[0], args[1], args[2], args[3], args[4]])
	if is_err_value(tokens) {
		return session_err_with_cause(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: the OIDC callback did not complete',
			tokens)
	}
	// (claims) — the verified claim-set crypto:jwt-verify yielded, unchanged,
	// so the shared establishment tail below is the same code the bearer path
	// runs.
	claims := oidc_claims(tokens)
	if is_err_value(claims) {
		return session_err_with_cause(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: the OIDC token response carried no verified claim-set',
			claims)
	}
	// (replay) — the ID token's own `jti`, presented to the SAME table
	// `attach-saml` presents the assertion's `@ID` to (RULED: 1405-a). An ID
	// token is a bearer credential inside its validity window exactly as an
	// assertion is: an attacker who captured one authorization response can
	// make the presentation again unless something REMEMBERS it. The check
	// runs HERE, after the token proved itself and BEFORE anything binds, so
	// a replayed callback mints nothing. An ID token carrying no `jti` — the
	// claim is OPTIONAL in OpenID Connect Core — records nothing and is not
	// refused: the pending table's single-use `state` take is the defense on
	// that path, and inventing an identifier would be inventing a fact.
	if e := session_replay_check(session_claim_str(claims, 'jti') or { '' }, session_claims_exp(claims),
		cfg)
	{
		return e
	}
	// (map -> bind -> mirror-attach) — session's own half. `cookie` is the
	// recorded transport because an OIDC login ends at a redirect the browser
	// follows, and the credential it carries from there on is the session
	// cookie; the CSRF synchronizer is issued with it for the same reason.
	established := session_establish_from_verified(claims, cfg, 'cookie', channel,
		client_id, true, '')
	if is_err_value(established) {
		return established
	}
	return cx.mk_element(cx.Element{
		name:  'oidc-attached'
		items: [established, tokens]
	})
}

// attach-xsp $m1 $m2 $m3 $cfg $client? — establish a (principal, tenant)
// session from a COMPLETED XSP-AUTH handshake (xap_identity_model §4). The
// responder holds M1/M2 and has received M3; this verifies the handshake
// (delegating every crypto check to the xsp-auth calculus — the SAME
// verification auth-confirm runs, no second implementation), extracts the
// PROVEN principal (the authenticated initiator DID, or the deployment's
// anonymous-floor principal for an anonymous peer, §4.7), honors the M3 attach
// selector (§4.9), establishes the session, and returns
// [xsp-attached [session …] [confirm <M4>]] — the caller sends `confirm` as
// M4 and holds `session` locally. N-IDENT-1: no session binds without proof.
pub fn session_attach_xsp_impl(args []cx.Node) cx.Node {
	if args.len < 4 {
		return mk_err(session_err_principal_unresolved, 'E_SESSION_NO_PRINCIPAL: attach-xsp expects (m1, m2, m3, cfg)')
	}
	m1 := args[0]
	m2 := args[1]
	m3 := args[2]
	cfg := session_opts(args[3])
	mut channel := 'cx'
	mut client_id := ''
	if args.len > 4 {
		cl := session_opts(args[4])
		channel = session_opt_str(cl, 'channel', 'cx')
		client_id = session_opt_str(cl, 'id', '')
	}
	// (verify) — run the full §4 verification via the xsp-auth calculus.
	// auth-confirm returns M4 on success (empty session) or the exact
	// CXER-XSP-AUTH-* failure value; either propagates verbatim (fail-closed).
	mut confirm_opts := []cx.MapEntry{}
	if n := cfg['eph-priv'] {
		confirm_opts << session_kv_attr_map('eph-priv', n)
	}
	if n := cfg['initiator-key'] {
		confirm_opts << session_kv_attr_map('initiator-key', n)
	}
	if n := cfg['require-mutual'] {
		confirm_opts << session_kv_attr_map('require-mutual', n)
	}
	opts_map := cx.mk_map(confirm_opts)
	m4 := xsp_auth_stdlib_builtin('xsp-auth-confirm', [m1, m2, m3, opts_map]) or {
		return mk_err(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: attach-xsp handshake did not verify')
	}
	if is_err_value(m4) {
		return m4 // the CXER-XSP-AUTH-* value, verbatim
	}
	if !m1.is_element() || !m3.is_element() {
		return mk_err(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: attach-xsp M1/M3 must be elements')
	}
	m1e := m1.element()
	m3e := m3.element()
	// (principal) — the AUTHENTICATED initiator DID, or the anonymous floor.
	mut principal := xsp_auth_child_text(m1e, 'initiator') or { '' }
	if principal == '' {
		principal = session_opt_str(cfg, 'anonymous-floor', '')
		if principal == '' {
			return mk_err(session_err_principal_unresolved, 'E_SESSION_NO_PRINCIPAL: anonymous peer and no `anonymous-floor` principal in cfg (§4.7)')
		}
	}
	// (tenant + selector) — from the M3 attach payload, cfg tenant overrides.
	// Read child-OR-attr: an EMPTY [attach] (sole-store shorthand) ATOMIZES
	// to `attach=null` through the data-bin frame carriage (the W2 rule's
	// degenerate case) — the attr form carries no tenant/selector, which is
	// exactly the shorthand's meaning (the listener resolved the sole mount
	// and passes it as cfg tenant).
	attach := xsp_auth_child(m3e, 'attach') or {
		mut atomized := false
		for a in m3e.attrs {
			if a.name == 'attach' {
				atomized = true
			}
		}
		if !atomized {
			return mk_err(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: attach-xsp M3 has no [attach …]')
		}
		cx.Element{
			name: 'attach'
		}
	}
	mut tenant := session_opt_str(cfg, 'tenant', '')
	if tenant == '' {
		tenant = xsp_auth_child_text(attach, 'tenant') or { '' }
	}
	if tenant == '' {
		return mk_err(session_err_tenant_unresolved, 'E_SESSION_NO_TENANT: attach-xsp has no tenant (cfg or M3 [attach [tenant …]])')
	}
	sel, sel_name := session_xsp_selector(attach)
	// (map) — DID is the principal; build the verified claim-set the shared
	// establishment consumes (§2.3), exactly as attach-did does.
	claims := cx.Element{
		name:  'claims'
		attrs: [
			cx.Attribute{
				name:  'sub'
				value: cx.sv_of(principal)
			},
			cx.Attribute{
				name:  'tid'
				value: cx.sv_of(tenant)
			},
		]
	}
	mut ecfg := cfg.clone()
	ecfg['tenant'] = session_str(tenant)
	established := session_establish_selected(cx.mk_element(claims), ecfg, 'xsp', channel,
		client_id, sel, sel_name)
	if is_err_value(established) {
		return established
	}
	// (M4) — splice the established session into the confirm reply so the peer
	// learns its bound session id/principal. M4 rides inside a [confirm …]
	// wrapper (a hyphenless child name, so `$res/confirm` selects cleanly —
	// the `xsp-auth` message name would read as subtraction in a path step).
	confirm := session_splice_session(m4, established)
	return cx.mk_element(cx.Element{
		name:  'xsp-attached'
		items: [
			established,
			cx.mk_element(cx.Element{
				name:  'confirm'
				items: [confirm]
			}),
		]
	})
}

// session_xsp_selector reads the §4.9 selector from an M3 [attach [session …]].
// mirror (default) | new [name=…] | id=… | name=… — expressed as a leading
// bareword (mirror|new) plus optional id/name fields.
fn session_xsp_selector(attach cx.Element) (string, string) {
	sess := xsp_auth_child(attach, 'session') or { return 'mirror', '' }
	mut word := ''
	for it in sess.items {
		if it.is_text_node() {
			word = it.text_node().value.trim_space()
			break
		} else if it.is_scalar_node() {
			word = cx.scalar_value_str_public(it.scalar_node().value).trim_space()
			break
		}
	}
	id_val := xsp_auth_child_text(sess, 'id') or { '' }
	name_val := xsp_auth_child_text(sess, 'name') or { '' }
	if id_val != '' {
		return 'id', id_val
	}
	if word == 'new' {
		return 'new', name_val
	}
	if name_val != '' {
		return 'name', name_val
	}
	return 'mirror', ''
}

// session_kv_attr_map wraps a value as a single-key map entry for opts assembly.
fn session_kv_attr_map(name string, v cx.Node) cx.MapEntry {
	return session_kv(name, v)
}

// session_splice_session returns M4 with its [session] child replaced by `sess`.
fn session_splice_session(m4 cx.Node, sess cx.Node) cx.Node {
	if !m4.is_element() {
		return m4
	}
	e := m4.element()
	mut items := []cx.Node{}
	mut replaced := false
	for it in e.items {
		if it.is_element() && it.element().name == 'session' {
			items << sess
			replaced = true
		} else {
			items << it
		}
	}
	if !replaced {
		items << sess
	}
	return cx.mk_element(cx.Element{
		name:  e.name
		attrs: e.attrs
		items: items
	})
}

// attach-guest $req $cfg — the FOURTH attach transport (GA-1 / #857): a
// session-establishing act for the principal that proves NOTHING — the
// deployment's anonymous floor (xap_identity_model §4.7). It mints the SAME
// [session] value through the SAME cookie adapter as attach-cookie (same
// HttpOnly/Secure/SameSite posture and CXER4810/4811 refusals, same
// per-session CSRF synchronizer, same attached|detached|expired states) and
// registers it, so of/from-cookie/by-id resolve it like any other.
//   - POLICY GATE FIRST: cfg `anonymous-floor` names the floor principal;
//     its presence IS the deployment's policy admission (mirroring
//     attach-xsp's cfg). Absent → CXER4812 E_SESSION_ANONYMOUS_REFUSED, the
//     production-default common case (§4.7: policy either refuses or maps
//     to the floor). cfg `tenant` is required (a real (principal, tenant)
//     the PEP gates like any other — no anonymous commit by default).
//   - PER-VISITOR INDEPENDENCE: every guest attach mints an INDEPENDENT
//     session. N visitors share one floor subject but never one session —
//     no by_subject write, no mirror, never the floor's "default" session.
//   - IDEMPOTENT over a live guest cookie for the same (floor, tenant); a
//     live PROVEN cookie session refuses (GA-1a — no downgrade, the binding
//     is immutable). The anonymous→proven remint lives in
//     session_rebind_guard (the proven attach retires the guest id).
fn session_attach_guest_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(session_err_anonymous_refused, 'E_SESSION_ANONYMOUS_REFUSED: attach-guest expects (req, cfg)')
	}
	req := args[0]
	cfg := session_opts(args[1])
	// (policy) — refusal is the common case (§4.7, GA-1 property 3).
	floor := session_opt_str(cfg, 'anonymous-floor', '')
	if floor == '' {
		return mk_err(session_err_anonymous_refused, 'E_SESSION_ANONYMOUS_REFUSED: the deployment attach policy does not admit an anonymous floor — no `anonymous-floor` principal in cfg (xap_identity_model §4.7; refusing is the production default)')
	}
	tenant := session_opt_str(cfg, 'tenant', '')
	if tenant == '' {
		return mk_err(session_err_tenant_unresolved, 'E_SESSION_TENANT_UNRESOLVED: attach-guest cfg has no `tenant` (the floor is a real (principal, tenant), §4.7)')
	}
	// (transport) — the guest credential IS the cookie, so the cookie-side
	// TLS bright line applies (§2.8.3), plus the up-front flag refusals.
	allow_insecure := session_opt_bool(cfg, 'allow-insecure', false)
	if !session_request_is_tls(req) && !allow_insecure {
		return mk_err(session_err_cookie_insecure, 'E_SESSION_COOKIE_INSECURE_CONTEXT: cannot issue a Secure guest session cookie over a non-TLS request')
	}
	if e := session_cookie_flags_ok(cfg) {
		return e
	}
	// (existing cookie) — idempotence / no-downgrade (GA-1a).
	cookie_name := session_opt_str(cfg, 'cookie-name', '__Host-cxsid')
	mut cid := session_read_cookie(req, cookie_name)
	if cid == '' && cookie_name == '__Host-cxsid' {
		cid = session_read_cookie(req, 'cxsid')
	}
	if cid != '' {
		if rec := session_rec_by_id_any(cid, cfg) {
			if !rec.guest {
				return mk_err(session_err_rebind_refused, 'E_SESSION_REBIND_REFUSED: the request already carries a live proven session — attach-guest never downgrades an authenticated binding (§4.2)')
			}
			if rec.principal_id == floor && rec.tenant_id == tenant {
				// the visitor already holds a live guest session: return it
				// (resolve, not a second mint — the basket survives).
				return session_seq([session_materialize(rec),
					session_set_cookie_directive(rec, cfg)])
			}
			return mk_err(session_err_rebind_refused, 'E_SESSION_REBIND_REFUSED: the request carries a live guest session bound to a different (principal, tenant) — the binding is immutable (§4.2)')
		}
	}
	// (mint) — an independent per-visitor session at the floor, with the
	// claim-set shape the shared machinery reads (sub/tid, as attach-did).
	now_marker := session_opt_str(cfg, 'now', '')
	claims := cx.Element{
		name:  'claims'
		attrs: [
			cx.Attribute{
				name:  'sub'
				value: cx.sv_of(floor)
			},
			cx.Attribute{
				name:  'tid'
				value: cx.sv_of(tenant)
			},
		]
	}
	st, sterr := session_store_of(cfg)
	if e := sterr {
		return e
	}
	sid := session_mint_id()
	client_id := session_mint_client_id()
	mut rec := &SessionRecord{
		id:           sid
		state:        'attached'
		principal_id: floor
		tenant_id:    tenant
		guest:        true
		established:  now_marker
		created_secs: session_cfg_now_secs(cfg)
		seen_secs:    session_cfg_now_secs(cfg)
		now_secs:     session_cfg_now_secs(cfg)
		claims:       cx.mk_element(claims)
		csrf_token:   session_mint_csrf()
		clients:      [
			SessionClient{
				id:          client_id
				channel:     'http'
				via:         'guest'
				attached_at: now_marker
				last_seen:   now_marker
			},
		]
	}
	if e := st.save(rec) {
		return e
	}
	if e := st.set_ref(session_client_alias(client_id), tenant, sid) {
		return e
	}
	// NO subject/… alias write: guest sessions never mirror (per-visitor
	// independence) and never become the floor subject's default session.
	// §2.14 — but they DO count against the bound, and they are the shape
	// that reaches it first: one visitor, many browsers, no login.
	session_enforce_bound(st, cfg, tenant, floor, sid)
	return session_seq([session_materialize(rec), session_set_cookie_directive(rec, cfg)])
}

// present-vc $session $vc $opts? — the identity→authority bridge
// (xap_identity_model §5): verify a presented VC and, if it binds to THIS
// session, yield its §22.2 [delegation …] ready for authz:delegate — the PEP
// (authz:check) stays unchanged (R9). Enforced here, in order:
//   (1) the VC subject (its holder) MUST be the session principal, byte-equal
//       — the handshake (§4) IS the proof of possession, so no separate holder
//       challenge is needed and there are NO bearer credentials (§5.1). A VC
//       whose subject is any other DID → CXER-XSP-AUTH-SUBJECT.
//   (2) the VC verifies valid at opts.now against opts.revoked (vc:verify —
//       signature, validity window, non-revocation, §5.2/§5.4). Any non-valid
//       status is a fault carrying that status.
//   (3) the delegation's tenant MUST equal the session tenant — a cross-tenant
//       grant is a fault (CXER4805), never silently inert (§5.3).
// Returns the verified [delegation …] (unchanged, for authz:delegate). An
// unresolvable capability inside it is NOT rejected here: it simply never
// matches a PEP check (inert, §5.3) — the authz layer's natural behavior.
const session_err_vc_subject = 'cx-err:CXER-XSP-AUTH-SUBJECT'

fn session_present_vc_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: present-vc expects (session, vc, opts?)')
	}
	sess := session_session_element(args[0]) or {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: present-vc expects a [session] value')
	}
	vc_node := args[1]
	if !vc_node.is_element() {
		return mk_err(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: present-vc expects a [vc …] element')
	}
	vc_el := vc_node.element()
	opts := if args.len > 2 { session_opts(args[2]) } else { map[string]cx.Node{} }
	// session principal + tenant from the materialized [principal id=… [tenant id=…]].
	mut principal := ''
	mut tenant := ''
	for it in sess.items {
		if it.is_element() && it.element().name == 'principal' {
			principal = it.element().attr('id')
			for t in it.element().items {
				if t.is_element() && t.element().name == 'tenant' {
					tenant = t.element().attr('id')
				}
			}
		}
	}
	if principal == '' {
		return mk_err(session_err_principal_unresolved, 'E_SESSION_NO_PRINCIPAL: present-vc session has no principal')
	}
	// (1) subject binding — the handshake is the proof of possession (§5.1).
	subject := vc_child_text(vc_el, 'subject') or {
		return mk_err(session_err_vc_subject, 'CXER-XSP-AUTH-SUBJECT: VC has no subject')
	}
	if subject != principal {
		return mk_err(session_err_vc_subject, 'CXER-XSP-AUTH-SUBJECT: VC subject "${subject}" ≠ session principal "${principal}" (§5.1 — no bearer credentials)')
	}
	// (2) verify valid (signature + window + non-revocation, §5.2/§5.4).
	now_node := opts['now'] or { session_str('') }
	mut vargs := [vc_node, now_node]
	if r := opts['revoked'] {
		vargs << cx.mk_map([session_kv('revoked', r)])
	}
	verdict := vc_do_verify(vargs)
	status := if verdict.is_element() { (verdict.element()).attr('status') } else { '' }
	if status != 'valid' {
		return session_err_with_cause(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: presented VC is not valid (status=${status})',
			verdict)
	}
	// (3) extract the [delegation] claim; its tenant must match the session's.
	claim := vc_find_child(vc_el, 'claim') or {
		return mk_err(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: VC has no [claim …]')
	}
	deleg := vc_find_child(claim, 'delegation') or {
		return mk_err(session_err_token_rejected, 'E_SESSION_TOKEN_REJECTED: VC claim is not a [delegation …]')
	}
	deleg_tenant := vc_child_text(deleg, 'tenant') or { '' }
	if deleg_tenant != '' && deleg_tenant != tenant {
		return mk_err(session_err_rebind_refused, 'E_SESSION_REBIND_REFUSED: delegation tenant "${deleg_tenant}" ≠ session tenant "${tenant}" (cross-tenant grant, §5.3)')
	}
	return cx.mk_element(deleg)
}

// detach $session — tears the WHOLE session down (terminal "detached",
// idempotent, §3.2). Releases server state; the clearing Set-Cookie is the
// caller's via clear-cookie / set-cookie on the detached value.
fn session_detach_impl(args []cx.Node) cx.Node {
	cfg := session_cfg_at(args, 1)
	if e := session_store_fault(cfg) {
		return e // §3.1 — the denial precedes the lookup, which cannot see past it
	}
	rec := session_lookup_rec(args[0], cfg) or {
		return session_null() // idempotent — already gone
	}
	st, sterr := session_store_of(cfg)
	if e := sterr {
		return e // §3.1 — never swallowed into "no session"
	}
	// drop releases the document AND every index entry pointing at it —
	// clients, the name, and the subject default only when it still points
	// at THIS session (a named/independent session need not be the default).
	st.drop(rec)
	return session_null()
}

// detach-client $session $client-id — removes ONE client; the session
// survives at zero clients (§2.7, N-SESSION-4). Unknown client → absence.
fn session_detach_client_impl(args []cx.Node) cx.Node {
	cfg := session_cfg_at(args, 2)
	if e := session_store_fault(cfg) {
		return e // §3.1 — the denial precedes the lookup, which cannot see past it
	}
	mut rec := session_lookup_rec(args[0], cfg) or { return session_absence() }
	client_id := session_arg_str(args[1]) or { return session_absence() }
	st, sterr := session_store_of(cfg)
	if e := sterr {
		return e // §3.1 — never swallowed into "no session"
	}
	mut found := false
	mut kept := []SessionClient{}
	for c in rec.clients {
		if c.id == client_id {
			found = true
			st.delete_alias(session_client_alias(c.id))
		} else {
			kept << c
		}
	}
	if !found {
		return session_absence() // idempotent removal
	}
	rec.clients = kept
	if e := st.save(rec) {
		return e
	}
	return session_materialize(rec)
}

// touch $session $client-id — refreshes a client's last-seen (heartbeat).
fn session_touch_impl(args []cx.Node) cx.Node {
	cfg := session_cfg_at(args, 2)
	if e := session_store_fault(cfg) {
		return e // §3.1 — the denial precedes the lookup, which cannot see past it
	}
	mut rec := session_lookup_rec(args[0], cfg) or { return session_absence() }
	client_id := session_arg_str(args[1]) or { return session_absence() }
	st, sterr := session_store_of(cfg)
	if e := sterr {
		return e // §3.1 — never swallowed into "no session"
	}
	mut found := false
	for mut c in rec.clients {
		if c.id == client_id {
			c.last_seen = 'touched'
			found = true
		}
	}
	if !found {
		return session_absence()
	}
	if e := st.save(rec) {
		return e
	}
	return session_materialize(rec)
}

// ── resolve (§3.3) ───────────────────────────────────────────────────
//
// of $req-or-conn — resolves the session for a request. Resolution is by
// the request's session reference: a cookie id (the §2.8 opaque-id path,
// shared with from-cookie), else the bearer token's verified subject. NO
// fault on a missing/bad token — absence (§2.5). The Bearer resolution
// mechanism is impl-internal (review-Q2 (a)): we match the live session by
// the bearer token's verified subject when a session exists, else absence.
pub fn session_of_impl(args []cx.Node) cx.Node {
	req := args[0]
	cfg := session_cfg_at(args, 1)
	if e := session_store_fault(cfg) {
		return e // §3.1 — never swallowed into "no session"
	}
	// cookie id first (the ambient-credential path).
	for cname in ['__Host-cxsid', 'cxsid'] {
		cid := session_read_cookie(req, cname)
		if cid != '' {
			if rec := session_rec_by_id(cid, cfg) {
				session_mark_seen(rec, cfg) // §2.13 — the internal touch
				return session_materialize(rec)
			}
		}
	}
	// bearer token: resolve to the live session ESTABLISHED with this exact
	// token (§3.3). `of` never verifies-to-establish; it only resolves — and
	// it must not trust an unverified token's claims (a forged token with a
	// known subject would otherwise resolve to that subject's session). So we
	// match by the token's one-way FINGERPRINT against the index attach
	// populated after a successful crypto verify: only the genuine,
	// already-verified token resolves; a forged/unknown token → absence. No
	// re-verify (of has no key) and no raw-token retention (§4.6).
	tok := session_read_bearer(req)
	if tok != '' {
		st, sterr := session_store_of(cfg)
		if sterr != none {
			return session_absence()
		}
		if tref := st.get_ref(session_token_alias(session_token_fp(tok))) {
			if rec := session_rec_by_id(tref.id, cfg) {
				session_mark_seen(rec, cfg) // §2.13 — the internal touch
				return session_materialize(rec)
			}
		}
	}
	return session_absence()
}

fn session_by_id_impl(args []cx.Node) cx.Node {
	id := session_arg_str(args[0]) or { return session_absence() }
	cfg := session_cfg_at(args, 1)
	if e := session_store_fault(cfg) {
		return e // §3.1 — never swallowed into "no session"
	}
	rec := session_rec_by_id(id, cfg) or { return session_absence() }
	return session_materialize(rec)
}

// list $principal $tenant — the #24 §4.9 multiplicity read: every live session
// this (principal, tenant) holds on this XAP, in id order, as a [sessions …]
// element (navigable via //session). Empty sequence if none. This is the
// enumeration a client uses to pick which session to mirror or open beside.
fn session_list_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return session_absence()
	}
	principal := session_arg_str(args[0]) or { return session_absence() }
	tenant := session_arg_str(args[1]) or { return session_absence() }
	cfg := session_cfg_at(args, 2)
	st, sterr := session_store_of(cfg)
	if e := sterr {
		return e // §3.1 — never swallowed into "no session"
	}
	// Enumerate the TENANT's partition only — `session/<tenant>/` — then
	// filter to the principal. The prefix scan IS the hard partition: a
	// tenant never names another tenant's keys (§9).
	prefix := 'session/${tenant}/'
	mut ids := []string{}
	for name in st.alias_names() {
		if !name.starts_with(prefix) {
			continue
		}
		ids << name[prefix.len..]
	}
	ids.sort()
	mut items := []cx.Node{}
	for id in ids {
		rec := st.load(tenant, id) or { continue }
		if rec.principal_id == principal && rec.state == 'attached' {
			items << session_materialize(rec)
		}
	}
	return cx.mk_element(cx.Element{
		name:  'sessions'
		items: items
	})
}

// by-name $principal $tenant $name — resolve a named independent session
// (#24 §4.9). Absence if none.
fn session_by_name_impl(args []cx.Node) cx.Node {
	if args.len < 3 {
		return session_absence()
	}
	principal := session_arg_str(args[0]) or { return session_absence() }
	tenant := session_arg_str(args[1]) or { return session_absence() }
	name := session_arg_str(args[2]) or { return session_absence() }
	cfg := session_cfg_at(args, 3)
	st, sterr := session_store_of(cfg)
	if e := sterr {
		return e // §3.1 — never swallowed into "no session"
	}
	nref := st.get_ref(session_name_alias(tenant, principal, name)) or { return session_absence() }
	if rec := st.load(tenant, nref.id) {
		return session_materialize(rec)
	}
	return session_absence()
}

fn session_by_client_impl(args []cx.Node) cx.Node {
	client_id := session_arg_str(args[0]) or { return session_absence() }
	cfg := session_cfg_at(args, 1)
	st, sterr := session_store_of(cfg)
	if e := sterr {
		return e // §3.1 — never swallowed into "no session"
	}
	cref := st.get_ref(session_client_alias(client_id)) or { return session_absence() }
	// A tenant-scoped reader never reaches another tenant's client (§9).
	scope := session_opt_str(cfg, 'tenant', '')
	if scope != '' && scope != cref.tenant {
		return session_absence()
	}
	rec := st.load(cref.tenant, cref.id) or { return session_absence() }
	if rec.state != 'attached' {
		return session_absence()
	}
	return session_materialize(rec)
}

// from-cookie $req $cfg — the cookie-transport resolver (§2.8.2).
fn session_from_cookie_impl(args []cx.Node) cx.Node {
	req := args[0]
	cfg := session_cfg_at(args, 1)
	if e := session_store_fault(cfg) {
		return e // §3.1 — never swallowed into "no session"
	}
	cookie_name := session_opt_str(cfg, 'cookie-name', '__Host-cxsid')
	cid := session_read_cookie(req, cookie_name)
	if cid == '' {
		// fall back to the plain name if the configured one missed.
		if cookie_name == '__Host-cxsid' {
			alt := session_read_cookie(req, 'cxsid')
			if alt != '' {
				if rec := session_rec_by_id(alt, cfg) {
					session_mark_seen(rec, cfg) // §2.13 — the internal touch
					return session_materialize(rec)
				}
			}
		}
		return session_absence()
	}
	rec := session_rec_by_id(cid, cfg) or { return session_absence() }
	session_mark_seen(rec, cfg) // §2.13 — the internal touch
	return session_materialize(rec)
}

// ── accessors (§3.4 — pure over a materialized [session]) ────────────
fn session_principal_impl(args []cx.Node) cx.Node {
	el := session_session_element(args[0]) or {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: principal expects a [session] value')
	}
	for it in el.items {
		if it.is_element() && it.element().name == 'principal' {
			return it
		}
	}
	return session_absence()
}

fn session_tenant_impl(args []cx.Node) cx.Node {
	el := session_session_element(args[0]) or {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: tenant expects a [session] value')
	}
	for it in el.items {
		if it.is_element() && it.element().name == 'principal' {
			for c in it.element().items {
				if c.is_element() && c.element().name == 'tenant' {
					return c
				}
			}
		}
	}
	return session_absence()
}

fn session_clients_impl(args []cx.Node) cx.Node {
	el := session_session_element(args[0]) or {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: clients expects a [session] value')
	}
	mut out := []cx.Node{}
	for it in el.items {
		if it.is_element() && it.element().name == 'clients' {
			for c in it.element().items {
				if c.is_element() && c.element().name == 'client' {
					out << c
				}
			}
		}
	}
	return session_seq(out)
}

// valid — true iff state="attached" AND the token window has not lapsed
// (§3.4). Total; never faults. Lazy expiry recheck against the captured
// `exp` and attach reference clock (§2.6/§4.3).
fn session_valid_impl(args []cx.Node) cx.Node {
	el := session_session_element(args[0]) or { return session_bool(false) }
	state := el.attr('state')
	if state != 'attached' {
		return session_bool(false)
	}
	// authoritative server-side recheck (lazy expiry) — the DOCUMENT, read
	// through the store on the call (RULED: 1395-a rider 5).
	if rec := session_lookup_rec(args[0], session_cfg_at(args, 1)) {
		if rec.state != 'attached' {
			return session_bool(false)
		}
		// `exp` + leeway, not `exp` alone. §3.4 defines `valid` as "re-checks
		// `exp` against the clock + `leeway`" (cross-referencing §2.6's
		// lapse transition). Without the captured leeway this recheck
		// CONTRADICTED the attach that produced the record: a token inside
		// the skew window attached with state="attached" and was reported
		// invalid by the very next call (#1398, measured).
		if rec.exp_secs > 0 && rec.now_secs > 0
			&& rec.now_secs > rec.exp_secs + rec.leeway_secs {
			return session_bool(false)
		}
	}
	return session_bool(true)
}

// claims — the verified claim-set captured at attach (read-only, §3.4).
fn session_claims_impl(args []cx.Node) cx.Node {
	rec := session_lookup_rec(args[0], session_cfg_at(args, 1)) or {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: claims expects a live [session]')
	}
	return rec.claims
}

// map-claims $claim-set $cfg — the standalone PURE mapping (§2.3/§3.4).
fn session_map_claims_impl(args []cx.Node) cx.Node {
	cfg := if args.len > 1 { session_opts(args[1]) } else { map[string]cx.Node{} }
	return session_map_claims(args[0], cfg)
}

// session_session_element returns the [session] Element off arg[0]. An op
// on a detached/expired session → CXER4804 is enforced by the caller (the
// materialized value carries state); accessors operate on the value.
fn session_session_element(arg cx.Node) ?cx.Element {
	if arg.is_element() && arg.element().name == 'session' {
		return *arg.element()
	}
	return none
}

// ── cookie + CSRF surface (§3.5) ─────────────────────────────────────
fn session_set_cookie_impl(args []cx.Node) cx.Node {
	cfg := session_cfg_at(args, 1)
	rec := session_lookup_rec(args[0], cfg) or {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: set-cookie expects a live [session]')
	}
	return session_set_cookie_directive(rec, cfg)
}

// clear-cookie $cfg — PURE; builds a clearing Set-Cookie from config only
// (§2.8.4 / §3.5).
fn session_clear_cookie_impl(args []cx.Node) cx.Node {
	cfg := if args.len > 0 { session_opts(args[0]) } else { map[string]cx.Node{} }
	return session_clear_cookie_directive(cfg)
}

// rotate $session — mints a NEW opaque id + fresh CSRF token, invalidates
// the old id, leaves (principal, tenant) UNCHANGED (§2.8.4). No-op on a
// Bearer-only session.
fn session_rotate_impl(args []cx.Node) cx.Node {
	cfg := session_cfg_at(args, 1)
	mut rec := session_lookup_rec(args[0], cfg) or {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: rotate expects a live [session]')
	}
	if session_via_of(rec) != 'cookie' {
		// Bearer-only session → no-op (§2.8.4).
		return session_materialize(rec)
	}
	st, sterr := session_store_of(cfg)
	if e := sterr {
		return e
	}
	old_id := rec.id
	old_tenant := rec.tenant_id
	rec.id = session_mint_id()
	rec.csrf_token = session_mint_csrf()
	if e := st.save(rec) {
		return e
	}
	// Repoint every index at the NEW id, then release the old document: the
	// old id must stop resolving (§2.8.4 fixation defense).
	for c in rec.clients {
		if e := st.set_ref(session_client_alias(c.id), rec.tenant_id, rec.id) {
			return e
		}
	}
	if rec.name != '' {
		if e := st.set_ref(session_name_alias(rec.tenant_id, rec.principal_id, rec.name),
			rec.tenant_id, rec.id)
		{
			return e
		}
	}
	if d := st.get_ref(session_subject_alias(rec.tenant_id, rec.principal_id)) {
		if d.id == old_id {
			if e := st.set_ref(session_subject_alias(rec.tenant_id, rec.principal_id),
				rec.tenant_id, rec.id)
			{
				return e
			}
		}
	}
	st.delete_alias(session_sid_key(old_id))
	st.delete_alias(session_doc_key(old_tenant, old_id))
	return session_materialize(rec)
}

// csrf-token $session — PURE read of the synchronizer token (§2.9). Absence
// for a Bearer-only session that minted none.
fn session_csrf_token_impl(args []cx.Node) cx.Node {
	el := session_session_element(args[0]) or {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: csrf-token expects a [session] value')
	}
	for it in el.items {
		if it.is_element() && it.element().name == 'csrf-token' && it.element().items.len > 0 {
			return it.element().items[0]
		}
	}
	return session_absence()
}

// csrf-verify $req $session $cfg — constant-time compare of the submitted
// CSRF token against the session-stored synchronizer token (§2.9). No-op
// PASS for a Bearer-authenticated session (N-SESSION-7). Missing → 4808;
// mismatch → 4809.
fn session_csrf_verify_impl(args []cx.Node) cx.Node {
	req := args[0]
	rec := session_lookup_rec(args[1], session_cfg_at(args, 2)) or {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: csrf-verify expects a live [session]')
	}
	// Bearer-authenticated session → no-op pass (keyed on `via`, never a
	// client flag, N-SESSION-7). A session with NO cookie client is
	// CSRF-exempt by credential shape.
	if session_via_of(rec) != 'cookie' {
		return session_materialize(rec)
	}
	csrf_header := if args.len > 2 {
		cfg := session_opts(args[2])
		session_opt_str(cfg, 'csrf-header', 'X-CSRF-Token')
	} else {
		'X-CSRF-Token'
	}
	submitted := session_read_header(req, csrf_header)
	if submitted == '' {
		return mk_err(session_err_csrf_missing, 'E_SESSION_CSRF_MISSING: cookie-authenticated state-changing intent carries no CSRF token')
	}
	// constant-time compare against the server-stored token (§2.9).
	if !crypto_ct_equal(submitted.bytes(), rec.csrf_token.bytes()) {
		return mk_err(session_err_csrf_mismatch, 'E_SESSION_CSRF_MISMATCH: submitted CSRF token does not match the session synchronizer token')
	}
	return session_materialize(rec)
}

// ── §3.2 reap — the sweep a deployment schedules (RULED: 1395-a rider 2) ──
//
// §4.3's "optional impl background sweep" never existed. It becomes a VERB:
// `reap $cfg $now` deletes every session document whose `exp + leeway < now`
// and every `pending/*` row past its TTL, answering the count of sessions
// reaped. Lazy expiry on access stays exactly as specified — the model is
// still correct with NO sweep at all; the sweep bounds the store's growth,
// which is what a durable table needs and an in-process map never did.
fn session_reap_now_secs(args []cx.Node, cfg map[string]cx.Node) i64 {
	if args.len > 1 {
		if dt := decode_datetime(args[1]) {
			return dt.instant_ns() / code.ns_per_s
		}
	}
	return session_cfg_now_secs(cfg)
}

fn session_reap_impl(args []cx.Node) cx.Node {
	cfg := if args.len > 0 {
		session_opts(args[0])
	} else {
		map[string]cx.Node{}
	}
	now := session_reap_now_secs(args, cfg)
	st, sterr := session_store_of(cfg)
	if e := sterr {
		return e
	}
	if now <= 0 {
		return cx.mk_int(i64(0)) // no clock, nothing can be judged expired
	}
	ttl := session_pending_ttl_secs(cfg)
	mut reaped := 0
	for name in st.alias_names() {
		if name.starts_with('session/') {
			rest := name['session/'.len..]
			slash := rest.index('/') or { continue }
			tenant := rest[..slash]
			id := rest[slash + 1..]
			rec := st.load(tenant, id) or { continue }
			// §2.13 — the sweep judges a session by the SAME earliest-of
			// rule every read applies, so a session the sweep leaves is
			// exactly one a read would still answer.
			if session_lapsed(rec, cfg) {
				st.drop(rec)
				reaped++
				continue
			}
			if rec.exp_secs > 0 && now > rec.exp_secs + rec.leeway_secs {
				st.drop(rec)
				reaped++
			}
			continue
		}
		// §3.2 — the replay table's rows go when the window they defend
		// has passed (RULED: 1405-a): a jti nobody may present again needs
		// no row, and a durable table that only grows is the thing the
		// sweep exists for.
		if name.starts_with('replay/') {
			h := st.get_alias(name) or { continue }
			doc := st.get_doc(h) or { continue }
			if !doc.is_element() || doc.element().name != 'replay' {
				continue
			}
			rexp := doc.element().attr('exp').i64()
			if rexp > 0 && now > rexp + session_cfg_leeway_secs(cfg) {
				st.delete_alias(name)
			}
			continue
		}
		if name.starts_with('pending/') {
			created := st.pending_created(name)
			if created > 0 && now > created + ttl {
				st.delete_alias(name)
			}
		}
	}
	return cx.mk_int(i64(reaped))
}

// ── §3.2 the pending-request table (RULED: 1394-a rider 1 / 1395-a) ──────
//
// `oidc.md` §2.1 told the caller to "persist `$req` in the session" to hold
// `state`/`nonce`/`code_verifier` across the IdP redirect — and there IS no
// session before login (§4.1: no ambient session, no auto-login), and a guest
// session needs an anonymous-floor policy not every deployment admits. The
// pending request therefore lives in the SAME store the sessions will live
// in — one backend, one configuration key — keyed by the `state` the verb
// answers, SINGLE-USE (the take deletes), and TTL-bounded (`pending-ttl`,
// default 10 minutes: the authorization-code lifetime OAuth 2.1 §4.1.2
// bounds at 10 minutes). The SAML `AuthnRequest` id parks here too.
const session_pending_ttl_default_secs = i64(600)

fn session_pending_ttl_secs(cfg map[string]cx.Node) i64 {
	n := session_opt_node(cfg, 'pending-ttl') or { return session_pending_ttl_default_secs }
	v := crypto_jwt_leeway_secs({
		'leeway': n
	})
	if v <= 0 {
		return session_pending_ttl_default_secs
	}
	return v
}

// pending_created reads the `created` stamp off a pending row without
// materializing the payload.
fn (s SessionStore) pending_created(alias string) i64 {
	h := s.get_alias(alias) or { return 0 }
	doc := s.get_doc(h) or { return 0 }
	if !doc.is_element() || doc.element().name != 'pending' {
		return 0
	}
	return doc.element().attr('created').i64()
}

fn session_pending_put_impl(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(session_err_invalid, 'E_SESSION_INVALID: pending-put expects (request, cfg)')
	}
	cfg := session_cfg_at(args, 1)
	st, sterr := session_store_of(cfg)
	if e := sterr {
		return e // CXER0271 from store's own effect point, verbatim (§5)
	}
	// The `state` is the SAME CSPRNG the session id uses (§2.8): it is an
	// unguessable single-use key, and OAuth 2.1's CSRF defense rests on it.
	//
	// UNLESS the parked value already carries one (RULED: 1394-a). An OIDC
	// login's `state` is minted by `oidc:begin`, put on the authorization URL,
	// and CHECKED by `oidc:complete` against the request it parked — so a key
	// minted here instead would be a SECOND state, and the callback would
	// carry one value while the parked request held another. One value,
	// generated once, in one place: when the parked element names a non-empty
	// `state`, that IS the key. A SAML `AuthnRequest` id, or any value parked
	// with no `state` of its own, still gets one minted here.
	mut state := ''
	if args[0].is_element() {
		state = args[0].element().attr('state')
	}
	if state == '' {
		octets := crypto_random_octets(18) or { []u8{len: 18} }
		state = base64.url_encode(octets)
	}
	doc := cx.mk_element(cx.Element{
		name:  'pending'
		attrs: [
			session_str_attr('state', state),
			session_str_attr('created', session_cfg_now_secs(cfg).str()),
		]
		items: [args[0]]
	})
	h, pe := st.put_doc(doc)
	if h == '' {
		if e := pe {
			return e
		}
		return mk_err(session_err_invalid,
			'E_SESSION_INVALID: could not persist the pending request')
	}
	if e := st.set_alias(session_pending_alias(state), h) {
		return e
	}
	return session_str(state)
}

fn session_pending_take_impl(args []cx.Node) cx.Node {
	state := session_arg_str(args[0]) or { return session_absence() }
	cfg := session_cfg_at(args, 1)
	st, sterr := session_store_of(cfg)
	if e := sterr {
		return e // §3.1 — never swallowed into "no session"
	}
	alias := session_pending_alias(state)
	h := st.get_alias(alias) or { return session_absence() }
	doc := st.get_doc(h) or { return session_absence() }
	if !doc.is_element() || doc.element().name != 'pending' {
		return session_absence()
	}
	el := doc.element()
	created := el.attr('created').i64()
	now := session_cfg_now_secs(cfg)
	if created > 0 && now > 0 && now > created + session_pending_ttl_secs(cfg) {
		// Past its TTL: absence, AND the row goes — an expired authorization
		// request is not a request the deployment may still complete.
		st.delete_alias(alias)
		return session_absence()
	}
	// SINGLE-USE: the take deletes. A second take of the same `state` is
	// absence, which is what makes a replayed callback inert.
	st.delete_alias(alias)
	if el.items.len == 0 {
		return session_absence()
	}
	return el.items[0]
}
