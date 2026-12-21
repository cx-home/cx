@[has_globals]
module code

import cx
import sync


// stdlib_authz.v — native primitives + in-process trust state for the
// `cx-stdlib/authz` authorization module — the DECISION half (RULED: RS-13,
// ledger/rulings_2026_09_22_repo_split_followups.md): principals, capabilities,
// attenuating/time-bounded/revocable delegations, guardian grants behind an
// incapacity-typed `[gate …]`, the signed+versioned incapacity-predicate
// library, and the single PEP decision function `check`/`authorize`
// (spec/03-approved/stdlib/authz.md).
//
// authz is the DECISION layer (Tier-B). It COMPOSES the shipped modules and
// adds NO crypto, NO transport, NO session, and NO new `caps`-capability of
// its own (§0/§1/§5):
//   - signature/tier verification is delegated to cx-stdlib/crypto;
//   - the (principal, tenant) actor identity comes from cx-platform/session;
//   - persistence/attribution is cx-platform/authz-store over
//     cx-platform/journal — and since RS-13 that is a DIFFERENT MODULE, not a
//     tier of this one: everything that appends left with it, and what is here
//     only reads the basis and answers.
// This half has no effect at all: the in-process registry is capability-free,
// which is what lets it compile into the cli and embed profiles, and authz
// adds NO effect_alignment entry as it never did.
//
// ── FOUR-CHANNEL MODEL (SAP §1, spec §2.4/§2.5) ─────────────────────────
//   a decision           → a present [permit]/[deny] VALUE (value channel);
//                          a [deny] carries cx-err:CXER4700 as DATA, it is NOT
//                          an [err]. `check` is TOTAL — always permit or deny.
//   a genuine fault       → [err] (malformed grant, bright-line violation,
//                          signature/tier failure, unknown predicate, store
//                          fault): the decision could not be computed.
//   an absent delegation  → the absence channel (empty node-set ()): a
//                          revoked/expired/never-issued grant. NOT null, NOT a
//                          [deny]. `null` is NEVER produced by any authz verb.
//
// ── FAIL-CLOSED (§4) ─────────────────────────────────────────────────────
//   deny by default. The absence of a matching, unrevoked, unexpired,
//   attenuating, principal-rooted grant of THIS capability over a slice that
//   COVERS the request, in THIS tenant, at the required tier (and, for a
//   guardian grant, with its incapacity gate holding) → [deny]. Any ambiguity
//   denies. A guardian grant permits ONLY while its gate holds and ONLY its
//   pinned [action …] — the instant the principal re-engages (the gate's
//   incapacity predicate becomes false) `check` flips to [deny] with no
//   explicit revoke (falsifiable-by-presence, §4.4 invariant 3).
//
// ── BRIGHT LINE as a TYPE CONSTRAINT (§4.4, the most load-bearing thing) ──
//   a guardian [gate …] admits ONLY `incapacity` (signed-library name@version)
//   and `state` (CXPath threshold) leaves. A leaf branching on a principal's
//   CHOICE (declined/refused/consent/agrees/…) is rejected at AUTHORING with
//   CXER4701 — a refusal-triggered grant is NOT a value this language can
//   produce. A gate needs ≥1 incapacity (a state-only gate could fire while
//   the principal is present and declining) → else CXER4702.
//
// ── ERROR BAND CXER4700–4799 (§8) ────────────────────────────────────────
//   4700 UNAUTHORIZED (carried as data in every [deny]; RAISED only under
//   authorize raise-on-deny=true) / 4701 REFUSAL_TRIGGER / 4702 GATE_ILLFORMED
//   / 4703 ESCALATION / 4704 VERIFY_FAILED / 4705 EXPIRED (hard-failure dual)
//   / 4706 UNKNOWN_PREDICATE / 4707 REVOKED (dual) / 4708 TENANT_MISMATCH
//   (dual) / 4709 NO_RELATIONSHIP (dual) / 4710 STORE_FAULT / 4711 ARG_INVALID
//   / 4712 HANDLE_CLOSED. Cancellation = core CXER0260; `caps` denial = core
//   CXER0271 (both inherited, never authz codes).

// ── error band CXER4700–4799 (§8) ────────────────────────────────────────
pub const authz_err_unauthorized   = 'cx-err:CXER4700' // E_AUTHZ_UNAUTHORIZED
pub const authz_err_refusal_trigger = 'cx-err:CXER4701' // E_AUTHZ_REFUSAL_TRIGGER
pub const authz_err_gate_illformed = 'cx-err:CXER4702' // E_AUTHZ_GATE_ILLFORMED
pub const authz_err_escalation     = 'cx-err:CXER4703' // E_AUTHZ_ESCALATION
pub const authz_err_verify_failed  = 'cx-err:CXER4704' // E_AUTHZ_VERIFY_FAILED
pub const authz_err_expired        = 'cx-err:CXER4705' // E_AUTHZ_EXPIRED
pub const authz_err_unknown_pred   = 'cx-err:CXER4706' // E_AUTHZ_UNKNOWN_PREDICATE
pub const authz_err_revoked        = 'cx-err:CXER4707' // E_AUTHZ_REVOKED
pub const authz_err_tenant_mismatch = 'cx-err:CXER4708' // E_AUTHZ_TENANT_MISMATCH
pub const authz_err_no_relationship = 'cx-err:CXER4709' // E_AUTHZ_NO_RELATIONSHIP
pub const authz_err_store_fault    = 'cx-err:CXER4710' // E_AUTHZ_STORE_FAULT
pub const authz_err_arg_invalid    = 'cx-err:CXER4711' // E_AUTHZ_ARG_INVALID
pub const authz_err_handle_closed  = 'cx-err:CXER4712' // E_AUTHZ_HANDLE_CLOSED
pub const authz_err_budget         = 'cx-err:CXER4713' // E_AUTHZ_BUDGET_EXHAUSTED (§2.2 bounds)
pub const authz_err_proposal       = 'cx-err:CXER4714' // E_AUTHZ_PROPOSAL_INVALID (§3.9 — address/version/tier/divergence)
pub const authz_err_propose_only   = 'cx-err:CXER4715' // E_AUTHZ_PROPOSE_ONLY (§3.9 — a propose-only basis can never ground a commit)
pub const authz_err_cap_unresolved = 'cx-err:CXER4716' // E_AUTHZ_CAP_UNRESOLVED (§3.9 — a cap: trust input that cannot be proven live)

// The set of leaf names that branch on a principal's CHOICE — the bright
// line. Any of these as a gate leaf → CXER4701 at authoring (§2.2/§4.4).
const authz_refusal_leaves = ['declined', 'refused', 'consent', 'agrees',
	'agree', 'consents', 'approval', 'approves', 'rejects', 'opts-out',
	'opts-in', 'choice', 'willing', 'unwilling']

// The six initial signed incapacity predicates (§2.3 / §10.8). Each ships with
// its required-params schema, will-independence rationale, attested signal
// note, and (in a real deployment) a crypto signature. The bundled library is
// versioned as a whole; each predicate is referenced as `name@version`.
struct AuthzPredicate {
	name      string
	version   string
	params    []string // required param atom names (without leading colon)
	rationale string
	attested  bool   // physiological/safety → requires an attested signal source
}

const authz_library_version = 'v1'

const authz_bundled_predicates = [
	AuthzPredicate{
		name:      'no-ack-within'
		version:   'v1'
		params:    ['duration', 'of']
		rationale: 'a request was issued and no acknowledgement arrived within the window — truth depends on the elapsed clock + the absence of an ack event, never on the principal willing it; an ack the instant it arrives makes it false'
		attested:  false
	},
	AuthzPredicate{
		name:      'unreachable'
		version:   'v1'
		params:    ['principal', 'via', 'for']
		rationale: 'all contact channels failed for a duration — observed from transport delivery failures; a single reachable channel makes it false'
		attested:  false
	},
	AuthzPredicate{
		name:      'session-lost'
		version:   'v1'
		params:    ['principal', 'for']
		rationale: 'the session dropped / heartbeat lapsed for a duration — observed from the session heartbeat log; a returning heartbeat makes it false'
		attested:  false
	},
	AuthzPredicate{
		name:      'quorum-lost'
		version:   'v1'
		params:    ['role', 'need', 'for']
		rationale: 'fewer than N of a role were reachable for a duration — observed from per-principal reachability; the Nth principal returning makes it false'
		attested:  false
	},
	AuthzPredicate{
		name:      'escalation-exhausted'
		version:   'v1'
		params:    ['chain']
		rationale: 'every tier of an escalation chain was tried and none acked — observed from the escalation log; any tier acking makes it false'
		attested:  false
	},
	AuthzPredicate{
		name:      'operator-incapacitated'
		version:   'v1'
		params:    ['signal', 'for']
		rationale: 'an attested sensor-derived incapacity persisted for a duration — derived ONLY from an attested independent signal source, never the agent\'s own judgement (no-self-assertion); the operator re-engaging makes it false'
		attested:  true
	},
]

// ── store registry (the per-tenant trust-state backend) ──────────────────
//
// An authority store is mutable in-process state (delegations issue/revoke,
// the head advances) which cannot be a pure CX value. Like stdlib_journal.v /
// stdlib_store.v, each open store is a heap AuthzStore in a process-global
// registry, referenced by an integer handle on the returned
// `[authz-store handle=N tenant=…]` element. The decision verbs (check /
// effective / dry-run / …) are PURE over a materialized snapshot of this
// state — referentially transparent, which is exactly what makes dry-run a
// deterministic regression gate (§3.4/§3.7/§10.10.4).
@[heap]
pub struct AuthzDelegation {
pub mut:
	id           string
	tenant       string
	guardian     bool   // [mode :guardian]
	from_kind    string // 'principal' | 'agent' | …
	from_id      string
	to_kind      string
	to_id        string
	capabilities []string
	over         string // the CXPath slice it is scoped to ('' = unrestricted)
	attenuates   string // parent delegation id ('' = principal-rooted)
	until_secs   i64    // resolved expiry instant (Unix secs; 0 = no expiry)
	revocable    bool
	revoked      bool
	assurance    string // 't0' | 't1' | 't2' (without leading colon)
	gate         cx.Node // the [gate …] element (guardian only)
	action       cx.Node // the pinned [action …] element (guardian only)
	signed_ok    bool    // whether the recorded signature verified at issue
	value        cx.Node // the canonicalized [delegation …] value
	// [bounds …] — the quantitative budget axis (§2.2, stream 6 L112).
	// has_bounds gates everything; absent bounds on a child = the SHARED
	// issuer meter (a pool never multiplies authority). rate is a token
	// bucket (capacity b_rate_n, refill b_rate_n per b_rate_per seconds);
	// count is monotone. spend is carried + ⊆-checked but not metered by
	// the pure decision layer (commit-point debit is the effect surface's).
	// propose-only (stream 6 W6b, L113): a grant-side attenuation flag —
	// a delegation carrying [propose-only] can ground PROPOSALS but never
	// a commit; inherited down the chain (narrowing-only; screened at
	// commit, §3.9).
	propose_only bool
	has_bounds   bool
	b_rate_n     i64
	b_rate_per   i64 // seconds; 0 = no rate conjunct
	b_count      i64 // 0 = no count conjunct
	b_spend_amt  f64
	b_spend_cur  string
	b_spend_per  i64  // seconds; 0 = no window
	b_has_spend  bool
	bounds_value cx.Node // the verbatim [bounds …] element (materialize carries it)
}

// AuthzStore is the mutable trust state a PEP decides against.
//
// ── THE SERIALIZATION POINT (#997) ──────────────────────────────────────────
// `delegations` is a plain V array, and V's `array.push` is not atomic: it
// reallocates the buffer (`ensure_cap` swaps `data` and `cap`), copies the new
// element in, and THEN bumps `len` — three unordered stores. A second thread
// appending concurrently loses appends outright (measured on two `[$xap:dial]`
// workers, 3000 each: 12 runs in 12 came back corrupt — 11 SIGSEGV inside the
// evaluator, 1 surviving with 42 grants of 6000 silently absent), and a thread
// WALKING the array while another appends can read a slot past the old buffer
// or one whose element store is not yet visible — a garbage `&AuthzDelegation`
// that the decision then dereferences. So a store's basis must never grow in
// place while anything can be reading it, and there are three tiers that hold
// one:
//
//   XAP RUNTIME (`XapRuntime.authz`, stdlib_xap.v) — `authz_grants_lock`, the
//     rwmutex below. A live `[$xap:dial]` / `[$xap:revoke]` /
//     `[$xap:pkg-enable]` runs under its WRITE lock; every PEP decision
//     (xap_pep_admits, xap_why_allowed) and every `rt.dials` walk runs under
//     its READ lock. That is the pair #997 names: a running §3.1.2 source pump
//     decides on its own thread while a deployment worker dials on another,
//     and a torn DENY there is skip-and-ack — an entry dropped permanently.
//     Concurrent decisions still run in parallel; only a dial excludes them.
//
//   XSP STORE (`SxConn.authz`, store_xsp_authority.v) — `srv.mu`, the
//     listener's one serialization point (#986): every PEP decision runs under
//     it (sx_conn_reader holds it across sx_dispatch_locked), so a grant
//     re-fold taken under the same lock is atomic against every in-flight
//     verb. Its mutations ALSO go through the helpers below — redundant there,
//     and kept so that no tier can reintroduce an in-place append.
//
//   `[authz-store]` REGISTRY (the CX authz verbs) — writes serialized by the
//     helpers below, reads bracketed as of #1024. The 19 verb entry points that
//     reach `authz_store_from_arg` were classified by hand (the table on
//     authz_grants_rlock names every one) into three sets, because the naive
//     whole-verb read bracket self-deadlocks: a pthread rwlock does not upgrade,
//     and four of these verbs re-enter the authz verb table or the evaluator
//     from inside what would have been the bracket.
//
// Every mutation of the `delegations` ARRAY goes through authz_grants_append /
// authz_grants_append_many / authz_grants_set — enforced by the guard in
// vcx/tests/xap_umbrella_test.v, because a new `<<` site is exactly how this
// discipline would rot back out. Flipping `revoked` on a delegation ALREADY in
// the basis is not an array mutation and carries none of the tearing class
// (revocation is absence, §2.5 — the row stays), but it goes through
// authz_grants_mark_revoked anyway so the flip is one act with everything else a
// revoking caller does — #1024 closed the registry tier's last two bare in-place
// `revoked = true` sites (authz_revoke_impl and the replay path).
//
// Every READ WALK of the array is bracketed too, as of #1024, and that roster is
// pinned by NAME by a second guard in the same file. authz_revoke_cascade is no
// longer the exception #997 recorded: it journals per link and recurses, so it
// still holds no lock across its body, but it now collects each LEVEL's children
// under one read bracket and applies them after the release.
@[heap]
pub struct AuthzStore {
pub mut:
	// `id` is the registry key the `[authz-store id=N]` handle carries. It is
	// here because the journal binding is NOT: RS-13 cut this struct along the
	// ring line, so the durable tier keys its own side table by this id from
	// vcx/platform/stdlib_authz_store.v rather than adding two fields the
	// decision half would carry and never read.
	id          int
	tenant      string
	is_open     bool
	delegations []&AuthzDelegation // in receive order
	// The DURABLE tier (#713 item 4, stream 6 W3 — R6/R7/R8) is not here
	// (RULED: RS-13). When a journal handle is bound via `store opts.journal`
	// (§3.1) every persisting verb appends the §2.6 attributed event to the
	// named `authz` stream BEFORE mutating in-process state (journal-first,
	// fail-closed — CXER4710 on fault, mutation not applied), and a fresh
	// `store {tenant, journal}` REPLAYS the stream to rebuild trust state —
	// all of it `cx-platform/authz-store`. No journal bound = the in-process
	// tier, which is this struct whole.
}

