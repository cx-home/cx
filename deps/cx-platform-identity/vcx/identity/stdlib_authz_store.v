@[has_globals]
module identity

import store
import code {
	AuthzDelegation,
	AuthzStore,
	authz_absence,
	authz_arg_str,
	authz_atom,
	authz_attenuation_ok,
	authz_chain_propose_only,
	authz_chain_to_principal,
	authz_el_attr,
	authz_err_with_cause,
	authz_find_rec,
	authz_grants_append,
	authz_grants_mark_revoked,
	authz_grants_rlock,
	authz_grants_runlock,
	authz_inherit_window,
	authz_int,
	authz_issue_basis,
	authz_kv,
	authz_materialize_delegation,
	authz_mode_is_guardian,
	authz_node_f64,
	authz_null,
	authz_opt_bool,
	authz_opt_secs,
	authz_opt_str,
	authz_opts,
	authz_parse_delegation,
	authz_register,
	authz_resolve_cap_impl,
	authz_scalar_text,
	authz_secs_of,
	authz_signature_ok,
	authz_store_clock,
	authz_store_element,
	authz_store_from_arg,
	authz_str,
	authz_tenant_of,
	authz_tier_satisfiable,
	authz_validate_gate,
	decode_datetime,
	is_err_value,
	mk_err,
}

import cx

// stdlib_authz_store.v — the JOURNALED TRUST STORE (RULED: RS-13,
// ledger/rulings_2026_09_22_repo_split_followups.md; spec
// spec/03-approved/platform/authz-store.md).
//
// `authz` is not Ring 1 whole. Measured on 5bcf2afa9, `stdlib_authz.v` reached
// the journal at 20 sites and named `SxConn` / `XapRuntime`, so RS-13 cut it
// along the RS-6 line: the pure DECISION half — check / authorize / decide /
// resolve-cap / verify-tier, delegation parsing and attenuation, the predicate
// library — is `cx-stdlib/authz` in vcx/code/stdlib_authz.v, and everything
// that APPENDS is here: `store` (which binds and replays the journal), close,
// delegate, revoke, grant-guardian, meters, debit, allocate,
// allocation-expire, approve and commit.
//
// THE CUT IN `AuthzStore`. The struct is the decision half's: tenant, is_open,
// delegations, and the registry `id`. The durable tier — which journal a store
// is bound to — is NOT a field on it; it is the side table below, keyed by that
// id. So a Ring-1 program that only decides carries no journal handle at all,
// and the four mutation entry points (#997) stay the only way a store's basis
// changes, reached from here through `code`.
//
// A consumer that DECIDES and MUTATES imports both modules; the store server
// (RS-6) imports the decision half only.

// ── the durable-tier side table (the RS-13 cut) ──────────────────────────
// `[$authz-store:store {tenant, journal}]` binds a journal handle to the store
// it opened; every verb in this file that appends reads it back by the store's
// registry id. The map is process-global and per-program: `authz_store_reset`
// clears it from the same env-reset hook that clears the registry itself
// (ring2_register.v), so a binding can never outlive the program that made it
// or be inherited by a store that happens to reuse an id.
__global (
	g_authz_journals map[int]cx.Node
)

// authz_store_init_globals allocates the side table. Called from identity's
// own init() below, before any thread exists.
fn authz_store_init_globals() {
	g_authz_journals = map[int]cx.Node{}
}

// init — identity's module init (RULED: RS-24). V runs it before main / the
// libcx constructor and before the init() of any module importing identity
// (xap, and the residue's fabric files), which is the order the residue's
// platform_init.v gave this line before identity's split took it: #997, the
// durable-tier side table is reference-typed and allocated before any thread.
// It registers nothing (the composer, vcx/xap/ring2_register.v, does that —
// RS-18 / D33b), so an identity in-module test or binary that links no
// composer still gets a live table.
fn init() {
	identity_register_bundled_sources()
	authz_store_init_globals()
}

// authz_store_reset drops every durable-tier binding. Registered beside
// code.authz_reset_state on the per-program env reset: the two clear disjoint
// halves of the same state and their order is immaterial.
pub fn authz_store_reset() {
	g_authz_journals = map[int]cx.Node{}
}

fn authz_bind_journal(id int, jn cx.Node) {
	g_authz_journals[id] = jn
}

// authz_has_journal — is this store on the durable tier? The predicate every
// appending verb fails closed on (§3.9).
fn authz_has_journal(s &AuthzStore) bool {
	return s.id in g_authz_journals
}

// authz_journal_handle — the bound handle, or null for the in-process tier.
// Never called without authz_has_journal having answered true.
fn authz_journal_handle(s &AuthzStore) cx.Node {
	return g_authz_journals[s.id] or { cx.mk_null() }
}

// authz_journal_stream is the named journal stream authority transitions
// ride (W3 R8): [authz-issued <delegation>] / [authz-revoked id=…].
const authz_journal_stream = 'authz'

// authz_store_stdlib_builtin — the `cx-platform/authz-store` dispatch family.
// Registered under the `authz` index prefix beside the Ring-1 decision
// dispatcher (ring2_register.v); the two claim disjoint names.
pub fn authz_store_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if !name.starts_with('authz-') {
		return none
	}
	match name {
		'authz-store'             { return authz_store_impl(args) }
		'authz-close'             { return authz_close_impl(args) }
		'authz-delegate'          { return authz_delegate_impl(args) }
		'authz-revoke'            { return authz_revoke_impl(args) }
		'authz-grant-guardian'    { return authz_grant_guardian_impl(args) }
		'authz-meters'            { return authz_meters_impl(args) }
		'authz-debit'             { return authz_debit_impl(args) }
		'authz-allocate'          { return authz_allocate_impl(args) }
		'authz-allocation-expire' { return authz_allocation_expire_impl(args) }
		'authz-approve'           { return authz_approve_impl(args) }
		else                      { return none }
	}
}

// ── §3.1 store / close ───────────────────────────────────────────────────────
fn authz_store_impl(args []cx.Node) cx.Node {
	cfg := if args.len > 0 { authz_opts(args[0]) } else { map[string]cx.Node{} }
	tenant := authz_opt_str(cfg, 'tenant', '')
	if tenant == '' {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: store requires a `tenant` (the hard partition, §4.6)')
	}
	mut s := &AuthzStore{
		tenant:      tenant
		is_open:     true
		delegations: []&AuthzDelegation{}
	}
	// The registry id is taken FIRST, because it is the key the durable-tier
	// side table binds under (RULED: RS-13 — the journal handle is no longer
	// a field on the struct, so there is nothing to bind before the store has
	// an identity). Registration is not observable until the handle element
	// is returned, so a refused open below simply leaves an unreachable id.
	id := authz_register(s)
	// Durable tier (W3 R6): bind + REPLAY the tenant journal when
	// opts.journal is present (§3.1 "the [$journal:…] handle grants/
	// decisions are appended to"). An unusable journal at open is the
	// store fault CXER4710 (the backend is the trust substrate).
	if jn := cfg['journal'] {
		_, errn, ok := store.jrn_get_open(jn)
		if !ok {
			return authz_err_with_cause(code.authz_err_store_fault, 'E_AUTHZ_STORE_FAULT: store opts.journal is not an open journal handle (§3.1/§5)',
				errn)
		}
		authz_bind_journal(s.id, jn)
		if fault := authz_replay_journal(mut s) {
			return fault
		}
	}
	return authz_store_element(id, s)
}

