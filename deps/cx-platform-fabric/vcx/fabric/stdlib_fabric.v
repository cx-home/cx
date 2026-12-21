@[has_globals]
module fabric

import store
import identity {
	// cx-platform-identity, split to vcx/identity/ (module identity): fabric pins it (RULED: RS-24)
	session_kv,
}
import code {
	BusPattern,
	bus_attr,
	bus_attr_bool,
	bus_attr_int,
	bus_compile_pattern,
	bus_empty,
	bus_err_value_of,
	bus_int,
	bus_map_entries,
	bus_map_value,
	bus_null,
	bus_pattern_matches,
	bus_plain_string,
	bus_seq,
	bus_stamp_closeable,
	bus_str,
	MatchEnv,
	apply_fn_value,
	is_err_value,
	is_fn_value,
	mk_err,
	cst_pin_refusal
cst_read_declared
cst_check_floor,
}

import cx
import sync
import time

// stdlib_fabric.v — native primitives for the `cx-fabric` bundled package
// (spec/03-approved/xap/fabric.md; issues #518/#531; band CXER4920–4949).
//
// P0 = the EMBEDDED tier: platform eventing composed from shipped primitives
// — the durable plane is a journal stream plus delivery (subscribe/receive/
// ack with consumer-group offsets persisted as store data through the
// journal's own store, spec §9), the transient plane is latest-wins
// in-process channels (spec §6/§12). fabric adds NO storage, digest,
// ordering, or crypto mechanism of its own: publishes delegate to
// journal-append (per-stream commit lock IS the sequencing, spec §10),
// catch-up reads delegate to journal-since, offsets ride the same
// doc-backed-alias pattern journal's own head pointers use.
//
// CAPABILITY: fabric introduces NO capability of its own (the journal/store
// posture): a mem:// journal is capability-free, a file:// journal is gated
// by store's read/write at store's own effect points, remote by net. The
// spec §11 observe/publish/consume GRANTS are the served tier's PEP model
// (P1) — embedded-tier authority is the process's own, exactly as bus/
// journal. Single-threaded by contract, like bus (§2.1 discipline).
//
// PATTERNS: subscription patterns are bus.md §2.2 REUSED VERBATIM —
// bus_compile_pattern / bus_pattern_matches (topic atom with terminal `.*`
// prefix-glob per the #397 cutover, head-name string, arity-1 boolean
// predicate). fabric adds no pattern forms (spec §7). Matching applies to
// the published EVENT (the `[event]` child's payload), never the [entry]
// envelope.
//
// `receive` evaluates predicate patterns (applies a CX callable), so it
// dispatches through fabric_stdlib_builtin_env (env-aware chain in eval.v,
// beside bus/journal); every other primitive is env-free via
// fabric_stdlib_builtin in stdlib_dispatch.v.

// ── error band CXER4920–4949 (spec §16 error posture) ────────────────────

const fab_err_arg_invalid = 'cx-err:CXER4920' // E_FABRIC_ARG_INVALID
const fab_err_handle = 'cx-err:CXER4921' // E_FABRIC_HANDLE (unknown/closed)
const fab_err_observe_only = 'cx-err:CXER4922' // E_FABRIC_OBSERVE_ONLY (ack on observe sub)
const fab_err_group = 'cx-err:CXER4923' // E_FABRIC_GROUP (ack without a group / group on observe)
const fab_err_offset = 'cx-err:CXER4924' // E_FABRIC_OFFSET (malformed ack seq)
const fab_err_policy = 'cx-err:CXER4931' // E_FABRIC_POLICY (malformed/conflicting redelivery policy, §9.1)
const fab_err_no_responder = 'cx-err:CXER4932' // E_FABRIC_NO_RESPONDER (request on a channel with no live responder, §12.1)
const fab_err_responder = 'cx-err:CXER4933' // E_FABRIC_RESPONDER (responder registration conflict — sticky-exclusive, §12.1)
const fab_err_req_timeout = 'cx-err:CXER4934' // E_FABRIC_REQUEST_TIMEOUT (request deadline expired, §12.1)

// ── state model ───────────────────────────────────────────────────────────
//
// A fabric handle owns mutable delivery state (subscription cursors, the
// transient channel map) that cannot live in an immutable CX value, so —
// exactly like bus/journal/store — each open fabric is a heap FabricState in
// a process-global registry, referenced by the integer handle on the
// returned `[fabric handle=N …]` element. The underlying journal is held as
// the ORIGINAL `[journal]` element and re-resolved per operation, so journal
// lifecycle errors (CXER4612 closed etc.) surface verbatim — composition,
// not wrapping.

@[heap]
struct FabricSub {
mut:
	id      int
	stream  string
	pattern BusPattern
	group   string // '' = ungrouped (no committable offset)
	observe bool   // observe-only: receive allowed, ack refused (§11)
	active  bool
	// declared_consistency is the stream-7 per-subscription floor (L123):
	// the `consistency` subscribe-opts tokens, validated ONCE at subscribe
	// against fab_sub_guarantee_advert. Empty = undeclared.
	declared_consistency []string
	// cursor = the NEXT journal seq this subscription scans (delivery
	// position). Distinct from the group's COMMITTED offset (persisted via
	// ack): crash-and-resubscribe resumes from committed+1 — the uncommitted
	// tail redelivers, the spec §19.3 at-least-once contract.
	cursor    i64
	committed i64
	// §9.1 redelivery policy (group state, persisted beside the offset):
	// max_deliveries = 0 means no policy. `counted` marks that this
	// subscription lifetime already did its head-of-tail attempt accounting —
	// only the resume head gets a delivery record, later deliveries in the
	// same lifetime must not clobber it.
	max_deliveries i64
	dlq            string
	counted        bool
	// handed: the seqs above the committed offset this subscription handed
	// out (policy-bearing groups only). An ack that moves the offset charges
	// the lowest one left a §9.1 attempt — a delivery never confirmed counts,
	// whatever its place behind the head (cx-platform-fabric#19).
	handed []i64
	// charged: the seq this subscription life last charged (0 = none) — an
	// entry is charged once per life, at the gate or at an ack
	charged i64
	// §9.3 opts.upcast: journal.md §3.9's chain, applied to each entry before delivery
	upcast     cx.Node
	has_upcast bool
}

@[heap]
pub struct FabricState {
pub mut:
	handle       int
	open         bool
	journal_elem cx.Node
	subs         map[int]&FabricSub
	next_sub     int
	// transient plane: latest-wins value per channel key (spec §6/§12);
	// key shape `<tenant>/<scope>/<name>` is the caller's convention —
	// embedded tier is one process/one trust domain, tenancy is enforced at
	// the served tier's attach (P1).
	channels map[string]cx.Node
	// a channel's latest value kept as its canonical text (FabLatest): the
	// served tier's scanned emit keeps the text it read, and the node is
	// made at the first read (cx-platform-fabric#11). A live slot is the
	// channel's latest value; `channels` then holds an older one or none.
	latest       map[string]&FabLatest
	latest_reads int // the latest values made into nodes from their text
	// §12.1 request-reply: registered responder callables per channel —
	// sticky-exclusive (a second respond refuses while the holder lives; the
	// embedded holder lives until fabric close). The callable never leaves
	// the process.
	responders map[string]cx.Node
	next_resp  int
}

@[heap]
struct FabricRegistry {
mut:
	fabrics map[int]&FabricState
	// remote handles (stdlib_fabric_remote.v, #531 P3) share the id space so
	// a [fabric handle=N] element is unambiguous across the two tiers.
	remotes map[int]&FabricRemote
	// cx-platform-fabric#21: a closed remote handle leaves `remotes`; only
	// what its id still answers with is kept here (FabClosedRemote: no maps,
	// no socket), so the id answers as a closed handle; `rmu` guards remotes,
	// closed and next_id for remote handles
	closed  map[int]&FabClosedRemote
	rmu     &sync.Mutex = unsafe { nil }
	next_id int
}

__global (
	g_fabric_reg voidptr
)

fn fabric_reg() &FabricRegistry {
	if g_fabric_reg == unsafe { nil } {
		r := &FabricRegistry{
			fabrics: map[int]&FabricState{}
			remotes: map[int]&FabricRemote{}
			closed:  map[int]&FabClosedRemote{}
			rmu:     sync.new_mutex()
		}
		g_fabric_reg = voidptr(r)
	}
	return unsafe { &FabricRegistry(g_fabric_reg) }
}