@[heap]
struct AuthzRegistry {
mut:
	stores  map[int]&AuthzStore
	next_id int
}

__global (
	g_authz_reg voidptr
	// #997: the authority-basis serialization point — see the AuthzStore doc
	// comment for which tier uses it and why the other two do not read through
	// it. REFERENCE-typed and allocated in authz_init_globals(): a value-typed
	// zeroed sync.RwMutex global is a silently non-locking pthread rwlock on
	// Darwin, the identical defect #303 hit on the SSE registries — a lock that
	// does not lock would leave this file's whole discipline vacuous.
	authz_grants_lock &sync.RwMutex
)

// authz_init_globals allocates this file's real reference mutex. Called from
// the CODE module's init() (stdlib_codec.v, beside ring_registry_init) since
// RS-13 moved the decision half into Ring 1 — before any thread exists, as it
// was when platform_init.v called it.
pub fn authz_init_globals() {
	authz_grants_lock = sync.new_rwmutex()
}

// ── authority-basis mutation (#997) ─────────────────────────────────────────
//
// The ONLY four ways a store's delegation basis changes. Each is a leaf call —
// nothing inside takes another lock — so a caller already holding srv.mu (the
// XSP tier) cannot deadlock against a caller holding nothing (the XAP tier).

// authz_grants_append adds one delegation to a store's basis.
pub fn authz_grants_append(mut s AuthzStore, d &AuthzDelegation) {
	authz_grants_lock.lock()
	s.delegations << d
	authz_grants_lock.unlock()
}

// authz_grants_append_many adds several delegations as ONE act — a caller that
// seats a whole table (the XSP tier's config roots) must not publish it half
// applied.
pub fn authz_grants_append_many(mut s AuthzStore, ds []&AuthzDelegation) {
	authz_grants_lock.lock()
	for d in ds {
		s.delegations << d
	}
	authz_grants_lock.unlock()
}

// authz_grants_set replaces a store's basis wholesale — the drop half of a
// re-fold (revoked VCs, superseded config roots).
pub fn authz_grants_set(mut s AuthzStore, rows []&AuthzDelegation) {
	authz_grants_lock.lock()
	s.delegations = rows
	authz_grants_lock.unlock()
}

// authz_grants_mark_revoked flips `revoked` on every live delegation carrying
// `id` and reports whether it found one. Revocation is ABSENCE (§2.5) — the row
// stays in the basis, so this mutates no array; it takes the write lock anyway
// so a concurrent reader sees the flag flip as one act with everything else a
// revoking caller does.
pub fn authz_grants_mark_revoked(mut s AuthzStore, id string) bool {
	authz_grants_lock.lock()
	mut found := false
	for mut d in s.delegations {
		if d.id == id && !d.revoked {
			d.revoked = true
			found = true
		}
	}
	authz_grants_lock.unlock()
	return found
}

// authz_grants_rlock / authz_grants_runlock bracket a READ WALK of a store's
// basis (a PEP decision, a `rt.dials` chain render). Concurrent readers proceed
// in parallel; a dial excludes them. NEVER call a write helper inside the
// bracket — a pthread rwlock does not upgrade, so that self-deadlocks.
//
// ── THE REGISTRY TIER'S READ BRACKETS (#1024) ───────────────────────────────
//
// THE FACT THAT MAKES THIS TRACTABLE. `delegations` is `[]&AuthzDelegation` —
// heap POINTERS. What tears is the ARRAY (ensure_cap swaps data/cap, the
// element is copied, len is bumped last), never the records: a delegation is
// immutable once installed except for its `revoked` flag, and it never moves.
// So a `&AuthzDelegation` obtained under a bracket stays a valid, stable object
// after the bracket releases, and a verb may carry one out of its bracket and
// keep reading it. That is why a bracket only has to cover the WALK, and never
// has to cover the journal I/O or the decision a walk feeds.
//
// THE THREE SETS, by hand over the 19 verbs reaching authz_store_from_arg:
//
//   BASIS-UNTOUCHED (4) — no bracket, because there is nothing to bracket.
//     `close` (flips is_open, not the basis), `verify-tier` and `approve` (both
//     resolve the handle for the tenant partition and then `_ = s`),
//     `allocation-expire` (folds the JOURNAL's allocation state; never reads
//     `delegations`).
//
//   BASIS READ-ONLY (12) — bracketed. `check` / `authorize` / `dry-run` (one
//     entry point, authz_check_impl), `find`, `grants-of`, `effective`,
//     `trace`, `resolve-cap` are pure basis reads with no I/O and no re-entry,
//     so the bracket is the WHOLE verb: those get a consistent snapshot, not
//     merely a safe one. `meters`, `allocate`, `debit` and `commit` are
//     read-only ON THE BASIS but write the JOURNAL and/or re-enter — see below.
//
//   BASIS READ-THEN-WRITE (3) — `delegate`, `grant-guardian`, `revoke`. These
//     are the ones a whole-verb read bracket would have deadlocked. They are
//     restructured read-then-decide-then-write instead of taking the write lock
//     for the whole verb, because the write lock would then be held across the
//     journal append — an fsync — serializing every PEP decision in the process
//     behind disk I/O, and creating an authz→journal lock order where today
//     authz_grants_lock is a leaf. Soundness of releasing between the read and
//     the write: the only mutation a concurrent thread can make to a record the
//     read phase examined is `revoked = true` (records are otherwise immutable
//     and the array only grows), and a revoked ancestor fails the chain walk at
//     every subsequent DECISION (authz_chain_to_principal, §2.5/§4.1). So a
//     stale attenuation verdict cannot convey authority — it can only install a
//     grant that then denies. The append itself stays atomic (the helpers).
//
// WHY FOUR VERBS ARE BRACKETED BY REGION AND NOT WHOLE (the deadlock set):
//   `meters` / `allocate` / `debit` fold the journal (jrn_* + a journal APPEND)
//     around their basis walks. A bracket spanning that would hold a read lock
//     across journal I/O and, on `debit`, across authz_journal_append.
//   `commit` is the sharp one: inside the body it calls authz_resolve_cap_impl
//     and authz_debit_impl — other VERBS, each with its own bracket — and then
//     code.command_commit_execute, which runs arbitrary CX and can therefore
//     re-enter ANY authz verb including `delegate`. A whole-verb bracket there
//     self-deadlocks on the nested read and deadlocks outright on the nested
//     write. Its one basis read (authz_chain_propose_only) is bracketed alone.
//
// THE RULE THAT KEEPS THIS DEADLOCK-FREE, and what the standing guard in
// vcx/tests/xap_umbrella_test.v pins:
//   (1) brackets live at VERB entry points (or a straight-line region inside
//       one) — never inside a helper, so brackets cannot nest;
//   (2) no read helper takes the lock: authz_find_rec, authz_decide,
//       authz_effective_set, authz_effective_intersect, authz_has_relationship,
//       authz_attenuation_ok, authz_nearest_bounds, authz_inherit_window,
//       authz_chain_to_principal, authz_chain_propose_only, authz_budget_check
//       and authz_meter_fold all read under the CALLER's bracket;
//   (3) no bracket encloses a jrn_*, an authz_journal_append, another
//       authz_*_impl, or a code.command_* call.
// Together: no thread holds this lock while acquiring it again (no self-
// deadlock), and no thread holds it while acquiring any OTHER lock, so it
// remains a leaf and can participate in no cycle (no deadlock at all).
@[inline]
pub fn authz_grants_rlock() {
	authz_grants_lock.rlock()
}

@[inline]
pub fn authz_grants_runlock() {
	authz_grants_lock.runlock()
}

// authz_reset_state clears the process-global authority-store registry.
// Called from matcher.v::new_env at the start of each evaluated program so
// the trust state (delegations / guardian grants) never leaks across
// independent programs — the same per-program reset prof/session use.
pub fn authz_reset_state() {
	if g_authz_reg == unsafe { nil } {
		return
	}
	mut reg := unsafe { &AuthzRegistry(g_authz_reg) }
	reg.stores = map[int]&AuthzStore{}
	reg.next_id = 0
}

fn authz_reg() &AuthzRegistry {
	if g_authz_reg == unsafe { nil } {
		r := &AuthzRegistry{
			stores: map[int]&AuthzStore{}
		}
		g_authz_reg = voidptr(r)
	}
	return unsafe { &AuthzRegistry(g_authz_reg) }
}

pub fn authz_register(s &AuthzStore) int {
	mut reg := authz_reg()
	reg.next_id++
	id := reg.next_id
	unsafe {
		s.id = id
	}
	reg.stores[id] = s
	return id
}

fn authz_lookup(id int) ?&AuthzStore {
	reg := authz_reg()
	return reg.stores[id] or { return none }
}

// ── value builders ───────────────────────────────────────────────────────
pub fn authz_str(s string) cx.Node {
	return cx.mk_string(s)
}

pub fn authz_atom(s string) cx.Node {
	// atoms store WITHOUT the leading colon (eval stores `:t1` as `t1`); the
	// renderer re-adds it.
	return cx.mk_scalar(.atom_type, cx.sv_of(s))
}

fn authz_bool(b bool) cx.Node {
	return cx.mk_bool(b)
}

pub fn authz_int(i i64) cx.Node {
	return cx.mk_int(i)
}

fn authz_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: items
	})
}

// authz_absence is the absence channel (§2.5): an empty node-set. NOT null,
// NOT a fault — the normal "no such delegation" state.
pub fn authz_absence() cx.Node {
	return authz_seq([])
}

fn authz_str_attr(name string, s string) cx.Attribute {
	return cx.new_attribute(name, cx.sv_of(s), cx.AttributeMeta{})
}

pub fn authz_kv(name string, v cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  name
		items: [v]
	})
}

// ── argument readers ───────────────────────────────────────────────────────
pub fn authz_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_node().value
		match v.kind() {
			.string_kind { return v.string_value() }
			.int_kind { return v.int_value().str() }
			.float_kind { return v.float_value().str() }
			.bool_kind { return v.bool_value().str() }
			else {
				code.note_operand_fault('authz', 'authz-', 'string', n)
				return none
			}
		}
	}
	code.note_operand_fault('authz', 'authz-', 'string', n)
	return none
}

pub fn authz_opts(n cx.Node) map[string]cx.Node {
	mut m := map[string]cx.Node{}
	for e in n.map_entries() {
		if e.is_decl() {
			continue
		}
		m[e.key_str()] = e.value
	}
	return m
}

pub fn authz_opt_str(m map[string]cx.Node, key string, def string) string {
	// read in place: a missed read built an error value (cx-core-code#225)
	np := unsafe { &cx.Node(m.value_ptr(key)) }
	if isnil(np) {
		return def
	}
	n := *np
	if s := authz_arg_str(n) {
		return s
	}
	return def
}

pub fn authz_opt_bool(m map[string]cx.Node, key string, def bool) bool {
	// read in place: a missed read built an error value (cx-core-code#225)
	np := unsafe { &cx.Node(m.value_ptr(key)) }
	if isnil(np) {
		return def
	}
	n := *np
	if n.is_scalar_node() {
		v := n.scalar_node().value
		if v.is_bool() {
			return v.bool_value()
		}
	}
	return def
}

fn authz_opt_node(m map[string]cx.Node, key string) ?cx.Node {
	return m[key] or { return none }
}

// authz_scalar_text reads any scalar/text node's text (atom colon stripped
// already, datetime/int as text). Element-body content barewords/quoted
// values parse as TextNode; literal-position scalars as ScalarNode — handle
// BOTH. '' for an element / non-textual node.
pub fn authz_scalar_text(n cx.Node) string {
	if n.is_scalar_node() {
		return cx.scalar_value_str_public(n.scalar_node().value)
	}
	if n.is_text_node() {
		return n.text_node().value
	}
	return ''
}

// authz_node_text is the same reader, used at every leading-id / first-child
// extraction site so TextNode body content is read uniformly.
pub fn authz_node_text(n cx.Node) string {
	return authz_scalar_text(n)
}

// authz_err_with_cause builds an [err code=… [cause …]] carrying an inherited
// fault verbatim (§2.6/§8).
pub fn authz_err_with_cause(err_code string, message string, cause cx.Node) cx.Node {
	mut e := *mk_err(err_code, message).element()
	e.items << cx.mk_element(cx.Element{
		name:  'cause'
		items: [cause]
	})
	return cx.mk_element(e)
}

// ── store handle materialization ───────────────────────────────────────────
pub fn authz_store_element(id int, s &AuthzStore) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'authz-store'
		attrs: [
			authz_str_attr('handle', id.str()),
			authz_str_attr('tenant', s.tenant),
			authz_str_attr('state', if s.is_open { 'open' } else { 'closed' }),
			authz_str_attr('on-close', 'authz/close'),
		]
	})
}

// authz_store_from_arg resolves an `[authz-store handle=N …]` value back to its
// live &AuthzStore. Returns a CXER4711/4712 fault VALUE on a bad/closed handle.
pub fn authz_store_from_arg(arg cx.Node) !&AuthzStore {
	if !arg.is_element() || (arg.element()).name != 'authz-store' {
		return error('arg')
	}
	el := arg.element()
	hs := el.attr('handle')
	if hs == '' {
		return error('arg')
	}
	id := hs.int()
	s := authz_lookup(id) or { return error('arg') }
	if !s.is_open {
		return error('closed')
	}
	return s
}

// ── datetime / duration helpers (compose cx-stdlib/time) ─────────────────────
//
// Resolve a node carrying a datetime / Unix-int / RFC-3339 string into Unix
// seconds. 0 when absent / unparseable.
pub fn authz_secs_of(n cx.Node) i64 {
	if n.is_scalar_node() {
		v := n.scalar_node().value
		if v.is_int() {
			return v.int_value()
		}
	}
	if dt := decode_datetime(n) {
		return dt.instant_ns() / code.ns_per_s
	}
	return 0
}

// authz_opt_secs reads a cfg/opts key as a decision/expiry instant (Unix secs).
pub fn authz_opt_secs(m map[string]cx.Node, key string) i64 {
	// read in place: a missed read built an error value (cx-core-code#225)
	np := unsafe { &cx.Node(m.value_ptr(key)) }
	if isnil(np) {
		return 0
	}
	n := *np
	return authz_secs_of(n)
}

// ── element field extraction (parsing a [delegation …] literal) ──────────────
fn authz_child(el cx.Element, name string) ?cx.Element {
	for it in el.items {
		if it.is_element() && it.element_head().name == name {
			return *it.element()
		}
	}
	return none
}

fn authz_children(el cx.Element, name string) []cx.Element {
	mut out := []cx.Element{}
	for it in el.items {
		if it.is_element() && it.element_head().name == name {
			out << it.element()
		}
	}
	return out
}