// authz_replay_journal rebuilds trust state from the bound journal's
// `authz` stream (W3 R6 — the persisted-grant-then-reopen path). Replay
// applies events WITHOUT re-running issue-time validation (R7: the log
// is the authority; attenuation/gate checks ran at issue) but DOES
// re-run window inheritance (deterministic over the same fold order).
// Cross-tenant events on a shared journal are SKIPPED (the §4.6 hard
// partition: this store only sees its tenant); a malformed authz event
// is the corrupt-log store fault CXER4710. Returns the fault err VALUE,
// or none on success.
fn authz_replay_journal(mut s AuthzStore) ?cx.Node {
	mut j, errn, ok := store.jrn_get_open(authz_journal_handle(s))
	if !ok {
		return authz_err_with_cause(code.authz_err_store_fault, 'E_AUTHZ_STORE_FAULT: bound journal unavailable at replay',
			errn)
	}
	store.jrn_refresh_head(mut j, authz_journal_stream)
	st := store.jrn_named_state(mut j, authz_journal_stream)
	entries := store.jrn_state_collect_range_of(j, authz_journal_stream, st, 1, st.head_seq)
	for en in entries {
		if !en.is_element() {
			continue
		}
		ev := store.jrn_entry_event(en.element())
		if !ev.is_element() {
			continue
		}
		evel := ev.element()
		match evel.name {
			'authz-issued' {
				if evel.items.len != 1 || !evel.items[0].is_element() {
					return mk_err(code.authz_err_store_fault, 'E_AUTHZ_STORE_FAULT: malformed authz-issued event at replay (corrupt trust log)')
				}
				del := evel.items[0].element()
				if authz_tenant_of(del) != s.tenant {
					continue // §4.6 hard partition — another tenant's grant
				}
				rec := authz_parse_delegation(evel.items[0], s.tenant, authz_mode_is_guardian(del)) or {
					return mk_err(code.authz_err_store_fault, 'E_AUTHZ_STORE_FAULT: unparseable delegation in trust log at replay: ${err.msg()}')
				}
				// #1024: the window-inheritance read is bracketed (the append
				// takes the write lock itself). Replay runs before the handle
				// reaches CX, but the lock is process-global and a second
				// thread may be replaying its own store through it.
				mut nrec := rec
				authz_grants_rlock()
				authz_inherit_window(s, mut nrec)
				authz_grants_runlock()
				authz_grants_append(mut s, rec)
			}
			'authz-revoked' {
				id := authz_el_attr(evel, 'id')
				if id == '' {
					return mk_err(code.authz_err_store_fault, 'E_AUTHZ_STORE_FAULT: authz-revoked event without id at replay (corrupt trust log)')
				}
				// #1024: walk + flip as ONE act under the write lock — this was
				// the other bare in-place `revoked = true` in the registry tier.
				authz_grants_mark_revoked(mut s, id)
				// unknown id: another tenant's revocation on a shared
				// journal, or an idempotent re-revoke — both skips.
			}
			else {
				// foreign event on the stream — not authz's to interpret.
			}
		}
	}
	return none
}

// authz_journal_append appends one §2.6 attributed authority-transition
// event to the bound journal's authz stream (W3 R7: journal-FIRST — the
// caller mutates in-process state only after this returns none).
// Returns the CXER4710 fault err VALUE on any append failure; none on
// success or when no journal is bound (the in-process tier).
fn authz_journal_append(s &AuthzStore, event cx.Node, actor string, authority string, clock string) ?cx.Node {
	if !authz_has_journal(s) {
		return none
	}
	attribution := cx.mk_map([
		cx.mk_entry('actor', store.jrn_str(actor)),
		cx.mk_entry('authority', store.jrn_str(authority)),
		cx.mk_entry('stream', store.jrn_str(authz_journal_stream)),
	])
	mut ap_args := [authz_journal_handle(s), event, attribution]
	if clock != '' {
		// pin the entry ts (the journal's controllable-clock posture) —
		// the debit fold's time coordinate (W4 R10).
		ap_args << cx.mk_map([cx.mk_entry('clock', store.jrn_str(clock))])
	}
	res := store.jrn_append(ap_args) or {
		return mk_err(code.authz_err_store_fault, 'E_AUTHZ_STORE_FAULT: trust-log append failed (§2.6); the transition was NOT applied')
	}
	if is_err_value(res) {
		return authz_err_with_cause(code.authz_err_store_fault, 'E_AUTHZ_STORE_FAULT: trust-log append refused (§2.6); the transition was NOT applied',
			res)
	}
	return none
}

fn authz_close_impl(args []cx.Node) cx.Node {
	// Idempotent + closeable: never raises CXER0108. A bad handle is a no-op.
	if args.len == 0 {
		return authz_null()
	}
	mut s := authz_store_from_arg(args[0]) or { return authz_null() }
	s.is_open = false
	return authz_null()
}

// ── §3.2 delegate / revoke ───────────────────────────────────────────────────
fn authz_delegate_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: delegate expects (store, delegation)')
	}
	mut s := authz_store_from_arg(args[0]) or {
		return if err.msg() == 'closed' {
			mk_err(code.authz_err_handle_closed, 'E_AUTHZ_HANDLE_CLOSED: delegate on a closed authority store')
		} else {
			mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: delegate expects an open [authz-store] handle')
		}
	}
	rec := authz_parse_delegation(args[1], s.tenant, false) or {
		return mk_err(code.authz_err_arg_invalid, err.msg())
	}
	now_secs := authz_store_clock(args, 2)
	// #1024 — READ-THEN-WRITE, restructured rather than upgraded. Both basis READS
	// (the attenuation check and the window inheritance) run in ONE read bracket
	// here; the journal append runs unlocked; then authz_grants_append takes the
	// WRITE lock. A pthread rwlock cannot upgrade, so a read bracket spanning the
	// append would self-deadlock; taking the WRITE lock for the whole verb instead
	// would hold it across the trust-log fsync and stall every PEP decision in the
	// process behind disk I/O.
	//
	// WHY THE GAP IS SOUND. Releasing between the check and the append leaves a
	// window in which another thread could revoke the parent this grant attenuates.
	// The result is a grant installed under a now-revoked parent — which is not an
	// escalation: authz_chain_to_principal re-walks the chain on EVERY decision and
	// a revoked ancestor breaks it (§2.5/§4.1), so the grant simply denies. The
	// records themselves are immutable but for `revoked`, and the array only grows,
	// so there is no other mutation the read phase could have been fooled by.
	//
	// authz_inherit_window moved ABOVE the journal append (it was below): it sets
	// the parsed `until_secs`, never `rec.value`, so the journaled authz-issued
	// event is byte-identical, and this now matches authz_replay_journal's own
	// parse → inherit → append order.
	authz_grants_rlock()
	atten_ok := authz_attenuation_ok(s, rec, now_secs)
	mut nrec := rec
	if atten_ok {
		authz_inherit_window(s, mut nrec)
	}
	authz_grants_runlock()
	// attenuation — privilege escalation is structurally impossible (§4.2).
	if !atten_ok {
		return mk_err(code.authz_err_escalation, 'E_AUTHZ_ESCALATION: the grant conveys more than the issuer holds (attenuation violation, §4.2)')
	}
	// Journal-FIRST (W3 R7, §2.6): the attributed issue-event lands in
	// the trust log BEFORE the in-process mutation; a fault is CXER4710
	// and the grant is NOT installed. In-process tier (no journal
	// bound): append is a no-op and the registry IS the attributed log.
	if fault := authz_journal_append(s, cx.mk_element(cx.Element{
		name:  'authz-issued'
		items: [rec.value]
	}), rec.from_id, authz_issue_basis(rec), '')
	{
		return fault
	}
	authz_grants_append(mut s, rec)
	return authz_materialize_delegation(rec)
}