pub fn fabric_lookup(id int) ?&FabricState {
	reg := fabric_reg()
	return reg.fabrics[id] or { return none }
}

// ── value helpers (the bus_* helpers are reused where shapes match) ───────

// fab_handle_of / fab_sub_id_of read the name and the attributes only (element_head): an argument
// of any verb the chain asks is probed here, and element() on a shaped record list or a vector-backed
// array builds its records as items (cx-core-code#164: a 9,000,000-record join answer built 4 GB of
// maps because [$count] passed through this probe).
pub fn fab_handle_of(n cx.Node, elem_name string) ?int {
	if n.is_element() {
		e := n.element_head()
		if e.name == elem_name {
			for a in e.attrs {
				if a.name == 'handle' {
					return cx.scalar_value_str_public(a.value).int()
				}
			}
		}
	}
	return none
}

fn fab_sub_id_of(n cx.Node) ?int {
	if n.is_element() {
		e := n.element_head()
		if e.name == 'fabric-sub' {
			for a in e.attrs {
				if a.name == 'id' {
					return cx.scalar_value_str_public(a.value).int()
				}
			}
		}
	}
	return none
}

// fab_get_open resolves a `[fabric]` argument to its live state.
fn fab_get_open(arg cx.Node) (&FabricState, cx.Node, bool) {
	id := fab_handle_of(arg, 'fabric') or {
		return unsafe { nil }, mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: not a [fabric] handle'), false
	}
	f := fabric_lookup(id) or {
		return unsafe { nil }, mk_err(fab_err_handle, 'E_FABRIC_HANDLE: unknown fabric handle ${id}'), false
	}
	if !f.open {
		return unsafe { nil }, mk_err(fab_err_handle, 'E_FABRIC_HANDLE: operation on a closed fabric'), false
	}
	return f, bus_null(), true
}

// fab_get_sub resolves a `[fabric-sub]` argument to (fabric, sub).
fn fab_get_sub(arg cx.Node) (&FabricState, &FabricSub, cx.Node, bool) {
	fid := fab_handle_of(arg, 'fabric-sub') or {
		return unsafe { nil }, unsafe { nil }, mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: not a [fabric-sub] handle'), false
	}
	sid := fab_sub_id_of(arg) or {
		return unsafe { nil }, unsafe { nil }, mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: not a [fabric-sub] handle'), false
	}
	f := fabric_lookup(fid) or {
		return unsafe { nil }, unsafe { nil }, mk_err(fab_err_handle, 'E_FABRIC_HANDLE: unknown fabric handle ${fid}'), false
	}
	if !f.open {
		return unsafe { nil }, unsafe { nil }, mk_err(fab_err_handle, 'E_FABRIC_HANDLE: operation on a closed fabric'), false
	}
	s := f.subs[sid] or {
		return unsafe { nil }, unsafe { nil }, mk_err(fab_err_handle, 'E_FABRIC_HANDLE: unknown subscription id ${sid}'), false
	}
	if !s.active {
		return unsafe { nil }, unsafe { nil }, mk_err(fab_err_handle, 'E_FABRIC_HANDLE: subscription ${sid} is cancelled'), false
	}
	return f, s, bus_null(), true
}

fn fab_elem(f &FabricState) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'fabric'
		attrs: [
			bus_attr_int('handle', f.handle),
			bus_attr('state', if f.open { 'open' } else { 'closed' }),
			bus_attr('on-close', 'fabric/close'),
		]
	})
}

fn fab_sub_elem(f &FabricState, s &FabricSub) cx.Node {
	mut attrs := [
		bus_attr_int('handle', f.handle),
		bus_attr_int('id', s.id),
		bus_attr('stream', s.stream),
	]
	if s.group != '' {
		attrs << bus_attr('group', s.group)
	}
	if s.observe {
		attrs << bus_attr_bool('observe', true)
	}
	// the delivery §4 contract attrs (additive — RULED: U1.2a; #762 V4):
	// the durable plane is journal-backed (retention=full), pull-flow;
	// sharing follows the group axis.
	attrs << bus_attr('rung', ':complete-ordered')
	attrs << bus_attr('sharing', if s.group == '' { 'independent' } else { 'group' })
	attrs << bus_attr('flow', 'pull')
	attrs << bus_attr('retention', 'full')
	attrs << bus_attr('on-close', 'fabric-unsubscribe')
	// Stream 7 (L123): the declared floor is inspectable on the sub element.
	if s.declared_consistency.len > 0 {
		mut toks := []string{}
		for t in s.declared_consistency {
			toks << ':${t}'
		}
		attrs << bus_attr('consistency', toks.join(' '))
	}
	// #605: head seq on the sub element — tier parity with the served
	// daemon's [fabric-sub head=…] reply (0 = empty stream).
	mut head := i64(0)
	if hn := store.journal_stdlib_builtin('journal-head', [f.journal_elem,
		bus_str(s.stream)]) {
		if hn.is_element() && hn.element().name == 'entry' {
			head = hn.element().attr('seq').i64()
		}
	}
	attrs << bus_attr_int('head', head)
	return cx.mk_element(cx.Element{
		name:  'fabric-sub'
		attrs: attrs
	})
}

// fab_arg_string reads a non-empty plain string argument.
fn fab_arg_string(n cx.Node) ?string {
	s := bus_plain_string(n) or {
		code.note_operand_fault('fabric', 'fabric-', 'string', n)
		return none
	}
	if s == '' {
		code.note_operand_fault('fabric', 'fabric-', 'non-empty string', n)
		return none
	}
	return s
}

fn fab_arg_int(n cx.Node) ?i64 {
	if n.is_scalar_node() {
		v := n.scalar_node().value
		if v.is_int() {
			return v.int_value()
		}
	}
	code.note_operand_fault('fabric', 'fabric-', 'int', n)
	return none
}

// fab_journal_of re-resolves the fabric's underlying journal. Journal
// lifecycle errors surface verbatim (composition honesty).
fn fab_journal_of(f &FabricState) (&store.Journal, cx.Node, bool) {
	return store.jrn_get_open(f.journal_elem)
}

// ── offsets (spec §9: derived-position artifacts as store data) ───────────
//
// The committed group offset persists as a tiny `[fabric-offset]` doc behind
// a doc-backed alias in the journal's OWN store — the exact pattern journal
// uses for its head/algo pointers (jrn_set_meta_alias): put-doc + set-alias,
// read = alias → doc → attribute. Key convention (spec §9/§19.4):
// `fabric/<tenant>/<stream>/<group>/offset`.

fn fab_offset_alias(tenant string, stream string, group string) string {
	return 'fabric/${tenant}/${stream}/${group}/offset'
}

fn fab_load_committed(j &store.Journal, stream string, group string) i64 {
	alias := fab_offset_alias(j.tenant, stream, group)
	dhash := store.jrn_store_get_alias(j.store_id, alias) or { return 0 }
	text := store.jrn_store_get_doc_text(j.store_id, dhash) or { return 0 }
	parsed := cx.parse(text) or { return 0 }
	if parsed.elements.len > 0 {
		e := parsed.elements[0]
		if e.is_element() {
			if e.element().name == 'fabric-offset' {
				for a in e.element().attrs {
					if a.name == 'seq' {
						return cx.scalar_value_str_public(a.value).i64()
					}
				}
			}
		}
	}
	return 0
}

fn fab_persist_committed(j &store.Journal, stream string, group string, seq i64) {
	doc := cx.mk_element(cx.Element{
		name:  'fabric-offset'
		attrs: [
			bus_attr('stream', stream),
			bus_attr('group', group),
			bus_attr_int('seq', seq),
		]
	})
	store.jrn_set_meta_alias(j.store_id, fab_offset_alias(j.tenant, stream, group), doc)
}