// authz_party reads a [from [principal X]] / [to [agent Y]] party wrapper into
// (kind, id). A wrapper carrying a single child element [KIND ID …] yields
// (KIND, ID); a wrapper with an `id`/named-child form is also accepted.
fn authz_party(el cx.Element, wrapper string) (string, string) {
	w := authz_child(el, wrapper) or { return '', '' }
	for it in w.items {
		if it.is_element() {
			// [principal dana] → name='principal', first item-or-attr is the id
			id := authz_party_id(it.element())
			return it.element_head().name, id
		}
	}
	// inline form: [from kind=principal id=dana]
	return w.attr('kind'), w.attr('id')
}

// authz_actor_element returns the [principal …] / [agent …] element inside
// an [actor …] wrapper — the party VALUE, not just its id, because the
// binding cx-platform/session hands a PEP carries children the decision has
// to read (§4.8 of session.md; RULED: 1406-b).
fn authz_actor_element(el cx.Element, wrapper string) ?cx.Element {
	w := authz_child(el, wrapper) or { return none }
	for it in w.items {
		if it.is_element() {
			return *it.element()
		}
	}
	return none
}

// authz_groups_overage answers the source named by a `[groups-overage …]`
// child of the actor, when there is one.
//
// The marker means the IdP WITHHELD the group claim this deployment asked
// for (Entra's overage), not that the actor is in no groups. Those are
// different answers and only one of them may be authorized over: a
// decision taken as though the withheld set were empty is the fail-OPEN
// direction, and it is silent. So a decision over such a binding REFUSES
// and names why, which is a `[deny]` VALUE here because §3.4 makes the
// decision layer total (RULED: 1406-b).
fn authz_groups_overage(el cx.Element) ?string {
	actor := authz_actor_element(el, 'actor') or { return none }
	for it in actor.items {
		if it.is_element() && it.element_head().name == 'groups-overage' {
			src := it.element().attr('source')
			return src
		}
	}
	return none
}

// authz_party_id reads the principal/agent id off a [principal dana …] element:
// the `id` attr if present, else the first bareword/text item, else ''.
fn authz_party_id(el cx.Element) string {
	if v := el.attr_val('id') {
		s := cx.scalar_value_str_public(v)
		if s != '' {
			return s
		}
	}
	for it in el.items {
		t := authz_node_text(it)
		if t != '' {
			return t
		}
	}
	return ''
}

// authz_capabilities reads the [capabilities [a] [b] …] child into a name list.
pub fn authz_capabilities(el cx.Element) []string {
	mut out := []string{}
	caps := authz_child(el, 'capabilities') or { return out }
	for it in caps.items {
		if it.is_element() {
			if it.element_head().name != '' {
				out << it.element_head().name
			} else if it.element().items.len > 0 {
				t := authz_node_text(it.element().items[0])
				if t != '' {
					out << t
				}
			}
		} else {
			t := authz_node_text(it)
			if t != '' {
				out << t
			}
		}
	}
	return out
}

// authz_first_arg_id reads the leading positional id of a tag like
// `[delegation d-recon-77 …]` — the `id` attr, else the element's first
// bareword child, else ''.
fn authz_leading_id(el cx.Element) string {
	if v := el.attr_val('id') {
		s := cx.scalar_value_str_public(v)
		if s != '' {
			return s
		}
	}
	for it in el.items {
		t := authz_node_text(it)
		if t != '' {
			return t
		}
		if it.is_element() && it.element().items.len == 0 && it.element().attrs.len == 0 {
			// a bare childless element is a leading bareword (e.g. d-recon-77)
			return it.element_head().name
		}
	}
	return ''
}

// authz_assurance_of reads [assurance :tN] → 'tN' (atom colon stripped). The
// default is 't1' for delegations / guardian grants (§2.2/§2.7).
fn authz_assurance_of(el cx.Element, def string) string {
	a := authz_child(el, 'assurance') or { return def }
	for it in a.items {
		t := authz_node_text(it)
		if t != '' {
			return t.to_lower()
		}
	}
	if v := a.attr_val('tier') {
		return cx.scalar_value_str_public(v).to_lower()
	}
	return def
}

// authz_mode_is_guardian reports whether the delegation literal carries
// [mode :guardian] or a [gate …] child (either marks the guardian view, §2.2).
pub fn authz_mode_is_guardian(el cx.Element) bool {
	if _ := authz_child(el, 'gate') {
		return true
	}
	m := authz_child(el, 'mode') or { return false }
	for it in m.items {
		if authz_node_text(it) == 'guardian' {
			return true
		}
	}
	return false
}

// authz_tenant_of reads [tenant X] → the tenant id.
pub fn authz_tenant_of(el cx.Element) string {
	t := authz_child(el, 'tenant') or { return '' }
	return authz_party_id(t)
}

// authz_until_secs resolves the [until <instant>] child into Unix secs (0 = no
// expiry). Accepts a datetime scalar or a Unix-int.
fn authz_until_secs(el cx.Element) i64 {
	u := authz_child(el, 'until') or { return 0 }
	for it in u.items {
		s := authz_secs_of(it)
		if s != 0 {
			return s
		}
	}
	if v := u.attr_val('at') {
		return authz_secs_of(cx.mk_scalar(.string_type, v))
	}
	return 0
}

// authz_revocable_of reads [revocable true/false]; default true (§2.2).
fn authz_revocable_of(el cx.Element) bool {
	r := authz_child(el, 'revocable') or { return true }
	for it in r.items {
		if it.is_scalar_node() {
			v := it.scalar_node().value
			if v.is_bool() {
				return v.bool_value()
			}
		}
		t := authz_node_text(it)
		if t == 'false' {
			return false
		}
		if t == 'true' {
			return true
		}
	}
	return true
}

// authz_over_of reads the [over /path…] scope slice → its CXPath text ('' =
// unrestricted, i.e. covers everything the issuer holds).
fn authz_over_of(el cx.Element) string {
	o := authz_child(el, 'over') or { return '' }
	for it in o.items {
		t := authz_node_text(it)
		if t != '' {
			return t
		}
	}
	if v := o.attr_val('path') {
		return cx.scalar_value_str_public(v)
	}
	return ''
}

// ── [bounds …] parsing (§2.2 — the quantitative budget child) ────────────────

// authz_dur_secs resolves a duration item: an integer is seconds; a string
// takes an s/m/h/d suffix ('90s', '1m', '2h', '1d'). 0 = unparseable.
fn authz_dur_secs(n cx.Node) i64 {
	if n.is_scalar_node() {
		v := n.scalar_node().value
		if v.is_int() {
			return v.int_value()
		}
		if v.is_string() {
			return authz_dur_str_secs(v.string_value())
		}
	}
	if n.is_text_node() {
		return authz_dur_str_secs(n.text_node().value)
	}
	return 0
}

fn authz_dur_str_secs(s string) i64 {
	if s.len < 2 {
		return 0
	}
	unit := s[s.len - 1]
	num := s[..s.len - 1].i64()
	if num <= 0 {
		return 0
	}
	return match unit {
		`s` { num }
		`m` { num * 60 }
		`h` { num * 3600 }
		`d` { num * 86400 }
		else { 0 }
	}
}

// authz_parse_bounds validates a [bounds …] child into the delegation record.
// Conjunct grammar (commands_effects §4 / authz.md §2.2, verbatim):
//   [rate N :per DUR]  — token bucket, capacity N, refill N per DUR
//   [count N]          — monotone, no replenishment
//   [spend AMT::decimal :currency :CUR :per DUR] — carried + ⊆-checked; the
//                        pure decision layer never meters it (commit-point
//                        debit is the effect surface's job)
// Anything else in [bounds …] is CXER4711 — an unenforceable bound must be
// unissuable, never silently void.
fn authz_parse_bounds(el cx.Element, mut rec AuthzDelegation) ! {
	b := authz_child(el, 'bounds') or { return }
	rec.has_bounds = true
	rec.bounds_value = cx.mk_element(b)
	mut any := false
	for it in b.items {
		if !it.is_element() {
			continue
		}
		c := it.element()
		match c.name {
			'rate' {
				mut n := i64(0)
				mut per := i64(0)
				mut saw_per := false
				for sub in c.items {
					if sub.is_scalar_node() && !saw_per {
						v := sub.scalar_node().value
						if v.is_int() {
							n = v.int_value()
						}
					}
					t := authz_node_text(sub)
					if saw_per {
						per = authz_dur_secs(sub)
						saw_per = false
					} else if t == 'per' {
						saw_per = true
					}
				}
				if n < 1 || per < 1 {
					return error('E_AUTHZ_ARG_INVALID: [bounds [rate …]] needs N ≥ 1 and :per DUR (§2.2)')
				}
				rec.b_rate_n = n
				rec.b_rate_per = per
				any = true
			}
			'count' {
				mut n := i64(0)
				for sub in c.items {
					if sub.is_scalar_node() {
						v := sub.scalar_node().value
						if v.is_int() {
							n = v.int_value()
						}
					}
				}
				if n < 1 {
					return error('E_AUTHZ_ARG_INVALID: [bounds [count …]] needs N ≥ 1 (§2.2)')
				}
				rec.b_count = n
				any = true
			}
			'spend' {
				mut amt := f64(0)
				mut cur := ''
				mut per := i64(0)
				mut expect := '' // '' | 'currency' | 'per'
				for sub in c.items {
					if sub.is_scalar_node() && expect == '' {
						// AMOUNT::decimal (§2.2): decimal-ascribed scalars
						// carry string-backed values — read through the
						// f64 view, not raw f64/i64 matching (stream-6 W4:
						// the raw match silently rejected every `100.0`
						// spend bound; authz-072/073 pin the fix).
						a := authz_node_f64(sub)
						if a > 0 {
							amt = a
						}
					}
					t := authz_node_text(sub)
					match expect {
						'currency' {
							cur = t
							expect = ''
						}
						'per' {
							per = authz_dur_secs(sub)
							expect = ''
						}
						else {
							if t == 'currency' {
								expect = 'currency'
							} else if t == 'per' {
								expect = 'per'
							}
						}
					}
				}
				if amt <= 0 || cur == '' {
					return error('E_AUTHZ_ARG_INVALID: [bounds [spend …]] needs AMOUNT > 0 and :currency :CUR (§2.2)')
				}
				rec.b_spend_amt = amt
				rec.b_spend_cur = cur
				rec.b_spend_per = per
				rec.b_has_spend = true
				any = true
			}
			else {
				return error('E_AUTHZ_ARG_INVALID: unknown [bounds …] conjunct [${c.name}] — an unenforceable bound is unissuable (§2.2)')
			}
		}
	}
	if !any {
		return error('E_AUTHZ_ARG_INVALID: [bounds …] names no conjunct (rate/count/spend, §2.2)')
	}
}

// ── slice cover (CXPath prefix containment) ──────────────────────────────────
//
// A grant scoped to `grant_slice` COVERS a request `req_slice` iff the grant is
// unrestricted ('') OR the request path is at-or-below the grant path. We use a
// conservative path-prefix containment over the structural prefix of the
// CXPath (everything up to the first predicate `[`): grant /orders covers
// /orders, /orders/9, /orders/9/lines; it does NOT cover /payments. A grant
// carrying a predicate ([?…]) covers only when its structural prefix covers AND
// the request is not strictly shallower — fail-closed: a request that cannot be
// proven covered is treated as NOT covered. (Predicate-level narrowing beyond
// the structural prefix conservatively requires the request to name the same
// or a deeper path; the predicate itself is a runtime narrowing the bus
// evaluates against state — here we never widen.)
fn authz_path_prefix(p string) string {
	idx := p.index('[') or { return p }
	return p[..idx]
}

fn authz_slice_covers(grant_slice string, req_slice string) bool {
	if grant_slice == '' {
		return true // unrestricted grant covers any slice
	}
	g := authz_path_prefix(grant_slice).trim_right('/')
	r := authz_path_prefix(req_slice).trim_right('/')
	if g == '' {
		return true
	}
	if r == '' {
		// grant is restricted but the request names no slice — fail-closed.
		return false
	}
	if g == r {
		return true
	}
	// r is at-or-below g iff r starts with g + '/'
	return r.starts_with(g + '/')
}

// ── options key sets (README §4.1; cx-private#1812 section 1, case
//    authz-096; RULED: GAPS-1) ─────────────────────────────────────────────
// An options map's key set is closed. Each verb's set is every key any code
// path of that verb reads (authz_store_clock → `as-of`/`now`/`clock`,
// authz_read_request → `as-of`/`require-tier`, authz_context_map /
// authz_stamp_coordinates → `with-context`/`context`/`state`,
// authz_effective_intersect → `envelopes`, authz_meter_readings → `meters`)
// plus every key §3 documents for it (`gate-wellformed?`'s `library`,
// `effective`'s `context` — documented, not yet read). A key outside the set
// is refused under `cx-err:CXER0100`: §8 has no options-error row (CXER4711
// is a mis-shaped ARTIFACT). The context maps themselves (`with-context`,
// `context`, `state`) are the caller's state facts — data, never checked.
// Checked at the cx-facing dispatch only; a V caller of authz_check_impl
// (store_planar_query) is not re-read. Only a `{…}` map is checked:
// authz_opts reads no other value.
const authz_clock_opt_keys = ['as-of', 'now', 'clock']
const authz_check_opt_keys = ['as-of', 'require-tier', 'with-context', 'context', 'state',
	'envelopes', 'meters']
const authz_authorize_opt_keys = ['as-of', 'require-tier', 'with-context', 'context', 'state',
	'envelopes', 'meters', 'raise-on-deny']

fn authz_opts_gate(name string, args []cx.Node) ?cx.Node {
	match name {
		'authz-open' {
			return authz_opts_at(args, 0, 'open', ['tenant', 'grants', 'revoked', 'as-of', 'now',
				'clock'])
		}
		'authz-check' {
			return authz_opts_at(args, 2, 'check', authz_check_opt_keys)
		}
		'authz-dry-run' {
			return authz_opts_at(args, 2, 'dry-run', authz_check_opt_keys)
		}
		'authz-authorize' {
			return authz_opts_at(args, 2, 'authorize', authz_authorize_opt_keys)
		}
		'authz-trace' {
			return authz_opts_at(args, 2, 'trace', ['as-of', 'require-tier', 'with-context', 'context',
				'state'])
		}
		'authz-effective' {
			return authz_opts_at(args, 2, 'effective', ['envelopes', 'context'])
		}
		'authz-gate-wellformed' {
			return authz_opts_at(args, 1, 'gate-wellformed', ['library'])
		}
		'authz-verify-tier' {
			return authz_opts_at(args, 3, 'verify-tier', authz_clock_opt_keys)
		}
		'authz-resolve-cap' {
			return authz_opts_at(args, 2, 'resolve-cap', authz_clock_opt_keys)
		}
		else {
			return none
		}
	}
}

fn authz_opts_at(args []cx.Node, idx int, verb string, allowed []string) ?cx.Node {
	if idx >= args.len || !args[idx].is_map_node() {
		return none
	}
	return opts_refuse_unknown('[\$authz:${verb}]', 'cx-err:CXER0100', args[idx], allowed)
}