fn authz_revoke_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: revoke expects (store, id)')
	}
	mut s := authz_store_from_arg(args[0]) or {
		return if err.msg() == 'closed' {
			mk_err(code.authz_err_handle_closed, 'E_AUTHZ_HANDLE_CLOSED: revoke on a closed authority store')
		} else {
			mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: revoke expects an open [authz-store] handle')
		}
	}
	id := authz_arg_str(args[1]) or {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: revoke expects an id string')
	}
	cfg := if args.len > 2 { authz_opts(args[2]) } else { map[string]cx.Node{} }
	cascade := authz_opt_bool(cfg, 'cascade', false)
	// #1024: the lookup is the basis read, bracketed; `rec` is carried out (stable
	// heap record). The flip below then goes through authz_grants_mark_revoked's
	// WRITE lock instead of the bare `rec.revoked = true` this used to do — the
	// registry tier was the one caller still flipping in place, so it was the one
	// tier where a revocation was not one act with everything else.
	authz_grants_rlock()
	target := authz_find_rec(s, id)
	authz_grants_runlock()
	rec := target or {
		// Idempotent: revoking an absent id is a no-op → absence (§2.5/§3.2).
		// No event either — nothing transitioned (§2.6 records transitions).
		return authz_absence()
	}
	if rec.revoked {
		// already revoked → absence (revocation is absence for check, §2.5).
		return authz_absence()
	}
	// Journal-FIRST per affected id (W3 R7/R8): each authz-revoked event
	// is appended and, on success, applied immediately — on a mid-cascade
	// fault both the log and live state hold the same PREFIX (consistency
	// at every prefix; the remainder re-runs idempotently).
	if fault := authz_journal_append(s, authz_revoked_event(id), rec.from_id, authz_issue_basis(rec), '') {
		return fault
	}
	authz_grants_mark_revoked(mut s, id)
	if cascade {
		if fault := authz_revoke_cascade(mut s, id) {
			return fault
		}
	}
	return authz_materialize_delegation(rec)
}

// authz_revoked_event builds the §2.6 revocation event (W3 R8).
fn authz_revoked_event(id string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'authz-revoked'
		attrs: [
			cx.Attribute{
				name:  'id'
				value: cx.sv_of(id)
			},
		]
	})
}

// #1024: the cascade journals per link and RECURSES, so it can hold no lock
// across its body — #997 named it the one deliberate exception. It no longer has
// to be: each LEVEL's live children are collected under one read bracket, and the
// journal-then-apply of each child runs after the release. Order is unchanged
// (basis order per level, depth-first per child) and so is the prefix guarantee —
// on a mid-cascade fault the log and live state still hold the same prefix. The
// flip goes through the write helper now, and its own `&& !d.revoked` guard makes
// a child two concurrent cascades both collected idempotent.
fn authz_revoke_cascade(mut s AuthzStore, parent_id string) ?cx.Node {
	authz_grants_rlock()
	mut kids := []&AuthzDelegation{}
	for d in s.delegations {
		if d.attenuates == parent_id && !d.revoked {
			kids << d
		}
	}
	authz_grants_runlock()
	for d in kids {
		if d.revoked {
			continue // a concurrent cascade reached this link first
		}
		if fault := authz_journal_append(s, authz_revoked_event(d.id), d.from_id,
			authz_issue_basis(d), '')
		{
			return fault
		}
		authz_grants_mark_revoked(mut s, d.id)
		if fault := authz_revoke_cascade(mut s, d.id) {
			return fault
		}
	}
	return none
}

// ── §3.3 grant-guardian (the two-validator authoring check) ──────────────────
fn authz_grant_guardian_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: grant-guardian expects (store, grant)')
	}
	mut s := authz_store_from_arg(args[0]) or {
		return if err.msg() == 'closed' {
			mk_err(code.authz_err_handle_closed, 'E_AUTHZ_HANDLE_CLOSED: grant-guardian on a closed authority store')
		} else {
			mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: grant-guardian expects an open [authz-store] handle')
		}
	}
	rec := authz_parse_delegation(args[1], s.tenant, true) or {
		return mk_err(code.authz_err_arg_invalid, err.msg())
	}
	// (two-validator authoring check — raises, never stores a bad grant, §2.8.)
	// 1. gate well-formedness (structural + semantic + bright-line).
	gate_check := authz_validate_gate(rec.gate)
	if is_err_value(gate_check) {
		return gate_check // CXER4701 / 4702 / 4706
	}
	// 2. assurance tier: guardian = T1 minimum; a T0 guardian is rejected (§2.7
	//    / §10.9 footnote 9). T2 required if any capability is irreversible.
	if rec.assurance == 't0' {
		return mk_err(code.authz_err_verify_failed, 'E_AUTHZ_VERIFY_FAILED: a guardian grant is T1 minimum — a T0 (session-attributed) guardian grant is rejected at authoring (§2.7)')
	}
	if !authz_tier_satisfiable(rec) {
		return mk_err(code.authz_err_verify_failed, 'E_AUTHZ_VERIFY_FAILED: irreversible capability requires T2 co-signing (M-of-N), grant declares ${rec.assurance}')
	}
	// 3. attenuation — the pinned [action …] within the grantor's authority.
	//
	// #1024: the same read-then-write restructure as authz_delegate_impl — both
	// basis reads in one bracket, journal unlocked, append under the write lock.
	// Steps 1 and 2 above (gate well-formedness, assurance tier) read only the
	// PRESENTED grant, never the basis, so they stay outside.
	now_secs := authz_store_clock(args, 2)
	authz_grants_rlock()
	atten_ok := authz_attenuation_ok(s, rec, now_secs)
	mut nrec := rec
	if atten_ok {
		authz_inherit_window(s, mut nrec)
	}
	authz_grants_runlock()
	if !atten_ok {
		return mk_err(code.authz_err_escalation, 'E_AUTHZ_ESCALATION: the guardian action conveys more than the grantor holds (§4.2)')
	}
	// Journal-FIRST (W3 R7, §2.6) — guardian grants ride the same
	// authz-issued event (the guardian shape is IN the value, R8).
	if fault := authz_journal_append(s, cx.mk_element(cx.Element{
		name:  'authz-issued'
		items: [rec.value]
	}), rec.from_id, authz_issue_basis(rec), '')
	{
		return fault
	}
	// store dormant-until-gate (§3.3).
	authz_grants_append(mut s, rec)
	return authz_materialize_delegation(rec)
}

// AuthzDebitEvent is one folded usage record.
struct AuthzDebitEvent {
mut:
	grant_id string
	ts_secs  i64
	count    i64
	spend    f64
	currency string
	alloc    string // '' = a direct draw; else the allocation it draws from
}

// AuthzMeterState is one meter's folded reading.
struct AuthzMeterState {
mut:
	count_used i64
	tokens     f64
	spend_used f64
	newest_ts  i64
}

// ── §3 escrow allocations (stream 10, cross_stream_coordination §3) ─────────
//
// A sub-delegation may RESERVE from its parent's meter: `[authz-allocated
// alloc= from= count= spend= currency=]` on the same authz stream — the
// reservation debits the PARENT chain at reservation time (window
// attribution pinned there: the fold uses the reservation event's ts, so a
// draw near a window boundary counts against the window the reservation was
// made in). Draws carrying alloc= deplete the ALLOCATION's own remainder
// (never the parent — one draw, one meter) and are checked at the debit
// commit. `[authz-allocation-expired alloc=]` reclaims the un-drawn
// remainder — NOT replenishment: after expiry the parent's consumption for
// that allocation is exactly what was DRAWN (the un-drawn part never left
// the window's budget). Scope: count/spend ONLY — `rate` is a flow
// property with no coherent cross-stream reservation (a reserved rate is
// waste or double-counted flow); it meters locally, un-escrowed.