// ── §9.1 redelivery policy + dead-letter (group state beside the offset) ──
//
// The policy (`max-deliveries` + `dlq`) and the delivery record (head seq +
// attempt count) are derived-position artifacts exactly like the committed
// offset: tiny docs behind doc-backed aliases in the journal's own store.
// Attempt accounting keys on the HEAD OF THE UNCOMMITTED TAIL — under
// cumulative ack the head is the only event that can block the group — and
// counts head-deliveries: a subscription resume that redelivers the same
// head increments, a moved head resets. On exhaustion the head publishes to
// the DLQ stream as a [dead-letter] envelope (attribution actor = the
// group, authority = fabric:dlq) and the offset auto-commits through it.

fn fab_policy_alias(tenant string, stream string, group string) string {
	return 'fabric/${tenant}/${stream}/${group}/policy'
}

fn fab_delivery_alias(tenant string, stream string, group string) string {
	return 'fabric/${tenant}/${stream}/${group}/delivery'
}

// fab_load_meta_doc reads one alias-backed meta doc, returning the element
// when present and named `want`.
fn fab_load_meta_doc(j &store.Journal, alias string, want string) ?cx.Element {
	dhash := store.jrn_store_get_alias(j.store_id, alias) or { return none }
	text := store.jrn_store_get_doc_text(j.store_id, dhash) or { return none }
	parsed := cx.parse(text) or { return none }
	if parsed.elements.len > 0 {
		e := parsed.elements[0]
		if e.is_element() {
			if e.element().name == want {
				return *e.element()
			}
		}
	}
	return none
}

fn fab_elem_attr_i64(e cx.Element, name string) i64 {
	for a in e.attrs {
		if a.name == name {
			return cx.scalar_value_str_public(a.value).i64()
		}
	}
	return 0
}

fn fab_elem_attr_str(e cx.Element, name string) string {
	for a in e.attrs {
		if a.name == name {
			return cx.scalar_value_str_public(a.value)
		}
	}
	return ''
}

// fab_load_policy returns the group's persisted policy (0, '') when none.
fn fab_load_policy(j &store.Journal, stream string, group string) (i64, string) {
	e := fab_load_meta_doc(j, fab_policy_alias(j.tenant, stream, group), 'fabric-policy') or {
		return 0, ''
	}
	return fab_elem_attr_i64(e, 'max-deliveries'), fab_elem_attr_str(e, 'dlq')
}

fn fab_persist_policy(j &store.Journal, stream string, group string, max i64, dlq string) {
	doc := cx.mk_element(cx.Element{
		name:  'fabric-policy'
		attrs: [
			bus_attr('stream', stream),
			bus_attr('group', group),
			bus_attr_int('max-deliveries', max),
			bus_attr('dlq', dlq),
		]
	})
	store.jrn_set_meta_alias(j.store_id, fab_policy_alias(j.tenant, stream, group), doc)
}

// fab_load_delivery returns the group's delivery record (head seq, attempts);
// (0, 0) when none.
fn fab_load_delivery(j &store.Journal, stream string, group string) (i64, i64) {
	e := fab_load_meta_doc(j, fab_delivery_alias(j.tenant, stream, group), 'fabric-delivery') or {
		return 0, 0
	}
	return fab_elem_attr_i64(e, 'seq'), fab_elem_attr_i64(e, 'attempts')
}

// fab_entry_with_attempts is a received `[entry …]` carrying `attempts=N`: the
// §9.1 delivery count of the group's resume head, which only a policy-bearing
// group subscription keeps. Every other entry carries no attempts= (no count
// exists for it), so its absence never reads as a first delivery it may not be.
fn fab_entry_with_attempts(e cx.Element, attempts i64) cx.Node {
	mut attrs := e.attrs.filter(it.name != 'attempts')
	attrs << bus_attr_int('attempts', attempts)
	return cx.mk_element(cx.Element{
		name:  e.name
		attrs: attrs
		items: e.items
	})
}

// fab_sub_handed records a seq a policy-bearing group subscription handed out
// above its committed offset (ascending: the receive path hands in order).
fn fab_sub_handed(mut s FabricSub, seq i64) {
	if s.max_deliveries > 0 && s.group != '' && seq > s.committed {
		s.handed << seq
	}
}

// fab_charge_delivery records one §9.1 attempt for `seq`, an entry already in
// a consumer's hands (cx-platform-fabric#19): the count it would carry as the
// group's head, persisted, never a dead-letter here — the next consumer life
// gates it at its head and dead-letters it once the count is past the max.
pub fn fab_charge_delivery(j &store.Journal, stream string, group string, seq i64) {
	rec_seq, rec_att := fab_load_delivery(j, stream, group)
	next := if rec_seq == seq { rec_att + 1 } else { i64(1) }
	fab_persist_delivery(j, stream, group, seq, next)
}

fn fab_persist_delivery(j &store.Journal, stream string, group string, seq i64, attempts i64) {
	doc := cx.mk_element(cx.Element{
		name:  'fabric-delivery'
		attrs: [
			bus_attr('stream', stream),
			bus_attr('group', group),
			bus_attr_int('seq', seq),
			bus_attr_int('attempts', attempts),
		]
	})
	store.jrn_set_meta_alias(j.store_id, fab_delivery_alias(j.tenant, stream, group), doc)
}

// fab_policy_from_opts reads the §9.1 policy keys off subscribe opts.
// Returns (max, dlq, err, ok): (0, '', _, true) = no policy declared.
fn fab_policy_from_opts(opts cx.Node) (i64, string, cx.Node, bool) {
	mut max := i64(0)
	mut dlq := ''
	mut saw_max := false
	if v := bus_map_value(opts, 'max-deliveries') {
		iv := fab_arg_int(v) or {
			return 0, '', mk_err(fab_err_policy, 'E_FABRIC_POLICY: max-deliveries must be an int ≥ 1'), false
		}
		max = iv
		saw_max = true
	}
	if v := bus_map_value(opts, 'dlq') {
		s := fab_arg_string(v) or {
			return 0, '', mk_err(fab_err_policy, 'E_FABRIC_POLICY: dlq must be a non-empty stream name'), false
		}
		dlq = s
	}
	if !saw_max && dlq == '' {
		return 0, '', bus_null(), true
	}
	if !saw_max || dlq == '' {
		return 0, '', mk_err(fab_err_policy, 'E_FABRIC_POLICY: max-deliveries and dlq come together or not at all (a limit without a destination would discard truth; a destination without a limit never fires)'), false
	}
	if max < 1 {
		return 0, '', mk_err(fab_err_policy, 'E_FABRIC_POLICY: max-deliveries must be ≥ 1'), false
	}
	return max, dlq, bus_null(), true
}

// fab_policy_resolve reconciles a declared policy with the group's persisted
// one (§9.1): a first declaration persists, an identical redeclaration is
// idempotent, a conflicting one refuses loudly, and an undeclared subscribe
// inherits. Returns the effective (max, dlq).
fn fab_policy_resolve(j &store.Journal, stream string, group string, decl_max i64, decl_dlq string) (i64, string, cx.Node, bool) {
	if decl_max > 0 && decl_dlq == stream {
		return 0, '', mk_err(fab_err_policy, 'E_FABRIC_POLICY: dlq must differ from the source stream (no self-loop)'), false
	}
	have_max, have_dlq := fab_load_policy(j, stream, group)
	if decl_max == 0 {
		return have_max, have_dlq, bus_null(), true // inherit (possibly none)
	}
	if have_max == 0 {
		fab_persist_policy(j, stream, group, decl_max, decl_dlq)
		return decl_max, decl_dlq, bus_null(), true
	}
	if have_max == decl_max && have_dlq == decl_dlq {
		return have_max, have_dlq, bus_null(), true // idempotent redeclaration
	}
	return 0, '', mk_err(fab_err_policy, 'E_FABRIC_POLICY: group "${group}" already carries {max-deliveries: ${have_max}, dlq: "${have_dlq}"} — a conflicting redeclaration ({max-deliveries: ${decl_max}, dlq: "${decl_dlq}"}) refuses (group siblings never run divergent policies silently)'), false
}

// fab_dead_letter is the §9.1 envelope of an exhausted head: `[dead-letter
// stream= seq= group= attempts= <event>]`, `attempts` the deliveries that were
// made, the entry's event its child. One construction for the store-alias
// gate below and the tenure gate of a placement mount (§10.1).
fn fab_dead_letter(stream string, group string, seq i64, attempts i64, entry cx.Element) cx.Node {
	mut event := bus_null()
	for ch in entry.items {
		if ch.is_element() {
			if ch.element().name == 'event' && ch.element().items.len > 0 {
				event = ch.element().items[0]
			}
		}
	}
	return cx.mk_element(cx.Element{
		name:  'dead-letter'
		attrs: [
			bus_attr('stream', stream),
			bus_attr_int('seq', seq),
			bus_attr('group', group),
			bus_attr_int('attempts', attempts),
		]
		items: [event]
	})
}