// ── primitive dispatch (env-free; authz has no $fn-taking verb, §3) ──────────
pub fn authz_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if !name.starts_with('authz-') {
		return none
	}
	if e := authz_opts_gate(name, args) {
		return e
	}
	match name {
		'authz-open'            { return authz_open_impl(args) }
		'authz-check'           { return authz_check_impl(args, false) }
		'authz-authorize'       { return authz_check_impl(args, true) }
		'authz-find'            { return authz_find_impl(args) }
		'authz-grants-of'       { return authz_grants_of_impl(args) }
		'authz-predicate'       { return authz_predicate_impl(args) }
		'authz-predicates'      { return authz_predicates_impl(args) }
		'authz-gate-wellformed' { return authz_gate_wellformed_impl(args) }
		'authz-verify-tier'     { return authz_verify_tier_impl(args) }
		'authz-effective'       { return authz_effective_impl(args) }
		'authz-dry-run'         { return authz_dry_run_impl(args) }
		'authz-explain'         { return authz_explain_impl(args) }
		'authz-trace'           { return authz_trace_impl(args) }
		'authz-resolve-cap'     { return authz_resolve_cap_impl(args) }
		else                    { return none }
	}
}

// authz_el_attr reads a scalar attribute by name ('' when absent).
pub fn authz_el_attr(el cx.Element, name string) string {
	for a in el.attrs {
		if a.name == name {
			return cx.scalar_value_str_public(a.value)
		}
	}
	return ''
}

pub fn authz_null() cx.Node {
	return cx.mk_null()
}

// ── delegation parsing → AuthzDelegation ─────────────────────────────────────
//
// Parse a `[delegation …]` literal into the in-process record. `want_guardian`
// asserts the guardian/ordinary shape (§7 footnotes 1/2). Returns the record or
// a CXER4711 fault VALUE.
pub fn authz_parse_delegation(arg cx.Node, store_tenant string, want_guardian bool) !&AuthzDelegation {
	if !arg.is_element() || (arg.element()).name != 'delegation' {
		return error('E_AUTHZ_ARG_INVALID: expected a [delegation …] value')
	}
	el := arg.element()
	is_guardian := authz_mode_is_guardian(el)
	if want_guardian && !is_guardian {
		return error('E_AUTHZ_ARG_INVALID: grant-guardian requires a guardian shape ([mode :guardian] + [gate …]); use delegate for an ordinary delegation')
	}
	if !want_guardian && is_guardian {
		return error('E_AUTHZ_ARG_INVALID: a guardian-shaped value (carries [mode :guardian]/[gate …]) must be issued via grant-guardian, not delegate')
	}
	id := authz_leading_id(el)
	if id == '' {
		return error('E_AUTHZ_ARG_INVALID: delegation has no id')
	}
	tenant := authz_tenant_of(el)
	if tenant == '' {
		return error('E_AUTHZ_ARG_INVALID: delegation has no [tenant …]')
	}
	// Tenant is a HARD partition (§4.6): cross-tenant issuance is unissuable.
	if store_tenant != '' && tenant != store_tenant {
		return error('E_AUTHZ_ARG_INVALID: cross-tenant delegation — grant tenant `${tenant}` ≠ store tenant `${store_tenant}` (the partition is structural, §4.6)')
	}
	from_kind, from_id := authz_party(el, 'from')
	to_kind, to_id := authz_party(el, 'to')
	if to_id == '' {
		return error('E_AUTHZ_ARG_INVALID: delegation has no [to …] grantee')
	}
	caps := authz_capabilities(el)
	atten := authz_atten_of(el)
	ponly_el := authz_child(el, 'propose-only') or { cx.Element{} }
	mut rec := &AuthzDelegation{
		id:           id
		tenant:       tenant
		guardian:     is_guardian
		from_kind:    from_kind
		from_id:      from_id
		to_kind:      to_kind
		to_id:        to_id
		capabilities: caps
		over:         authz_over_of(el)
		attenuates:   atten
		until_secs:   authz_until_secs(el)
		revocable:    authz_revocable_of(el)
		revoked:      false
		assurance:    authz_assurance_of(el, 't1')
		propose_only: ponly_el.name == 'propose-only'
		gate:         cx.mk_element(cx.Element{})
		action:       cx.mk_element(cx.Element{})
		value:        arg
	}
	if is_guardian {
		if g := authz_child(el, 'gate') {
			rec.gate = cx.mk_element(g)
		}
		if a := authz_child(el, 'action') {
			rec.action = cx.mk_element(a)
		} else {
			return error('E_AUTHZ_ARG_INVALID: a guardian grant requires a pinned [action …]')
		}
	}
	authz_parse_bounds(el, mut rec)!
	return rec
}

fn authz_atten_of(el cx.Element) string {
	a := authz_child(el, 'attenuates') or { return '' }
	for it in a.items {
		t := authz_node_text(it)
		if t != '' {
			return t
		}
		if it.is_element() && it.element().items.len == 0 && it.element().attrs.len == 0 {
			return it.element_head().name
		}
	}
	return ''
}

// authz_find_rec finds an active-or-revoked delegation record by id in a store.
pub fn authz_find_rec(s &AuthzStore, id string) ?&AuthzDelegation {
	for d in s.delegations {
		if d.id == id {
			return d
		}
	}
	return none
}

// ── attenuation (§4.2) ───────────────────────────────────────────────────────
//
// A new grant's (capabilities ∩ slice) MUST be ⊆ the issuer's own held
// authority — the `[attenuates …]` parent. A principal-rooted grant (no parent)
// is the authority origin (N-TRUST-1) and may convey anything it names (the
// principal IS the source). A grant naming a parent that the issuer does not
// actually hold (active, unrevoked, unexpired, covering the caps+slice) →
// CXER4703.
pub fn authz_attenuation_ok(s &AuthzStore, rec &AuthzDelegation, now_secs i64) bool {
	if rec.attenuates == '' {
		// principal-rooted — the origin of authority. (N-TRUST-1: authority
		// originates from a principal; a from-principal root may convey what it
		// names.) Require the `from` to be a principal for a rootless grant.
		return rec.from_kind == 'principal' || rec.from_kind == ''
	}
	parent := authz_find_rec(s, rec.attenuates) or { return false } // no such parent → cannot attenuate
	if parent.revoked {
		return false
	}
	if parent.until_secs > 0 && now_secs > 0 && now_secs > parent.until_secs {
		return false
	}
	// caps ⊆ parent caps (unless parent is unrestricted on caps — empty caps
	// list means "all the issuer's" only for a principal root, never here).
	for c in rec.capabilities {
		if c !in parent.capabilities {
			return false
		}
	}
	// slice ⊆ parent slice: the parent must COVER the child's slice.
	if !authz_slice_covers(parent.over, rec.over) {
		return false
	}
	// window ⊆ (§4.2 four-axis pin): a child cannot outlive its parent. A
	// child with NO until under a windowed parent INHERITS it at issue
	// (authz_inherit_window) — checked here for the explicit-later case.
	if parent.until_secs > 0 && rec.until_secs > parent.until_secs {
		return false
	}
	// bounds ⊆ (§2.2/§4.2): a child naming its own bounds must name a ⊆
	// budget per conjunct against the nearest bounds-bearing ancestor;
	// absent child bounds = the shared meter (always ⊆).
	if rec.has_bounds {
		if anc := authz_nearest_bounds(s, parent) {
			if !authz_bounds_subset(rec, anc) {
				return false
			}
		}
	}
	return true
}

// authz_nearest_bounds walks up from `start` (inclusive) to the nearest
// bounds-bearing delegation — the meter owner for shared-meter children.
fn authz_nearest_bounds(s &AuthzStore, start &AuthzDelegation) ?&AuthzDelegation {
	mut cur := start
	mut seen := map[string]bool{}
	for {
		if seen[cur.id] {
			return none
		}
		seen[cur.id] = true
		if cur.has_bounds {
			return cur
		}
		if cur.attenuates == '' {
			return none
		}
		cur = authz_find_rec(s, cur.attenuates) or { return none }
	}
	return none
}

// authz_bounds_subset — per-conjunct ⊆ (a bound never widens): rate compares
// both capacity (N) and per-second refill (cross-multiplied, no float);
// count compares the monotone total; spend compares amount at equal currency
// and at-most-equal window — an incomparable spend pair (currency mismatch)
// is FAIL-CLOSED (cannot prove ⊆).
fn authz_bounds_subset(child &AuthzDelegation, parent &AuthzDelegation) bool {
	if child.b_rate_per > 0 && parent.b_rate_per > 0 {
		if child.b_rate_n > parent.b_rate_n {
			return false
		}
		// child refill rate ≤ parent's: c_n/c_per ≤ p_n/p_per
		if child.b_rate_n * parent.b_rate_per > parent.b_rate_n * child.b_rate_per {
			return false
		}
	}
	if child.b_count > 0 && parent.b_count > 0 && child.b_count > parent.b_count {
		return false
	}
	if child.b_has_spend && parent.b_has_spend {
		if child.b_spend_cur != parent.b_spend_cur {
			return false
		}
		if child.b_spend_amt > parent.b_spend_amt {
			return false
		}
		if parent.b_spend_per > 0 && (child.b_spend_per == 0 || child.b_spend_per > parent.b_spend_per) {
			return false
		}
	}
	return true
}

// authz_inherit_window — a child with NO [until] under a windowed parent
// inherits the parent's window at issue (§4.2: it cannot outlive it).
pub fn authz_inherit_window(s &AuthzStore, mut rec AuthzDelegation) {
	if rec.attenuates == '' || rec.until_secs != 0 {
		return
	}
	parent := authz_find_rec(s, rec.attenuates) or { return }
	if parent.until_secs > 0 {
		rec.until_secs = parent.until_secs
	}
}

// authz_issue_basis names the §2.6 authority basis of an issuance: the
// [attenuates …] parent id, or `principal` for a principal-rooted grant.
pub fn authz_issue_basis(rec &AuthzDelegation) string {
	if rec.attenuates != '' {
		return rec.attenuates
	}
	return 'principal'
}

// authz_store_clock reads an `as-of`/`now`/`clock` instant from a trailing opts
// arg at index `idx` (Unix secs; 0 = no clock, i.e. nothing has expired).
pub fn authz_store_clock(args []cx.Node, idx int) i64 {
	if args.len <= idx {
		return 0
	}
	cfg := authz_opts(args[idx])
	mut t := authz_opt_secs(cfg, 'as-of')
	if t == 0 {
		t = authz_opt_secs(cfg, 'now')
	}
	if t == 0 {
		t = authz_opt_secs(cfg, 'clock')
	}
	return t
}

// authz_tier_satisfiable — an irreversible capability must be T2 (§2.7). We
// recognize irreversibility by an `irreversible` marker on the grant or a
// conventional capability-name prefix. Conservative/fail-closed: an
// irreversibly-marked grant below T2 fails.
pub fn authz_tier_satisfiable(rec &AuthzDelegation) bool {
	mut irreversible := false
	if rec.value.is_element() {
		el := rec.value.element()
		if _ := authz_child(el, 'irreversible') {
			irreversible = true
		}
		for it in el.items {
			if it.is_element() && it.element_head().name == 'capabilities' {
				if v := it.element().attr_val('irreversible') {
					if cx.scalar_value_str_public(v) == 'true' {
						irreversible = true
					}
				}
			}
		}
	}
	if irreversible && rec.assurance != 't2' {
		return false
	}
	return true
}

// ── gate validation — the two-validator + bright-line (§2.8 / §4.4) ──────────
//
// Returns an [err] (CXER4701/4702/4706) on failure, or a [valid] element on
// success. This is the function grant-guardian + gate-wellformed? share.
pub fn authz_validate_gate(gate cx.Node) cx.Node {
	if !gate.is_element() || (gate.element()).name != 'gate' {
		return mk_err(authz_err_gate_illformed, 'E_AUTHZ_GATE_ILLFORMED: expected a [gate …] value')
	}
	el := gate.element()
	bright_line_violation, incapacity_count := authz_gate_scan(el)
	if bright_line_violation != '' {
		// a refusal-trigger or an unknown/inline predicate.
		if bright_line_violation.starts_with('refusal:') {
			return mk_err(authz_err_refusal_trigger, 'E_AUTHZ_REFUSAL_TRIGGER: gate leaf `${bright_line_violation[8..]}` branches on a principal\'s choice — the bright line: a refusal-triggered grant is unexpressible (§4.4)')
		}
		if bright_line_violation.starts_with('unknown:') {
			return mk_err(authz_err_unknown_pred, 'E_AUTHZ_UNKNOWN_PREDICATE: gate references `${bright_line_violation[8..]}` — not in the signed library; inline/ad-hoc incapacity logic is rejected (§2.3/§3.5)')
		}
		return mk_err(authz_err_gate_illformed, 'E_AUTHZ_GATE_ILLFORMED: ${bright_line_violation}')
	}
	if incapacity_count < 1 {
		return mk_err(authz_err_gate_illformed, 'E_AUTHZ_GATE_ILLFORMED: a gate needs ≥ 1 incapacity predicate — a state-only gate could fire while the principal is present and declining (§4.4)')
	}
	return cx.mk_element(cx.Element{ name: 'valid' })
}

// authz_gate_scan walks the gate's combinator tree (all/any over
// incapacity/state leaves), counting incapacity leaves and detecting bright-
// line violations. Returns '' when clean, or a tagged reason
// ('refusal:<leaf>' / 'unknown:<name@version>' / a free-form ill-formed msg).
fn authz_gate_scan(el cx.Element) (string, int) {
	mut incapacity_count := 0
	for it in el.items {
		if !it.is_element() {
			// A non-element gate term is a BRIGHT-LINE violation, not something
			// to skip. The critical case: `not` is the CX symbolic operator, so
			// `[not [incapacity x]]` written in a gate is EAGERLY EVALUATED to a
			// bare scalar `false` before authz ever sees the gate — the old
			// `continue` then silently dropped that term, weakening (potentially
			// WIDENING) a multi-term gate with zero diagnostic. `not` is NOT an
			// admissible gate combinator (§2.2 narrowed to all/any over
			// incapacity/state); a collapsed scalar term is rejected fail-closed.
			if it.is_scalar_node() {
				return 'a gate term collapsed to a bare scalar — `not`/operator forms are not gate combinators; a gate is all/any over incapacity/state leaves only (§2.2)', incapacity_count
			}
			continue
		}
		child := it.element()
		match child.name {
			'all', 'any' {
				r, c := authz_gate_scan(child)
				incapacity_count += c
				if r != '' {
					return r, incapacity_count
				}
			}
			'incapacity' {
				// must resolve by name@version in the signed library (§2.3).
				nv := authz_incapacity_name_version(child)
				if nv == '' {
					return 'unknown:(inline)', incapacity_count
				}
				if !authz_predicate_known(nv) {
					return 'unknown:${nv}', incapacity_count
				}
				incapacity_count++
			}
			'state' {
				// a harm/world threshold — always allowed (ANDed in only, but
				// the ≥1-incapacity rule is enforced by the caller).
			}
			else {
				// any other leaf naming a principal's CHOICE is the bright line.
				if child.name in authz_refusal_leaves {
					return 'refusal:${child.name}', incapacity_count
				}
				return 'unrecognized gate leaf `${child.name}` — only `incapacity`/`state` leaves and `all`/`any` combinators are admissible (§2.2)', incapacity_count
			}
		}
	}
	return '', incapacity_count
}