struct AuthzAllocState {
mut:
	alloc       string
	from        string
	count_res   i64
	spend_res   f64
	currency    string
	ts_secs     i64
	expired     bool
	count_drawn i64
	spend_drawn f64
}

// authz_collect_raw walks the authz stream ONCE: raw debits (alloc-tagged
// kept), allocations, expiries — in seq order.
fn authz_collect_raw(s &AuthzStore) ([]AuthzDebitEvent, map[string]AuthzAllocState, ?cx.Node) {
	mut events := []AuthzDebitEvent{}
	mut allocs := map[string]AuthzAllocState{}
	mut j, errn, ok := store.jrn_get_open(authz_journal_handle(s))
	if !ok {
		return events, allocs, authz_err_with_cause(code.authz_err_store_fault, 'E_AUTHZ_STORE_FAULT: bound journal unavailable for the meter fold',
			errn)
	}
	store.jrn_refresh_head(mut j, authz_journal_stream)
	st := store.jrn_named_state(mut j, authz_journal_stream)
	entries := store.jrn_state_collect_range_of(j, authz_journal_stream, st, 1, st.head_seq)
	for en in entries {
		if !en.is_element() {
			continue
		}
		enel := en.element()
		ev := store.jrn_entry_event(enel)
		if !ev.is_element() {
			continue
		}
		evel := ev.element()
		ts := store.jrn_entry_attr(enel, 'ts')
		mut ts_secs := i64(0)
		if ts != '' {
			ts_secs = authz_secs_of(cx.mk_string(ts))
		}
		match evel.name {
			'authz-debited' {
				mut e := AuthzDebitEvent{
					grant_id: authz_el_attr(evel, 'id')
					count:    1
					ts_secs:  ts_secs
					alloc:    authz_el_attr(evel, 'alloc')
				}
				if cv := evel.attr_val('count') {
					if cv.is_int() {
						e.count = cv.int_value()
					}
				}
				if sv := evel.attr_val('spend') {
					e.spend = authz_node_f64(cx.mk_scalar(.string_type, sv))
				}
				e.currency = authz_el_attr(evel, 'currency')
				events << e
				if e.alloc != '' {
					if mut a := allocs[e.alloc] {
						a.count_drawn += e.count
						a.spend_drawn += e.spend
						allocs[e.alloc] = a
					}
				}
			}
			'authz-allocated' {
				mut a := AuthzAllocState{
					alloc:    authz_el_attr(evel, 'alloc')
					from:     authz_el_attr(evel, 'from')
					currency: authz_el_attr(evel, 'currency')
					ts_secs:  ts_secs
				}
				if cv := evel.attr_val('count') {
					if cv.is_int() {
						a.count_res = cv.int_value()
					}
				}
				if sv := evel.attr_val('spend') {
					a.spend_res = authz_node_f64(cx.mk_scalar(.string_type, sv))
				}
				allocs[a.alloc] = a
			}
			'authz-allocation-expired' {
				aid := authz_el_attr(evel, 'alloc')
				if mut a := allocs[aid] {
					a.expired = true
					allocs[aid] = a
				}
			}
			else {}
		}
	}
	return events, allocs, none
}

// authz_collect_debits reads the bound journal's authz stream and returns
// the PARENT-VISIBLE debit events in seq order (the meter-fold input):
// direct draws verbatim; each allocation as ONE synthetic parent debit at
// the RESERVATION instant — reserved amounts while active, exactly the
// DRAWN amounts once expired (the reclaim rule); alloc-tagged draws are
// excluded (their budget left the parent at reservation — one draw never
// meters twice). Fault → the CXER4710 err VALUE in the second slot.
fn authz_collect_debits(s &AuthzStore) ([]AuthzDebitEvent, ?cx.Node) {
	raw, allocs, fault := authz_collect_raw(s)
	if f := fault {
		return []AuthzDebitEvent{}, f
	}
	mut events := []AuthzDebitEvent{}
	for e in raw {
		if e.alloc == '' {
			events << e
		}
	}
	for _, a in allocs {
		mut e := AuthzDebitEvent{
			grant_id: a.from
			ts_secs:  a.ts_secs
			currency: a.currency
		}
		if a.expired {
			e.count = a.count_drawn
			e.spend = a.spend_drawn
		} else {
			e.count = a.count_res
			e.spend = a.spend_res
		}
		if e.count == 0 && e.spend == 0 {
			continue
		}
		events << e
	}
	events.sort(a.ts_secs < b.ts_secs)
	return events, none
}

// authz_meter_fold computes every bounds-bearing delegation's meter state
// from the debit events (R10): rate = token-bucket replay over event
// timestamps; count = monotone event-count sum; spend = the sum inside the
// CURRENT UTC-Z epoch-aligned window containing `now`.
fn authz_meter_fold(s &AuthzStore, events []AuthzDebitEvent, now_secs i64) map[string]AuthzMeterState {
	mut byid := map[string]&AuthzDelegation{}
	for d in s.delegations {
		byid[d.id] = d
	}
	// per-meter event lists (chain attribution — every bounds-bearing
	// ancestor of the granting delegation meters the event).
	mut per := map[string][]AuthzDebitEvent{}
	for e in events {
		mut cur := byid[e.grant_id] or { continue }
		mut seen := map[string]bool{}
		for {
			if seen[cur.id] {
				break
			}
			seen[cur.id] = true
			if cur.has_bounds {
				per[cur.id] << e
			}
			if cur.attenuates == '' {
				break
			}
			cur = byid[cur.attenuates] or { break }
		}
	}
	mut out := map[string]AuthzMeterState{}
	for d in s.delegations {
		if !d.has_bounds {
			continue
		}
		evs := per[d.id] or { []AuthzDebitEvent{} }
		mut st := AuthzMeterState{
			tokens: f64(d.b_rate_n)
		}
		mut last_ts := i64(0)
		mut first := true
		for e in evs {
			st.count_used += e.count
			if d.b_rate_per > 0 {
				if !first {
					st.tokens = authz_bucket_refill(st.tokens, f64(d.b_rate_n), f64(d.b_rate_per),
						e.ts_secs - last_ts)
				}
				st.tokens -= f64(e.count)
			}
			if d.b_has_spend && d.b_spend_per > 0 {
				if authz_window_start(e.ts_secs, d.b_spend_per) == authz_window_start(now_secs,
					d.b_spend_per)
				{
					st.spend_used += e.spend
				}
			}
			last_ts = e.ts_secs
			first = false
			if e.ts_secs > st.newest_ts {
				st.newest_ts = e.ts_secs
			}
		}
		if d.b_rate_per > 0 && !first && now_secs > last_ts {
			st.tokens = authz_bucket_refill(st.tokens, f64(d.b_rate_n), f64(d.b_rate_per),
				now_secs - last_ts)
		}
		out[d.id] = st
	}
	return out
}

@[inline]
fn authz_bucket_refill(tokens f64, cap_n f64, per_secs f64, elapsed i64) f64 {
	mut t := tokens + f64(elapsed) * cap_n / per_secs
	if t > cap_n {
		t = cap_n
	}
	return t
}

// authz_window_start — the UTC-Z epoch-aligned window containing `ts`
// (floor(ts/per)·per): the deterministic implementation of the ruled
// "UTC-Z calendar-aligned" rule (W4 R10; never tenant-local midnight).
@[inline]
fn authz_window_start(ts i64, per i64) i64 {
	if per <= 0 {
		return 0
	}
	mut w := (ts / per) * per
	if ts < 0 && ts % per != 0 {
		w -= per
	}
	return w
}

// authz_num emits an integral f64 as an int scalar (tokens=1) and a
// fractional one as a float scalar (tokens=1.5) — the reading parser
// accepts both.
fn authz_num(v f64) cx.Node {
	if v == f64(i64(v)) {
		return authz_int(i64(v))
	}
	return cx.mk_float(v)
}