// fab_dead_letter_attribution — the dead-letter append's attribution: actor =
// the group, authority = `fabric:dlq` (the policy fired, not a session).
fn fab_dead_letter_attribution(group string, dlq string) cx.Node {
	return cx.mk_map([
		session_kv('actor', bus_str(group)),
		session_kv('authority', bus_str('fabric:dlq')),
		session_kv('stream', bus_str(dlq)),
	])
}

// fab_append_held — an append's answer that says its commit write failed and the open journal
// holds the entry (the store's CXER1116 with held=true, cx-platform-store#220): it is written
// with the next commit, so the caller goes on as after an append and never appends it again
fn fab_append_held(r cx.Node) bool {
	if !is_err_value(r) || !r.is_element() {
		return false
	}
	for a in r.element().attrs {
		if a.name == 'held' {
			return cx.scalar_value_str_public(a.value) == 'true'
		}
	}
	return false
}

// fab_policy_gate runs the §9.1 accounting for the resume head — the first
// pattern-matching entry above the group's committed offset in a delivery
// pass. Returns (deliver, err, ok):
//   deliver=true  — record persisted (attempts incremented/reset), deliver;
//   deliver=false — attempts exhausted: the entry was dead-lettered to the
//                   DLQ stream and the offset committed THROUGH seq (the
//                   caller updates its committed mirror and must not
//                   deliver);
//   ok=false      — store/journal fault (fail loud, surface err verbatim).
fn fab_policy_gate(j &store.Journal, journal_elem cx.Node, stream string, group string, seq i64, entry cx.Element, max i64, dlq string) (bool, cx.Node, bool) {
	rec_seq, rec_att := fab_load_delivery(j, stream, group)
	attempts_next := if rec_seq == seq { rec_att + 1 } else { i64(1) }
	if attempts_next <= max {
		fab_persist_delivery(j, stream, group, seq, attempts_next)
		return true, bus_null(), true
	}
	// exhausted: dead-letter the head instead of delivering it.
	dl := fab_dead_letter(stream, group, seq, rec_att, entry)
	attribution := fab_dead_letter_attribution(group, dlq)
	r := store.journal_stdlib_builtin('journal-append', [journal_elem, dl, attribution]) or {
		return false, mk_err(fab_err_policy, 'E_FABRIC_POLICY: journal-append unavailable for dead-letter'), false
	}
	if is_err_value(r) && !fab_append_held(r) {
		return false, r, false // the journal's own refusal, verbatim
	}
	fab_persist_committed(j, stream, group, seq)
	fab_persist_delivery(j, stream, group, 0, 0) // clear the record
	return false, bus_null(), true
}

// ── open / close ──────────────────────────────────────────────────────────

// fabric_open is the DUAL-FORM constructor (spec §15: embedded or remote):
// a `[journal]` element composes an embedded fabric over it (spec §6: a
// durable fabric stream IS a journal stream); an `xsp://` / `xsps://` URL
// string dials a fabric-serve daemon and attaches via XSP-AUTH
// (stdlib_fabric_remote.v, #531 P3 — net-capability-gated at the dial).
pub fn fabric_open(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: open expects ($journal) or ("xsp://host:port", opts)')
	}
	if url := bus_plain_string(args[0]) {
		if !fab_remote_url_is_remote(url) {
			return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: a string open target must be an xsp:// or xsps:// daemon URL (got "${url}")')
		}
		opts := if args.len > 1 { args[1] } else { cx.mk_empty_map() }
		return fabric_open_remote(url, opts)
	}
	_, jerr, jok := store.jrn_get_open(args[0])
	if !jok {
		return jerr
	}
	mut reg := fabric_reg()
	reg.next_id++
	mut f := &FabricState{
		handle:       reg.next_id
		open:         true
		journal_elem: args[0]
		subs:         map[int]&FabricSub{}
		channels:     map[string]cx.Node{}
		responders:   map[string]cx.Node{}
	}
	reg.fabrics[f.handle] = f
	return fab_elem(f)
}

// fabric_close closes the fabric: cancels subscriptions, drops transient
// channels. Idempotent null; the underlying journal is NOT closed (fabric
// composed over it; it never owned it).
fn fabric_close(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: close expects a [fabric]')
	}
	id := fab_handle_of(args[0], 'fabric') or {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: not a [fabric] handle')
	}
	mut f := fabric_lookup(id) or { return bus_null() }
	if !f.open {
		return bus_null()
	}
	f.open = false
	for _, mut s in f.subs {
		s.active = false
	}
	f.channels = map[string]cx.Node{}
	// the slots stay (a caller may hold one, fab_latest_slot), emptied
	for _, mut l in f.latest {
		l.live = false
		l.frame = []u8{}
	}
	f.responders = map[string]cx.Node{}
	return bus_null()
}

// ── durable plane: publish ────────────────────────────────────────────────

// fabric_publish appends an event to a named durable stream — a delegation
// to journal-append with the stream injected into the attribution (the
// per-stream commit lock IS the sequencing, spec §10). Returns
// `[receipt seq=N stream=…]`. Attribution rules (actor/authority required)
// are journal's own and surface verbatim.
fn fabric_publish(args []cx.Node) cx.Node {
	if args.len < 4 {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: publish expects ($fabric, $stream, $event, $attribution)')
	}
	f, ferr, fok := fab_get_open(args[0])
	if !fok {
		return ferr
	}
	stream := fab_arg_string(args[1]) or {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: stream must be a non-empty string')
	}
	event := args[2]
	// a declared stream admits the current or a recorded schema address only (§9.3)
	if e := fab_publish_schema_check(f, stream, event) {
		return e
	}
	if !event.is_element() {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: event must be an element')
	}
	// attribution: the caller's map + the stream entry (fabric owns stream
	// routing; a caller-supplied `stream` key is overridden, never trusted to
	// diverge from the addressed stream).
	entries := bus_map_entries(args[3]) or {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: attribution must be a map')
	}
	mut new_entries := []cx.MapEntry{}
	for e in entries {
		if e.key_image_is('stream') {
			continue
		}
		new_entries << e
	}
	new_entries << cx.mk_entry('stream', bus_str(stream))
	attribution := cx.mk_map(new_entries)
	r := store.journal_stdlib_builtin('journal-append', [f.journal_elem, event, attribution]) or {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: journal-append unavailable')
	}
	if r.is_element() {
		if r.element().name == 'err' {
			return r
		}
		if r.element().name == 'entry' {
			mut seq := i64(0)
			mut hash := ''
			for a in r.element().attrs {
				if a.name == 'seq' {
					seq = cx.scalar_value_str_public(a.value).i64()
				}
				if a.name == 'hash' {
					hash = cx.scalar_value_str_public(a.value)
				}
			}
			// §8.2a (#1310, RULED: 1310-a) — the entry's CONTENT ADDRESS rides
			// the receipt beside its seq. The correction taxonomy
			// (core/bitemporal.md L117) keys on that address, so a projection
			// over a fold downstream of this append can only apply a
			// [supersedes hash=…] to a record whose address it was handed.
			// One hash, computed by the module that chains it: the journal
			// returns it on the hydrated entry and the fabric passes it on —
			// nothing here recomputes or re-derives an address.
			mut attrs := [
				bus_attr_int('seq', seq),
				bus_attr('stream', stream),
			]
			if hash != '' {
				attrs << bus_attr('hash', hash)
			}
			return cx.mk_element(cx.Element{
				name:  'receipt'
				attrs: attrs
			})
		}
	}
	return r
}

// ── durable plane: subscribe / observe ────────────────────────────────────