// authz_incapacity_name_version reads the name@version a leaf references:
// [incapacity [no-ack-within@v1 …]] or [incapacity name=no-ack-within version=v1].
fn authz_incapacity_name_version(el cx.Element) string {
	// child element whose name carries name@version or just name.
	for it in el.items {
		if it.is_element() {
			n := it.element_head().name
			if n.contains('@') {
				return n
			}
			if n != '' {
				// bare name — default to the bundled library version.
				ver := it.element().attr('version')
				if ver != '' {
					return '${n}@${ver}'
				}
				return '${n}@${authz_library_version}'
			}
		}
		st := authz_node_text(it)
		if st != '' {
			if st.contains('@') {
				return st
			}
			return '${st}@${authz_library_version}'
		}
	}
	if v := el.attr_val('name') {
		name := cx.scalar_value_str_public(v)
		ver := el.attr('version')
		if name != '' {
			if ver != '' {
				return '${name}@${ver}'
			}
			return '${name}@${authz_library_version}'
		}
	}
	return ''
}

fn authz_split_name_version(nv string) (string, string) {
	idx := nv.index('@') or { return nv, '' }
	return nv[..idx], nv[idx + 1..]
}

fn authz_find_predicate(nv string) ?AuthzPredicate {
	name, ver := authz_split_name_version(nv)
	for p in authz_bundled_predicates {
		if p.name == name && (ver == '' || p.version == ver) {
			return p
		}
	}
	return none
}

fn authz_predicate_known(nv string) bool {
	authz_find_predicate(nv) or { return false }
	return true
}

// ── §3.1 `open` — the PURE, IN-MEMORY trust store (RULED: RS-23) ─────────────
//
// D25b. RS-13 left the OPEN verb above the rings with everything that appends,
// so a program that only DECIDES still could not obtain an authority store
// without importing `cx-platform/authz-store`: the decision corpus carried a
// per-case ring override on 35 of its 39 cases and the Ring-1 lane graded four.
// `open` is the decision half's own constructor over the IN-MEMORY tier — the
// capability-free substrate, the posture `mem://` names for `store` and
// `journal`. Nothing is bound, nothing is replayed, nothing outlives the
// process, and no capability is required. The JOURNALED constructor keeps its
// own name and its own module: `[$authz-store:store]` still binds and replays
// the `authz` stream, and is still the only way to reach the durable tier.
//
// THE BASIS IS DATA. A store is useless to a decision without a basis, and
// every verb that APPENDS one is Ring 2 by RS-13. So `open` is told its basis
// rather than having it issued into it: `opts.grants` is a sequence of
// `[delegation …]` values seeded in receive order through exactly the
// validators `delegate` / `grant-guardian` run — shape, the tenant partition,
// gate well-formedness and the bright line, the assurance tier, attenuation
// and window inheritance — and `opts.revoked` is a sequence of ids marked
// revoked after the seeding (revocation is absence for `check`, §2.5).
// A refused grant refuses the OPEN, fail-closed, with the same error code the
// durable tier raises for the same value.
fn authz_open_impl(args []cx.Node) cx.Node {
	cfg := if args.len > 0 { authz_opts(args[0]) } else { map[string]cx.Node{} }
	tenant := authz_opt_str(cfg, 'tenant', '')
	if tenant == '' {
		return mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: open requires a `tenant` (the hard partition, §4.6)')
	}
	mut s := &AuthzStore{
		tenant:      tenant
		is_open:     true
		delegations: []&AuthzDelegation{}
	}
	// The registry id is taken FIRST, as `store` takes it: registration is not
	// observable until the handle element is returned, so a refused seeding
	// below simply leaves an unreachable id.
	id := authz_register(s)
	now_secs := authz_store_clock(args, 0)
	if gn := cfg['grants'] {
		items, is_seq := seq_items(gn)
		grants := if is_seq { items } else { [gn] }
		for g in grants {
			if fault := authz_seed_grant(mut s, g, now_secs) {
				return fault
			}
		}
	}
	if rn := cfg['revoked'] {
		items, is_seq := seq_items(rn)
		ids := if is_seq { items } else { [rn] }
		for r in ids {
			rid := authz_arg_str(r) or {
				return mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: open opts.revoked expects delegation id strings')
			}
			authz_grants_mark_revoked(mut s, rid)
		}
	}
	return authz_store_element(id, s)
}

// authz_seed_grant issues ONE `[delegation …]` into an opening in-memory
// store. It is `authz_delegate_impl` / `authz_grant_guardian_impl` with the
// journal append removed and nothing else changed — the same validators in the
// same order — so a value the durable tier refuses CXER4703 is refused
// CXER4703 here. Returns the fault err VALUE, or none on success.
fn authz_seed_grant(mut s AuthzStore, n cx.Node, now_secs i64) ?cx.Node {
	if !n.is_element() || (n.element()).name != 'delegation' {
		return mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: open opts.grants expects [delegation …] values')
	}
	// Which of the two issuing verbs this value would have taken is READ off
	// the value, because `open` is one door for both (the guardian shape is IN
	// the value, §2.2) — never a second opts key the author could get wrong.
	guardian := authz_mode_is_guardian(n.element())
	rec := authz_parse_delegation(n, s.tenant, guardian) or {
		return mk_err(authz_err_arg_invalid, err.msg())
	}
	if guardian {
		// the two-validator authoring check (§2.8): a bad grant is never stored.
		gate_check := authz_validate_gate(rec.gate)
		if is_err_value(gate_check) {
			return gate_check // CXER4701 / 4702 / 4706
		}
		if rec.assurance == 't0' {
			return mk_err(authz_err_verify_failed, 'E_AUTHZ_VERIFY_FAILED: a guardian grant is T1 minimum — a T0 (session-attributed) guardian grant is rejected at authoring (§2.7)')
		}
		if !authz_tier_satisfiable(rec) {
			return mk_err(authz_err_verify_failed, 'E_AUTHZ_VERIFY_FAILED: irreversible capability requires T2 co-signing (M-of-N), grant declares ${rec.assurance}')
		}
	}
	// #1024's read-then-write shape, unchanged: both basis reads under one read
	// bracket, the append under the write lock after the release.
	authz_grants_rlock()
	atten_ok := authz_attenuation_ok(s, rec, now_secs)
	mut nrec := rec
	if atten_ok {
		authz_inherit_window(s, mut nrec)
	}
	authz_grants_runlock()
	if !atten_ok {
		return mk_err(authz_err_escalation, 'E_AUTHZ_ESCALATION: the grant conveys more than the issuer holds (attenuation violation, §4.2)')
	}
	authz_grants_append(mut s, rec)
	return none
}

// ── §3.4 check / authorize / find / grants-of ────────────────────────────────
//
// The PEP decision function. PURE over the materialized store snapshot; returns
// a present [permit]/[deny] VALUE. `strict` is the `authorize` alias: with
// opts.raise-on-deny=true it RAISES CXER4700 carrying the [deny].
pub fn authz_check_impl(args []cx.Node, strict bool) cx.Node {
	if args.len < 2 {
		return mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: check expects (store, request)')
	}
	s := authz_store_from_arg(args[0]) or {
		return if err.msg() == 'closed' {
			mk_err(authz_err_handle_closed, 'E_AUTHZ_HANDLE_CLOSED: check on a closed authority store')
		} else {
			mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: check expects an open [authz-store] handle')
		}
	}
	if !args[1].is_element() || (args[1].element()).name != 'authz-request' {
		return mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: check expects an [authz-request …] value')
	}
	req := args[1].element()
	cfg := if args.len > 2 { authz_opts(args[2]) } else { map[string]cx.Node{} }
	// Stream 8 (bitemporal L121): the decision value carries both temporal
	// coordinates when the caller supplies them — see authz_stamp_coordinates.
	//
	// #1024: the ENTIRE decision runs under one read bracket. authz_decide walks
	// the basis twice (the individual capability union, then the grant scan) and
	// chases [attenuates] chains between them, so a bracket per walk would be
	// memory-safe but could still decide against two different bases. Nothing in
	// authz_decide does I/O or re-enters a verb — it is the pure PEP — so the
	// whole call is bracketable, and a decision that PERMITS is then a decision
	// some single state of the basis actually authorized.
	authz_grants_rlock()
	verdict := authz_decide(s, req, cfg)
	authz_grants_runlock()
	decision := authz_stamp_coordinates(verdict, cfg)
	if strict && authz_opt_bool(cfg, 'raise-on-deny', false) {
		if decision.is_element() && (decision.element()).name == 'deny' {
			// a budget-exhausted deny raises its own carried code (CXER4713,
			// §2.2/§8); every other denial raises the canonical CXER4700.
			mut dcode := authz_err_unauthorized
			mut msg := 'E_AUTHZ_UNAUTHORIZED: authorization denied (raise-on-deny)'
			for it in (decision.element()).items {
				if it.is_element() && it.element_head().name == 'code' && it.element().items.len > 0 {
					if authz_node_text(it.element().items[0]) == authz_err_budget {
						dcode = authz_err_budget
						msg = 'E_AUTHZ_BUDGET_EXHAUSTED: budget exhausted (raise-on-deny)'
					}
				}
			}
			return authz_err_with_cause(dcode, msg, decision)
		}
	}
	return decision
}

// authz_request fields.
struct AuthzReq {
	actor_kind string
	actor_id   string
	capability string
	slice      string
	tenant     string
	as_of      i64
	require_tier string
	// [basis 'cap:…'] (RULED: 1265-WF-40b) — the PRESENTED delegation the
	// request is made under. Optional: absent, the decision is exactly what
	// it was before the conjunct existed. Present, the permitting chain must
	// pass THROUGH it, which is what makes a RECORDED basis load-bearing
	// rather than decoration (§3.4).
	basis      string
}

fn authz_read_request(req cx.Element, cfg map[string]cx.Node) AuthzReq {
	ak, ai := authz_party(req, 'actor')
	mut cap := ''
	if c := authz_child(req, 'capability') {
		cap = authz_party_id(c)
		if cap == '' {
			cap = c.attr('name')
		}
	}
	mut slice := ''
	if sl := authz_child(req, 'slice') {
		for it in sl.items {
			t := authz_node_text(it)
			if t != '' {
				slice = t
			}
		}
		if slice == '' {
			slice = sl.attr('path')
		}
	}
	tenant := authz_tenant_of(req)
	mut as_of := authz_until_secs_field(req, 'as-of')
	if as_of == 0 {
		as_of = authz_opt_secs(cfg, 'as-of')
	}
	mut tier := ''
	if rt := authz_child(req, 'require-tier') {
		for it in rt.items {
			t := authz_node_text(it)
			if t != '' {
				tier = t.to_lower()
			}
		}
	}
	if tier == '' {
		tier = authz_opt_str(cfg, 'require-tier', '').to_lower()
	}
	mut basis := ''
	if bs := authz_child(req, 'basis') {
		for it in bs.items {
			t := authz_node_text(it)
			if t != '' {
				basis = t
			}
		}
		if basis == '' {
			basis = bs.attr('ref')
		}
	}
	return AuthzReq{
		actor_kind:   ak
		actor_id:     ai
		capability:   cap
		slice:        slice
		tenant:       tenant
		as_of:        as_of
		require_tier: tier
		basis:        basis
	}
}

fn authz_until_secs_field(el cx.Element, field string) i64 {
	c := authz_child(el, field) or { return 0 }
	for it in c.items {
		s := authz_secs_of(it)
		if s != 0 {
			return s
		}
	}
	return 0
}

// authz_basis_delegation_id resolves a presented `cap:` basis to the id of the
// LIVE delegation it addresses — '' when it addresses none. Liveness is the
// point: a revoked artifact is absent (§2.5), so a basis revoked since the run
// recorded it resolves to nothing and the decision refuses. This is
// resolve-cap's walk (L114) without its lock and without its [err] shape: the
// caller here is authz_decide, which is TOTAL and brackets its own reads.
fn authz_basis_delegation_id(s &AuthzStore, basis string) string {
	if !basis.starts_with('cap:') {
		return '' // one spelling: `cap:` is the trust-input domain separator
	}
	want := basis[4..]
	for d in s.delegations {
		if d.revoked {
			continue
		}
		addr_n := code.value_tier1_address(d.value)
		if is_err_value(addr_n) {
			continue
		}
		if authz_scalar_text(addr_n) == want {
			return d.id
		}
	}
	return ''
}

// authz_pep_decide is THE policy-enforcement-point routine: it builds the
// [authz-request …] and asks authz_decide for the answer, under the #997 read
// bracket. One decider (authz_decide), one PEP routine, N callers — that is
// what "bus-side" means in substance (RULED: 1265-WF-40b, correcting the
// worker's letter 4). Its callers today are the XAP cascade's intent path
// (xap_pep_admits, which supplies the runtime store and no basis) and the flow
// act path (coord_flow_perform, which supplies opts.authz and the RUN's
// recorded basis). Neither re-implements the decision, and flow adds no
// capability of its own (authz.cx:5-8).
//
// The bracket is the same one xap_pep_admits held: readers do not exclude each
// other, so the fan-out is unchanged, and a dial excludes them all — which is
// what makes a decision run wholly before or wholly after a basis mutation and
// never over a half-grown one.
pub fn authz_pep_decide(s &AuthzStore, actor_kind string, actor_id string, capability string, slice string, tenant string, basis string) cx.Node {
	mut items := [
		cx.mk_element(cx.Element{
			name:  'actor'
			attrs: [authz_str_attr('kind', actor_kind), authz_str_attr('id', actor_id)]
		}),
		cx.mk_element(cx.Element{
			name:  'capability'
			attrs: [authz_str_attr('name', capability)]
		}),
	]
	if slice != '' {
		items << cx.mk_element(cx.Element{
			name:  'slice'
			attrs: [authz_str_attr('path', slice)]
		})
	}
	if tenant != '' {
		items << cx.mk_element(cx.Element{
			name:  'tenant'
			attrs: [authz_str_attr('id', tenant)]
		})
	}
	if basis != '' {
		items << cx.mk_element(cx.Element{
			name:  'basis'
			attrs: [authz_str_attr('ref', basis)]
		})
	}
	req := cx.Element{
		name:  'authz-request'
		items: items
	}
	authz_grants_rlock()
	decision := authz_decide(s, req, map[string]cx.Node{})
	authz_grants_runlock()
	return decision
}

// authz_decision_reason names a [deny …]'s failing conjunct (':no-grant',
// ':basis-not-in-chain', …) so a refusal recorded on a flow step says WHICH
// conjunct failed (D-C1). '' for a permit or a shape that is neither.
pub fn authz_decision_reason(d cx.Node) string {
	if !d.is_element() {
		return ''
	}
	el := d.element()
	for it in el.items {
		if it.is_element() && it.element_head().name == 'reason' {
			for sub in it.element().items {
				t := authz_node_text(sub)
				if t != '' {
					return t
				}
			}
		}
	}
	return ''
}

// authz_pep_permits is authz_pep_decide's boolean face — the shape the
// cascade's admission check wants.
pub fn authz_pep_permits(s &AuthzStore, actor_kind string, actor_id string, capability string, slice string, tenant string, basis string) bool {
	d := authz_pep_decide(s, actor_kind, actor_id, capability, slice, tenant, basis)
	return d.is_element() && (d.element()).name == 'permit'
}