// authz_float always emits a float scalar (money axes: spend-used=50.0).
fn authz_float(v f64) cx.Node {
	return cx.mk_float(v)
}

// authz_meters_impl — `[$authz:meters store opts]` (R10). opts.now pins the
// fold instant (controllable clock); default = the newest debit ts
// (data-derived — the fold stays deterministic with no ambient clock read).
fn authz_meters_impl(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: meters expects (store)')
	}
	s := authz_store_from_arg(args[0]) or {
		return if err.msg() == 'closed' {
			mk_err(code.authz_err_handle_closed, 'E_AUTHZ_HANDLE_CLOSED: meters on a closed authority store')
		} else {
			mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: meters expects an open [authz-store] handle')
		}
	}
	if !authz_has_journal(s) {
		return mk_err(code.authz_err_store_fault, 'E_AUTHZ_STORE_FAULT: meters needs the journal-bound (durable) tier — an unbound store has no debit log (§3.8)')
	}
	events, fault := authz_collect_debits(s)
	if f := fault {
		return f
	}
	cfg := if args.len > 1 { authz_opts(args[1]) } else { map[string]cx.Node{} }
	mut now_secs := authz_opt_secs(cfg, 'now')
	if now_secs == 0 {
		for e in events {
			if e.ts_secs > now_secs {
				now_secs = e.ts_secs
			}
		}
	}
	// #1024: `meters` is read-only ON THE BASIS but its input is a JOURNAL fold, so
	// the bracket starts AFTER authz_collect_debits — a read lock held across
	// jrn_* would put the authority basis behind journal I/O and give
	// authz_grants_lock a lock-order edge it does not have today (it is a leaf).
	// The fold and the emit walk are one bracket: authz_meter_fold indexes the
	// basis by id and walks it again for the bounds-bearing rows, and the emit
	// walk below reads `folded` against those same rows.
	authz_grants_rlock()
	folded := authz_meter_fold(s, events, now_secs)
	mut items := []cx.Node{}
	for d in s.delegations {
		if !d.has_bounds {
			continue
		}
		st := folded[d.id] or { AuthzMeterState{} }
		mut attrs := [
			cx.Attribute{
				name:  'id'
				value: cx.sv_of(d.id)
			},
		]
		if d.b_rate_per > 0 {
			tn := authz_num(st.tokens)
			if tn.is_scalar_node() {
				attrs << cx.Attribute{
					name:  'tokens'
					value: tn.scalar_node().value
				}
			}
		}
		if d.b_count > 0 {
			attrs << cx.Attribute{
				name:  'count-used'
				value: cx.sv_of(st.count_used)
			}
		}
		if d.b_has_spend {
			sn := authz_float(st.spend_used)
			if sn.is_scalar_node() {
				attrs << cx.Attribute{
					name:  'spend-used'
					value: sn.scalar_node().value
				}
			}
		}
		items << cx.mk_element(cx.Element{
			name:  'meter'
			attrs: attrs
		})
	}
	authz_grants_runlock()
	return cx.mk_element(cx.Element{
		name:  'meters'
		items: items
	})
}

// authz_debit_deny builds the commit-point exhaustion VALUE (R11) — the
// same CXER4713-as-data shape the PEP emits, minus the request context a
// debit does not have, plus the failing meter owner.
fn authz_debit_deny(conjunct string, meter_id string, retry_after i64) cx.Node {
	mut items := [
		authz_kv('code', authz_str('cx-err:CXER4713')),
		authz_kv('reason', authz_atom('budget-exhausted')),
		authz_kv('conjunct', authz_atom(conjunct)),
	]
	if retry_after > 0 {
		items << authz_kv('retry-after', authz_int(retry_after))
	}
	items << authz_kv('delegation', authz_str(meter_id))
	return cx.mk_element(cx.Element{
		name:  'deny'
		items: items
	})
}

// authz_debit_impl — `[$authz:debit store id opts]` (R9/R11): the L112
// commit-point primitive. Validates (journal-bound tier; known id;
// positive axes; declared currency), re-folds headroom AT the debit's
// effective instant, appends the event (ts pinned by opts.at), and
// returns a `[debited …]` receipt. Exhausted → the deny VALUE, no event.
// authz_allocate_impl — `[$authz:allocate store alloc-id {from, count?,
// spend?, currency?}]`: reserve from the parent's meter UNDER the commit
// path (headroom re-folded at the reservation instant; a reservation the
// parent cannot cover is the CXER4713 deny naming the failing conjunct).
// `rate` is refused — un-escrowable by rule.
fn authz_allocate_impl(args []cx.Node) cx.Node {
	if args.len < 3 {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: allocate expects (store, alloc-id, {from, count?|spend?})')
	}
	mut s := authz_store_from_arg(args[0]) or {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: allocate expects an open [authz-store] handle')
	}
	if !authz_has_journal(s) {
		return mk_err(code.authz_err_store_fault, 'E_AUTHZ_STORE_FAULT: allocate needs the journal-bound (durable) tier (§3.8)')
	}
	aid := authz_arg_str(args[1]) or {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: allocate expects an allocation id string')
	}
	cfg := authz_opts(args[2])
	from := authz_opt_str(cfg, 'from', '')
	if from == '' {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: allocate needs opts.from (the parent delegation)')
	}
	if _ := cfg['rate'] {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: rate is a FLOW property — a cross-stream rate reservation is unused capacity or double-counted flow; a sub-delegation carrying rate meters it locally, un-escrowed (cross_stream_coordination §3)')
	}
	// #1024: the parent-exists check is a basis walk — bracketed on its own. The
	// journal folds below must not run under it (see the note on `meters`).
	authz_grants_rlock()
	parent_known := authz_find_rec(s, from) != none
	authz_grants_runlock()
	if !parent_known {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: allocate names an unknown parent delegation `${from}`')
	}
	mut count := i64(0)
	if cn := cfg['count'] {
		if cn.is_scalar_node() {
			cv := cn.scalar_node().value
			if cv.is_int() {
				count = cv.int_value()
			}
		}
	}
	mut spend := f64(0)
	if sn := cfg['spend'] {
		spend = authz_node_f64(sn)
	}
	if count < 1 && spend <= 0 {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: allocate needs count >= 1 and/or spend > 0 (count and spend are the escrowable axes)')
	}
	currency := authz_opt_str(cfg, 'currency', '')
	_, allocs, fault0 := authz_collect_raw(s)
	if f := fault0 {
		return f
	}
	if aid in allocs {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: allocation `${aid}` already exists — allocation ids are single-use (reserve once, draw, expire)')
	}
	// headroom UNDER the commit path: fold the parent-visible events at the
	// reservation instant and walk the from-chain (the same walk debit runs).
	events, fault := authz_collect_debits(s)
	if f := fault {
		return f
	}
	at := authz_opt_str(cfg, 'at', '')
	mut eff_secs := i64(0)
	if at != '' {
		eff_secs = authz_secs_of(cx.mk_string(at))
	} else {
		for e in events {
			if e.ts_secs > eff_secs {
				eff_secs = e.ts_secs
			}
		}
	}
	// #1024: fold + index, one bracket. Once `byid` holds the records the chain
	// walk below touches no array — the records are stable heap objects — so the
	// headroom walk (which returns from inside) runs OUTSIDE the bracket and
	// cannot leak it.
	authz_grants_rlock()
	folded := authz_meter_fold(s, events, eff_secs)
	mut byid := map[string]&AuthzDelegation{}
	for d in s.delegations {
		byid[d.id] = d
	}
	authz_grants_runlock()
	mut cur := byid[from] or {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: allocate names an unknown parent delegation `${from}`')
	}
	mut seen := map[string]bool{}
	for {
		if seen[cur.id] {
			break
		}
		seen[cur.id] = true
		if cur.has_bounds {
			st := folded[cur.id] or { AuthzMeterState{} }
			if cur.b_count > 0 && count > 0 && st.count_used + count > cur.b_count {
				return authz_debit_deny('count', cur.id, 0)
			}
			if cur.b_spend_per > 0 && spend > 0 && st.spend_used + spend > cur.b_spend_amt {
				return authz_debit_deny('spend', cur.id, 0)
			}
		}
		if cur.attenuates == '' {
			break
		}
		cur = byid[cur.attenuates] or { break }
	}
	mut attrs := [
		cx.Attribute{
			name:  'alloc'
			value: cx.sv_of(aid)
		},
		cx.Attribute{
			name:  'from'
			value: cx.sv_of(from)
		},
	]
	if count > 0 {
		attrs << cx.Attribute{
			name:  'count'
			value: cx.sv_of(count)
		}
	}
	if spend > 0 {
		attrs << cx.Attribute{
			name:  'spend'
			value: cx.sv_of(spend)
		}
	}
	if currency != '' {
		attrs << cx.Attribute{
			name:  'currency'
			value: cx.sv_of(currency)
		}
	}
	ev := cx.mk_element(cx.Element{
		name:  'authz-allocated'
		attrs: attrs
	})
	if fault2 := authz_journal_append(s, ev, authz_opt_str(cfg, 'actor', 'escrow'),
		from, at)
	{
		return fault2
	}
	return cx.mk_element(cx.Element{
		name:  'allocated'
		attrs: attrs
	})
}