// fab_subscribe_common builds a subscription. `observe` marks the read-only
// form (§11: the wire-tap grant shape — receive allowed, ack refused).
// fab_sub_guarantee_advert is the guarantee set a fabric SUBSCRIPTION
// advertises (stream 7 L123): the durable plane reads a journal stream —
// committed prefix, position pins (from=), forward-only cursor, gapless
// under the retention guard. `:at-least-once` is the GROUP plane's
// delivery class only (redelivery-until-ack, §9.1/§19.3); an observe or
// ungrouped subscription is a cursor replay with no redelivery contract
// and refuses it loudly (the plane discriminator).
fn fab_sub_guarantee_advert(group string) []string {
	mut adv := ['prefix-consistent', 'at-seq-pinned', 'monotonic-reads', 'gapless']
	if group != '' {
		adv << 'at-least-once'
	}
	return adv
}

fn fab_subscribe_common(args []cx.Node, observe bool) cx.Node {
	if args.len < 3 {
		verb := if observe { 'observe' } else { 'subscribe' }
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: ${verb} expects ($fabric, $stream, $pattern)')
	}
	mut f, ferr, fok := fab_get_open(args[0])
	if !fok {
		return ferr
	}
	stream := fab_arg_string(args[1]) or {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: stream must be a non-empty string')
	}
	pat, perr, pok := bus_compile_pattern(args[2])
	if !pok {
		return perr
	}
	mut group := ''
	mut from := i64(0)
	mut has_from := false
	mut decl_max := i64(0)
	mut decl_dlq := ''
	mut upcast := cx.mk_null()
	mut has_upcast := false
	if args.len > 3 {
		opts := args[3]
		if _ := bus_map_entries(opts) {
			if v := bus_map_value(opts, 'upcast') {
				upcast = v
				has_upcast = true
			}
			if v := bus_map_value(opts, 'group') {
				if s := fab_arg_string(v) {
					group = s
				}
			}
			if v := bus_map_value(opts, 'from') {
				if iv := fab_arg_int(v) {
					from = iv
					has_from = true
				}
			}
			pmax, pdlq, perr2, pok2 := fab_policy_from_opts(opts)
			if !pok2 {
				return perr2
			}
			decl_max = pmax
			decl_dlq = pdlq
		}
	}
	if observe && group != '' {
		return mk_err(fab_err_group, 'E_FABRIC_GROUP: an observe subscription takes no group (observe is read-only; no offsets)')
	}
	if decl_max > 0 && group == '' {
		return mk_err(fab_err_policy, 'E_FABRIC_POLICY: a redelivery policy is group state (§9.1) — it needs a group subscription')
	}
	j, jerr, jok := fab_journal_of(f)
	if !jok {
		return jerr
	}
	mut committed := i64(0)
	mut eff_max := i64(0)
	mut eff_dlq := ''
	if group != '' {
		committed = fab_load_committed(j, stream, group)
		rmax, rdlq, rerr, rok := fab_policy_resolve(j, stream, group, decl_max, decl_dlq)
		if !rok {
			return rerr
		}
		eff_max = rmax
		eff_dlq = rdlq
	}
	// cursor: explicit from wins; else a grouped subscription resumes from
	// its committed offset + 1 (the §19.3 redelivery contract); else the
	// stream head is NOT skipped — an ungrouped/observe subscription reads
	// from the beginning (seq 1), replay being the durable plane's point.
	cursor := if has_from {
		from
	} else if group != '' {
		committed + 1
	} else {
		i64(1)
	}
	// Stream 7 (L122/L123): the per-subscription consistency floor —
	// validated ONCE here against the plane's advertised set (group subs
	// advertise :at-least-once; observe/ungrouped refuse it — the plane
	// discriminator). Declared :gapless makes an explicit from= below the
	// stream's retained floor refuse (CXER4991) instead of the silent
	// clamp-to-seam replay (F2's fabric half; the XSP observe-resume
	// server checks ride this same floor).
	surface := if observe { 'fabric:observe' } else { 'fabric:subscribe' }
	optsn := if args.len > 3 { args[3] } else { cx.mk_element(cx.Element{ name: 'map' }) }
	cdecl, cerr, cok := cst_read_declared(optsn, surface)
	if !cok {
		return cerr
	}
	if cdecl.len > 0 {
		if e := cst_check_floor(cdecl, surface, fab_sub_guarantee_advert(group)) {
			return e
		}
		if 'gapless' in cdecl && has_from {
			base := i64(store.jrn_stream_base(j, stream))
			if base > 0 && from <= base {
				return cst_pin_refusal(surface, 'gapless', int(from), int(base),
					'subscribe from above the retained floor, or fold-from over the covering snapshot')
			}
		}
	}
	f.next_sub++
	sub := &FabricSub{
		id:             f.next_sub
		stream:         stream
		pattern:        pat
		group:          group
		observe:        observe
		active:         true
		cursor:         cursor
		committed:      committed
		max_deliveries: eff_max
		dlq:            eff_dlq
		declared_consistency: cdecl
		upcast:         upcast
		has_upcast:     has_upcast
	}
	f.subs[sub.id] = sub
	return fab_sub_elem(f, sub)
}

fn fabric_subscribe(args []cx.Node, mut env MatchEnv) cx.Node {
	return fab_stamp_sub(fab_subscribe_common(args, false), mut env)
}

fn fabric_observe(args []cx.Node, mut env MatchEnv) cx.Node {
	return fab_stamp_sub(fab_subscribe_common(args, true), mut env)
}

// fab_stamp_sub makes a [fabric-sub] closeable on either tier: the close
// releases exactly that subscription, idempotently — an embedded one is
// cancelled (active=false), a remote one is released on the daemon by the
// `unsubscribe` verb (fabric_release_sub; RULED: UNSUB-1).
fn fab_stamp_sub(el cx.Node, mut env MatchEnv) cx.Node {
	if el.is_element() {
		if el.element().name == 'fabric-sub' {
			fid := el.element().attr('handle').int()
			sid := el.element().attr('id').int()
			return bus_stamp_closeable(el, 'fabric-unsubscribe', fn [fid, sid] () ! {
				fabric_release_sub_ids(fid, sid)!
			}, mut env)
		}
	}
	return el
}

// fabric_release_sub releases one [fabric-sub] on either tier — the close
// fab_stamp_sub stamps, and the release a composing runtime owes for a
// subscription it opened on a handle it does not own (xap.md §4.7, RULED:
// UNSUB-1). Embedded: the subscription is cancelled (active=false). Remote:
// `unsubscribe` crosses the wire (fabric.md §13.1) and the daemon hands a
// group stream it held to a live sibling; a refusal or a lapsed reply is the
// close's error, never swallowed. Not a [fabric-sub], or a handle already
// gone: nothing to release.
pub fn fabric_release_sub(sub cx.Node) ! {
	if !sub.is_element() || sub.element().name != 'fabric-sub' {
		return
	}
	fid := sub.element().attr('handle').int()
	sid := fab_sub_id_of(sub) or { return }
	fabric_release_sub_ids(fid, sid)!
}

fn fabric_release_sub_ids(fid int, sid int) ! {
	if mut fr := fab_remote_lookup(fid) {
		r := fab_remote_unsubscribe(mut fr, sid)
		if is_err_value(r) {
			return error(fab_remote_err_text(r))
		}
		return
	}
	f := fabric_lookup(fid) or { return }
	mut s := f.subs[sid] or { return }
	s.active = false
}

// ── durable plane: receive (env-aware — predicate patterns) ───────────────

// ── the fabric-sub consumption arms (Ring2SubOps; #762 V2) ────────────────
//
// [?receive]/[?select] accept a [fabric-sub] directly (delivery §4;
// RULED: U1.2a/U1.5a): the receive is fabric_receive's cursor-advancing
// scan — unbatched answers ONE event entry (or fabric's own empty-answer
// posture, the empty node-set, on a quiet tail); the batch form collects
// up to max within deadline. Readiness is head-past-cursor on the sub's
// stream (a pattern-filtered sub may fire ready on non-matching traffic
// and receive the honest empty answer — the filter is applied at consume,
// fabric §19.1; recorded latitude).