// authz_decide is the total decision (§3.4). It returns a present [permit] or
// [deny] VALUE — never absence, never null, never [err] (faults are caught by
// authz_check_impl's argument validation upstream).
pub fn authz_decide(s &AuthzStore, req cx.Element, cfg map[string]cx.Node) cx.Node {
	r := authz_read_request(req, cfg)
	if r.actor_id == '' || r.capability == '' {
		return authz_deny(r, 'malformed-request', cx.mk_element(cx.Element{}))
	}
	// tenant is the hard partition (§4.6).
	if r.tenant != '' && r.tenant != s.tenant {
		return authz_deny(r, 'tenant-mismatch', cx.mk_element(cx.Element{}))
	}
	// group membership INDETERMINATE (RULED: 1406-b) — checked before the
	// grant scan, because the answer does not depend on which grant would
	// have matched: what the decision does not know, it does not authorize
	// over. A binding with no marker is unaffected, so this costs an
	// ordinary decision one attribute read.
	if src := authz_groups_overage(req) {
		mut extra := []cx.Node{}
		if src != '' {
			extra << authz_kv('source', authz_str(src))
		}
		return authz_deny_coded(r, 'groups-indeterminate', authz_err_unauthorized, extra)
	}
	// the PRESENTED basis (RULED: 1265-WF-40b), resolved BEFORE the grant
	// scan so a basis that names nothing live refuses once rather than once
	// per candidate. `cap:` is the ONE spelling — the domain separator for
	// trust inputs (`core/commands_effects.md` §6, L114) — and resolution is
	// fail-closed in the decision layer's TOTAL shape: a [deny] VALUE, never
	// an absence and never an [err] (§3.4). A revoked artifact resolves to
	// nothing, so a basis revoked since the run recorded it stops admitting.
	mut basis_id := ''
	if r.basis != '' {
		basis_id = authz_basis_delegation_id(s, r.basis)
		if basis_id == '' {
			return authz_deny(r, 'basis-unresolved', cx.mk_element(cx.Element{}))
		}
	}
	// the effective envelope clamps every decision (§3.6). We clamp ONLY when a
	// recorded envelope is actually in force (most-restrictive-wins); absent an
	// envelope the individual grants gate directly.
	mut indiv := []string{}
	for d in s.delegations {
		if !d.revoked && d.to_id == r.actor_id {
			for c in d.capabilities {
				if c !in indiv {
					indiv << c
				}
			}
		}
	}
	envelope, envelope_constrains := authz_effective_intersect(s, r.actor_id, indiv, cfg)
	// walk every grant to the actor for an unbroken, unrevoked, unexpired,
	// attenuating, principal-rooted chain conveying `capability` over a slice
	// that covers `slice`, at the required tier, with the gate holding.
	meters := authz_meter_readings(cfg)
	mut best_reason := 'no-grant'
	mut budget_conjunct := ''
	mut budget_retry := i64(0)
	for d in s.delegations {
		if d.to_id != r.actor_id {
			continue
		}
		if d.to_kind != '' && r.actor_kind != '' && d.to_kind != r.actor_kind {
			continue
		}
		if d.revoked {
			continue // revocation is absence — keep scanning (§2.5)
		}
		if r.capability !in d.capabilities {
			continue
		}
		if !authz_slice_covers(d.over, r.slice) {
			if best_reason == 'no-grant' {
				best_reason = 'out-of-slice'
			}
			continue
		}
		// expiry (§2.5: in check, expiry is a [deny [reason :expired]] value).
		if d.until_secs > 0 && r.as_of > 0 && r.as_of > d.until_secs {
			if best_reason == 'no-grant' || best_reason == 'out-of-slice' {
				best_reason = 'expired'
			}
			continue
		}
		// tier (§2.7): the grant's assurance must meet the required tier.
		if !authz_tier_meets(d.assurance, r.require_tier) {
			best_reason = 'tier-unmet'
			continue
		}
		// principal-rooted, attenuating chain (N-TRUST-1, §4.1).
		via := authz_chain_to_principal(s, d, r.as_of)
		if via.len == 0 {
			if best_reason == 'no-grant' { best_reason = 'no-principal-root' }
			continue
		}
		// the basis conjunct (RULED: 1265-WF-40b): the permitting chain must
		// pass THROUGH the presented delegation. `via` is that chain,
		// root-first, so membership is the whole test — the basis may be the
		// grant itself or any ancestor it attenuates, and authority the actor
		// holds down some OTHER chain is not laundered into this request
		// (1265-PB-1). It RESTRICTS and never enables: every other conjunct
		// still has to hold, and another grant may still permit, so this
		// keeps scanning exactly as the conjuncts above it do.
		if basis_id != '' && basis_id !in via {
			if best_reason == 'no-grant' || best_reason == 'out-of-slice' {
				best_reason = 'basis-not-in-chain'
			}
			continue
		}
		// guardian: the gate must hold as-of, and only the pinned action (§3.3).
		if d.guardian {
			if !authz_action_matches(d, r) {
				best_reason = 'action-not-pinned'
				continue
			}
			if !authz_gate_holds(d.gate, cfg) {
				best_reason = 'gate-not-holding'
				continue
			}
		}
		// envelope clamp (§3.6): when a recorded envelope is in force the
		// capability must be within the effective allowed-set (most-restrictive-
		// wins); absent an envelope the individual grants gate directly.
		if envelope_constrains && r.capability !in envelope {
			best_reason = 'envelope-clamped'
			continue
		}
		// budget (§2.2): every bounds-bearing link on this chain must have
		// meter headroom — the last conjunct checked (D-C1: independent of
		// scope), so the denial names exactly what failed. Another grant may
		// still convey the capability with headroom: keep scanning.
		bv := authz_budget_check(s, d, meters)
		if bv.exhausted {
			best_reason = 'budget-exhausted'
			budget_conjunct = bv.conjunct
			budget_retry = bv.retry_after
			continue
		}
		// PERMIT.
		return authz_permit(d, via, r)
	}
	if best_reason == 'budget-exhausted' {
		mut extra := [authz_kv('conjunct', authz_atom(budget_conjunct))]
		if budget_retry > 0 {
			extra << authz_kv('retry-after', authz_int(budget_retry))
		}
		return authz_deny_coded(r, 'budget-exhausted', authz_err_budget, extra)
	}
	return authz_deny(r, best_reason, cx.mk_element(cx.Element{}))
}

// ── budget meters (§2.2 — the PEP reads the meter as supplied context) ──────
//
// The decision layer STAYS PURE: meter state arrives in the opts as
// `{meters: [meters [meter id=… tokens=… count-used=…]…]}` — the
// materialized-snapshot posture (commands_effects §4). An ABSENT meter
// reading is a FRESH meter (no recorded usage): meters RESTRICT authority,
// so absence of usage records means unspent budget — unlike gate evidence,
// which ENABLES authority and is absent-means-false.
struct AuthzMeterReading {
	has_tokens bool
	tokens     f64
	count_used i64
	// spend axis (stream 6 W4, R11): supplied by the meter fold so a
	// PEP-side denial can name ANY failing conjunct (D-C1). Absent =
	// no recorded spend (fresh, like the other axes).
	has_spend  bool
	spend_used f64
}

fn authz_meter_readings(cfg map[string]cx.Node) map[string]AuthzMeterReading {
	mut out := map[string]AuthzMeterReading{}
	n := cfg['meters'] or { return out }
	if !n.is_element() {
		return out
	}
	for it in (n.element()).items {
		if it.is_element() && it.element_head().name == 'meter' {
			id := it.element().attr('id')
			if id == '' {
				continue
			}
			mut rd := AuthzMeterReading{}
			if tv := it.element().attr_val('tokens') {
				rd = AuthzMeterReading{
					...rd
					has_tokens: true
					tokens:     authz_node_f64(cx.mk_scalar(.string_type, tv))
				}
			}
			if cv := it.element().attr_val('count-used') {
				mut cu := i64(0)
				if cv.is_int() {
					cu = cv.int_value()
				}
				rd = AuthzMeterReading{
					...rd
					count_used: cu
				}
			}
			if sv := it.element().attr_val('spend-used') {
				rd = AuthzMeterReading{
					...rd
					has_spend:  true
					spend_used: authz_node_f64(cx.mk_scalar(.string_type, sv))
				}
			}
			out[id] = rd
		}
	}
	return out
}

struct AuthzBudgetVerdict {
	exhausted   bool
	conjunct    string // 'rate' | 'count'
	retry_after i64    // secs; 0 = none (count never replenishes)
}

// authz_budget_check walks the chain from the granting delegation up,
// checking EVERY bounds-bearing link against its meter reading — a shared
// pool governs its whole subtree, and a child's own bounds ADD a cap, never
// replace the pool (a pool never multiplies authority, §2.2).
fn authz_budget_check(s &AuthzStore, d &AuthzDelegation, meters map[string]AuthzMeterReading) AuthzBudgetVerdict {
	mut cur := d
	mut seen := map[string]bool{}
	for {
		if seen[cur.id] {
			break
		}
		seen[cur.id] = true
		if cur.has_bounds {
			rd := meters[cur.id] or { AuthzMeterReading{} } // absent = fresh
			if cur.b_count > 0 && rd.count_used >= cur.b_count {
				return AuthzBudgetVerdict{
					exhausted: true
					conjunct:  'count'
				}
			}
			// spend (stream 6 W4, R11): exhausted when the window's
			// recorded spend has reached the limit — no retry-after
			// (only rate replenishes, the §8 rule; the window turnover
			// is the caller's clock concern).
			if cur.b_has_spend && rd.has_spend && rd.spend_used >= cur.b_spend_amt {
				return AuthzBudgetVerdict{
					exhausted: true
					conjunct:  'spend'
				}
			}
			if cur.b_rate_per > 0 {
				tokens := if rd.has_tokens { rd.tokens } else { f64(cur.b_rate_n) }
				if tokens < 1.0 {
					// retry-after = the bucket's next-token interval:
					// (1 - tokens) at a refill rate of N per PER seconds.
					raf := (1.0 - tokens) * f64(cur.b_rate_per) / f64(cur.b_rate_n)
					mut ra := i64(raf)
					if f64(ra) < raf {
						ra++
					}
					if ra < 1 {
						ra = 1
					}
					return AuthzBudgetVerdict{
						exhausted:   true
						conjunct:    'rate'
						retry_after: ra
					}
				}
			}
		}
		if cur.attenuates == '' {
			break
		}
		cur = authz_find_rec(s, cur.attenuates) or { break }
	}
	return AuthzBudgetVerdict{}
}

// authz_tier_meets — does an assurance tier meet a required tier? Ordering
// t0 < t1 < t2. An empty required tier accepts any. Fail-closed: an
// unrecognized assurance is treated as t0 (weakest).
fn authz_tier_rank(t string) int {
	return match t {
		't2' { 2 }
		't1' { 1 }
		't0' { 0 }
		else { 0 }
	}
}

fn authz_tier_meets(assurance string, required string) bool {
	if required == '' {
		return true
	}
	return authz_tier_rank(assurance) >= authz_tier_rank(required)
}

// authz_chain_to_principal walks the [attenuates …] chain to a principal root,
// returning the ordered list of delegation ids (root-first) or [] if the chain
// is broken / not principal-rooted / a link is revoked-or-expired. N-TRUST-1.
pub fn authz_chain_to_principal(s &AuthzStore, start &AuthzDelegation, as_of i64) []string {
	mut chain := []string{}
	mut cur := start
	mut seen := map[string]bool{}
	for {
		if seen[cur.id] {
			return [] // cycle → broken
		}
		seen[cur.id] = true
		if cur.revoked {
			return []
		}
		if cur.until_secs > 0 && as_of > 0 && as_of > cur.until_secs {
			return []
		}
		chain.prepend(cur.id)
		if cur.attenuates == '' {
			// root: must originate from a principal (N-TRUST-1).
			if cur.from_kind == 'principal' || cur.from_kind == '' {
				return chain
			}
			return []
		}
		parent := authz_find_rec(s, cur.attenuates) or { return [] }
		cur = parent
	}
	return []
}

// authz_action_matches — a guardian grant permits ONLY its pinned [action …].
// The request capability must match the pinned action's intent.
fn authz_action_matches(d &AuthzDelegation, r AuthzReq) bool {
	if !d.action.is_element() {
		return false
	}
	act := d.action.element()
	// [action [do :pause-payment-gateway]] — the do-intent atom names the cap.
	for it in act.items {
		if it.is_element() {
			// [do :cap] → the atom child names the capability.
			for sub in it.element().items {
				if authz_node_text(sub) == r.capability {
					return true
				}
			}
			if it.element_head().name == r.capability {
				return true
			}
		}
	}
	// A guardian grant permits ONLY its pinned [action …] (§3.3/§4.4): if the
	// requested capability is not the pinned action, it is NOT permitted — even
	// when it appears in the grant's capability set. FAIL-CLOSED.
	return false
}

// authz_gate_holds evaluates a guardian gate as-of the decision context (§3.4).
// FAIL-CLOSED: an incapacity predicate's truth comes ONLY from the supplied
// context (opts.with-context / opts.context / opts.state); ABSENT evidence =
// FALSE (the principal is presumed present — falsifiable-by-presence, §4.4
// invariant 3). A `state` threshold is read from the same context.
fn authz_gate_holds(gate cx.Node, cfg map[string]cx.Node) bool {
	if !gate.is_element() {
		return false
	}
	ctx := authz_context_map(cfg)
	return authz_gate_eval(gate.element(), ctx)
}

// authz_context_map lifts opts.with-context / context / state (a map value or
// a [context …] element) into a flat name→truthiness map. A key present and
// truthy asserts that fact (e.g. `no-ack-within` true, `charge-error-rate` 0.2).
fn authz_context_map(cfg map[string]cx.Node) map[string]cx.Node {
	mut ctx := map[string]cx.Node{}
	for key in ['with-context', 'context', 'state'] {
		n := cfg[key] or { continue }
		if n.is_map_node() {
			for e in n.map_entries() {
				if e.is_decl() {
					continue
				}
				ctx[e.key_str()] = e.value
			}
		} else if n.is_element() {
			for it in n.element().items {
				if it.is_element() {
					if it.element().items.len > 0 {
						ctx[it.element_head().name] = it.element().items[0]
					} else {
						ctx[it.element_head().name] = authz_bool(true)
					}
				}
			}
		}
	}
	return ctx
}

fn authz_node_truthy(n cx.Node) bool {
	if n.is_scalar_node() {
		v := n.scalar_node().value
		match v.kind() {
			.bool_kind { return v.bool_value() }
			.string_kind { return v.string_value() == 'true' }
			.int_kind { return v.int_value() != 0 }
			.float_kind { return v.float_value() != 0 }
			else { return false }
		}
	}
	if n.is_text_node() {
		return n.text_node().value == 'true'
	}
	return false
}

pub fn authz_node_f64(n cx.Node) f64 {
	if n.is_scalar_node() {
		v := n.scalar_node().value
		match v.kind() {
			.float_kind { return v.float_value() }
			.int_kind { return f64(v.int_value()) }
			.string_kind { return v.string_value().f64() }
			else { return 0 }
		}
	}
	if n.is_text_node() {
		return n.text_node().value.f64()
	}
	return 0
}