// authz_allocation_expire_impl — `[$authz:allocation-expire store alloc-id
// opts?]`: journal the reclaim. The un-drawn remainder returns to the
// parent's availability (never replenishment — it never left the window's
// budget); typically armed via a sched durable timer.
fn authz_allocation_expire_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: allocation-expire expects (store, alloc-id, opts?)')
	}
	mut s := authz_store_from_arg(args[0]) or {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: allocation-expire expects an open [authz-store] handle')
	}
	if !authz_has_journal(s) {
		return mk_err(code.authz_err_store_fault, 'E_AUTHZ_STORE_FAULT: allocation-expire needs the journal-bound (durable) tier (§3.8)')
	}
	aid := authz_arg_str(args[1]) or {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: allocation-expire expects an allocation id string')
	}
	_, allocs, fault := authz_collect_raw(s)
	if f := fault {
		return f
	}
	a := allocs[aid] or {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: allocation-expire names an unknown allocation `${aid}`')
	}
	if a.expired {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: allocation `${aid}` is already expired')
	}
	cfg := if args.len > 2 { authz_opts(args[2]) } else { map[string]cx.Node{} }
	ev := cx.mk_element(cx.Element{
		name:  'authz-allocation-expired'
		attrs: [
			cx.Attribute{
				name:  'alloc'
				value: cx.sv_of(aid)
			},
		]
	})
	if fault2 := authz_journal_append(s, ev, authz_opt_str(cfg, 'actor', 'escrow'),
		a.from, authz_opt_str(cfg, 'at', ''))
	{
		return fault2
	}
	return cx.mk_element(cx.Element{
		name:  'allocation-expired'
		attrs: [
			cx.Attribute{
				name:  'alloc'
				value: cx.sv_of(aid)
			},
			cx.Attribute{
				name:  'reclaimed-count'
				value: cx.sv_of(a.count_res - a.count_drawn)
			},
			cx.Attribute{
				name:  'reclaimed-spend'
				value: cx.sv_of(a.spend_res - a.spend_drawn)
			},
		]
	})
}

fn authz_debit_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: debit expects (store, id)')
	}
	mut s := authz_store_from_arg(args[0]) or {
		return if err.msg() == 'closed' {
			mk_err(code.authz_err_handle_closed, 'E_AUTHZ_HANDLE_CLOSED: debit on a closed authority store')
		} else {
			mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: debit expects an open [authz-store] handle')
		}
	}
	if !authz_has_journal(s) {
		return mk_err(code.authz_err_store_fault, 'E_AUTHZ_STORE_FAULT: debit needs the journal-bound (durable) tier — an unbound store has no commit point (§3.8; a meter that resets on restart is not a budget, L112)')
	}
	id := authz_arg_str(args[1]) or {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: debit expects a delegation id string')
	}
	// #1024: the id lookup is the basis walk; `rec` is carried past the release
	// (stable heap record) and the journal folds below stay outside the bracket.
	authz_grants_rlock()
	target := authz_find_rec(s, id)
	authz_grants_runlock()
	rec := target or {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: debit names an unknown delegation `${id}`')
	}
	cfg := if args.len > 2 { authz_opts(args[2]) } else { map[string]cx.Node{} }
	mut count := i64(1)
	if cn := cfg['count'] {
		if cn.is_scalar_node() {
			cv := cn.scalar_node().value
			if cv.is_int() {
				count = cv.int_value()
			}
		}
	}
	if count < 1 {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: debit count must be >= 1 — budgets meter authority exercised, refunds never credit back (L112)')
	}
	mut spend := f64(0)
	mut has_spend := false
	if sn := cfg['spend'] {
		spend = authz_node_f64(sn)
		has_spend = true
	}
	if has_spend && spend <= 0 {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: debit spend must be > 0 — budgets meter authority exercised, refunds never credit back (L112)')
	}
	currency := authz_opt_str(cfg, 'currency', '')
	at := authz_opt_str(cfg, 'at', '')
	// Escrow draw (stream 10, §3): a debit naming opts.allocation draws
	// the RESERVED allocation — one draw, one meter (the parent was
	// debited at reservation; drawing it again would double-count). The
	// remainder checks at THIS commit; the deny names the failing
	// conjunct.
	alloc_id := authz_opt_str(cfg, 'allocation', '')
	if alloc_id != '' {
		_, allocs, afault := authz_collect_raw(s)
		if f := afault {
			return f
		}
		a := allocs[alloc_id] or {
			return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: debit names an unknown allocation `${alloc_id}`')
		}
		if a.expired {
			return authz_debit_deny('allocation-expired', alloc_id, 0)
		}
		if a.from != id {
			return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: allocation `${alloc_id}` reserves from `${a.from}`, not `${id}` — a draw names its own meter')
		}
		if a.count_res > 0 && a.count_drawn + count > a.count_res {
			return authz_debit_deny('allocation-count', alloc_id, 0)
		}
		if a.spend_res > 0 && has_spend && a.spend_drawn + spend > a.spend_res {
			return authz_debit_deny('allocation-spend', alloc_id, 0)
		}
		mut aattrs := [
			cx.Attribute{
				name:  'id'
				value: cx.sv_of(id)
			},
			cx.Attribute{
				name:  'alloc'
				value: cx.sv_of(alloc_id)
			},
			cx.Attribute{
				name:  'count'
				value: cx.sv_of(count)
			},
		]
		if has_spend {
			aattrs << cx.Attribute{
				name:  'spend'
				value: cx.sv_of(spend)
			}
		}
		if currency != '' {
			aattrs << cx.Attribute{
				name:  'currency'
				value: cx.sv_of(currency)
			}
		}
		aev := cx.mk_element(cx.Element{
			name:  'authz-debited'
			attrs: aattrs
		})
		if fault3 := authz_journal_append(s, aev, authz_opt_str(cfg, 'actor', 'escrow'),
			id, at)
		{
			return fault3
		}
		return cx.mk_element(cx.Element{
			name:  'debited'
			attrs: aattrs
		})
	}
	// Headroom re-check UNDER the commit path (R11): fold at the debit's
	// effective instant, then verify every bounds-bearing chain link
	// admits this charge.
	events, fault := authz_collect_debits(s)
	if f := fault {
		return f
	}
	mut eff_secs := i64(0)
	if at != '' {
		eff_secs = authz_secs_of(cx.mk_string(at))
	} else {
		for e in events {
			if e.ts_secs > eff_secs {
				eff_secs = e.ts_secs
			}
		}
	}
	// #1024: fold + index under one bracket; the headroom chain walk below reads
	// only `byid`/`folded` and returns from inside, so it runs after the release.
	authz_grants_rlock()
	folded := authz_meter_fold(s, events, eff_secs)
	mut byid := map[string]&AuthzDelegation{}
	for d in s.delegations {
		byid[d.id] = d
	}
	authz_grants_runlock()
	mut cur := rec
	mut seen := map[string]bool{}
	for {
		if seen[cur.id] {
			break
		}
		seen[cur.id] = true
		if cur.has_bounds {
			st := folded[cur.id] or { AuthzMeterState{
				tokens: f64(cur.b_rate_n)
			} }
			if cur.b_count > 0 && st.count_used + count > cur.b_count {
				return authz_debit_deny('count', cur.id, 0)
			}
			if cur.b_rate_per > 0 && st.tokens < f64(count) {
				raf := (f64(count) - st.tokens) * f64(cur.b_rate_per) / f64(cur.b_rate_n)
				mut ra := i64(raf)
				if f64(ra) < raf {
					ra++
				}
				if ra < 1 {
					ra = 1
				}
				return authz_debit_deny('rate', cur.id, ra)
			}
			if cur.b_has_spend && has_spend {
				if currency != cur.b_spend_cur {
					return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: debit currency `${currency}` does not match the declared spend currency `${cur.b_spend_cur}` (§2.2)')
				}
				if st.spend_used + spend > cur.b_spend_amt {
					return authz_debit_deny('spend', cur.id, 0)
				}
			}
		}
		if cur.attenuates == '' {
			break
		}
		cur = byid[cur.attenuates] or { break }
	}
	// Append the transition event (journal-FIRST is trivially true here —
	// a debit has no in-process mutation; the log IS the meter).
	mut ev_attrs := [
		cx.Attribute{
			name:  'id'
			value: cx.sv_of(id)
		},
		cx.Attribute{
			name:  'count'
			value: cx.sv_of(count)
		},
	]
	if has_spend {
		sn := authz_float(spend)
		if sn.is_scalar_node() {
			ev_attrs << cx.Attribute{
				name:  'spend'
				value: sn.scalar_node().value
			}
		}
		ev_attrs << cx.Attribute{
			name:  'currency'
			value: cx.sv_of(currency)
		}
	}
	event := cx.mk_element(cx.Element{
		name:  'authz-debited'
		attrs: ev_attrs
	})
	if fault2 := authz_journal_append(s, event, rec.to_id, id, at) {
		return fault2
	}
	mut rc_items := [authz_kv('delegation', authz_str(id)),
		authz_kv('count', authz_int(count))]
	if has_spend {
		rc_items << authz_kv('spend', authz_float(spend))
		rc_items << authz_kv('currency', authz_str(currency))
	}
	return cx.mk_element(cx.Element{
		name:  'debited'
		items: rc_items
	})
}