pub fn fab_sub_contract_receive(sub cx.Node, max int, deadline_ms i64, mut env MatchEnv) cx.Node {
	// ONE receive = ONE scan turn — the retired module verb's exact
	// semantics (fabric.md §19.1: "identical semantics", the U1.12a
	// cutover): the embedded scan returns what is committed now (never
	// blocks); the remote wire blocks server-side up to deadline. No
	// local re-poll — a windowed observe must push exactly its window.
	want := if max > 0 { max } else { 1 }
	mut mitems := [
		cx.mk_entry('max', bus_int(i64(want))),
	]
	if deadline_ms >= 0 {
		mitems << cx.mk_entry('deadline', bus_int(deadline_ms))
	}
	mopts := cx.mk_map(mitems)
	mut r := bus_null()
	if rr := fabric_remote_builtin('fabric-receive', [sub, mopts]) {
		// the pattern was applied server-side — the same routing the
		// retired module verb used.
		r = rr
		// §9.3: a remote subscription's upcast chain applies here, at receive
		if !is_err_value(r) && r.is_element() && r.element().items.len > 0 {
			if mut fr := fab_remote_lookup(sub.element().attr('handle').int()) {
				sid := fab_sub_id_of(sub) or { 0 }
				ups, uerr, uok := fab_remote_upcast(mut fr, sid, r.element().items, mut env)
				if !uok {
					return uerr
				}
				r = cx.mk_element(cx.Element{
					name:  r.element().name
					attrs: r.element().attrs
					items: ups
				})
			}
		}
	} else {
		r = fabric_receive([sub, mopts], mut env) or { bus_null() }
	}
	if is_err_value(r) {
		return r
	}
	mut out := []cx.Node{}
	if r.is_element() {
		// the items held in a local array (cx-platform-fabric#10): `out << it`
		// can collect, and `r` may be held only as a byte-shifted Node copy.
		window := r.element().items
		for it in window {
			out << it
		}
	}
	if max > 0 {
		return cx.mk_element(cx.Element{
			name:  code.seq_marker_name
			items: out
		})
	}
	if out.len >= 1 {
		return out[0]
	}
	return cx.mk_element(cx.Element{
		name: code.seq_marker_name
	})
}

fn fab_sub_contract_ready(sub cx.Node, mut env MatchEnv) bool {
	_ = env
	f, s, _, ok := fab_get_sub(sub)
	if !ok {
		return true // the fault surfaces loud on the receive
	}
	mut head := i64(0)
	if hn := store.journal_stdlib_builtin('journal-head', [f.journal_elem,
		bus_str(s.stream)]) {
		if hn.is_element() {
			if hn.element().name == 'entry' {
				head = hn.element().attr('seq').i64()
			}
		}
	}
	// s.cursor is the NEXT seq the subscription scans (fabric §19.3) — an
	// unscanned committed entry exists when head reaches it.
	return head >= i64(s.cursor)
}

// fabric_receive is the batched pull primitive (spec §19.1): scans the
// journal from the subscription's cursor, filters by the registered pattern
// (applied to the EVENT payload), returns up to opts.max entries, and
// advances the cursor past every SCANNED entry (matched or not — a
// non-matching entry is consumed for this subscription). Embedded receive
// never blocks: it returns what is committed now (the empty node-set when
// nothing) — blocking semantics arrive with the served tier's push (P1).
fn fabric_receive(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 1 {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: receive expects ($sub)')
	}
	f, mut s, serr, sok := fab_get_sub(args[0])
	if !sok {
		return serr
	}
	mut max := i64(-1)
	if args.len > 1 {
		opts := args[1]
		if _ := bus_map_entries(opts) {
			if v := bus_map_value(opts, 'max') {
				if iv := fab_arg_int(v) {
					if iv < 1 {
						return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: max must be a positive int')
					}
					max = iv
				}
			}
		}
	}
	// cx-platform-fabric#8: a batch reads what it can return. With max, the
	// tail is read a window at a time, [cursor, cursor + still wanted), up to
	// the stream's head — never journal-since's whole tail, which made
	// draining a stream in batches quadratic in its length. An empty window
	// (entries below the retention floor) doubles the next one.
	mut stream_head := i64(-1)
	if max >= 0 {
		stream_head = 0
		if hn := store.journal_stdlib_builtin('journal-head', [f.journal_elem, bus_str(s.stream)]) {
			if hn.is_element() && hn.element().name == 'entry' {
				stream_head = hn.element().attr('seq').i64()
			}
		}
	}
	mut out := []cx.Node{}
	mut lo := s.cursor
	mut span := max
	windows: for {
		if max >= 0 && (i64(out.len) >= max || lo > stream_head) {
			break
		}
		r := if max >= 0 {
			store.journal_stdlib_builtin('journal-slice', [f.journal_elem, bus_int(lo),
				bus_int(lo + span - 1), bus_str(s.stream)]) or {
				return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: journal-slice unavailable')
			}
		} else {
			store.journal_stdlib_builtin('journal-since', [f.journal_elem, bus_int(s.cursor),
				bus_str(s.stream)]) or {
				return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: journal-since unavailable')
			}
		}
		mut read := 0
		if r.is_element() {
			if r.element().name == 'err' {
				return r
			}
			// the texts the window's entries are stored as, for their bytes=
			fj, _, fok := fab_journal_of(f)
			frames, flo := if fok { fab_frames_of(fj, s.stream, r.element().items) } else { []store.JrnRunFrame{}, i64(0) }
			// journal-slice and journal-since return the seq-marker sequence
			// of [entry] elements, or the empty node-set. The window's entries
			// are held in `window` (cx-platform-fabric#10): the loop below runs
			// the dead-letter append, which can collect, and the window's
			// element is referenced only from this frame. The compiler kept
			// `r` as a byte-shifted copy of the Node (its pointer at an
			// unaligned stack offset), which the stack scan does not read;
			// `for it in r.element().items` re-read the freed element's items
			// after the append, saw a reused empty element and stopped before
			// the next entry. The array's data pointer is a pointer-typed
			// field, held aligned.
			window := r.element().items
			read = window.len
			for it in window {
				if max >= 0 && i64(out.len) >= max {
					break windows
				}
				if it.is_element() {
					if it.element().name == 'entry' {
						mut seq := i64(0)
						for a in it.element().attrs {
							if a.name == 'seq' {
								seq = cx.scalar_value_str_public(a.value).i64()
							}
						}
						// the pattern applies to the published EVENT payload.
						mut event := bus_null()
						mut has_event := false
						for ch in it.element().items {
							if ch.is_element() {
								if ch.element().name == 'event' && ch.element().items.len > 0 {
									event = ch.element().items[0]
									has_event = true
								}
							}
						}
						// every scanned entry is consumed for this subscription.
						s.cursor = seq + 1
						if has_event && bus_pattern_matches(s.pattern, event, mut env) {
							// every received entry carries its event's byte count (§9)
							sent := fab_entry_with_bytes(it.element(), fab_entry_bytes(it.element(),
								seq, event, frames, flo, if fok { fj.store_id } else { -1 }))
							// §9.1 head-of-tail accounting: the first matching entry
							// above the committed offset in this subscription's
							// lifetime is the resume head — gate it when a policy is
							// active (deliver + record, or dead-letter + auto-commit).
							if s.max_deliveries > 0 && !s.counted && seq > s.committed {
								j, jerr, jok := fab_journal_of(f)
								if !jok {
									return jerr
								}
								deliver, gerr, gok := fab_policy_gate(j, f.journal_elem,
									s.stream, s.group, seq, it.element(), s.max_deliveries, s.dlq)
								if !gok {
									return gerr
								}
								if !deliver {
									s.committed = seq // dead-lettered + committed through
									continue
								}
								s.counted = true
								s.charged = seq
								// the delivered head carries the attempt the policy
								// just counted (§9.1, cx-private#1684): a consumer
								// sees a redelivery as attempts= above 1.
								_, att := fab_load_delivery(j, s.stream, s.group)
								head := fab_entry_with_attempts(*sent.element(), att)
								if s.has_upcast {
									u := fab_upcast_entry(head, s.upcast, mut env)
									if is_err_value(u) {
										s.cursor = seq
										if out.len > 0 {
											break windows
										}
										return u
									}
									fab_sub_handed(mut s, seq)
									out << u
									continue
								}
								fab_sub_handed(mut s, seq)
								out << head
								continue
							}
							// §9.3: the chain applies before delivery; an entry it refuses
							// stays the head of the uncommitted tail (the cursor rewinds to it)
							if s.has_upcast {
								u := fab_upcast_entry(sent, s.upcast, mut env)
								if is_err_value(u) {
									s.cursor = seq
									if out.len > 0 {
										break windows
									}
									return u
								}
								fab_sub_handed(mut s, seq)
								out << u
								continue
							}
							fab_sub_handed(mut s, seq)
							out << sent
						}
					}
				}
			}
		}
		if max < 0 {
			break
		}
		lo += span
		span = if read == 0 { span * 2 } else { max - i64(out.len) }
	}
	if out.len == 0 {
		return bus_empty()
	}
	return bus_seq(out)
}