// authz_gate_eval evaluates the combinator tree against the context. An
// `incapacity` leaf is true iff the context asserts the predicate name true; a
// `state` leaf is the CXPath threshold over the context. FAIL-CLOSED default.
fn authz_gate_eval(el cx.Element, ctx map[string]cx.Node) bool {
	match el.name {
		'gate', 'all' {
			mut all_true := true
			mut any_leaf := false
			for it in el.items {
				if it.is_element() {
					any_leaf = true
					if !authz_gate_eval(it.element(), ctx) {
						all_true = false
					}
				}
			}
			return if any_leaf { all_true } else { false }
		}
		'any' {
			for it in el.items {
				if it.is_element() {
					if authz_gate_eval(it.element(), ctx) {
						return true
					}
				}
			}
			return false
		}
		'not' {
			for it in el.items {
				if it.is_element() {
					return !authz_gate_eval(it.element(), ctx)
				}
			}
			return false
		}
		'incapacity' {
			nv := authz_incapacity_name_version(el)
			name, _ := authz_split_name_version(nv)
			// context asserts the predicate by its bare name (falsifiable-by-
			// presence: absent → false → principal presumed present).
			v := ctx[name] or { return false }
			return authz_node_truthy(v)
		}
		'state' {
			return authz_state_eval(el, ctx)
		}
		else {
			return false // unrecognized leaf → fail-closed
		}
	}
}

// authz_state_eval reads a [state [<op> /path value]] threshold against the
// context. The /path's terminal segment names the context key. Supported ops:
// gt/ge/lt/le/eq/ne.
fn authz_state_eval(el cx.Element, ctx map[string]cx.Node) bool {
	for it in el.items {
		if it.is_element() {
			op := it.element_head().name
			mut path := ''
			mut threshold := cx.mk_int(i64(0))
			mut have_threshold := false
			for sub in it.element().items {
				st := authz_node_text(sub)
				if st.starts_with('/') {
					path = st
				} else if sub.is_scalar_node() && !have_threshold {
					threshold = sub
					have_threshold = true
				} else if st != '' && !have_threshold {
					threshold = sub
					have_threshold = true
				}
			}
			key := authz_path_terminal(path)
			actual := ctx[key] or { return false } // no evidence → fail-closed
			a := authz_node_f64(actual)
			t := authz_node_f64(threshold)
			return match op {
				'gt' { a > t }
				'ge' { a >= t }
				'lt' { a < t }
				'le' { a <= t }
				'eq' { a == t }
				'ne' { a != t }
				else { false }
			}
		}
	}
	return false
}

fn authz_path_terminal(p string) string {
	if p == '' {
		return ''
	}
	parts := p.trim_left('/').split('/')
	if parts.len == 0 {
		return ''
	}
	return parts[parts.len - 1]
}

fn authz_find_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: find expects (store, id)')
	}
	s := authz_store_from_arg(args[0]) or {
		return if err.msg() == 'closed' {
			mk_err(authz_err_handle_closed, 'E_AUTHZ_HANDLE_CLOSED: find on a closed authority store')
		} else {
			authz_absence()
		}
	}
	id := authz_arg_str(args[1]) or { return authz_absence() }
	// #1024: the bracket covers the WALK. `rec` is a stable heap record — it does
	// not move and cannot be removed — so reading it after the release is sound.
	authz_grants_rlock()
	found := authz_find_rec(s, id)
	authz_grants_runlock()
	rec := found or { return authz_absence() }
	// revoked → absence (§2.5). Expired is also absence if a clock is known —
	// but find has no clock arg; we surface revoked as absence and an active
	// (possibly-expired-by-now) record as the value (the caller filters by
	// as-of in check).
	if rec.revoked {
		return authz_absence()
	}
	return authz_materialize_delegation(rec)
}

fn authz_grants_of_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: grants-of expects (store, actor)')
	}
	s := authz_store_from_arg(args[0]) or {
		return if err.msg() == 'closed' {
			mk_err(authz_err_handle_closed, 'E_AUTHZ_HANDLE_CLOSED: grants-of on a closed authority store')
		} else {
			authz_absence()
		}
	}
	actor_kind, actor_id := authz_actor_arg(args[1])
	if actor_id == '' {
		return authz_absence()
	}
	mut out := []cx.Node{}
	// #1024: one bracket over the whole walk — a caller listing an actor's grants
	// gets one basis, not a sample of two.
	authz_grants_rlock()
	for d in s.delegations {
		if d.revoked {
			continue
		}
		if d.to_id == actor_id && (d.to_kind == '' || actor_kind == '' || d.to_kind == actor_kind) {
			out << authz_materialize_delegation(d)
		}
	}
	authz_grants_runlock()
	return authz_seq(out)
}

// authz_actor_arg reads an [agent X] / [principal X] / [actor [agent X]] value.
fn authz_actor_arg(arg cx.Node) (string, string) {
	if !arg.is_element() {
		return '', ''
	}
	el := arg.element()
	if el.name == 'actor' {
		return authz_party(cx.Element{ name: 'w', items: [cx.mk_element(el)] }, 'w')
	}
	return el.name, authz_party_id(el)
}

// ── §3.5 predicate / predicates / gate-wellformed? / verify-tier ─────────────
fn authz_predicate_impl(args []cx.Node) cx.Node {
	// (store, name@version) — store arg is accepted for signature; the bundled
	// library is the default resolution source (§3.1 library opt).
	mut nv := ''
	if args.len >= 2 {
		nv = authz_arg_str(args[1]) or { '' }
	} else if args.len == 1 {
		nv = authz_arg_str(args[0]) or { '' }
	}
	if nv == '' {
		return authz_absence()
	}
	p := authz_find_predicate(nv) or { return authz_absence() } // unknown → absence (§3.5)
	return authz_materialize_predicate(p)
}

fn authz_predicates_impl(_args []cx.Node) cx.Node {
	mut out := []cx.Node{}
	for p in authz_bundled_predicates {
		out << authz_materialize_predicate(p)
	}
	return authz_seq(out)
}

fn authz_materialize_predicate(p AuthzPredicate) cx.Node {
	mut param_items := []cx.Node{}
	for pn in p.params {
		param_items << cx.mk_element(cx.Element{ name: pn })
	}
	mut items := [
		cx.mk_element(cx.Element{ name: 'params', items: param_items }),
		authz_kv('rationale', authz_str(p.rationale)),
	]
	if p.attested {
		items << cx.mk_element(cx.Element{ name: 'attested-signal-source', attrs: [authz_str_attr('required', 'true')] })
	}
	// (a real entry carries a crypto signature; the bundled library is signed
	// as a whole — we mark it verified.)
	items << authz_kv('signature', authz_str('bundled-library:${p.name}@${p.version}'))
	return cx.mk_element(cx.Element{
		name:  'predicate'
		attrs: [
			authz_str_attr('name', p.name),
			authz_str_attr('version', p.version),
		]
		items: items
	})
}

fn authz_gate_wellformed_impl(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: gate-wellformed? expects a [gate …]')
	}
	check := authz_validate_gate(args[0])
	if is_err_value(check) {
		// return a [invalid [reason …] [code …]] VALUE, NOT an [err] (§3.5).
		ce := check.element()
		err_code := ce.attr('code')
		msg := ce.attr('message')
		reason := match err_code {
			authz_err_refusal_trigger { 'refusal-trigger' }
			authz_err_gate_illformed { 'gate-illformed' }
			authz_err_unknown_pred { 'unknown-predicate' }
			else { 'invalid' }
		}
		return cx.mk_element(cx.Element{
			name:  'invalid'
			items: [
				authz_kv('reason', authz_atom(reason)),
				authz_kv('code', authz_str(err_code)),
				authz_kv('detail', authz_str(msg)),
			]
		})
	}
	return cx.mk_element(cx.Element{ name: 'valid' })
}

// verify-tier — verifies a grant's assurance tier (§3.5). Impure (touches the
// store/keys). Returns [verified [tier …]] or RAISES CXER4704. For T0 it is
// session-presence (no signature); T1/T2 verify via crypto. A guardian grant
// verifies on two axes (own signature + library signature). For the hermetic
// posture the bundled library is trusted-signed; a grant carrying an explicit
// `signature=invalid` / `[signature invalid]` marker fails (fail-closed).
fn authz_verify_tier_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: verify-tier expects (store, grant, tier?)')
	}
	mut s := authz_store_from_arg(args[0]) or {
		return if err.msg() == 'closed' {
			mk_err(authz_err_handle_closed, 'E_AUTHZ_HANDLE_CLOSED: verify-tier on a closed authority store')
		} else {
			mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: verify-tier expects an open [authz-store] handle')
		}
	}
	_ = s
	if !args[1].is_element() {
		return mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: verify-tier expects a [delegation …] grant')
	}
	grant := args[1].element()
	mut tier := authz_assurance_of(grant, 't1')
	if args.len > 2 {
		if t := authz_arg_str(args[2]) {
			tt := t.to_lower()
			if tt != '' {
				tier = tt
			}
		}
	}
	// expiry: a grant past `until` used in a HARD verification → CXER4705.
	until := authz_until_secs(grant)
	now := authz_store_clock(args, 3)
	if until > 0 && now > 0 && now > until {
		return mk_err(authz_err_expired, 'E_AUTHZ_EXPIRED: grant past its `until` instant (hard verification, §8)')
	}
	is_guardian := authz_mode_is_guardian(grant)
	if is_guardian && tier == 't0' {
		return mk_err(authz_err_verify_failed, 'E_AUTHZ_VERIFY_FAILED: a guardian grant cannot be T0 (§2.7)')
	}
	// signature axis — fail-closed on a bad/absent signature for T1/T2.
	if tier == 't1' || tier == 't2' {
		if !authz_signature_ok(grant, tier) {
			return mk_err(authz_err_verify_failed, 'E_AUTHZ_VERIFY_FAILED: ${tier} signature verification failed (bad/absent signature, or M-of-N quorum unmet)')
		}
	}
	mut items := [authz_kv('tier', authz_atom(tier))]
	if is_guardian {
		// two-axis: the predicate library signature is verified too.
		items << authz_kv('library-verified', authz_bool(true))
	}
	return cx.mk_element(cx.Element{
		name:  'verified'
		items: items
	})
}

// authz_signature_ok — fail-closed signature/quorum check. A grant carrying a
// [signature …] child whose value is non-empty and not the literal 'invalid'
// verifies for T1; for T2 it also requires an M-of-N [signatures …] quorum
// (need ≤ count). A grant with an explicit [signature invalid] / no signature
// fails. (Composes crypto in a real deployment; here it gates on the recorded
// signature marker so negatives are testable hermetically.)
pub fn authz_signature_ok(grant cx.Element, tier string) bool {
	if tier == 't2' {
		sigs := authz_child(grant, 'signatures') or {
			return false // T2 requires M-of-N — no signatures block → fail
		}
		need := sigs.attr('need').int()
		mut count := 0
		mut valid := 0
		for it in sigs.items {
			if it.is_element() && it.element_head().name == 'signature' {
				count++
				v := authz_sig_value(it.element())
				if v != '' && v != 'invalid' {
					valid++
				}
			}
		}
		if need <= 0 {
			return false
		}
		return valid >= need
	}
	// T1 single signature.
	sig := authz_child(grant, 'signature') or {
		return false // no signature → fail-closed
	}
	v := authz_sig_value(sig)
	return v != '' && v != 'invalid'
}

fn authz_sig_value(el cx.Element) string {
	for it in el.items {
		t := authz_node_text(it)
		if t != '' {
			return t
		}
	}
	if v := el.attr_val('value') {
		return cx.scalar_value_str_public(v)
	}
	if v := el.attr_val('by') {
		// [signature by=dana] with no explicit value → treat as present/valid
		_ := v
		return 'present'
	}
	return ''
}

// ── §3.6 effective envelope ──────────────────────────────────────────────────
//
// The effective allowed-set = individual ∩ ⋂(superior, managing-agent,
// collective gates). Intersection only — most-restrictive-wins, never expands.
// An envelope-setter without a RECORDED authority relationship is IGNORED.
fn authz_effective_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: effective expects (store, actor)')
	}
	s := authz_store_from_arg(args[0]) or {
		return if err.msg() == 'closed' {
			mk_err(authz_err_handle_closed, 'E_AUTHZ_HANDLE_CLOSED: effective on a closed authority store')
		} else {
			mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: effective expects an open [authz-store] handle')
		}
	}
	actor_kind, actor_id := authz_actor_arg(args[1])
	cfg := if args.len > 2 { authz_opts(args[2]) } else { map[string]cx.Node{} }
	// #1024: authz_effective_set walks the basis for the individual set and then
	// authz_effective_intersect walks it again per envelope (the recorded-
	// relationship check) — one bracket over both, so the envelope is intersected
	// against the same basis the individual set came from.
	authz_grants_rlock()
	allowed := authz_effective_set(s, actor_kind, actor_id, cfg)
	authz_grants_runlock()
	mut cap_items := []cx.Node{}
	for c in allowed {
		cap_items << cx.mk_element(cx.Element{ name: c })
	}
	return cx.mk_element(cx.Element{
		name:  'envelope'
		attrs: [authz_str_attr('actor', actor_id)]
		items: [cx.mk_element(cx.Element{ name: 'capabilities', items: cap_items })]
	})
}

// authz_effective_set computes the intersected allowed capability-set. The
// individual set is the union of the actor's own active grants' capabilities.
// Each envelope in opts.context/envelopes that names a RECORDED relationship
// (a delegation from the setter to the actor exists) intersects; an unrecorded
// envelope is ignored. An empty result here means "no envelope constraint
// recorded" and `check` treats it as unconstrained (the individual grants gate).
fn authz_effective_set(s &AuthzStore, actor_kind string, actor_id string, cfg map[string]cx.Node) []string {
	mut individual := []string{}
	for d in s.delegations {
		if d.revoked {
			continue
		}
		if d.to_id == actor_id && (d.to_kind == '' || actor_kind == '' || d.to_kind == actor_kind) {
			for c in d.capabilities {
				if c !in individual {
					individual << c
				}
			}
		}
	}
	set, _ := authz_effective_intersect(s, actor_id, individual, cfg)
	return set
}

// authz_effective_intersect returns (allowed-set, constrained?). The allowed-
// set is the individual set intersected with every RECORDED envelope; the
// boolean reports whether any recorded envelope actually clamped it (so `check`
// clamps only when an envelope is in force, never against an empty individual
// set when no envelope was supplied — §3.6/§4.3).
fn authz_effective_intersect(s &AuthzStore, actor_id string, individual []string, cfg map[string]cx.Node) ([]string, bool) {
	// envelopes from opts: [envelopes [envelope from=… [allow [cap]…]] …]
	envs := authz_opt_node(cfg, 'envelopes') or { return individual.clone(), false }
	if !envs.is_element() {
		return individual.clone(), false
	}
	mut result := individual.clone()
	mut any_recorded := false
	for it in (envs.element()).items {
		if !it.is_element() {
			continue
		}
		env := it.element()
		setter_id := env.attr('from')
		// recorded-relationship check: a delegation from the setter to the
		// actor must exist (the setter has legitimate authority over the actor).
		if !authz_has_relationship(s, setter_id, actor_id) {
			continue // unrecorded → ignored (§4.3)
		}
		any_recorded = true
		mut allow := []string{}
		for sub in env.items {
			if sub.is_element() && (sub.element_head().name == 'allow' || sub.element_head().name == 'capabilities') {
				for c in sub.element().items {
					if c.is_element() {
						allow << c.element_head().name
					}
				}
			}
		}
		// intersect — most-restrictive-wins (§3.6).
		mut next := []string{}
		for c in result {
			if c in allow {
				next << c
			}
		}
		result = next.clone()
	}
	return result, any_recorded
}