// ── §3.9 propose-mode disposition (stream 6 W6b, L113/L114) ──────────────────
//
// The engine constructs proposals (cx:propose); authz DISPOSES: `approve`
// mints the Lane-2 claim binding the proposal's Tier-1 ADDRESS (never a
// name or args — forgeable); `commit` verifies fail-closed and executes;
// `resolve-cap` resolves a cap: authority-artifact address against the
// LIVE registry view. Codes: CXER4714 (proposal invalid — address /
// version / tier / divergence), CXER4715 (propose-only basis at commit),
// CXER4716 (cap: unresolved).

// authz_approve_impl — `[$authz:approve store proposal opts]`. Builds
// `[approval [subject hash=…] [by …] [tier :tN] [signature …]]`. The
// signature is caller-supplied and verified per the SHIPPED tier posture
// (authz_signature_ok — T1 single, T2 M-of-N; crypto composes in
// deployment). The store handle pins the tenant partition.
fn authz_approve_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: approve expects (store, proposal)')
	}
	s := authz_store_from_arg(args[0]) or {
		return if err.msg() == 'closed' {
			mk_err(code.authz_err_handle_closed, 'E_AUTHZ_HANDLE_CLOSED: approve on a closed authority store')
		} else {
			mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: approve expects an open [authz-store] handle')
		}
	}
	if !args[1].is_element() || (args[1].element()).name != 'proposal' {
		return mk_err(code.authz_err_proposal, 'E_AUTHZ_PROPOSAL_INVALID: approve expects a [proposal …] value (cx:propose) (cx-err:CXER4714)')
	}
	addr_n := code.value_tier1_address(args[1])
	if is_err_value(addr_n) {
		return authz_err_with_cause(code.authz_err_proposal, 'E_AUTHZ_PROPOSAL_INVALID: the proposal has no Tier-1 address', addr_n)
	}
	addr := authz_scalar_text(addr_n)
	cfg := if args.len > 2 { authz_opts(args[2]) } else { map[string]cx.Node{} }
	by := authz_opt_str(cfg, 'by', '')
	if by == '' {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: approve requires opts.by (the approving principal)')
	}
	tier := authz_opt_str(cfg, 'tier', 't1')
	sig := authz_opt_str(cfg, 'signature', '')
	if sig == '' {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: approve requires opts.signature (suite slot mandatory — verifiers fail closed, L113)')
	}
	_ = s
	return cx.mk_element(cx.Element{
		name:  'approval'
		items: [
			cx.mk_element(cx.Element{
				name:  'subject'
				attrs: [
					cx.Attribute{
						name:  'hash'
						value: cx.sv_of(addr)
					},
				]
			}),
			authz_kv('by', authz_str(by)),
			authz_kv('tier', authz_atom(tier)),
			authz_kv('signature', authz_str(sig)),
		]
	})
}