// ── durable plane: ack (cumulative offset commit) ─────────────────────────

// fabric_ack commits the group offset THROUGH seq (cumulative, spec §19.5)
// and persists it as store data (§9). Idempotent for seq at-or-below the
// committed offset. Observe subscriptions refuse (CXER4922); ungrouped
// subscriptions have no offset to commit (CXER4923).
fn fabric_ack(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: ack expects ($sub, $seq)')
	}
	f, mut s, serr, sok := fab_get_sub(args[0])
	if !sok {
		return serr
	}
	if s.observe {
		return mk_err(fab_err_observe_only, 'E_FABRIC_OBSERVE_ONLY: ack on an observe subscription (observe is read-only)')
	}
	if s.group == '' {
		return mk_err(fab_err_group, 'E_FABRIC_GROUP: ack needs a group subscription (no group, no committable offset)')
	}
	seq := fab_arg_int(args[1]) or {
		return mk_err(fab_err_offset, 'E_FABRIC_OFFSET: ack seq must be an int')
	}
	if seq < 0 {
		return mk_err(fab_err_offset, 'E_FABRIC_OFFSET: ack seq must be >= 0')
	}
	if seq <= s.committed {
		return bus_null() // cumulative: at-or-below committed is a no-op
	}
	j, jerr, jok := fab_journal_of(f)
	if !jok {
		return jerr
	}
	s.committed = seq
	fab_persist_committed(j, s.stream, s.group, seq)
	// §9.1 (cx-platform-fabric#19): the charge re-arms past the new offset —
	// an entry already handed above it is charged now, else the next one
	// handed is (the gate on the receive path).
	if s.max_deliveries > 0 {
		s.handed = s.handed.filter(it > seq)
		s.counted = false
		if s.handed.len > 0 {
			if s.handed[0] != s.charged {
				fab_charge_delivery(j, s.stream, s.group, s.handed[0])
				s.charged = s.handed[0]
			}
			s.counted = true
		}
	}
	return bus_null()
}

// ── transient plane: emit / read (latest-wins channels) ───────────────────

// fabric_emit publishes a value on a transient channel — latest-wins
// single-slot semantics (spec §6/§12: no history, no replay, no ack; the
// generalized xap Tier-2 coord pattern). Key convention:
// `<tenant>/<scope>/<name>` (§19.4).
pub fn fabric_emit(args []cx.Node) cx.Node {
	if args.len < 3 {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: emit expects ($fabric, $channel, $value)')
	}
	mut f, ferr, fok := fab_get_open(args[0])
	if !fok {
		return ferr
	}
	channel := fab_arg_string(args[1]) or {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: channel must be a non-empty string')
	}
	fab_latest_set(mut f, channel, args[2])
	return bus_null()
}

// fabric_emit_latest — fabric_emit for a caller that holds the fabric's
// element, the channel (a non-empty string) and the value themselves: the
// channel's latest value replaced, null answered; an err for a handle that
// is not an open fabric's. No argument array, no node made of the channel
// (cx-platform-fabric#11: the served tier's emit turn, under its sequencer
// lock).
pub fn fabric_emit_latest(fab cx.Node, channel string, value cx.Node) cx.Node {
	mut f, ferr, fok := fab_get_open(fab)
	if !fok {
		return ferr
	}
	fab_latest_set(mut f, channel, value)
	return bus_null()
}

// FabLatest — a channel's latest value as its canonical text: the `len`
// octets at `at` of `frame` (an event frame the served tier keeps anyway,
// shared, never written). cx-platform-fabric#11: an emit that nobody reads
// back made a node tree of its value — a string of the payload's length, two
// arrays, an element — only to replace the one before it in `channels`; with
// ten publishers at 1 KB that was half of what the daemon allocated, and the
// heap's high-water in the row. `live`: the text is the channel's latest
// value (a node written after it clears it).
@[heap]
pub struct FabLatest {
pub mut:
	live  bool
	frame []u8
	at    int
	len   int
}

// fab_latest_slot — the channel's text slot, made at its first ask; a
// caller that emits again and again keeps it and writes it (frame, at, len,
// live = true) with no look in a map
pub fn fab_latest_slot(mut f FabricState, channel string) &FabLatest {
	if l := f.latest[channel] {
		return l
	}
	l := &FabLatest{}
	f.latest[channel] = l
	return l
}

// fab_latest_set — the channel's latest value is the node `value`
fn fab_latest_set(mut f FabricState, channel string, value cx.Node) {
	f.channels[channel] = value
	if f.latest.len > 0 {
		if mut l := f.latest[channel] {
			l.live = false
			l.frame = []u8{}
		}
	}
}

// fab_latest_has — the channel has been published
fn fab_latest_has(f &FabricState, channel string) bool {
	if channel in f.channels {
		return true
	}
	if l := f.latest[channel] {
		return l.live
	}
	return false
}

// fab_value_of_text — the node of a value's canonical text (the octets
// `len` at `at` of `frame`): what the reader makes of it
pub fn fab_value_of_text(frame []u8, at int, len int) ?cx.Node {
	if at < 0 || len <= 0 || at + len > frame.len {
		return none
	}
	text := unsafe { tos(&u8(frame.data) + at, len) }.clone()
	doc := cx.parse(text) or { return none }
	if doc.elements.len != 1 {
		return none
	}
	return doc.elements[0]
}

// fab_latest_get — the channel's latest value (none: never published); a
// value kept as text is made a node here, once, and kept as that node
fn fab_latest_get(mut f FabricState, channel string) ?cx.Node {
	if f.latest.len > 0 {
		if mut l := f.latest[channel] {
			if l.live {
				l.live = false
				frame := l.frame
				l.frame = []u8{}
				if v := fab_value_of_text(frame, l.at, l.len) {
					f.latest_reads++
					f.channels[channel] = v
				}
			}
		}
	}
	if v := f.channels[channel] {
		return v
	}
	return none
}

// fabric_open_state — the open fabric a [fabric] element names (none: no
// handle, an unknown one, a closed fabric): what fabric_emit works on, for a
// caller that emits into it again and again (cx-platform-fabric#11). It asks
// `open` again before each use — a fabric closes, and its state stays.
pub fn fabric_open_state(fab cx.Node) ?&FabricState {
	f, _, fok := fab_get_open(fab)
	if !fok {
		return none
	}
	return f
}

// fabric_read returns a transient channel's latest value, or the empty
// node-set when the channel has never been published (absence, never null).
pub fn fabric_read(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: read expects ($fabric, $channel)')
	}
	mut f, ferr, fok := fab_get_open(args[0])
	if !fok {
		return ferr
	}
	channel := fab_arg_string(args[1]) or {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: channel must be a non-empty string')
	}
	return fab_latest_get(mut f, channel) or { bus_empty() }
}

// ── §12.1 request-reply (the transient-plane call convention) ─────────────
//
// respond registers an arity-1 callable answering a channel; request is a
// blocking call. The EMBEDDED tier applies the callable synchronously at the
// request site — the degenerate but fully working form (spec §13), exactly
// as bus applies handlers — so `serve` (the remote responder's pump) returns
// 0 by construction: nothing is ever pending in-proc. RPC is not truth:
// nothing here touches the journal.