fn authz_has_relationship(s &AuthzStore, setter_id string, actor_id string) bool {
	if setter_id == '' {
		return false
	}
	for d in s.delegations {
		if d.revoked {
			continue
		}
		if d.from_id == setter_id && d.to_id == actor_id {
			return true
		}
	}
	return false
}

// ── §3.7 dry-run / explain / trace ───────────────────────────────────────────
//
// dry-run runs check over an explicit scenario WITHOUT any journal write — same
// [permit]/[deny] value, deterministic. Identical to check here (check is
// already pure + write-free), with opts.state seeding the gate context.
fn authz_dry_run_impl(args []cx.Node) cx.Node {
	return authz_check_impl(args, false)
}

// explain — turn a [permit]/[deny] into a human-/agent-readable [explanation …]
// (the authority chain on a permit, or the first failing link on a deny).
fn authz_explain_impl(args []cx.Node) cx.Node {
	if args.len < 1 || !args[0].is_element() {
		return mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: explain expects a [permit]/[deny] value')
	}
	d := args[0].element()
	match d.name {
		'permit' {
			// the principal-rooted authority chain.
			mut chain := []cx.Node{}
			if via := authz_child(d, 'via') {
				for it in via.items {
					t := authz_node_text(it)
					if t != '' {
						chain << authz_kv('step', authz_str(t))
					}
				}
			}
			return cx.mk_element(cx.Element{
				name:  'explanation'
				attrs: [authz_str_attr('outcome', 'permit')]
				items: [
					authz_kv('accountable', authz_str(d.attr('rooted-principal'))),
					cx.mk_element(cx.Element{ name: 'authority-chain', items: chain }),
				]
			})
		}
		'deny' {
			mut reason := ''
			if rc := authz_child(d, 'reason') {
				for it in rc.items {
					t := authz_node_text(it)
					if t != '' {
						reason = t
					}
				}
			}
			return cx.mk_element(cx.Element{
				name:  'explanation'
				attrs: [authz_str_attr('outcome', 'deny')]
				items: [
					authz_kv('first-failing-link', authz_atom(if reason != '' { reason } else { 'no-grant' })),
					authz_kv('code', authz_str(authz_err_unauthorized)),
				]
			})
		}
		else {
			return mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: explain expects a [permit]/[deny] value, got [${d.name}]')
		}
	}
}

// trace — the ordered policy-stack evaluation behind explain (every chain step
// + gate predicate truth + attenuation check) for a request. Pure.
fn authz_trace_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: trace expects (store, request)')
	}
	s := authz_store_from_arg(args[0]) or {
		return if err.msg() == 'closed' {
			mk_err(authz_err_handle_closed, 'E_AUTHZ_HANDLE_CLOSED: trace on a closed authority store')
		} else {
			mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: trace expects an open [authz-store] handle')
		}
	}
	if !args[1].is_element() || (args[1].element()).name != 'authz-request' {
		return mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: trace expects an [authz-request …] value')
	}
	req := args[1].element()
	cfg := if args.len > 2 { authz_opts(args[2]) } else { map[string]cx.Node{} }
	r := authz_read_request(req, cfg)
	mut steps := []cx.Node{}
	// #1024: trace is the diagnostic view of the same walk `check` decides on, and
	// it chases a chain per step (authz_chain_to_principal) — so it gets the same
	// whole-walk bracket. A trace stitched from two bases would explain a decision
	// that never happened.
	authz_grants_rlock()
	for d in s.delegations {
		if d.to_id != r.actor_id {
			continue
		}
		mut notes := []cx.Node{}
		notes << authz_kv('id', authz_str(d.id))
		notes << authz_kv('revoked', authz_bool(d.revoked))
		notes << authz_kv('conveys-capability', authz_bool(r.capability in d.capabilities))
		notes << authz_kv('covers-slice', authz_bool(authz_slice_covers(d.over, r.slice)))
		notes << authz_kv('tier-meets', authz_bool(authz_tier_meets(d.assurance, r.require_tier)))
		via := authz_chain_to_principal(s, d, r.as_of)
		notes << authz_kv('principal-rooted', authz_bool(via.len > 0))
		if d.guardian {
			notes << authz_kv('gate-holds', authz_bool(authz_gate_holds(d.gate, cfg)))
		}
		steps << cx.mk_element(cx.Element{ name: 'step', items: notes })
	}
	authz_grants_runlock()
	return authz_seq(steps)
}

// ── value materializers ──────────────────────────────────────────────────────
pub fn authz_materialize_delegation(d &AuthzDelegation) cx.Node {
	mut attrs := [
		authz_str_attr('id', d.id),
		authz_str_attr('mode', if d.guardian { 'guardian' } else { 'delegated' }),
		authz_str_attr('state', if d.revoked { 'revoked' } else { 'active' }),
	]
	mut items := []cx.Node{}
	items << cx.mk_element(cx.Element{ name: 'tenant', attrs: [authz_str_attr('id', d.tenant)] })
	items << authz_kv('to', cx.mk_element(cx.Element{ name: if d.to_kind != '' { d.to_kind } else { 'agent' }, attrs: [authz_str_attr('id', d.to_id)] }))
	if d.from_id != '' {
		items << authz_kv('from', cx.mk_element(cx.Element{ name: if d.from_kind != '' { d.from_kind } else { 'principal' }, attrs: [authz_str_attr('id', d.from_id)] }))
	}
	mut cap_items := []cx.Node{}
	for c in d.capabilities {
		cap_items << cx.mk_element(cx.Element{ name: c })
	}
	items << cx.mk_element(cx.Element{ name: 'capabilities', items: cap_items })
	if d.over != '' {
		items << authz_kv('over', authz_str(d.over))
	}
	if d.attenuates != '' {
		items << authz_kv('attenuates', authz_str(d.attenuates))
	}
	items << authz_kv('assurance', authz_atom(d.assurance))
	if d.until_secs > 0 {
		items << authz_kv('until', authz_int(d.until_secs))
	}
	if d.has_bounds {
		items << d.bounds_value // the verbatim [bounds …] element (§2.2)
	}
	if d.guardian {
		items << authz_kv('dormant-until-gate', authz_bool(true))
	}
	return cx.mk_element(cx.Element{
		name:  'delegation'
		attrs: attrs
		items: items
	})
}

// ── the bitemporal coherence rule (stream 8, bitemporal.md L121) ────────────
//
// The decision value records BOTH temporal coordinates for audit: `as-of`
// (the valid-time decision instant, when supplied) and the CONTEXT's
// transaction-time position (when opts.with-context is a journal [snapshot]
// — at-seq= for the single form, the [at-head-set …] member list for the
// §3.7 set form). "What would we have decided at position P, for instant T"
// is thereby specifiable and auditable; a context that makes no TX claim
// (a bare folded state) stamps nothing — the incoherent pair is
// constructible only explicitly, and its absence of a coordinate is VISIBLE
// on the decision. Decisions without these opts are byte-identical.
fn authz_stamp_coordinates(decision cx.Node, cfg map[string]cx.Node) cx.Node {
	if decision.is_element() {
		if decision.element_head().name != 'permit' && decision.element_head().name != 'deny' {
			return decision
		}
		mut e := *decision.element()
		if asof := cfg['as-of'] {
			txt := authz_node_text(asof)
			if txt != '' {
				e.attrs << authz_str_attr('as-of', txt)
			}
		}
		for key in ['with-context', 'context', 'state'] {
			ctx := cfg[key] or { continue }
			if ctx.is_element() {
				if ctx.element_head().name == 'snapshot' {
					if ctx.element().attr('form') == 'set' {
						mut members := []cx.Node{}
						for it in ctx.element().items {
							if it.is_element() {
								if it.element_head().name == 'h' {
									mut hattrs := []cx.Attribute{}
									if it.element().attr('stream') != '' {
										hattrs << authz_str_attr('stream', it.element().attr('stream'))
									}
									hattrs << cx.Attribute{
										name:  'at-seq'
										value: cx.sv_of(i64(it.element().attr('at-seq').int()))
									}
									members << cx.mk_element(cx.Element{
										name:  'h'
										attrs: hattrs
									})
								}
							}
						}
						e.items << cx.mk_element(cx.Element{
							name:  'at-head-set'
							items: members
						})
					} else if ctx.element().attr('at-seq') != '' {
						e.attrs << cx.Attribute{
							name:  'at-seq'
							value: cx.sv_of(i64(ctx.element().attr('at-seq').int()))
						}
					}
				}
			}
			break
		}
		return cx.mk_element(e)
	}
	return decision
}

fn authz_permit(d &AuthzDelegation, via []string, r AuthzReq) cx.Node {
	mut via_items := []cx.Node{}
	for id in via {
		via_items << authz_str(id)
	}
	// the rooted principal is the `from` of the chain root.
	return cx.mk_element(cx.Element{
		name:  'permit'
		attrs: [authz_str_attr('rooted-principal', d.from_id)]
		items: [
			authz_kv('delegation', authz_str(d.id)),
			cx.mk_element(cx.Element{ name: 'via', items: via_items }),
			authz_kv('tier', authz_atom(d.assurance)),
			authz_kv('capability', authz_str(r.capability)),
		]
	})
}

fn authz_deny(r AuthzReq, reason string, _detail cx.Node) cx.Node {
	return authz_deny_coded(r, reason, authz_err_unauthorized, []cx.Node{})
}

// authz_deny_coded builds the [deny …] value with an explicit carried code
// (CXER4700 for authority denials, CXER4713 for budget exhaustion) and any
// extra detail items placed right after [reason …] — D-C1: the denial names
// the failing conjunct.
fn authz_deny_coded(r AuthzReq, reason string, dcode string, extra []cx.Node) cx.Node {
	mut items := [
		authz_kv('code', authz_str(dcode)),
		authz_kv('reason', authz_atom(reason)),
	]
	items << extra
	items << authz_kv('capability', authz_str(r.capability))
	if r.slice != '' {
		items << authz_kv('slice', authz_str(r.slice))
	}
	mut attrs := [authz_str_attr('actor', r.actor_id)]
	if r.tenant != '' {
		items << cx.mk_element(cx.Element{ name: 'tenant', attrs: [authz_str_attr('id', r.tenant)] })
	}
	return cx.mk_element(cx.Element{
		name:  'deny'
		attrs: attrs
		items: items
	})
}

// ── §3.8 budgets (stream 6 W4, L112): meter-as-fold + commit-point debit ──────
//
// A debit is a §2.6 authority-transition event (R9): `[authz-debited
// id=<granting delegation> count=N (spend=AMT currency=CUR)?]` on the SAME
// named `authz` stream — the journal's per-stream group-commit lock IS the
// L112 "stream's commit lock" (linearizable for free; per-stream v1 scoping
// falls out). The event records the GRANTING delegation; the FOLD attributes
// usage up the [attenuates …] chain to every bounds-bearing ancestor (shared
// meters deplete for the whole subtree — replay-stable, the chain lives in
// the same log).
//
// `meters` (R10) folds those events into the EXACT `[meters [meter …]…]`
// element the pure PEP reads ({meters: …} opts — check STAYS PURE; the
// caller folds-then-checks, the with-context materialized-snapshot posture).
// `debit` (R11) re-folds INSIDE the commit path before appending: exhausted
// at commit → the CXER4713-carrying [deny …] VALUE and NO event (the
// two-times enforcement table — the PEP decided on a snapshot, live facts
// re-check at commit).

// authz_chain_propose_only walks the [attenuates …] chain from `id`
// upward: any link carrying [propose-only] poisons the basis for
// COMMIT (inheritance is narrowing-only — a child of a propose-only
// parent is propose-only).
pub fn authz_chain_propose_only(s &AuthzStore, id string) bool {
	mut byid := map[string]&AuthzDelegation{}
	for d in s.delegations {
		byid[d.id] = d
	}
	mut cur := byid[id] or { return false }
	mut seen := map[string]bool{}
	for {
		if seen[cur.id] {
			return false
		}
		seen[cur.id] = true
		if cur.propose_only {
			return true
		}
		if cur.attenuates == '' {
			return false
		}
		cur = byid[cur.attenuates] or { return false }
	}
	return false
}

// authz_resolve_cap_impl — `[$authz:resolve-cap store 'cap:…' opts]`
// (L114): resolves an authority-artifact ADDRESS against the LIVE
// registry view — the artifact must exist, be un-revoked, and be
// un-expired at the resolution instant. FAIL-CLOSED: anything else is
// CXER4716 (a trust input that cannot be proven live is refused).
pub fn authz_resolve_cap_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: resolve-cap expects (store, cap-ref)')
	}
	s := authz_store_from_arg(args[0]) or {
		return if err.msg() == 'closed' {
			mk_err(authz_err_handle_closed, 'E_AUTHZ_HANDLE_CLOSED: resolve-cap on a closed authority store')
		} else {
			mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: resolve-cap expects an open [authz-store] handle')
		}
	}
	refs := authz_arg_str(args[1]) or {
		return mk_err(authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: resolve-cap expects a cap: reference string')
	}
	if !refs.starts_with('cap:') {
		return mk_err(authz_err_cap_unresolved, 'E_AUTHZ_CAP_UNRESOLVED: `${refs}` is not a cap: reference (governance §12.3) (cx-err:CXER4716)')
	}
	want := refs[4..] // the tagged address after the domain separator
	now_secs := authz_store_clock(args, 2)
	// #1024: the walk is bracketed, and it MATCHES ONLY — every `return` that used
	// to sit inside the loop moved out below it. A read bracket with returns inside
	// leaks the lock on the way out, and a leaked read lock is worse than no lock:
	// the next dial blocks forever instead of racing. The bracket therefore has
	// exactly one exit, and the fail-closed dispositions are decided after it on
	// the matched record (stable heap object — safe to read unbracketed).
	mut hit := &AuthzDelegation(unsafe { nil })
	authz_grants_rlock()
	for d in s.delegations {
		addr_n := code.value_tier1_address(d.value)
		if is_err_value(addr_n) {
			continue
		}
		if authz_scalar_text(addr_n) != want {
			continue
		}
		hit = d
		break
	}
	authz_grants_runlock()
	if hit == unsafe { nil } {
		return mk_err(authz_err_cap_unresolved, 'E_AUTHZ_CAP_UNRESOLVED: `${refs}` resolves to no live authority artifact in tenant `${s.tenant}` (cx-err:CXER4716)')
	}
	if hit.revoked {
		return mk_err(authz_err_cap_unresolved, 'E_AUTHZ_CAP_UNRESOLVED: `${refs}` names a REVOKED grant — fail-closed (cx-err:CXER4716)')
	}
	if hit.until_secs > 0 && now_secs > 0 && now_secs > hit.until_secs {
		return mk_err(authz_err_cap_unresolved, 'E_AUTHZ_CAP_UNRESOLVED: `${refs}` names an EXPIRED grant — fail-closed (cx-err:CXER4716)')
	}
	return authz_materialize_delegation(hit)
}