// authz_commit_impl — `[$authz:commit store proposal approval command
// opts]` (env-aware; R17): the fail-closed disposition chain, in order:
// (a) the proposal re-hashes to the approval's subject; (c) the
// approval verifies per its tier (the shipped posture); (d) no
// propose-only link grounds a commit (opts.basis names the presented
// delegation); [requires 'cap:…'] clauses re-resolve fail-closed;
// then the ENGINE half (b/e/i — version binding, precondition
// re-evaluation, execution: code.command_commit_execute); (h) an
// opts.debit charges the meter under the stream's commit lock; (j) the
// committed transition is journaled with actor + authority basis.
fn authz_commit_impl(args []cx.Node, mut env code.MatchEnv) cx.Node {
	if args.len < 4 {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: commit expects (store, proposal, approval, command)')
	}
	mut s := authz_store_from_arg(args[0]) or {
		return if err.msg() == 'closed' {
			mk_err(code.authz_err_handle_closed, 'E_AUTHZ_HANDLE_CLOSED: commit on a closed authority store')
		} else {
			mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: commit expects an open [authz-store] handle')
		}
	}
	if !authz_has_journal(s) {
		return mk_err(code.authz_err_store_fault, 'E_AUTHZ_STORE_FAULT: commit needs the journal-bound (durable) tier — no commit point without the trust log (§3.9)')
	}
	if !args[1].is_element() || (args[1].element()).name != 'proposal' {
		return mk_err(code.authz_err_proposal, 'E_AUTHZ_PROPOSAL_INVALID: commit expects a [proposal …] value (cx-err:CXER4714)')
	}
	proposal := args[1].element()
	// (a) address binding: the proposal re-hashes to the approval subject.
	addr_n := code.value_tier1_address(args[1])
	if is_err_value(addr_n) {
		return authz_err_with_cause(code.authz_err_proposal, 'E_AUTHZ_PROPOSAL_INVALID: the proposal has no Tier-1 address', addr_n)
	}
	paddr := authz_scalar_text(addr_n)
	if !args[2].is_element() || (args[2].element()).name != 'approval' {
		return mk_err(code.authz_err_proposal, 'E_AUTHZ_PROPOSAL_INVALID: commit expects an [approval …] claim (cx-err:CXER4714)')
	}
	approval := args[2].element()
	mut subj := ''
	mut appr_by := ''
	mut appr_tier := 't1'
	for it in approval.items {
		if it.is_element() {
			match it.element().name {
				'subject' {
					for a in it.element().attrs {
						if a.name == 'hash' {
							subj = cx.scalar_value_str_public(a.value)
						}
					}
				}
				'by' {
					if it.element().items.len == 1 {
						appr_by = authz_scalar_text(it.element().items[0])
					}
				}
				'tier' {
					if it.element().items.len == 1 {
						appr_tier = authz_scalar_text(it.element().items[0]).trim_left(':')
					}
				}
				else {}
			}
		}
	}
	if subj == '' || subj != paddr {
		return mk_err(code.authz_err_proposal, 'E_AUTHZ_PROPOSAL_INVALID: the approval binds address `${subj}` but the presented proposal re-hashes to `${paddr}` — a re-lowered/tampered proposal is a DIFFERENT proposal (L113/L139) (cx-err:CXER4714)')
	}
	// (c) approval verification per its tier — the shipped posture.
	if appr_tier == 't1' || appr_tier == 't2' {
		if !authz_signature_ok(approval, appr_tier) {
			return mk_err(code.authz_err_proposal, 'E_AUTHZ_PROPOSAL_INVALID: approval ${appr_tier} signature verification failed — verifiers fail closed (L113) (cx-err:CXER4714)')
		}
	}
	cfg := if args.len > 4 { authz_opts(args[4]) } else { map[string]cx.Node{} }
	// (d) propose-only screening over the presented basis chain.
	//
	// #1024: this is commit's ONLY read of the delegation basis, and it is the only
	// thing here that may be bracketed. Everything below re-enters: the [requires
	// 'cap:…'] loop calls authz_resolve_cap_impl and the (h) debit calls
	// authz_debit_impl — both verbs that take this same read lock — and
	// code.command_commit_execute runs arbitrary CX, which can reach ANY authz
	// verb including [$authz:delegate] and its WRITE lock. A whole-verb bracket
	// here self-deadlocks on the first nested read (a pthread rwlock does not
	// nest) and deadlocks outright on a nested write. So: one bracket, one call.
	basis := authz_opt_str(cfg, 'basis', '')
	mut basis_propose_only := false
	if basis != '' {
		authz_grants_rlock()
		basis_propose_only = authz_chain_propose_only(s, basis)
		authz_grants_runlock()
	}
	if basis_propose_only {
		return mk_err(code.authz_err_propose_only, 'E_AUTHZ_PROPOSE_ONLY: delegation `${basis}` (or an ancestor) is propose-only — it can ground a proposal but never a commit (L113) (cx-err:CXER4715)')
	}
	// [requires 'cap:…'] clauses re-resolve fail-closed at commit (L114).
	for it in proposal.items {
		if it.is_element() && it.element().name == 'requires' {
			for r in it.element().items {
				rs := authz_scalar_text(r)
				if rs.starts_with('cap:') {
					rr := authz_resolve_cap_impl([args[0], authz_str(rs)])
					if is_err_value(rr) {
						return rr
					}
				}
			}
		}
	}
	// engine VERIFY pass: version binding + precondition re-check (the
	// M5 order — a refused commit exercises no authority: no debit, no
	// body; W7 fix, authz-083 pins it with the exec counter).
	vres := code.command_commit_execute(args[3], proposal, true, false, mut env)
	if vres.refusal != '' {
		if vres.refusal == 'not-command' {
			return mk_err(code.authz_err_proposal, 'E_AUTHZ_PROPOSAL_INVALID: the presented value is not a command definition (cx-err:CXER4714)')
		}
		if vres.refusal == 'version-mismatch' {
			return mk_err(code.authz_err_proposal, 'E_AUTHZ_PROPOSAL_INVALID: the presented command definition does not match the approved Tier-1 def-text address — commit runs the EXACT approved version (L139) (cx-err:CXER4714)')
		}
		return mk_err(code.authz_err_proposal, 'E_AUTHZ_PROPOSAL_INVALID: ${vres.refusal} — commit re-checks live facts (L113) (cx-err:CXER4714)')
	}
	// [requires-at] (stream 10, L156/M26): the B3 ADMISSION read, at the
	// commit point, before any authority is exercised — the target
	// stream's head at-or-past the pinned seq with the entry
	// hash-matching, else CXER4950 (the commit refused, no debit, no
	// body). Admission is bracketed around the execute pass and never
	// outlives this commit.
	mut pin_src := ''
	if strm, pseq, phash := code.command_pin_of(args[3], mut env) {
		if refusal := store.coord_pin_check(authz_journal_handle(s), strm, pseq, phash) {
			return refusal
		}
		if sa := code.command_pin_src_addr(args[3], mut env) {
			pin_src = sa
		}
	}
	// (h) the commit-point debit, under the stream's commit lock —
	// BEFORE the body runs (M5: "debits the spend meter under the
	// stream's commit lock"): an exhausted meter refuses with the body
	// never executed and no dedup record written.
	if dn := cfg['debit'] {
		if dn.is_map_node() {
			dcfg := authz_opts(dn)
			did := authz_opt_str(dcfg, 'id', basis)
			mut d_args := [args[0], authz_str(did)]
			d_args << dn
			dr := authz_debit_impl(d_args)
			if is_err_value(dr) || (dr.is_element() && (dr.element()).name == 'deny') {
				return dr
			}
		}
	}
	// engine EXECUTE pass (preconditions already checked — once). The
	// pin admission brackets EXACTLY this call — set after every refusal
	// path (debit included), cleared before any return.
	if pin_src != '' {
		code.command_pin_admit(mut env, pin_src)
	}
	res := code.command_commit_execute(args[3], proposal, false, true, mut env)
	if pin_src != '' {
		code.command_pin_clear(mut env, pin_src)
	}
	if res.refusal != '' {
		return mk_err(code.authz_err_proposal, 'E_AUTHZ_PROPOSAL_INVALID: ${res.refusal} (cx-err:CXER4714)')
	}
	// (j) journal the committed transition — actor + authority basis.
	actor := authz_opt_str(cfg, 'actor', appr_by)
	authority := if basis != '' { basis } else { 'principal' }
	ev := cx.mk_element(cx.Element{
		name:  'command-committed'
		attrs: [
			cx.Attribute{
				name:  'proposal'
				value: cx.sv_of(paddr)
			},
		]
	})
	if fault := authz_journal_append(s, ev, actor, authority, authz_opt_str(cfg, 'at', '')) {
		return fault
	}
	return res.outcome
}

// authz_stdlib_builtin_env is the env-aware authz dispatcher (commit
// executes the command body — it needs the evaluator). Registered via
// ring2_env_register_main (ring2_register.v).
pub fn authz_stdlib_builtin_env(name string, args []cx.Node, mut env code.MatchEnv) ?cx.Node {
	match name {
		'authz-commit' { return authz_commit_impl(args, mut env) }
		else { return none }
	}
}