// fabric_respond registers the responder — sticky-exclusive per channel: a
// second respond while the holder lives refuses (CXER4933); the embedded
// holder lives until fabric close.
fn fabric_respond(args []cx.Node) cx.Node {
	if args.len < 3 {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: respond expects ($fabric, $channel, $fn)')
	}
	mut f, ferr, fok := fab_get_open(args[0])
	if !fok {
		return ferr
	}
	channel := fab_arg_string(args[1]) or {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: channel must be a non-empty string')
	}
	if !is_fn_value(args[2]) {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: responder must be a callable (an arity-1 fn over the request value)')
	}
	if channel in f.responders {
		return mk_err(fab_err_responder, 'E_FABRIC_RESPONDER: channel "${channel}" already has a live responder (sticky-exclusive, §12.1)')
	}
	f.responders[channel] = args[2]
	f.next_resp++
	return cx.mk_element(cx.Element{
		name:  'fabric-responder'
		attrs: [
			bus_attr_int('handle', f.handle),
			bus_attr_int('id', f.next_resp),
			bus_attr('channel', channel),
		]
	})
}

// fabric_request is the blocking call (env-aware: it applies the responder
// callable). The reply is the callable's return value; a raised or returned
// err travels to the requester verbatim (the failure channel).
fn fabric_request(args []cx.Node, mut env MatchEnv) cx.Node {
	if args.len < 3 {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: request expects ($fabric, $channel, $value)')
	}
	f, ferr, fok := fab_get_open(args[0])
	if !fok {
		return ferr
	}
	channel := fab_arg_string(args[1]) or {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: channel must be a non-empty string')
	}
	if args.len > 3 {
		opts := args[3]
		if _ := bus_map_entries(opts) {
			if v := bus_map_value(opts, 'deadline') {
				iv := fab_arg_int(v) or {
					return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: deadline must be ≥ 0 (ms)')
				}
				if iv < 0 {
					return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: deadline must be ≥ 0 (ms)')
				}
				// the embedded call is synchronous — the deadline is validated
				// for surface parity and applies on the remote tier.
			}
		}
	}
	fv := f.responders[channel] or {
		return mk_err(fab_err_no_responder, 'E_FABRIC_NO_RESPONDER: no live responder on channel "${channel}"')
	}
	return apply_fn_value(fv, [args[2]], mut env) or { bus_err_value_of(err) }
}

// fab_get_responder resolves a `[fabric-responder]` argument on the embedded
// tier.
fn fab_get_responder(arg cx.Node) (&FabricState, string, cx.Node, bool) {
	fid := fab_handle_of(arg, 'fabric-responder') or {
		return unsafe { nil }, '', mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: not a [fabric-responder] handle'), false
	}
	mut channel := ''
	if arg.is_element() {
		for a in arg.element().attrs {
			if a.name == 'channel' {
				channel = cx.scalar_value_str_public(a.value)
			}
		}
	}
	f := fabric_lookup(fid) or {
		return unsafe { nil }, '', mk_err(fab_err_handle, 'E_FABRIC_HANDLE: unknown fabric handle ${fid}'), false
	}
	if !f.open {
		return unsafe { nil }, '', mk_err(fab_err_handle, 'E_FABRIC_HANDLE: operation on a closed fabric'), false
	}
	if channel == '' || channel !in f.responders {
		return unsafe { nil }, '', mk_err(fab_err_handle, 'E_FABRIC_HANDLE: no registered responder for channel "${channel}"'), false
	}
	return f, channel, bus_null(), true
}

// fabric_serve_requests pumps a responder — the remote tier drains pushed
// request frames here; embedded requests were answered at the call site, so
// the embedded pump reports 0 served by construction.
fn fabric_serve_requests(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: serve expects ($responder)')
	}
	_, _, rerr, rok := fab_get_responder(args[0])
	if !rok {
		return rerr
	}
	return bus_int(0)
}

// ── dispatch ──────────────────────────────────────────────────────────────

// fabric_stdlib_builtin — the env-free chain entry (stdlib_dispatch.v).
// Remote handles route to the wire tier first (one client surface, two
// tiers); embedded handles fall through to the in-proc implementations.
// fab_batch_publish appends N events to one stream through ONE handle —
// PIPELINED over the served tier (send all frames, then collect receipts:
// ~one wire round-trip per batch, #593), a plain loop over the embedded
// tier (no RTT to save). Internal engine helper (the xap §3.1.1 batch
// commit lane), not a dispatched verb. One receipt-or-err per event, in
// order; per-event fail-closed.
pub fn fab_batch_publish(fab cx.Node, stream string, events []cx.Node, atts []cx.Node) []cx.Node {
	if id := fab_remote_arg_id([fab]) {
		if mut fr := fab_remote_lookup(id) {
			return fab_remote_publish_pipeline(mut fr, stream, events, atts)
		}
	}
	// Embedded tier: no RTT to save, but the DURABILITY amortizes (#614) —
	// the whole batch appends inside one store flush scope. Receipts return
	// only after the release lands; a failed release voids every receipt
	// (nothing durable → nothing folds).
	f, _, fok := fab_get_open(fab)
	mut jnode := cx.mk_element(cx.Element{})
	mut has_j := false
	if fok {
		jnode = f.journal_elem
		has_j = true
		store.jrn_flush_hold(jnode)
	}
	mut out := []cx.Node{cap: events.len}
	for i, ev in events {
		r := fabric_publish([fab, bus_str(stream), ev, atts[i]])
		out << r
	}
	if has_j {
		store.jrn_flush_release(jnode) or {
			ferr := mk_err(fab_err_arg_invalid,
				'E_FABRIC: batch flush failed — nothing durable: ${err.msg()}')
			for i in 0 .. out.len {
				out[i] = ferr
			}
		}
	}
	return out
}

pub fn fabric_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if r := fabric_remote_builtin(name, args) {
		return r
	}
	match name {
		'fabric-open' {
			return fabric_open(args)
		}
		'fabric-close' {
			return fabric_close(args)
		}
		'fabric-publish' {
			return fabric_publish(args)
		}
		'fabric-declare' {
			return fabric_declare(args)
		}
		'fabric-declared' {
			return fabric_declared(args)
		}
		// 'fabric-subscribe' / 'fabric-observe' live on the env-aware chain
		// (#762 V4): the returned subscription is closeable (SAP §5.1),
		// and the close stamp needs the program's closeable registry.
		'fabric-ack' {
			return fabric_ack(args)
		}
		'fabric-emit' {
			return fabric_emit(args)
		}
		'fabric-read' {
			return fabric_read(args)
		}
		'fabric-respond' {
			return fabric_respond(args)
		}
		else {
			return none
		}
	}
}

// fabric_stdlib_builtin_env — receive applies predicate patterns (a CX
// callable), so it needs the evaluator env; tried in the env-aware chain
// beside bus/journal.
pub fn fabric_stdlib_builtin_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	match name {
		'fabric-subscribe' {
			// a remote [fabric-sub] is closeable too: its close sends
			// `unsubscribe` (fabric.md §13.1, RULED: UNSUB-1).
			if r := fabric_remote_builtin(name, args) {
				return fab_stamp_sub(r, mut env)
			}
			return fabric_subscribe(args, mut env)
		}
		'fabric-observe' {
			// a remote [fabric-sub] is closeable too: its close sends
			// `unsubscribe` (fabric.md §13.1, RULED: UNSUB-1).
			if r := fabric_remote_builtin(name, args) {
				return fab_stamp_sub(r, mut env)
			}
			return fabric_observe(args, mut env)
		}
		// 'fabric-receive' is RETIRED (RULED: U1.12a — the cutover to the
		// core [?receive from= max= deadline=] spelling; fabric.md §15/§19.1).
		// The fabric_receive scan lives on as the [fabric-sub] contract
		// arm's engine (fab_sub_contract_receive).
		'fabric-request' {
			// the remote request is a wire turn (the responder applies its
			// callable in ITS process); the embedded request applies the
			// registered callable here — env-aware either way for one chain.
			if r := fabric_remote_builtin_env(name, args, mut env) {
				return r
			}
			return fabric_request(args, mut env)
		}
		'fabric-serve' {
			// the remote serve pump applies the client-held callable to each
			// buffered request frame (env-aware); embedded serve is the
			// degenerate 0 (requests were answered at the call site).
			if r := fabric_remote_builtin_env(name, args, mut env) {
				return r
			}
			return fabric_serve_requests(args)
		}
		else {
			return none
		}
	}
}

// The cx-fabric module surface (stdlib/fabric.cx) is embedded as
// stdlib_src_fabric in Ring-1 stdlib_bundle.v with the other bundle
// sources (relocated at I3 seam H) and registered as its OWN package
// there (the cx-xap shape).
