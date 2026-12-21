@[has_globals]
module xap

import store

import fabric {
	// cx-platform-fabric, vcx/fabric/ (module fabric) since fabric's split (RULED: RS-24)
	fab_batch_publish,
	fabric_release_sub,
	fab_handle_of,
	fab_sub_contract_receive,
	fabric_emit,
	fabric_lookup,
	fabric_open,
	fabric_read,
	fabric_stdlib_builtin,
	fabric_stdlib_builtin_env,
}
import code {
	AuthzDelegation,
	AuthzStore,
	Closure,
	MatchEnv,
	apply_fn_value,
	authz_decide,
	authz_grants_mark_revoked,
	authz_grants_rlock,
	authz_grants_runlock,
	authz_pep_permits,
	bus_atom,
	bus_attr_int,
	bus_map_entries,
	bus_stamp_closeable,
	bus_str,
	check_expression_modules,
	check_expression_purity,
	cx_mod_select,
	el_attr_str,
	err_diagnostic,
	err_to_node,
	eval_pure_predicate,
	fire_raise_observe,
	invoke_closure,
	is_err_value,
	is_fn_value,
	is_sequence_wrapper,
	iterate,
	map_get_node,
	match_data_pattern,
	mk_attr,
	mk_elem,
	mk_err,
	planar_bind_literal_sources,
	planar_comprehension_shape_src,
	render_canonical,
	resolve_closure,
	unwrap_single_item,
	seq_element_leaves,
}

// stdlib_xap.v — native primitives backing the `cx-xap` orchestrator subsystem
// (spec/03-approved/xap/xap.md). cx-xap is its OWN bundled package (not cx-stdlib): the
// experience-layer composer over the cx-stdlib primitives.
//
// Surface split:
//   env-free  (xap_stdlib_builtin):      surface / panel  (pure constructors) +
//                                        compose / compose-report / resolve / grammar-hash
//                                        (the §8.1 composition engine — pure functions of
//                                        their inputs: no journal, no PEP, no clock)
//   env-aware (xap_stdlib_builtin_env):  render / run / emit / state / on / dial / why-allowed
//                                        (apply view/handler [?fn]s, mutate runtime)
//
// This is the incremental runtime the demos (spec/03-approved/xap/demos/*) build against.

import cx
import sync
import time

const xap_err_arg_invalid = 'cx-err:CXER4852' // E_XAP_COMPONENT_INVALID (reused for arg shape)
const xap_err_surface = 'cx-err:CXER4853' // E_XAP_SURFACE_INVALID
const xap_err_render = 'cx-err:CXER4855' // E_XAP_RENDER_UNSUPPORTED
const xap_err_unauthorized = 'cx-err:CXER4850' // E_XAP_UNAUTHORIZED (PEP deny, §8)
const xap_err_view_failed = 'cx-err:CXER4863' // E_XAP_VIEW_FAILED (render-time view failure, §3.5)
const xap_err_cascade_fault = 'cx-err:CXER4860' // E_XAP_CASCADE_FAULT (journal write failure mid-cascade, §2.3/§3.1.1)
// E_XAP_SERVE_UNATTRIBUTED (§3.1.1, §8; RULED: 1292-a). The registered
// `cx-xap` allocation CXER4850–4889 is full — §4.9's sub-band was spent at
// CXER4869 and 4880–4889 belong to xap-dist — so this code opens the
// CXER4902–4919 row the 2026-08-05 amendment returned to the unallocated
// pool (governance.md §9.6). It is a BOOT refusal: a journal-bound runtime
// handed to `serve` with nothing that can attribute a request never binds
// its socket, because the alternative is a deployment that starts clean and
// refuses every click.
const xap_err_serve_unattributed = 'cx-err:CXER4902'

// ── component registry (global, by name) ────────────────────────────────────

// XapAffinity is one declared [affinity when=… class=… rank=…] clause —
// the §19 context-affinity metadata, colocated on the component (§3.2,
// #535 owner ruling 2026-07-21). `when` is a CXPath predicate over the
// [context …] projection; `class` the §20.1 context-class the ramp keys
// on; `rank` the static tie-break (default = declaration order).
struct XapAffinity {
mut:
	when_path string
	class     string
	rank      int
}

struct XapComponent {
mut:
	name          string
	bind          string // CXPath slice it reads ("" for a pure/prop view)
	view          cx.Node // the [?fn (arg) view-tree] closure sentinel
	view_closure  Closure // the captured Closure for the view — durable across scopes (#40)
	working_panel string
	emits         cx.Node // the declared intent vocabulary (a sequence), or empty
	has_view      bool
	has_view_closure bool // true once view_closure has been captured
	affinity      []XapAffinity // §3.2 context-affinity declarations (#535)
	// §5 `reduce` — fold-side compaction (#606, owner ruling b): when the
	// bind slice exceeds reduce_window detail records, the oldest evict
	// through the pure reducer into the slice's single summary record.
	// Captured at declaration (#40 discipline, like the view).
	reduce_window  int
	reduce_closure Closure
	has_reduce     bool
}

@[heap]
struct XapRegistry {
mut:
	components map[string]XapComponent
	runtimes   map[int]&XapRuntime
	next_id    int
}

// XapCur is one materialized current record (cx-private#1837): the merged
// record and the bookkeeping of the last commit that wrote it.
struct XapCur {
	rec  cx.Node
	seq  u64
	hash string
	link cx.Node
	verb string
}

struct XapRuntime {
mut:
	id         int
	tenant     string
	state      map[string][]cx.Node // bind-path → appended payload records (the fold)
	// §4.7 (#1306, RULED: 1308-CG-6) — the commit seq each record in `state`
	// was appended at, in lockstep with it. Kept BESIDE the records rather
	// than stamped into them: `at-seq` folds the journal to a point in time,
	// and a reader of the fold must not have to see (or step over) a
	// bookkeeping field the vocabulary never declared. A compaction that drops
	// detail records drops their seqs with them.
	state_seq  map[string][]u64
	// §8.2a (#1310, RULED: 1310-a) — the JOURNAL's own content address of the
	// entry each record in `state` was committed as, in lockstep with it and
	// with `state_seq`. The §2.9 correction taxonomy keys on that address
	// (core/bitemporal.md L117), so the projection can only apply a
	// [supersedes hash=…] to a record whose address the fold was handed.
	// '' when no address reached the fold — an UNBOUND runtime has no journal
	// and therefore no addresses at all. xap computes none of its own.
	state_hash map[string][]string
	// §8.2a (#1310, RULED: 1310-a) — the [supersedes hash= relation=]
	// linkage declared on each record's committing intent, kept BESIDE the
	// record for the same reason `state_seq` is: a reader of the fold must
	// not have to see (or step over) a bookkeeping child the vocabulary never
	// declared. Before this the linkage folded as a degenerate `supersedes:
	// null` field with both attributes discarded. An absent linkage is the
	// empty element.
	state_link map[string][]cx.Node
	// cx-private#1290 (RULED: INT-13 letter (a), STREAM-1) — the QUALIFIED verb whose
	// commit appended each record (`derived` for a deriver's commit), in lockstep
	// with `state` like the seqs: a slice record carries the declared fields
	// and the actor, and the act that produced it is kept BESIDE it, read with
	// `[$xap:state … {acts: true}]`.
	state_verb map[string][]string
	components []string             // component names registered with this runtime
	// cx-platform-xap#28 — the `surfaces:` run option, in declaration order:
	// each an [xap-surface name=… …] carrying its [xap-panel component=…]s.
	// GET /surface, the first /events frame and every full push render the
	// FIRST of them with every panel (xap.md §9: "the first declared
	// surface"); GET /surface/<name> selects any of them. Empty = none
	// declared, and the data routes keep the first component's view.
	surfaces   []cx.Node
	log        []cx.Node            // committed intents (the journal, for the demo)
	// §4.5 intent handlers (#1294, RULED: 1294-a…f / 1294-a2 / 1294-g / 1294-h).
	// The list is the runtime's, not the process's: `[$xap:run]` explicitly
	// allows several runtimes in one process (1294-h), so a registration that
	// lived in the process-global registry would fire for another tenant's
	// acts.
	handlers   []XapHandler
	// handler_seq only ever increases, so a cancelled id is never reissued —
	// a stale `[subscription]` handle can then only cancel nothing, never
	// something it did not register.
	handler_seq int
	// dispatch_depth is the §4.1 re-entry depth of the CASCADE, not of one
	// handler: a handler's emit re-enters `xap_dispatch_handlers`, and the cap
	// has to bound the chain however it is composed.
	dispatch_depth int
	// #25 Tier-2 coordination rides the FABRIC TRANSIENT PLANE (#531 P2,
	// fabric.md §12: one transient-channel mechanism on the platform, not
	// two): a lazily-opened per-runtime embedded fabric over a mem:// journal
	// carries the latest-wins channels. NOT journaled (the durable plane is
	// untouched), NOT PEP-gated, out of audit (§3.2) — behavior unchanged
	// from the retired rt.coord map.
	coord_fab     cx.Node
	has_coord_fab bool
	dials      []cx.Node            // issued delegations (the dial) — display elements
	authz      &AuthzStore = unsafe { nil } // the runtime's authority store (the real PEP, §2.2)
	shell_dir  string               // D3 web bridge: dir holding layout.html + static/
	// #567: the shell's mount geometry, learned at GET / splice time —
	// surface name → the mount element's id / tag, so POST fragments and
	// control hx-targets swap against the SHELL's ids (any mount, not the
	// D3 guestbook literal). Defaults ('<name>-panel' / 'main') apply when
	// no shell has been spliced yet (self-contained fallback page).
	panel_ids  map[string]string
	panel_tags map[string]string
	grammar    cx.Element           // the attached composed grammar (§8.2 runtime integration)
	has_grammar bool                // set by xap-run {grammar: G}; switches on §5 resolution
	// gap-027 (cx-private#1814; RULED: STREAM-1, GAPS-1) — the direct '[$xap:run]' lane
	// enforces the composed grammar's governance attachment for principal and
	// anonymous actors: `roles:` binds principals to roles (principal → roles).
	enforce_grants bool
	grant_roles    map[string][]string
	                                // + §6 N-COMPOSE-2 at the emit PEP
	// §4.9 (#1303, RULED: 1308-CG-3) — the field-type schema text for one
	// qualified noun of the attached grammar, generated on first use and kept:
	// the enforcement point costs one schema VALIDATION per typed field, not
	// one schema BUILD. Keyed by qualified noun, empty entry = "this noun has
	// no typed field to check".
	field_schema map[string]string
	// #1497 — the run option `bounds: {key: N}`: a deployment's tightening of
	// a declared ceiling (never a raise; xap_sad_bound applies the min).
	sad_bounds map[string]i64
	// §4.2 (#865, R8.1–R8.3) — the deriver bindings from run assembly:
	// qualified derived noun → bound deriver name. Assembly refuses
	// (CXER4875) unless every derived=true noun of the attached grammar is
	// bound exactly once; [$xap:derive] commits against this map as
	// `actor: deriver:<name>` through the ordinary envelope/fold path.
	derivers   map[string]string
	// §3.6/§19 context→composition resolver (#535). resolver_kind is
	// 'scripted' (the default — the deterministic resolver-default fold
	// over declared §3.2 context-affinity rules, ramp-gated) or 'closure'
	// (a CX closure captured at run time, #40-style, so it stays
	// invocable wherever resolve runs). The resolver PROPOSES; the entry
	// (xap_resolve_context) owns the governance — proposal validation,
	// §20.2 tier demotion, the journaled decision with :reason (§4.5:
	// auditable, never authoritative).
	resolver_kind        string = 'scripted'
	resolver_closure     Closure
	has_resolver_closure bool
	// a [scripted-resolver …] value from [$xap:resolver-default $rules]
	// passed as {resolver: …}: the scripted fold runs over THESE rules
	// instead of the registry's component declarations.
	scripted_comps []string
	scripted_rules []XapAffinity
	has_scripted_rules bool
	// §3.1.1 durable journal binding (#582): every cascade commit publishes
	// the uniform [event …] envelope to this stream BEFORE folding (append
	// failure = CXER4860, nothing folds); run re-folds the stream at boot.
	// journal_remote distinguishes the attribution lane: a direct journal
	// handle carries the PEP-resolved {actor, authority}; a fabric session's
	// attribution is the proven session principal (§4.8), the PEP actor
	// rides in the envelope.
	journal_fab      cx.Node
	journal_stream   string
	// the tenant the bound chain lives under (RULED: 1271-c2 — see XapJournalBind.tenant)
	journal_tenant   string
	journal_remote   bool
	has_journal_bind bool
	// #1210 (RULED: HC-1): the SAME bound journal, as the `[journal …]`
	// handle the fabric above is composed over — what the deployment host
	// hands a feature as `$host/journal` so the feature's own fold
	// (journal.md fold/since/head) and its appends land on the very chain
	// the runtime commits to. Nothing is re-opened for it: the embedded
	// fabric holds this handle already (a durable fabric stream IS a
	// journal stream, fabric.md §6). The SERVED tier reaches the same
	// contract by a different route (RULED: 1271-c1): the host ATTACHES a
	// journal to the deployment's own `[store]` handle at boot, so
	// `$host/journal` is present at EVERY tier and a feature never has to
	// ask which one it is running on.
	journal_handle     cx.Node
	has_journal_handle bool
	// RULED: 1271-c2 — the head the FABRIC reports for the bound stream, off
	// the `[fabric-sub … head=N]` reply, kept so the host can compare it with
	// the head the deployment's own store answers for the same tenant+stream.
	// A disagreement means the deployment is pointed at a store that does not
	// hold its act chain, and the boot refuses rather than folding the wrong
	// one. Zero is NOT a claim: an empty stream and a daemon predating the
	// attr are indistinguishable at 0 (see xap_replay_journal).
	journal_bound_head u64
	// #594: monotone state version — bumped on every fold (the single
	// central mutation point). The serve layer's render cache keys on it:
	// a render computed at seq N serves every request until seq moves.
	commit_seq u64
	// §3.1.1 fold checkpoints (#595): derived-state persistence. journal_seq
	// tracks the last journal seq applied to this fold (from publish
	// receipts on the live path, entry seqs on replay); every ckpt_every
	// committed events the fold persists to ckpt_store as
	// [checkpoint stream=… seq=…] under the alias
	// xap-checkpoint-<tenant>-<stream>. Derived, never authority.
	ckpt_store  cx.Node
	ckpt_every  u64
	has_ckpt    bool
	journal_seq u64
	ckpt_last   u64
	// #604: one checkpoint persist in flight per runtime — the commit path
	// only snapshots and dispatches; the store I/O runs off-thread.
	ckpt_inflight bool
	// cx-private#1837 (xap.md §3.1.1 rotation): a local journal binding with
	// `rotate-every: N` seals its chain at a durable checkpoint once N
	// committed events have landed past the hot window's start, and moves
	// the hot window to a fresh store (journal-rotate, #640) — boot then
	// opens that window, never the whole history. journal_url is the
	// binding's own url (the rotation targets are its siblings); hot_from
	// the seq the current window starts after; hot_gen counts rotations.
	rotate_every u64
	rotate_key   string
	journal_url  string
	hot_from     u64
	hot_gen      int
	// #606 fold-side compaction: per-bind summary records (a slice with a
	// declared §5 reduce keeps its most-recent `window` detail records;
	// older ones live folded into summaries[bind]). Every slice read
	// composes summary + detail via xap_slice_view.
	summaries map[string]cx.Node
	// cx-private#1837 (xap.md §3.1.2, RULED: STREAM-1) — the MATERIALIZED
	// fold of a noun that declares identity=: one current record per
	// identity, merged at the commit (field by field into the first record's
	// position, the merge xap_merge_by_identity spells for a read), with the
	// seq/address/linkage/verb of the last commit that wrote it. A plain
	// [$xap:state] read answers it as it stands — no re-fold, no re-merge of
	// the noun's history. current_at keys bind + "\n" + identity value to the
	// record's index; ident_of caches each bind's identity field ('' = the
	// bind is not materialized: no identity, or a declared §5 reduce).
	current    map[string][]XapCur
	current_at map[string]int
	ident_of   map[string]string
	// #609 changed-panel SSE: the commit_seq at each bind's last change —
	// a delta frame carries only panels whose bind moved past the
	// subscriber's high-water mark.
	bind_seq map[string]u64
	// #606 log compaction (the run-level `log-reduce` opt): same mechanism
	// over rt.log; log readers (governance folds included) go through
	// xap_log_view. Absent = unbounded (today).
	log_reduce_window  int
	log_reduce_closure Closure
	has_log_reduce     bool
	log_summary        cx.Node
	has_log_summary    bool
	// #1727 (xap.md §2.1, §4.7) — the closeable contract. `closing` is set
	// the moment a close begins: every op from then on answers CXER4859
	// (xap_runtime_of) and the §3.1.2 pumps stop at their next turn. The
	// owns_* flags say which bound siblings the RUNTIME opened (a url
	// binding) — close releases those, never a handle a caller passed in.
	closing          bool
	owns_journal_fab bool
	owns_journal     bool
	owns_ckpt        bool
	// cx-platform-xap#29 (xap.md §3.1.1): serializes every move of the cursor
	// (journal_seq) — a commit's decision and fold, the follow thread, the
	// [$xap:follow] barrier. REFERENCE-typed and heap-initialised by the field default, so every
	// construction holds one (#303: a zeroed value Mutex does not lock on
	// Darwin).
	fold_mu &sync.Mutex = sync.new_mutex()
	// cx-core-code#211 (§8.2a, RULED: 1310-d): the pipelined lane's appended
	// entries not yet folded, by seq — the envelope each published. A follow
	// or a catch-up that reaches one folds that envelope, not the stream's
	// image of it. Read and written under fold_mu.
	own_pending map[u64]cx.Node
}

__global (
	g_xap_reg voidptr
)

fn xap_reg() &XapRegistry {
	if g_xap_reg == unsafe { nil } {
		r := &XapRegistry{
			components: map[string]XapComponent{}
			runtimes:   map[int]&XapRuntime{}
		}
		g_xap_reg = voidptr(r)
	}
	return unsafe { &XapRegistry(g_xap_reg) }
}

// ── node helpers ─────────────────────────────────────────────────────────────

fn xap_str(s string) cx.Node {
	return cx.mk_scalar_node(cx.ScalarNode{
		value: cx.sv_of(s)
	})
}

// xap_arg_name extracts a name from a string scalar, a bareword (which parses to
// a TextNode, e.g. `greeting`), or an element head (`[greeting]`). Without the
// TextNode arm the component/surface/panel name silently came out empty (the
// registration key and the panel reference were both '', so lookups matched by
// accident and the bug stayed hidden until a name was actually rendered).
fn xap_arg_name(n cx.Node) string {
	if n.is_scalar_node() {
		return cx.scalar_value_str_public(n.scalar_node().value)
	}
	if n.is_text_node() {
		return n.text_node().value
	}
	if n.is_element() {
		return n.element().name
	}
	return ''
}

// xap_map_key_images lists the KEY IMAGES of a `{k: v}` map value, or of the
// unevaluated `[map …]` literal — the same two shapes map_get_node reads,
// so a closed-option-set guard written over this cannot be bypassed by the
// shape the opts arrived in (#1221 half b).
fn xap_map_key_images(m cx.Node) []string {
	mut keys := []string{}
	for e in m.map_entries() {
		keys << e.key_str()
	}
	if keys.len == 0 && m.is_element() && m.element().name == 'map' {
		for it in m.element().items {
			if it.is_element() {
				keys << it.element().name
			}
		}
	}
	return keys
}

fn xap_map_get_str(m cx.Node, key string) string {
	if n := map_get_node(m, key) {
		if n.is_scalar_node() {
			return cx.scalar_value_str_public(n.scalar_node().value)
		}
		if n.is_element() {
			return n.element().name
		}
	}
	return ''
}

// xap_bind_path returns the first registered component's non-empty bind slice
// (the demos register exactly one stateful component — the guestbook).
fn xap_bind_path() string {
	reg := xap_reg()
	for _, c in reg.components {
		if c.bind != '' {
			return c.bind
		}
	}
	return ''
}

// ── env-free constructors (pure) ─────────────────────────────────────────────

fn xap_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if refusal := xap_closed_runtime_refusal(name, args) {
		return refusal
	}
	match name {
		'xap-surface' {
			return xap_surface(args)
		}
		'xap-panel' {
			return xap_panel(args)
		}
		'xap-compose' {
			return xap_compose_builtin(args)
		}
		'xap-compose-report' {
			return xap_compose_report_builtin(args)
		}
		'xap-resolve' {
			return xap_resolve_builtin(args)
		}
		'xap-grammar-hash' {
			return xap_grammar_hash_builtin(args)
		}
		'xap-instantiate' {
			return xap_instantiate_builtin(args)
		}
		'xap-emits-of' {
			return xap_emits_of_builtin(args)
		}
		'xap-instantiate-preflight' {
			return xap_instantiate_preflight_builtin(args)
		}
		'xap-cohesion' {
			return xap_cohesion_builtin(args)
		}
		'xap-resolver-default' {
			return xap_resolver_default_builtin(args)
		}
		else {
			return none
		}
	}
}

// xap_resolver_default_builtin — [$xap:resolver-default $rules] (§3.6,
// #535): PURE — validated rules in, the scripted resolver out as a
// first-class VALUE ([scripted-resolver [affinity component=… when=…
// class=… rank=…]…]) that [$xap:run {resolver: …}] accepts. Each rule
// here carries component= explicitly (the standalone form has no
// component declaration to ride on); validation is the same as the §3.2
// declaration path — a malformed rule refuses now.
fn xap_resolver_default_builtin(args []cx.Node) ?cx.Node {
	if args.len < 1 {
		return mk_err(xap_err_arg_invalid,
			'E_XAP: resolver-default expects a sequence of [affinity component=… when=… class=… rank=…] rules (xap.md §3.6)')
	}
	mut items := []cx.Node{}
	for i, it in seq_element_leaves(args[0]) {
		a := xap_parse_affinity(it, i) or {
			return mk_err(xap_err_arg_invalid, 'E_XAP: resolver-default: ${err.msg()}')
		}
		comp := if it.is_element() { it.element().attr('component') } else { '' }
		if comp == '' {
			return mk_err(xap_err_arg_invalid,
				'E_XAP: resolver-default rules carry component=… (the standalone form has no component declaration to ride on; xap.md §3.6)')
		}
		items << mk_elem('affinity', [
			mk_attr('component', comp),
			mk_attr('when', a.when_path),
			mk_attr('class', a.class),
			mk_attr('rank', a.rank.str()),
		], [])
	}
	return mk_elem('scripted-resolver', [], items)
}

// component's option set is CLOSED (#1259, RULED: 1259-c) — the `serve` shape
// from 1221-b-1a, for the same reason: a key this verb does not know used to be
// accepted in silence, so `emit:`, `emits-of:` or any other near-miss spelling
// produced a component with NO vocabulary and no complaint. `props` is NOT a
// member: xap.md described it as an arm of `component` and no code has ever
// read it there — its only reader is `[$xap:panel]`'s positional second
// argument — so the ruling STRUCK the sentence rather than implementing a key
// nothing wanted.
const xap_component_opts = ['bind', 'view', 'working-panel', 'emits', 'affinity', 'reduce']

fn xap_component_opt_guard(opts cx.Node) ?cx.Node {
	for k in xap_map_key_images(opts) {
		if k !in xap_component_opts {
			return mk_err(xap_err_arg_invalid,
				'E_XAP_COMPONENT_INVALID: component does not take option "${k}" — component takes {${xap_component_opts.join(', ')}}; the client vocabulary is emits: (derive it with [\$xap:emits-of \$feature]), and props belong to [\$xap:panel]')
		}
	}
	return none
}

fn xap_component(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_arg_invalid, 'E_XAP_COMPONENT_INVALID: component expects (name, opts)')
	}
	cname := xap_arg_name(args[0])
	opts := args[1]
	if bad := xap_component_opt_guard(opts) {
		return bad
	}
	mut comp := XapComponent{
		name:          cname
		bind:          xap_map_get_str(opts, 'bind')
		working_panel: xap_map_get_str(opts, 'working-panel')
	}
	if v := map_get_node(opts, 'view') {
		comp.view = v
		comp.has_view = true
		// Capture the actual Closure NOW — it lives in this scope's closure
		// table; the sentinel's env.closures entry is gone by render time when
		// the component is built inside a [?for] loop (#40). Storing the Closure
		// makes the deferred view invocable regardless of where render runs.
		// An escaping `[?fn]` carries its Closure ON the sentinel (#45), so
		// resolve_closure returns it directly; a named/builtin view resolves via
		// the durable scope tables.
		if cl := resolve_closure(v, env) {
			comp.view_closure = cl
			comp.has_view_closure = true
		}
	}
	mut has_emits := false
	if e := map_get_node(opts, 'emits') {
		// cx-private#1799 (RULED: STREAM-1) — `actor` is the fold's own key: every
		// record carries the committing principal under it (§8.2c), so an act
		// field of that name would put the key in one record twice. Refused here
		// as the composer refuses a noun field of that name.
		for d in seq_element_leaves(e) {
			if !d.is_element() || d.element().name != 'do' {
				continue
			}
			for i, f in d.element().items {
				if i > 0 && f.is_element() && f.element().name == 'actor' {
					return mk_err(xap_err_arg_invalid, 'E_XAP_COMPONENT_INVALID: emits: an act field named "actor" — actor is reserved: the fold records the committing principal under it on every record (xap_grammar_composition.md §8.2c); name the field for what it holds')
				}
			}
		}
		comp.emits = e
		has_emits = true
	}
	// §3.2 context-affinity declarations (#535) — validated NOW (a
	// malformed rule refuses at declaration, never sits silently inert).
	if av := map_get_node(opts, 'affinity') {
		for i, it in seq_element_leaves(av) {
			a := xap_parse_affinity(it, i) or {
				return mk_err(xap_err_arg_invalid, 'E_XAP_COMPONENT_INVALID: ${err.msg()}')
			}
			comp.affinity << a
		}
	}
	// §5 `reduce` (#606) — validated + captured at declaration: a malformed
	// compaction declaration refuses NOW, never silently truncates later.
	if rv := map_get_node(opts, 'reduce') {
		w := xap_map_get_str(rv, 'window').int()
		if w < 1 {
			return mk_err(xap_err_arg_invalid,
				'E_XAP_COMPONENT_INVALID: reduce needs window: ≥ 1 (the detail records kept; older evict through the reducer — xap.md §5)')
		}
		rfn := map_get_node(rv, 'fn') or {
			return mk_err(xap_err_arg_invalid,
				'E_XAP_COMPONENT_INVALID: reduce needs fn: (the pure (summary-or-absence, evicted-record) → summary reducer — xap.md §5)')
		}
		rcl := resolve_closure(rfn, env) or {
			return mk_err(xap_err_arg_invalid,
				'E_XAP_COMPONENT_INVALID: reduce fn: does not resolve to a callable')
		}
		comp.reduce_window = w
		comp.reduce_closure = rcl
		comp.has_reduce = true
	}
	// xap.md :895's missing-arm refusal, IMPLEMENTED (RULED: 1259-c) — it had
	// described a CXER4852 that no code raised, so a component that declares
	// nothing registers happily and the author's only symptom is a panel that
	// draws nothing. Same silent-acceptance family as #1220/#1221.
	//
	// NARROWER than the ruled sentence, and the corpus is why. "Neither `view`
	// nor `emits`" refuses FOUR gate-enforced fixtures —
	// `xap-compose-rl43`/`rl45`/`rl48`/`rl49` register `{bind:, affinity:}`
	// components on purpose: an affinity-only component exists to be RESOLVED
	// and SUMMONED (§3.2's ramp), and the resolve machinery never renders it.
	// A gate-enforced fixture is a prior ruling and outranks a sentence written
	// before it, so the refusal is the intent's largest corpus-compatible form:
	// a component that declares NO arm at all — no view, no working-panel, no
	// emits, no affinity, no reduce — is refused by name. The typo case the
	// ruled sentence was really aimed at (`emits-of:`, `emit:`) is caught
	// upstream and more precisely by the closed option set above.
	if !comp.has_view && comp.working_panel == '' && !has_emits && comp.affinity.len == 0
		&& !comp.has_reduce {
		return mk_err(xap_err_arg_invalid,
			'E_XAP_COMPONENT_INVALID: component "${cname}" declares no arm — bind: alone gives it no face, no vocabulary and no affinity, so nothing can render it, speak through it or resolve it (xap.md §5); give it a view: (or working-panel:), an emits: vocabulary ([\$xap:emits-of \$feature] derives one from the feature), or an affinity: declaration')
	}
	mut reg := xap_reg()
	reg.components[cname] = comp
	return mk_elem('component', [mk_attr('name', cname)], [])
}

fn xap_surface(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_surface, 'E_XAP_SURFACE_INVALID: surface expects (name, panels)')
	}
	sname := xap_arg_name(args[0])
	mut attrs := [mk_attr('name', sname)]
	// opts.reason (#535): a resolver proposal must carry its :reason —
	// stamping it here keeps the resolver-author idiom one call
	// ([$xap:surface name panels {reason: …}]) instead of a hand-built
	// element. Other opts keys remain reserved.
	if args.len > 2 {
		reason := xap_map_get_str(args[2], 'reason')
		if reason != '' {
			attrs << mk_attr('reason', reason)
		}
	}
	return mk_elem('xap-surface', attrs, [args[1]])
}

fn xap_panel(args []cx.Node) ?cx.Node {
	if args.len < 1 {
		return mk_err(xap_err_surface, 'E_XAP_SURFACE_INVALID: panel expects (component, opts?)')
	}
	cname := xap_arg_name(args[0])
	props := if args.len > 1 { args[1] } else { cx.mk_empty_map() }
	return mk_elem('xap-panel', [mk_attr('component', cname)], [props])
}

// ── env-aware verbs ──────────────────────────────────────────────────────────

fn xap_stdlib_builtin_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	if refusal := xap_closed_runtime_refusal(name, args) {
		return refusal
	}
	match name {
		'xap-component' { return xap_component(args, mut env) }
		'xap-render' { return xap_render(args, mut env) }
		'xap-run' { return xap_run(args, mut env) }
		'xap-resolve' {
			// §3.6 shape dispatch (#535): a runtime-handle FIRST argument is
			// the context→composition entry (env-aware — it applies the
			// configured resolver closure). Any other first-arg shape falls
			// through (none) to the env-free §8.1 ρ term-resolution path.
			if args.len > 0 {
				if rt := xap_runtime_of(args[0]) {
					mut mrt := unsafe { rt }
					return xap_resolve_context(mut mrt, args, mut env)
				}
			}
			return none
		}
		'xap-resolve-respond' { return xap_resolve_respond(args) }
		'xap-serve' { return xap_serve(args, mut env) }
		'xap-host' { return xap_host(args, mut env) }
		'xap-host-push' { return xap_host_push(args, mut env) }
		'xap-host-sign' { return xap_host_sign(args) }
		'xap-emit' { return xap_emit(args, mut env) }
		'xap-derive' { return xap_derive(args, mut env) }
		'xap-state' { return xap_state(args, mut env) }
		'xap-follow' { return xap_follow_verb(args, mut env) }
		'xap-coord-publish' { return xap_coord_publish(args) }
		'xap-coord-read' { return xap_coord_read(args) }
		'xap-on' { return xap_on(args, mut env) }
		'xap-off' { return xap_off(args) }
		'xap-dial' { return xap_dial(args) }
		'xap-push-keypair' { return xap_push_keypair(args) }
		'xap-push-encrypt' { return xap_push_encrypt(args) }
		'xap-push-vapid' { return xap_push_vapid(args) }
		'xap-push-send' { return xap_push_send(args) }
		'xap-push-notify' { return xap_push_notify(args) }
		'xap-revoke' { return xap_revoke(args) }
		'xap-why-allowed' { return xap_why_allowed(args) }
		else { return none }
	}
}

// ── §3.6 context→composition resolve (#535) ─────────────────────────────────

// xap_tier_effective maps a requested placement to the §20.2 tier the
// entry GRANTS: the stakes gate, not a confidence gate — a resolver
// proposal never seizes the foreground (T0/T1 are guardian/decision-
// blocked machinery, not resolver territory), so :foreground demotes to
// T2 (foreground-PROPOSE — inline, encountered on look, never modal),
// :peripheral is T3 (the default posture), :queued is T4. Returns
// (effective, requested-name).
fn xap_tier_effective(opts cx.Node) (string, string) {
	req := xap_map_get_str(opts, 'tier')
	name := req.trim_left(':')
	return match name {
		'foreground', 'T0', 'T1', 'T2' { 'T2', name }
		'queued', 'digest', 'T4' { 'T4', name }
		'', 'peripheral', 'T3' { 'T3', name }
		else { 'T3', name }
	}
}

// xap_parse_affinity validates one [affinity when=… class=… rank=…]
// clause (§3.2, #535). The `when` CXPath must PARSE at declaration time —
// a malformed rule refuses now (CXER4852), never sits silently inert.
// `rank` defaults to 1000000+idx so declared ranks (small ints) win and
// undeclared ones keep declaration order.
fn xap_parse_affinity(it cx.Node, idx int) !XapAffinity {
	if !(it.is_element() && it.element().name == 'affinity') {
		return error('affinity declarations are [affinity when=<CXPath> class=<atom> rank=<int>?] elements (xap.md §3.2)')
	}
	e := it.element()
	w := e.attr('when')
	cl := e.attr('class').trim_left(':')
	if w == '' || cl == '' {
		return error('an [affinity] clause requires when=<CXPath> and class=<context-class atom> (xap.md §3.2)')
	}
	joiner := if w.starts_with('/') || w.starts_with('@') || w.starts_with('.') { '' } else { '/' }
	cx.parse_program('\$__cxaff__${joiner}${w}') or {
		return error('affinity when="${w}" is not a CXPath expression: ${err.msg()}')
	}
	mut rank := 1000000 + idx
	rs := e.attr('rank')
	if rs != '' {
		rank = rs.int()
	}
	return XapAffinity{
		when_path: w
		class:     cl
		rank:      rank
	}
}

// xap_affinity_matches evaluates a rule's `when` CXPath against the
// [context …] projection (wrapped in an envelope so the rule addresses
// the context ELEMENT by name — `context[@focus='orders']`, or deeper
// `context/deadline`). A non-empty result = candidate. An eval fault
// propagates loudly as the err it is.
fn xap_affinity_matches(ctx cx.Node, when_path string, mut env MatchEnv) !bool {
	envl := cx.mk_element(cx.Element{ name: '__cxaff__', items: [ctx] })
	res := cx_mod_select([envl, cx.mk_string(when_path)], mut env)
	if res.is_element() {
		if is_err_value(res) {
			return error('affinity when="${when_path}": ${err_diagnostic(res)}')
		}
		return res.element().items.len > 0
	}
	return false
}

// xap_ramp_level computes the §20.1 trust-ramp level for (capability ×
// context-class). Two inputs, per the spec'd model:
//   1. the MANUAL PIN — an override grant issued through the dial (§21.3,
//      one mechanism): a delegation at scope `ramp/<comp>/<class>` (most
//      specific) or `ramp/<comp>`, whose [setting level=N] pins the
//      level; the LAST matching dial wins (later dials adjust earlier
//      ones). A pin OVERRIDES the fold outright — it is the principal's
//      explicit grant.
//   2. the deterministic FOLD over journaled surfacing outcomes (#553):
//      each [resolution-response surface=S response=R] event attributes R
//      to the (component × class) candidates of the most recent prior
//      [resolved outcome=composed surface=S] decision. Scoring is
//      asymmetric — slow to gain, fast to lose (§20.1):
//        acted-on           streak+1; level = max(level, min(3, streak/2))
//                           (two CONSECUTIVE acted-ons per step); clears a
//                           standing suppression (the principal re-engaged)
//        glanced-dismissed  streak=0; level-1 (floor 0)
//        ignored            streak=0 (no level change)
//        suppressed         sticky level 0 ("don't show me this") until a
//                           later acted-on or a pin
//      New capabilities have no history → level 0 = summon-only, §20.1's
//      conservative posture; the bootstrap is a summon (opts.summon) or a
//      pin, whose surfacings then accumulate organic responses.
fn xap_ramp_level(rt &XapRuntime, comp string, class string) int {
	specific := 'ramp/${comp}/${class}'
	general := 'ramp/${comp}'
	mut pin := -1
	mut have_specific := false
	// #997 — the manual pin is read out of `rt.dials`, which a live [$xap:dial]
	// appends to on another thread; the read bracket covers exactly the walk
	// (never the fold below, which reads the journal, not the basis). Only the
	// rows a live store record backs pin: a revoked dial's row stays in
	// rt.dials, and revocation is absence (§22.2; cx-platform-xap#38).
	authz_grants_rlock()
	for d in xap_dials_live(rt) {
		if d.is_element() && d.element().name == 'delegation' {
			mut scope := ''
			mut setting_level := -1
			for c in d.element().items {
				if c.is_element() {
					if c.element().name == 'scope' && c.element().items.len > 0 {
						scope = xap_verb_name(c.element().items[0])
					}
					if c.element().name == 'setting' {
						ls := c.element().attr('level')
						if ls != '' {
							setting_level = ls.int()
						}
					}
				}
			}
			if setting_level < 0 {
				continue
			}
			if scope == specific {
				pin = setting_level
				have_specific = true
			} else if scope == general && !have_specific {
				pin = setting_level
			}
		}
	}
	authz_grants_runlock()
	if pin >= 0 {
		return pin
	}
	// the fold (chronological walk of the demo journal)
	key := '${comp}/${class}'
	mut level := 0
	mut streak := 0
	mut suppressed := false
	mut surface_cands := map[string][]string{}
	for ev in xap_log_view(rt) {
		if ev.is_element() {
			if ev.element().name == 'resolved' && ev.element().attr('outcome') == 'composed' {
				sname := ev.element().attr('surface')
				mut cands := []string{}
				for c in ev.element().items {
					if c.is_element() && c.element().name == 'candidate' {
						cands << c.element().attr('component') + '/' + c.element().attr('class')
					}
				}
				surface_cands[sname] = cands
			} else if ev.element().name == 'resolution-response' {
				sname := ev.element().attr('surface')
				if key !in (surface_cands[sname] or { []string{} }) {
					continue
				}
				match ev.element().attr('response') {
					'acted-on' {
						streak++
						suppressed = false
						cand := streak / 2
						if cand > level {
							level = if cand > 3 { 3 } else { cand }
						}
					}
					'glanced-dismissed' {
						streak = 0
						if level > 0 {
							level--
						}
					}
					'ignored' {
						streak = 0
					}
					'suppressed' {
						streak = 0
						level = 0
						suppressed = true
					}
					else {}
				}
			}
		}
	}
	if suppressed {
		return 0
	}
	return level
}

// xap_scripted_propose is resolver-default's fold (§3.6, #535): filter
// (when matches context) → gate (ramp level ≥2 for inclusion, ≥3 when
// the granted tier is T2) → rank → compose one [xap-surface …] with a
// GENERATED deterministic reason, or the absence channel. `comps`/`rules`
// are parallel arrays — either the runtime's pinned resolver-default
// rules or the registry's component declarations (collected by the
// caller in declaration order).
fn xap_scripted_propose(rt &XapRuntime, ctx cx.Node, tier string, summon string, comps []string, rules []XapAffinity, mut env MatchEnv) !cx.Node {
	need := if tier == 'T2' { 3 } else { 2 }
	mut cand_comps := []string{}
	mut cand_rules := []XapAffinity{}
	mut cand_levels := []int{}
	if summon != '' {
		// §20.1 level 0 IS summon-only: an explicit summon composes the
		// named capability regardless of ramp level or when-match — the
		// principal asked for it. Its class (for response attribution) is
		// the component's first declared affinity class, or 'summoned'.
		mut cl := 'summoned'
		mut rank := 0
		for i, a in rules {
			if comps[i] == summon {
				cl = a.class
				rank = a.rank
				break
			}
		}
		cand_comps << summon
		cand_rules << XapAffinity{
			when_path: '(summoned)'
			class:     cl
			rank:      rank
		}
		cand_levels << xap_ramp_level(rt, summon, cl)
	} else {
		for i, a in rules {
			comp := comps[i]
			if comp in cand_comps {
				continue // first matching+passing clause per component wins
			}
			if !xap_affinity_matches(ctx, a.when_path, mut env)! {
				continue
			}
			lvl := xap_ramp_level(rt, comp, a.class)
			if lvl < need {
				continue
			}
			cand_comps << comp
			cand_rules << a
			cand_levels << lvl
		}
	}
	if cand_comps.len == 0 {
		return cx.mk_element(cx.Element{ name: code.seq_marker_name })
	}
	// stable rank sort (declared rank asc; insertion order breaks ties —
	// insertion sort keeps it stable and the sets are small)
	mut order := []int{len: cand_comps.len, init: index}
	for i in 1 .. order.len {
		mut j := i
		for j > 0 && cand_rules[order[j - 1]].rank > cand_rules[order[j]].rank {
			order[j - 1], order[j] = order[j], order[j - 1]
			j--
		}
	}
	mut panels := []cx.Node{cap: order.len}
	mut cands := []cx.Node{cap: order.len}
	mut reasons := []string{cap: order.len}
	for oi in order {
		panels << mk_elem('xap-panel', [mk_attr('component', cand_comps[oi])],
			[cx.mk_empty_map()])
		// calibration metadata (#553): the entry relocates [candidate …]
		// children from the proposal onto the journaled [resolved …] event
		// so responses attribute per (component × class).
		cands << mk_elem('candidate', [
			mk_attr('component', cand_comps[oi]),
			mk_attr('class', cand_rules[oi].class),
		], [])
		reasons << '${cand_comps[oi]}: affinity :${cand_rules[oi].class} matched ${cand_rules[oi].when_path} (ramp level ${cand_levels[oi]})'
	}
	prefix := if summon != '' { 'summoned: ' } else { 'scripted: ' }
	reason := prefix + reasons.join('; ')
	mut items := []cx.Node{}
	items << cx.mk_element(cx.Element{ name: code.seq_marker_name, items: panels })
	items << cands
	return mk_elem('xap-surface', [
		mk_attr('name', if summon != '' { summon } else { 'scripted' }),
		mk_attr('reason', reason),
	], items)
}

// xap_scripted_registry_rules collects the registry's component affinity
// declarations (declaration order) as the parallel comps/rules arrays the
// scripted fold consumes.
fn xap_scripted_registry_rules() ([]string, []XapAffinity) {
	reg := xap_reg()
	mut comps := []string{}
	mut rules := []XapAffinity{}
	for name, c in reg.components {
		for a in c.affinity {
			comps << name
			rules << a
		}
	}
	return comps, rules
}

// xap_resolve_context is the §3.6 entry: ask the runtime's configured
// resolver to compose a surface for $context. The RESOLVER proposes; this
// entry owns the governance for every resolver kind (§4.5 — auditable,
// never authoritative): proposal-shape validation, the required :reason,
// §20.2 tier demotion, and the journaled decision event. Returns the
// composed [xap-surface …] or the ABSENCE channel when nothing meets
// threshold (both outcomes journal).
//
// Closure contract (documented in stdlib/xap.cx): the resolver closure is
// applied as ($context $opts) and returns either the absence channel or
// an [xap-surface …] proposal carrying reason=… (build it with
// [$xap:surface] and stamp the reason attr; a missing reason refuses —
// §19 requires the decision auditable).
fn xap_resolve_context(mut rt XapRuntime, args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_arg_invalid,
			'E_XAP: resolve (context→composition, §3.6) expects (runtime, context, opts?)')
	}
	ctx := args[1]
	if !(ctx.is_element()) {
		return mk_err(xap_err_arg_invalid,
			'E_XAP: resolve (§3.6) argument 2 is the [context …] projection element')
	}
	opts := if args.len > 2 { args[2] } else { cx.mk_empty_map() }
	tier, requested := xap_tier_effective(opts)
	via := if rt.has_resolver_closure { 'closure' } else { 'scripted' }
	// ── judgment (pluggable) ────────────────────────────────────────────
	proposal := if rt.has_resolver_closure {
		invoke_closure(rt.resolver_closure, [ctx, opts], mut env) or { err_to_node(err) }
	} else {
		// :scripted — resolver-default's deterministic fold (§3.6) over
		// either the runtime's pinned rules ([$xap:resolver-default …]
		// passed as {resolver: …}) or the registry's §3.2 component
		// affinity declarations.
		comps, rules := if rt.has_scripted_rules {
			rt.scripted_comps, rt.scripted_rules
		} else {
			xap_scripted_registry_rules()
		}
		// opts.summon (#553): an explicit summon of a named capability —
		// §20.1 level 0's own semantics, and the organic bootstrap for the
		// response fold (a fresh capability can be summoned, responded to,
		// and thereby promoted without a pin).
		xap_scripted_propose(rt, ctx, tier, xap_map_get_str(opts, 'summon'), comps, rules, mut env) or {
			mk_err(xap_err_arg_invalid, 'E_XAP: scripted resolve: ${err.msg()}')
		}
	}
	// ── governance (fixed, resolver-independent) ────────────────────────
	if proposal.is_element() && is_err_value(proposal) {
		return proposal // the resolver faulted; propagate per §9.2
	}
	if is_sequence_wrapper(proposal) && (proposal.element()).items.len == 0 {
		rt.log << mk_elem('resolved', [
			mk_attr('via', via),
			mk_attr('tier', tier),
			mk_attr('outcome', 'below-threshold'),
			mk_attr('reason', 'nothing met threshold for this context'),
		], [])
		return cx.mk_element(cx.Element{ name: code.seq_marker_name })
	}
	surface := unwrap_single_item(proposal)
	if !(surface.is_element() && (surface.element().name == 'xap-surface' || surface.element().name == 'surface')) {
		return mk_err(xap_err_surface,
			'E_XAP_SURFACE_INVALID: a resolver proposal is an [xap-surface …] (build it with [\$xap:surface]) or the absence channel; got a different shape')
	}
	reason := (surface.element()).attr('reason')
	if reason == '' {
		return mk_err(xap_err_surface,
			'E_XAP_SURFACE_INVALID: a resolver proposal must carry reason=… — the decision is journaled and auditable (xap.md §19); stamp the attr on the proposed surface')
	}
	mut ev_attrs := [
		mk_attr('via', via),
		mk_attr('tier', tier),
		mk_attr('outcome', 'composed'),
		mk_attr('reason', reason),
		mk_attr('surface', (surface.element()).attr('name')),
	]
	if requested != '' && requested != tier {
		// the §20.2 demotion is itself auditable
		ev_attrs << mk_attr('requested', requested)
	}
	// Relocate [candidate component=… class=…] children from the proposal
	// onto the journaled decision (#553): they are CALIBRATION metadata —
	// the response fold joins [resolution-response] events to them — not
	// render content. Scripted proposals carry them by construction; a
	// closure resolver MAY stamp them for the same attribution.
	mut se := *surface.element()
	mut ev_items := []cx.Node{}
	mut kept := []cx.Node{cap: se.items.len}
	for c in se.items {
		if c.is_element() && c.element().name == 'candidate' {
			ev_items << c
		} else {
			kept << c
		}
	}
	se.items = kept
	rt.log << mk_elem('resolved', ev_attrs, ev_items)
	// The GRANTED placement travels with the surface — the renderer reads
	// it for foreground/periphery placement (§3.1 render context), and a
	// requested-vs-granted demotion is observable on the value itself.
	mut sattrs := []cx.Attribute{cap: se.attrs.len + 1}
	for a in se.attrs {
		if a.name != 'tier' {
			sattrs << a
		}
	}
	sattrs << mk_attr('tier', tier)
	se.attrs = sattrs
	return cx.mk_element(se)
}

// xap_resolve_respond — [$xap:resolve-respond $rt $surface-name $response]
// (#553; the §20.1 recording surface): journals the principal's response
// to a surfacing as a [resolution-response surface=… response=…] event —
// the ramp fold's second input. Responses are the closed §20.1 vocabulary:
// :acted-on / :glanced-dismissed / :ignored / :suppressed. Returns null
// (unit). The event journals even when no [resolved] decision matches the
// surface name yet — the fold simply attributes nothing for it (an
// unmatched response is inert, not an error: hosts may record responses
// asynchronously of decision replay).
fn xap_resolve_respond(args []cx.Node) ?cx.Node {
	if args.len < 3 {
		return mk_err(xap_err_arg_invalid,
			'E_XAP: resolve-respond expects (runtime, surface-name, response-atom) — responses are :acted-on / :glanced-dismissed / :ignored / :suppressed (xap.md §20.1)')
	}
	mut rt := xap_runtime_of(args[0]) or {
		return mk_err('cx-err:CXER4859', 'E_XAP_RUNTIME_CLOSED: unknown runtime handle')
	}
	sname := xap_arg_name(args[1])
	resp := xap_verb_name(args[2]).trim_left(':')
	if resp !in ['acted-on', 'glanced-dismissed', 'ignored', 'suppressed'] {
		return mk_err(xap_err_arg_invalid,
			'E_XAP: resolve-respond response must be :acted-on, :glanced-dismissed, :ignored, or :suppressed (xap.md §20.1); got "${resp}"')
	}
	rt.log << mk_elem('resolution-response', [
		mk_attr('surface', sname),
		mk_attr('response', resp),
	], [])
	return cx.mk_null()
}

// xap_runtime_of resolves a [xap-runtime id=K] handle to its live runtime.
// A closing or closed runtime resolves to none — every op answers it
// cx-err:CXER4859 E_XAP_RUNTIME_CLOSED (§4.7; #1727).
fn xap_runtime_of(n cx.Node) ?&XapRuntime {
	if n.is_element() && n.element().name == 'xap-runtime' {
		id := el_attr_str(n.element(), 'id').int()
		reg := xap_reg()
		if rt := reg.runtimes[id] {
			if rt.closing {
				return none
			}
			return rt
		}
	}
	return none
}

// xap_runtime_handle_closed reports whether `n` is an [xap-runtime] that names
// no runtime this process holds live — a closed or closing one, or one naming
// none at all (serve's rule for its `runtime:` option, xap.md §3.1).
fn xap_runtime_handle_closed(n cx.Node) bool {
	if n.is_element() && n.element().name == 'xap-runtime' {
		_ := xap_runtime_of(n) or { return true }
	}
	return false
}

// xap_runtime_option_keys are the option keys whose value IS a runtime the
// verb operates on (render's `context:`, serve's `runtime:`). Any other
// option value is data (§2.4) — a handle carried in a panel's props is not an
// op on that runtime.
const xap_runtime_option_keys = ['context', 'runtime']

// xap_closed_runtime_refusal is the ONE entry check every xap verb (a name
// starting `xap-`) passes
// through (#1772; xap.md §4.7 — "an op on a closed runtime → CXER4859"): an
// [xap-runtime] naming no live runtime, given positionally or as the value of a
// runtime-taking option key, answers cx-err:CXER4859 E_XAP_RUNTIME_CLOSED
// before any verb body runs — so no verb can treat the stale handle as some
// other shape (resolve's term branch, render's unbound context) and answer as
// if it were live.
fn xap_closed_runtime_refusal(name string, args []cx.Node) ?cx.Node {
	// cx-private#1857: the dispatchers are asked about EVERY name the builtin
	// chain carries (a set:add inside a [?fn] step reaches them), so the scan
	// runs for an xap verb only — it read every entry of a map argument per
	// call, making a fold of n set:add steps quadratic.
	if !name.starts_with('xap-') {
		return none
	}
	for a in args {
		if xap_runtime_handle_closed(a) {
			return mk_err('cx-err:CXER4859', 'E_XAP_RUNTIME_CLOSED: unknown runtime handle')
		}
		for e in a.map_entries() {
			if e.key_str() in xap_runtime_option_keys && xap_runtime_handle_closed(e.value) {
				return mk_err('cx-err:CXER4859', 'E_XAP_RUNTIME_CLOSED: unknown runtime handle')
			}
		}
	}
	return none
}

// XapPumpSub is one subscription a runtime's §3.1.2 source binding opened —
// the runtime's to release at close (#1727). `owns_fab` is true when the
// binding OPENED the fabric too (a url binding); a caller's fabric handle
// stays the caller's.
struct XapPumpSub {
	sub      cx.Node
	fab      cx.Node
	owns_fab bool
}

// xap-run wires a single-tenant runtime (its journal/bus/authz/sessions — here
// an in-process state fold over the cx-stdlib primitives) and returns its handle.
// xap_name_items flattens a sequence/array value to its scalar/text leaf
// names (the dual of seq_element_leaves, whose leaves are ELEMENTS — string
// items would vanish through it).
fn xap_name_items(n cx.Node) []string {
	if n.is_sequence_node() {
		mut out := []string{}
		for it in n.sequence_node().items {
			out << xap_name_items(it)
		}
		return out
	}
	if n.is_array_node() {
		mut out := []string{}
		for it in n.array_node().items {
			out << xap_name_items(it)
		}
		return out
	}
	if n.is_element() {
		if n.element().name == '__cx_seq__' || n.element().name == '__cx_arr__' {
			mut out := []string{}
			for it in n.element().items {
				out << xap_name_items(it)
			}
			return out
		}
		return []string{}
	}
	s := xap_arg_name(n).trim_space()
	if s == '' {
		return []string{}
	}
	return [s]
}

// xap_grammar_derived_nouns reads the derived=true nouns off an attached
// composed grammar (the §8 projection): qualified noun name → its [from …]
// reference list (the read-authority envelope, §4.2).
fn xap_grammar_derived_nouns(gram cx.Element) map[string][]string {
	mut out := map[string][]string{}
	nouns_el := xap_gc_child(gram, 'nouns') or { return out }
	for ne in xap_gc_children(nouns_el, 'noun') {
		if el_attr_str(ne, 'derived') != 'true' {
			continue
		}
		qn := el_attr_str(ne, 'name')
		if qn == '' {
			continue
		}
		mut refs := []string{}
		if fe := xap_gc_child(ne, 'from') {
			for it in fe.items {
				r := xap_arg_name(it).trim_space()
				if r != '' {
					refs << r
				}
			}
		}
		out[qn] = refs
	}
	return out
}

// xap_run_derivers parses + validates the {derivers: (…)} run option against
// the attached grammar (§4.2 run assembly, R8.1–R8.3). Each entry is a map
// {name: 'detect', produces: 'feature/noun', reads: ('feature/noun' …)}.
// Refusals: CXER4875 (a produces target that is not a derived noun of the
// grammar; a doubly-bound noun; and — checked by the CALLER after all
// entries land — any derived noun left unbound); CXER4876 (a declared read
// outside the produced noun's [from …] envelope).
fn xap_run_derivers(dv cx.Node, derived map[string][]string) !map[string]string {
	mut bound := map[string]string{}
	for it in seq_element_leaves(dv) {
		dname := xap_map_get_str(it, 'name')
		produces := xap_map_get_str(it, 'produces')
		if dname == '' || produces == '' {
			return error('${xap_err_derived_unproduced}|E_XAP_DERIVED_UNPRODUCED: a {derivers:} entry needs name: and produces: (composition spec §4.2)')
		}
		if produces !in derived {
			return error('${xap_err_derived_unproduced}|E_XAP_DERIVED_UNPRODUCED: deriver "${dname}" produces "${produces}", which is not a derived noun of the attached grammar (§4.2)')
		}
		if produces in bound {
			return error('${xap_err_derived_unproduced}|E_XAP_DERIVED_UNPRODUCED: derived noun "${produces}" is bound twice ("${bound[produces]}" and "${dname}") — a grammar binds at most one deriver per derived noun (§4.2)')
		}
		if rv := map_get_node(it, 'reads') {
			envelope := derived[produces]
			for r in xap_name_items(rv) {
				if r !in envelope {
					return error('${xap_err_deriver_reads}|E_XAP_DERIVER_READ_OUTSIDE_FROM: deriver "${dname}" declares read "${r}" outside "${produces}"\'s [from …] envelope (${envelope.join(', ')}) — provenance is the read authority (§4.2)')
				}
			}
		}
		bound[produces] = dname
	}
	return bound
}

// xap_run is the DIRECT `[$xap:run]` lane: run assembly, and the runtime is
// live — including its §3.1.2 source pumps — the moment it returns. The caller
// holds the value, so there is nothing left for anyone else to wire.
fn xap_run(args []cx.Node, mut env MatchEnv) ?cx.Node {
	h := xap_run_composed(args, mut env, false, true)?
	return xap_stamp_runtime_closeable(h, mut env)
}

// xap_stamp_runtime_closeable gives an [xap-runtime] handle the closeable
// contract (#1727, #1772; xap.md §2.1, §4.7; code.md §8.10.7) —
// `[?with-open]`-able, never CXER0108 — whichever lane made it: `[$xap:run]`
// and a non-blocking `[$xap:host]` alike. The handle records the contract
// the way every closeable handle does (its declared on-close= plus the
// runtime's close-id); the close is xap_runtime_close. A refusal passes
// through unstamped.
fn xap_stamp_runtime_closeable(h cx.Node, mut env MatchEnv) cx.Node {
	if !h.is_element() || h.element().name != 'xap-runtime' {
		return h
	}
	rt_id := el_attr_str(h.element(), 'id').int()
	mut e := *h.element()
	e.attrs << mk_attr('on-close', 'xap/close')
	return bus_stamp_closeable(cx.mk_element(e), 'xap/close', fn [rt_id] () ! {
		xap_runtime_close(rt_id)!
	}, mut env)
}

// xap_runtime_live reports whether a runtime id names a registered runtime
// that is not closing — the §3.1.2 pumps' stop test (#1727).
fn xap_runtime_live(rt_id int) bool {
	reg := xap_reg()
	rt := reg.runtimes[rt_id] or { return false }
	return !rt.closing
}

// xap_runtime_close is the §4.7 close (#1727): idempotent — a runtime this
// process no longer holds, or one already closing, is a silent no-op. In
// order: (1) mark it closing, so every op from here answers CXER4859 and no
// new commit starts; (2) drain — the §3.1.2 pumps finish the batch they are
// folding (its acks land) and are joined; (3) flush the bound journal's
// derived side — wait out an in-flight checkpoint persist and write the final
// one when the fold moved past it, so a restart re-folds from where this
// runtime stopped (§3.1.1); (4) release the sibling handles the runtime
// OWNS — the source subscriptions' fabrics it opened, the journal binding's
// fabric, journal and checkpoint store when it opened them, the lazily-opened
// coordination fabric, its handler registrations and its authority store —
// and never a handle a caller passed in, though every SUBSCRIPTION a source
// binding opened on a caller's handle is the runtime's and is released
// (fabric_release_sub: on a remote handle the served tier's `unsubscribe`,
// fabric.md §13.1, RULED: UNSUB-1); (5) leave the registry. The close always
// runs to the end; a subscription the daemon would not release is then the
// close's error, never a silent leak.
fn xap_runtime_close(rt_id int) ! {
	mut reg := xap_reg()
	mut rt := reg.runtimes[rt_id] or { return }
	if rt.closing {
		return
	}
	rt.closing = true
	pump_subs := xap_stop_source_pumps(rt_id)
	// (3) the checkpoint persist runs off-thread (#604); a close waits it out
	// (bounded: a wedged store must not wedge the close) and then persists the
	// fold's last point synchronously.
	if rt.has_ckpt {
		mut waited := 0
		for rt.ckpt_inflight && waited < 30000 {
			time.sleep(5 * time.millisecond)
			waited += 5
		}
		if !rt.ckpt_inflight && rt.journal_seq > rt.ckpt_last {
			rt.ckpt_inflight = true
			xap_ckpt_persist_run(xap_ckpt_snap(rt))
		}
	}
	// (4) the siblings this runtime opened — and the subscriptions it opened
	// on a caller's handle, released one by one while the handle stays the
	// caller's (UNSUB-1; a fabric the runtime opened releases its own subs
	// when it closes).
	mut release_err := ''
	for ps in pump_subs {
		if ps.owns_fab {
			fabric_stdlib_builtin('fabric-close', [ps.fab]) or { cx.mk_null() }
		} else {
			fabric_release_sub(ps.sub) or {
				if release_err == '' {
					release_err = err.msg()
				}
			}
		}
	}
	if rt.has_journal_bind && rt.owns_journal_fab {
		fabric_stdlib_builtin('fabric-close', [rt.journal_fab]) or { cx.mk_null() }
	}
	if rt.has_journal_handle && rt.owns_journal {
		store.journal_stdlib_builtin('journal-close', [rt.journal_handle]) or { cx.mk_null() }
	}
	if rt.has_ckpt && rt.owns_ckpt {
		store.store_stdlib_builtin('store-close', [rt.ckpt_store]) or { cx.mk_null() }
	}
	if rt.has_coord_fab {
		fabric_stdlib_builtin('fabric-close', [rt.coord_fab]) or { cx.mk_null() }
		rt.has_coord_fab = false
	}
	for mut hd in rt.handlers {
		hd.active = false
	}
	if rt.authz != unsafe { nil } {
		rt.authz.is_open = false
	}
	// (5) the id is never reissued (next_id only grows), so a stale handle
	// can only ever meet CXER4859.
	reg.runtimes.delete(rt_id)
	if release_err != '' {
		return error('E_XAP: the runtime closed but a source subscription on a caller\'s fabric was not released: ${release_err}')
	}
}

// xap_run_composed is run assembly with the #994 boot-ordering contract made
// explicit for a COMPOSING caller ([$xap:host]).
//
// #994 — a composing layer keeps wiring the runtime AFTER assembly returns:
// [$xap:host] translates the deployment's roles ladder, governance grants and
// [host-auth] block into runtime dials only once it holds the handle. Source
// pumps that consume in that gap meet a PEP with no dials yet, and §3.1.2's
// deny path is skip-and-ack — a pre-seeded stream's first entries were lost on
// thread-start timing, silently and non-deterministically.
//
// So the ORDER is the fix, not a retry: with `defer_pumps` the subscriptions
// still OPEN here (a bad binding refuses at run assembly, never at first
// delivery — that contract is untouched) but no pump consumes until the caller
// calls xap_arm_source_pumps(id). A caller that takes the deferral OWES the
// runtime exactly one of:
//
//   xap_arm_source_pumps(id)     — authority is wired; consume from here on;
//   xap_abandon_source_pumps(id) — this boot failed; never consume.
//
// Nothing is acked before arming, so an abandoned boot leaves the group's
// committed offset where it was and the entries stay redeliverable to the next
// boot. The direct lane passes false and is byte-for-byte what it always was.
fn xap_run_composed(args []cx.Node, mut env MatchEnv, defer_pumps bool, enforce_grants bool) ?cx.Node {
	opts := if args.len > 0 { args[0] } else { cx.mk_empty_map() }
	mut reg := xap_reg()
	reg.next_id = reg.next_id + 1
	id := reg.next_id
	tenant := xap_map_get_str(opts, 'tenant')
	// §3.1 `resolver` run-option (#535): `:scripted` (default) or a CX
	// closure. The closure is captured NOW (#40 discipline — the sentinel's
	// scope table is gone by resolve time). An external LLM resolver handle
	// is spec'd but not yet a shipped surface — refuse it loudly rather
	// than accept-and-ignore.
	mut resolver_kind := 'scripted'
	mut resolver_cl := Closure{}
	mut has_resolver_cl := false
	mut scripted_comps := []string{}
	mut scripted_rules := []XapAffinity{}
	mut has_scripted := false
	if rv := map_get_node(opts, 'resolver') {
		if cl := resolve_closure(rv, env) {
			resolver_kind = 'closure'
			resolver_cl = cl
			has_resolver_cl = true
		} else if rv.is_element() && rv.element().name == 'scripted-resolver' {
			// a [$xap:resolver-default $rules] value — the scripted fold
			// runs over THESE rules instead of the registry declarations.
			for i, it in rv.element().items {
				a := xap_parse_affinity(it, i) or {
					return mk_err(xap_err_arg_invalid, 'E_XAP: run resolver: ${err.msg()}')
				}
				comp := if it.is_element() { it.element().attr('component') } else { '' }
				scripted_comps << comp
				scripted_rules << a
			}
			has_scripted = true
		} else {
			rname := xap_verb_name(rv)
			if rname != 'scripted' && rname != ':scripted' {
				return mk_err(xap_err_arg_invalid,
					'E_XAP: run {resolver: …} takes :scripted, a CX closure, or a [$xap:resolver-default …] value — an external resolver handle is not yet a shipped surface (xap.md §3.1/§3.6)')
			}
		}
	}
	// §8.2 — a composed [grammar …] (the §8 projection) may be pinned at run
	// creation; it becomes the runtime's control vocabulary and switches on §5
	// resolution + §6 N-COMPOSE-2 evaluation in the emit cascade.
	mut gram := cx.Element{}
	mut has_gram := false
	if gn := map_get_node(opts, 'grammar') {
		// a grammar option that is an [err] — a compose refusal handed straight
		// in — is the cause, and run answers it as-is rather than a shape
		// refusal that names neither the feature nor what is missing (xap.md
		// §3.1, gap-028; RULED: STREAM-1, GAPS-1).
		if is_err_value(gn) {
			return gn
		}
		g := xap_gc_grammar_arg(gn) or {
			return mk_err(xap_err_arg_invalid, 'E_XAP: run grammar must be a composed [grammar …] document (the §8 projection)')
		}
		gram = g
		has_gram = true
	}
	// gap-027 (cx-private#1814; RULED: STREAM-1, GAPS-1) — `roles:` binds principals
	// to the roles a grammar's grants name; the direct lane enforces them.
	mut grant_roles := map[string][]string{}
	if rv := map_get_node(opts, 'roles') {
		grant_roles = xap_parse_run_roles(rv) or {
			return mk_err(xap_err_arg_invalid, 'E_XAP: run roles: ' + err.msg())
		}
	}
	enforce := enforce_grants && has_gram && xap_grammar_governed(gram)
	// §4.2 (#865, R8.1–R8.3) — run assembly binds derivers to derived nouns.
	// The check is fail-closed and NOT first-failure on the unbound set: a
	// grammar whose derived nouns are not all produced refuses with every
	// unproduced noun named (CXER4875). Deriver bindings without a grammar
	// have nothing to bind against and refuse as an argument error.
	mut derivers := map[string]string{}
	if dv := map_get_node(opts, 'derivers') {
		if !has_gram {
			return mk_err(xap_err_arg_invalid,
				'E_XAP: run {derivers: …} needs {grammar: …} — a deriver binds a derived noun of the attached grammar (composition spec §4.2)')
		}
		derived := xap_grammar_derived_nouns(gram)
		derivers = xap_run_derivers(dv, derived) or {
			msg := err.msg()
			ecode := msg.all_before('|')
			return mk_err(ecode, msg.all_after('|'))
		}
	}
	if has_gram {
		derived := xap_grammar_derived_nouns(gram)
		mut unbound := []string{}
		for qn, _ in derived {
			if qn in derivers {
				continue
			}
			// §4.12 (#1305, RULED: 1308-CG-5) — a derived noun carrying a
			// [fold] is its OWN producer: it is served as a slice recomputed
			// from its sources on read, so "no bound deriver" is no longer a
			// missing producer. A [deriver] bound in the wiring still
			// OVERRIDES the fold (W7 unchanged — no grammar verb writes it).
			if ne := xap_gc_doc_noun(gram, qn) {
				if _ := xap_gc_child(ne, 'fold') {
					continue
				}
			}
			unbound << qn
		}
		if unbound.len > 0 {
			unbound.sort()
			return mk_err(xap_err_derived_unproduced,
				'E_XAP_DERIVED_UNPRODUCED: derived noun(s) with no bound deriver: ${unbound.join(', ')} — a derived noun without a producer is refused at run assembly, never silently empty (composition spec §4.2)')
		}
	}
	// The runtime owns a real authority store — the single PEP the cascade calls
	// (§2.2). authz lives in the same V module (stdlib_authz.v); the dial issues
	// real delegations into this store and emit decides against it.
	st := &AuthzStore{
		tenant:  tenant
		is_open: true
	}
	// #606: run-level log compaction — validated at run like a component's
	// reduce; absent = unbounded (today's behavior).
	mut lr_window := 0
	mut lr_cl := Closure{}
	mut has_lr := false
	if lv := map_get_node(opts, 'log-reduce') {
		w := xap_map_get_str(lv, 'window').int()
		if w < 1 {
			return mk_err(xap_err_arg_invalid,
				'E_XAP: run log-reduce needs window: ≥ 1 (xap.md §3.1)')
		}
		lfn := map_get_node(lv, 'fn') or {
			return mk_err(xap_err_arg_invalid,
				'E_XAP: run log-reduce needs fn: (the pure reducer — xap.md §3.1)')
		}
		lcl := resolve_closure(lfn, env) or {
			return mk_err(xap_err_arg_invalid,
				'E_XAP: run log-reduce fn: does not resolve to a callable')
		}
		lr_window = w
		lr_cl = lcl
		has_lr = true
	}
	// #1220 item 2 — the component set THIS runtime declared. ABSENT is not
	// the empty set spelled differently: a runtime that never wrote
	// `components:` has made no statement of vocabulary, and the refusal in
	// xap_emit_prepare reads `len > 0` to tell the two apart. Written the long
	// way because `or { cx.mk_null() }` makes the ABSENT case a ONE-element
	// list — xap_name_items names the null node — which turned every
	// componentless runtime into one that offers nothing and refused its own
	// verbs (measured: the whole §3.4 handler suite).
	mut rt_components := []string{}
	if cn := map_get_node(opts, 'components') {
		rt_components = xap_name_items(cn)
	}
	mut rt := &XapRuntime{
		id:     id
		tenant: tenant
		state:  map[string][]cx.Node{}
		summaries: map[string]cx.Node{}
		bind_seq: map[string]u64{}
		log_reduce_window: lr_window
		log_reduce_closure: lr_cl
		has_log_reduce: has_lr
		authz:  st
		grammar: gram
		has_grammar: has_gram
		enforce_grants: enforce
		grant_roles: grant_roles
		derivers: derivers
		resolver_kind: resolver_kind
		resolver_closure: resolver_cl
		has_resolver_closure: has_resolver_cl
		scripted_comps: scripted_comps
		scripted_rules: scripted_rules
		has_scripted_rules: has_scripted
		// #1220 item 2 — `components:` names the component set THIS runtime
		// carries. The field has existed since the struct did and was written
		// by nobody, so the option was declared and discarded exactly as
		// `handlers:` was before 1294-d. It is read by the verb-unknown refusal
		// in xap_emit_prepare and by nothing else: routing itself still reads
		// the process registry, which is what every existing caller depends on.
		// What it buys is SCOPE — that registry is process-global and shared by
		// every program in one host, so a refusal keyed on it would let one
		// runtime's component set decide another runtime's vocabulary. Measured:
		// keyed on the registry, the components an xap-compose.cxd case
		// registered made five xap-on.cxd cases in the same grader process
		// refuse a verb their own runtime never had components for.
		components: rt_components
	}
	// cx-platform-xap#28 — `surfaces:` is a declared run option (xap.md's run
	// table, §9's "first declared surface") that nothing read: GET /surface
	// answered the first registered component's view whatever the runtime
	// declared. Each entry is an [xap-surface …] ([$xap:surface]); any other
	// shape, or one naming no panel, refuses here rather than serving a
	// surface the runtime never declared.
	if sv := map_get_node(opts, 'surfaces') {
		for s in seq_element_leaves(sv) {
			if !s.is_element() || s.element().name != 'xap-surface' {
				return mk_err(xap_err_surface,
					'E_XAP_SURFACE_INVALID: run {surfaces: …} takes [\$xap:surface name panels] values; got ${render_canonical(s)}')
			}
			if xap_panels_of(s).len == 0 {
				return mk_err(xap_err_surface,
					'E_XAP_SURFACE_INVALID: surface "${el_attr_str(s.element(), 'name')}" declares no [\$xap:panel]')
			}
			rt.surfaces << s
		}
	}
	// #1497 (xap_schema_as_data.md §4/§5) — `bounds: {key: N}`, a deployment's
	// tightening of a declared ceiling. A ceiling may be lowered and never
	// raised (connector.md §4.6): xap_sad_bound takes the minimum.
	if bv := map_get_node(opts, 'bounds') {
		if !bv.is_map_node() {
			return mk_err(xap_err_arg_invalid, 'E_XAP: run option bounds must be a map of ceiling names to non-negative integers (xap_schema_as_data.md §5)')
		}
		for k in xap_map_key_images(bv) {
			raw := xap_map_get_str(bv, k)
			if raw == '' || !raw.bytes().all(it.is_digit()) {
				return mk_err(xap_err_arg_invalid, 'E_XAP: run option bounds.${k} must be a non-negative integer, got "${raw}" (xap_schema_as_data.md §5)')
			}
			rt.sad_bounds[k] = raw.i64()
		}
	}
	reg.runtimes[id] = rt
	// §3.1.1 (#582): the durable journal binding — resolve/open it NOW (a
	// bad binding refuses at run, never at first commit), then re-fold the
	// bound stream before returning: restart = re-fold, no PEP re-check.
	if jv := map_get_node(opts, 'journal') {
		jb := xap_open_journal_bind(jv, tenant) or {
			return mk_err(xap_err_arg_invalid, 'E_XAP: run journal binding: ${err.msg()}')
		}
		rt.journal_fab = jb.fab
		rt.journal_stream = jb.stream
		rt.journal_tenant = jb.tenant
		rt.journal_remote = jb.remote
		rt.has_journal_bind = true
		rt.journal_handle = jb.jrn
		rt.has_journal_handle = jb.has_jrn
		rt.ckpt_store = jb.ckpt_store
		rt.ckpt_every = jb.ckpt_every
		rt.has_ckpt = jb.has_ckpt
		rt.owns_journal_fab = jb.owns_fab
		rt.owns_journal = jb.owns_jrn
		rt.owns_ckpt = jb.owns_ckpt
		rt.rotate_every = jb.rotate_every
		rt.rotate_key = jb.rotate_key
		rt.journal_url = jb.journal_url
		rt.hot_from = jb.hot_from
		rt.hot_gen = jb.hot_gen
		if rerr := xap_replay_journal(mut rt, mut env) {
			return rerr
		}
		// #29 (§3.1.1 rule 2): the follow opens from the cursor the replay
		// left, and consumes once the runtime is armed (as the pumps do).
		if ferr := xap_start_follow(id, mut env) {
			return ferr
		}
	}
	// §3.1.2 (#583): event-source bindings — the runtime owns each fabric
	// subscription; a bad binding refuses at run. Pumps open after the
	// §3.1.1 re-fold so ingested deliveries land on the replayed state.
	if sv := map_get_node(opts, 'sources') {
		if serr := xap_start_source_pumps(id, seq_element_leaves(sv), tenant, mut env) {
			return serr
		}
	}
	// §4.5 (#1294, RULED: 1294-d) — `handlers:` is IMPLEMENTED. The option
	// was declared in the run-option table (xap.md:247) and in the prose above
	// it ("registers the components/surfaces/handlers in `opts`") and was read
	// by nothing at all, which is the same defect as the `on` stub one layer
	// out: a declared option the runtime discards.
	//
	// A registration here is exactly `[$xap:on]`'s: the entries are
	// `[subscription]`-producing pairs `[on PATTERN HANDLER]`, and each one
	// goes through `xap_on` so there is ONE registration path and one refusal
	// for a bad pattern. Wired LAST, after the journal replay and before the
	// source pumps arm, so a handler cannot fire for a replayed act it was
	// never registered for — replay rebuilds state, it does not re-run the
	// cascade — and cannot miss the first ingested delivery either.
	if hv := map_get_node(opts, 'handlers') {
		rtn := mk_elem('xap-runtime', [mk_attr('id', id.str()), mk_attr('tenant', tenant)],
			[])
		for h in seq_element_leaves(hv) {
			if !h.is_element() || h.element().name != 'on' || h.element().items.len < 2 {
				return mk_err(xap_err_arg_invalid,
					'E_XAP: run {handlers: …} takes [on PATTERN HANDLER] entries (§4.5) — one per registration, the same pattern and handler [\$xap:on] takes')
			}
			items := h.element().items
			// `sub`, not `reg`: this function's enclosing scope already binds
			// `reg` to the process-global component registry, and V refuses
			// the shadow (measured: `redefinition of \`reg\`` at lib-dev).
			sub := xap_on([rtn, items[0], items[1]], mut env) or {
				return mk_err(xap_err_arg_invalid, 'E_XAP: run {handlers: …} registration failed')
			}
			if sub.is_element() && is_err_value(sub) {
				return sub
			}
		}
	}
	// #994: opening a subscription and CONSUMING from it are two moments. The
	// direct lane closes the gap here — the caller holds the runtime and there
	// is no later wiring step — while a composing caller arms after its own.
	if !defer_pumps {
		xap_arm_source_pumps(id)
	}
	return mk_elem('xap-runtime', [mk_attr('id', id.str()), mk_attr('tenant', tenant)],
		[])
}

// XapJournalBind is the resolved §3.1.1 binding: an open fabric handle over
// the bound journal/stream (embedded for journal urls/handles, the served
// tier for xsp:// urls) — one publish/observe surface for both tiers.
struct XapJournalBind {
	fab    cx.Node
	stream string
	remote bool
	// The tenant the bound chain LIVES under: the binding's own `tenant:` when
	// it declares one, else the runtime's. The served-tier store-mismatch
	// check (RULED: 1271-c2) attaches the deployment store for THIS tenant —
	// measured 2026-09-09: attaching for the deployment tenant (`toy`) while
	// the chain was under the binding's (`acme`) reported a genesis head
	// against the fabric's seq=1 and refused the AGREEING deployment.
	tenant string
	// #1210 (RULED: HC-1): the `[journal …]` handle the embedded fabric is
	// composed over — carried out so the runtime can hand it on as
	// `$host/journal` without a second open (two writers on one local root
	// corrupt it — #628/#993). A served binding carries none here — the log
	// lives in the daemon — and the host attaches over the deployment's own
	// store instead (RULED: 1271-c1).
	jrn     cx.Node
	has_jrn bool
	// §3.1.1 fold checkpoints (#595): the derived-state store handle,
	// persist cadence, and presence flag.
	ckpt_store cx.Node
	ckpt_every u64
	has_ckpt   bool
	// cx-private#1837: journal rotation at a durable checkpoint (local
	// bindings only) and the hot window the binding opened.
	rotate_every u64
	rotate_key   string
	journal_url  string
	hot_from     u64
	hot_gen      int
	// #1727: which of the above the binding OPENED (and so the runtime owns)
	owns_fab  bool
	owns_jrn  bool
	owns_ckpt bool
}

// xap_int_node builds an int scalar node (map values for from/max opts).
fn xap_int_node(v i64) cx.Node {
	return cx.mk_int(v)
}

// xap_map_node builds a `{key: value}` map value from parallel key/value arrays.
fn xap_map_node(keys []string, vals []cx.Node) cx.Node {
	mut items := []cx.MapEntry{cap: keys.len}
	for i, k in keys {
		items << cx.mk_entry(k, vals[i])
	}
	return cx.mk_map(items)
}

// xap_fields_map builds a map value from ENTRY-SHAPED element nodes (`[key
// value]`) — the record fields a fold assembles out of an event's attributes
// and children. A non-element field carries no key and is dropped, exactly as
// the entry walk skipped it.
fn xap_fields_map(fields []cx.Node) cx.Node {
	mut entries := []cx.MapEntry{cap: fields.len}
	for f in fields {
		if !f.is_element() {
			continue
		}
		fe := f.element()
		mut v := if fe.items.len > 0 { fe.items[0] } else { cx.mk_null() }
		// cx-private#1803 item 5 (RULED: STREAM-1) — a text field's value is a
		// STRING, live and on replay alike: a bare word in a live intent and
		// every text a §3.1.1 replay re-reads from the journal's canonical form
		// arrive as body text, while a quoted live value arrives as a string, so
		// the same record answered a different kind before and after a restart.
		if v.is_text_node() {
			v = cx.mk_string(v.text_node().value)
		}
		entries << cx.mk_entry(fe.name, v)
	}
	return cx.mk_map(entries)
}

// xap_open_journal_bind resolves the §3.1.1 binding value: a {url, stream, …}
// map (xsp://→ the fabric served tier with the map as client opts; any other
// url → [$journal:open] under the runtime tenant), a live [$fabric:open …]
// handle, or a [$journal:open …] handle. stream defaults to "acts".
fn xap_open_journal_bind(jv cx.Node, tenant string) !XapJournalBind {
	if jv.is_map_node() {
		mut url := ''
		if u := map_get_node(jv, 'url') {
			url = xap_arg_name(u)
		}
		if url == '' {
			return error('binding map needs url: (a journal url, or an xsp:// daemon)')
		}
		mut stream := xap_map_get_str(jv, 'stream')
		if stream == '' {
			stream = 'acts'
		}
		mut bind_tenant := xap_map_get_str(jv, 'tenant')
		if bind_tenant == '' {
			bind_tenant = tenant
		}
		// §3.1.1 checkpoints (#595): open the derived-state store NOW —
		// a bad checkpoint binding refuses at run like the journal does.
		mut ckpt_store := cx.mk_element(cx.Element{})
		mut ckpt_every := u64(256)
		mut has_ckpt := false
		ckpt_url := xap_map_get_str(jv, 'checkpoint')
		if ckpt_url != '' {
			cs := store.store_stdlib_builtin('store-open', [bus_str(ckpt_url)]) or {
				return error('checkpoint store-open unavailable')
			}
			if is_err_value(cs) {
				return error('checkpoint store: ${xap_err_message(cs)}')
			}
			ckpt_store = cs
			has_ckpt = true
			ev := xap_map_get_str(jv, 'checkpoint-every')
			if ev != '' {
				n := ev.u64()
				if n == 0 {
					return error('checkpoint-every must be a positive int')
				}
				ckpt_every = n
			}
		}
		// cx-private#1837: `rotate-every: N` + `signing-key:` seal the local
		// chain at a durable checkpoint and move the hot window to a fresh
		// sibling store (journal-rotate, #640); the checkpoint store records
		// which window is hot, and boot opens that one.
		mut rotate_every := u64(0)
		rotate_key := xap_map_get_str(jv, 'signing-key')
		rv := xap_map_get_str(jv, 'rotate-every')
		if rv != '' {
			rotate_every = rv.u64()
			if rotate_every == 0 {
				return error('rotate-every must be a positive int')
			}
			if !has_ckpt {
				return error('rotate-every needs checkpoint: — the boot after a rotation starts from the checkpoint at its boundary')
			}
			if rotate_key == '' {
				return error('rotate-every needs signing-key: — a rotation seals history under a signed cover (journal.md §4.9)')
			}
			if !url.starts_with('file://') {
				return error('rotate-every rotates a file:// journal (a served xsp:// mount rotates on the daemon\'s [retention], fabric.md)')
			}
			if rotate_every < ckpt_every {
				return error('rotate-every (${rotate_every}) must be at least checkpoint-every (${ckpt_every})')
			}
		}
		mut open_url := url
		mut hot_from := u64(0)
		mut hot_gen := 0
		if rotate_every > 0 {
			if hp := xap_hot_read(ckpt_store, xap_hot_alias(bind_tenant, stream)) {
				open_url = hp.url
				hot_from = hp.from
				hot_gen = hp.gen
			}
		}
		if url.starts_with('xsp://') || url.starts_with('xsps://') {
			fab := fabric_stdlib_builtin('fabric-open', [bus_str(url), jv]) or {
				return error('fabric-open unavailable')
			}
			if is_err_value(fab) {
				return error(xap_err_message(fab))
			}
			return XapJournalBind{
				tenant:     bind_tenant
				fab:        fab
				stream:     stream
				remote:     true
				ckpt_store: ckpt_store
				ckpt_every: ckpt_every
				has_ckpt:   has_ckpt
				owns_fab:   true
				owns_ckpt:  has_ckpt
			}
		}
		// #29 (§3.1.1): `journal-opts:` is [$journal:open]'s opts — a replicated
		// group's group / group-voters / group-read, the client identity, the rest
		// of journal.md §3.1's table. A key the open does not know refuses here.
		mut jargs := [bus_str(open_url), bus_str(tenant)]
		if jo := map_get_node(jv, 'journal-opts') {
			if !jo.is_map_node() {
				return error('journal-opts must be a map (journal.md §3.1 opts)')
			}
			jargs << jo
		}
		jrn := store.journal_stdlib_builtin('journal-open', jargs) or {
			return error('journal-open unavailable')
		}
		if is_err_value(jrn) {
			return error(xap_err_message(jrn))
		}
		fab := fabric_stdlib_builtin('fabric-open', [jrn]) or {
			return error('fabric-open unavailable')
		}
		if is_err_value(fab) {
			return error(xap_err_message(fab))
		}
		return XapJournalBind{
				tenant:     bind_tenant
			fab:        fab
			stream:     stream
			remote:     false
			jrn:        jrn
			has_jrn:    true
			ckpt_store: ckpt_store
			ckpt_every: ckpt_every
			has_ckpt:   has_ckpt
			rotate_every: rotate_every
			rotate_key:   rotate_key
			journal_url:  url
			hot_from:     hot_from
			hot_gen:      hot_gen
			owns_fab:   true
			owns_jrn:   true
			owns_ckpt:  has_ckpt
		}
	}
	if jv.is_element() {
		if jv.element().name == 'fabric' || jv.element().name == 'fabric-remote' {
			remote := jv.element().name == 'fabric-remote'
			// #1210: an EMBEDDED fabric is composed over a journal handle and
			// carries it (fabric.md §6) — read it back rather than open a
			// second one. A remote session has none.
			mut jrn := cx.mk_element(cx.Element{})
			mut has_jrn := false
			if !remote {
				if id := fab_handle_of(jv, 'fabric') {
					if f := fabric_lookup(id) {
						jrn = f.journal_elem
						has_jrn = true
					}
				}
			}
			return XapJournalBind{
				tenant:     tenant
				fab:     jv
				stream:  'acts'
				remote:  remote
				jrn:     jrn
				has_jrn: has_jrn
			}
		}
		if jv.element().name == 'journal' {
			fab := fabric_stdlib_builtin('fabric-open', [jv]) or {
				return error('fabric-open unavailable')
			}
			if is_err_value(fab) {
				return error(xap_err_message(fab))
			}
			return XapJournalBind{
				tenant:     tenant
				fab:     fab
				stream:  'acts'
				remote:  false
				jrn:     jv
				has_jrn: true
				owns_fab: true // opened here over the caller's journal, which stays the caller's
			}
		}
	}
	return error('journal binding must be a {url, stream, …} map, a [\$fabric:open] handle, or a [\$journal:open] handle (xap.md §3.1.1)')
}

// xap_ckpt_alias is the checkpoint's store alias for one (tenant, stream).
fn xap_ckpt_alias(rt &XapRuntime) string {
	return 'xap-checkpoint-${rt.tenant}-${rt.journal_stream}'
}

// xap_ckpt_load seeds the fold from the persisted checkpoint and returns
// the seq it covers (0 = no usable checkpoint → the caller replays in
// full). A checkpoint is DERIVED state, never authority (§3.1.1): any
// missing/unreadable/unparseable checkpoint falls back silently to full
// replay — the stream is the source of truth.
fn xap_ckpt_load(mut rt XapRuntime) u64 {
	al := store.store_stdlib_builtin('store-get-alias', [rt.ckpt_store,
		bus_str(xap_ckpt_alias(rt))]) or { return 0 }
	if is_err_value(al) {
		return 0
	}
	href := xap_arg_name(al)
	if href == '' {
		return 0
	}
	doc := store.store_stdlib_builtin('store-get-doc', [rt.ckpt_store, bus_str(href)]) or {
		return 0
	}
	if is_err_value(doc) {
		return 0
	}
	text := xap_arg_name(doc)
	if text == '' {
		return 0
	}
	parsed := cx.parse(text) or { return 0 }
	for e in parsed.elements {
		if e.is_element() && e.element().name == 'checkpoint' {
			seq := e.element().attr('seq').u64()
			if seq == 0 {
				return 0
			}
			base_seq := rt.commit_seq
			mut max_seq := u64(0)
			for it in e.element().items {
				if it.is_element() && it.element().name == 'slice' {
					bind := it.element().attr('bind')
					if bind == '' {
						continue
					}
					// cx-private#1837: a compact slice seeds the detail lists
					// AND the materialized current, record for record.
					if it.element().attr('compact') == 'true' {
						for c in it.element().items {
							if !c.is_element() || c.element().name != 'cur' || c.element().items.len == 0 {
								continue
							}
							ce := c.element()
							link := if ce.items.len > 1 { ce.items[1] } else { cx.mk_element(cx.Element{}) }
							cseq := ce.attr('seq').u64()
							rt.commit_seq = if cseq > 0 { cseq - 1 } else { 0 }
							xap_state_append(mut rt, bind, ce.items[0], ce.attr('hash'), link, ce.attr('verb'))
							if cseq > max_seq {
								max_seq = cseq
							}
						}
						rt.commit_seq = base_seq
						continue
					}
					mut recs := []cx.Node{}
					for r in it.element().items {
						// #606: the leading [summary …] child restores the
						// compacted-fold summary, not a detail record.
						if r.is_element() && r.element().name == 'summary' && r.element().items.len > 0 {
							rt.summaries[bind] = r.element().items[0]
							continue
						}
						recs << r
					}
					rt.state[bind] = recs
					// an older checkpoint carries detail records: the current
					// state is their merge, built the way commits build it.
					for r in recs {
						xap_current_advance(mut rt, bind, r, 0, '', cx.mk_element(cx.Element{}), '')
					}
				}
			}
			rt.journal_seq = seq
			rt.ckpt_last = seq
			if max_seq > rt.commit_seq {
				rt.commit_seq = max_seq
			}
			rt.commit_seq++
			return seq
		}
	}
	return 0
}

// XapCkptSnap is one checkpoint's frozen input: the slices are cloned on
// the commit path (cheap — record-pointer copies), everything expensive
// (canonical serialization, store writes) runs off-thread (#604).
struct XapCkptSnap {
	rt_id  int
	seq    u64
	stream string
	alias  string
	store  cx.Node
	slices []cx.Node
}

// xap_ckpt_maybe_persist SNAPSHOTS the fold and dispatches the persist when
// ckpt_every committed events have landed since the last one. The commit
// path never pays the store I/O (#604): one persist in flight per runtime
// (a cadence point that finds one running simply retries at the next), and
// a failed/interrupted persist never fails the commit it trails — the
// put-doc-then-alias order means the alias ALWAYS names a complete
// checkpoint (worst case: the previous one; the stream stays authoritative,
// §3.1.1).
fn xap_ckpt_maybe_persist(mut rt XapRuntime) {
	xap_rotate_maybe(mut rt)
	if !rt.has_ckpt || rt.journal_seq == 0 || rt.journal_seq - rt.ckpt_last < rt.ckpt_every {
		return
	}
	if rt.ckpt_inflight {
		return
	}
	rt.ckpt_inflight = true
	xap_ckpt_persist_dispatch(xap_ckpt_snap(rt))
	// cx-private#1837 (xap.md §3.1.2 item 3): the checkpoint is the anchor —
	// a materialized noun keeps its current records from here, not the
	// versions they superseded (the journal keeps those).
	xap_compact_current(mut rt)
}

// xap_ckpt_snap freezes the fold into one checkpoint snapshot — the cadence
// point dispatches it off-thread, a closing runtime persists it inline (#1727).
fn xap_ckpt_snap(rt &XapRuntime) XapCkptSnap {
	mut slices := []cx.Node{}
	for bind, recs in rt.state {
		// cx-private#1837 (xap.md §3.1.2): a materialized noun persists its
		// current records — one per identity, each with its last commit's
		// seq/address/linkage/verb — not the history they merged.
		if cur := rt.current[bind] {
			if bind !in rt.summaries {
				mut citems := []cx.Node{cap: cur.len}
				for c in cur {
					mut kids := [c.rec]
					if c.link.is_element() && c.link.element().name != '' {
						kids << c.link
					}
					citems << cx.mk_element(cx.Element{
						name:  'cur'
						attrs: [
							cx.Attribute{ name: 'seq', value: cx.sv_of(c.seq.str()) },
							cx.Attribute{ name: 'hash', value: cx.sv_of(c.hash) },
							cx.Attribute{ name: 'verb', value: cx.sv_of(c.verb) },
						]
						items: kids
					})
				}
				slices << cx.mk_element(cx.Element{
					name:  'slice'
					attrs: [cx.Attribute{ name: 'bind', value: cx.sv_of(bind) },
						cx.Attribute{ name: 'compact', value: cx.sv_of('true') }]
					items: citems
				})
				continue
			}
		}
		mut items := []cx.Node{}
		// #606: the checkpoint IS the compacted fold — the summary record
		// rides as the slice's leading [summary …] child.
		if sm := rt.summaries[bind] {
			items << cx.mk_element(cx.Element{
				name:  'summary'
				items: [sm]
			})
		}
		items << recs.clone()
		slices << cx.mk_element(cx.Element{
			name:  'slice'
			attrs: [cx.Attribute{ name: 'bind', value: cx.sv_of(bind) }]
			items: items
		})
	}
	return XapCkptSnap{
		rt_id:  rt.id
		seq:    rt.journal_seq
		stream: rt.journal_stream
		alias:  xap_ckpt_alias(rt)
		store:  rt.ckpt_store
		slices: slices
	}
}

// xap_ckpt_done clears the in-flight flag and (on success) advances the
// cadence watermark.
fn xap_ckpt_done(rt_id int, seq u64, ok bool) {
	reg := xap_reg()
	mut rt := reg.runtimes[rt_id] or { return }
	if ok {
		rt.ckpt_last = seq
	}
	rt.ckpt_inflight = false
}

// xap_ckpt_persist_run is the store I/O for one snapshot — off the commit
// path on native targets (#604). Serialize → put-doc → set-alias, in that
// order, so an interrupted persist always leaves the previous complete
// checkpoint aliased. Best-effort per §3.1.1: failures are loud on stderr
// and retried at the next cadence point.
fn xap_ckpt_persist_run(snap XapCkptSnap) {
	doc := cx.Element{
		name:  'checkpoint'
		attrs: [
			cx.Attribute{ name: 'stream', value: cx.sv_of(snap.stream) },
			cx.Attribute{ name: 'seq', value: cx.sv_of(snap.seq.str()) },
		]
		items: snap.slices
	}
	put := store.store_stdlib_builtin('store-put-doc', [snap.store,
		bus_str(render_canonical(cx.mk_element(doc)))]) or {
		eprintln('cx-xap: checkpoint put-doc unavailable (stream "${snap.stream}")')
		xap_ckpt_done(snap.rt_id, snap.seq, false)
		return
	}
	if is_err_value(put) {
		eprintln('cx-xap: checkpoint persist failed: ${xap_err_message(put)}')
		xap_ckpt_done(snap.rt_id, snap.seq, false)
		return
	}
	href := xap_arg_name(put)
	sa := store.store_stdlib_builtin('store-set-alias', [snap.store,
		bus_str(snap.alias), bus_str(href)]) or {
		eprintln('cx-xap: checkpoint set-alias unavailable (stream "${snap.stream}")')
		xap_ckpt_done(snap.rt_id, snap.seq, false)
		return
	}
	if is_err_value(sa) {
		eprintln('cx-xap: checkpoint alias failed: ${xap_err_message(sa)}')
		xap_ckpt_done(snap.rt_id, snap.seq, false)
		return
	}
	xap_ckpt_done(snap.rt_id, snap.seq, true)
}

// ── cx-private#1837: journal rotation at a durable checkpoint ─────────────
//
// A local binding with `rotate-every: N` keeps its hot window bounded: once
// a DURABLE checkpoint (ckpt_last — advanced only after its alias landed)
// lies N or more committed events past the window's start, the runtime
// rotates the journal at that checkpoint's seq (journal-rotate, #640:
// streams=all, the boundary sealed under a cover signed with the binding's
// signing-key, the tail past it copied into a fresh sibling store whose
// segment index names every sealed predecessor), records the new window in
// the checkpoint store, and swaps its fabric onto it. The source store is
// never mutated (rotation is copy-then-swap), so a crash before the pointer
// lands leaves the old window whole and current. Boot reads the pointer and
// opens the window it names; the checkpoint at its boundary seeds the fold.

struct XapHotPointer {
	url  string
	from u64
	gen  int
}

fn xap_hot_alias(tenant string, stream string) string {
	return 'xap-journal-hot-${tenant}-${stream}'
}

// xap_hot_read answers the binding's recorded hot window, if any.
fn xap_hot_read(ckpt_store cx.Node, alias string) ?XapHotPointer {
	al := store.store_stdlib_builtin('store-get-alias', [ckpt_store, bus_str(alias)]) or {
		return none
	}
	if is_err_value(al) {
		return none
	}
	href := xap_arg_name(al)
	if href == '' {
		return none
	}
	doc := store.store_stdlib_builtin('store-get-doc', [ckpt_store, bus_str(href)]) or {
		return none
	}
	if is_err_value(doc) {
		return none
	}
	parsed := cx.parse(xap_arg_name(doc)) or { return none }
	for e in parsed.elements {
		if e.is_element() && e.element().name == 'journal-hot' {
			u := e.element().attr('url')
			if u == '' {
				return none
			}
			return XapHotPointer{
				url:  u
				from: e.element().attr('from').u64()
				gen:  e.element().attr('gen').int()
			}
		}
	}
	return none
}

// xap_rotate_maybe rotates the bound journal when a durable checkpoint lies
// rotate_every committed events past the hot window's start. Best-effort
// like the checkpoint it rides: a failed rotation is loud on stderr, leaves
// the current window bound, and is retried at the next cadence point — it
// never fails the commit that reached it.
fn xap_rotate_maybe(mut rt XapRuntime) {
	if rt.rotate_every == 0 || !rt.has_ckpt || rt.ckpt_inflight || !rt.has_journal_handle
		|| !rt.owns_journal || !rt.owns_journal_fab {
		return
	}
	boundary := rt.ckpt_last
	if boundary <= rt.hot_from || boundary - rt.hot_from < rt.rotate_every
		|| rt.journal_seq < boundary {
		// (journal_seq is the stream head this runtime last committed at;
		// the window keeps the commits past the boundary.)
		return
	}
	gen := rt.hot_gen + 1
	target := '${rt.journal_url}.hot-${gen:06}-${time.now().unix_nano()}'
	opts := xap_map_node(['streams', 'keep-n', 'target', 'signing-key'], [bus_str('all'),
		xap_int_node(i64(rt.journal_seq - boundary)), bus_str(target), bus_str(rt.rotate_key)])
	res := store.journal_stdlib_builtin('journal-rotate', [rt.journal_handle, opts]) or {
		eprintln('cx-xap: journal rotation unavailable (stream "${rt.journal_stream}")')
		return
	}
	if is_err_value(res) || !res.is_element() || res.element().name != 'rotated'
		|| res.element().items.len == 0 {
		eprintln('cx-xap: journal rotation at seq ${boundary} failed: ${xap_err_message(res)}')
		return
	}
	nj := res.element().items[0]
	nf := fabric_stdlib_builtin('fabric-open', [nj]) or {
		store.journal_stdlib_builtin('journal-close', [nj]) or { cx.mk_null() }
		eprintln('cx-xap: journal rotation: fabric-open over the new window unavailable')
		return
	}
	if is_err_value(nf) {
		store.journal_stdlib_builtin('journal-close', [nj]) or { cx.mk_null() }
		eprintln('cx-xap: journal rotation: fabric-open over the new window failed: ${xap_err_message(nf)}')
		return
	}
	// the pointer lands before the swap: until it does, a restart opens the
	// old window, which is whole (rotation never mutates its source).
	ptr := cx.Element{
		name:  'journal-hot'
		attrs: [
			cx.Attribute{ name: 'url', value: cx.sv_of(target) },
			cx.Attribute{ name: 'from', value: cx.sv_of(boundary.str()) },
			cx.Attribute{ name: 'gen', value: cx.sv_of(gen.str()) },
		]
	}
	mut landed := false
	put := store.store_stdlib_builtin('store-put-doc', [rt.ckpt_store,
		bus_str(render_canonical(cx.mk_element(ptr)))]) or { cx.mk_null() }
	href := if is_err_value(put) { '' } else { xap_arg_name(put) }
	if href != '' {
		if sa := store.store_stdlib_builtin('store-set-alias', [rt.ckpt_store,
			bus_str(xap_hot_alias(rt.journal_tenant, rt.journal_stream)), bus_str(href)])
		{
			landed = !is_err_value(sa)
		}
	}
	if !landed {
		fabric_stdlib_builtin('fabric-close', [nf]) or { cx.mk_null() }
		store.journal_stdlib_builtin('journal-close', [nj]) or { cx.mk_null() }
		eprintln('cx-xap: journal rotation: the hot-window pointer did not land; the old window stays bound')
		return
	}
	fabric_stdlib_builtin('fabric-close', [rt.journal_fab]) or { cx.mk_null() }
	store.journal_stdlib_builtin('journal-close', [rt.journal_handle]) or { cx.mk_null() }
	rt.journal_fab = nf
	rt.journal_handle = nj
	rt.hot_from = boundary
	rt.hot_gen = gen
}

// xap_replay_journal re-folds the bound stream — from the start, or from
// the checkpoint's suffix when one loads (§3.1.1 #595). Committed facts
// fold with no PEP re-check and no re-append. Returns the CXER4860 err
// VALUE on a replay fault.
fn xap_replay_journal(mut rt XapRuntime, mut env MatchEnv) ?cx.Node {
	mut from := u64(0)
	if rt.has_ckpt {
		from = xap_ckpt_load(mut rt)
	}
	// cx-private#1837: a rotated binding's hot window starts after hot_from;
	// everything at or below it is sealed history the checkpoint at that
	// boundary stands for. A checkpoint that does not reach it cannot seed
	// the fold — refuse loudly rather than boot a state missing commits.
	if rt.hot_from > 0 && from < rt.hot_from {
		return mk_err(xap_err_cascade_fault, 'E_XAP_CASCADE_FAULT: journal replay: the hot window starts after seq ${rt.hot_from} (rotated) but the checkpoint covers seq ${from} — restore the checkpoint store, or replay the sealed segments the hot store\'s segment index names')
	}
	// An ungrouped observe reads from the stream head on both tiers —
	// replay from seq 1 is the durable plane's default; a loaded
	// checkpoint replays only the suffix (from seq+1).
	mut obs_args := [rt.journal_fab, bus_str(rt.journal_stream),
		bus_str('event')]
	if from > 0 {
		obs_args << xap_map_node(['from'], [xap_int_node(i64(from + 1))])
	}
	sub := fabric_stdlib_builtin_env('fabric-observe', obs_args, mut env) or {
		// #762: observe answers on the env-aware chain (the subscription
		// is closeable — the stamp needs the program registry).
		return mk_err(xap_err_cascade_fault, 'E_XAP_CASCADE_FAULT: journal replay observe unavailable')
	}
	if is_err_value(sub) {
		return mk_err(xap_err_cascade_fault, 'E_XAP_CASCADE_FAULT: journal replay: ${xap_err_message(sub)}')
	}
	// #605: the sub reply carries the stream's head seq — replay ends
	// exactly at the head instead of probing for an empty batch (which on
	// the remote tier costs one full receive deadline). head == 0 means
	// the stream is empty (nothing to replay at all); a daemon that
	// predates the attr yields head == 0 with a NON-empty stream, so the
	// empty-batch probe below remains the fallback.
	mut head := u64(0)
	if sub.is_element() {
		head = sub.element().attr('head').u64()
	}
	// RULED: 1271-c2 — the boot check needs this number after replay returns,
	// and this is the only place it is ever read off the wire.
	rt.journal_bound_head = head
	if head > 0 && rt.journal_seq >= head {
		// the checkpoint already covers the head — zero receives needed.
		xap_ckpt_maybe_persist(mut rt)
		return none
	}
	for {
		// #762: the module verb is retired — the contract arm IS the scan
		// (one turn per batch, max 64 within a 500ms remote deadline).
		batch := fab_sub_contract_receive(sub, 64, 500, mut env)
		if batch.is_element() && is_err_value(batch) {
			return mk_err(xap_err_cascade_fault, 'E_XAP_CASCADE_FAULT: journal replay: ${xap_err_message(batch)}')
		}
		entries := seq_element_leaves(batch)
		if entries.len == 0 {
			break
		}
		for en in entries {
			if en.is_element() && en.element().name == 'entry' {
				// [entry seq=… [event <published envelope>]] — the journal's
				// wrapper holds the envelope this runtime committed.
				eseq := en.element().attr('seq').u64()
				// §8.2a (#1310, RULED: 1310-a) — replay READS the address off
				// the entry it is folding, so a §3.1.1 boot replay rebuilds
				// the same addresses the live path recorded. Without this the
				// taxonomy would silently stop applying across a restart —
				// the boot-replay no-op the ruling rejected.
				ehash := en.element().attr('hash')
				for it in en.element().items {
					if it.is_element() && it.element().name == 'event' && it.element().items.len > 0 {
						xap_fold_committed(mut rt, it.element().items[0], ehash, mut env)
						if eseq > rt.journal_seq {
							rt.journal_seq = eseq
						}
						break
					}
				}
			}
		}
		// #605: stop exactly at the advertised head — no tail probe. (A
		// foreign entry past our matches keeps journal_seq below head; the
		// empty-batch break above stays as the safety net.)
		if head > 0 && rt.journal_seq >= head {
			break
		}
	}
	// #29 (§3.1.1): the cursor is the head this replay read through — the
	// entries above the last folded one and at or below the head are other
	// shapes, which move the cursor and fold nothing.
	if head > rt.journal_seq {
		rt.journal_seq = head
	}
	// the replayed fold may already be a cadence past the last checkpoint.
	xap_ckpt_maybe_persist(mut rt)
	return none
}

// xap_absence is the empty node-set — the seed a §5 reducer's first
// application receives (its own [?else] handles it).
fn xap_absence() cx.Node {
	return cx.mk_element(cx.Element{
		name: '__cx_seq__'
	})
}

// xap_reduce_component_for returns the registered component (with a
// declared §5 reduce) whose bind is `bind`, if any.
fn xap_reduce_component_for(bind string) ?XapComponent {
	reg := xap_reg()
	for _, c in reg.components {
		if c.bind == bind && c.has_reduce {
			return c
		}
	}
	return none
}

// xap_slice_reduce applies a component's §5 fold-side compaction (#606):
// when the bind slice exceeds `window` detail records, the OLDEST evict
// through the pure reducer into the slice's single summary record. A
// failing reducer is loud (a [reduce-failed …] event in the log) and
// FAIL-OPEN: the slice keeps its uncompacted records — compaction never
// loses data by failing.
fn xap_slice_reduce(mut rt XapRuntime, bind string, mut env MatchEnv) {
	c := xap_reduce_component_for(bind) or { return }
	recs := rt.state[bind] or { return }
	if recs.len <= c.reduce_window {
		return
	}
	overflow := recs[..recs.len - c.reduce_window]
	mut summary := rt.summaries[bind] or { xap_absence() }
	for rec in overflow {
		nxt := invoke_closure(c.reduce_closure, [summary, rec], mut env) or {
			rt.log << mk_elem('reduce-failed', [
				mk_attr('component', c.name),
				mk_attr('bind', bind),
			], [err_to_node(err)])
			return
		}
		if nxt.is_element() && is_err_value(nxt) {
			rt.log << mk_elem('reduce-failed', [
				mk_attr('component', c.name),
				mk_attr('bind', bind),
			], [nxt])
			return
		}
		summary = nxt
	}
	rt.summaries[bind] = summary
	rt.state[bind] = recs[recs.len - c.reduce_window..].clone()
	// §4.7 (#1306) — the seq list is kept in lockstep: a compaction that drops
	// detail records drops their seqs with them, so an `at-seq` read over a
	// compacted slice answers about the records that are still there rather
	// than about an index that no longer means anything.
	seqs := rt.state_seq[bind] or { []u64{} }
	if seqs.len >= c.reduce_window {
		rt.state_seq[bind] = seqs[seqs.len - c.reduce_window..].clone()
	}
	// §8.2a (#1310) — the address and linkage lists trim with the seqs, for
	// the same reason: a correction naming a record compaction has already
	// folded away has nothing to drop, and the journal read stays the
	// authority for corrected history below the window.
	hashes := rt.state_hash[bind] or { []string{} }
	if hashes.len >= c.reduce_window {
		rt.state_hash[bind] = hashes[hashes.len - c.reduce_window..].clone()
	}
	links := rt.state_link[bind] or { []cx.Node{} }
	if links.len >= c.reduce_window {
		rt.state_link[bind] = links[links.len - c.reduce_window..].clone()
	}
	verbs := rt.state_verb[bind] or { []string{} }
	if verbs.len >= c.reduce_window {
		rt.state_verb[bind] = verbs[verbs.len - c.reduce_window..].clone()
	}
}

// xap_state_append is the ONE place a record enters a slice: the record and
// the commit seq it will carry, appended together (§4.7). The seq is
// `commit_seq + 1` because the counter advances AFTER the fold — this record
// belongs to the commit that is happening, not to the one before it.
fn xap_state_append(mut rt XapRuntime, bind string, rec cx.Node, hash string, link cx.Node, verb string) {
	// read-modify-write rather than `rt.state[k] << v`: the compact Node
	// carries pointers, and V refuses an in-place map-value append for a
	// pointer-bearing value type under -prod.
	mut slice := rt.state[bind] or { []cx.Node{} }
	slice << rec
	rt.state[bind] = slice
	mut seqs := rt.state_seq[bind] or { []u64{} }
	seqs << rt.commit_seq + 1
	rt.state_seq[bind] = seqs
	// §8.2a (#1310) — the address and the linkage enter WITH the record, so
	// the three lists can never drift out of lockstep.
	mut hashes := rt.state_hash[bind] or { []string{} }
	hashes << hash
	rt.state_hash[bind] = hashes
	mut links := rt.state_link[bind] or { []cx.Node{} }
	links << link
	rt.state_link[bind] = links
	mut verbs := rt.state_verb[bind] or { []string{} }
	verbs << verb
	rt.state_verb[bind] = verbs
	xap_current_advance(mut rt, bind, rec, rt.commit_seq + 1, hash, link, verb)
}

// xap_ident_field answers the identity field of the noun a bind folds, ''
// when the bind is not materialized (cx-private#1837): no grammar, a noun
// that declares no identity=, or a component with a declared §5 reduce —
// whose read keeps composing summary + detail and merging that view.
fn xap_ident_field(mut rt XapRuntime, bind string) string {
	if f := rt.ident_of[bind] {
		return f
	}
	mut f := ''
	if rt.has_grammar {
		if ne := xap_gc_noun_named(rt.grammar, xap_bind_root(bind)) {
			f = el_attr_str(ne, 'identity')
		}
	}
	if f != '' {
		if _ := xap_reduce_component_for(bind) {
			f = ''
		}
	}
	rt.ident_of[bind] = f
	return f
}

// xap_current_advance folds one appended record into the bind's
// materialized current state (cx-private#1837, xap.md §3.1.2): a record
// whose identity value is already current merges into that record — later
// fields win, new fields append, the position is the first record's — and
// any other record (a new identity, no identity value, not a map) takes the
// next position. Exactly xap_merge_by_identity over the appended records, one
// commit at a time.
fn xap_current_advance(mut rt XapRuntime, bind string, rec cx.Node, seq u64, hash string, link cx.Node, verb string) {
	ident := xap_ident_field(mut rt, bind)
	if ident == '' {
		return
	}
	mut cur := rt.current[bind] or { []XapCur{} }
	mut key := ''
	if rec.is_map_node() {
		if idv := map_get_node(rec, ident) {
			key = bind + '\n' + xap_arg_name(idv)
		}
	}
	if key != '' {
		if i := rt.current_at[key] {
			cur[i] = XapCur{
				rec:  xap_merge_fields(cur[i].rec, rec)
				seq:  seq
				hash: hash
				link: link
				verb: verb
			}
			rt.current[bind] = cur
			return
		}
		rt.current_at[key] = cur.len
	}
	cur << XapCur{
		rec:  rec
		seq:  seq
		hash: hash
		link: link
		verb: verb
	}
	rt.current[bind] = cur
}

// xap_merge_fields merges `rec`'s fields over `prior`'s, field by field: a
// key both carry takes rec's value in prior's position, a key only rec
// carries is appended — the merge xap_merge_by_identity applies.
fn xap_merge_fields(prior cx.Node, rec cx.Node) cx.Node {
	mut merged := prior.map_node().entries().clone()
	for e in rec.map_node().entries() {
		mut replaced := false
		for j, p in merged {
			if p.key_str() == e.key_str() {
				merged[j] = e
				replaced = true
				break
			}
		}
		if !replaced {
			merged << e
		}
	}
	return cx.mk_map(merged)
}

// xap_compact_current replaces a materialized bind's detail history with its
// current records, each with its last commit's bookkeeping (cx-private#1837,
// xap.md §3.1.2 item 3): what a checkpoint persists, so the running runtime
// holds what a reboot from that checkpoint would. Superseded versions stay in
// the journal, the authority; nothing here touches it.
fn xap_compact_current(mut rt XapRuntime) {
	for bind, cur in rt.current {
		if bind in rt.summaries {
			continue
		}
		mut recs := []cx.Node{cap: cur.len}
		mut seqs := []u64{cap: cur.len}
		mut hashes := []string{cap: cur.len}
		mut links := []cx.Node{cap: cur.len}
		mut verbs := []string{cap: cur.len}
		for c in cur {
			recs << c.rec
			seqs << c.seq
			hashes << c.hash
			links << c.link
			verbs << c.verb
		}
		rt.state[bind] = recs
		rt.state_seq[bind] = seqs
		rt.state_hash[bind] = hashes
		rt.state_link[bind] = links
		rt.state_verb[bind] = verbs
	}
}

// xap_slice_view composes what every slice READ observes (#606): the
// summary record (when compaction has produced one) followed by the
// most-recent detail records. Without a declared reduce this is exactly
// the complete fold (today's behavior).
fn xap_slice_view(rt &XapRuntime, bind string) []cx.Node {
	// #29: a decision that reads a slice read the fold (xap_emit_decide).
	xap_decide_read_fold = 1
	mut out := []cx.Node{}
	if s := rt.summaries[bind] {
		out << s
	}
	out << (rt.state[bind] or { []cx.Node{} })
	return out
}

// xap_log_append is the ONE append point for the in-process log — it
// applies the run-level log-reduce (#606) exactly as xap_slice_reduce
// compacts a slice. Absent log-reduce: plain append (today).
fn xap_log_append(mut rt XapRuntime, ev cx.Node, mut env MatchEnv) {
	rt.log << ev
	if !rt.has_log_reduce || rt.log.len <= rt.log_reduce_window {
		return
	}
	overflow := rt.log[..rt.log.len - rt.log_reduce_window]
	mut summary := if rt.has_log_summary { rt.log_summary } else { xap_absence() }
	for rec in overflow {
		nxt := invoke_closure(rt.log_reduce_closure, [summary, rec], mut env) or {
			// loud + fail-open, mirroring xap_slice_reduce: eprintln (the
			// log itself is what failed to compact — appending a failure
			// event would recurse into the same reducer).
			eprintln('cx-xap: log-reduce failed (window ${rt.log_reduce_window}): ${err.msg()}')
			return
		}
		if nxt.is_element() && is_err_value(nxt) {
			eprintln('cx-xap: log-reduce refused: ${xap_err_message(nxt)}')
			return
		}
		summary = nxt
	}
	rt.log_summary = summary
	rt.has_log_summary = true
	rt.log = rt.log[rt.log.len - rt.log_reduce_window..].clone()
}

// xap_log_view composes what log READERS observe (#606): the log summary
// (when compaction has produced one) followed by the most-recent events.
fn xap_log_view(rt &XapRuntime) []cx.Node {
	mut out := []cx.Node{}
	if rt.has_log_summary {
		out << rt.log_summary
	}
	out << rt.log
	return out
}

// xap_fold_committed folds ONE committed envelope ([event actor=…? [intent]],
// or a bare intent) into the runtime — the shared fold for live commits and
// §3.1.1 boot replay. Mirrors the in-process journal (rt.log) and the state
// slice; no PEP, no append: committed facts fold, period. env carries the
// evaluator for the §5/#606 reducers.
// xap_supersedes_split partitions an intent's children into the record's
// FIELDS and its §2.9 correction linkage (#1310, RULED: 1310-a). A
// [supersedes hash= relation=] child is bookkeeping the vocabulary never
// declared, so it is kept beside the slice rather than folded into the
// record — where it used to land as a degenerate `supersedes: null` with
// both attributes discarded. The first linkage wins; a second is left in the
// fields, where the read's own refusal will not see it (the journal reads
// one linkage per event too).
fn xap_supersedes_split(children []cx.Node) ([]cx.Node, cx.Node) {
	mut fields := []cx.Node{cap: children.len}
	mut link := cx.mk_element(cx.Element{})
	mut have := false
	for it in children {
		if !have && it.is_element() && it.element().name == 'supersedes' {
			link = it
			have = true
			continue
		}
		fields << it
	}
	return fields, link
}

// xap_commit_bind is THE route a committed intent folds to — the §4.9 item 2
// three-step resolution, factored out of the fold so the EMIT side that
// derives the journal's validity vocabulary from the noun's `axis=` fields
// (#1310, RULED: 1310-d) and the fold that writes the record can never
// disagree about WHICH noun. They resolved it independently before; a silent
// disagreement there stamps no valid-from and answers the wrong extent, which
// is the very two-reads-disagree defect this landing closes.
// xap_validity_attr derives ONE half of the journal's reserved validity
// vocabulary from the noun's own `axis=` field (§4.7, #1310 RULED: 1310-d).
// The journal reads `valid-from=`/`valid-to=` as ATTRIBUTES off the payload
// (jrn_vt_bounds); xap reads the axis FIELDS off the record
// (xap_axis_bounds). Deriving the first from the second is what makes
// [$journal:temporal-slice] and [$xap:state] answer the same set, instead of
// the journal finding no validity vocabulary anywhere and answering over
// facts that are not yet valid.
//
// A field written with NO value is carried as a NULL attribute rather than
// omitted: xap_axis_bounds REFUSES a null carrier, while an omitted attribute
// reads as the open end one layer down — omitting it would make the two reads
// disagree in exactly the direction this landing closes. An EMPTY carrier is
// how an absent field reaches the payload and stays the open end on both
// sides, so it is not stamped.
fn xap_validity_attr(intent cx.Node, fname string, aname string) ?cx.Attribute {
	if fname == '' {
		return none
	}
	fv := xap_intent_field(intent, fname) or { return none }
	if fv.is_null() {
		return cx.Attribute{
			name:  aname
			value: cx.sv_null()
		}
	}
	s := xap_arg_name(fv)
	if s == '' {
		return none
	}
	return mk_attr(aname, s)
}

// xap_intent_hoist_linkage lifts the §2.9 correction linkage OUT of the
// intent so the durable envelope carries it as a DIRECT child (#1310, RULED:
// 1310-d point 1). jrn_temporal_project's pass 1 scans the PAYLOAD's own
// children for [supersedes hash= relation=], and the payload is the envelope
// — a linkage left inside the intent sits one level too deep and the
// journal's collapse never sees it, which is measured: the same chain read
// through [$journal:temporal-slice] applied no correction at all.
//
// Returns (intent-without-the-linkage, linkage, hoisted). The FIRST linkage
// wins, matching xap_supersedes_split and the journal, which both read one
// linkage per event; a second stays among the fields where it always was.
fn xap_intent_hoist_linkage(intent cx.Node) (cx.Node, cx.Node, bool) {
	mut link := cx.mk_element(cx.Element{})
	if !intent.is_element() {
		return intent, link, false
	}
	e := intent.element()
	mut items := []cx.Node{cap: e.items.len}
	mut have := false
	for it in e.items {
		if !have && it.is_element() && it.element().name == 'supersedes' {
			link = it
			have = true
			continue
		}
		items << it
	}
	if !have {
		return intent, link, false
	}
	return cx.mk_element(cx.Element{
		name:  e.name
		attrs: e.attrs
		items: items
	}), link, true
}

fn xap_commit_bind(rt &XapRuntime, vname string) string {
	// #1264 (RULED: INT-13) — THIS RUNTIME's claimants decide first, so the
	// slice the emit authorized and the slice the fold writes are the same
	// string by construction. The component registry below is PROCESS-global
	// and `[$xap:run]` allows several runtimes in one process (1294-h);
	// measured on d525094fb, a foreign component of the grader's shared
	// process claimed `f1264b/x` through its local part and three rows folded
	// into a slice neither of the emitting runtime's components owns.
	cands := xap_runtime_claimants(rt, vname)
	if cands.len == 1 && cands[0] != '' {
		return xap_noun_route(rt, vname, cands[0])
	}
	mut bind := xap_route_bind_exact(vname)
	if bind == '' {
		bind = xap_grammar_bind(rt, vname)
	}
	if bind == '' {
		bind = xap_route_bind(vname)
	}
	return xap_noun_route(rt, vname, bind)
}

fn xap_fold_committed(mut rt XapRuntime, event cx.Node, hash string, mut env MatchEnv) {
	mut actor := ''
	mut intent := event
	mut envlink := cx.mk_element(cx.Element{})
	mut have_envlink := false
	if event.is_element() && event.element().name == 'event' {
		actor = event.element().attr('actor')
		mut got := false
		for it in event.element().items {
			if !it.is_element() {
				continue
			}
			if it.element().name == 'supersedes' {
				// §8.2a (#1310, RULED: 1310-d) — the durable envelope carries
				// the §2.9 linkage as a DIRECT child, hoisted out of the
				// intent so the journal's own pass 1 sees it. It is
				// bookkeeping the vocabulary never declared: never the
				// intent, never a field. The first one wins, as it does in
				// xap_supersedes_split and in the journal.
				if !have_envlink {
					envlink = it
					have_envlink = true
				}
				continue
			}
			if !got {
				intent = it
				got = true
			}
		}
	}
	// §4.2 (#865) — a derived-noun event ([derived noun='<f>/<n>' RECORD])
	// folds into the noun's own state route ('/<bare-noun>'), fields from
	// the record's attributes and children plus the deriver actor. One fold
	// path serves live derive commits and §3.1.1 boot replay alike.
	if intent.is_element() && intent.element().name == 'derived' {
		dnoun := intent.element().attr('noun')
		if dnoun != '' {
			dbind := '/' + dnoun.all_after('/')
			mut dfields := []cx.Node{}
			if actor != '' {
				dfields << mk_elem('actor', [], [cx.mk_text_node(cx.TextNode{ value: actor })])
			}
			for it in intent.element().items {
				if it.is_element() {
					for a in it.element().attrs {
						dfields << mk_elem(a.name, [], [
							cx.mk_scalar_node(cx.ScalarNode{ value: a.value }),
						])
					}
					for sub in it.element().items {
						dfields << sub
					}
				}
			}
			dkept, dilink := xap_supersedes_split(dfields)
			// the HOISTED envelope linkage outranks one still inside the
			// record: after 1310-d the emit puts it on the envelope, and a
			// replay of a pre-1310-d entry still finds it inside.
			dlink := if have_envlink { envlink } else { dilink }
			// read-modify-write rather than `rt.state[k] << v`: the compact
			// Node carries pointers, and V refuses an in-place map-value
			// append for a pointer-bearing value type under -prod.
			xap_state_append(mut rt, dbind, xap_fields_map(dkept), hash, dlink, 'derived')
			xap_slice_reduce(mut rt, dbind, mut env)
			xap_log_append(mut rt, event, mut env)
			rt.commit_seq++
			rt.bind_seq[dbind] = rt.commit_seq
			return
		}
	}
	mut vname := ''
	if intent.is_element() && intent.element().items.len > 0 {
		vname = xap_verb_name(intent.element().items[0])
	}
	// §4.9 (#1302, RULED: 1308-CG-2) — the route. A component whose `emits`
	// claims the verb decides it as it always has; with a grammar attached and
	// NO such component the route is the written noun's own (`/<noun>`, the
	// convention §4.2 already uses for a derived noun's route), so a
	// [$xap:component] runtime folds where the enforcement point looks. Before
	// this a grammar-only runtime folded NOWHERE, and every law that reads a
	// row would have been deciding against an empty slice.
	bind := xap_commit_bind(rt, vname)
	if bind != '' {
		mut fields := []cx.Node{}
		if actor != '' {
			fields << mk_elem('actor', [], [cx.mk_text_node(cx.TextNode{ value: actor })])
		}
		if intent.is_element() {
			for i, it in intent.element().items {
				if i == 0 {
					continue
				}
				fields << it
			}
		}
		kept, ilink := xap_supersedes_split(fields)
		// as in the derived arm: the hoisted envelope linkage outranks one
		// still carried inside the record (a pre-1310-d entry on replay).
		link := if have_envlink { envlink } else { ilink }
		xap_state_append(mut rt, bind, xap_fields_map(kept), hash, link, vname)
		xap_slice_reduce(mut rt, bind, mut env)
	}
	xap_log_append(mut rt, event, mut env)
	rt.commit_seq++
	// #609: stamp the bind's change AFTER the seq advances, so a delta
	// subscriber whose high-water mark equals the pre-commit seq sees it.
	if bind != '' {
		rt.bind_seq[bind] = rt.commit_seq
	}
}

// xap_verb_name returns the bare name of a `:verb` atom (or text), '' otherwise.
fn xap_verb_name(n cx.Node) string {
	if n.is_scalar_node() {
		return cx.scalar_value_str_public(n.scalar_node().value)
	}
	if n.is_text_node() {
		return n.text_node().value
	}
	return ''
}

// xap_session_principal_id extracts a principal id from an opts.session value —
// a [principal id=…] element, a [session … [principal id=…]], or a session with
// an `id` attribute. Returns '' when none (an anonymous emit).
fn xap_session_principal_id(s cx.Node) string {
	if s.is_element() {
		if s.element().name == 'principal' {
			return el_attr_str(s.element(), 'id')
		}
		for it in s.element().items {
			if it.is_element() && it.element().name == 'principal' {
				return el_attr_str(it.element(), 'id')
			}
		}
		id := el_attr_str(s.element(), 'id')
		if id != '' {
			return id
		}
	}
	return ''
}

// xap_actor_kind splits a `kind:id` actor string into its kind ('principal',
// 'agent', …). An actor with no prefix is treated as a principal (the bare root).
fn xap_actor_kind(actor string) string {
	if actor.contains(':') {
		return actor.all_before(':')
	}
	return 'principal'
}

// xap_pep_admits is the real PEP decision (cascade step 1, §2.2). A principal
// actor has inherent authority (N-TRUST-1: authority originates from a principal);
// an anonymous emit (no actor) is admitted for back-compat with the bundled-runtime
// demos. Any other actor (an agent) must hold a real authority chain in the
// runtime's store, decided by authz_decide over (actor, capability=verb, slice=bind).
fn xap_pep_admits(rt &XapRuntime, actor string, verb string, bind string) bool {
	if actor == '' {
		return true // anonymous (back-compat); a real deployment requires an actor
	}
	if xap_actor_kind(actor) == 'principal' {
		return true // the principal is the root of the chain
	}
	if rt.authz == unsafe { nil } {
		return false
	}
	// #997 — the READ bracket, now held inside authz_pep_decide (RULED:
	// 1265-WF-40b factored the request-building + decide into ONE store-level
	// PEP routine shared with the flow act path). This runs on a §3.1.2 source
	// pump's thread and on every reactor thread, concurrently with a live
	// [$xap:dial]. Readers do not exclude each other, so the fan-out is
	// unchanged; a dial excludes them all, which is what makes this decision
	// run wholly before or wholly after it and never over a half-grown basis.
	// A torn DENY here is not recoverable — the pump skips-and-acks it
	// (§3.1.2), so the entry is gone.
	//
	// The cascade presents NO basis: an intent is admitted on the actor's own
	// authority, which is the decision this path has always made, so the
	// request it builds is byte-unchanged by 1265-WF-40b.
	return authz_pep_permits(rt.authz, xap_actor_kind(actor), actor, verb, bind, '', '')
}

// xap_bind_root is the FEATURE a component's bind slice names — the first
// segment of the CXPath (`/orders[= @/id $props/order]` -> `orders`). It is
// the second reading of a qualifier (#1264): a component may wear a name of
// its own and still be bound to a feature's slice — `[$xap:component
// review-queue {bind: "/queue" …}]` against `[feature name=queue …]` — so
// `queue/approve` selects it though `review-queue` is not `queue`. Both
// readings are needed and neither subsumes the other: the reference cascade's
// components ARE named after their features (`orders`, `shipments`), the
// render suite's grammar-attached one is not.
fn xap_bind_root(bind string) string {
	if !bind.starts_with('/') {
		return ''
	}
	s := bind[1..]
	for i in 0 .. s.len {
		ch := s[i]
		if ch == `/` || ch == `[` || ch == `@` || ch == ` ` {
			return s[..i]
		}
	}
	return s
}

// xap_verb_claimed_by answers whether ONE component claims a verb term — the
// whole of the route's matching rule, in one place, so the emit's refusal, the
// PEP's scope, the fold's slice and the web bridge's route table cannot read
// it differently.
//
// #1264 (RULED: INT-13) — THE QUALIFIER SELECTS THE COMPONENT. "Qualified
// always wins. `[do inventory/recount]` … resolves by lookup; steps 2-4 never
// run" (xap_grammar_composition.md §5, ρ step 1), and "what commits to the
// journal is always the qualified intent (attribution and audit are exact)".
// The rule this replaces compared the UTTERANCE's local part against every
// component's pattern, which threw the qualifier away before it decided
// anything: with features `a` and `b` both declaring `x` — not a collision,
// N-COMPOSE-0 owns each verb by its feature — `b/x` folded into whichever
// component registered first, and reversing that order moved every row.
// N-COMPOSE-1's "qualified utterances are absolutely stable (step 1 is
// untouchable by extension)" failing in its sharpest form.
//
// The arms, in order:
//   verbatim  — the pattern names the term exactly (bare==bare, qualified==qualified)
//   selected  — the qualifier names THIS component (its own name, or its
//               bind's feature segment) and the pattern names the local verb
//   own-offer — the pattern is QUALIFIED and the term names its verb: a
//               component's atoms head with the qualified string when the
//               subject is a composed grammar (xap.md §5, RULED: 1259-e1,
//               1259-e2 — the spelling `[$xap:emits-of]` derives), so
//               `[do "f/x"]` offers `x` and a bare `[do :x]` speaks it
//   neither   — no claim. A qualifier a component does not answer to can
//               never be satisfied through the local part; that is the defect.
fn xap_verb_claimed_by(c XapComponent, cname string, vname string) bool {
	if vname == '' {
		return false
	}
	mut qual := ''
	mut local := vname
	if vname.contains('/') {
		qual = vname.all_before_last('/')
		local = vname.all_after_last('/')
	}
	selected := qual == '' || cname == qual || xap_bind_root(c.bind) == qual
	for pat in seq_element_leaves(c.emits) {
		if !(pat.is_element() && pat.element().items.len > 0) {
			continue
		}
		pv := xap_verb_name(pat.element().items[0])
		if pv == '' {
			continue
		}
		if pv == vname {
			return true
		}
		if !selected {
			continue
		}
		if pv == local {
			return true
		}
		if pv.contains('/') && pv.all_after_last('/') == local
			&& (qual == '' || pv.all_before_last('/') == qual) {
			return true
		}
	}
	return false
}

// xap_runtime_claimants answers the DISTINCT bind slices that components of
// THIS runtime's declared `components:` set claim for this verb — #1220's
// `xap_runtime_offers` widened from a bool to the candidate set, because
// "how many" is the question §5 step 4 asks and a bool cannot answer it.
//
// Runtime-scoped on purpose. The component registry is PROCESS-global and
// `[$xap:run]` explicitly allows several runtimes in one process (1294-h), so
// "some component somewhere offers this" is not a fact about the runtime doing
// the emitting. `components:` is the set the caller declared, and it is the
// only statement of vocabulary a runtime makes.
//
// DISTINCT BY BIND: two components declaring the same verb over the SAME slice
// are not an ambiguity — the row lands in one place either way, and where the
// row lands is what the §5 refusal protects.
fn xap_runtime_claimants(rt &XapRuntime, vname string) []string {
	mut out := []string{}
	reg := xap_reg()
	for cname in rt.components {
		c := reg.components[cname] or { continue }
		if xap_verb_claimed_by(c, cname, vname) && c.bind !in out {
			out << c.bind
		}
	}
	return out
}

// xap_route_bind routes a verb to the bind slice of the component whose
// `emits` declares it (#41) — matching the qualified name or its local part
// (component emit patterns predate qualification) — falling back to the first
// bound component for the single-component demos.
//
// #1220 item 2: that fall-through no longer decides an emit on a runtime that
// DECLARED its `components:` set — `xap_emit_prepare` refuses the unclaimed
// verb before this is reached. It still answers for the routes that must name
// something for a verb the caller is merely describing (a leaf grant's scope,
// `why-allowed`'s report, the commit-side fold of an admitted act) and for the
// single-component demos that declare no component set. See the refusal there.
fn xap_route_bind(vname string) string {
	exact := xap_route_bind_exact(vname)
	if exact != '' {
		return exact
	}
	for _, c in xap_reg().components {
		if c.bind != '' {
			return c.bind
		}
	}
	return ''
}

// xap_route_bind_exact is the half of the route that a component actually
// CLAIMED: the bind of the component whose `emits` names this verb, and ''
// when none does. The caller-of-last-resort fallback above it ("the first
// bound component") is a single-component demo convenience, and it must not
// outrank a grammar's own declaration — with a grammar attached the written
// noun decides the route (§4.9 item 2), because a rule that reads a row and a
// fold that writes one have to agree about where the row is.
fn xap_route_bind_exact(vname string) string {
	if vname == '' {
		return ''
	}
	for cname, c in xap_reg().components {
		if c.bind == '' {
			continue
		}
		if xap_verb_claimed_by(c, cname, vname) {
			return c.bind
		}
	}
	return ''
}

// xap_grammar_bind is the route a grammar-attached runtime uses when no
// component claimed the verb: the FIRST noun the verb writes, on the `/<noun>`
// convention §4.2 already uses for a derived noun's route.
fn xap_grammar_bind(rt &XapRuntime, vname string) string {
	if !rt.has_grammar {
		return ''
	}
	writes := xap_gc_verb_writes(rt.grammar, vname)
	if writes.len == 0 {
		return ''
	}
	return '/' + writes[0].all_after_last('/')
}

// xap_rt_resolve_term is emit-side ρ (§8.2, resolution before the cascade): a
// qualified term must exist in the attached grammar (CXER4872 otherwise); a
// bare term must resolve uniquely (surviving ambiguity is CXER4871 with
// candidates= — the runtime never guesses, exactly like [$xap:resolve]).
// Returns (qualified, _) on success; ('', err-node) on failure.
fn xap_rt_resolve_term(g cx.Element, term string) (string, cx.Node) {
	ok := cx.mk_text_node(cx.TextNode{})
	if term.contains('/') {
		if xap_gc_doc_has_verb(g, term) {
			// §4.3a (RULED: AD-1) — resolution runs BEFORE the PEP, so this
			// is where a deployment's SELECT reaches the wire, the emitter
			// and the agent-tools face at once. One evaluator, no filters.
			withdrawn, why := xap_gc_doc_not_offered(g, term)
			if withdrawn {
				return '', xap_gc_not_offered_err(term, term, why)
			}
			return term, ok
		}
		return '', xap_gc_err(xap_err_verb_unknown, 'E_XAP_VERB_UNKNOWN: no verb "${term}" in the attached grammar',
			[mk_attr('term', term)], [])
	}
	mut cands := xap_gc_doc_candidates(g, term)
	if cands.len == 0 {
		// §4.3a — the withdrawn candidates are already out of [bare-terms],
		// so an empty set means either "withdrawn here" or "never existed",
		// and only the verb table can tell them apart. CXER4864 carries the
		// authored reason; CXER4872 would throw it away.
		gone := xap_gc_doc_withdrawn_for(g, term)
		if gone.len > 0 {
			_, why := xap_gc_doc_not_offered(g, gone[0])
			return '', xap_gc_not_offered_err(term, gone[0], why)
		}
		return '', xap_gc_err(xap_err_verb_unknown, 'E_XAP_VERB_UNKNOWN: no feature of the attached grammar defines "${term}"',
			[mk_attr('term', term)], [])
	}
	if cands.len == 1 {
		return cands[0], ok
	}
	cands.sort()
	return '', xap_gc_err(xap_err_verb_ambiguous, 'E_XAP_VERB_AMBIGUOUS: "${term}" has ${cands.len} candidates — disambiguate, never auto-pick',
		[mk_attr('term', term), mk_attr('candidates', cands.join(' '))], [])
}

// xap-emit runs the cascade for one intent: PEP check (§2.2) → append to the
// journal → the bound component's slice is the fold. The intent payload (fields
// after the :verb atom) is recorded as a map in the target component's bind slice;
// every attached client re-materializes from that shared state (§2.1/§14/§16).
fn xap_emit(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: emit expects (runtime, intent, opts?)')
	}
	mut rt := xap_runtime_of(args[0]) or {
		return mk_err('cx-err:CXER4859', 'E_XAP_RUNTIME_CLOSED: unknown runtime handle')
	}
	intent := args[1]
	opts := if args.len > 2 { args[2] } else { cx.mk_empty_map() }
	res := xap_emit_into(mut rt, intent, opts, mut env)
	// §3.1.2: live media follow EVERY commit lane — an in-process emit
	// refreshes held /events readers exactly as a web intent does.
	if r := res {
		if !(r.is_element() && is_err_value(r)) {
			xap_push_live(rt.id, mut env)
		}
	}
	return res
}

// xap_derive — [$xap:derive RT {deriver: 'name', noun: '<feature>/<noun>',
// record: [n …] | {…}}] — the §4.2 (#865, R8.1–R8.3) producer commit: the
// deriver bound at run assembly records ONE derived-noun event as
// `actor: deriver:<name>`, through the SAME durable-append → fold order as
// the emit cascade (a derivation that isn't durable didn't happen). There
// is no PEP call here by design: the binding decided at assembly IS the
// authority — narrow to exactly one noun — and the actor is stamped on the
// envelope, so the act is attributable like any other.
fn xap_derive(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_arg_invalid,
			'E_XAP: derive expects (runtime, {deriver: …, noun: …, record: …})')
	}
	mut rt := xap_runtime_of(args[0]) or {
		return mk_err('cx-err:CXER4859', 'E_XAP_RUNTIME_CLOSED: unknown runtime handle')
	}
	opts := args[1]
	dname := xap_map_get_str(opts, 'deriver')
	noun := xap_map_get_str(opts, 'noun')
	record := map_get_node(opts, 'record') or {
		return mk_err(xap_err_arg_invalid,
			'E_XAP: derive needs record: (the derived-noun event payload — composition spec §4.2)')
	}
	if dname == '' || noun == '' {
		return mk_err(xap_err_arg_invalid,
			'E_XAP: derive needs deriver: and noun: (composition spec §4.2)')
	}
	if !rt.has_grammar {
		return mk_err(xap_err_arg_invalid,
			'E_XAP: derive needs a runtime with an attached grammar — derivation is a composition concept (composition spec §4.2)')
	}
	if noun !in rt.derivers {
		return mk_err(xap_err_derived_unproduced,
			'E_XAP_DERIVED_UNPRODUCED: "${noun}" is not a derived noun bound at this runtime (composition spec §4.2)')
	}
	if rt.derivers[noun] != dname {
		return mk_err(xap_err_arg_invalid,
			'E_XAP: derived noun "${noun}" is bound to deriver "${rt.derivers[noun]}", not "${dname}" — one noun, one producer (composition spec §4.2)')
	}
	if !(record.is_element()) {
		return mk_err(xap_err_arg_invalid,
			'E_XAP: derive record: must be an element or map value')
	}
	actor := 'deriver:${dname}'
	intent := mk_elem('derived', [mk_attr('noun', noun)], [record])
	event := mk_elem('event', [mk_attr('actor', actor)], [intent])
	mut receipt := cx.mk_element(cx.Element{})
	// #29 (§3.1.1): a derived commit takes the second arm — it carries the
	// record its caller computed, appends at the head and folds in stream
	// order, after every entry below it. The append and the fold are one step
	// under rt.fold_mu, so the follow never reads the entry first (#211).
	rt.fold_mu.lock()
	if rt.has_journal_bind {
		mut att_keys := []string{}
		mut att_vals := []cx.Node{}
		if !rt.journal_remote {
			att_keys << 'actor'
			att_vals << bus_str(actor)
			att_keys << 'authority'
			att_vals << bus_str('xap:derive')
		}
		att := xap_map_node(att_keys, att_vals)
		pr := fabric_stdlib_builtin('fabric-publish', [rt.journal_fab,
			bus_str(rt.journal_stream), event, att]) or {
			rt.fold_mu.unlock()
			return mk_err(xap_err_cascade_fault, 'E_XAP_CASCADE_FAULT: journal publish unavailable')
		}
		if is_err_value(pr) {
			rt.fold_mu.unlock()
			return pr
		}
		// §8.2a (#1310, RULED: 1310-a) — a DERIVED commit is a commit: its
		// record earns the same address as an intent's, so a correction can
		// name it. The receipt carries the address to the fold.
		receipt = pr
	}
	xap_emit_receipt_fold(mut rt, XapEmitPrep{ event: event, envelope: event }, receipt, mut env)
	xap_ckpt_maybe_persist(mut rt)
	rt.fold_mu.unlock()
	// live media follow EVERY commit lane (§3.1.2) — a derivation refreshes
	// held /events readers exactly as an intent commit does.
	xap_push_live(rt.id, mut env)
	return event
}

// xap_emit_into is the emit cascade proper, factored off the handle
// resolution so every boundary that already holds the runtime — the
// in-process [$xap:emit] above, the web bridge's POST /intent/<verb>
// (#570) — commits through the ONE path: §8.2 grammar resolution, the
// §2.2 PEP, the record build, the journal append. A client medium can
// never bypass the cascade by arriving over a different transport.
// XapEmitPrep is the cascade's PRE-APPEND half for one intent: actor
// resolution, §8.2 grammar qualification, the §2.2 PEP decision, and the
// event/envelope/attribution build. A refusal carries the err VALUE —
// nothing appends, nothing folds. Factored so the single-emit path and the
// #593 pipelined batch lane run the IDENTICAL cascade head.
struct XapEmitPrep {
	refused  bool
	refusal  cx.Node
	event    cx.Node // the fold/rt.log value (anonymous back-compat shape)
	envelope cx.Node // the §3.1.1 durable [event …] envelope (bound runtimes)
	att      cx.Node // the append attribution map (bound runtimes)
}

fn xap_emit_prepare(mut rt XapRuntime, intent cx.Node, opts cx.Node, mut env MatchEnv) XapEmitPrep {
	// §3.4: the committed event's actor = opts.actor, else opts.session's principal.
	mut actor := ''
	if a := map_get_node(opts, 'actor') {
		actor = xap_arg_name(a)
	} else if s := map_get_node(opts, 'session') {
		actor = xap_session_principal_id(s)
	}
	// Route by the intent VERB (items[0] = the `:verb` atom) to the component whose
	// `emits` declares it (#41); fall back to the first bound component for the
	// single-component demos.
	mut vname := ''
	if intent.is_element() && intent.element().items.len > 0 {
		vname = xap_verb_name(intent.element().items[0])
	}
	// §8.2 — resolution before the cascade (§5). With a grammar attached the
	// committed intent is always QUALIFIED: a bare term resolves through ρ
	// (ambiguity CXER4871 / unknown CXER4872 — values, never guesses) and the
	// journal event carries the qualified verb, so audit is exact.
	mut intent_committed := intent
	if rt.has_grammar {
		qname, rerr := xap_rt_resolve_term(rt.grammar, vname)
		if qname == '' {
			return XapEmitPrep{ refused: true, refusal: rerr }
		}
		if qname != vname && intent.is_element() {
			mut qitems := intent.element().items.clone()
			qitems[0] = xap_str(qname)
			intent_committed = cx.mk_element(cx.Element{
				name:  intent.element().name
				attrs: intent.element().attrs
				items: qitems
			})
		}
		vname = qname
	}
	// #1220 item 2 — THE ROUTE MUST BE CLAIMED. `emits` is "the `[do …]` intent
	// vocabulary the panel offers" (xap.md §5), so a runtime that DECLARED a
	// component set and emits a verb none of those components offers (and no
	// attached grammar writes) is speaking a verb it does not carry: refused
	// here, before the PEP and before any append, as `cx-err:CXER4872
	// E_XAP_VERB_UNKNOWN` — "ρ: zero candidates" (xap_grammar_composition.md
	// §8.1, the other half of xap.md §8's one band). It stands beside the ρ
	// resolution above for the same reason: an unspeakable verb is a mistake
	// about the CALL, not about authority.
	//
	// What this replaces: the route fell through to "the first bound component".
	// With one component that is invisible — every probe passes — and with two
	// every undeclared row landed in the first one's slice, so the symptom read
	// as "state does not materialise" in the panel being watched rather than as
	// a misdelivery.
	//
	// A runtime that declared NO `components:` is untouched: it has made no
	// statement of vocabulary, and the §3.4 handler shape
	// (conformance/xap/xap-on.cxd) is exactly that runtime — it commits to the
	// empty route as it always has.
	//
	// #1264 (RULED: INT-13) extends the same read with the QUALIFIER. The
	// claimant set — not a bool — decides all three answers: none is #1220's
	// CXER4872, one is the route, and MORE THAN ONE is `cx-err:CXER4871
	// E_XAP_VERB_AMBIGUOUS`, ρ's "if more than one candidate survives … the
	// composer/Radar MUST turn this into a disambiguation prompt; a client
	// MUST NOT auto-pick" (§5 step 4, §8.1). Picking the first registered
	// offerer is exactly the auto-pick that sentence forbids.
	mut bind := ''
	if rt.components.len > 0 {
		cands := xap_runtime_claimants(rt, vname)
		if cands.len > 1 {
			cl := cands.join(', ')
			return XapEmitPrep{
				refused: true
				refusal: mk_err(xap_err_verb_ambiguous, 'E_XAP_VERB_AMBIGUOUS: "${vname}" is offered by ${cands.len} of this runtime\'s components — candidates=(${cl}); qualify the utterance as <feature>/<verb>, which resolves by lookup (xap_grammar_composition.md §5: the composer MUST prompt, never pick)')
			}
		}
		gbind := xap_grammar_bind(rt, vname)
		if cands.len == 0 && gbind == '' {
			return XapEmitPrep{
				refused: true
				refusal: mk_err(xap_err_verb_unknown, 'E_XAP_VERB_UNKNOWN: no component of this runtime offers "${vname}" — a component\'s `emits` is the [do …] vocabulary its panel offers (xap.md §5), and none of the runtime\'s components claims this verb; a qualified <feature>/<verb> is claimed by the component the qualifier names — its own name, or its bind\'s feature — and by no other')
			}
		}
		bind = if cands.len == 1 { cands[0] } else { gbind }
		bind = xap_noun_route(rt, vname, bind)
	}
	if bind == '' {
		bind = xap_route_bind(vname)
	}
	// §2.2 — the single PEP. Decide BEFORE any append: deny ⇒ failure channel,
	// commit nothing (CXER4850). Admit ⇒ proceed with the cascade.
	// §8.2 N-COMPOSE-2 — with a grammar attached, a derived verb is admitted by
	// its TRANSITIVE LEAF constituent grants, never the wrapper's name: the
	// denial names the missing constituent exactly as emitting it directly
	// would. (A non-derived verb's leaf set is itself, so plain verbs keep the
	// one-capability check.)
	if rt.has_grammar {
		for gname in xap_gc_leaf_grants(rt.grammar, vname) {
			gbind := xap_route_bind(gname)
			if !xap_pep_admits(rt, actor, gname, gbind) {
				return XapEmitPrep{
					refused: true
					refusal: mk_err(xap_err_unauthorized, 'E_XAP_UNAUTHORIZED: actor "${actor}" is not granted "${gname}" over "${gbind}"')
				}
			}
			if refusal := xap_grant_refusal(rt, actor, gname) {
				return XapEmitPrep{
					refused: true
					refusal: refusal
				}
			}
		}
	} else if !xap_pep_admits(rt, actor, vname, bind) {
		return XapEmitPrep{
			refused: true
			refusal: mk_err(xap_err_unauthorized, 'E_XAP_UNAUTHORIZED: actor "${actor}" is not granted "${vname}" over "${bind}"')
		}
	}
	// §4.9 (#1303, RULED: 1308-CG-3) — THE pre-commit enforcement point: the
	// PEP has admitted, nothing is appended yet, and the grammar's declared
	// laws evaluate here. A refusal is a value on the failure channel naming
	// the declaration that refused it; nothing appends and nothing folds.
	// Attachment is what switches this on, exactly as it is for ρ.
	if rt.has_grammar {
		// The classes evaluate in the §4.9 item 3 order — the declared
		// parameter list, types, transitions, cardinality, checks — and it is
		// fixed so a refusal is reproducible. The parameter list comes first
		// (RULED: 1268-c2) because a field the grammar cannot account for
		// makes every later question meaningless: a type, a transition and a
		// check all answer ABOUT a declared field. Types come next for the
		// same reason one class down.
		if refusal := xap_param_refusal(mut rt, vname, intent_committed) {
			return XapEmitPrep{ refused: true, refusal: refusal }
		}
		if refusal := xap_field_type_refusal(mut rt, vname, intent_committed) {
			return XapEmitPrep{ refused: true, refusal: refusal }
		}
		trefusal, twrites := xap_transition_refusal(mut rt, vname, intent_committed)
		if refusal := trefusal {
			return XapEmitPrep{ refused: true, refusal: refusal }
		}
		if refusal := xap_sad_record_refusal(rt, vname, intent_committed) {
			return XapEmitPrep{ refused: true, refusal: refusal }
		}
		if refusal := xap_sad_redeclare_refusal(rt, vname, intent_committed) {
			return XapEmitPrep{ refused: true, refusal: refusal }
		}
		if refusal := xap_rule_refusal(mut rt, vname, intent_committed, mut env) {
			return XapEmitPrep{ refused: true, refusal: refusal }
		}
		// §4.11 — the RUNTIME writes the target state onto the committed
		// intent. The seed cannot disagree (that is refused above), so this
		// only ever ADDS the field the transition declares.
		if twrites.len > 0 {
			intent_committed = xap_intent_with_fields(intent_committed, twrites)
		}
		// #1497 (xap_schema_as_data.md §3.6) — retire sets `retired`, a
		// declaration clears it; the runtime's write, after every law ran.
		intent_committed = xap_sad_stamp(rt.grammar, vname, intent_committed)
	}
	// the committed EVENT records the authority basis (the actor) and — with a
	// grammar attached — the QUALIFIED intent (§8.2). An anonymous emit logs
	// the bare intent in-process (back-compat); the DURABLE stream always
	// carries the uniform [event …] envelope (§3.1.1 — head `event` is the
	// stream's total pattern).
	// §8.2a (#1310, RULED: 1310-d point 1) — the journal's reserved validity
	// vocabulary is DERIVED here, from the noun's own axis= fields, and rides
	// on the committed event. The noun is resolved with the FOLD's own
	// resolution (xap_commit_bind), so the axis the emit stamps and the noun
	// the fold writes can never be two different nouns.
	mut vattrs := []cx.Attribute{}
	if rt.has_grammar {
		from_f, to_f := xap_axis_fields(rt.grammar, xap_commit_bind(rt, vname))
		if a := xap_validity_attr(intent_committed, from_f, 'valid-from') {
			vattrs << a
		}
		if a := xap_validity_attr(intent_committed, to_f, 'valid-to') {
			vattrs << a
		}
	}
	mut eattrs := []cx.Attribute{}
	if actor != '' {
		eattrs << mk_attr('actor', actor)
	}
	eattrs << vattrs
	event := if eattrs.len > 0 {
		mk_elem('event', eattrs, [intent_committed])
	} else {
		intent_committed
	}
	mut envelope := cx.mk_element(cx.Element{})
	mut att := cx.mk_element(cx.Element{})
	if rt.has_journal_bind {
		// §3.1.1 + §8.2a (#1310, RULED: 1310-d point 1) — the DURABLE payload
		// is this envelope, and the envelope is what the journal's own
		// temporal projection reads: jrn_entry_event hands
		// jrn_vt_bounds/jrn_temporal_project the [event] wrapper's single
		// child, so the derived validity vocabulary belongs on the envelope's
		// ROOT and the §2.9 linkage belongs among the envelope's own
		// CHILDREN. The linkage is therefore hoisted out of the intent, where
		// the author writes it and where pass 1 could not see it.
		//
		// The envelope head stays `event` (xap.md §3.1.1). Point 2 of the
		// ruling — dropping this head so the durable payload IS the intent
		// and `entry/event/event` becomes `entry/event` — is NOT implemented
		// here: it is drafted back as a fork on #1310, because the head is
		// load-bearing in a way the ruling did not have in front of it. The
		// boot replay and every external observer select an xap entry with
		// the FABRIC HEAD PATTERN "event" (this file's own replay at the
		// `bus_str('event')` observe below, plus four
		// `[$fabric:observe $f "acts" "event"]` lanes in
		// xap_umbrella_test.v), a head pattern matches the PAYLOAD's head
		// (bus_pattern_matches `.head`, and fab-cst-003 pins exactly that
		// with a "do" pattern over `[do :order.a]` payloads), and the
		// vocabulary has no match-everything pattern. Dropping the head
		// silently replays ZERO entries.
		// A BOUND runtime always publishes an `event`-headed payload, even
		// with no actor and no axis field — that is what the replay pattern
		// selects on, so the anonymous arm cannot fall through to the bare
		// intent the unbound `event` value carries.
		hintent, hlink, hoisted := xap_intent_hoist_linkage(intent_committed)
		envelope = if hoisted {
			mk_elem('event', eattrs, [hlink, hintent])
		} else if eattrs.len > 0 {
			event
		} else {
			mk_elem('event', [], [intent_committed])
		}
		mut att_keys := []string{}
		mut att_vals := []cx.Node{}
		if !rt.journal_remote {
			// Direct journal handle: the append's attribution IS the
			// PEP-resolved {actor, authority}. Over a fabric session the
			// transport's proven principal attributes the append (§4.8 —
			// a claimed actor would refuse); the PEP actor rides in the
			// envelope.
			if actor != '' {
				att_keys << 'actor'
				att_vals << bus_str(actor)
			}
			att_keys << 'authority'
			att_vals << bus_str('xap:emit')
		}
		att = xap_map_node(att_keys, att_vals)
	}
	return XapEmitPrep{ event: event, envelope: envelope, att: att }
}

// ── cx-platform-xap#29 (xap.md §3.1.1, "Other writers on the bound stream") ──
//
// The fold is a fold of the STREAM. rt.journal_seq is the cursor: the stream
// position this runtime has read through — every `[event …]` entry at or below
// it is folded, each once, none above it. rt.fold_mu serializes every move of
// the cursor: a commit's decision and its fold, the follow thread, the
// [$xap:follow] barrier.

// xap_follow_attempts bounds a decision's re-decisions after it lost the
// stream to another writer (§3.1.1: past it, the CXER1114 is the answer).
const xap_follow_attempts = 16

// xap_follow_catchup_wait bounds how long a catch-up or the barrier reads on when
// the stream has delivered nothing more below the position it must reach
// (§3.1.1, cx-platform-xap#30).
const xap_follow_catchup_wait = 2 * time.second

// The decision's fold-read mark: xap_slice_view sets it, so a decision that
// consulted a folded record (a §4.11 transition, a §4.10 group, a [check] row,
// a SAD record) is known to have read the fold. Thread-local: a decision runs
// on one thread, and a concurrent reader setting its own thread's mark cannot
// leak into it. An int, so the collector-root rule for thread-locals does not
// reach it.
@[thread_local]
__global (
	xap_decide_read_fold int
)

// xap_err_code_of reads an [err …] value's code ('' for anything else).
fn xap_err_code_of(n cx.Node) string {
	if n.is_element() && n.element().name == 'err' {
		return n.element().attr('code')
	}
	return ''
}

// xap_att_with_pos is the append attribution carrying `expect-pos` = pos
// (journal.md §3.2): the append lands only while the stream is still there.
fn xap_att_with_pos(att cx.Node, pos u64) cx.Node {
	mut entries := []cx.MapEntry{}
	if es := bus_map_entries(att) {
		for e in es {
			if e.key_image_is('expect-pos') {
				continue
			}
			entries << e
		}
	}
	entries << cx.mk_entry('expect-pos', xap_int_node(i64(pos)))
	return cx.mk_map(entries)
}

// xap_fold_entry folds one stream entry ([entry seq= hash= [event <envelope>]])
// as boot replay does: no PEP, no re-append, no handler; the address read off
// the entry (RULED: 1310-a). Answers false for an entry that carries no event.
fn xap_fold_entry(mut rt XapRuntime, en cx.Node, mut env MatchEnv) bool {
	if !en.is_element() || en.element().name != 'entry' {
		return false
	}
	ehash := en.element().attr('hash')
	for it in en.element().items {
		if it.is_element() && it.element().name == 'event' && it.element().items.len > 0 {
			xap_fold_committed(mut rt, it.element().items[0], ehash, mut env)
			return true
		}
	}
	return false
}

// xap_fold_followed folds one entry the follow, the barrier or a commit's
// catch-up read off the stream: this runtime's own pipelined commit as the
// envelope it published (§8.2a, RULED: 1310-d; cx-core-code#211), any other
// entry as boot replay folds it. The caller holds rt.fold_mu.
fn xap_fold_followed(mut rt XapRuntime, en cx.Node, mut env MatchEnv) bool {
	if en.is_element() && en.element().name == 'entry' {
		eseq := en.element().attr('seq').u64()
		if published := rt.own_pending[eseq] {
			rt.own_pending.delete(eseq)
			xap_fold_committed(mut rt, published, en.element().attr('hash'), mut env)
			return true
		}
	}
	return xap_fold_entry(mut rt, en, mut env)
}

// xap_follow_lag_reads stands in for a lagging replica in a test (cx-platform-xap#30):
// while above 0, a catch-up's read answers no entry and counts it down, as a
// store group's read does before its replica has applied what the leaseholder
// appended. Always 0 outside a test.
__global (
	xap_follow_lag_reads int
)

// xap_follow_lag_head stands in, in a test, for a lagging replica's head
// (cx-platform-xap#31): while above 0, a catch-up's observe answers a head no
// further than the runtime's own cursor, as a store group's replica does before
// it has applied what the leaseholder appended, and counts it down. Always 0
// outside a test.
__global (
	xap_follow_lag_head int
)

// xap_follow_receive is one read of a catch-up or the barrier.
fn xap_follow_receive(sub cx.Node, mut env MatchEnv) cx.Node {
	if xap_follow_lag_reads > 0 {
		xap_follow_lag_reads--
		return cx.mk_element(cx.Element{})
	}
	return fab_sub_contract_receive(sub, 64, 500, mut env)
}

// xap_follow_fold reads the bound stream from the cursor + 1 and folds every
// matching entry up to `upto` (0 = the head as of the call), moving the cursor
// through what it read. The caller holds rt.fold_mu. Answers the number of
// entries it folded; a read that fails is said on stderr and folds nothing
// more (the cursor stays where the last fold left it).
fn xap_follow_fold(mut rt XapRuntime, upto u64, mut env MatchEnv) u64 {
	if !rt.has_journal_bind {
		return 0
	}
	obs_args := [rt.journal_fab, bus_str(rt.journal_stream), bus_str('event'),
		xap_map_node(['from'], [xap_int_node(i64(rt.journal_seq + 1))])]
	sub := fabric_stdlib_builtin_env('fabric-observe', obs_args, mut env) or {
		eprintln('cx-xap: follow: observe unavailable on the bound stream "${rt.journal_stream}"')
		return 0
	}
	if is_err_value(sub) {
		eprintln('cx-xap: follow: ${xap_err_message(sub)}')
		return 0
	}
	defer {
		fabric_release_sub(sub) or {}
	}
	mut head := u64(0)
	if sub.is_element() {
		head = sub.element().attr('head').u64()
	}
	if xap_follow_lag_head > 0 {
		xap_follow_lag_head--
		if head > rt.journal_seq {
			head = rt.journal_seq
		}
	}
	// the position this read must reach: `upto` when the caller knows the
	// stream holds that much (a commit's receipt k: every entry below k was
	// appended before it), else the head as of the call. The head is the
	// journal handle's, and a store group's replica answers its own, which
	// can lag what the receipt proves appended: bounding a catch-up by it
	// would end the read before the entries below k and move the cursor over
	// them for good (#31). `upto` past the head is read on for, as #30's
	// undelivered entries are, up to the catch-up wait.
	bound := if upto > 0 { upto } else { head }
	mut n := u64(0)
	if bound > 0 && rt.journal_seq >= bound {
		return 0
	}
	deadline := time.now().add(xap_follow_catchup_wait)
	outer: for {
		batch := xap_follow_receive(sub, mut env)
		if batch.is_element() && is_err_value(batch) {
			eprintln('cx-xap: follow: ${xap_err_message(batch)}')
			return n
		}
		entries := seq_element_leaves(batch)
		if entries.len == 0 {
			// nothing more below the bound yet: a read served by a replica
			// that has not applied what this runtime knows was appended (a
			// store group's read lags its leaseholder) reads again until the
			// bound or the wait; only then are the rest other shapes (#30:
			// a cursor moved over an entry not yet delivered never folds it).
			if bound > 0 && rt.journal_seq < bound && time.now() < deadline {
				if !rt.journal_remote {
					time.sleep(5 * time.millisecond)
				}
				continue
			}
			break
		}
		for en in entries {
			if !en.is_element() || en.element().name != 'entry' {
				continue
			}
			eseq := en.element().attr('seq').u64()
			if eseq <= rt.journal_seq {
				continue
			}
			if upto > 0 && eseq > upto {
				break outer
			}
			if xap_fold_followed(mut rt, en, mut env) {
				n++
			}
			rt.journal_seq = eseq
		}
		if bound > 0 && rt.journal_seq >= bound {
			break
		}
	}
	// every matching entry at or below the bound has been delivered: the
	// entries between the last one and the bound are other shapes, which
	// move the cursor and fold nothing.
	if bound > rt.journal_seq {
		rt.journal_seq = bound
	}
	return n
}

// xap_follow_verb is [$xap:follow rt] (§3.1.1 rule 3): read to the stream's
// head, fold what was read, answer [followed seq=<cursor> folded=<n>]. The
// followed folds reach /events readers as a commit's do.
fn xap_follow_verb(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 1 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: follow expects (\$runtime)')
	}
	mut rt := xap_runtime_of(args[0]) or {
		return mk_err('cx-err:CXER4859', 'E_XAP_RUNTIME_CLOSED: unknown runtime handle')
	}
	if !rt.has_journal_bind {
		return mk_elem('followed', [bus_attr_int('seq', 0), bus_attr_int('folded', 0)], [])
	}
	rt.fold_mu.lock()
	n := xap_follow_fold(mut rt, 0, mut env)
	if n > 0 {
		xap_ckpt_maybe_persist(mut rt)
	}
	seq := rt.journal_seq
	rt.fold_mu.unlock()
	if n > 0 {
		xap_push_live(rt.id, mut env)
	}
	return mk_elem('followed', [bus_attr_int('seq', i64(seq)), bus_attr_int('folded', i64(n))],
		[])
}

// xap_emit_receipt_fold is the cascade's POST-APPEND half for one prepared
// intent: fold it, in stream order. The caller holds rt.fold_mu.
//
// Bound (§3.1.1, #29): the append answered seq k. Another writer's entries may
// lie between the cursor and k: read the stream through k - 1, folding them in
// order, then fold this commit. The commit folds the envelope this runtime
// PUBLISHED, never the image the stream answers for it (§8.2a, RULED: 1310-d;
// cx-core-code#211): the caller held rt.fold_mu from the decision through the
// append, so neither the follow nor the barrier read entry k first. k at or
// below the cursor is an entry already folded, which folds nothing again.
fn xap_emit_receipt_fold(mut rt XapRuntime, p XapEmitPrep, receipt cx.Node, mut env MatchEnv) {
	mut hash := ''
	if rt.has_journal_bind && receipt.is_element() {
		k := receipt.element().attr('seq').u64()
		// §8.2a (#1310, RULED: 1310-a) — the receipt's content address is
		// threaded exactly as its seq is.
		hash = receipt.element().attr('hash')
		if k > 0 && k <= rt.journal_seq {
			return
		}
		if k > rt.journal_seq + 1 {
			xap_follow_fold(mut rt, k - 1, mut env)
		}
		// §8.2a (#1310, RULED: 1310-d) — a BOUND runtime folds the very node
		// it PUBLISHED, so a live commit and a §3.1.1 boot replay fold
		// identical values.
		xap_fold_committed(mut rt, p.envelope, hash, mut env)
		if k > rt.journal_seq {
			rt.journal_seq = k
		}
		return
	}
	// An UNBOUND runtime has no receipt and therefore no address; the read
	// refuses rather than answering over uncorrected records (1310-c). It has
	// no durable payload and folds the in-process event.
	folded := if rt.has_journal_bind { p.envelope } else { p.event }
	xap_fold_committed(mut rt, folded, hash, mut env)
}

// xap_emit_decide prepares one intent and answers the prepared intent, whether
// the decision read the fold, and the cursor it was decided at — the position
// its append must find the stream at. The caller holds rt.fold_mu.
fn xap_emit_decide(mut rt XapRuntime, intent cx.Node, opts cx.Node, mut env MatchEnv) (XapEmitPrep, bool, u64) {
	xap_decide_read_fold = 0
	p := xap_emit_prepare(mut rt, intent, opts, mut env)
	return p, xap_decide_read_fold != 0, rt.journal_seq
}

fn xap_emit_into(mut rt XapRuntime, intent cx.Node, opts cx.Node, mut env MatchEnv) ?cx.Node {
	if !rt.has_journal_bind {
		p := xap_emit_prepare(mut rt, intent, opts, mut env)
		if p.refused {
			return p.refusal
		}
		xap_emit_receipt_fold(mut rt, p, cx.mk_element(cx.Element{}), mut env)
		if rejection := xap_dispatch_handlers(mut rt, p.event, mut env) {
			xap_ckpt_maybe_persist(mut rt)
			return rejection
		}
		xap_ckpt_maybe_persist(mut rt)
		return p.event
	}
	// §3.1.1 commit order: PEP (in the decision) → durable append → fold. An
	// append failure means NOTHING folds — a commit that isn't durable didn't
	// happen. Both commit lanes (in-process emit, the web bridge) arrive here,
	// so authority is never double-recorded downstream.
	//
	// #29 (§3.1.1, §4.1): a decision that read the fold appends at the cursor
	// it was decided at (expect-pos); losing the stream to another writer
	// (CXER1114) follows and decides again. A decision that read none of the
	// fold is the same at every prefix and appends at the head.
	//
	// The decision, the append and the fold are one step under rt.fold_mu
	// (cx-core-code#211): the follow thread and the barrier move the cursor
	// only under it, so neither reads this commit's entry before the commit
	// folds the envelope it published.
	mut attempt := 0
	for {
		attempt++
		rt.fold_mu.lock()
		p, read_fold, c := xap_emit_decide(mut rt, intent, opts, mut env)
		if p.refused {
			rt.fold_mu.unlock()
			return p.refusal
		}
		att := if read_fold { xap_att_with_pos(p.att, c) } else { p.att }
		pr := fabric_stdlib_builtin('fabric-publish', [rt.journal_fab,
			bus_str(rt.journal_stream), p.envelope, att]) or {
			rt.fold_mu.unlock()
			return mk_err(xap_err_cascade_fault, 'E_XAP_CASCADE_FAULT: journal publish unavailable')
		}
		if is_err_value(pr) {
			if read_fold && xap_err_code_of(pr) == 'cx-err:CXER1114'
				&& attempt < xap_follow_attempts {
				n := xap_follow_fold(mut rt, 0, mut env)
				rt.fold_mu.unlock()
				if n > 0 {
					xap_push_live(rt.id, mut env)
				}
				continue
			}
			rt.fold_mu.unlock()
			// The sibling's refusal propagates AS-IS (N-IMPL-1 — e.g. the
			// journal's no-anonymous-appends invariant, or a fabric grant
			// denial). Nothing folds either way.
			return pr
		}
		xap_emit_receipt_fold(mut rt, p, pr, mut env)
		rt.fold_mu.unlock()
		// §2.1 step 3, RULED: 1294-c — the §4.5 handlers fire HERE:
		// synchronously, after the fold, before the checkpoint. After the
		// fold because a handler reads the runtime's state and must see the
		// act it was dispatched for; before the checkpoint so one persist
		// covers the act and everything its handlers committed. A rejection
		// (or the §4.1 cap) flows out of `emit` as the `[err]` xap.md:965
		// specifies, in place of the committed event.
		rejection := xap_dispatch_handlers(mut rt, p.event, mut env)
		rt.fold_mu.lock()
		xap_ckpt_maybe_persist(mut rt)
		rt.fold_mu.unlock()
		if r := rejection {
			return r
		}
		return p.event
	}
	return none
}

// xap_emit_batch_into commits a BATCH of intents through the one cascade:
// PEP per entry (in prepare), then the durable appends PIPELINED over a
// remote binding — ~one wire round-trip per batch instead of per event
// (#593). Embedded/unbound runtimes take the single path per entry (no RTT
// to save; one hot code path). Per-entry results in order: the committed
// event, or the refusal/append err. Folds happen in receipt order = send
// order; an erred append refuses THAT entry only (later receipts folded —
// the journal appended them).
//
// #29 (§3.1.1): the batch keeps its pipeline only while no decision in it
// read the fold — `expect-pos` does not compose with a fabric batch
// (fabric.md §13.1), so a batch with such a decision commits entry by entry
// through the single path, each at the cursor it was decided at.
fn xap_emit_batch_into(mut rt XapRuntime, intents []cx.Node, optss []cx.Node, mut env MatchEnv) []cx.Node {
	mut out := []cx.Node{len: intents.len, init: cx.mk_element(cx.Element{})}
	if !(rt.has_journal_bind && rt.journal_remote) || intents.len <= 1 {
		for i, it in intents {
			r := xap_emit_into(mut rt, it, optss[i], mut env) or {
				mk_err(xap_err_cascade_fault, 'E_XAP_CASCADE_FAULT: emit unavailable')
			}
			out[i] = r
		}
		return out
	}
	mut preps := []XapEmitPrep{cap: intents.len}
	rt.fold_mu.lock()
	xap_decide_read_fold = 0
	for i, it in intents {
		preps << xap_emit_prepare(mut rt, it, optss[i], mut env)
	}
	read_fold := xap_decide_read_fold != 0
	rt.fold_mu.unlock()
	if read_fold {
		for i, it in intents {
			r := xap_emit_into(mut rt, it, optss[i], mut env) or {
				mk_err(xap_err_cascade_fault, 'E_XAP_CASCADE_FAULT: emit unavailable')
			}
			out[i] = r
		}
		return out
	}
	mut env_batch := []cx.Node{}
	mut att_batch := []cx.Node{}
	mut idxs := []int{}
	for i, p in preps {
		if p.refused {
			out[i] = p.refusal
			continue
		}
		env_batch << p.envelope
		att_batch << p.att
		idxs << i
	}
	if idxs.len > 0 {
		// #211: the batch's entries are registered as this runtime's own before
		// the lock is released for any handler, so a follow, a barrier or a
		// handler's own commit that reads past one folds the envelope it
		// published (xap_fold_followed), and its receipt then folds nothing.
		rt.fold_mu.lock()
		receipts := fab_batch_publish(rt.journal_fab, rt.journal_stream, env_batch, att_batch)
		for k, r in receipts {
			if r.is_element() && !is_err_value(r) {
				rt.own_pending[r.element().attr('seq').u64()] = preps[idxs[k]].envelope
			}
		}
		rt.fold_mu.unlock()
		for k, r in receipts {
			i := idxs[k]
			if r.is_element() && is_err_value(r) {
				out[i] = r
				continue
			}
			rt.fold_mu.lock()
			if r.is_element() {
				rt.own_pending.delete(r.element().attr('seq').u64())
			}
			xap_emit_receipt_fold(mut rt, preps[i], r, mut env)
			rt.fold_mu.unlock()
			// RULED: 1294-c — the pipelined lane dispatches per entry too, in
			// receipt order (= send order). A batch is a transport
			// optimisation; it does not get a different cascade.
			if rejection := xap_dispatch_handlers(mut rt, preps[i].event, mut env) {
				out[i] = rejection
				continue
			}
			out[i] = preps[i].event
		}
	}
	rt.fold_mu.lock()
	xap_ckpt_maybe_persist(mut rt)
	rt.fold_mu.unlock()
	return out
}

// xap-state returns the live fold over the runtime's journal projected by CXPath
// — a present sequence (absence/empty when nothing is there, never null).
fn xap_state(args []cx.Node, mut env MatchEnv) ?cx.Node {
	rt := xap_runtime_of(args[0]) or {
		return mk_err('cx-err:CXER4859', 'E_XAP_RUNTIME_CLOSED: unknown runtime handle')
	}
	path := if args.len > 1 { xap_arg_name(args[1]) } else { '' }
	if args.len > 2 && args[2].is_map_node() {
		if av := map_get_node(args[2], 'acts') {
			if xap_arg_name(av) == 'true' {
				return xap_state_acts(rt, path, args[2])
			}
		}
	}
	// cx-private#1837 (xap.md §3.1.2) — a materialized noun's plain read is
	// its current state as it stands: no re-fold, no re-merge of history.
	// A temporal read ({at-seq, valid-at}) projects the detail records below.
	if cur := rt.current[path] {
		mut temporal := false
		if args.len > 2 && args[2].is_map_node() {
			if _ := map_get_node(args[2], 'at-seq') {
				temporal = true
			}
			if _ := map_get_node(args[2], 'valid-at') {
				temporal = true
			}
		}
		if !temporal && path !in rt.summaries {
			if cur.len == 0 {
				return store.jrn_empty()
			}
			mut recs := []cx.Node{cap: cur.len}
			for c in cur {
				recs << c.rec
			}
			return store.jrn_seq(recs)
		}
	}
	mut entries := xap_slice_view(rt, path)
	// §4.12 (#1305, RULED: 1308-CG-5) — a derived noun carrying a [fold] is
	// its OWN producer: nothing appends to its route, and the slice is
	// RECOMPUTED from its sources' current slices on read. Pure and
	// deterministic by W13, so the recomputation is the same answer every
	// time; a bound [deriver] overrides it and its appended route wins.
	if entries.len == 0 && rt.has_grammar {
		if folded := xap_fold_slice(rt, path, mut env) {
			entries = folded.clone()
		}
	}
	// §4.7 (#1306, RULED: 1308-CG-6) — the BITEMPORAL projection, in stream
	// 8's own names: `{at-seq: N, valid-at: T}`. `at-seq` folds to a point in
	// the journal (the records committed at or before N); `valid-at` keeps the
	// records whose declared half-open [valid-from, valid-to) contains T.
	// `as-of` is deliberately NOT minted — core/bitemporal.md L118 names the
	// read `{at-seq, valid-at}`, and one spelling is the point.
	//
	// §8.2a (#1310, RULED: 1310-a/b/c) — ONE projection for both axes, so the
	// §2.9 correction taxonomy the journal already folds is folded here too. A
	// given `valid-at` ENGAGES it; `at-seq` alone stays the raw TX cut.
	if args.len > 2 && args[2].is_map_node() {
		opts := args[2]
		mut has_cut := false
		mut at_seq := u64(0)
		mut has_vt := false
		mut at := ''
		if sv := map_get_node(opts, 'at-seq') {
			has_cut = true
			at_seq = xap_arg_name(sv).u64()
		}
		if vv := map_get_node(opts, 'valid-at') {
			has_vt = true
			at = xap_arg_name(vv)
		}
		if has_cut || has_vt {
			projected, perr, pok := xap_temporal_project(rt, path, entries, has_cut,
				at_seq, has_vt, at)
			if !pok {
				return perr
			}
			entries = projected.clone()
		}
	}
	entries = xap_merge_by_identity(rt, path, entries)
	if entries.len == 0 {
		return store.jrn_empty()
	}
	return store.jrn_seq(entries)
}

// xap_fold_slice recomputes a folded derived noun's slice (§4.12, RULED:
// 1308-CG-5) from its sources' CURRENT slices. The comprehension is pure by
// W13, so the recomputation is deterministic and the ONE-traversal contract
// holds; the sources are bound by their qualified names, exactly as the
// comprehension's `[in $x 'feature/noun']` generators name them.
//
// Returns none when the path names no folded derived noun — every other slice
// read is unchanged.
fn xap_fold_slice(rt &XapRuntime, bind string, mut env MatchEnv) ?[]cx.Node {
	bare := bind.all_after_last('/')
	ns := xap_gc_child(rt.grammar, 'nouns') or { return none }
	for ne in xap_gc_children(ns, 'noun') {
		qn := el_attr_str(ne, 'name')
		if qn.all_after_last('/') != bare || el_attr_str(ne, 'derived') != 'true' {
			continue
		}
		fe := xap_gc_child(ne, 'fold') or { return none }
		src := xap_gc_text_item(fe).trim_space()
		if src == '' {
			return none
		}
		// The generators name their sources by QUALIFIED NOUN — a NAME the
		// host resolves, not a value the language knows — so the names are
		// rewritten to bindings first and each binding carries that noun's own
		// current slice. The rewrite is structural (the spans come from the
		// parsed generators), so a qualified name appearing as data elsewhere
		// in the fragment is untouched.
		body, names := planar_bind_literal_sources(src, '__cxsrc_') or { return none }
		mut ctx := map[string]cx.Node{}
		for qref, bname in names {
			ctx[bname] = store.jrn_seq(xap_slice_view(rt, '/' + qref.all_after_last('/')))
		}
		out := eval_pure_predicate(body, ctx, mut env) or { return none }
		if is_err_value(out) {
			return none
		}
		// the comprehension answers a SEQUENCE; the slice is its records. The
		// program BODY wraps a single top-level expression, so the wrapper
		// comes off first and `iterate` then reads the sequence itself.
		return code.iterate_pub(unwrap_single_item(out))
	}
	return none
}

// ── §8.2a the bitemporal read — {at-seq, valid-at} over the xap slice ──────
//
// One projection, mirroring the journal's own `jrn_temporal_project`
// (vcx/platform/stdlib_journal.v) stage for stage, because the xap slice IS a
// projection of the journal and a projection that disagrees with its source
// about what the record says is a second store with the same name (#1310).
// The stages: the `at-seq` TX cut; the §2.9 as-of collapse over the in-cut
// [supersedes] linkages (a :correction drops its target across its whole
// extent, an :amendment clamps its target's valid-to to the amender's own
// valid-from, earliest clamp wins); then the `valid-at` filter over the
// survivors. `at-seq` ALONE never parses a payload — the raw TX cut is
// byte-identical to what it always was (journal.md §3.8 quadrants 1-2).
//
// Two things are xap's own, and only two. The axis field NAMES come from the
// attached grammar (§4.7) instead of the journal's reserved `valid-from=` /
// `valid-to=` attributes, because that is where an xap noun declares them.
// And the record's content address is not on the record: it is kept BESIDE
// the slice (`state_hash`, RULED: 1310-a), so the fold never stamps a
// bookkeeping field into a record the vocabulary never declared.
//
// The refusals are the journal's, verbatim (CXER4618): they name the same
// defects with the same words, differing only in the offender's label.

// xap_slice_meta answers the per-record bookkeeping in lockstep with what a
// slice READ observes (xap_slice_view's summary + detail records): each
// record's commit seq, journal content address and §2.9 linkage. `lead` is
// the number of leading view entries that are NOT records — the compaction
// summary, which stands for records already folded away and carries none of
// the three.
//
// `ok=false` means the lists have drifted out of lockstep, or the entries did
// not come from the appended slice at all (a RECOMPUTED derived noun, §4.12,
// has no committed records): every projection stage then treats the slice as
// carrying no bookkeeping, which makes the collapse inert rather than wrong.
fn xap_slice_meta(rt &XapRuntime, bind string, entries []cx.Node) (int, []u64, []string, []cx.Node, bool) {
	seqs := rt.state_seq[bind] or { return 0, []u64{}, []string{}, []cx.Node{}, false }
	details := rt.state[bind] or { return 0, []u64{}, []string{}, []cx.Node{}, false }
	hashes := rt.state_hash[bind] or { return 0, []u64{}, []string{}, []cx.Node{}, false }
	links := rt.state_link[bind] or { return 0, []u64{}, []string{}, []cx.Node{}, false }
	if seqs.len != details.len || hashes.len != details.len || links.len != details.len {
		return 0, []u64{}, []string{}, []cx.Node{}, false
	}
	if entries.len < details.len {
		return 0, []u64{}, []string{}, []cx.Node{}, false
	}
	return entries.len - details.len, seqs, hashes, links, true
}

// xap_axis_bounds extracts the half-open [lo, hi) bounds a record declares on
// the noun's axis fields, decoded to comparable NANOSECONDS through the
// journal's own `jrn_vt_instant` (RULED: 1310-b). Lexicographic comparison of
// the carriers — what this read did before — is not sound across mixed
// date/datetime grains, fractional seconds and UTC offsets, and it made the
// amendment clamp (carried in ns) disagree with the filter inside one
// function. An ABSENT field is the open end (core/bitemporal.md L115).
// `label` names the offender in the CXER4618 refusal.
fn xap_axis_bounds(e cx.Node, from_f string, to_f string, label string) (i64, i64, cx.Node, bool) {
	mut lo := store.jrn_vt_neg_inf
	mut hi := store.jrn_vt_pos_inf
	if from_f != '' {
		if fv := map_get_node(e, from_f) {
			if fv.is_null() {
				return 0, 0, mk_err(store.jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: ${from_f} is null — an open end is the ABSENT field (${label})'), false
			}
			fvs := xap_arg_name(fv)
			// an EMPTY carrier is how an absent field reaches a map record
			// (written with no value): the open end, not a fault.
			if fvs != '' {
				lo = store.jrn_vt_instant(fvs) or {
					return 0, 0, mk_err(store.jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: ${from_f} is not a date/datetime (${label})'), false
				}
			}
		}
	}
	if to_f != '' {
		if tv := map_get_node(e, to_f) {
			tvs := xap_arg_name(tv)
			if tv.is_null() {
				return 0, 0, mk_err(store.jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: ${to_f} is null — an open end is the ABSENT field (${label})'), false
			}
			// an EMPTY carrier is the absent field's spelling on a map record
			// (the field was written with no value): the open end, not a fault.
			if tvs != '' {
				hi = store.jrn_vt_instant(tvs) or {
					return 0, 0, mk_err(store.jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: ${to_f} is not a date/datetime (${label})'), false
				}
			}
		}
	}
	if lo != store.jrn_vt_neg_inf && hi != store.jrn_vt_pos_inf && lo >= hi {
		return 0, 0, mk_err(store.jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: ${from_f} must be before ${to_f} (half-open [from, to)) (${label})'), false
	}
	return lo, hi, store.jrn_null(), true
}

// xap_temporal_project is the whole §8.2a read. Returns (out, errnode, ok).
fn xap_temporal_project(rt &XapRuntime, bind string, entries []cx.Node, has_cut bool, at_seq u64, has_vt bool, at string) ([]cx.Node, cx.Node, bool) {
	lead, seqs, hashes, links, meta_ok := xap_slice_meta(rt, bind, entries)
	// The TX cut. A compaction SUMMARY has no seq of its own, so it is kept at
	// every N: a read never sees less than what compaction has already made
	// permanent. `keep` records which view index each survivor came from, so
	// the collapse below can still reach its bookkeeping.
	mut keep := []int{cap: entries.len}
	for i in 0 .. entries.len {
		if has_cut && meta_ok && i >= lead {
			if seqs[i - lead] > at_seq {
				continue
			}
		}
		keep << i
	}
	if !has_vt {
		mut cut := []cx.Node{cap: keep.len}
		for i in keep {
			cut << entries[i]
		}
		return cut, store.jrn_null(), true
	}
	// The instant the caller asked about is the CALLER's argument, so a
	// malformed one is an arg fault (the journal draws the same line: the
	// chain's vocabulary refuses CXER4618, the caller's own args do not).
	// Decoded to nanoseconds here once, for the same reason the carriers are
	// (RULED: 1310-b).
	at_ns := store.jrn_vt_instant(at) or {
		return []cx.Node{}, mk_err(xap_err_arg_invalid, 'E_XAP: state valid-at is not a date/datetime: "${at}"'), false
	}
	// The axis field names come from the attached grammar — the noun declares
	// them (§4.7) — so a runtime with no grammar, or a noun that declares no
	// axis, filters nothing rather than guessing which field meant time. The
	// COLLAPSE still runs: dropping a corrected record needs no axis.
	mut from_f := ''
	mut to_f := ''
	if rt.has_grammar {
		from_f, to_f = xap_axis_fields(rt.grammar, bind)
	}
	// Pass 1 — the collapse maps from the in-cut correctors. A corrector's own
	// later supersession never restores its target (dropped-ness is membership
	// in ANY in-cut correction's target set).
	mut dropped := map[string]bool{}
	mut clamps := map[string]i64{}
	mut any_link := false
	for i in keep {
		if !meta_ok || i < lead {
			continue
		}
		link := links[i - lead]
		if !link.is_element() || link.element().name != 'supersedes' {
			continue
		}
		any_link = true
		label := 'seq ${seqs[i - lead]}'
		h, _, hp := store.jrn_attr_lookup(link.element(), 'hash')
		r, rdt, rp := store.jrn_attr_lookup(link.element(), 'relation')
		if !hp || h == '' {
			return []cx.Node{}, mk_err(store.jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: supersedes missing hash= (${label})'), false
		}
		if !h.contains(':') {
			return []cx.Node{}, mk_err(store.jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: supersedes hash= is not a content address (${label})'), false
		}
		if !rp || rdt != 'atom' || r !in ['correction', 'amendment'] {
			return []cx.Node{}, mk_err(store.jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: relation must be the atom :correction or :amendment (${label})'), false
		}
		if r == 'correction' {
			dropped[h] = true
			continue
		}
		// :amendment closes the target at the amender's OWN valid-from —
		// absent, the close point is undefined. On the xap slice the amender's
		// valid-from is its declared valid-from AXIS FIELD; a noun that
		// declares no axis has no close point to offer.
		if from_f == '' {
			return []cx.Node{}, mk_err(store.jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: an :amendment requires its own valid-from (the close point) — this noun declares no axis= field (${label})'), false
		}
		avf := map_get_node(entries[i], from_f) or {
			return []cx.Node{}, mk_err(store.jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: an :amendment requires its own valid-from (the close point) (${label})'), false
		}
		if avf.is_null() {
			return []cx.Node{}, mk_err(store.jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: an :amendment requires its own valid-from (the close point) (${label})'), false
		}
		ns := store.jrn_vt_instant(xap_arg_name(avf)) or {
			return []cx.Node{}, mk_err(store.jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: ${from_f} is not a date/datetime (${label})'), false
		}
		if h !in clamps || ns < clamps[h] {
			clamps[h] = ns
		}
	}
	// 1310-c — an ENGAGED read over a slice carrying a linkage it cannot
	// RESOLVE refuses, naming the missing thing. A silent skip is the very
	// failure this read was built to fix, reproduced one layer along: the
	// answer would be over uncorrected records and would look right.
	if any_link {
		if !rt.has_journal_bind {
			return []cx.Node{}, mk_err(store.jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: a [supersedes] names an entry by CONTENT ADDRESS and this runtime has no journal binding, so nothing can be corrected — bind one with journal: on [$xap:run]'), false
		}
		for i in keep {
			if !meta_ok || i < lead {
				continue
			}
			if hashes[i - lead] == '' {
				return []cx.Node{}, mk_err(store.jrn_err_temporal, 'E_JOURNAL_TEMPORAL_INVALID: the record committed at seq ${seqs[i - lead]} carries no content address, so a [supersedes] cannot be resolved against it'), false
			}
		}
	}
	// Pass 2 — the valid-at filter over the surviving records. The filter
	// itself applies to every map-shaped entry exactly as it always did: a
	// RECOMPUTED derived slice (§4.12) has no committed bookkeeping, and a
	// compaction summary has none of its own, but both are still judged by
	// the axis the noun declares. Only the COLLAPSE needs the bookkeeping,
	// and a record without it is simply uncorrectable.
	mut out := []cx.Node{cap: keep.len}
	for i in keep {
		e := entries[i]
		has_meta := meta_ok && i >= lead
		mut hash := ''
		mut label := 'record ${i + 1}'
		if has_meta {
			hash = hashes[i - lead]
			label = 'seq ${seqs[i - lead]}'
		}
		if hash != '' && hash in dropped {
			continue
		}
		if !e.is_map_node() {
			out << e // a compaction summary is not a record with a validity
			continue
		}
		if from_f == '' && to_f == '' {
			out << e // the noun declares no axis: filtered by nothing
			continue
		}
		lo, mut hi, verr, vok := xap_axis_bounds(e, from_f, to_f, label)
		if !vok {
			return []cx.Node{}, verr, false
		}
		if hash != '' && hash in clamps && clamps[hash] < hi {
			hi = clamps[hash]
		}
		if lo <= at_ns && at_ns < hi {
			out << e
		}
	}
	return out, store.jrn_null(), true
}

// xap_axis_fields answers the (valid-from, valid-to) field names the noun
// behind a bind path declares (§4.7). The bind is the noun's route
// (`/<noun>`), so the qualified noun is the grammar's entry whose bare name
// matches; a bind naming no noun of the grammar declares no axis.
fn xap_axis_fields(g cx.Element, bind string) (string, string) {
	bare := bind.all_after_last('/')
	ns := xap_gc_child(g, 'nouns') or { return '', '' }
	for ne in xap_gc_children(ns, 'noun') {
		if el_attr_str(ne, 'name').all_after_last('/') != bare {
			continue
		}
		mut from_f := ''
		mut to_f := ''
		for fe in xap_gc_children(ne, 'field') {
			match el_attr_str(fe, 'axis') {
				'valid-from' { from_f = el_attr_str(fe, 'name') }
				'valid-to' { to_f = el_attr_str(fe, 'name') }
				else {}
			}
		}
		return from_f, to_f
	}
	return '', ''
}

// xap_coord_fabric resolves the runtime's transient-plane carrier: an
// embedded fabric over a mem:// journal, opened lazily on the first publish
// (a runtime that never coordinates never opens one). mem:// is
// capability-free, so the coord verbs keep their pre-migration authority
// posture — wiring-time, never per-frame.
fn xap_coord_fabric(mut rt XapRuntime) cx.Node {
	if rt.has_coord_fab {
		return rt.coord_fab
	}
	tenant := if rt.tenant == '' { 'xap' } else { rt.tenant }
	jn := store.journal_stdlib_builtin('journal-open', [bus_str('mem://xap-coord-${rt.id}'),
		bus_str(tenant)]) or {
		return mk_err(xap_err_arg_invalid, 'E_XAP: coord fabric journal-open unavailable')
	}
	if is_err_value(jn) {
		return jn
	}
	fe := fabric_open([jn])
	if is_err_value(fe) {
		return fe
	}
	rt.coord_fab = fe
	rt.has_coord_fab = true
	return fe
}

// xap_coord_key is the fabric §19.4 tenant-first channel key: the runtime's
// tenant is the leading structural segment, the caller's `<scope>/<name>`
// channel follows.
fn xap_coord_key(rt &XapRuntime, channel string) string {
	tenant := if rt.tenant == '' { 'xap' } else { rt.tenant }
	return '${tenant}/${channel}'
}

// xap-coord-publish (runtime, channel, frame) — #25 Tier-2: publish ephemeral
// interaction state (viewport/selection/hover) to a transient coordination
// channel — a fabric transient-plane emit (#531 P2; fabric.md §12
// generalizes exactly this pattern). LATEST-WINS (not appended) and held
// outside rt.log — it never flows through the journal or the PEP-gated
// cascade, and is out of audit by design
// (spec/_archived/xap_feature_augmentation.md §3.2). Authorization is a
// wiring-time concern (the subscribing feature's capability), not per-frame.
fn xap_coord_publish(args []cx.Node) ?cx.Node {
	if args.len < 3 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: coord-publish expects (runtime, channel, frame)')
	}
	mut rt := xap_runtime_of(args[0]) or {
		return mk_err('cx-err:CXER4859', 'E_XAP_RUNTIME_CLOSED: unknown runtime handle')
	}
	channel := xap_arg_name(args[1])
	if channel == '' {
		return mk_err(xap_err_arg_invalid, 'E_XAP: coord-publish channel must be a non-empty string')
	}
	fe := xap_coord_fabric(mut rt)
	if is_err_value(fe) {
		return fe
	}
	r := fabric_emit([fe, bus_str(xap_coord_key(rt, channel)), args[2]])
	if is_err_value(r) {
		return r
	}
	return args[2] // the pre-migration return contract: the published frame
}

// xap-coord-read (runtime, channel) — read the latest frame on a coordination
// channel (or empty if none published): a fabric transient-plane read. The
// augmenting feature's live read of the augmented feature's ephemeral state
// (#25 Tier-2). A runtime that never published reads empty without opening a
// carrier.
fn xap_coord_read(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: coord-read expects (runtime, channel)')
	}
	rt := xap_runtime_of(args[0]) or {
		return mk_err('cx-err:CXER4859', 'E_XAP_RUNTIME_CLOSED: unknown runtime handle')
	}
	channel := xap_arg_name(args[1])
	if !rt.has_coord_fab {
		return store.jrn_empty()
	}
	return fabric_read([rt.coord_fab, bus_str(xap_coord_key(rt, channel))])
}

// ── §4.5 intent handlers (RULED: 1294-a…f, 1294-a2, 1294-g, 1294-h) ───────
//
// `[$xap:on RT PATTERN HANDLER]` registers a handler that fires on every
// COMMITTED act of the runtime. Until this landing the verb was a four-line
// stub that read none of its arguments and returned `null`: a `scope=public`
// verb that accepted a registration and discarded it (#1294). Every decision
// below is ruled, and the ruling is cited beside the code that carries it.
//
//   1294-a   the pattern is matched over the act's QUALIFIED VERB, and xap
//            owns that comparison. The bus is untouched — Ring-1 semantics do
//            not bend for a Ring-2 caller — so §3.4's "thin wrap of
//            [$bus:on …]" sentence is DELETED rather than implemented.
//   1294-a2  a [?quote]d element pattern DESTRUCTURES and BINDS, through the
//            same engine [?match] uses (`code.match_data_pattern`).
//   1294-b   the handler receives the COMMITTED event — the value `emit`
//            itself returns — never the pre-commit intent.
//   1294-c   dispatch is SYNCHRONOUS, inside `xap_emit_into`, AFTER the fold,
//            with a per-runtime depth counter and the §4.1 cap.
//   1294-e   exceeding the cap is `CXER4851 E_XAP_INTENT_REJECTED`, and the
//            rejection is appended to the stream.
//   1294-g   `on` returns a `[subscription id=…]` handle; `[$xap:off]` cancels.
//   1294-h   THREE arguments always — the runtime is never ambient.

// xap_handler_depth_cap is the §4.1 handler re-entry cap: how deep a
// handler-emitted act may cascade before the runtime refuses it.
//
// Why a constant, and why not 1: a handler that emits is the POINT of the
// surface (an intent triggers a follow-on act), so one level cannot be the
// limit; and a runaway cascade must die at a bound the operator can read in
// the refusal, so the bound is a named constant quoted in the message rather
// than a tuned knob. Depth is counted on the RUNTIME, not per handler, so the
// cap bounds the whole cascade however the handlers chain.
const xap_handler_depth_cap = 8

const xap_err_intent_rejected = 'cx-err:CXER4851' // E_XAP_INTENT_REJECTED (§4.5, RULED: 1294-e)

// XapHandler is one live registration. The pattern is kept AS DATA (never
// pre-compiled to a program node) because three of the four §4.5 forms are
// values — an atom, a string, a callable — and the fourth is the CXDM image
// of an element pattern, which `code.match_data_pattern` lowers at match time
// with the same `data_to_program_node` [?eval] uses.
struct XapHandler {
	id      string
	pattern cx.Node
	handler cx.Node
mut:
	active bool
}

// xap_pattern_is_registrable admits exactly the four §4.5 pattern forms
// (1294-a / 1294-a2) and nothing else.
//
// It refuses at REGISTRATION rather than going quiet at dispatch, and that is
// the whole lesson of #1294: a registration that can never fire must fail
// where the author can see it, not once per uncommitted act forever after.
// Order matters — a callable is a closure sentinel ELEMENT, so the predicate
// test comes before the element test.
fn xap_pattern_is_registrable(p cx.Node) bool {
	if is_fn_value(p) {
		return true
	}
	if p.is_element() {
		return true
	}
	return xap_pattern_verb_slot(p) != ''
}

// xap_pattern_verb_slot reads a pattern's VERB SLOT — its first positional
// item, when that item names a verb — and returns '' when it does not.
//
// It has to read TWO spellings of the same thing, and that is measured, not
// defensive. A pattern written directly as data carries a BARE atom:
//
//   [$xap:on $rt [do :create] H]      → items[0] is the atom scalar :create
//
// while `[?quote]`'s lift wraps every scalar in its codec element, so the
// SAME pattern arrives as:
//
//   [$xap:on $rt [?quote [do :create]] H]  → items[0] is [cx:atom 'create']
//
// (verified against the binary: `[?quote [do :create [id $x]]]` renders
// `[do [cx:atom 'create'] [id $x]]`). Reading only the bare form would make
// the quoted spelling — the one 1294-a2 requires for hole binding — take the
// verb through the generic matcher as a type-strict atom literal, which then
// cannot match a QUALIFIED act verb (a string) at all. So both spellings
// resolve to the same text here, and 1294-a's one comparison applies to both.
fn xap_pattern_verb_slot(n cx.Node) string {
	if v := xap_cx_codec_text(n) {
		return v
	}
	return xap_verb_name(n)
}

// xap_cx_codec_text unwraps a `[?quote]` scalar codec element — `[cx:atom X]`,
// `[cx:str X]` — to its text. Any other element (an act field like `[id $x]`,
// a nested pattern) is NOT a verb slot and yields none.
fn xap_cx_codec_text(n cx.Node) ?string {
	if !n.is_element() {
		return none
	}
	el := n.element()
	if el.name != 'cx:atom' && el.name != 'cx:str' {
		return none
	}
	for it in el.items {
		if t := xap_scalar_text(it) {
			return t
		}
	}
	return none
}

// xap_is_quoted_scalar says whether a node is a `[?quote]` scalar codec
// element. A plain boolean rather than an Option comparison: the pinned V
// fork's `?T == none` support is not something this file should depend on.
fn xap_is_quoted_scalar(n cx.Node) bool {
	if _ := xap_cx_codec_text(n) {
		return true
	}
	return false
}

// xap_scalar_text reads a scalar / text node's text, or none.
fn xap_scalar_text(n cx.Node) ?string {
	t := xap_verb_name(n)
	if t == '' {
		return none
	}
	return t
}

// xap_verb_matches is 1294-a's verb comparison, and it is xap's own rather
// than the generic matcher's.
//
// A pattern may be written bare (`:create`) or qualified (`'thing/create'`),
// while the act's verb is QUALIFIED whenever a grammar is attached: §8.2 has
// `xap_emit_prepare` rewrite `items[0]` to the resolved qualified name. An
// exact compare alone would therefore make the BARE form — the spelling every
// spec example uses (`xap.md:3189`, `journal.md:1746`) — dead the moment a
// grammar is attached, which cannot be what 1294-a means by listing both
// spellings as forms of one pattern language. So a bare pattern also matches a
// qualified verb's LOCAL name.
//
// A QUALIFIED pattern stays exact: it names one noun's verb, and matching
// another noun's like-named verb would silently widen an audit-bearing
// registration.
fn xap_verb_matches(pat string, verb string) bool {
	if pat == '' {
		return false
	}
	if pat == verb {
		return true
	}
	if pat.contains('/') {
		return false
	}
	return verb.contains('/') && verb.all_after_last('/') == pat
}

// xap_act_of returns the ACT inside a committed event. `xap_emit_prepare`
// builds two shapes — `[event actor=… ACT]` when an actor was resolved, the
// bare act otherwise — and the pattern always matches the ACT, because the
// verb and the fields are the act's. The HANDLER still receives the whole
// event (1294-b): the actor is the authority basis and a handler that cannot
// see it cannot be written correctly.
fn xap_act_of(event cx.Node) cx.Node {
	if event.is_element() && event.element().name == 'event' {
		for it in event.element().items {
			if it.is_element() {
				return it
			}
		}
	}
	return event
}

// xap_handler_matches answers whether one registration fires for one
// committed event, and with which hole bindings.
//
// The split between xap and the engine is the one 1294-a and 1294-a2 state
// together: xap owns the QUALIFIED-VERB comparison, and `[?match]`'s engine
// owns the destructuring of everything else. So for an element pattern the
// verb slot is compared here and then DROPPED from both sides, and the
// remainder — head name, attributes, body — goes to `match_data_pattern` in
// one call.
fn xap_handler_matches(h XapHandler, event cx.Node, mut env MatchEnv) (bool, map[string]cx.Node) {
	empty := map[string]cx.Node{}
	if is_fn_value(h.pattern) {
		// Form 4 — an arity-1 predicate over the COMMITTED EVENT. A
		// predicate that faults is a NON-match, not a cascade fault: one
		// bad registration must not be able to refuse every act.
		r := apply_fn_value(h.pattern, [event], mut env) or { return false, empty }
		return xap_truthy(r), empty
	}
	act := xap_act_of(event)
	// A top-level `[cx:atom …]` / `[cx:str …]` is a QUOTED verb, not an
	// element pattern whose head is `cx:atom` — `[?quote :create]` and
	// `:create` must mean the same registration.
	if h.pattern.is_element() && !xap_is_quoted_scalar(h.pattern) {
		if !act.is_element() {
			return false, empty
		}
		pel := h.pattern.element()
		ael := act.element()
		if pel.name != ael.name {
			return false, empty
		}
		mut pitems := pel.items.clone()
		mut aitems := ael.items.clone()
		// The first positional item is the VERB slot when the pattern writes
		// it as a scalar — `[do :create …]` / `[do 'thing/create' …]`, the
		// "first item" form of 1294-a. A pattern whose first item is an
		// element or a hole names no verb and constrains the body only.
		if pitems.len > 0 {
			pv := xap_pattern_verb_slot(pitems[0])
			if pv != '' {
				av := if aitems.len > 0 { xap_verb_name(aitems[0]) } else { '' }
				if !xap_verb_matches(pv, av) {
					return false, empty
				}
				pitems = pitems[1..].clone()
				aitems = aitems[1..].clone()
			}
		}
		rp := cx.mk_element(cx.Element{
			name:  pel.name
			attrs: pel.attrs
			items: pitems
		})
		ra := cx.mk_element(cx.Element{
			name:  ael.name
			attrs: ael.attrs
			items: aitems
		})
		holes := match_data_pattern(rp, ra) or { return false, empty }
		return true, holes
	}
	// Forms 1 and 2 — the verb alone, bare atom or qualified string.
	mut act_verb := ''
	if act.is_element() && act.element().items.len > 0 {
		act_verb = xap_verb_name(act.element().items[0])
	}
	return xap_verb_matches(xap_pattern_verb_slot(h.pattern), act_verb), empty
}

// xap_sub_elem builds the `[subscription id=… state=… on-close="xap/off"]`
// handle `on` returns (RULED: 1294-g). It mirrors `[$bus:on]`'s handle shape
// (`bus_sub_elem`) deliberately — one subscription vocabulary on the platform,
// so a reader who knows the bus's handle knows this one — minus the `handle=`
// attribute, which names a bus and has no referent here, and minus `topic=`,
// because an xap pattern is not a bus topic (`[$bus:topic [do 'thing/create']]`
// is `:do` for every act, which is exactly why 1294-a gave xap its own
// matcher).
fn xap_sub_elem(h XapHandler) cx.Node {
	return mk_elem('subscription', [
		mk_attr('id', h.id),
		mk_attr('state', if h.active { 'active' } else { 'cancelled' }),
		mk_attr('on-close', 'xap/off'),
	], [])
}

// xap_on registers an intent handler on the runtime's committed acts.
fn xap_on(args []cx.Node, mut env MatchEnv) ?cx.Node {
	// RULED: 1294-h — three arguments ALWAYS, and the refusal NAMES the
	// runtime, because the two spec examples that omitted it (`xap.md:3122`,
	// `journal.md:1746`) are what taught the ambient reading. An ambient
	// runtime is a hidden global in a process `[$xap:run]` explicitly allows
	// several of.
	if args.len < 3 {
		return mk_err(xap_err_arg_invalid,
			'E_XAP: on expects (runtime, pattern, handler) — three arguments always; the runtime is never ambient (§4.5)')
	}
	mut rt := xap_runtime_of(args[0]) or {
		return mk_err('cx-err:CXER4859', 'E_XAP_RUNTIME_CLOSED: unknown runtime handle')
	}
	pattern := args[1]
	handler := args[2]
	if !is_fn_value(handler) {
		return mk_err(xap_err_arg_invalid, 'E_XAP: on handler must be callable')
	}
	if !xap_pattern_is_registrable(pattern) {
		return mk_err(xap_err_arg_invalid,
			'E_XAP: on pattern must be a verb atom (:create), a qualified verb string (\'thing/create\'), a [?quote]d act pattern ([do :create [id \$x]]) or an arity-1 predicate (§4.5)')
	}
	rt.handler_seq++
	h := XapHandler{
		id:      'xh-${rt.handler_seq}'
		pattern: pattern
		handler: handler
		active:  true
	}
	rt.handlers << h
	return xap_sub_elem(h)
}

// xap_off cancels a registration by `[subscription]` handle or by id string
// (RULED: 1294-g). Idempotent by VALUE, never a fault: `true` iff an active
// registration was found and cancelled, `false` when it was already cancelled
// or never existed — the same contract `[$bus:off]` has, for the same reason
// (a canceller must not have to race the thing it is cancelling).
fn xap_off(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: off expects (runtime, subscription|id)')
	}
	mut rt := xap_runtime_of(args[0]) or {
		return mk_err('cx-err:CXER4859', 'E_XAP_RUNTIME_CLOSED: unknown runtime handle')
	}
	mut target := ''
	if args[1].is_element() && args[1].element().name == 'subscription' {
		target = el_attr_str(*args[1].element(), 'id')
	} else {
		target = xap_verb_name(args[1])
	}
	if target == '' {
		return mk_err(xap_err_arg_invalid, 'E_XAP: off expects a [subscription] or an id string')
	}
	// `for mut h in …` rather than an index assignment: it is the idiom
	// bus_off already uses on the same shape, and V is happier mutating the
	// loop variable than indexing a field array it is iterating.
	for mut h in rt.handlers {
		if h.id == target {
			if !h.active {
				return xap_bool_node(false)
			}
			h.active = false
			return xap_bool_node(true)
		}
	}
	return xap_bool_node(false)
}

// xap_bool_node builds a real boolean scalar. `off` declares
// `[returns boolean]`, so it must answer with one — a 'true' TEXT node would
// read as a string to every caller that tests it.
fn xap_bool_node(b bool) cx.Node {
	return cx.mk_bool(b)
}

// xap_dispatch_handlers fires the runtime's matching handlers for one
// committed event (RULED: 1294-c): synchronously, inside the cascade, AFTER
// the fold, in registration order.
//
// Registration order IS the dispatch order, because nothing here has a
// priority vocabulary: the bus's `priority:` option is the bus's, and minting
// a second one would be the parallel surface 1294-a refused. The list is
// snapshotted before the walk, so a handler that registers or cancels another
// does not change who fires for THIS event — the only reading under which a
// handler's own registrations are observable in a defined order.
//
// Two things make this function return a value rather than nothing, and both
// are §2.3's "flowing [err]" (xap.md:965):
//
//  1. A HANDLER REJECTS. `CXER4851 E_XAP_INTENT_REJECTED` is declared as "a
//     subscriber rejected an admitted intent; the rejection event + flowing
//     [err]", so a handler whose applied result is an `[err]` has rejected the
//     act it was dispatched for. The rejection is appended to the stream and
//     the err flows out of `emit`. The FIRST rejection stops the walk: later
//     handlers would be running against an act the runtime has already
//     recorded as rejected.
//  2. The CASCADE CAP. A handler's own emit re-enters this function, so the
//     depth counter lives on the RUNTIME and §4.1's cap bounds the whole
//     cascade however the handlers chain. At the cap the cascade is refused
//     with the same code and the same appended rejection — a runaway cascade
//     is a rejected intent, not a crash.
//
// What does NOT flow: a handler that FAULTS (an arity fault, a raise). That is
// the handler being broken, not the act being rejected, and it must not be
// able to refuse every act on the runtime. The act stays committed and the
// walk continues.
//
// Nothing here unwinds the commit. The act is durably appended and folded
// before dispatch begins (§3.1.1), so a rejection records a SECOND event; it
// does not retract the first. That is the same shape §4.1 already specifies
// for two writers on one slice.
fn xap_dispatch_handlers(mut rt XapRuntime, event cx.Node, mut env MatchEnv) ?cx.Node {
	if rt.handlers.len == 0 {
		return none
	}
	if rt.dispatch_depth >= xap_handler_depth_cap {
		rejection := mk_err(xap_err_intent_rejected,
			'E_XAP_INTENT_REJECTED: handler re-entry reached the §4.1 cascade cap of ${xap_handler_depth_cap} — a handler emitted an act that re-entered dispatch, and the cascade is refused rather than continued')
		xap_append_rejection(mut rt, event, 'handler-cascade-cap', '')
		return rejection
	}
	snapshot := rt.handlers.clone()
	rt.dispatch_depth++
	mut rejected := cx.mk_element(cx.Element{})
	mut has_rejection := false
	for h in snapshot {
		if !h.active {
			continue
		}
		fires, holes := xap_handler_matches(h, event, mut env)
		if !fires {
			continue
		}
		// RULED: 1294-b + 1294-a2 — the committed EVENT, plus the map of the
		// holes the pattern bound. A hole-free pattern still gets the map, as
		// an empty one: a handler's arity does not change with the pattern it
		// was registered under, so one handler body can be registered under
		// several patterns.
		r := apply_fn_value(h.handler, [event, xap_holes_map(holes)], mut env) or { continue }
		if r.is_element() && is_err_value(r) {
			xap_append_rejection(mut rt, event, 'subscriber-rejected', h.id)
			rejected = r
			has_rejection = true
			break
		}
	}
	rt.dispatch_depth--
	if has_rejection {
		return rejected
	}
	return none
}

// xap_holes_map renders the bound pattern holes as a CX map, in SORTED key
// order — V's map iteration order is not defined, and a handler's second
// argument must be the same value on every run for a fixture to pin it.
fn xap_holes_map(holes map[string]cx.Node) cx.Node {
	mut keys := holes.keys()
	keys.sort()
	mut vals := []cx.Node{cap: keys.len}
	for k in keys {
		// The `or {}` is not defensive — the keys come from this very map.
		// V requires it because the value type carries pointers, and the
		// RELEASE build promotes the missing block from a warning to a hard
		// error, so a dev-only lane cannot see it (measured: lane_C_1294 at
		// 85ba2c163, `make docs` → build-vcx → stdlib_xap.v:3350 "accessing
		// map value that contain pointers requires an `or {}` block").
		vals << holes[k] or { cx.mk_null() }
	}
	return xap_map_node(keys, vals)
}

// xap_append_rejection appends the §4.5 rejection event for a rejected intent
// (RULED: 1294-e; xap.md:965 declares the code AND the event together). On an
// unbound runtime there is no stream to append to and the flowing `[err]` is
// the whole answer.
//
// The event's SHAPE is not specified by the ruling or the table beyond "the
// rejection event", so it is the minimum that makes a rejection auditable
// from the stream alone — the code, why, which registration, and the act that
// was rejected — under the `[event …]` envelope §3.1.1 makes the stream's
// total pattern. Recorded in the ledger as an implementation reading, so it
// can be redirected without anyone having to re-derive it from the code.
fn xap_append_rejection(mut rt XapRuntime, event cx.Node, reason string, by string) {
	if !rt.has_journal_bind {
		return
	}
	mut attrs := [
		mk_attr('code', 'cx-err:CXER4851'),
		mk_attr('reason', reason),
	]
	if by != '' {
		attrs << mk_attr('by', by)
	}
	rej := mk_elem('rejected', attrs, [xap_act_of(event)])
	envelope := mk_elem('event', [], [rej])
	fabric_stdlib_builtin('fabric-publish', [rt.journal_fab, bus_str(rt.journal_stream),
		envelope, cx.mk_empty_map()]) or { return }
}

// xap_child_named finds the first [name …] element among args.
fn xap_child_named(args []cx.Node, name string) ?cx.Node {
	for a in args {
		if a.is_element() && a.element().name == name {
			return a
		}
	}
	return none
}

// xap_party_id reads the id of a [from id=…]/[to id=…] element: the `id` attr,
// else the first bareword/atom item.
fn xap_party_id(n cx.Node) string {
	if n.is_element() {
		id := el_attr_str(n.element(), 'id')
		if id != '' {
			return id
		}
		if n.element().items.len > 0 {
			return xap_arg_name(n.element().items[0])
		}
	}
	return ''
}

// xap_scope_caps resolves a [scope :C] name to the verbs the component C emits
// (the conveyed capabilities) and its bind slice (the over). Falls back to the
// scope name itself as a capability when the component is unknown.
fn xap_scope_caps(scope_name string) ([]string, string) {
	reg := xap_reg()
	if c := reg.components[scope_name] {
		mut caps := []string{}
		for pat in seq_element_leaves(c.emits) {
			if pat.is_element() && pat.element().items.len > 0 {
				v := xap_verb_name(pat.element().items[0])
				if v != '' && v !in caps {
					caps << v
				}
			}
		}
		if caps.len == 0 {
			caps << scope_name
		}
		return caps, c.bind
	}
	return [scope_name], ''
}

// xap-dial sets the operational-control mode by issuing a REAL authz delegation
// into the runtime's store (the dial IS delegation issuance, §21.3): scoped,
// attenuating (principal-rooted here), revocable. Parties are explicit:
//   [$xap:dial $rt [from id=…] [to id=…] [scope :C] [setting :S]]
// The id is derived (d-dial-<scope>); from/to come from the args (no hardcoding).
fn xap_dial(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: dial expects (runtime, [from][to][scope][setting])')
	}
	mut rt := xap_runtime_of(args[0]) or {
		return mk_err('cx-err:CXER4859', 'E_XAP_RUNTIME_CLOSED: unknown runtime handle')
	}
	// the variadic `*$parts` arrives as one sequence arg (or several); flatten to
	// the leaf [from]/[to]/[scope]/[setting] elements.
	mut rest := []cx.Node{}
	for a in args[1..] {
		rest << seq_element_leaves(a)
	}
	scope_el := xap_child_named(rest, 'scope') or {
		return mk_err(xap_err_arg_invalid, 'E_XAP: dial requires a [scope :component]')
	}
	setting_el := xap_child_named(rest, 'setting') or { mk_elem('setting', [], []) }
	mut from_id := 'principal:'
	if f := xap_child_named(rest, 'from') {
		from_id = xap_party_id(f)
	}
	mut to_id := ''
	if t := xap_child_named(rest, 'to') {
		to_id = xap_party_id(t)
	}
	if to_id == '' {
		return mk_err(xap_err_arg_invalid, 'E_XAP: dial requires a [to id=…] (the delegate)')
	}
	scope_name := if scope_el.is_element() && scope_el.element().items.len > 0 {
		xap_verb_name(scope_el.element().items[0])
	} else {
		''
	}
	caps, over := xap_scope_caps(scope_name)
	id := 'd-dial-' + scope_name
	// the display element retained for why-allowed rendering (attrs + scope/setting children).
	deleg := mk_elem('delegation', [mk_attr('id', id), mk_attr('from', from_id), mk_attr('to', to_id)],
		[scope_el, setting_el])
	// the REAL authority grant the PEP decides against.
	real := &AuthzDelegation{
		id:           id
		tenant:       rt.tenant
		from_kind:    'principal'
		from_id:      from_id
		to_kind:      xap_actor_kind(to_id)
		to_id:        to_id
		capabilities: caps
		over:         over
		attenuates:   ''
		revocable:    true
		assurance:    't0'
		value:        deleg
	}
	xap_dial_publish(mut rt, real, deleg)
	return deleg
}

// xap_dial_publish installs one issued dial as ONE act under the authority-basis
// WRITE lock (#997): the real grant the PEP decides against, and the display
// element `why-allowed` renders its chain from, become visible together — and
// neither array grows in place while a running §3.1.2 source pump or a reactor
// thread is walking it. A dial issued by a live deployment worker is a
// steady-state write against readers on other threads; see the AuthzStore doc
// comment (stdlib_authz.v) for the tier table.
//
// This is the ONLY site outside stdlib_authz.v's helpers permitted to touch
// `.delegations` directly, because the paired `rt.dials` append lives on
// XapRuntime and a pthread rwlock does not nest — pinned by the guard in
// vcx/tests/xap_umbrella_test.v.
fn xap_dial_publish(mut rt XapRuntime, real &AuthzDelegation, deleg cx.Node) {
	authz_grants_lock.lock()
	if rt.authz != unsafe { nil } {
		rt.authz.delegations << real
	}
	rt.dials << deleg
	authz_grants_lock.unlock()
}

// xap_dials_live answers the rows of rt.dials that a live (not revoked)
// record of rt.authz backs by id and delegate; every row when the runtime has
// no authority store. The caller holds authz_grants_rlock (cx-platform-xap#37).
fn xap_dials_live(rt &XapRuntime) []cx.Node {
	if rt.authz == unsafe { nil } {
		return rt.dials.clone()
	}
	mut live := map[string]bool{}
	for d in rt.authz.delegations {
		if !d.revoked {
			live['${d.id}\n${d.to_id}'] = true
		}
	}
	mut out := []cx.Node{}
	for d in rt.dials {
		if d.is_element() && live['${el_attr_str(d.element(), 'id')}\n${el_attr_str(d.element(), 'to')}'] {
			out << d
		}
	}
	return out
}

// xap-revoke revokes an issued dial delegation by id (§22.2 — revocation is
// absence). After revoke, why-allowed flips to allowed=false and the agent's
// emit is denied (CXER4850). Returns [revoked id=…] (or [revoked id=… ok=false]
// if no such live delegation).
fn xap_revoke(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: revoke expects (runtime, id)')
	}
	mut rt := xap_runtime_of(args[0]) or {
		return mk_err('cx-err:CXER4859', 'E_XAP_RUNTIME_CLOSED: unknown runtime handle')
	}
	id := xap_arg_name(args[1])
	mut found := false
	if rt.authz != unsafe { nil } {
		// #997: under the write lock, so the flag flip is atomic against a PEP
		// decision in flight on a pump or reactor thread — that decision either
		// ran wholly before the revocation or wholly after it.
		found = authz_grants_mark_revoked(mut rt.authz, id)
	}
	ok := if found { 'true' } else { 'false' }
	return mk_elem('revoked', [mk_attr('id', id), mk_attr('ok', ok)], [])
}

// xap-why-allowed answers "why can actor X emit intent Y" — a query over the
// runtime's authority store: the deciding delegation chain + the accountable
// principal (authority always traces to a human, N-CONTROL-2). Computed via
// authz_decide; a revoked/absent grant flips `allowed` to false.
fn xap_why_allowed(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: why-allowed expects (runtime, intent, opts?)')
	}
	rt := xap_runtime_of(args[0]) or {
		return mk_err('cx-err:CXER4859', 'E_XAP_RUNTIME_CLOSED: unknown runtime handle')
	}
	intent := args[1]
	opts := if args.len > 2 { args[2] } else { cx.mk_empty_map() }
	mut actor := ''
	if a := map_get_node(opts, 'actor') {
		actor = xap_arg_name(a)
	} else if s := map_get_node(opts, 'session') {
		actor = xap_session_principal_id(s)
	}
	mut vname := ''
	if intent.is_element() && intent.element().items.len > 0 {
		vname = xap_verb_name(intent.element().items[0])
	}
	// §8.2 — the answer is about the same intent emit would commit: resolve
	// the term against the attached grammar first (errors surface as values).
	if rt.has_grammar {
		qname, rerr := xap_rt_resolve_term(rt.grammar, vname)
		if qname == '' {
			return rerr
		}
		vname = qname
	}
	// a principal actor is inherently authorized (the root); render it accountable.
	if actor != '' && xap_actor_kind(actor) == 'principal' {
		return mk_elem('why-allowed', [mk_attr('allowed', 'true')], [
			mk_elem('chain', [], []),
			mk_elem('accountable', [mk_attr('principal', actor)], []),
		])
	}
	// §8.2 N-COMPOSE-2 — with a grammar attached, a derived verb is answered
	// over its TRANSITIVE LEAF constituent grant set: allowed only when EVERY
	// leaf decision permits; the chain merges the deciding delegations. It
	// never reports the wrapper as allowed while a constituent grant is
	// missing. (A non-derived verb's leaf set is itself.)
	grants := if rt.has_grammar {
		xap_gc_leaf_grants(rt.grammar, vname)
	} else {
		[vname]
	}
	trust := if rt.authz != unsafe { nil } { rt.authz } else { &AuthzStore{} }
	mut via_ids := map[string]bool{}
	mut rooted := ''
	mut all_permit := true
	// #997 — ONE read bracket over the WHOLE answer, not one per leaf grant: the
	// leaf decisions and the `rt.dials` chain render below must describe the same
	// basis. Bracketed per-decision, a dial landing between two leaves could make
	// this report a wrapper allowed against a chain that never granted it.
	authz_grants_rlock()
	defer {
		authz_grants_runlock()
	}
	for gname in grants {
		gbind := xap_route_bind(gname)
		req := cx.Element{
			name: 'authz-request'
			items: [
				cx.mk_element(cx.Element{
					name:  'actor'
					attrs: [mk_attr('kind', xap_actor_kind(actor)), mk_attr('id', actor)]
				}),
				cx.mk_element(cx.Element{
					name:  'capability'
					attrs: [mk_attr('name', gname)]
				}),
				cx.mk_element(cx.Element{
					name:  'slice'
					attrs: [mk_attr('path', gbind)]
				}),
			]
		}
		decision := authz_decide(trust, req, map[string]cx.Node{})
		if decision.is_element() && decision.element().name == 'permit' {
			if rooted == '' {
				rooted = el_attr_str(decision.element(), 'rooted-principal')
			}
			// the via list = the deciding delegation ids; collect for the chain.
			for it in decision.element().items {
				if it.is_element() && it.element().name == 'via' {
					for vit in it.element().items {
						id := xap_arg_name(vit)
						if id != '' {
							via_ids[id] = true
						}
					}
				}
			}
		} else {
			all_permit = false
		}
	}
	if all_permit {
		mut chain := []cx.Node{}
		for d in rt.dials {
			if d.is_element() && (el_attr_str(d.element(), 'id') in via_ids || via_ids.len == 0) {
				chain << d
			}
		}
		return mk_elem('why-allowed', [mk_attr('allowed', 'true')], [
			mk_elem('chain', [], chain),
			mk_elem('accountable', [mk_attr('principal', rooted)], []),
		])
	}
	return mk_elem('why-allowed', [mk_attr('allowed', 'false')], [
		mk_elem('chain', [], []),
		mk_elem('accountable', [], []),
	])
}

// xap_panels_of returns the panel elements of a surface (handles a single panel
// or a sequence of panels).
fn xap_panels_of(surface cx.Node) []cx.Node {
	mut out := []cx.Node{}
	if surface.is_element() && surface.element().items.len > 0 {
		inner := surface.element().items[0]
		if inner.is_element() {
			if inner.element().name == 'xap-panel' {
				out << inner
			} else {
				// a sequence/composition of panels
				for it in inner.element().items {
					if it.is_element() && it.element().name == 'xap-panel' {
						out << it
					}
				}
			}
		}
	}
	return out
}

fn xap_render(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 1 {
		return mk_err(xap_err_arg_invalid, 'E_XAP_RENDER: render expects (surface, opts?)')
	}
	surface := args[0]
	opts := if args.len > 1 { args[1] } else { cx.mk_empty_map() }
	mut accept := xap_map_get_str(opts, 'accept')
	if accept == '' {
		accept = 'text/html'
	}
	if accept != 'application/cx' && accept != 'text/html' {
		return mk_err(xap_err_render, 'E_XAP_RENDER_UNSUPPORTED: accept "${accept}" outside {text/html, application/cx}')
	}
	sname := if surface.is_element() { el_attr_str(surface.element(), 'name') } else { '' }
	reg := xap_reg()
	mut rendered := []cx.Node{}
	for panel in xap_panels_of(surface) {
		if !panel.is_element() {
			continue
		}
		pe := panel.element()
		cname := el_attr_str(pe, 'component')
		comp := reg.components[cname] or {
			return mk_err(xap_err_surface, 'E_XAP_SURFACE_INVALID: unregistered component "${cname}"')
		}
		if !comp.has_view {
			continue
		}
		// view argument: a bound (stateful) panel reads its slice from the
		// runtime in opts.context (D2+); a pure panel uses its props map (D1).
		mut view_arg := cx.mk_empty_map()
		if comp.bind != '' {
			if cn := map_get_node(opts, 'context') {
				if rt := xap_runtime_of(cn) {
					view_arg = store.jrn_seq(xap_slice_view(rt, comp.bind))
				}
			}
		} else if pe.items.len > 0 {
			view_arg = pe.items[0]
		}
		out := if comp.has_view_closure {
			invoke_closure(comp.view_closure, [view_arg], mut env) or { return err_to_node(err) }
		} else {
			apply_fn_value(comp.view, [view_arg], mut env) or { return err_to_node(err) }
		}
		rendered << out
	}
	surface_out := mk_elem('surface', [mk_attr('name', sname)], rendered)
	// application/cx → the view-tree value; text/html → html serialization (D3).
	return surface_out
}

// xap_component_declaring finds the registered component whose `emits`
// vocabulary declares `vname` — the ONE predicate xap_route_bind_exact reads
// (#1264), so the web bridge's route table (#570) and the slice a POST folds
// to cannot disagree about which panel owns a qualified verb. A verb no
// component claims has no route semantics.
fn xap_component_declaring(vname string) ?XapComponent {
	if vname == '' {
		return none
	}
	reg := xap_reg()
	for cname, c in reg.components {
		if xap_verb_claimed_by(c, cname, vname) {
			return c
		}
	}
	return none
}

// xap_emit_slots lists the payload slot names the component's emits
// pattern declares for `vname` — `[do :sign [name :string]]` → ['name'].
// The web bridge maps form params onto exactly these slots (#570).
fn xap_emit_slots(c XapComponent, vname string) []string {
	local := if vname.contains('/') { vname.all_after_last('/') } else { vname }
	for pat in seq_element_leaves(c.emits) {
		if pat.is_element() && pat.element().items.len > 0 {
			pv := xap_verb_name(pat.element().items[0])
			// #1264 — the third arm is the QUALIFIED pattern read by a bare
			// term: the component was already selected by the caller, so its
			// `[do "f/x" …]` atom is the slot declaration for `x` as much as
			// for `f/x`. Without it a panel whose vocabulary is derived from a
			// composed grammar declares slots the bridge cannot find.
			pql := if pv.contains('/') { pv.all_after_last('/') } else { pv }
			if pv == vname || pv == local || pql == local {
				mut out := []string{}
				for i, it in pat.element().items {
					if i == 0 {
						continue
					}
					if it.is_element() && it.element().name != '' {
						out << it.element().name
					}
				}
				return out
			}
		}
	}
	return []
}

// xap_err_message reads the message attribute off an [err …] value node
// ('' when absent) — the render boundary quotes the view's own failure text.
fn xap_err_message(n cx.Node) string {
	if n.is_element() {
		for a in n.element().attrs {
			if a.name == 'message' {
				v := a.value
				if v.is_string() {
					return v.string_value()
				}
			}
		}
		// [message '…'] child (user-built errs carry structured fields as
		// children — code.md §9.5 err shapes).
		for it in n.element().items {
			if it.is_element() && it.element().name == 'message' && it.element().items.len > 0 {
				inner := it.element().items[0]
				if inner.is_scalar_node() {
					v := inner.scalar_node().value
					if v.is_string() {
						return v.string_value()
					}
				}
			}
		}
		for a in n.element().attrs {
			if a.name == 'code' {
				v := a.value
				if v.is_string() {
					return v.string_value()
				}
			}
		}
	}
	return ''
}


// xap_view_failed wraps a render-time view failure as the spec's CXER4863
// E_XAP_VIEW_FAILED err VALUE (xap.md §3.5/§8): it names the component and
// carries the view's own failure as [cause …]. The err flows the single
// view-tree channel, so every medium surfaces it at the transport's failure
// mapping — never folded into absence, never misreported as an unregistered
// component (#585). Absence stays "no registered component with a view".
fn xap_view_failed(comp string, cause cx.Node) cx.Node {
	e := cx.mk_element(cx.Element{
		name: 'err'
		attrs: [
			cx.Attribute{ name: 'code', value: cx.sv_of(xap_err_view_failed) },
			cx.Attribute{
				name:  'message'
				value: cx.sv_of('E_XAP_VIEW_FAILED: component "${comp}" view failed at render: ${xap_err_message(cause)}')
			},
		]
		items: [cx.mk_element(cx.Element{ name: 'cause', items: [cause] })]
	})
	fire_raise_observe(e)
	return e
}

// xap_render_view applies one registered component's view over `view_arg`
// and returns the materialized panel — or the CXER4863 err VALUE when the
// view raises or itself returns an [err] (xap.md §3.5: view failure is
// loud, one contract for every render path).
fn xap_render_view(c XapComponent, view_arg cx.Node, mut env MatchEnv) cx.Node {
	panel := if c.has_view_closure {
		invoke_closure(c.view_closure, [view_arg], mut env) or {
			return xap_view_failed(c.name, err_to_node(err))
		}
	} else {
		apply_fn_value(c.view, [view_arg], mut env) or {
			return xap_view_failed(c.name, err_to_node(err))
		}
	}
	// ONE traversal (#596) materializes the tree AND finds the first [err …]
	// value in document order — the view's own err result and any err
	// EMBEDDED in the projected tree (a failed hole wrapped by data
	// construction; the serializers would drop it silently) are the same
	// failure (§3.5).
	m, e, has_err := xap_materialize_scan(panel)
	if has_err {
		return xap_view_failed(c.name, e)
	}
	return m
}

// xap_runtime_panel_named renders the view of the registered component
// `name` over rt's live slice and returns its materialized panel — none
// when the name is unregistered or has no view (the #567 shell splice
// refuses those as unknown mounts), the CXER4863 err VALUE when the view
// itself fails (xap.md §3.5 — the caller maps it to the transport failure).
fn xap_runtime_panel_named(rt &XapRuntime, name string, mut env MatchEnv) ?cx.Node {
	reg := xap_reg()
	c := reg.components[name] or { return none }
	if !c.has_view {
		return none
	}
	mut view_arg := cx.mk_empty_map()
	if c.bind != '' {
		view_arg = store.jrn_seq(xap_slice_view(rt, c.bind))
	}
	return xap_render_view(c, view_arg, mut env)
}

// xap_component_by_bind_seg finds the registered component (with a view)
// whose bind path is exactly "/<seg>" — the #578 detail-route lookup
// (GET /<seg>/<key>).
fn xap_component_by_bind_seg(seg string) ?XapComponent {
	if seg == '' {
		return none
	}
	reg := xap_reg()
	want := '/' + seg
	for _, c in reg.components {
		if c.bind == want && c.has_view {
			return c
		}
	}
	return none
}

// xap_runtime_panel_keyed renders component c's view over its slice
// FILTERED to the record(s) whose `id` field equals `key` — the spec's own
// keyed-slice convention (xap.md §5's bind example predicates on @/id).
// Returns none when no record matches: a detail route names a record
// resource, so a missing record is the caller's 404, never an empty page
// (#578).
fn xap_runtime_panel_keyed(rt &XapRuntime, c XapComponent, key string, mut env MatchEnv) ?cx.Node {
	mut hits := []cx.Node{}
	for rec in (rt.state[c.bind] or { []cx.Node{} }) {
		if xap_map_get_str(rec, 'id') == key {
			hits << rec
		}
	}
	if hits.len == 0 {
		return none
	}
	view_arg := store.jrn_seq(hits)
	return xap_render_view(c, view_arg, mut env)
}

// xap_runtime_declared_surface renders the runtime's declared surface `name`
// ('' = the FIRST declared one) with EVERY panel (cx-platform-xap#28, xap.md
// §9): each [xap-panel component=…] is that component's view over rt's live
// slice, in declaration order, wrapped [surface name=…] — the shape
// [$xap:render] answers for the same surface. none when the runtime declared
// no surface (or none of that name); the CXER4863 err VALUE when a view
// fails (§3.5), and E_XAP_SURFACE_INVALID when a panel names a component no
// one registered.
fn xap_runtime_declared_surface(rt &XapRuntime, name string, mut env MatchEnv) ?cx.Node {
	mut found := cx.mk_null()
	mut ok := false
	for s in rt.surfaces {
		if name == '' || el_attr_str(s.element(), 'name') == name {
			found = s
			ok = true
			break
		}
	}
	if !ok {
		return none
	}
	sname := el_attr_str(found.element(), 'name')
	reg := xap_reg()
	mut panels := []cx.Node{}
	for p in xap_panels_of(found) {
		if !p.is_element() {
			continue
		}
		cname := el_attr_str(p.element(), 'component')
		c := reg.components[cname] or {
			return mk_err(xap_err_surface,
				'E_XAP_SURFACE_INVALID: surface "${sname}" names unregistered component "${cname}"')
		}
		if !c.has_view {
			continue
		}
		mut view_arg := cx.mk_empty_map()
		if c.bind != '' {
			view_arg = store.jrn_seq(xap_slice_view(rt, c.bind))
		} else if p.element().items.len > 0 {
			view_arg = p.element().items[0]
		}
		panel := xap_render_view(c, view_arg, mut env)
		if panel.is_element() && is_err_value(panel) {
			return panel
		}
		panels << panel
	}
	return mk_elem('surface', [mk_attr('name', sname)], panels)
}

// xap_runtime_surface_data is the surface the DATA routes serve (GET
// /surface, the /events frames): the first declared surface with every panel
// when the runtime declared one (cx-platform-xap#28), else the first
// component's view (xap_runtime_surface).
fn xap_runtime_surface_data(rt &XapRuntime, mut env MatchEnv) cx.Node {
	if s := xap_runtime_declared_surface(rt, '', mut env) {
		return s
	}
	return xap_runtime_surface(rt, mut env)
}

// xap_runtime_surface applies the registered (bound) component's pure view [?fn]
// over the runtime's LIVE slice and wraps it as the [surface name=…] value — the
// SINGLE view-tree every medium serializes from (§2.5/§13.2). The serve listener
// renders this (application/cx = canonical print; text/html = view-tree→HTML),
// so the web, /surface, and CLI all materialize ONE view definition — no
// hand-built per-medium strings. Surface name = the served component's name.
fn xap_runtime_surface(rt &XapRuntime, mut env MatchEnv) cx.Node {
	reg := xap_reg()
	for _, c in reg.components {
		if !c.has_view {
			continue
		}
		mut view_arg := cx.mk_empty_map()
		if c.bind != '' {
			view_arg = store.jrn_seq(xap_slice_view(rt, c.bind))
		}
		// xap_render_view materializes the panel (forcing lazy iterators so
		// every serializer reads the same concrete data) or yields the
		// CXER4863 err VALUE; a failed view surfaces as the surface value
		// itself so the serve boundary maps it to the transport failure
		// (xap.md §3.5 — never an empty surface).
		panel := xap_render_view(c, view_arg, mut env)
		if panel.is_element() && is_err_value(panel) {
			return panel
		}
		return mk_elem('surface', [mk_attr('name', c.name)], [panel])
	}
	return mk_elem('surface', [mk_attr('name', '')], [])
}

// xap_materialize_scan deep-forces a view-tree (IteratorNode → concrete
// SequenceNode via iterate, recursing through element items and nested
// collections — the medium-agnostic view-tree (§13.2) becomes a re-readable
// value, not a one-shot stream) AND, in the SAME traversal (#596), reports
// the first [err …] value found in document order (a failing view's own
// result, or an err embedded by data construction — the §3.5 loud-failure
// scan). Returns (materialized, first-err, found).
fn xap_materialize_scan(n cx.Node) (cx.Node, cx.Node, bool) {
	match n.kind() {
		.iterator_node {
			mut items := []cx.Node{}
			mut ferr := cx.mk_element(cx.Element{})
			mut has := false
			for it in iterate(n) {
				m, e, h := xap_materialize_scan(it)
				items << m
				if h && !has {
					ferr = e
					has = true
				}
			}
			return cx.mk_sequence_node(cx.SequenceNode{
				items: items
			}), ferr, has
		}
		.sequence_node {
			mut items := []cx.Node{}
			mut ferr := cx.mk_element(cx.Element{})
			mut has := false
			for it in n.sequence_node().items {
				m, e, h := xap_materialize_scan(it)
				items << m
				if h && !has {
					ferr = e
					has = true
				}
			}
			return cx.mk_sequence_node(cx.SequenceNode{
				items: items
			}), ferr, has
		}
		.array_node {
			mut items := []cx.Node{}
			mut ferr := cx.mk_element(cx.Element{})
			mut has := false
			for it in n.array_node().items {
				m, e, h := xap_materialize_scan(it)
				items << m
				if h && !has {
					ferr = e
					has = true
				}
			}
			return cx.mk_array_node(cx.ArrayNode{
				items: items
			}), ferr, has
		}
		.element {
			ne := *n.element()
			mut items := []cx.Node{}
			mut ferr := cx.mk_element(cx.Element{})
			mut has := false
			for it in ne.items {
				m, e, h := xap_materialize_scan(it)
				items << m
				if h && !has {
					ferr = e
					has = true
				}
			}
			out := cx.Element{
				...ne
				items: items
			}
			// Self-or-descendant, self first (document order): an err-shaped
			// element IS the finding, its embedded errs are its cause detail.
			if is_err_value(cx.mk_element(out)) {
				return cx.mk_element(out), cx.mk_element(out), true
			}
			return cx.mk_element(out), ferr, has
		}
		.map_node {
			// a map VALUE is a container like any other: its entry values
			// carry the same lazy iterators and embedded errs the envelope's
			// child elements used to. The key (and a declaration-only
			// entry's MSS-4 marker) rides through untouched.
			src := n.map_entries()
			mut entries := []cx.MapEntry{cap: src.len}
			mut ferr := cx.mk_element(cx.Element{})
			mut has := false
			for e in src {
				if e.is_decl() {
					// no value to force — reading it is forbidden (MSS-4).
					entries << e
					continue
				}
				m, er, h := xap_materialize_scan(e.value)
				entries << cx.MapEntry{
					...e
					value: m
				}
				if h && !has {
					ferr = er
					has = true
				}
			}
			return cx.mk_map(entries), ferr, has
		}
		else {
			return n, n, false
		}
	}
}

// ── §8.1 composition engine (pure, env-free) ─────────────────────────────────
//
// spec/03-approved/xap/xap_grammar_composition.md — compose n feature grammars into
// ONE grammar `⊢ grammar.cxs` (or reject with every W1–W6 conflict), plus the
// bare-term resolution function ρ and the Tier-1 grammar hash. Everything here
// is a pure function of its inputs: no journal, no PEP, no clock, no registry.

const xap_err_compose_conflict = 'cx-err:CXER4870' // E_XAP_COMPOSE_CONFLICT
// §4.2 (#865) — run-assembly derivation refusals (composition spec, error table)
const xap_err_derived_unproduced = 'cx-err:CXER4875' // E_XAP_DERIVED_UNPRODUCED
const xap_err_deriver_reads = 'cx-err:CXER4876' // E_XAP_DERIVER_READ_OUTSIDE_FROM
const xap_err_verb_not_offered = 'cx-err:CXER4864' // E_XAP_VERB_NOT_OFFERED (§4.3a, RULED: AD-1)
const xap_err_verb_ambiguous = 'cx-err:CXER4871' // E_XAP_VERB_AMBIGUOUS
const xap_err_verb_unknown = 'cx-err:CXER4872' // E_XAP_VERB_UNKNOWN
const xap_err_feature_invalid = 'cx-err:CXER4873' // E_XAP_FEATURE_INVALID
const xap_err_compose_empty = 'cx-err:CXER4874' // E_XAP_COMPOSE_EMPTY

// ── §4.3b FULFILMENT — the kit ↔ fulfilment binding (RULED: 1359-a, codes per
// the 1359-a addendum; the code phase is RULED: 1359-b). The composition band
// CXER4850–4889 carries no free code, so the four checks take the `cx-xap`
// range 1292-a registered (governance.md §9.6). 4903–4905 are the compose
// gate's, over the deployment's SELECTION; 4906 is the DEPLOYMENT's and is
// raised by the host at boot (distribution spec §6.3 step 1), because a
// contract nobody fulfils is a fact about a deployment rather than about a
// set of feature documents.
const xap_err_fulfilment_undeclared = 'cx-err:CXER4903' // E_XAP_FULFILMENT_UNDECLARED
const xap_err_fulfilment_incomplete = 'cx-err:CXER4904' // E_XAP_FULFILMENT_INCOMPLETE
const xap_err_fulfilment_ambiguous = 'cx-err:CXER4905' // E_XAP_FULFILMENT_AMBIGUOUS
const xap_err_feature_unfulfilled = 'cx-err:CXER4906' // E_XAP_FEATURE_UNFULFILLED

// §4.6 (#1303, RULED: 1308-CG-3) — the CLOSED grammar scalar set and its
// schema base. A `[field type=T]` resolves to a member of this set, a SIBLING
// noun of the same feature, or a name declared in the feature's `[types]`;
// anything else is a W11 conflict. The mapping is the one written down in
// feature.cxs — kept in ONE place so the schema comment and the generator
// cannot drift apart.
//
// `geo-point` is deliberately absent from this map: it is an ELEMENT shape
// (`[$geo:point]`'s own `lat`/`lon`), declared as an element type in the
// generated schema rather than as a scalar alias.
const xap_gc_scalar_base = {
	'text':     'string'
	'prose':    'string'
	'int':      'int'
	'decimal':  'decimal'
	'bool':     'bool'
	'instant':  'datetime'
	'interval': 'duration'
	'ref':      'string'
}
const xap_gc_geo_point = 'geo-point'

// The schema shapes a named type's `::base` may ascribe beside the grammar
// scalar set — core/schema.md §4's SCALAR vocabulary. A named type refines a
// value's domain, so the composite shapes (`[list …]`, `[map …]`, `[record …]`)
// are deliberately not admitted here.
const xap_gc_schema_bases = ['string', 'int', 'i8', 'i16', 'i32', 'i64', 'u8', 'u16', 'u32',
	'u64', 'f16', 'f32', 'f64', 'float', 'bool', 'decimal', 'bigint', 'bytes', 'date',
	'datetime', 'duration', 'period', 'null', 'atom', 'scalar']

// §4.7 (#1306, RULED: 1308-CG-6) — the valid-time axis values.
const xap_gc_axes = ['valid-from', 'valid-to']

// §4.9 (#1303, #1302, #1301, #1304, #1268) — the pre-commit enforcement
// point's refusals, in the order the point evaluates them (§4.9 item 3).
// CXER4869 completes the sub-band: 4865-4869 is FULL, and the next refusal
// class discovered here needs a band decision (RULED: 1268-d).
const xap_err_param_undeclared = 'cx-err:CXER4869' // E_XAP_PARAM_UNDECLARED
const xap_err_field_type = 'cx-err:CXER4867' // E_XAP_FIELD_TYPE
const xap_err_transition = 'cx-err:CXER4868' // E_XAP_TRANSITION
const xap_err_cardinality = 'cx-err:CXER4866' // E_XAP_CARDINALITY
const xap_err_rule_refused = 'cx-err:CXER4865' // E_XAP_RULE_REFUSED

// §4.9a (#1302) — a rule's evaluation scope.
const xap_gc_rule_scopes = ['row', 'fold']

const xap_gc_effects = ['observe', 'act', 'arrange']
const xap_gc_scopes = ['shared', 'local']
const xap_gc_consequences = ['none', 'reversible', 'irreversible']
const xap_gc_rule_kinds = ['validity', 'mandate', 'exclusion', 'ordering', 'cardinality',
	'dependency']
const xap_gc_frame_families = ['geo', 'time', 'value']
const xap_gc_feature_kinds = ['base', 'composite', 'schema-as-data']
const xap_gc_requirement_kinds = ['functional', 'quality', 'domain']

// A verb's grammar entry. scope/consequence keep '' when the source did not
// declare them — the §6 derivation needs declared-vs-absent to check weakening
// (absent adopts the derived floor; declared-but-weaker is a W5-class conflict).
struct XapGVerb {
mut:
	feature      string
	name         string // bare
	effect       string
	scope        string // '' = not declared
	consequence  string // '' = not declared
	constituents []string // qualified — derived verbs only (the N-COMPOSE-2 set)
	// §4.2/W7 (#865, R8.2) — the nouns this verb declares it [writes].
	// Bare names resolve against the verb's own feature first, then as a
	// unique bare match across the composed set; qualified names directly.
	// W7 refuses a resolved target that is a derived noun (deriver-reserved).
	writes []string
	// §4.4 (#867, R8.9) — the [reads …] targets: verb↔noun cohesion edges.
	reads []string
	// RULED: 1352-g — the verb's documentation clauses, `[summary …]` and
	// `[doc …]`, carried onto the composed verb AS AUTHORED. Before this the
	// composed grammar dropped them, so the agent-tool projection of a
	// composed `[grammar]` could only ever refuse for want of a summary.
	docs []cx.Element
	// §6.1 N-COMPOSE-7 — the verb's PARAMETER LIST, one name per `[<param>]`
	// child of the `[intent [do :<verb> …]]` clause, in emission order.
	//
	// It was parsed for PRESENCE only and then discarded (#1268/#1217): the
	// clause was required, never read. So N-COMPOSE-7's own claim — that the
	// list "exposes exactly (a, b) to a consumer, in that order" — was true of
	// no consumer reading the grammar, and the two things that need it (the
	// PEP's act admission, and the UX projection of a feature verb) each had
	// to infer the arity from the written noun instead. That inference is the
	// one N-COMPOSE-7 exists to replace.
	//
	// EMPTY means the verb declared a bare `[intent [do :v]]`, which is the
	// clause's documented FALLBACK to the written noun's fields — a different
	// thing from "declared no parameters", and consumers must be able to tell
	// them apart, so absence is not encoded as an empty list on the wire
	// (the composed entry omits `[params]` entirely in that case).
	params []string
	// §4.3a (#1181, RULED: AD-1) — a binding's SELECT withdrew this verb from
	// THIS deployment. The verb stays in the grammar (provenance recomputable,
	// the W-gate still sees it, the hash still witnesses the whole contract);
	// ρ refuses it with CXER4864 carrying the authored reason, and the
	// [bare-terms] index omits it.
	not_offered     bool
	not_offered_why string
	// §4.8 (#1307, RULED: 1308-CG-7) — `answers=law` marks the observe verb
	// that answers "what are the rules here" for this feature (≤1 per feature,
	// observe only — W15).
	answers string
	// §4.11 (#1304, RULED: 1308-CG-4) — the declared state changes (W12).
	transitions []XapGTransition
}

// §4.6/§4.7/§4.8 (RULED: 1308-CG-3/CG-6/CG-7) — a noun's field as authored.
// The ELEMENT is kept so the composed grammar can carry it verbatim; the
// projected members are what the gate reads.
struct XapGField {
mut:
	name    string
	typ     string
	repeats bool
	label   string
	axis    string // '' | 'valid-from' | 'valid-to'
	el      cx.Element
}

// §4.6 — a feature's NAMED type: a core/schema.md type declaration, verbatim.
// `unit` is the GRAMMAR clause `[unit F]` (W11 checks F is a field of every
// noun carrying the type); it is dropped from the generated schema text so
// schema.md's clause catalog is not extended by the back door.
struct XapGType {
mut:
	name string
	base string
	unit string
	el   cx.Element
}

struct XapGNoun {
mut:
	feature string
	name    string // bare
	derived bool
	// #1497 (RULED: SD-1) — the subject noun of a kind=schema-as-data feature.
	tenant_fields bool
	fields  map[string]string // field name → type
	// §4.8 (#1307) — the fields as authored (order preserved: the composed
	// grammar carries them, and a surface reads them in declaration order).
	field_list []XapGField
	// §4.8 — identity= (what a record is addressed by; DEFAULTS from the sole
	// key registration onto this noun) and label= (the one field a surface
	// shows when it must show one). Both name a field of THIS noun (W15).
	identity string
	label    string
	// #840 — [from …] source list, qualified `<feature>/<noun>` references, one
	// per string item (spec §4.1). W5 requires each to resolve to a noun of the
	// composed grammar. Join SEMANTICS stay unspecified and uncomputed: this
	// records what the noun is derived FROM, never how the sources combine.
	from_refs []string
	// §4.12 (#1305, RULED: 1308-CG-5) — a derived noun's own producer: a
	// planar comprehension over its [from …] sources, carried as SOURCE for
	// the same reason a [check] is (§4.9a item 2). Empty for a derived noun
	// that keeps a bound [deriver].
	fold       string
	has_fold   bool
	// §4.5 (#1285, RULED: VG-1) — the noun's [views] declaration: what the
	// query clauses (sort / facet / order / default projection) may name.
	// Parsed for W8; carried VERBATIM onto the composed grammar.
	views_present bool
	views_el      cx.Element
	sorts         []string
	facets        []string
	hidden        []string
	default_order string
	default_dir   string
	// §4.5 (#1496, RULED: VG-3) — the fourth clause a noun may declare: the
	// fields a PARTITION may name, in declaration order. A grouping keeps
	// every row and arranges it where a facet drops what the viewer did not
	// pick, so it is its own role and its own once-per-role slot. The order
	// the groups come in rides the verbatim [group dir=] in the grammar.
	groups []string
}

// §4.11 (#1304, RULED: 1308-CG-4) — the state change a verb IS.
struct XapGTransition {
mut:
	field string
	froms []string // empty = any source state, including a new record
	to    string
	el    cx.Element
}

struct XapGRule {
mut:
	feature  string
	name     string
	kind     string
	verb     string // structured W4 targets (declaring them opts the rule in)
	when     string
	after    string
	requires string
	// §4.9a (#1302) — the law itself: a PURE cx predicate over $intent / $row
	// (and $slice at scope=fold), carried as SOURCE. `scope` is row | fold.
	check       string
	has_check   bool
	statement   string
	scope       string
	// #1497 — a [check]'s deployment-tightenable bound (`bound=` names the run
	// option key, `ceiling=` the declared value), bound as $bound (§5).
	bound   string
	ceiling string
	// §4.10 (#1301) — a cardinality rule's group and bounds.
	of        []string
	cmin      int
	cmax      int
	has_bounds bool
	// §4.4 (#867, R8.8 rider) — a validity rule's checked noun list
	// (nouns= attr, space-separated): the floor/ceiling noun↔noun edges;
	// existence-checked (W5-class) when declared.
	nouns []string
}

struct XapGFrameUse {
	feature string
	family  string
	via     string // '' = a composite's join declaration (no registration)
}

struct XapGKey {
	feature string
	name    string
	via     string
	from    string // §4.14 — the cited vocabulary, `pkg:<name>[@<version>][#<hash>]`, or ''
}

// §4.3b — one `[fulfils feature= revision=]` claim a fulfilment document
// carries: the kit feature's NAME and the Tier-1 content address of the kit
// DOCUMENT the claim was written against.
struct XapGFulfils {
	feature  string
	revision string
}

struct XapGFeature {
mut:
	name    string
	version string
	hash    string
	kind    string
	uses    []string
	// §4.3b (RULED: 1359-a) — the document's own `[fulfils …]` claims, whether
	// it declares a `[source]` of its own, and its Tier-1 content address (the
	// value a rival's `revision=` pins). The address is computed lazily, only
	// when a SELECTION is present: every existing caller composes bare feature
	// documents and pays nothing for a check it does not run.
	fulfils    []XapGFulfils
	has_source bool
	doc        cx.Node
	nouns   []XapGNoun
	verbs   []XapGVerb
	rules   []XapGRule
	frames  []XapGFrameUse
	keys    []XapGKey
	// §4.6 (#1303) — the feature's [types] element as authored (carried onto
	// every one of its nouns in the composed grammar) and its parsed members.
	types_present bool
	types_el      cx.Element
	types         []XapGType
}

struct XapGConflict {
	code   string // ':w1' … ':w16'
	at     string
	detail string
	key    string // a :undeclared-key note's `key=` (§4.14 item 6); '' otherwise
}

// A resolved frame/key registration (feature, qualified noun, via, field type).
struct XapGReg {
	feature string
	noun    string // qualified
	via     string
	typ     string
	from    string // a key registration's cited vocabulary (§4.14), verbatim; '' for frames
}

// sort_key orders registrations deterministically by (feature, noun, via).
fn (r XapGReg) sort_key() string {
	return '${r.feature}\x00${r.noun}\x00${r.via}'
}

fn xap_attr_bool(name string, val bool) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(val)
	}
}

// xap_gc_err builds an err value carrying structured payload (extra attributes
// like candidates=/term=, child [conflict …] entries) and fires the §9.6
// raise-stage observation, exactly like mk_err.
fn xap_gc_err(err_code string, message string, extra []cx.Attribute, items []cx.Node) cx.Node {
	mut attrs := [mk_attr('code', err_code), mk_attr('message', message)]
	attrs << extra
	e := cx.mk_element(cx.Element{
		name:  'err'
		attrs: attrs
		items: items
	})
	fire_raise_observe(e)
	return e
}

// xap_gc_flatten unwraps sequence/array packing (the `*$features` variadic
// arrives as one sequence) down to the leaf values — elements AND scalars stay
// leaves, so a non-[feature] argument like `42` reaches validation instead of
// silently vanishing.
fn xap_gc_flatten(n cx.Node) []cx.Node {
	match n.kind() {
		.sequence_node {
			mut out := []cx.Node{}
			for it in n.sequence_node().items {
				out << xap_gc_flatten(it)
			}
			return out
		}
		.array_node {
			mut out := []cx.Node{}
			for it in n.array_node().items {
				out << xap_gc_flatten(it)
			}
			return out
		}
		.iterator_node {
			mut out := []cx.Node{}
			for it in iterate(n) {
				out << xap_gc_flatten(it)
			}
			return out
		}
		.element {
			e := n.element()
			// '' is the anonymous sequence ENVELOPE (what a for-comprehension
			// yields) — same expansion rule as eval's iterate().
			if e.name == '__cx_seq__' || e.name == '__cx_arr__' || e.name == '' {
				mut out := []cx.Node{}
				for it in e.items {
					out << xap_gc_flatten(it)
				}
				return out
			}
			return [n]
		}
		else {
			return [n]
		}
	}
}

fn xap_gc_child(e cx.Element, name string) ?cx.Element {
	for it in e.items {
		if it.is_element() && it.element().name == name {
			return *it.element()
		}
	}
	return none
}

fn xap_gc_children(e cx.Element, name string) []cx.Element {
	mut out := []cx.Element{}
	for it in e.items {
		if it.is_element() && it.element().name == name {
			out << it.element()
		}
	}
	return out
}

// xap_gc_text_item returns the first scalar/text item of an element (the
// space-separated payload of [constituents '…'] / [uses features=…] siblings).
fn xap_gc_text_item(e cx.Element) string {
	if e.items.len > 0 {
		return xap_arg_name(e.items[0])
	}
	return ''
}

fn xap_gc_split_names(s string) []string {
	return s.split(' ').filter(it != '')
}

// xap_gc_join_names is xap_gc_split_names' inverse: the space-separated
// payload of a [constituents '…'] / [writes '…'] sibling. It is a function of
// its own, not an inline `.join(' ')`, because the V compiler at the pinned
// fork emits that call's separator as the EMPTY string when it sits after a
// `.sort()` inside xap_gc_grammar_doc once the file compiles as module xap —
// measured on xap's split (RULED: RS-24; #1642): `door/unlock door/chime` composed
// as `door/chimedoor/unlock` and three xap-compose cases refused.
fn xap_gc_join_names(names []string) string {
	return names.join(' ')
}

// xap_gc_parse_feature validates the structural surface `compose` consumes
// (feature.cxs-grade for every component the engine reads) and lifts the
// document into the grammar model. Full `.cxs` schema validation joins when
// the draft schemas graduate into the toolchain (spec §10) — the checks here
// cover everything composition itself depends on, so nothing the engine reads
// can be silently malformed.
// xap_gc_selected_name normalizes a [selection] verb reference to the feature's
// own bare member name. §4.3.4 requalifies an archetype's self-references onto
// the instance name, so both spellings reach a composer and both mean the same
// member; a qualified name owned by ANOTHER feature is left alone and will fail
// the existence check, which is the honest answer (selection narrows the
// document it rides on, never someone else's).
fn xap_gc_selected_name(feature string, raw string) string {
	v := raw.trim_space()
	if v.starts_with('${feature}/') {
		return v.all_after_first('/')
	}
	return v
}

// xap_gc_declares_verb — does this feature declare the bare verb name?
fn xap_gc_declares_verb(f XapGFeature, name string) bool {
	for v in f.verbs {
		if v.name == name {
			return true
		}
	}
	return false
}

fn xap_gc_parse_feature(n cx.Node) !XapGFeature {
	if !n.is_element() {
		return error('not a [feature …] document')
	}
	e := n.element()
	if e.name != 'feature' {
		return error('[${e.name} …] is not a [feature …] document')
	}
	mut f := XapGFeature{}
	f.name = el_attr_str(e, 'name')
	if f.name == '' {
		return error('[feature] requires name=')
	}
	f.version = el_attr_str(e, 'version')
	f.hash = el_attr_str(e, 'hash')
	f.kind = el_attr_str(e, 'kind')
	if f.kind == '' {
		f.kind = 'base'
	}
	if f.kind !in xap_gc_feature_kinds {
		return error('feature "${f.name}": kind="${f.kind}" outside {base, composite, schema-as-data}')
	}
	if u := xap_gc_child(e, 'uses') {
		us := el_attr_str(u, 'features')
		if us == '' {
			return error('feature "${f.name}": [uses] requires features=')
		}
		f.uses = xap_gc_split_names(us)
	}
	// §4.3b (RULED: 1359-a) — the document as the fulfilment gate reads it: the
	// node itself (its Tier-1 address is what a rival's `revision=` pins), the
	// `[source]` it declares (a feature serving itself is nobody's contract),
	// and every `[fulfils …]` claim it carries. A claim is STRUCTURE here and a
	// CLAIM at the gate: a row missing either attribute is a malformed document
	// (CXER4873), never a silently ignored row.
	f.doc = n
	if _ := xap_gc_child(e, 'source') {
		f.has_source = true
	}
	for fe in xap_gc_children(e, 'fulfils') {
		claimed := el_attr_str(fe, 'feature')
		rev := el_attr_str(fe, 'revision')
		if claimed == '' || rev == '' {
			return error('feature "${f.name}": [fulfils …] requires feature= and revision= (§4.3b)')
		}
		f.fulfils << XapGFulfils{
			feature:  claimed
			revision: rev
		}
	}
	// §4.6 (#1303, RULED: 1308-CG-3) — [types]: core/schema.md type
	// declarations, verbatim. The head text is `<name>::<base>` — a bareword
	// item in a `.feature.cxd` document (which the reader hands over with a
	// trailing space) or a quoted one in an inline literal; both are the same
	// declaration, so the name is read trimmed. Structural malformation is a
	// malformed DOCUMENT (CXER4873); whether the base and the `[unit]` target
	// resolve is W11, reported in the gate.
	if te := xap_gc_child(e, 'types') {
		f.types_present = true
		f.types_el = te
		for ch in te.items {
			if !ch.is_element() {
				continue
			}
			che := *ch.element()
			if che.name != 'type' {
				return error('feature "${f.name}": [types] child [${che.name}] is not a [type …] declaration (§4.6)')
			}
			decl := xap_gc_text_item(che).trim_space()
			if decl == '' || !decl.contains('::') {
				return error('feature "${f.name}": [types] [type …] requires a `<name>::<base>` declaration head (§4.6)')
			}
			mut t := XapGType{
				name: decl.all_before('::').trim_space()
				base: decl.all_after('::').trim_space()
				el:   che
			}
			if t.name == '' || t.base == '' {
				return error('feature "${f.name}": [types] [type ${decl}] — the declaration head needs both a name and a base (§4.6)')
			}
			for c2 in che.items {
				if c2.is_element() && c2.element().name == 'unit' {
					t.unit = xap_gc_text_item(*c2.element()).trim_space()
					if t.unit == '' {
						return error('feature "${f.name}": type "${t.name}" [unit] names no field (§4.6)')
					}
				}
			}
			for prior in f.types {
				if prior.name == t.name {
					return error('feature "${f.name}": [types] declares "${t.name}" twice (§4.6)')
				}
			}
			f.types << t
		}
	}
	nouns_el := xap_gc_child(e, 'nouns') or {
		return error('feature "${f.name}": missing [nouns]')
	}
	for ne in xap_gc_children(nouns_el, 'noun') {
		mut nn := XapGNoun{
			feature:  f.name
			name:     el_attr_str(ne, 'name')
			derived:  el_attr_str(ne, 'derived') == 'true'
			identity: el_attr_str(ne, 'identity')
			label:    el_attr_str(ne, 'known-by')
			tenant_fields: el_attr_str(ne, 'tenant-fields') == 'true'
		}
		if nn.name == '' {
			return error('feature "${f.name}": [noun] requires name=')
		}
		flds := xap_gc_children(ne, 'field')
		if flds.len == 0 {
			return error('feature "${f.name}": noun "${nn.name}" requires at least one [field]')
		}
		for fe in flds {
			fname := el_attr_str(fe, 'name')
			ftype := el_attr_str(fe, 'type')
			if fname == '' || ftype == '' {
				return error('feature "${f.name}": noun "${nn.name}" [field] requires name= and type=')
			}
			if fname in nn.fields {
				return error('feature "${f.name}": noun "${nn.name}" declares field "${fname}" twice')
			}
			// cx-private#1799 (RULED: STREAM-1) — the fold records the committing
			// principal under `actor` on every record (§8.2c); a field of that
			// name would hold the key twice in one record.
			if fname == 'actor' {
				return error('feature "${f.name}": noun "${nn.name}" declares a field named "actor" — actor is reserved: the fold records the committing principal under it on every record (xap_grammar_composition.md §8.2c); name the field for what it holds')
			}
			// §4.7 (#1306) — axis= is a CLOSED pair; a value outside it is a
			// malformed document, not a W14 conflict (the schema's own enum).
			axis := el_attr_str(fe, 'axis')
			if axis != '' && axis !in xap_gc_axes {
				return error('feature "${f.name}": noun "${nn.name}" [field name=${fname} axis=${axis}] — axis is valid-from or valid-to (§4.7)')
			}
			nn.fields[fname] = ftype
			nn.field_list << XapGField{
				name:    fname
				typ:     ftype
				repeats: el_attr_str(fe, 'repeats') == 'true'
				label:   el_attr_str(fe, 'label')
				axis:    axis
				el:      fe
			}
		}
		// #840 — [from 'feature/noun' …]: ONE reference per string item. A
		// whitespace-bearing string is deliberately ONE (unresolvable)
		// reference, not a separator-joined list — the shape is unambiguous
		// rather than lenient, so a stray join sentence fails the gate instead
		// of being silently split into plausible-looking names.
		if fe := xap_gc_child(ne, 'from') {
			for it in fe.items {
				r := xap_arg_name(it).trim_space()
				if r != '' {
					nn.from_refs << r
				}
			}
		}
		// §4.12 (#1305, RULED: 1308-CG-5) — [fold 'SOURCE']: the derived
		// noun's own producer. Structural emptiness is a malformed document;
		// whether the comprehension's sources are the noun's [from …] set,
		// whether it is pure, and whether it yields the noun's own shape are
		// W13, reported in the gate beside their siblings.
		if fe := xap_gc_child(ne, 'fold') {
			nn.fold = xap_gc_text_item(fe).trim_space()
			if nn.fold == '' {
				return error('feature "${f.name}": noun "${nn.name}" [fold] carries no comprehension (§4.12)')
			}
			nn.has_fold = true
		}
		// §4.5 (#1285, RULED: VG-1) — [views]: structural shape here (a child
		// without field=, an unknown child, two [default-order]s, a dir outside
		// asc|desc are malformed documents, CXER4873); the SEMANTIC checks —
		// does the field exist, is the default order sortable, is a facet over a
		// scalar — are W8 in the gate, reported never first-failure.
		if ve := xap_gc_child(ne, 'views') {
			nn.views_present = true
			nn.views_el = ve
			for ch in ve.items {
				if !ch.is_element() {
					continue
				}
				che := *ch.element()
				fld := el_attr_str(che, 'field')
				if fld == '' {
					return error('feature "${f.name}": noun "${nn.name}" [views] [${che.name}] requires field= (§4.5)')
				}
				match che.name {
					'sort' { nn.sorts << fld }
					'facet' { nn.facets << fld }
					'hidden' { nn.hidden << fld }
					'group' {
						// §4.5 (#1496, RULED: VG-3) — dir= is the order the
						// GROUPS come in, which is not the order of the rows
						// inside one (that is the noun's [default-order] or
						// the chosen sort=). Outside asc|desc it is a
						// malformed document, the arm [default-order] has.
						gdir := el_attr_str(che, 'dir')
						gd := if gdir == '' { 'asc' } else { gdir }
						if gd != 'asc' && gd != 'desc' {
							return error('feature "${f.name}": noun "${nn.name}" [group field=${fld} dir=${gdir}] — dir is asc or desc (§4.5)')
						}
						nn.groups << fld
					}
					'default-order' {
						if nn.default_order != '' {
							return error('feature "${f.name}": noun "${nn.name}" [views] carries two [default-order] children — at most one (§4.5)')
						}
						nn.default_order = fld
						dir := el_attr_str(che, 'dir')
						nn.default_dir = if dir == '' { 'asc' } else { dir }
						if nn.default_dir != 'asc' && nn.default_dir != 'desc' {
							return error('feature "${f.name}": noun "${nn.name}" [default-order dir=${dir}] — dir is asc or desc (§4.5)')
						}
					}
					else {
						return error('feature "${f.name}": noun "${nn.name}" [views] child [${che.name}] is not sort / facet / group / default-order / hidden (§4.5)')
					}
				}
			}
		}
		f.nouns << nn
	}
	if f.nouns.len == 0 {
		return error('feature "${f.name}": [nouns] requires at least one [noun]')
	}
	verbs_el := xap_gc_child(e, 'verbs') or {
		return error('feature "${f.name}": missing [verbs]')
	}
	for ve in xap_gc_children(verbs_el, 'verb') {
		mut v := XapGVerb{
			feature:     f.name
			name:        el_attr_str(ve, 'name')
			effect:      el_attr_str(ve, 'effect')
			scope:       el_attr_str(ve, 'scope')
			consequence: el_attr_str(ve, 'consequence')
			answers:     el_attr_str(ve, 'answers')
		}
		if v.name == '' {
			return error('feature "${f.name}": [verb] requires name=')
		}
		// §4.8 (#1307) — `answers` is a closed one-member vocabulary; a value
		// outside it is a malformed document. WHICH verb may carry it, and how
		// many, is W15.
		if v.answers != '' && v.answers != 'law' {
			return error('feature "${f.name}": verb "${v.name}" answers="${v.answers}" — the only answers value is law (§4.8)')
		}
		if v.effect !in xap_gc_effects {
			return error('feature "${f.name}": verb "${v.name}" effect="${v.effect}" outside {observe, act, arrange}')
		}
		if v.scope != '' && v.scope !in xap_gc_scopes {
			return error('feature "${f.name}": verb "${v.name}" scope="${v.scope}" outside {shared, local}')
		}
		if v.consequence != '' && v.consequence !in xap_gc_consequences {
			return error('feature "${f.name}": verb "${v.name}" consequence="${v.consequence}" outside {none, reversible, irreversible}')
		}
		ie := xap_gc_child(ve, 'intent') or {
			return error('feature "${f.name}": verb "${v.name}" requires [intent]')
		}
		// §6.1 N-COMPOSE-7 — read the parameter list off `[intent [do :v …]]`.
		// The `[do …]` head's FIRST item is the verb atom; every `[<param>]`
		// child after it is one parameter, in emission order.
		if de := xap_gc_child(ie, 'do') {
			for i, it in de.items {
				if i == 0 || !it.is_element() {
					continue
				}
				pn := it.element().name
				if pn != '' && pn !in v.params {
					v.params << pn
				}
			}
		}
		if ce := xap_gc_child(ve, 'constituents') {
			v.constituents = xap_gc_split_names(xap_gc_text_item(ce))
		}
		// §4.2/W7 (#865) — [writes N …]: one noun name per item (bare or
		// qualified). Parsed for the W7 deriver-reservation check.
		for we in xap_gc_children(ve, 'writes') {
			for it in we.items {
				t := xap_arg_name(it).trim_space()
				if t != '' {
					v.writes << t
				}
			}
		}
		// §4.4 (#867) — [reads N …]: the verb↔noun cohesion edges. Reads
		// stay UNRESTRICTED at runtime (§4.2 rule 3); parsing is for the
		// granularity graph only.
		for re0 in xap_gc_children(ve, 'reads') {
			for it in re0.items {
				t := xap_arg_name(it).trim_space()
				if t != '' {
					v.reads << t
				}
			}
		}
		// §4.11 (#1304) — [transition field=F from='a b' to=c]. Shape is a
		// document question (CXER4873); whether F is an enum field of a
		// written noun and whether the states are members is W12.
		for te in xap_gc_children(ve, 'transition') {
			mut tr := XapGTransition{
				field: el_attr_str(te, 'field')
				froms: xap_gc_split_names(el_attr_str(te, 'from'))
				to:    el_attr_str(te, 'to')
				el:    te
			}
			if tr.field == '' || tr.to == '' {
				return error('feature "${f.name}": verb "${v.name}" [transition] requires field= and to= (§4.11)')
			}
			v.transitions << tr
		}
		// RULED: 1352-g — documentation clauses ride through composition.
		for de0 in xap_gc_children(ve, 'summary') {
			v.docs << de0
		}
		for de0 in xap_gc_children(ve, 'doc') {
			v.docs << de0
		}
		f.verbs << v
	}
	if f.verbs.len == 0 {
		return error('feature "${f.name}": [verbs] requires at least one [verb]')
	}
	// §4.3a (#1181, RULED: AD-1) — SELECT rides the EFFECTIVE document as a
	// [selection …] child, and it is a NARROWING, not a presentation hint:
	// a withdrawn verb keeps its entry and is refused at ρ. Two obligations
	// are enforced here because this is where the effective document meets
	// the composer: selected names MUST exist (§4.3 — a refinement of nothing
	// is a new meaning wearing a familiar shape), and a [not-offered] MUST
	// carry why= (the W16-b rule: a reasoned absence is a state a deployment
	// can be held to; an unreasoned one is the hole with a label on it).
	if sel := xap_gc_child(e, 'selection') {
		for so in xap_gc_children(sel, 'offer') {
			sv := xap_gc_selected_name(f.name, el_attr_str(so, 'verb'))
			if sv == '' {
				return error('feature "${f.name}": [offer] requires verb=')
			}
			if !xap_gc_declares_verb(f, sv) {
				return error('feature "${f.name}": [selection] offers "${sv}", which the feature does not declare')
			}
		}
		for no in xap_gc_children(sel, 'not-offered') {
			sv := xap_gc_selected_name(f.name, el_attr_str(no, 'verb'))
			if sv == '' {
				return error('feature "${f.name}": [not-offered] requires verb=')
			}
			why := el_attr_str(no, 'why')
			if why == '' {
				return error('feature "${f.name}": [not-offered verb="${sv}"] requires why= — an unreasoned absence does not account for its verb (§4.3a)')
			}
			mut found := false
			for mut v in f.verbs {
				if v.name == sv {
					v.not_offered = true
					v.not_offered_why = why
					found = true
				}
			}
			if !found {
				return error('feature "${f.name}": [selection] withdraws "${sv}", which the feature does not declare')
			}
		}
	}
	if re := xap_gc_child(e, 'rules') {
		for rl in xap_gc_children(re, 'rule') {
			mut r := XapGRule{
				feature:  f.name
				name:     el_attr_str(rl, 'name')
				kind:     el_attr_str(rl, 'kind')
				verb:     el_attr_str(rl, 'verb')
				when:     el_attr_str(rl, 'when')
				after:    el_attr_str(rl, 'after')
				requires: el_attr_str(rl, 'requires')
				nouns:    xap_gc_split_names(el_attr_str(rl, 'nouns'))
				of:       xap_gc_split_names(el_attr_str(rl, 'of'))
				scope:    el_attr_str(rl, 'scope')
			}
			if r.name == '' {
				return error('feature "${f.name}": [rule] requires name=')
			}
			if r.kind !in xap_gc_rule_kinds {
				return error('feature "${f.name}": rule "${r.name}" kind="${r.kind}" outside the rule-kind enum')
			}
			// §4.9a (#1302) — scope is a CLOSED pair; a value outside it is a
			// malformed document. WHERE the scope may be declared is W10.
			if r.scope == '' {
				r.scope = 'row'
			}
			if r.scope !in xap_gc_rule_scopes {
				return error('feature "${f.name}": rule "${r.name}" scope="${r.scope}" — scope is row or fold (§4.9a)')
			}
			st := xap_gc_child(rl, 'statement') or {
				return error('feature "${f.name}": rule "${r.name}" requires a [statement]')
			}
			r.statement = xap_gc_text_item(st)
			r.bound = el_attr_str(rl, 'bound')
			r.ceiling = el_attr_str(rl, 'ceiling')
			// §4.10 (#1301) — the cardinality group's bounds. Declared TOGETHER
			// or not at all here; a cardinality rule missing them is W9, not a
			// malformed document (the gate reports it beside its siblings).
			minv := el_attr_str(rl, 'min')
			maxv := el_attr_str(rl, 'max')
			if minv != '' || maxv != '' {
				r.has_bounds = true
				r.cmin = minv.int()
				r.cmax = maxv.int()
			}
			// §4.9a (#1302) — [check 'SOURCE']: the law itself.
			if ce := xap_gc_child(rl, 'check') {
				r.check = xap_gc_text_item(ce).trim_space()
				if r.check == '' {
					return error('feature "${f.name}": rule "${r.name}" [check] carries no predicate (§4.9a)')
				}
				r.has_check = true
			}
			f.rules << r
		}
	}
	if fr := xap_gc_child(e, 'frames') {
		for ue in xap_gc_children(fr, 'use') {
			fam := el_attr_str(ue, 'frame')
			if fam !in xap_gc_frame_families {
				return error('feature "${f.name}": [use] frame="${fam}" outside {geo, time, value}')
			}
			f.frames << XapGFrameUse{
				feature: f.name
				family:  fam
				via:     el_attr_str(ue, 'via')
			}
		}
	}
	if ke := xap_gc_child(e, 'keys') {
		for kk in xap_gc_children(ke, 'key') {
			knm := el_attr_str(kk, 'name')
			kv := el_attr_str(kk, 'via')
			if knm == '' || kv == '' {
				return error('feature "${f.name}": [key] requires name= and via=')
			}
			kf := el_attr_str(kk, 'from')
			if kf != '' {
				xap_gc_cite_parse(kf) or {
					return error('feature "${f.name}": [key name=${knm}] ${err.msg()}')
				}
			}
			f.keys << XapGKey{
				feature: f.name
				name:    knm
				via:     kv
				from:    kf
			}
		}
	}
	reqs_el := xap_gc_child(e, 'requirements') or {
		return error('feature "${f.name}": missing [requirements]')
	}
	reqs := xap_gc_children(reqs_el, 'requirement')
	if reqs.len == 0 {
		return error('feature "${f.name}": [requirements] requires at least one [requirement]')
	}
	for rq in reqs {
		rkind := el_attr_str(rq, 'kind')
		if rkind !in xap_gc_requirement_kinds {
			return error('feature "${f.name}": requirement kind="${rkind}" outside {functional, quality, domain}')
		}
	}
	return f
}

// xap_gc_load flattens + validates the argument list into the feature set.
// Structurally identical duplicates collapse (the §3.1 idempotence law —
// `compose(A, A) ≡ A` governs the operator); same-NAME different-CONTENT
// features are both kept so W1 rejects them.
// xap_gc_items flattens the variadic argument packing down to the leaves the
// compose surface grades — the ONE place the `*$features` sequence is unwrapped,
// so the optional trailing options map (§8.1; RULED: 1359-b) is peeled off the
// same list the feature documents come from and nothing can see a different
// argument order than the gate does.
fn xap_gc_items(args []cx.Node) []cx.Node {
	mut items := []cx.Node{}
	for a in args {
		items << xap_gc_flatten(a)
	}
	return items
}

fn xap_gc_is_opts_map(n cx.Node) bool {
	if n.is_map_node() {
		return true
	}
	return n.is_element() && n.element().name == 'map'
}

// xap_gc_selection reads the OPTIONAL trailing map of `[$xap:compose]` /
// `[$xap:compose-report]` (§8.1, RULED: 1359-b): the deployment host hands the
// `[features …]` element it already read at boot (distribution spec §6.3 step
// 1) straight through as `{selection: …}`, in the shape this module's other
// optional arguments take. The option set is CLOSED — an unknown key refuses
// rather than riding along silently, which is the whole failure class #982
// reported on the host's own opts map.
// XapGOpts — the trailing options map, parsed. The option set is CLOSED
// (§8.1): `selection:` (§4.3b; RULED: 1359-b), `vocabularies:` and `policy:`
// (§4.14; RULED: STREAM-1, cx-private#1199).
struct XapGOpts {
mut:
	selection     cx.Element
	has_selection bool
	vocabs        []XapGVocab
	has_vocabs    bool
	fail          bool // policy: :fail — an undeclared key is a :w16 conflict, not a note
}

fn xap_gc_opts(m cx.Node) !XapGOpts {
	keys := xap_map_key_images(m)
	for k in keys {
		if k !in ['selection', 'vocabularies', 'policy'] {
			return error('unknown compose option `${k}:` — the optional trailing map carries `selection:`, `vocabularies:` and `policy:` only (§8.1; RULED: 1359-b, STREAM-1)')
		}
	}
	if keys.len == 0 {
		return error('the trailing options map carries none of `selection:`, `vocabularies:`, `policy:` (§8.1; RULED: 1359-b)')
	}
	mut o := XapGOpts{}
	if sv := map_get_node(m, 'selection') {
		if !sv.is_element() || sv.element().name != 'features' {
			return error('`selection:` is the deployment\'s [features …] element itself, so the host passes what it read rather than a projection of it (§4.3b; RULED: 1359-b)')
		}
		o.selection = *sv.element()
		o.has_selection = true
	}
	if vv := map_get_node(m, 'vocabularies') {
		o.vocabs = xap_gc_vocabs(vv)!
		o.has_vocabs = true
	}
	if pv := map_get_node(m, 'policy') {
		if !o.has_vocabs {
			return error('`policy:` without `vocabularies:` — a policy over no declared vocabulary checks nothing (§4.14 item 4)')
		}
		pol := xap_arg_name(pv).trim_left(':')
		if pol !in ['warn', 'fail'] {
			return error('`policy:` is :warn or :fail, not "${pol}" (§4.14 item 6)')
		}
		o.fail = pol == 'fail'
	}
	return o
}

// xap_gc_load_sel loads the feature documents AND the options. Without a
// trailing map the selection and the vocabularies are absent and neither
// §4.3b's three checks nor §4.14's held-to-the-vocabulary checks run at all —
// bare feature documents, which is every existing caller.
fn xap_gc_load_sel(args []cx.Node) !([]XapGFeature, XapGOpts) {
	mut items := xap_gc_items(args)
	mut o := XapGOpts{}
	if items.len > 0 && xap_gc_is_opts_map(items[items.len - 1]) {
		o = xap_gc_opts(items[items.len - 1])!
		items = items[..items.len - 1].clone()
	}
	feats := xap_gc_load_items(items)!
	return feats, o
}

fn xap_gc_load(args []cx.Node) ![]XapGFeature {
	return xap_gc_load_items(xap_gc_items(args))
}

fn xap_gc_load_items(items []cx.Node) ![]XapGFeature {
	mut feats := []XapGFeature{}
	mut seen := map[string][]string{} // name → canonical renders already admitted
	for i, it in items {
		// #1497 (RULED: SD-1) — a kind=schema-as-data declaration expands
		// into the members compose synthesizes (xap_schema_as_data.md §2.3);
		// the feature's document — its Tier-1 address — stays the authored one.
		mut f := xap_gc_parse_feature(xap_sad_expand(it)) or {
			return error('argument ${i + 1}: ${err.msg()}')
		}
		f.doc = it
		canon := render_canonical(it)
		if canon in seen[f.name] {
			continue // idempotence: the same feature twice composes once
		}
		seen[f.name] << canon
		feats << f
	}
	return feats
}

// ── §4.3b the three compose-time fulfilment checks (RULED: 1359-a/1359-b) ────
//
// A KIT is N `[feature …]` documents in one `[features]` block and their verbs
// ARE the contract; a FULFILMENT is an ordinary feature package whose document
// carries `[fulfils feature= revision=]` rows; the DEPLOYMENT selects, with
// `[fulfilment package= features=]` rows inside its own `[features]` block.
// Compose receives that block as `{selection: …}` and checks, before any
// runtime boots: the claim exists at the revision (CXER4903), the verbs cover
// the contract (CXER4904), one fulfilment per kit feature (CXER4905). Each is
// REPORT-EVERY — the raise names every violating pair, never the first.
//
// IDENTITY (measured, RULED: 1359-b's "the branch measures the exact shape"):
// a `[fulfilment package=P …]` row resolves to the composed document whose
// `name=` is P. A `[feature …]` document declares no `package=` of its own, so
// `name=` is the only identity compose can see — and it is the identity the
// host already uses, which cross-checks every acquired manifest's `name=`
// against the deployment row's and loads `<name>.cx` as the contract module.
struct XapGFulfilment {
	code   string // the CXER code this violation raises
	at     string
	detail string
}

// XapGFulfilRow — one `[fulfilment package= features=]` row of the selection.
struct XapGFulfilRow {
	pkg      string
	features []string // empty with star=true: every claim the package declares
	star     bool
}

fn xap_gc_fulfil_rows(sel cx.Element) []XapGFulfilRow {
	mut rows := []XapGFulfilRow{}
	for r in xap_gc_children(sel, 'fulfilment') {
		pkg := el_attr_str(r, 'package')
		fs := el_attr_str(r, 'features')
		if fs == '*' {
			rows << XapGFulfilRow{
				pkg:  pkg
				star: true
			}
			continue
		}
		rows << XapGFulfilRow{
			pkg:      pkg
			features: xap_gc_split_names(fs)
		}
	}
	return rows
}

// xap_gc_doc_addr — the Tier-1 content address of a feature document: SHA-256
// of its strict canonical bytes, the same value `[$store:put-doc]` returns for
// the same node, so a `revision=` an author pinned by storing the kit document
// is the value compared here and no second identity is introduced.
fn xap_gc_doc_addr(f XapGFeature) string {
	return cx.cx_text_hash(render_canonical(f.doc)) or { '' }
}

// xap_gc_member_of strips a qualification so a kit verb's `[reads reading]` and
// its fulfilment's `[reads reading]` — each bare in its OWN feature, so each
// resolved to a different qualified name — compare as the members they are.
fn xap_gc_member_of(target string) string {
	if idx := target.last_index('/') {
		return target[idx + 1..]
	}
	return target
}

fn xap_gc_members(targets []string) []string {
	mut out := []string{}
	for t in targets {
		out << xap_gc_member_of(t)
	}
	return out
}

// xap_gc_selected_packages names every composed document the selection binds as
// a fulfilment. Those documents contribute their CLAIM and their verbs to the
// three checks and are then EXCLUDED from the composed grammar: §6's dispatch
// paragraph says the UX projection, the tool-descriptor projection and every
// agent read the KIT's verbs and never see the fulfilment, and a grammar
// carrying both would show every caller the rival it is not written against.
fn xap_gc_selected_packages(sel cx.Element) map[string]bool {
	mut out := map[string]bool{}
	for r in xap_gc_fulfil_rows(sel) {
		if r.pkg != '' {
			out[r.pkg] = true
		}
	}
	return out
}

fn xap_gc_fulfilment_checks(feats []XapGFeature, sel cx.Element) []XapGFulfilment {
	rows := xap_gc_fulfil_rows(sel)
	if rows.len == 0 {
		return []XapGFulfilment{}
	}
	mut byname := map[string]int{}
	for i, f in feats {
		byname[f.name] = i + 1 // +1: 0 is "absent" in a V map of ints
	}
	mut vios := []XapGFulfilment{}
	// The (package, kit feature) pairs the selection asserts. `*` asks the
	// resolved package which contracts it claims, which is what `*` means.
	mut pairs := [][]string{}
	for r in rows {
		if r.star {
			pi := byname[r.pkg] or { 0 }
			if pi == 0 {
				vios << XapGFulfilment{
					code:   xap_err_fulfilment_undeclared
					at:     r.pkg
					detail: 'the selection stands package "${r.pkg}" behind every contract it claims, but no composed [feature …] document is named "${r.pkg}" — a selection compose cannot resolve is a claim nobody made (§4.3b check 1)'
				}
				continue
			}
			for c in feats[pi - 1].fulfils {
				pairs << [r.pkg, c.feature]
			}
			continue
		}
		for k in r.features {
			pairs << [r.pkg, k]
		}
	}
	// ── check 3 first as a COUNT, so the pair loop below can skip a kit
	// feature two rivals claim: with no precedence order there is no document
	// to grade checks 1 and 2 against, and reporting coverage for an arbitrary
	// one of the two would be a pick compose is forbidden to make.
	mut claimed_by := map[string][]string{}
	for p in pairs {
		claimed_by[p[1]] << p[0]
	}
	mut ambiguous := map[string]bool{}
	mut amb_names := []string{}
	for p in pairs {
		k := p[1]
		if claimed_by[k].len > 1 && !ambiguous[k] {
			ambiguous[k] = true
			amb_names << k
		}
	}
	for _, p in pairs {
		pkg, kit := p[0], p[1]
		if ambiguous[kit] {
			continue
		}
		ki := byname[kit] or { 0 }
		if ki == 0 {
			vios << XapGFulfilment{
				code:   xap_err_fulfilment_undeclared
				at:     kit
				detail: 'the selection stands "${pkg}" behind kit feature "${kit}", which is not among the composed [feature …] documents (§4.3b check 1)'
			}
			continue
		}
		pi := byname[pkg] or { 0 }
		if pi == 0 {
			vios << XapGFulfilment{
				code:   xap_err_fulfilment_undeclared
				at:     '${pkg} → ${kit}'
				detail: 'the selected package "${pkg}" is not among the composed [feature …] documents, so nothing carries a [fulfils feature=${kit} …] row to check (§4.3b check 1)'
			}
			continue
		}
		kf := feats[ki - 1]
		pf := feats[pi - 1]
		mut claim := XapGFulfils{}
		mut found := false
		for c in pf.fulfils {
			if c.feature == kit {
				claim = c
				found = true
				break
			}
		}
		if !found {
			vios << XapGFulfilment{
				code:   xap_err_fulfilment_undeclared
				at:     '${pkg} → ${kit}'
				detail: 'package "${pkg}" declares no [fulfils feature=${kit} …] row — the deployment selected it, the package never claimed the contract (§4.3b check 1)'
			}
			continue
		}
		addr := xap_gc_doc_addr(kf)
		if claim.revision != addr {
			vios << XapGFulfilment{
				code:   xap_err_fulfilment_undeclared
				at:     '${pkg} → ${kit}'
				detail: 'package "${pkg}" claims "${kit}" at revision ${claim.revision}; the kit document being composed is ${addr} — a fulfilment is written against an EXACT contract, so a kit that moved is a contract to be re-claimed, never one silently inherited (§4.3b check 1)'
			}
			continue
		}
		vios << xap_gc_coverage_checks(kf, pf)
	}
	for k in amb_names {
		vios << XapGFulfilment{
			code:   xap_err_fulfilment_ambiguous
			at:     k
			detail: 'kit feature "${k}" is claimed by ${claimed_by[k].len} selected packages (${claimed_by[k].join(', ')}) — two rivals behind one contract is a question the deployment answers, never one compose may pick (§4.3b check 3)'
		}
	}
	return vios
}

// xap_gc_coverage_checks — §4.3b check 2. For every `[verb]` of the kit feature
// the fulfilment declares a verb of the SAME NAME, whose `[intent]` argument
// shape is the same, whose consequence is the same, and whose `[reads]`/
// `[writes]` are WITHIN the kit verb's. Within, not equal: the call runs under
// the KIT feature's grants, so a read outside them is authority the contract
// never asked for; touching LESS than the contract permits is legitimate.
fn xap_gc_coverage_checks(kf XapGFeature, pf XapGFeature) []XapGFulfilment {
	mut vios := []XapGFulfilment{}
	mut pv := map[string]int{}
	for i, v in pf.verbs {
		pv[v.name] = i + 1
	}
	for kv in kf.verbs {
		idx := pv[kv.name] or { 0 }
		if idx == 0 {
			vios << XapGFulfilment{
				code:   xap_err_fulfilment_incomplete
				at:     '${kf.name}/${kv.name}'
				detail: 'the fulfilment "${pf.name}" declares no verb "${kv.name}" — a contract verb nothing stands behind is a call with nowhere to land (§4.3b check 2)'
			}
			continue
		}
		fv := pf.verbs[idx - 1]
		if kv.params.join(' ') != fv.params.join(' ') {
			vios << XapGFulfilment{
				code:   xap_err_fulfilment_incomplete
				at:     '${kf.name}/${kv.name}'
				detail: 'intent parameter list: the contract declares (${kv.params.join(', ')}) and "${pf.name}" declares (${fv.params.join(', ')}) — the list is what a client reads to build an act, so a different shape is a different verb (§4.3b check 2)'
			}
			continue
		}
		kc := xap_gc_cons_of_rank(xap_gc_cons_rank(kv.consequence))
		fc := xap_gc_cons_of_rank(xap_gc_cons_rank(fv.consequence))
		if kc != fc {
			vios << XapGFulfilment{
				code:   xap_err_fulfilment_incomplete
				at:     '${kf.name}/${kv.name}'
				detail: 'consequence: the contract declares ${kc} and "${pf.name}" declares ${fc} — what an act costs to undo is the contract\'s statement, never the rival\'s (§4.3b check 2)'
			}
			continue
		}
		kreads := xap_gc_members(kv.reads)
		kwrites := xap_gc_members(kv.writes)
		for r in xap_gc_members(fv.reads) {
			if r !in kreads {
				vios << XapGFulfilment{
					code:   xap_err_fulfilment_incomplete
					at:     '${kf.name}/${kv.name}'
					detail: 'reads: "${pf.name}" reads "${r}", which the contract verb does not declare — the call runs under the KIT feature\'s grants, so a read outside them is authority the contract never asked for (§4.3b check 2)'
				}
			}
		}
		for w in xap_gc_members(fv.writes) {
			if w !in kwrites {
				vios << XapGFulfilment{
					code:   xap_err_fulfilment_incomplete
					at:     '${kf.name}/${kv.name}'
					detail: 'writes: "${pf.name}" writes "${w}", which the contract verb does not declare — the call runs under the KIT feature\'s grants, so a write outside them is authority the contract never asked for (§4.3b check 2)'
				}
			}
		}
	}
	return vios
}

// xap_gc_fulfilment_items renders the violations as the payload an err (or a
// compose-report) carries: one `[fulfilment code= at= detail=]` entry each, in
// their own element name rather than `[conflict …]`, whose `code=` vocabulary
// is the closed W-gate set. Report-every: EVERY violation rides, whichever
// class the raise takes its code from.
fn xap_gc_fulfilment_items(vios []XapGFulfilment) []cx.Node {
	mut items := []cx.Node{}
	for v in vios {
		items << mk_elem('fulfilment', [mk_attr('code', v.code), mk_attr('at', v.at),
			mk_attr('detail', v.detail)], [])
	}
	return items
}

// xap_gc_without_fulfilments drops the documents the selection bound as
// fulfilments from the set the gate composes into a grammar.
fn xap_gc_without_fulfilments(feats []XapGFeature, sel cx.Element) []XapGFeature {
	sp := xap_gc_selected_packages(sel)
	if sp.len == 0 {
		return feats
	}
	mut out := []XapGFeature{}
	for f in feats {
		if f.name in sp {
			continue
		}
		out << f
	}
	return out
}

fn xap_gc_effect_rank(e string) int {
	return match e {
		'act' { 2 }
		'arrange' { 1 }
		else { 0 } // observe
	}
}

fn xap_gc_scope_rank(s string) int {
	return if s == 'shared' { 1 } else { 0 }
}

fn xap_gc_cons_rank(c string) int {
	return match c {
		'irreversible' { 2 }
		'reversible' { 1 }
		else { 0 } // none
	}
}

fn xap_gc_effect_of_rank(r int) string {
	return match r {
		2 { 'act' }
		1 { 'arrange' }
		else { 'observe' }
	}
}

fn xap_gc_scope_of_rank(r int) string {
	return if r == 1 { 'shared' } else { 'local' }
}

fn xap_gc_cons_of_rank(r int) string {
	return match r {
		2 { 'irreversible' }
		1 { 'reversible' }
		else { 'none' }
	}
}

// xap_gc_verb_floor derives a composite verb's signature floor over its
// constituents (§6): effect = max along observe<arrange<act; scope = shared if
// any shared; consequence = max along none<reversible<irreversible. Constituents
// missing from the composed grammar are W5 conflicts elsewhere and skipped here.
// `depth` bounds constituent-chain recursion: a cyclic constituent graph is a
// W5 conflict (xap_gc_gate) and the composition is rejected, so the floor
// value under a cycle is moot — the cap only keeps the walk terminating.
const xap_gc_max_constituent_depth = 64

fn xap_gc_verb_floor(v XapGVerb, vmap map[string]XapGVerb, depth int) (int, int, int) {
	mut ef := 0
	mut sc := 0
	mut cq := 0
	if depth > xap_gc_max_constituent_depth {
		return ef, sc, cq
	}
	for c in v.constituents {
		cv := vmap[c] or { continue }
		cef := xap_gc_effect_rank(cv.effect)
		csc := xap_gc_scope_rank(xap_gc_verb_scope(cv, vmap, depth + 1))
		ccq := xap_gc_cons_rank(xap_gc_verb_consequence(cv, vmap, depth + 1))
		if cef > ef {
			ef = cef
		}
		if csc > sc {
			sc = csc
		}
		if ccq > cq {
			cq = ccq
		}
	}
	return ef, sc, cq
}

// xap_gc_verb_scope / xap_gc_verb_consequence: the EFFECTIVE signature values —
// a declared value wins; an underived verb defaults per feature.cxs (local /
// none); a derived verb's absent value adopts its floor.
fn xap_gc_verb_scope(v XapGVerb, vmap map[string]XapGVerb, depth int) string {
	if v.scope != '' {
		return v.scope
	}
	if v.constituents.len > 0 {
		_, sc, _ := xap_gc_verb_floor(v, vmap, depth)
		return xap_gc_scope_of_rank(sc)
	}
	return 'local'
}

fn xap_gc_verb_consequence(v XapGVerb, vmap map[string]XapGVerb, depth int) string {
	if v.consequence != '' {
		return v.consequence
	}
	if v.constituents.len > 0 {
		_, _, cq := xap_gc_verb_floor(v, vmap, depth)
		return xap_gc_cons_of_rank(cq)
	}
	return 'none'
}

// xap_gc_key_regs resolves one feature key onto its nouns: every noun carrying
// the `via` field registers, contributing that field's type (the W2 subject).
fn xap_gc_key_regs(f XapGFeature, k XapGKey) []XapGReg {
	mut out := []XapGReg{}
	for nn in f.nouns {
		if t := nn.fields[k.via] {
			out << XapGReg{
				feature: f.name
				noun:    '${f.name}/${nn.name}'
				via:     k.via
				typ:     t
				from:    k.from
			}
		}
	}
	return out
}

fn xap_gc_frame_regs(f XapGFeature, fr XapGFrameUse) []XapGReg {
	mut out := []XapGReg{}
	if fr.via == '' {
		return out
	}
	for nn in f.nouns {
		if t := nn.fields[fr.via] {
			out << XapGReg{
				feature: f.name
				noun:    '${f.name}/${nn.name}'
				via:     fr.via
				typ:     t
			}
		}
	}
	return out
}

// xap_gc_frame_type_ok checks a frame registration's field type against the
// family's coordinate type (W3): geo → position; time → instant/interval;
// value → an ordered scalar (anything that is not a coordinate of the other
// two families — the type vocabulary is deliberately open).
fn xap_gc_frame_type_ok(family string, typ string) bool {
	return match family {
		'geo' { typ == 'geo-point' }
		'time' { typ == 'instant' || typ == 'interval' }
		else { typ != 'geo-point' && typ != 'instant' && typ != 'interval' }
	}
}

// xap_gc_scc finds strongly connected components of the ordering graph
// (Tarjan, recursive) — every ordering cycle lives in an SCC of size > 1 or a
// self-loop, so reporting per-SCC reports ALL cycle violations deterministically.
struct XapGTarjan {
mut:
	edges    map[string][]string
	index    map[string]int
	lowlink  map[string]int
	on_stack map[string]bool
	stack    []string
	counter  int
	sccs     [][]string
}

fn (mut t XapGTarjan) strongconnect(v string) {
	t.index[v] = t.counter
	t.lowlink[v] = t.counter
	t.counter++
	t.stack << v
	t.on_stack[v] = true
	mut nexts := t.edges[v].clone()
	nexts.sort()
	for w in nexts {
		if w !in t.index {
			t.strongconnect(w)
			if t.lowlink[w] < t.lowlink[v] {
				t.lowlink[v] = t.lowlink[w]
			}
		} else if t.on_stack[w] {
			if t.index[w] < t.lowlink[v] {
				t.lowlink[v] = t.index[w]
			}
		}
	}
	if t.lowlink[v] == t.index[v] {
		mut comp := []string{}
		for {
			w := t.stack.pop()
			t.on_stack[w] = false
			comp << w
			if w == v {
				break
			}
		}
		t.sccs << comp
	}
}

fn xap_gc_ordering_cycles(edges map[string][]string) [][]string {
	mut t := XapGTarjan{
		edges: edges.clone()
	}
	mut nodes := map[string]bool{}
	for k, vs in edges {
		nodes[k] = true
		for v in vs {
			nodes[v] = true
		}
	}
	mut keys := nodes.keys()
	keys.sort()
	for k in keys {
		if k !in t.index {
			t.strongconnect(k)
		}
	}
	mut out := [][]string{}
	for comp in t.sccs {
		if comp.len > 1 {
			mut c := comp.clone()
			c.sort()
			out << c
		} else if comp.len == 1 && comp[0] in edges[comp[0]] {
			out << comp // self-loop
		}
	}
	return out
}

// xap_gc_gate runs the W1–W6 compose-time well-formedness checks (§4) over the
// feature set and reports EVERY violation (never first-failure). W6 (bare-term
// resolvability) is structural — the ρ index is built by construction in
// xap_gc_grammar_doc, so it cannot be violated here.
fn xap_gc_gate(feats []XapGFeature) []XapGConflict {
	mut confs := []XapGConflict{}
	// membership indexes (qualified names + feature names)
	mut feat_set := map[string]bool{}
	mut verb_set := map[string]bool{}
	mut noun_set := map[string]bool{}
	mut vmap := map[string]XapGVerb{}
	for f in feats {
		feat_set[f.name] = true
		for v in f.verbs {
			verb_set['${f.name}/${v.name}'] = true
			vmap['${f.name}/${v.name}'] = v
		}
		for nn in f.nouns {
			noun_set['${f.name}/${nn.name}'] = true
		}
	}
	// W1 — feature-name VALIDITY: unique, and ONE SEGMENT (§2; RULED: 1191-a)
	mut by_name := map[string]int{}
	for f in feats {
		by_name[f.name]++
	}
	mut w1_names := by_name.keys()
	w1_names.sort()
	for nm in w1_names {
		if by_name[nm] > 1 {
			confs << XapGConflict{
				code:   ':w1'
				at:     nm
				detail: '${by_name[nm]} distinct features named "${nm}" — feature names must be unique in a XAP'
			}
		}
		// A qualified name is `<feature>/<member>` (§2), so `/` in a feature
		// name makes the composed grammar's own names un-parseable: nothing
		// can split `pb/store/seal` without already knowing the feature set.
		// This used to validate, compose and qualify correctly and then refuse
		// EVERY ordering rule at W4, because the rule-target scope check read
		// the head of the FIRST slash as the owner — a signal that arrived at
		// the first rule, long after the naming choice, pointing at the rule.
		// `feature.cxs` refuses it by pattern at `cx validate`; this is the
		// same law for a `[feature]` value that never met the schema.
		if nm.contains('/') {
			confs << XapGConflict{
				code:   ':w1'
				at:     nm
				detail: 'feature name "${nm}" is not a single segment — "/" is the member-qualification separator (§2: <feature>/<verb>, <feature>/<noun>) and is therefore taken; qualify a publisher with "." instead, e.g. "${nm.replace('/', '.')}"'
			}
		}
	}
	// W2 — key compatibility (every registration onto one key name agrees on type)
	mut key_regs := map[string][]XapGReg{}
	for f in feats {
		for k in f.keys {
			regs := xap_gc_key_regs(f, k)
			if regs.len == 0 {
				confs << XapGConflict{
					code:   ':w2'
					at:     '${f.name}/${k.name}'
					detail: 'key "${k.name}" via="${k.via}" names no field of any ${f.name} noun'
				}
				continue
			}
			key_regs[k.name] << regs
		}
	}
	mut key_names := key_regs.keys()
	key_names.sort()
	for kn in key_names {
		mut types := []string{}
		for r in key_regs[kn] {
			if r.typ !in types {
				types << r.typ
			}
		}
		if types.len > 1 {
			types.sort()
			confs << XapGConflict{
				code:   ':w2'
				at:     kn
				detail: 'key "${kn}" registered with conflicting value types: ${types.join(' vs ')}'
			}
		}
	}
	// W3 — frame-registration validity (via names an existing field, typed to
	// the family's coordinate type)
	for f in feats {
		for fr in f.frames {
			if fr.via == '' {
				continue // a composite's join declaration — no registration
			}
			regs := xap_gc_frame_regs(f, fr)
			if regs.len == 0 {
				confs << XapGConflict{
					code:   ':w3'
					at:     '${f.name}: frame=${fr.family} via=${fr.via}'
					detail: 'frame registration via="${fr.via}" names no field of any ${f.name} noun'
				}
				continue
			}
			for r in regs {
				if !xap_gc_frame_type_ok(fr.family, r.typ) {
					confs << XapGConflict{
						code:   ':w3'
						at:     '${f.name}: frame=${fr.family} via=${fr.via}'
						detail: 'field "${fr.via}" of ${r.noun} has type "${r.typ}", not a ${fr.family} coordinate'
					}
				}
			}
		}
	}
	// W4 — rule consistency over the merged rule set (structured targets only;
	// prose-only rules are runtime-class and not statically checked)
	mut coverage := map[string][]XapGRule{} // '<verb>\x00<when>' → mandate/exclusion rules
	mut ordering_edges := map[string][]string{}
	for f in feats {
		uses_set := f.uses.clone()
		for r in f.rules {
			// scope reach: a structured target must be the rule's own feature's
			// grammar or (for composites) inside its uses set (§3 rule scoping)
			for tgt in [r.verb, r.after] {
				if tgt == '' {
					continue
				}
				owner := tgt.all_before('/')
				if owner != f.name && owner !in uses_set {
					confs << XapGConflict{
						code:   ':w4'
						at:     '${f.name}/${r.name}'
						detail: 'rule target "${tgt}" reaches outside ${f.name}\'s grammar and its uses set'
					}
				} else if tgt !in verb_set {
					confs << XapGConflict{
						code:   ':w4'
						at:     '${f.name}/${r.name}'
						detail: 'rule target "${tgt}" is not a verb of the composed grammar'
					}
				}
			}
			if r.kind in ['mandate', 'exclusion'] && r.verb != '' {
				coverage['${r.verb}\x00${r.when}'] << r
			}
			if r.kind == 'ordering' && r.verb != '' && r.after != '' {
				ordering_edges[r.after] << r.verb // `after` runs first
			}
			if r.kind == 'dependency' && r.requires != '' {
				if r.requires !in verb_set && r.requires !in noun_set && r.requires !in feat_set {
					confs << XapGConflict{
						code:   ':w4'
						at:     '${f.name}/${r.name}'
						detail: 'dependency target "${r.requires}" does not exist in the composed grammar'
					}
				}
			}
		}
	}
	mut cov_keys := coverage.keys()
	cov_keys.sort()
	for ck in cov_keys {
		rules := coverage[ck]
		mandates := rules.filter(it.kind == 'mandate')
		exclusions := rules.filter(it.kind == 'exclusion')
		if mandates.len > 0 && exclusions.len > 0 {
			verb := ck.all_before('\x00')
			when := ck.all_after('\x00')
			confs << XapGConflict{
				code:   ':w4'
				at:     verb
				detail: 'mandate "${mandates[0].feature}/${mandates[0].name}" and exclusion "${exclusions[0].feature}/${exclusions[0].name}" cover the same (verb "${verb}", when=${when}) pair'
			}
		}
	}
	for cyc in xap_gc_ordering_cycles(ordering_edges) {
		confs << XapGConflict{
			code:   ':w4'
			at:     cyc.join(' ')
			detail: 'ordering rules form a cycle over: ${cyc.join(', ')}'
		}
	}
	// W5 — derived-reference existence + §6 signature-weakening (W5-class)
	mut constituent_edges := map[string][]string{}
	for f in feats {
		for u in f.uses {
			if u !in feat_set {
				confs << XapGConflict{
					code:   ':w5'
					at:     f.name
					detail: 'composite "${f.name}" uses "${u}", which is not in the composed feature set'
				}
			}
		}
		// #840 — W5 covers every qualified noun reference in a derived noun's
		// [from …]. Before this the noun parser read `name` and `derived` and
		// stopped, so the one part of a composite describing its actual content
		// was unvalidated free text while `uses` and `constituents` beside it
		// were strict. A composite could name a noun in a feature that is not
		// enabled and compose clean.
		for nn in f.nouns {
			if !nn.derived {
				continue
			}
			nqname := '${f.name}/${nn.name}'
			if nn.from_refs.len == 0 {
				confs << XapGConflict{
					code:   ':w5'
					at:     nqname
					detail: 'derived noun "${nqname}" declares no [from …] source list'
				}
				continue
			}
			for r in nn.from_refs {
				if r !in noun_set {
					confs << XapGConflict{
						code:   ':w5'
						at:     nqname
						detail: '[from …] reference "${r}" is not a noun of the composed grammar'
					}
				}
			}
		}
		// §4.4 rider (#867, ruled 3a) — a validity rule's nouns= list is
		// existence-checked when declared (bare = own feature; qualified =
		// the composed set), exactly like the other structured targets.
		for r in f.rules {
			for n0 in r.nouns {
				qn := if n0.contains('/') { n0 } else { '${f.name}/${n0}' }
				if qn !in noun_set {
					confs << XapGConflict{
						code:   ':w5'
						at:     '${f.name}/${r.name}'
						detail: 'rule nouns= names "${n0}", which is not a noun of the composed grammar (§4.4)'
					}
				}
			}
		}
		for v in f.verbs {
			if v.constituents.len == 0 {
				continue
			}
			qname := '${f.name}/${v.name}'
			for c in v.constituents {
				if c !in verb_set {
					confs << XapGConflict{
						code:   ':w5'
						at:     qname
						detail: 'constituent "${c}" is not a verb of the composed grammar'
					}
				}
				constituent_edges[qname] << c
			}
			fef, fsc, fcq := xap_gc_verb_floor(v, vmap, 0)
			if xap_gc_effect_rank(v.effect) < fef {
				confs << XapGConflict{
					code:   ':w5'
					at:     qname
					detail: 'declared effect="${v.effect}" weakens the derived floor "${xap_gc_effect_of_rank(fef)}"'
				}
			}
			if v.scope != '' && xap_gc_scope_rank(v.scope) < fsc {
				confs << XapGConflict{
					code:   ':w5'
					at:     qname
					detail: 'declared scope="${v.scope}" weakens the derived floor "${xap_gc_scope_of_rank(fsc)}"'
				}
			}
			if v.consequence != '' && xap_gc_cons_rank(v.consequence) < fcq {
				confs << XapGConflict{
					code:   ':w5'
					at:     qname
					detail: 'declared consequence="${v.consequence}" weakens the derived floor "${xap_gc_cons_of_rank(fcq)}"'
				}
			}
		}
	}
	// a cyclic constituent graph can never derive a signature floor (§6)
	for cyc in xap_gc_ordering_cycles(constituent_edges) {
		confs << XapGConflict{
			code:   ':w5'
			at:     cyc.join(' ')
			detail: 'constituent declarations form a cycle over: ${cyc.join(', ')}'
		}
	}
	// W7 (#865, R8.2/§4.2) — derived-noun write exclusivity: no verb of the
	// composed grammar may declare [writes] onto a derived=true noun. The
	// noun is deriver-reserved; the manual-override shape is a SOURCE noun
	// the deriver folds, never a write verb. Resolution mirrors the writes
	// convention in the feature docs: own-feature bare name first, then a
	// qualified reference, then a unique bare match across the set. A writes
	// target that resolves to nothing is not W7's question (reads/writes
	// prose stays otherwise ungated here), so it is skipped, not refused.
	mut derived_q := map[string]bool{}
	mut bare_nouns := map[string][]string{}
	for f in feats {
		for nn in f.nouns {
			qn := '${f.name}/${nn.name}'
			bare_nouns[nn.name] << qn
			if nn.derived {
				derived_q[qn] = true
			}
		}
	}
	for f in feats {
		for v in f.verbs {
			for t in v.writes {
				mut resolved := ''
				if t.contains('/') {
					resolved = t
				} else if '${f.name}/${t}' in noun_set {
					resolved = '${f.name}/${t}'
				} else if t in bare_nouns && bare_nouns[t].len == 1 {
					resolved = bare_nouns[t][0]
				}
				if resolved != '' && resolved in derived_q {
					confs << XapGConflict{
						code:   ':w7'
						at:     '${f.name}/${v.name}'
						detail: 'verb declares [writes] onto derived noun "${resolved}" — a derived noun is deriver-reserved (§4.2); model a manual override as a source noun the deriver folds'
					}
				}
			}
		}
	}
	// W8 — view-declaration validity (§4.5, RULED: VG-1). Every [views] child
	// names a field of ITS noun; a [default-order] field is also [sort]-declared;
	// a [facet] is over a scalar, never a sub-noun; one field once per role.
	for f in feats {
		mut own_nouns := map[string]bool{}
		for nn in f.nouns {
			own_nouns[nn.name] = true
		}
		// §4.10 item 4 (#1301) — a [facet] over a cardinality GROUP is
		// admitted where §4.5's "never a sub-noun" arm would refuse it: a
		// group HAS values to count, namely the alternatives' own names.
		mut in_group := map[string]bool{}
		for r in f.rules {
			if r.kind != 'cardinality' || r.of.len == 0 || r.nouns.len != 1 {
				continue
			}
			gn := if r.nouns[0].contains('/') { r.nouns[0].all_after('/') } else { r.nouns[0] }
			for fld in r.of {
				in_group['${gn}#${fld}'] = true
			}
		}
		for nn in f.nouns {
			if !nn.views_present {
				continue
			}
			mut seen := map[string]bool{}
			mut facets := []string{}
			for fld in nn.facets {
				if '${nn.name}#${fld}' in in_group {
					// The group exception. The field's existence and its
					// once-per-role uniqueness still hold, so it is checked
					// with the sub-noun arm turned off rather than skipped.
					xap_gc_w8_role(mut confs, f.name, nn, 'facet', [fld], map[string]bool{}, mut
						seen)
					continue
				}
				facets << fld
			}
			xap_gc_w8_role(mut confs, f.name, nn, 'sort', nn.sorts, own_nouns, mut seen)
			xap_gc_w8_role(mut confs, f.name, nn, 'facet', facets, own_nouns, mut seen)
			// §4.5 (#1496, RULED: VG-3) — a [group] is checked on the SAME
			// ground a [facet] is: the field exists, it is named once in the
			// group role, and it is a scalar's values rather than a sub-noun,
			// which has none to partition by.
			xap_gc_w8_role(mut confs, f.name, nn, 'group', nn.groups, own_nouns, mut seen)
			xap_gc_w8_role(mut confs, f.name, nn, 'hidden', nn.hidden, own_nouns, mut seen)
			if nn.default_order != '' {
				if nn.default_order !in nn.fields {
					confs << XapGConflict{
						code:   ':w8'
						at:     '${f.name}/${nn.name}#${nn.default_order}'
						detail: '[default-order field=${nn.default_order}] names no field of noun "${nn.name}" (§4.5)'
					}
				} else if nn.default_order !in nn.sorts {
					confs << XapGConflict{
						code:   ':w8'
						at:     '${f.name}/${nn.name}#${nn.default_order}'
						detail: '[default-order field=${nn.default_order}] is not [sort]-declared — an order the viewer cannot choose back into is a trap (§4.5)'
					}
				}
			}
		}
	}
	// W11 — field-type resolution (§4.6, RULED: 1308-CG-3). `type=` was free
	// text: the gate read it and checked nothing, so a misspelling composed
	// green and a downstream consumer could not learn from the grammar whether
	// a field was an enum, a range, or a typo (#1303, #1193). It now resolves
	// three ways — the closed scalar set, a SIBLING noun, or a name in the
	// feature's [types] — and nothing else.
	for f in feats {
		mut own_nouns := map[string]bool{}
		for nn in f.nouns {
			own_nouns[nn.name] = true
		}
		mut type_names := map[string]XapGType{}
		for t in f.types {
			type_names[t.name] = t
			if t.base !in xap_gc_schema_bases && t.base !in xap_gc_scalar_base
				&& t.base != xap_gc_geo_point {
				confs << XapGConflict{
					code:   ':w11'
					at:     '${f.name}:${t.name}'
					detail: 'type "${t.name}::${t.base}" — the base is neither a grammar scalar nor a core/schema.md scalar shape (§4.6)'
				}
			}
		}
		for nn in f.nouns {
			for fl in nn.field_list {
				at := '${f.name}/${nn.name}#${fl.name}'
				if fl.typ in xap_gc_scalar_base || fl.typ == xap_gc_geo_point {
					continue
				}
				if fl.typ in own_nouns {
					continue // a sibling noun — the §4.4 declared-relationship shape
				}
				t := type_names[fl.typ] or {
					confs << XapGConflict{
						code:   ':w11'
						at:     at
						detail: 'type "${fl.typ}" is not a grammar scalar, a sibling noun of "${f.name}", or a type declared in its [types] (§4.6)'
					}
					continue
				}
				// [unit F] is a GRAMMAR clause: the unit lives beside the
				// quantity, so F is a field of THIS noun.
				if t.unit != '' && t.unit !in nn.fields {
					confs << XapGConflict{
						code:   ':w11'
						at:     at
						detail: 'type "${t.name}" declares [unit ${t.unit}], and noun "${nn.name}" has no field "${t.unit}" to carry it (§4.6)'
					}
				}
			}
		}
	}
	// W14 — valid-time axis validity (§4.7, RULED: 1308-CG-6). Half-open
	// [valid-from, valid-to): an axis field is instant-typed, a noun declares
	// at most one field per axis value, and half a pair is not an interval.
	for f in feats {
		for nn in f.nouns {
			mut by_axis := map[string][]string{}
			for fl in nn.field_list {
				if fl.axis == '' {
					continue
				}
				by_axis[fl.axis] << fl.name
				if fl.typ != 'instant' {
					confs << XapGConflict{
						code:   ':w14'
						at:     '${f.name}/${nn.name}#${fl.name}'
						detail: '[field axis=${fl.axis}] is typed "${fl.typ}" — a valid-time axis field is instant-typed (§4.7)'
					}
				}
			}
			for ax in xap_gc_axes {
				names := by_axis[ax] or { []string{} }
				if names.len > 1 {
					confs << XapGConflict{
						code:   ':w14'
						at:     '${f.name}/${nn.name}'
						detail: 'noun "${nn.name}" declares ${names.len} fields on axis=${ax} (${names.join(', ')}) — at most one per axis value (§4.7)'
					}
				}
			}
			nfrom := (by_axis['valid-from'] or { []string{} }).len
			nto := (by_axis['valid-to'] or { []string{} }).len
			if (nfrom == 0) != (nto == 0) {
				missing := if nfrom == 0 { 'valid-from' } else { 'valid-to' }
				confs << XapGConflict{
					code:   ':w14'
					at:     '${f.name}/${nn.name}'
					detail: 'noun "${nn.name}" declares one half of the valid-time pair and no axis=${missing} field — half an interval is not an interval (§4.7)'
				}
			}
		}
	}
	// W15 — surface-declaration validity (§4.8, RULED: 1308-CG-7).
	for f in feats {
		for nn in f.nouns {
			for role, fld in {
				'identity': nn.identity
				'known-by': nn.label
			} {
				if fld != '' && fld !in nn.fields {
					confs << XapGConflict{
						code:   ':w15'
						at:     '${f.name}/${nn.name}#${fld}'
						detail: '${role}=${fld} names no field of noun "${nn.name}" (§4.8)'
					}
				}
			}
		}
		mut law_verbs := []string{}
		for v in f.verbs {
			if v.answers != 'law' {
				continue
			}
			law_verbs << v.name
			if v.effect != 'observe' {
				confs << XapGConflict{
					code:   ':w15'
					at:     '${f.name}/${v.name}'
					detail: 'answers=law on an effect="${v.effect}" verb — reading the law changes nothing, so it is an observe verb (§4.8)'
				}
			}
		}
		if law_verbs.len > 1 {
			confs << XapGConflict{
				code:   ':w15'
				at:     f.name
				detail: 'feature "${f.name}" carries answers=law on ${law_verbs.len} verbs (${law_verbs.join(', ')}) — at most one per feature (§4.8)'
			}
		}
	}
	// W9 — cardinality-group validity (§4.10, RULED: 1308-CG-1). `cardinality`
	// has been a member of the rule-kind enum since the enum was written and
	// nothing read it (#1301): the rule composed green, enforced nothing, and
	// told a reader a constraint existed that did not.
	for f in feats {
		mut group_owner := map[string]string{} // field → the rule that claims it
		for r in f.rules {
			if r.kind != 'cardinality' {
				continue
			}
			at := '${f.name}/${r.name}'
			if r.of.len == 0 || !r.has_bounds || r.nouns.len != 1 {
				confs << XapGConflict{
					code:   ':w9'
					at:     at
					detail: 'a kind=cardinality rule declares nouns= (exactly one noun), of= (the group) and min=/max= — without them the rule enforces nothing (§4.10)'
				}
				continue
			}
			nname := if r.nouns[0].contains('/') { r.nouns[0].all_after('/') } else { r.nouns[0] }
			mut target := ?XapGNoun(none)
			for nn in f.nouns {
				if nn.name == nname {
					target = nn
					break
				}
			}
			nn := target or {
				continue // the nouns= existence check is W5's, already reported
			}
			mut sibling := map[string]bool{}
			for s in f.nouns {
				sibling[s.name] = true
			}
			for fld in r.of {
				ftype := nn.fields[fld] or {
					confs << XapGConflict{
						code:   ':w9'
						at:     '${at}#${fld}'
						detail: 'of= names "${fld}", which is not a field of noun "${nn.name}" (§4.10)'
					}
					continue
				}
				if ftype !in sibling {
					confs << XapGConflict{
						code:   ':w9'
						at:     '${at}#${fld}'
						detail: 'of= names "${fld}", typed "${ftype}" — a cardinality alternative is a field typed as a SIBLING NOUN, which is what makes "how many are filled" a question (§4.10)'
					}
					continue
				}
				key := '${nn.name}#${fld}'
				if prior := group_owner[key] {
					confs << XapGConflict{
						code:   ':w9'
						at:     '${at}#${fld}'
						detail: 'field "${fld}" is already in the cardinality group of rule "${prior}" — a field belongs to at most one group (§4.10)'
					}
					continue
				}
				group_owner[key] = r.name
			}
			if r.cmin > r.cmax {
				confs << XapGConflict{
					code:   ':w9'
					at:     at
					detail: 'min=${r.cmin} max=${r.cmax} — min may not exceed max (§4.10)'
				}
			}
		}
	}
	// W10 — check purity and its noun edge (§4.9a, RULED: 1308-CG-2). The
	// predicate is what makes a component-path runtime hold a law at all; a
	// predicate that can reach an effect is not a law, and a checked law that
	// names no noun has no place to run.
	for f in feats {
		for r in f.rules {
			if !r.has_check {
				continue
			}
			at := '${f.name}/${r.name}'
			if r.nouns.len == 0 {
				confs << XapGConflict{
					code:   ':w10'
					at:     at
					detail: 'a rule carrying a [check] declares nouns= — a checked law that names no noun has no place to run (§4.9a)'
				}
			}
			check_expression_purity(r.check) or {
				confs << XapGConflict{
					code:   ':w10'
					at:     at
					detail: '[check] predicate is not pure: ${err.msg()} (§4.9a — the purity theorem is what makes the runtime evaluation safe without the eval capability)'
				}
			}
			check_expression_modules(r.check, xap_gc_expr_prefixes()) or {
				confs << XapGConflict{
					code:   ':w10'
					at:     at
					detail: '[check] ${err.msg()} (§4.9a)'
				}
			}
		}
	}
	// W12 — transition validity (§4.11, RULED: 1308-CG-4), the derived
	// ordering it contributes, and the terminal states it reports.
	for f in feats {
		mut own_nouns := map[string]XapGNoun{}
		for nn in f.nouns {
			own_nouns[nn.name] = nn
		}
		mut enums := map[string][]string{} // type name → members, in declared order
		for t in f.types {
			enums[t.name] = xap_gc_enum_members(t.el)
		}
		for v in f.verbs {
			for tr in v.transitions {
				at := '${f.name}/${v.name}#${tr.field}'
				// the field must be one of a noun the verb WRITES
				mut fld_type := ''
				mut wrote := false
				for w in v.writes {
					wn := if w.contains('/') { w.all_after('/') } else { w }
					nn := own_nouns[wn] or { continue }
					wrote = true
					if t := nn.fields[tr.field] {
						fld_type = t
						break
					}
				}
				if fld_type == '' {
					detail := if wrote {
						'[transition field=${tr.field}] names no field of any noun verb "${v.name}" writes (§4.11)'
					} else {
						'[transition] on verb "${v.name}", which declares no [writes] noun of this feature to transition (§4.11)'
					}
					confs << XapGConflict{ code: ':w12', at: at, detail: detail }
					continue
				}
				members := enums[fld_type] or { []string{} }
				if members.len == 0 {
					confs << XapGConflict{
						code:   ':w12'
						at:     at
						detail: 'field "${tr.field}" is typed "${fld_type}", which declares no [enum …] — a transition moves between the members of an enum (§4.11)'
					}
					continue
				}
				for s in tr.froms {
					if xap_state_key(s) !in members {
						confs << XapGConflict{
							code:   ':w12'
							at:     at
							detail: 'from="${s}" is not a member of "${fld_type}" (${members.join(' ')}) (§4.11)'
						}
					}
				}
				if xap_state_key(tr.to) !in members {
					confs << XapGConflict{
						code:   ':w12'
						at:     at
						detail: 'to="${tr.to}" is not a member of "${fld_type}" (${members.join(' ')}) (§4.11)'
					}
				}
			}
		}
	}
	// W13 — the derived noun's own fold (§4.12, RULED: 1308-CG-5). A derived
	// noun without one still needs a bound [deriver] and still refuses run
	// assembly with CXER4875; one WITH a fold is its own producer, so the
	// three things that makes true have to be checked here: it reads only
	// what it says it is derived from, it is pure, and it yields itself.
	for f in feats {
		for nn in f.nouns {
			if !nn.has_fold {
				continue
			}
			at := '${f.name}/${nn.name}'
			if !nn.derived {
				confs << XapGConflict{
					code:   ':w13'
					at:     at
					detail: '[fold] on a noun that is not derived=true — a sourced noun is filled by its source, and a fold would be a second producer (§4.12)'
				}
				continue
			}
			check_expression_purity(nn.fold) or {
				confs << XapGConflict{
					code:   ':w13'
					at:     at
					detail: '[fold] comprehension is not pure: ${err.msg()} (§4.12 — a fold is recomputed on read, so an effect inside it would run on every read)'
				}
			}
			check_expression_modules(nn.fold, xap_gc_expr_prefixes()) or {
				confs << XapGConflict{
					code:   ':w13'
					at:     at
					detail: '[fold] ${err.msg()} (§4.12)'
				}
			}
			shape := planar_comprehension_shape_src(nn.fold) or {
				confs << XapGConflict{
					code:   ':w13'
					at:     at
					detail: '[fold] does not parse as a planar comprehension: ${err.msg()} (§4.12)'
				}
				continue
			}
			if shape.yields.len == 0 {
				confs << XapGConflict{
					code:   ':w13'
					at:     at
					detail: '[fold] holds no [?for … [yield …]] comprehension — a derived noun\'s producer is the one comprehension the algebra has (§4.12)'
				}
				continue
			}
			for s in shape.sources {
				if s !in nn.from_refs {
					confs << XapGConflict{
						code:   ':w13'
						at:     at
						detail: '[fold] scans "${s}", which is not in this noun\'s [from …] set (${nn.from_refs.join(' ')}) — provenance is the read-authority envelope (§4.12, §4.2)'
					}
				}
			}
			for y in shape.yields {
				if y.name != nn.name {
					confs << XapGConflict{
						code:   ':w13'
						at:     at
						detail: '[fold] yields [${y.name} …]; a derived noun\'s fold yields ITSELF — [${nn.name} …] (§4.12)'
					}
					continue
				}
				for fl in y.fields {
					if fl !in nn.fields {
						confs << XapGConflict{
							code:   ':w13'
							at:     '${at}#${fl}'
							detail: '[fold] yields a field "${fl}" that noun "${nn.name}" does not declare (§4.12)'
						}
					}
				}
			}
		}
	}
	// W4 rider (§4.11) — the DERIVED ordering. Two statements of one fact may
	// not disagree: a hand-written kind=ordering rule that reverses an edge
	// the transitions derive is a conflict, reported as W4 like every other
	// ordering contradiction.
	for f in feats {
		derived := xap_gc_derived_order(f)
		for r in f.rules {
			if r.kind != 'ordering' || r.verb == '' || r.after == '' {
				continue
			}
			// the rule says r.verb runs AFTER r.after; a derived edge saying
			// the reverse is the contradiction
			if pair := derived['${r.verb}\x00${r.after}'] {
				confs << XapGConflict{
					code:   ':w4'
					at:     '${f.name}/${r.name}'
					detail: 'ordering rule puts "${r.verb}" after "${r.after}", and their [transition] declarations derive the reverse (${pair}) — two statements of one fact may not disagree (§4.11)'
				}
			}
		}
	}
	// W16 (§4.14 item 3; RULED: STREAM-1, cx-private#1199) — citations agree.
	// Always on: the citation is data, so two registrations naming different
	// vocabularies for one key demonstrably mean different rulers, with no
	// vocabulary in hand.
	confs << xap_gc_cite_conflicts(feats)
	// #1497 (RULED: SD-1) — a malformed kind=schema-as-data declaration is a
	// W1-class feature-validity conflict (xap_schema_as_data.md §4).
	confs << xap_sad_conflicts(feats)
	return confs
}

// xap_gc_expr_prefixes is the canonical prefix of every module the
// grammar-expression environment installs (RULED: GE-1/GE-2) — the compose
// gate refuses a call outside this set, and the runtime environment carries
// exactly it, so the two cannot disagree about what a law may reach.
fn xap_gc_expr_prefixes() []string {
	mut out := []string{cap: code.grammar_expression_modules.len}
	for m in code.grammar_expression_modules {
		out << m.all_after_last('/')
	}
	return out
}

// xap_state_key normalizes a state name for COMPARISON. An atom's value is
// its name without the sigil (`:open` reads back as `open`), while a
// `from=':open'` attribute is a string that carries it — the same state, two
// spellings, because one is a value and the other is text ABOUT a value.
// Comparison uses this; messages keep the authored spelling.
@[inline]
fn xap_state_key(s string) string {
	return s.trim_string_left(':')
}

// xap_state_keys is xap_state_key over a declared `from=` set.
fn xap_state_keys(ss []string) []string {
	mut out := []string{cap: ss.len}
	for s in ss {
		out << xap_state_key(s)
	}
	return out
}

// xap_gc_enum_members reads a named type's `[enum …]` members in DECLARED
// order (§4.11 — the first member is the initial value a new record admits).
fn xap_gc_enum_members(t cx.Element) []string {
	for c in t.items {
		if !c.is_element() || c.element().name != 'enum' {
			continue
		}
		mut out := []string{}
		for m in c.element().items {
			s := xap_arg_name(m).trim_space()
			if s != '' {
				out << s
			}
		}
		return out
	}
	return []string{}
}

// xap_gc_derived_order derives the after-edges the verbs' [transition]
// declarations imply: the `to` of one verb appearing in the `from` of another
// puts the second AFTER the first. Keyed '<earlier>\x00<later>' → the reason,
// so a hand-written rule claiming the opposite direction is found by lookup.
fn xap_gc_derived_order(f XapGFeature) map[string]string {
	mut out := map[string]string{}
	for a in f.verbs {
		for ta in a.transitions {
			for b in f.verbs {
				if b.name == a.name {
					continue
				}
				for tb in b.transitions {
						mut bfroms := []string{}
					for bf in tb.froms {
						bfroms << xap_state_key(bf)
					}
					if tb.field != ta.field || xap_state_key(ta.to) !in bfroms {
						continue
					}
					out['${f.name}/${a.name}\x00${f.name}/${b.name}'] = '${a.name} → ${ta.to} → ${b.name}'
				}
			}
		}
	}
	return out
}

// xap_gc_terminal_notes names every enum state a feature's transitions can
// reach and never leave (§4.11 item 3). A REPORT, never a refusal: a terminal
// state is usually the point of the machine.
fn xap_gc_terminal_notes(f XapGFeature) []XapGConflict {
	mut notes := []XapGConflict{}
	mut own_nouns := map[string]XapGNoun{}
	for nn in f.nouns {
		own_nouns[nn.name] = nn
	}
	mut enums := map[string][]string{}
	for t in f.types {
		enums[t.name] = xap_gc_enum_members(t.el)
	}
	// (noun#field) → the states with an outgoing transition, and the enum
	mut outgoing := map[string]map[string]bool{}
	mut domain := map[string][]string{}
	mut where := map[string]string{}
	for v in f.verbs {
		for tr in v.transitions {
			for w in v.writes {
				wn := if w.contains('/') { w.all_after('/') } else { w }
				nn := own_nouns[wn] or { continue }
				ftype := nn.fields[tr.field] or { continue }
				members := enums[ftype] or { continue }
				if members.len == 0 {
					continue
				}
				key := '${nn.name}#${tr.field}'
				domain[key] = members
				where[key] = key
				mut seen := (outgoing[key] or { map[string]bool{} }).clone()
				for s in tr.froms {
					seen[xap_state_key(s)] = true
				}
				outgoing[key] = seen.move()
			}
		}
	}
	mut keys := domain.keys()
	keys.sort()
	for k in keys {
		seen := (outgoing[k] or { map[string]bool{} }).clone()
		mut terminal := []string{}
		for m in domain[k] {
			if m !in seen {
				terminal << m
			}
		}
		if terminal.len > 0 {
			notes << XapGConflict{
				code:   ':terminal-state'
				at:     '${f.name}/${k}'
				detail: 'no transition leaves ${terminal.join(', ')} — terminal (§4.11)'
			}
		}
	}
	return notes
}

// xap_gc_noun_identity answers a noun's identity field: the declared
// `identity=` when there is one, else the DEFAULT (§4.8) — the field a key
// registration names when EXACTLY ONE of the feature's keys registers onto
// this noun. Two or more is ambiguous (a report note, never a conflict);
// none simply means the noun declares no identity, which is where every noun
// stood before §4.8 and is not news.
fn xap_gc_noun_identity(f XapGFeature, nn XapGNoun) (string, int) {
	mut cands := []string{}
	for k in f.keys {
		if k.via != '' && k.via in nn.fields && k.via !in cands {
			cands << k.via
		}
	}
	if nn.identity != '' {
		return nn.identity, cands.len
	}
	if cands.len == 1 {
		return cands[0], 1
	}
	return '', cands.len
}

// xap_gc_notes collects the compose report's NOTES (§8.1): observations about
// a grammar that composed. A note never moves `ok=` and `compose` never
// carries one — the enforcing face raises on conflicts alone.
fn xap_gc_notes(feats []XapGFeature) []XapGConflict {
	mut notes := []XapGConflict{}
	mut fs := feats.clone()
	fs.sort(a.name < b.name)
	for f in fs {
		for nn in f.nouns {
			ident, cands := xap_gc_noun_identity(f, nn)
			if ident == '' && cands > 1 {
				notes << XapGConflict{
					code:   ':identity-ambiguous'
					at:     '${f.name}/${nn.name}'
					detail: '${cands} key registrations name a field of noun "${nn.name}", so identity= cannot default — declare it (§4.8)'
				}
			}
		}
		// §4.11 (#1304) — the terminal states the transitions reach and never
		// leave. A report, never a refusal.
		notes << xap_gc_terminal_notes(f)
	}
	return notes
}

// xap_gc_w8_role checks one [views] role (sort / facet / group / hidden) for a
// noun: field existence, once-per-role, and — for facet and group — scalar-ness
// (a field typed as a sibling noun is a sub-noun, which has no values to count
// and none to partition by).
fn xap_gc_w8_role(mut confs []XapGConflict, feature string, nn XapGNoun, role string, fields []string, own_nouns map[string]bool, mut seen map[string]bool) {
	for fld in fields {
		at := '${feature}/${nn.name}#${fld}'
		if fld !in nn.fields {
			confs << XapGConflict{
				code:   ':w8'
				at:     at
				detail: '[${role} field=${fld}] names no field of noun "${nn.name}" (§4.5)'
			}
			continue
		}
		key := '${role}:${fld}'
		if key in seen {
			confs << XapGConflict{
				code:   ':w8'
				at:     at
				detail: 'field "${fld}" is declared twice as [${role}] (§4.5)'
			}
			continue
		}
		seen[key] = true
		if role == 'facet' || role == 'group' {
			ftype := nn.fields[fld] or { '' }
			if ftype in own_nouns {
				verbed := if role == 'facet' { 'count' } else { 'partition by' }
				confs << XapGConflict{
					code:   ':w8'
					at:     at
					detail: '[${role} field=${fld}] — "${fld}" is typed as the sibling noun "${ftype}"; a ${role} is over a scalar\'s values, and a sub-noun has none to ${verbed} (§4.5)'
				}
			}
		}
	}
}

fn xap_gc_conflict_node(c XapGConflict) cx.Node {
	return mk_elem('conflict', [mk_attr('code', c.code), mk_attr('at', c.at),
		mk_attr('detail', c.detail)], [])
}

// xap_gc_grammar_doc builds the composed grammar `⊢ grammar.cxs` from a
// conflict-free feature set. Every collection is emitted in sorted order —
// composition is a pure function of the feature SET, so the document (and its
// Tier-1 hash) is identical for every enable order (§3.1 determinism).
fn xap_gc_grammar_doc(feats []XapGFeature) cx.Node {
	mut fs := feats.clone()
	fs.sort(a.name < b.name)
	mut vmap := map[string]XapGVerb{}
	for f in fs {
		for v in f.verbs {
			vmap['${f.name}/${v.name}'] = v
		}
	}
	// [features] — the input set (provenance root)
	mut feat_items := []cx.Node{}
	for f in fs {
		mut attrs := [mk_attr('name', f.name)]
		if f.version != '' {
			attrs << mk_attr('version', f.version)
		}
		if f.hash != '' {
			attrs << mk_attr('hash', f.hash)
		}
		// #1497 — the grammar FIXES the kind (xap_schema_as_data.md §3.1); the
		// two older kinds stay unwritten, so no existing grammar moves.
		if f.kind == xap_sad_kind {
			attrs << mk_attr('kind', f.kind)
		}
		feat_items << mk_elem('feature', attrs, [])
	}
	// the noun index is built BEFORE the verbs: a verb's [writes] set rides the
	// grammar qualified (§4.9), and resolving a bare target mirrors the W7
	// convention — own feature first, then a unique bare match across the set.
	mut nmap := map[string]XapGNoun{}
	mut nfeat := map[string]XapGFeature{}
	mut bare_nouns := map[string][]string{}
	for f in fs {
		for nn in f.nouns {
			qn := '${f.name}/${nn.name}'
			nmap[qn] = nn
			nfeat[qn] = f
			bare_nouns[nn.name] << qn
		}
	}
	// [verbs] — qualified, with provenance + effective signature
	mut vkeys := vmap.keys()
	vkeys.sort()
	mut verb_items := []cx.Node{}
	mut bare := map[string][]string{} // bare term → qualified candidates
	for qk in vkeys {
		v := vmap[qk] or { continue }
		mut attrs := [mk_attr('name', qk), mk_attr('feature', v.feature),
			mk_attr('effect', v.effect), mk_attr('scope', xap_gc_verb_scope(v, vmap, 0)),
			mk_attr('consequence', xap_gc_verb_consequence(v, vmap, 0))]
		mut items := []cx.Node{}
		if v.constituents.len > 0 {
			attrs << xap_attr_bool('derived', true)
			mut cs := v.constituents.clone()
			cs.sort()
			items << mk_elem('constituents', [], [xap_str(xap_gc_join_names(cs))])
		}
		// §4.3a (RULED: AD-1) — a withdrawn verb is PRESENT and marked, never
		// dropped: provenance stays recomputable and the grammar hash still
		// witnesses the whole contract. It is omitted from [bare-terms],
		// whose stated job is "what can be said here".
		if v.not_offered {
			attrs << xap_attr_bool('offered', false)
			attrs << mk_attr('why', v.not_offered_why)
		}
		// §4.8 (#1307) — the feature's law readout, readable from the grammar.
		if v.answers != '' {
			attrs << mk_attr('answers', v.answers)
		}
		// §4.9 (#1303) — the verb's [writes] set rides the grammar QUALIFIED:
		// the enforcement point needs to know which noun an intent's fields
		// belong to, and the attached grammar is the only artifact it has.
		// (§6.1's parameter-list fallback — "the written noun's fields" —
		// reads the same entry.)
		if v.writes.len > 0 {
			mut ws := []string{}
			for t in v.writes {
				mut q := ''
				if t.contains('/') {
					q = t
				} else if '${v.feature}/${t}' in nmap {
					q = '${v.feature}/${t}'
				} else if t in bare_nouns && bare_nouns[t].len == 1 {
					q = bare_nouns[t][0]
				}
				if q != '' && q !in ws {
					ws << q
				}
			}
			if ws.len > 0 {
				ws.sort()
				items << mk_elem('writes', [], [xap_str(xap_gc_join_names(ws))])
			}
		}
		// §6.1 N-COMPOSE-7 — the PARAMETER LIST rides the composed grammar.
		// It is what makes the clause's own claim true ("exposes exactly
		// (a, b) to a consumer, in that order"): the PEP's act admission and
		// the UX projection both read it here rather than inferring arity from
		// the written noun, which N-COMPOSE-7 exists to replace.
		//
		// EMISSION ORDER, never sorted — unlike [writes], the order IS the
		// declaration, and a consumer reporting arity reads positionally.
		// A verb with a bare `[intent [do :v]]` emits NO [params] child: that
		// is the documented fallback to the written noun's fields, and a
		// consumer must be able to tell it from a verb that takes none.
		if v.params.len > 0 {
			items << mk_elem('params', [], [xap_str(v.params.join(' '))])
		}
		// §4.11 (#1304) — the declared state changes ride the grammar as
		// authored: the enforcement point reads them there, and so does a
		// surface that wants to know which verb is offerable in which state.
		for tr in v.transitions {
			items << cx.mk_element(tr.el)
		}
		// RULED: 1352-g — `[summary]` / `[doc]` as authored, after the
		// structural clauses: a composed grammar is the only artifact the
		// agent-tool projection of a composition has, and a verb without its
		// summary there can only be refused (tools-015 pinned exactly that).
		for de0 in v.docs {
			items << cx.mk_element(de0)
		}
		verb_items << mk_elem('verb', attrs, items)
		if !v.not_offered {
			bare[v.name] << qk
		}
	}
	// [nouns]
	mut nkeys := nmap.keys()
	nkeys.sort()
	mut noun_items := []cx.Node{}
	for qk in nkeys {
		nn := nmap[qk] or { continue }
		mut attrs := [mk_attr('name', qk), mk_attr('feature', nn.feature)]
		mut nitems := []cx.Node{}
		if nn.derived {
			attrs << xap_attr_bool('derived', true)
			// §4.2 (#865) — the projection carries the [from …] source list
			// so run assembly can enforce the read-authority envelope from
			// the grammar alone (one reference per string item, as authored;
			// the list is a single feature's declaration, so document order
			// is already enable-order-independent).
			if nn.from_refs.len > 0 {
				mut fitems := []cx.Node{}
				for r in nn.from_refs {
					fitems << xap_str(r)
				}
				nitems << mk_elem('from', [], fitems)
			}
			// §4.12 (#1305, RULED: 1308-CG-5) — the noun's own producer rides
			// the grammar: run assembly reads it there to know the noun needs
			// no bound deriver, and the read evaluates it from there.
			if nn.has_fold {
				nitems << mk_elem('fold', [], [xap_str(nn.fold)])
			}
		}
		// §4.5 (#1285, RULED: VG-1; #1496, RULED: VG-3) — the [views] declaration
		// rides the grammar verbatim: what may be sorted / faceted / grouped /
		// hidden is readable from the composed grammar alone, [group] and its
		// dir= with the rest (the ux projections consume it there).
		if nn.views_present {
			nitems << cx.mk_element(nn.views_el)
		}
		// §4.8 (#1307, RULED: 1308-CG-7) — the noun's own FIELDS ride the
		// grammar, verbatim and in declaration order, together with the
		// owning feature's [types] (§4.6): the entry is self-contained, so a
		// served grammar is sufficient for a surface without re-reading the
		// feature documents it is the projection of. Before this the composed
		// grammar named the nouns and carried nothing of what they hold.
		mut head := []cx.Node{}
		for fl in nn.field_list {
			head << cx.mk_element(fl.el)
		}
		if nfe := nfeat[qk] {
			if nfe.types_present {
				head << cx.mk_element(nfe.types_el)
			}
			ident, _ := xap_gc_noun_identity(nfe, nn)
			if ident != '' {
				attrs << mk_attr('identity', ident)
			}
		}
		if nn.label != '' {
			attrs << mk_attr('known-by', nn.label)
		}
		if nn.tenant_fields {
			attrs << xap_attr_bool('tenant-fields', true)
		}
		head << nitems
		noun_items << mk_elem('noun', attrs, head)
	}
	// [rules] — scoped to their owning feature
	mut rule_items := []cx.Node{}
	mut rkeys := []string{}
	mut rmap := map[string]XapGRule{}
	for f in fs {
		for r in f.rules {
			qk := '${f.name}/${r.name}'
			rkeys << qk
			rmap[qk] = r
		}
	}
	rkeys.sort()
	for qk in rkeys {
		r := rmap[qk]
		mut rattrs := [mk_attr('name', qk), mk_attr('feature', r.feature),
			mk_attr('kind', r.kind)]
		mut ritems := []cx.Node{}
		// §4.9a/§4.10 (#1302, #1301) — a rule the runtime EVALUATES rides the
		// grammar with everything the enforcement point needs: the nouns it
		// runs over (QUALIFIED, so the point can find the slice), its scope,
		// its predicate, its statement (the refusal carries it), and — for a
		// cardinality rule — its group and bounds. A prose-only rule carries
		// none of these and enforces nothing, exactly as before.
		if r.nouns.len > 0 {
			mut qn := []string{}
			for n0 in r.nouns {
				q := if n0.contains('/') { n0 } else { '${r.feature}/${n0}' }
				if q !in qn {
					qn << q
				}
			}
			qn.sort()
			rattrs << mk_attr('nouns', qn.join(' '))
		}
		if r.has_check {
			rattrs << mk_attr('scope', r.scope)
			ritems << mk_elem('check', [], [xap_str(r.check)])
			if r.bound != '' {
				rattrs << mk_attr('bound', r.bound)
				rattrs << mk_attr('ceiling', r.ceiling)
			}
		}
		if r.kind == 'cardinality' && r.has_bounds {
			rattrs << mk_attr('of', r.of.join(' '))
			rattrs << cx.Attribute{
				name:  'min'
				value: cx.sv_of(i64(r.cmin))
			}
			rattrs << cx.Attribute{
				name:  'max'
				value: cx.sv_of(i64(r.cmax))
			}
		}
		if (r.has_check || r.kind == 'cardinality') && r.statement != '' {
			ritems << mk_elem('statement', [], [xap_str(r.statement)])
		}
		rule_items << mk_elem('rule', rattrs, ritems)
	}
	// [frames] / [keys] — every registration listed (the join seams)
	mut frame_regs := map[string][]XapGReg{}
	for f in fs {
		for fr in f.frames {
			frame_regs[fr.family] << xap_gc_frame_regs(f, fr)
		}
	}
	mut frame_items := []cx.Node{}
	for fam in xap_gc_frame_families {
		mut regs := frame_regs[fam].clone()
		if regs.len == 0 {
			continue
		}
		regs.sort(a.sort_key() < b.sort_key())
		mut reg_items := []cx.Node{}
		for r in regs {
			reg_items << mk_elem('registration', [mk_attr('feature', r.feature),
				mk_attr('noun', r.noun), mk_attr('via', r.via)], [])
		}
		frame_items << mk_elem('frame', [mk_attr('family', fam)], reg_items)
	}
	mut key_regs := map[string][]XapGReg{}
	for f in fs {
		for k in f.keys {
			key_regs[k.name] << xap_gc_key_regs(f, k)
		}
	}
	mut key_names := key_regs.keys()
	key_names.sort()
	mut key_items := []cx.Node{}
	for kn in key_names {
		mut regs := key_regs[kn].clone()
		if regs.len == 0 {
			continue
		}
		regs.sort(a.sort_key() < b.sort_key())
		mut reg_items := []cx.Node{}
		for r in regs {
			mut rattrs := [mk_attr('feature', r.feature), mk_attr('noun', r.noun),
				mk_attr('via', r.via)]
			if r.from != '' {
				rattrs << mk_attr('from', r.from) // §4.14 — the citation, verbatim
			}
			reg_items << mk_elem('registration', rattrs, [])
		}
		key_items << mk_elem('key', [mk_attr('name', kn), mk_attr('type', regs[0].typ)],
			reg_items)
	}
	// [bare-terms] — the precomputed ρ index (W6 total by construction)
	mut tkeys := bare.keys()
	tkeys.sort()
	mut term_items := []cx.Node{}
	for tk in tkeys {
		mut cands := bare[tk].clone()
		cands.sort()
		term_items << mk_elem('term', [mk_attr('name', tk), mk_attr('candidates', cands.join(' '))],
			[])
	}
	mut gitems := [
		mk_elem('features', [], feat_items),
		mk_elem('verbs', [], verb_items),
		mk_elem('nouns', [], noun_items),
		mk_elem('rules', [], rule_items),
		mk_elem('frames', [], frame_items),
		mk_elem('keys', [], key_items),
		mk_elem('bare-terms', [], term_items),
	]
	if gov := xap_gc_governance_attachment(feats) {
		gitems << gov
	}
	return mk_elem('grammar', [], gitems)
}

// xap_gc_vacuous reports whether a composition has no features at all — the
// §3.1 identity row's refusal (#844).
//
// A gate over the empty set has verified the empty set, and answering that
// with a pass is the one failure mode that makes a gate worse than no gate:
// the green is load-bearing in the reader's mind and carries no information.
// A XAP whose feature files were renamed, moved, or not yet written used to
// compose green here.
//
// This is a refusal of the CALL, not of a feature. `compose(A, ∅)` — where ∅
// is a [feature] declaring no verbs and no nouns — is the legitimate identity
// operand and still succeeds; what is refused is composing no operands at all,
// which was only ever a way to spell ∅ by accident.
//
// BOTH faces decide vacuity through this one predicate. The §8.1 agreement law
// ("compose raises iff compose-report has ok=false") then holds by
// construction rather than by two edits that must be kept in step.
@[inline]
fn xap_gc_vacuous(feats []XapGFeature) bool {
	return feats.len == 0
}

// xap_gc_empty_conflict is the reason carried by a vacuous compose-report. The
// `code=` vocabulary is :w1…:w7 plus :empty; this is a vacuity refusal, not a
// W-gate violation, and it says so.
fn xap_gc_empty_conflict() cx.Node {
	return mk_elem('conflict', [mk_attr('code', ':empty'), mk_attr('at', '(no features)'),
		mk_attr('detail', 'composition has no features — a gate over the empty set verifies nothing (§3.1 identity)')],
		[])
}

// [$xap:compose FEATURE …] — the enforcing face of the gate (§8.1): the
// composed [grammar …], or CXER4874 for a composition of no features at all,
// or CXER4870 carrying EVERY [conflict …], or CXER4873 for a non-[feature]
// argument.
fn xap_compose_builtin(args []cx.Node) ?cx.Node {
	loaded, opts := xap_gc_load_sel(args) or {
		return xap_gc_err(xap_err_feature_invalid, 'E_XAP_FEATURE_INVALID: ${err.msg()}',
			[], [])
	}
	if xap_gc_vacuous(loaded) {
		return xap_gc_err(xap_err_compose_empty, 'E_XAP_COMPOSE_EMPTY: composition has no features — a gate over the empty set verifies nothing (§3.1 identity)',
			[], [])
	}
	// §4.3b (RULED: 1359-b) — WITH a selection, the three fulfilment checks run
	// before the W-gate: a composition whose rivals do not stand behind their
	// contracts is refused for that, not for whatever the merged grammar then
	// looks like. WITHOUT one — every existing caller — they run at all.
	mut feats := loaded.clone()
	sel := opts.selection
	if opts.has_selection {
		vios := xap_gc_fulfilment_checks(loaded, sel)
		if vios.len > 0 {
			return xap_gc_err(vios[0].code, 'E_XAP_FULFILMENT: the selection fails ${vios.len} fulfilment check(s) (§4.3b)',
				[], xap_gc_fulfilment_items(vios))
		}
		feats = xap_gc_without_fulfilments(loaded, sel)
		if xap_gc_vacuous(feats) {
			return xap_gc_err(xap_err_compose_empty, 'E_XAP_COMPOSE_EMPTY: composition has no features — a gate over the empty set verifies nothing (§3.1 identity)',
				[], [])
		}
	}
	mut confs := xap_gc_gate(feats)
	if opts.has_vocabs {
		vconfs, _ := xap_gc_vocab_checks(feats, opts)
		confs << vconfs
	}
	if confs.len > 0 {
		mut items := []cx.Node{}
		for c in confs {
			items << xap_gc_conflict_node(c)
		}
		return xap_gc_err(xap_err_compose_conflict, 'E_XAP_COMPOSE_CONFLICT: composition rejected with ${confs.len} conflict(s)',
			[], items)
	}
	return xap_gc_grammar_doc(feats)
}

// [$xap:compose-report FEATURE …] — the tooling face: never raises on
// conflicts; returns [compose-report ok=<bool> [conflict …]*]. Agreement law:
// compose raises iff this reports ok=false — both run xap_gc_vacuous first and
// xap_gc_gate second, so the two faces cannot drift. A non-[feature] argument
// still raises CXER4873 — that is an input error, not a composition conflict.
fn xap_compose_report_builtin(args []cx.Node) ?cx.Node {
	loaded, opts := xap_gc_load_sel(args) or {
		return xap_gc_err(xap_err_feature_invalid, 'E_XAP_FEATURE_INVALID: ${err.msg()}',
			[], [])
	}
	if xap_gc_vacuous(loaded) {
		return mk_elem('compose-report', [xap_attr_bool('ok', false)], [
			xap_gc_empty_conflict(),
		])
	}
	// The agreement law of §8.1 ("compose raises iff compose-report has
	// ok=false") holds for the fulfilment checks the same way it holds for the
	// W-gate: ONE predicate, read by both faces. The tooling face carries the
	// violations as the same `[fulfilment …]` entries and never raises.
	mut feats := loaded.clone()
	mut fvios := []XapGFulfilment{}
	sel := opts.selection
	if opts.has_selection {
		fvios = xap_gc_fulfilment_checks(loaded, sel)
		if fvios.len > 0 {
			return mk_elem('compose-report', [xap_attr_bool('ok', false)], xap_gc_fulfilment_items(fvios))
		}
		feats = xap_gc_without_fulfilments(loaded, sel)
		if xap_gc_vacuous(feats) {
			return mk_elem('compose-report', [xap_attr_bool('ok', false)], [
				xap_gc_empty_conflict(),
			])
		}
	}
	mut confs := xap_gc_gate(feats)
	mut vnotes := []XapGConflict{}
	if opts.has_vocabs {
		vconfs, vn := xap_gc_vocab_checks(feats, opts)
		confs << vconfs
		vnotes = vn.clone()
	}
	mut items := []cx.Node{}
	for c in confs {
		items << xap_gc_conflict_node(c)
	}
	// §8.1 (#1307) — NOTES: observations about a grammar that composed. A note
	// never moves `ok=`, and `compose` (the enforcing face) never carries one.
	for n in xap_gc_notes(feats) {
		items << mk_elem('note', [mk_attr('code', n.code), mk_attr('at', n.at),
			mk_attr('detail', n.detail)], [])
	}
	// §4.14 item 6 (RULED: STREAM-1, cx-private#1199) — under policy :warn an
	// undeclared key is a note; it carries `key=` like :solitary-key.
	for n in vnotes {
		items << mk_elem('note', [mk_attr('code', n.code), mk_attr('at', n.at),
			mk_attr('key', n.key), mk_attr('detail', n.detail)], [])
	}
	// #1190 (RULED: 1190-a, carrier RULED: 1190-b) — solitary keys are
	// REPORTED, never gated, and they ride the NOTES channel like every other
	// observation about a grammar that composed.
	items << xap_gc_solitary_key_notes(feats)
	return mk_elem('compose-report', [xap_attr_bool('ok', confs.len == 0)], items)
}

// xap_gc_solitary_key_notes names every key carrying exactly ONE registration.
//
// Keys are the shared rulers owned by no feature, and W2 checks one property
// of them: that every registration onto a name agrees in value TYPE. Nothing
// checks that the NAME was the one the author meant, so a key name mistyped
// by one character is indistinguishable from a new ruler — `order-id` and
// `order_id` compose green as two rulers, the intended join does not exist,
// and the first evidence is an empty readout at runtime. That is the class
// the W1-W6 gate exists to eliminate ("never gets in half-way").
//
// A key with exactly one registrant is either that typo or a private field
// wearing a global name. Neither is something a composition should carry
// silently, and both are decidable from evidence the composer ALREADY holds
// — which is why this ships now while the declarable key vocabulary (#1190
// items 1-3) is deferred to its own design issue. Counting registrants
// catches the TYPO class; it says nothing about two features meaning
// different things by one correctly-spelled name, and only a vocabulary can.
//
// REPORT, NOT GATE (ruling constraint 1): `ok` is untouched. There is no
// declared vocabulary to judge a solitary key against yet, and a private
// ruler is a legitimate if unwise choice. The notice names the key AND its
// single registrant (constraint 2) so a reader can tell the two apart
// without re-deriving the composition.
//
// It is a `[note code=':solitary-key']` and NOT an element of its own
// (RULED: 1190-b). §8.1 gives a report exactly two answers: a `[conflict]`
// moves `ok=`, a `[note]` does not. A solitary key gives the second answer,
// so it IS a note; a parallel element would make "does this move ok=?"
// un-answerable from the element name. `at=` locates the single registration
// with the same `<feature>/<noun>#<field>` shape `:terminal-state` uses, and
// the code-scoped `key=` names the ruler being reported on — a note's shape
// has always been determined by its code.
fn xap_gc_solitary_key_notes(feats []XapGFeature) []cx.Node {
	mut key_regs := map[string][]XapGReg{}
	for f in feats {
		for k in f.keys {
			key_regs[k.name] << xap_gc_key_regs(f, k)
		}
	}
	mut names := key_regs.keys()
	names.sort()
	mut out := []cx.Node{}
	for kn in names {
		regs := key_regs[kn]
		if regs.len != 1 {
			continue
		}
		r := regs[0]
		out << mk_elem('note', [mk_attr('code', ':solitary-key'),
			mk_attr('at', '${r.noun}#${r.via}'), mk_attr('key', kn),
			mk_attr('detail', 'one registration — a key name meant to JOIN needs at least two, so this is either a misspelling of another key or a private field wearing a global name')],
			[])
	}
	return out
}

// ── §4.9 the one pre-commit enforcement point (RULED: 1308-CG-3) ────────────
//
// A law the grammar DECLARES is checked at ONE position in the runtime — the
// position a module's `apply` already occupies under [$xap:host]: after the
// PEP admits and before anything is appended. Before this, a rule the grammar
// carried was enforced by a hosted module or by nobody, and a
// [$xap:component] runtime held no law at all.
//
// What evaluates here today is §4.6's field types: the noun a verb [writes]
// declares its fields' types, and an intent field whose value does not satisfy
// its type refuses CXER4867 with NOTHING appended.

// xap_gc_field_schema_text generates the `.cxs` text for ONE qualified noun of
// the attached grammar: the closed grammar scalar set mapped to its schema
// base, `geo-point`'s element shape, and the feature's own [types] declarations
// VERBATIM apart from the `[unit …]` grammar clause (§4.6 — a grammar clause,
// never a validator clause, so core/schema.md's catalog is not extended by the
// back door). Returns '' when the noun has no field whose type is checkable.
fn xap_gc_field_schema_text(noun cx.Element) string {
	mut checkable := false
	for fe in xap_gc_children(noun, 'field') {
		t := el_attr_str(fe, 'type')
		if t in xap_gc_scalar_base || t == xap_gc_geo_point {
			checkable = true
			break
		}
	}
	mut named := []string{}
	if te := xap_gc_child(noun, 'types') {
		for ch in te.items {
			if !ch.is_element() || ch.element().name != 'type' {
				continue
			}
			che := *ch.element()
			decl := xap_gc_text_item(che).trim_space()
			if !decl.contains('::') {
				continue
			}
			tname := decl.all_before('::').trim_space()
			mut used := false
			for fe in xap_gc_children(noun, 'field') {
				if el_attr_str(fe, 'type') == tname {
					used = true
					break
				}
			}
			if !used {
				continue
			}
			base := decl.all_after('::').trim_space()
			eff := xap_gc_scalar_base[base] or { base }
			mut clauses := []cx.Node{}
			for c2 in che.items {
				if c2.is_element() && c2.element().name == 'unit' {
					continue // the GRAMMAR clause — W11's, not the validator's
				}
				if c2.is_element() {
					clauses << c2
				}
			}
			named << '[type ${tname}::${eff}${xap_gc_render_clauses(clauses)}]'
			checkable = true
		}
	}
	if !checkable {
		return ''
	}
	mut lines := ['[schema of=xap-field mode=open]']
	mut sk := xap_gc_scalar_base.keys()
	sk.sort()
	for k in sk {
		lines << '[type ${k}::${xap_gc_scalar_base[k]}]'
	}
	// geo-point is the [$geo:point] element shape, not a scalar alias.
	lines << '[geo-point [attr lat::decimal [req]] [attr lon::decimal [req]]]'
	lines << named
	return lines.join('\n') + '\n'
}

// xap_gc_render_clauses renders a named type's remaining schema clauses back
// to source text, so the generated schema carries the author's [enum]/[min]/
// [max]/[pattern]/[len] verbatim.
fn xap_gc_render_clauses(clauses []cx.Node) string {
	mut out := ''
	for c in clauses {
		out += ' ' + cx.cx_emit_node_str(c, true).trim_space()
	}
	return out
}

// xap_gc_doc_noun finds a qualified noun's entry in the attached grammar.
fn xap_gc_doc_noun(g cx.Element, qname string) ?cx.Element {
	ns := xap_gc_child(g, 'nouns') or { return none }
	for ne in xap_gc_children(ns, 'noun') {
		if el_attr_str(ne, 'name') == qname {
			return ne
		}
	}
	return none
}

// xap_gc_verb_writes reads a verb's qualified [writes] set off the grammar
// (§4.9 — the enforcement point's only way to know which noun an intent's
// fields belong to).
fn xap_gc_verb_writes(g cx.Element, qname string) []string {
	ve := xap_gc_doc_verb(g, qname) or { return []string{} }
	we := xap_gc_child(ve, 'writes') or { return []string{} }
	return xap_gc_split_names(xap_gc_text_item(we))
}

// xap_gc_verb_params reads a verb's DECLARED parameter list off the composed
// grammar (§6.1 N-COMPOSE-7). `none` distinguishes "declared no list" — the
// bare `[intent [do :v]]`, whose documented fallback is the written noun's
// fields — from "declared an empty list", which the clause cannot express.
// Consumers must keep those apart: the first means "ask the noun", the second
// would mean "takes nothing".
fn xap_gc_verb_params(g cx.Element, qname string) ?[]string {
	ve := xap_gc_doc_verb(g, qname) or { return none }
	pe := xap_gc_child(ve, 'params') or { return none }
	return xap_gc_split_names(xap_gc_text_item(pe))
}

// ── §3.1.2 the source binding's `fields` mapping (RULED: 1268-c1) ───────────

// xap_source_field_paths reads a §3.1.2 source binding's `fields` mapping —
// one entry per parameter the verb declares, each value a CXPath into the
// published event. An absent `fields` is an empty map, which is the
// pre-ruling passthrough shape and is legal only for a verb that declares no
// parameter list (xap_source_binding_refusal is what says so, at run).
fn xap_source_field_paths(binding cx.Node) map[string]string {
	mut out := map[string]string{}
	fv := map_get_node(binding, 'fields') or { return out }
	for k in xap_map_key_images(fv) {
		out[k] = xap_map_get_str(fv, k)
	}
	return out
}

// xap_source_binding_refusal is §3.1.2's at-RUN validation of one binding
// against the grammar's declared parameter list (RULED: 1268-c1, and 1268-d
// 2(a) for the channel: this rides the existing [$xap:run] refusal path and
// takes no error code of its own — a configuration refusal is read once by
// whoever deploys, never caught programmatically by a client).
//
// It refuses at run and never at first delivery, so a misconfigured stream
// cannot present as an intermittent ingest failure. Both directions are
// refused for that one reason: a declared parameter with no `fields` entry
// would build an act missing it, and a `fields` entry naming no declared
// parameter would build an act the §4.9 point refuses — EVERY entry, forever,
// which is exactly the intermittent-looking failure the ruling forbids.
fn xap_source_binding_refusal(rt XapRuntime, verb string, binding cx.Node) ?cx.Node {
	paths := xap_source_field_paths(binding)
	for pname, expr in paths {
		if expr == '' {
			return mk_err(xap_err_arg_invalid,
				'E_XAP: source binding verb "${verb}" maps parameter "${pname}" to an empty CXPath (xap.md §3.1.2)')
		}
		xap_source_path_program(expr) or {
			return mk_err(xap_err_arg_invalid,
				'E_XAP: source binding verb "${verb}" maps parameter "${pname}" to "${expr}", which is not a CXPath expression: ${err.msg()} (xap.md §3.1.2)')
		}
	}
	if !rt.has_grammar {
		return none // no attached grammar = no declared list, as at the funnel
	}
	qname, _ := xap_rt_resolve_term(rt.grammar, verb)
	if qname == '' {
		return none // ρ answers for an unresolvable verb at its own moment
	}
	declared := xap_gc_verb_params(rt.grammar, qname) or {
		return none // the bare `[intent [do :v]]` fallback needs no `fields`
	}
	for d in declared {
		if d !in paths {
			return mk_err(xap_err_arg_invalid,
				'E_XAP: source binding verb "${qname}" declares parameters (${declared.join(', ')}) and its fields: mapping does not cover "${d}" — every ingested act must be an ordinary act of the declared verb (xap.md §3.1.2, RULED: 1268-c1)')
		}
	}
	for pname, _ in paths {
		if pname !in declared {
			return mk_err(xap_err_arg_invalid,
				'E_XAP: source binding verb "${qname}" maps "${pname}", which the verb does not declare — its parameters are (${declared.join(', ')}), and an act carrying an undeclared field is refused at the pre-commit enforcement point (xap.md §3.1.2, RULED: 1268-c1)')
		}
	}
	return none
}

// xap_source_path_program parses one `fields` CXPath, mirroring cx:select's
// own splice so a path that validates here is a path that evaluates there.
fn xap_source_path_program(expr string) !cx.Program {
	joiner := if expr.starts_with('/') || expr.starts_with('@') || expr.starts_with('.') {
		''
	} else {
		'/'
	}
	return cx.parse_program('\$__cxsel__${joiner}${expr}')
}

// xap_source_act builds the act one ingested entry enters the cascade as
// (§3.1.2, RULED: 1268-c1). With a `fields` mapping the act is
// `[do :<verb> [<param> <selected content>] …]` — an ordinary act of the
// declared verb, subject to the §4.9 point like any other, with no exemption
// and no second admission regime. With no mapping it is the pre-ruling
// passthrough `[do :<verb> <published event>]`, which only a verb declaring
// no parameter list can reach (xap_source_binding_refusal).
//
// Field ORDER is the declaration order when the grammar declares a list, and
// sorted otherwise, so the committed act is the same document on every run.
// A path selecting NOTHING leaves the parameter absent: §4.9's parameter
// class refuses extras and admits absences (RULED: 1268-b), and the pump has
// no business inventing a value the event does not carry. A path selecting
// several nodes carries them all — whether that is admissible is §4.6's
// question at the enforcement point, not the pump's.
fn xap_source_act(verb string, declared []string, paths map[string]string, payload cx.Node, mut env MatchEnv) cx.Node {
	if paths.len == 0 {
		return cx.mk_element(cx.Element{
			name:  'do'
			items: [bus_atom(verb), payload]
		})
	}
	mut order := declared.clone()
	if order.len == 0 {
		order = paths.keys()
		order.sort()
	}
	mut items := [bus_atom(verb)]
	envl := cx.mk_element(cx.Element{ name: '__cxsrc__', items: [payload] })
	for pname in order {
		expr := paths[pname] or { continue }
		res := cx_mod_select([envl, cx.mk_string(expr)], mut env)
		if !res.is_element() || is_err_value(res) {
			continue
		}
		mut content := []cx.Node{}
		for sel in res.element().items {
			if sel.is_element() {
				// a child step selects the FIELD element — the mapped value
				// is its CONTENT, so `note: "event/text"` yields the text and
				// not a nested [text …] the declared type would refuse. Its
				// attributes are the source event's own metadata and are not
				// part of the value.
				content << sel.element().items
			} else {
				content << sel // an attribute axis yields the scalar itself
			}
		}
		if content.len == 0 {
			continue
		}
		items << cx.mk_element(cx.Element{ name: pname, items: content })
	}
	return cx.mk_element(cx.Element{
		name:  'do'
		items: items
	})
}

// xap_param_refusal is §4.9's FIRST evaluation for one act (RULED: 1268-b,
// 1268-c2, 1268-d): every field the act carries is named by the verb's
// declared parameter list (§6.1 N-COMPOSE-7). Returns the CXER4869 refusal
// value, or none.
//
// Three properties are the ruling's, not conveniences:
//   * it runs FIRST, ahead of types/transitions/cardinality/checks and ahead
//     of §4.11's runtime write-back — a field the grammar cannot account for
//     makes every later class meaningless, and a runtime-stamped field must
//     never be able to satisfy or violate a check on what the CALLER sent.
//   * an EXTRA field refuses, a MISSING one is admitted (1268-b): the grammar
//     cannot yet mark a parameter optional or server-supplied, so requiring
//     exactness would make an optional field inexpressible. Presence, not
//     value, is the discriminator for a performer-supplied hole — `[note]`
//     empty is present, no `[note]` is absent, and both pass here.
//   * a verb declaring NO list (the bare `[intent [do :v]]` fallback, for
//     which xap_gc_verb_params answers none) is exempt entirely.
//
// The iteration rule matters and has already cost a build cycle: every
// ELEMENT item of the act is a field and every SCALAR item is the verb
// designator. Do NOT skip index 0 positionally — `[verb [field …]]` names the
// verb on the element and puts a field at index 0.
fn xap_param_refusal(mut rt XapRuntime, vname string, intent cx.Node) ?cx.Node {
	if !intent.is_element() {
		return none
	}
	// #1497 (xap_schema_as_data.md §3.2, "The data write") — a write to a
	// schema-as-data SUBJECT may carry a field the noun does not declare when
	// the tenant schema holds a record of that name; a name no record holds is
	// refused here exactly as on every other noun. The kind widens where a
	// declaration may come from, never whether one is required, so a subject
	// write is graded even by a verb with no list (its fallback: the noun's
	// fields).
	subj := xap_sad_subject_written(rt.grammar, vname)
	mut declared := []string{}
	if dl := xap_gc_verb_params(rt.grammar, vname) {
		declared = dl.clone()
	} else if subj == '' {
		return none
	} else {
		ne := xap_gc_doc_noun(rt.grammar, subj) or { return none }
		for fe in xap_gc_children(ne, 'field') {
			declared << el_attr_str(fe, 'name')
		}
	}
	if subj != '' {
		mut tnames := xap_sad_tenant_fields(rt, subj).keys()
		tnames.sort()
		for tn in tnames {
			if tn !in declared {
				declared << tn
			}
		}
	}
	mut named := map[string]bool{}
	for d in declared {
		named[d] = true
	}
	for it in intent.element().items {
		if !it.is_element() {
			continue // the verb designator, wherever it sits
		}
		fname := it.element().name
		if fname == '' || named[fname] {
			continue
		}
		return xap_gc_err(xap_err_param_undeclared, 'E_XAP_PARAM_UNDECLARED: verb "${vname}" declares (${declared.join(', ')}) and the act carries field "${fname}" — the parameter list is what a client reads to build an act, so a field it does not name is refused before types, transitions and checks (§4.9, §6.1 N-COMPOSE-7)',
			[mk_attr('verb', vname), mk_attr('field', fname),
				mk_attr('declared', declared.join(' '))],
			[])
	}
	return none
}

// xap_field_type_refusal is §4.9's evaluation for one intent: every field the
// intent carries whose written noun declares a resolvable type is validated
// against that type. Returns the CXER4867 refusal value, or none when the
// intent satisfies every type it touches. An ABSENT field is not a type
// failure — absence is a [check]'s question, never this one.
fn xap_field_type_refusal(mut rt XapRuntime, vname string, intent cx.Node) ?cx.Node {
	if !intent.is_element() || intent.element().items.len < 2 {
		return none
	}
	nouns := xap_gc_verb_writes(rt.grammar, vname)
	if nouns.len == 0 {
		return none
	}
	for qn in nouns {
		ne := xap_gc_doc_noun(rt.grammar, qn) or { continue }
		schema := rt.field_schema[qn] or {
			built := xap_gc_field_schema_text(ne)
			rt.field_schema[qn] = built
			built
		}
		if schema == '' {
			continue
		}
		mut declared := map[string]string{}
		for fe in xap_gc_children(ne, 'field') {
			declared[el_attr_str(fe, 'name')] = el_attr_str(fe, 'type')
		}
		// #1497 (§3.2) — a tenant field's value is graded against its schema
		// record's `type`, one of §3.3's seven grammar scalars.
		if el_attr_str(ne, 'tenant-fields') == 'true' {
			for tn, tt in xap_sad_tenant_fields(rt, qn) {
				if tn !in declared && tt in xap_sad_types {
					declared[tn] = tt
				}
			}
		}
		for i, it in intent.element().items {
			if i == 0 || !it.is_element() {
				continue
			}
			fe := it.element()
			ftype := declared[fe.name] or { continue }
			if ftype !in xap_gc_scalar_base && ftype != xap_gc_geo_point
				&& !schema.contains('[type ${ftype}::') {
				continue // a sibling noun — a sub-noun has no scalar domain here
			}
			val := if fe.items.len > 0 { fe.items[0] } else { cx.mk_null() }
			diags := cx.validate_node_against_type(schema, ftype, val) or { continue }
			if diags.len == 0 {
				continue
			}
			return xap_gc_err(xap_err_field_type, 'E_XAP_FIELD_TYPE: field "${fe.name}" of "${qn}" is typed "${ftype}" and the intent carries a value it does not admit — ${diags[0].message}',
				[mk_attr('noun', qn), mk_attr('field', fe.name), mk_attr('type', ftype)],
				[])
		}
	}
	return none
}

// ── §4.9 the rest of the point: transitions, cardinality, checks ────────────

// xap_intent_with_fields returns the intent carrying the given field values —
// §4.11's "the runtime WRITES `to`". A field the intent already carries keeps
// its position (it can only be the same value; a different one is refused
// before this runs); a field it lacks is appended in sorted name order, so the
// committed event is the same document on every run.
fn xap_intent_with_fields(intent cx.Node, fields map[string]string) cx.Node {
	if !intent.is_element() || fields.len == 0 {
		return intent
	}
	e := intent.element()
	mut items := e.items.clone()
	mut have := map[string]bool{}
	for i, it in items {
		if i == 0 || !it.is_element() {
			continue
		}
		have[it.element().name] = true
	}
	mut names := fields.keys()
	names.sort()
	for n in names {
		if n in have {
			continue
		}
		items << mk_elem(n, [], [cx.mk_scalar(.atom_type, cx.sv_of(xap_state_key(fields[n])))])
	}
	return cx.mk_element(cx.Element{
		name:  e.name
		attrs: e.attrs
		items: items
	})
}

// xap_intent_field returns the intent's value for one field name, or none.
fn xap_intent_field(intent cx.Node, name string) ?cx.Node {
	if !intent.is_element() {
		return none
	}
	for i, it in intent.element().items {
		if i == 0 || !it.is_element() {
			continue
		}
		if it.element().name == name {
			return if it.element().items.len > 0 { it.element().items[0] } else { cx.mk_null() }
		}
	}
	return none
}

// xap_noun_bind answers the slice route for a qualified noun (§4.9 item 2): a
// component whose `emits` claims the verb decides it as it always has, and
// with a grammar attached and no such component the route is the written
// noun's own — the `/<noun>` convention §4.2 already uses for a derived noun.
// That is what lets a [$xap:component] runtime fold and enforce over the same
// slice a hosted one does.
fn xap_noun_bind(rt &XapRuntime, vname string, qnoun string) string {
	b := xap_route_bind_exact(vname)
	if b != '' {
		return xap_noun_route(rt, vname, b)
	}
	if qnoun != '' {
		return '/' + qnoun.all_after_last('/')
	}
	return xap_route_bind(vname)
}

// xap_row_for folds the noun's slice into the ONE merged record whose identity
// field carries the intent's value — `$row` (§4.9a item 4). Later records win
// field by field, which is what "as the state fold produces it" means. Returns
// none when the noun declares no identity, the intent carries none, or no
// record matches (a NEW identity).
fn xap_row_for(rt &XapRuntime, bind string, ident string, want cx.Node) ?cx.Node {
	if bind == '' || ident == '' {
		return none
	}
	mut entries := []cx.MapEntry{}
	mut found := false
	for rec in xap_slice_view(rt, bind) {
		if !rec.is_map_node() {
			continue
		}
		got := map_get_node(rec, ident) or { continue }
		if !xap_node_same_scalar(got, want) {
			continue
		}
		found = true
		for e in rec.map_node().entries() {
			mut replaced := false
			for i, prior in entries {
				if prior.key_str() == e.key_str() {
					entries[i] = e
					replaced = true
					break
				}
			}
			if !replaced {
				entries << e
			}
		}
	}
	if !found {
		return none
	}
	return cx.mk_map(entries)
}

// xap_node_same_scalar compares two scalar-ish nodes by their rendered value —
// the identity comparison the fold needs, and no more than that.
fn xap_node_same_scalar(a cx.Node, b cx.Node) bool {
	return xap_arg_name(a) == xap_arg_name(b)
}

// xap_transition_refusal is §4.11's half of the point: the record's current
// state must be in the verb's declared `from` set, a NEW identity admits only
// the enum's initial state (or an omitted `from`), and the runtime WRITES `to`
// — so an intent carrying a different value for the field is refused rather
// than silently overwritten. Returns the refusal, or the fields the runtime
// must write onto the committed intent.
fn xap_transition_refusal(mut rt XapRuntime, vname string, intent cx.Node) (?cx.Node, map[string]string) {
	mut writes := map[string]string{}
	ve := xap_gc_doc_verb(rt.grammar, vname) or { return none, writes }
	all_trs := xap_gc_children(ve, 'transition')
	if all_trs.len == 0 {
		return none, writes
	}
	trs, sel_refusal := xap_transitions_for_act(vname, all_trs, intent)
	if r := sel_refusal {
		return r, writes
	}
	nouns := xap_gc_verb_writes(rt.grammar, vname)
	for te in trs {
		field := el_attr_str(te, 'field')
		to := el_attr_str(te, 'to')
		froms := xap_gc_split_names(el_attr_str(te, 'from'))
		// the noun that declares the field decides the row
		mut qn := ''
		mut ident := ''
		mut members := []string{}
		for n0 in nouns {
			ne := xap_gc_doc_noun(rt.grammar, n0) or { continue }
			mut has := false
			mut ftype := ''
			for fe in xap_gc_children(ne, 'field') {
				if el_attr_str(fe, 'name') == field {
					has = true
					ftype = el_attr_str(fe, 'type')
					break
				}
			}
			if !has {
				continue
			}
			qn = n0
			ident = el_attr_str(ne, 'identity')
			if tse := xap_gc_child(ne, 'types') {
				for c in tse.items {
					if !c.is_element() || c.element().name != 'type' {
						continue
					}
					decl := xap_gc_text_item(*c.element()).trim_space()
					if decl.all_before('::').trim_space() == ftype {
						members = xap_gc_enum_members(*c.element())
					}
				}
			}
			break
		}
		if qn == '' {
			continue
		}
		// the seed and the module may not disagree about the write
		if carried := xap_intent_field(intent, field) {
			if xap_state_key(xap_arg_name(carried)) != xap_state_key(to) {
				return xap_gc_err(xap_err_transition, 'E_XAP_TRANSITION: verb "${vname}" declares [transition field=${field} to=${to}] and the intent carries "${xap_arg_name(carried)}" for that field — the runtime writes the target state, so a seed that disagrees is refused',
					[mk_attr('verb', vname), mk_attr('field', field),
					mk_attr('actual', xap_arg_name(carried)), mk_attr('allowed', to)],
					[]), writes
			}
		}
		bind := xap_noun_bind(rt, vname, qn)
		mut cur := ''
		mut have_row := false
		if ident != '' {
			if want := xap_intent_field(intent, ident) {
				if row := xap_row_for(rt, bind, ident, want) {
					have_row = true
					if got := map_get_node(row, field) {
						cur = xap_arg_name(got)
					}
				}
			}
		}
		if !have_row {
			// A NEW identity admits only a transition whose `from` includes
			// the enum's INITIAL value — its first declared member — or that
			// omits `from` entirely.
			if froms.len == 0 {
				writes[field] = to
				continue
			}
			if members.len > 0 && members[0] in xap_state_keys(froms) {
				writes[field] = to
				continue
			}
			return xap_gc_err(xap_err_transition, 'E_XAP_TRANSITION: verb "${vname}" moves "${field}" from ${froms.join(' | ')}, and this is a new record whose initial state is ${if members.len > 0 { members[0] } else { '(unknown)' }}',
				[mk_attr('verb', vname), mk_attr('field', field),
				mk_attr('actual', if members.len > 0 { members[0] } else { '' }),
				mk_attr('allowed', froms.join(' '))], []), writes
		}
		if froms.len > 0 && xap_state_key(cur) !in xap_state_keys(froms) {
			return xap_gc_err(xap_err_transition, 'E_XAP_TRANSITION: verb "${vname}" moves "${field}" from ${froms.join(' | ')}, and the record is "${cur}"',
				[mk_attr('verb', vname), mk_attr('field', field), mk_attr('actual', cur),
				mk_attr('allowed', froms.join(' '))], []), writes
		}
		writes[field] = to
	}
	return none, writes
}

// xap_rule_refusal evaluates §4.10's cardinality groups and §4.9a's [check]
// predicates over one intent, in that order. Every rule of the attached
// grammar whose `nouns=` includes a noun this verb writes is in scope.
fn xap_rule_refusal(mut rt XapRuntime, vname string, intent cx.Node, mut env MatchEnv) ?cx.Node {
	rs := xap_gc_child(rt.grammar, 'rules') or { return none }
	rules := xap_gc_children(rs, 'rule')
	if rules.len == 0 {
		return none
	}
	nouns := xap_gc_verb_writes(rt.grammar, vname)
	if nouns.len == 0 {
		return none
	}
	// cardinality first, then the checks — §4.9 item 3's declaration-class
	// order, so a refusal is reproducible.
	for pass in ['cardinality', 'check'] {
		for re in rules {
			rnouns := xap_gc_split_names(el_attr_str(re, 'nouns'))
			mut qn := ''
			for n0 in rnouns {
				if n0 in nouns {
					qn = n0
					break
				}
			}
			if qn == '' {
				continue
			}
			is_card := el_attr_str(re, 'kind') == 'cardinality'
				&& el_attr_str(re, 'of') != ''
			has_check := if _ := xap_gc_child(re, 'check') { true } else { false }
			if pass == 'cardinality' {
				if !is_card {
					continue
				}
				if refusal := xap_cardinality_refusal(mut rt, vname, intent, re, qn) {
					return refusal
				}
				continue
			}
			if !has_check {
				continue
			}
			if refusal := xap_check_refusal(mut rt, vname, intent, re, qn, mut env) {
				return refusal
			}
		}
	}
	return none
}

// xap_cardinality_refusal is §4.10's fold: the record for one identity never
// carries more than `max` of the group, and with `min ≥ 1` a verb writing one
// alternative refuses when another is already present.
fn xap_cardinality_refusal(mut rt XapRuntime, vname string, intent cx.Node, re cx.Element, qnoun string) ?cx.Node {
	group := xap_gc_split_names(el_attr_str(re, 'of'))
	if group.len == 0 {
		return none
	}
	maxn := el_attr_str(re, 'max').int()

	ne := xap_gc_doc_noun(rt.grammar, qnoun) or { return none }
	ident := el_attr_str(ne, 'identity')
	bind := xap_noun_bind(rt, vname, qnoun)
	mut present := []string{}
	if ident != '' {
		if want := xap_intent_field(intent, ident) {
			if row := xap_row_for(rt, bind, ident, want) {
				for g in group {
					if _ := map_get_node(row, g) {
						present << g
					}
				}
			}
		}
	}
	mut incoming := []string{}
	for g in group {
		if _ := xap_intent_field(intent, g) {
			if g !in incoming {
				incoming << g
			}
		}
	}
	mut after := present.clone()
	for g in incoming {
		if g !in after {
			after << g
		}
	}
	// The UPPER bound is the one a single intent can violate, and it is the
	// one the ruling's "a verb that writes one alternative refuses when
	// another is present" describes: with max=1 that sentence IS this check.
	// The lower bound is a property of a FINISHED record, which no pre-commit
	// point can decide — an intent that fills none of the group may be
	// followed by one that fills one — so `min` is checked where it can be:
	// at compose, against `max` (W9). Refusing an intent for a bound its
	// successor would satisfy is not enforcement, it is a guess.
	if after.len > maxn {
		return xap_gc_err(xap_err_cardinality, 'E_XAP_CARDINALITY: rule "${el_attr_str(re,
			'name')}" allows at most ${maxn} of (${group.join(' ')}) on "${qnoun}", and this intent would leave ${after.len} (${after.join(' ')})',
			[mk_attr('rule', el_attr_str(re, 'name')), mk_attr('noun', qnoun),
			mk_attr('present', present.join(' ')), mk_attr('of', group.join(' '))],
			[])
	}
	return none
}

// xap_check_refusal evaluates one rule's [check] predicate (§4.9a). The
// predicate is compose-verified PURE (W10), which is exactly what lets it run
// here without the `eval` capability: that capability gates running arbitrary
// data as code, and a predicate the gate has proved pure is not that. The
// bindings are $intent, $row (absent for a new identity) and — at scope=fold
// — $slice; nothing else is in scope.
fn xap_check_refusal(mut rt XapRuntime, vname string, intent cx.Node, re cx.Element, qnoun string, mut env MatchEnv) ?cx.Node {
	ce := xap_gc_child(re, 'check') or { return none }
	src := xap_gc_text_item(ce).trim_space()
	if src == '' {
		return none
	}
	rname := el_attr_str(re, 'name')
	mut ctx := map[string]cx.Node{}
	ctx['intent'] = intent
	ne := xap_gc_doc_noun(rt.grammar, qnoun) or { return none }
	ident := el_attr_str(ne, 'identity')
	bind := xap_noun_bind(rt, vname, qnoun)
	if ident != '' {
		if want := xap_intent_field(intent, ident) {
			if row := xap_row_for(rt, bind, ident, want) {
				ctx['row'] = row
			}
		}
	}
	if el_attr_str(re, 'scope') == 'fold' {
		ctx['slice'] = store.jrn_seq(xap_slice_view(rt, bind))
	}
	if el_attr_str(re, 'bound') != '' {
		ctx['bound'] = cx.mk_int(xap_sad_bound(rt, re))
	}
	stmt := if se := xap_gc_child(re, 'statement') {
		xap_gc_text_item(se)
	} else {
		''
	}
	answer := eval_pure_predicate(src, ctx, mut env) or {
		return xap_gc_err(xap_err_rule_refused, 'E_XAP_RULE_REFUSED: rule "${rname}" could not decide — ${err.msg()}${if stmt != '' {
			' — ' + stmt
		} else {
			''
		}}', [mk_attr('rule', rname), mk_attr('noun', qnoun), mk_attr('statement', stmt)],
			[])
	}
	if is_err_value(answer) {
		return xap_gc_err(xap_err_rule_refused, 'E_XAP_RULE_REFUSED: rule "${rname}" answered an error — a law that cannot decide has not admitted anything${if stmt != '' {
			' — ' + stmt
		} else {
			''
		}}', [mk_attr('rule', rname), mk_attr('noun', qnoun), mk_attr('statement', stmt)],
			[answer])
	}
	if xap_truthy(answer) {
		return none
	}
	return xap_gc_err(xap_err_rule_refused, 'E_XAP_RULE_REFUSED: rule "${rname}" refused this intent${if stmt != '' {
		' — ' + stmt
	} else {
		''
	}}', [mk_attr('rule', rname), mk_attr('noun', qnoun), mk_attr('statement', stmt)],
		[])
}

// xap_truthy reads a predicate's answer as the boolean it claims to be. Only a
// true boolean admits: a law answering anything else has not said yes.
fn xap_truthy(n cx.Node) bool {
	return xap_arg_name(n) == 'true'
}

fn xap_gc_grammar_arg(n cx.Node) ?cx.Element {
	if n.is_element() && n.element().name == 'grammar' {
		return *n.element()
	}
	return none
}

fn xap_gc_doc_has_verb(g cx.Element, qname string) bool {
	if vs := xap_gc_child(g, 'verbs') {
		for ve in xap_gc_children(vs, 'verb') {
			if el_attr_str(ve, 'name') == qname {
				return true
			}
		}
	}
	return false
}

// xap_gc_doc_not_offered reports whether a composed grammar carries the verb
// with offered=false (§4.3a, RULED: AD-1), and the authored reason. A verb the
// grammar does not carry at all is not "not offered" — that is CXER4872's
// answer, and conflating the two is exactly what AD-1 refuses.
fn xap_gc_doc_not_offered(g cx.Element, qname string) (bool, string) {
	ve := xap_gc_doc_verb(g, qname) or { return false, '' }
	if el_attr_str(ve, 'offered') == 'false' {
		return true, el_attr_str(ve, 'why')
	}
	return false, ''
}

// xap_gc_doc_withdrawn_for lists the qualified verbs a composed grammar carries
// under this BARE term with offered=false. It is how a bare term that resolves
// to nothing distinguishes "withdrawn here" from "never existed": [bare-terms]
// has already dropped the withdrawn candidates, so a zero-candidate term needs
// the verb table to say which of the two happened.
fn xap_gc_doc_withdrawn_for(g cx.Element, term string) []string {
	mut out := []string{}
	if vs := xap_gc_child(g, 'verbs') {
		for ve in xap_gc_children(vs, 'verb') {
			qn := el_attr_str(ve, 'name')
			if el_attr_str(ve, 'offered') == 'false' && qn.all_after_last('/') == term {
				out << qn
			}
		}
	}
	out.sort()
	return out
}

// xap_gc_not_offered_err builds the one CXER4864 value both ρ faces return —
// emit-side (§8.2) and [$xap:resolve] (§8.1) — so the wire, the emitter and the
// agent-tools face get the same answer from the same place. `why=` is the
// binding's authored text: unlike a capability denial, a deployment's SELECT
// reason is written to be shown.
fn xap_gc_not_offered_err(term string, qname string, why string) cx.Node {
	return xap_gc_err(xap_err_verb_not_offered,
		'E_XAP_VERB_NOT_OFFERED: "${qname}" is carried by the grammar but this deployment does not offer it — ${why}',
		[mk_attr('term', term), mk_attr('verb', qname), mk_attr('why', why)], [])
}

// xap_gc_doc_verb finds a [verb] entry by qualified name in a composed grammar.
fn xap_gc_doc_verb(g cx.Element, qname string) ?cx.Element {
	if vs := xap_gc_child(g, 'verbs') {
		for ve in xap_gc_children(vs, 'verb') {
			if el_attr_str(ve, 'name') == qname {
				return ve
			}
		}
	}
	return none
}

// xap_gc_leaf_grants expands the N-COMPOSE-2 grant set (§8.2): the transitive
// LEAF (non-derived) constituents of a verb, following [constituents] through
// the grammar. A non-derived verb's set is itself. A constituent naming a verb
// absent from the grammar is required literally (fail-closed; unreachable for
// W5-gated grammars). The visited set is defense, not semantics — constituent
// cycles are W5-rejected at compose time. Sorted for deterministic denial
// order.
fn xap_gc_leaf_grants(g cx.Element, qname string) []string {
	mut out := []string{}
	mut visited := map[string]bool{}
	mut stack := [qname]
	for stack.len > 0 {
		name := stack.pop()
		if visited[name] {
			continue
		}
		visited[name] = true
		ve := xap_gc_doc_verb(g, name) or {
			if name !in out {
				out << name
			}
			continue
		}
		mut cs := []string{}
		if ce := xap_gc_child(ve, 'constituents') {
			cs = xap_gc_split_names(xap_gc_text_item(ce))
		}
		if cs.len == 0 {
			if name !in out {
				out << name
			}
			continue
		}
		for c in cs {
			stack << c
		}
	}
	out.sort()
	return out
}

fn xap_gc_doc_candidates(g cx.Element, term string) []string {
	if bt := xap_gc_child(g, 'bare-terms') {
		for te in xap_gc_children(bt, 'term') {
			if el_attr_str(te, 'name') == term {
				return xap_gc_split_names(el_attr_str(te, 'candidates'))
			}
		}
	}
	return []string{}
}

// xap_gc_narrow applies one §5.3 narrowing step: keep the candidates whose
// owning feature is in `owners`. A unique survivor resolves; a non-empty
// narrowing carries forward; an empty result means the step was not decisive
// and the prior candidate set stands.
fn xap_gc_narrow(cands []string, owners map[string]bool) []string {
	if owners.len == 0 {
		return cands
	}
	nar := cands.filter(owners[it.all_before('/')])
	if nar.len == 0 {
		return cands
	}
	return nar
}

// [$xap:resolve GRAMMAR TERM CONTEXT?] — ρ (§5). Qualified always wins;
// unique owner resolves; context narrows (focus → arg-nouns → present);
// surviving ambiguity is CXER4871 with candidates= (a value to prompt from,
// never a guess); zero candidates is CXER4872.
fn xap_resolve_builtin(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: resolve expects (grammar, term, context?)')
	}
	g := xap_gc_grammar_arg(args[0]) or {
		// The one head carries two shape-dispatched contracts (#535): name
		// BOTH so a miss on either sends debugging to the right section.
		return mk_err(xap_err_arg_invalid,
			'E_XAP: resolve is shape-dispatched on its first argument — a composed [grammar …] = §8.1 ρ term resolution (grammar, term, context?); an [xap-runtime …] handle = §3.6 context→composition (runtime, context, opts?); got neither')
	}
	term := xap_arg_name(args[1])
	if term == '' {
		return mk_err(xap_err_arg_invalid, 'E_XAP: resolve requires a non-empty verb term')
	}
	// §5 step 1 — qualified always wins (steps 2–4 never run)
	if term.contains('/') {
		if xap_gc_doc_has_verb(g, term) {
			// §4.3a (RULED: AD-1) — the verb exists and this deployment does
			// not offer it. A distinct code from CXER4872 on purpose: the two
			// are different facts, and only this one is authored to be shown.
			withdrawn, why := xap_gc_doc_not_offered(g, term)
			if withdrawn {
				return xap_gc_not_offered_err(term, term, why)
			}
			return xap_str(term)
		}
		return xap_gc_err(xap_err_verb_unknown, 'E_XAP_VERB_UNKNOWN: no verb "${term}" in the composed grammar',
			[mk_attr('term', term)], [])
	}
	mut cands := xap_gc_doc_candidates(g, term)
	if cands.len == 0 {
		// §4.3a — withdrawn candidates never enter [bare-terms]; the verb
		// table is what distinguishes "withdrawn here" from "never existed".
		gone := xap_gc_doc_withdrawn_for(g, term)
		if gone.len > 0 {
			_, why := xap_gc_doc_not_offered(g, gone[0])
			return xap_gc_not_offered_err(term, gone[0], why)
		}
		return xap_gc_err(xap_err_verb_unknown, 'E_XAP_VERB_UNKNOWN: no feature of the composed grammar defines "${term}"',
			[mk_attr('term', term)], [])
	}
	if cands.len == 1 {
		return xap_str(cands[0])
	}
	ctx := if args.len > 2 { args[2] } else { cx.mk_empty_map() }
	// §5.3a — the feature owning the panel in focus
	focus := xap_map_get_str(ctx, 'focus')
	if focus != '' {
		mut fowners := map[string]bool{}
		fowners[focus] = true
		cands = xap_gc_narrow(cands, fowners)
		if cands.len == 1 {
			return xap_str(cands[0])
		}
	}
	// §5.3b — the feature(s) owning the nouns bound in the utterance's args
	if nlist := map_get_node(ctx, 'nouns') {
		mut owners := map[string]bool{}
		for it in xap_gc_flatten(nlist) {
			qn := xap_arg_name(it)
			if qn.contains('/') {
				owners[qn.all_before('/')] = true
			}
		}
		cands = xap_gc_narrow(cands, owners)
		if cands.len == 1 {
			return xap_str(cands[0])
		}
	}
	// §5.3c — candidates whose features are not present on the surface drop
	if plist := map_get_node(ctx, 'present') {
		mut owners := map[string]bool{}
		for it in xap_gc_flatten(plist) {
			fname := xap_arg_name(it)
			if fname != '' {
				owners[fname] = true
			}
		}
		cands = xap_gc_narrow(cands, owners)
		if cands.len == 1 {
			return xap_str(cands[0])
		}
	}
	// §5.4 — ambiguity is a value, not a guess
	cands.sort()
	return xap_gc_err(xap_err_verb_ambiguous, 'E_XAP_VERB_AMBIGUOUS: "${term}" has ${cands.len} candidates — disambiguate, never auto-pick',
		[mk_attr('term', term), mk_attr('candidates', cands.join(' '))], [])
}

// [$xap:grammar-hash GRAMMAR] — the Tier-1 content hash (hex) of the composed
// grammar under canonical form: the §3.1 equality oracle and the distribution
// spec's supply-chain witness. Same route as the store's doc identity.
// ── §4.4 granularity — the cohesion instrument (#867, R8.7–R8.10) ────────────
// [$xap:cohesion FEATURE] — PURE: the feature's internal graph under the
// R8.9 edge set (verb↔noun reads/writes; verb↔verb ordering/dependency +
// constituents; noun↔noun checked rule noun-lists + sub-noun typing +
// [from …]; keys and frames are NOT edges; cross-feature references are
// excluded from the own component count). Report-first, never refuses:
// two connected components are two features wearing one name, and the
// components ARE the split the gate would accept.

// xap_coh_find — union-find with path compression over node indexes.
fn xap_coh_find(mut parent []int, i int) int {
	mut r := i
	for parent[r] != r {
		r = parent[r]
	}
	mut c := i
	for parent[c] != c {
		nxt := parent[c]
		parent[c] = r
		c = nxt
	}
	return r
}

fn xap_coh_union(mut parent []int, a int, b int) {
	ra := xap_coh_find(mut parent, a)
	rb := xap_coh_find(mut parent, b)
	if ra != rb {
		parent[rb] = ra
	}
}

// xap_coh_own resolves a reference to the OWN feature's bare member name:
// a bare name passes through; '<own>/<name>' self-qualification strips;
// any other qualified reference is cross-feature — excluded (R8.9).
fn xap_coh_own(s string, fname string) string {
	if s.contains('/') {
		if s.starts_with('${fname}/') {
			return s.all_after_first('/')
		}
		return ''
	}
	return s
}

// xap_emits_of_builtin — `[$xap:emits-of FEATURE | GRAMMAR]` (#1259,
// RULED: 1259-a/1259-b/1259-e1/1259-e2/1259-d1/1259-d3/1259-g1/1259-g2).
//
// The client vocabulary a feature or a COMPOSED GRAMMAR already declares,
// materialized as the Sequence of `[do VERB [field :type]…]` atoms an author
// would otherwise hand write into `[$xap:component]`'s `emits:`. One atom per
// ACT verb, in declaration order; the slots are the verb's own declared intent
// parameters (§6.1 N-COMPOSE-7), and a bare `[intent [do :v]]` falls back to
// the written noun's fields.
//
// THE HEAD'S SPELLING FOLLOWS THE SUBJECT (RULED: 1259-e1 / 1259-e2). A
// feature document carries no qualifier, so its arm keeps the bare ATOM head
// `[do :register …]`, byte-identical. A composition addresses its verbs
// qualified, so its arm carries a qualified STRING head
// `[do "owner/register" …]` — the canonical act form's own head spelling
// (RULED #1260 CA row A2, xap.md:467), so a client's derived `emits:` atom and
// the act it emits agree with no re-qualification.
//
// A qualified ATOM is the option nobody may take: `is_atom_name_bytes`
// (`vcx/cx/parser.v:3858`) refuses `/`, and `cx_scalar`
// (`vcx/cx/emitter_cx.v:1869-1876`) writes `:${name}` unchecked — so
// `:owner/register` would emit bytes the parser will not read back as that
// atom, a silent round-trip break rather than a refusal. Consumers read either
// scalar spelling for the head; the runtime already does (`xap_verb_name`,
// `xap_rt_resolve_term`).
//
// Why a VERB and not a `from:` option on `component` (the issue's own
// spelling): `emits:` and `from:` would be two spellings of one fact on one
// option map, needing a refusal rule to stay safe — the fork `1358-f1` refused
// and the second option surface `1221-b-1a` deleted from `serve` — and the
// derived value would be unreachable. A value composes: filter it, probe it,
// diff it against a hand-written block, hand it to `cx xap init --client`.
//
// The slot TYPE comes from the written noun's `[field … type=]` declaration
// (1259-b). That is not decoration: at HEAD the reference estate hand-writes
// `[promised-at :string]` for a field the feature declares `type=instant`, and
// nothing notices because the slot type is inert. Deriving it removes a live
// wrongness.
//
// Pure and total: a feature that declares no act verbs answers the empty
// sequence, not a refusal — the vocabulary of a purely observational feature
// IS empty.
//
// TOTAL IN THE SUBJECT TOO (RULED: 1259-g1, 1259-g2). The kind check — is this
// a `[feature …]` or a `[grammar …]` element — is this verb's ONE refusal.
// Every other subject answers a value, possibly the empty sequence, because
// both arms read `[verbs]`/`[nouns]` directly rather than through
// `xap_gc_parse_feature`. That parser is `compose`'s admission gate: it
// requires `[nouns]`, `[verbs]`, an `[intent]` per verb, an explicit `effect=`
// from the closed set, and a `[requirements]` clause. Reading a vocabulary
// through it made `emits-of` refuse the minimal feature documents that
// `ux:form` has always projected — five `level=core` ux cases carry one — so
// the two readers of one clause disagreed about what a feature document IS.
// The cost is named and accepted: a document `compose` would refuse still
// yields a derived vocabulary, and that defect surfaces at `compose`.
// xap_emits_families reads `{effects: (…)}` off emits-of's optional options
// map into the set of effect FAMILIES a verb must belong to (RULED: 1352-b).
// Two families: `observe` — the read verbs, which project as read-only tools
// — and `act` — everything a principal INVOKES: `act`, `arrange` and the
// undeclared effect (RULED: 1259-g1, 1259-i). The default is `(:act)`, so
// every existing call and every derived `emits:` block is byte-identical; a
// caller that wants the read half asks for `(:observe)`.
fn xap_emits_families(args []cx.Node) map[string]bool {
	mut fam := map[string]bool{}
	if args.len >= 2 {
		if ef := map_get_node(args[1], 'effects') {
			for it in xap_effect_atoms(ef) {
				name := xap_arg_name(it).trim_space().trim_left(':')
				if name == 'observe' {
					fam['observe'] = true
				} else if name == 'act' || name == 'arrange' {
					fam['act'] = true
				}
			}
		}
	}
	if fam.len == 0 {
		fam['act'] = true
	}
	return fam
}

// xap_effect_atoms lists the SCALAR items of an `effects:` value — a `(…)`
// sequence (which arrives as a `__cx_seq__` marker element in a map value),
// an `[…]` array, or one bare atom. Written here because `seq_element_leaves`
// deliberately answers nothing for a scalar leaf (its consumers want
// elements and maps), and `(:observe)` is a sequence OF scalars — measured:
// through `seq_element_leaves` the option read as empty and every request fell
// back to the default family.
fn xap_effect_atoms(n cx.Node) []cx.Node {
	if n.is_scalar_node() {
		return [n]
	}
	if n.is_sequence_node() {
		mut out := []cx.Node{}
		for it in n.sequence_node().items {
			out << xap_effect_atoms(it)
		}
		return out
	}
	if n.is_array_node() {
		mut out := []cx.Node{}
		for it in n.array_node().items {
			out << xap_effect_atoms(it)
		}
		return out
	}
	if n.is_element() {
		mut out := []cx.Node{}
		for it in n.element().items {
			out << xap_effect_atoms(it)
		}
		return out
	}
	return []cx.Node{}
}

// xap_effect_family maps a verb's declared `effect=` onto its family: only
// `observe` is the read family; `act`, `arrange` and `''` (the undeclared
// effect is act, RULED: 1259-g1) are the invocable one. The membership test
// both arms apply is "family in the requested set", which for the default
// set is exactly the pre-1352 "not observe" test (RULED: 1259-i).
fn xap_effect_family(eff string) string {
	return if eff == 'observe' { 'observe' } else { 'act' }
}

// xap_verb_subject_noun names the noun a verb's slots are typed from: the
// first `[writes …]` noun, else — for a verb that writes nothing, which is
// every observe verb — the first `[reads …]` noun (RULED: 1352-b: an observe
// verb's slots are typed like an act verb's, from the noun it touches). An
// act/arrange verb with a `[writes]` is answered exactly as before.
fn xap_verb_subject_noun(ve cx.Element) string {
	for clause in ['writes', 'reads'] {
		for we in xap_gc_children(ve, clause) {
			for it in we.items {
				t := xap_arg_name(it).trim_space()
				if t != '' {
					return t
				}
			}
		}
	}
	return ''
}

// xap_gc_verb_reads is xap_gc_verb_writes for the `[reads]` clause — the
// composed grammar's answer to "which noun does this observe verb touch".
fn xap_gc_verb_reads(g cx.Element, qname string) []string {
	ve := xap_gc_doc_verb(g, qname) or { return []string{} }
	re := xap_gc_child(ve, 'reads') or { return []string{} }
	return xap_gc_split_names(xap_gc_text_item(re))
}

fn xap_emits_of_builtin(args []cx.Node) ?cx.Node {
	if args.len < 1 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: emits-of expects (feature | grammar)')
	}
	fe_n := args[0]
	families := xap_emits_families(args)
	if fe_n.is_element() && fe_n.element().name == 'grammar' {
		return xap_emits_of_grammar(fe_n.element(), families)
	}
	if !(fe_n.is_element() && fe_n.element().name == 'feature') {
		return mk_err(xap_err_arg_invalid,
			'E_XAP: emits-of expects a [feature …] or composed [grammar …] document (§6.1) — the client vocabulary is derived from the grammar, so the grammar is what it takes')
	}
	// LENIENT extraction (RULED: 1259-g1), deliberately NOT
	// `xap_gc_parse_feature`: strictness belongs at `compose`, the gate whose
	// job it is, and the READER stays total — the same choice
	// `xap_cohesion_builtin` records for the other member of this instrument
	// family. A verb with no `effect=` reads as `effect=act`, the default
	// `ux:form` has always applied (`x/ux.cx:2034`) and that this ruling writes
	// into `xap_grammar_composition.md`, so the three readers of a feature
	// document — `ux:form`, `emits-of`, `cohesion` — cannot drift apart.
	fe := fe_n.element()
	fname := el_attr_str(fe, 'name')
	// noun name (bare AND qualified) → field name → declared type, plus the
	// authored field ORDER for the fallback.
	mut ftypes := map[string]map[string]string{}
	mut forder := map[string][]string{}
	// `xap_gc_children` and not `if x := xap_gc_child(…)`: a `mut` assigned
	// inside an `if x := …` capture block can read back as its zero value
	// later in the optimized build (measured, #1320) — so the maps this loop
	// fills are filled from a plain loop. A document with a second `[nouns]`
	// block reads both, which is the lenient answer anyway.
	for ns0 in xap_gc_children(fe, 'nouns') {
		for ne in xap_gc_children(ns0, 'noun') {
			nname := el_attr_str(ne, 'name')
			mut tm := map[string]string{}
			mut ord := []string{}
			for fl in xap_gc_children(ne, 'field') {
				flname := el_attr_str(fl, 'name')
				tm[flname] = el_attr_str(fl, 'type')
				ord << flname
			}
			// A verb's [writes …] may name its noun bare or qualified, so both
			// spellings answer (the authored noun name is bare within a feature).
			ftypes[nname] = tm.clone()
			forder[nname] = ord.clone()
			ftypes['${fname}/${nname}'] = tm.clone()
			forder['${fname}/${nname}'] = ord.clone()
		}
	}
	mut atoms := []cx.Node{}
	// A feature with no [verbs] answers the empty sequence, not a refusal.
	for vs0 in xap_gc_children(fe, 'verbs') {
		for ve in xap_gc_children(vs0, 'verb') {
			// Membership is "NOT observe" (RULED: 1259-i), not "is act": an
			// `arrange` verb has something to submit — the corpus's canonical
			// one is `highlight`, a user-invoked UX action — and `ux:form`
			// projects a submit form for it, refusing only `observe`. The two
			// readers were made to agree on NAMES under 1259-g/1259-h;
			// disagreeing on MEMBERSHIP is the same defect one level up.
			// The `act` default is unchanged and rides the same test: an
			// undeclared effect IS `act` (RULED: 1259-g1), and `''` is not
			// `observe`, so it stays in.
			// (RULED: 1352-b) — the requested effect FAMILIES decide membership;
			// the default set makes this the same test as before.
			eff := el_attr_str(ve, 'effect')
			if xap_effect_family(eff) !in families {
				continue
			}
			vname := el_attr_str(ve, 'name')
			// The written noun is where an undeclared parameter list is answered
			// from, and where every slot's TYPE is answered from either way; an
			// observe verb writes nothing and is answered from its read noun.
			wnoun := xap_verb_subject_noun(ve)
			wbare := if wnoun.contains('/') { wnoun.all_after_last('/') } else { wnoun }
			mut types := map[string]string{}
			if wbare in ftypes {
				types = ftypes[wbare].clone()
			}
			// §6.1 N-COMPOSE-7 — the parameter list off `[intent [do :v …]]`: the
			// head's first item is the verb atom, every `[<param>]` child after it
			// is one parameter, in emission order.
			mut slots := []string{}
			for ie in xap_gc_children(ve, 'intent') {
				for de in xap_gc_children(ie, 'do') {
					for i, it in de.items {
						if i == 0 || !it.is_element() {
							continue
						}
						pn := it.element().name
						if pn != '' && pn !in slots {
							slots << pn
						}
					}
				}
			}
			if slots.len == 0 && wbare in forder {
				slots = forder[wbare].clone()
			}
			mut items := [cx.mk_scalar(.atom_type, cx.sv_of(vname))]
			for sl in slots {
				ty := types[sl] or { '' }
				if ty == '' {
					items << mk_elem(sl, [], [])
				} else {
					items << mk_elem(sl, [], [cx.mk_scalar(.atom_type, cx.sv_of(ty))])
				}
			}
			atoms << mk_elem('do', [], items)
		}
	}
	return cx.mk_sequence_node(cx.SequenceNode{ items: atoms })
}

// xap_emits_of_grammar — the COMPOSED arm of `[$xap:emits-of]`
// (RULED: 1259-e1, 1259-d1, 1259-d3).
//
// A composition is the unit a client actually registers against, and it is the
// one where hand-writing the block is hardest: the verb is addressed
// qualified, so an author restating it must re-derive every qualifier from the
// `[bare-terms]` table by hand. Deriving it is the whole of #1259.
//
// Everything this needs already rides the composed document and nothing is
// re-read from the feature sources: `[verb name=ns/v effect=act [params 'a b']
// [writes 'ns/noun']]` (§6.1 N-COMPOSE-7, §4.9) and
// `[noun name=ns/noun [field name= type=]…]` (§4.8). That is the point of the
// grammar being self-contained — a served grammar is sufficient for a surface.
//
// `xap_gc_verb_params` gains its first consumer here (1259-d3), and the
// none-vs-empty split its docstring insists on is what makes the fallback
// correct: `none` means "no [params] child was emitted", i.e. the bare
// `[intent [do :v]]` whose documented fallback is the written noun's fields; a
// [params] child that is present and empty would mean "takes nothing" and is
// answered as such.
//
// A WITHDRAWN verb (§4.3a, RULED: AD-1, `offered=false`) is skipped, on that
// clause's own stated reason: it is present in the grammar so provenance stays
// recomputable, and omitted from `[bare-terms]`, "whose stated job is what can
// be said here". An `emits:` entry for a withdrawn verb names an act ρ refuses
// before the PEP — a vocabulary entry that can never be emitted.
fn xap_emits_of_grammar(g cx.Element, families map[string]bool) ?cx.Node {
	// qualified noun name → field name → declared type, plus the authored
	// field ORDER for the parameter-list fallback. The composed grammar names
	// nouns qualified only, so unlike the feature arm there is no second
	// (bare) spelling to answer.
	mut ftypes := map[string]map[string]string{}
	mut forder := map[string][]string{}
	if ns := xap_gc_child(g, 'nouns') {
		for ne in xap_gc_children(ns, 'noun') {
			qn := el_attr_str(ne, 'name')
			mut tm := map[string]string{}
			mut ord := []string{}
			for fl in xap_gc_children(ne, 'field') {
				fname := el_attr_str(fl, 'name')
				tm[fname] = el_attr_str(fl, 'type')
				ord << fname
			}
			ftypes[qn] = tm.clone()
			forder[qn] = ord.clone()
		}
	}
	mut atoms := []cx.Node{}
	vs := xap_gc_child(g, 'verbs') or {
		return cx.mk_sequence_node(cx.SequenceNode{ items: atoms })
	}
	for ve in xap_gc_children(vs, 'verb') {
		// The SAME membership test as the feature arm above (RULED: 1259-i):
		// not `observe`. This arm previously demanded `effect == 'act'`
		// exactly, which also dropped an undeclared effect — so it did not
		// honor 1259-g1's `act` default either. One test, both arms.
		if xap_effect_family(el_attr_str(ve, 'effect')) !in families {
			continue
		}
		if el_attr_str(ve, 'offered') == 'false' {
			continue
		}
		qk := el_attr_str(ve, 'name')
		if qk == '' {
			continue
		}
		ws := xap_gc_verb_writes(g, qk)
		rs := if ws.len > 0 { ws } else { xap_gc_verb_reads(g, qk) }
		wnoun := if rs.len > 0 { rs[0] } else { '' }
		mut types := map[string]string{}
		if wnoun in ftypes {
			types = ftypes[wnoun].clone()
		}
		slots := xap_gc_verb_params(g, qk) or {
			if wnoun in forder { forder[wnoun].clone() } else { []string{} }
		}
		mut items := [xap_str(qk)]
		for sl in slots {
			ty := types[sl] or { '' }
			if ty == '' {
				items << mk_elem(sl, [], [])
			} else {
				items << mk_elem(sl, [], [cx.mk_scalar(.atom_type, cx.sv_of(ty))])
			}
		}
		atoms << mk_elem('do', [], items)
	}
	return cx.mk_sequence_node(cx.SequenceNode{ items: atoms })
}

fn xap_cohesion_builtin(args []cx.Node) ?cx.Node {
	if args.len < 1 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: cohesion expects (feature)')
	}
	fe_n := args[0]
	if !(fe_n.is_element() && fe_n.element().name == 'feature') {
		return mk_err(xap_err_arg_invalid,
			'E_XAP: cohesion expects a [feature …] document (§4.4)')
	}
	// LENIENT extraction, deliberately not xap_gc_parse_feature: the
	// instrument measures ANY feature document's graph — richer grammars
	// (ORIEL's session-scoped verbs, say) are compose's strictness problem,
	// not the ruler's. Cohesion needs only names and declared references.
	fe := fe_n.element()
	mut f := XapGFeature{
		name: el_attr_str(fe, 'name')
	}
	if ns0 := xap_gc_child(fe, 'nouns') {
		for ne in xap_gc_children(ns0, 'noun') {
			mut nn := XapGNoun{
				feature: f.name
				name:    el_attr_str(ne, 'name')
			}
			for fe2 in xap_gc_children(ne, 'field') {
				nn.fields[el_attr_str(fe2, 'name')] = el_attr_str(fe2, 'type')
			}
			if fr := xap_gc_child(ne, 'from') {
				for it in fr.items {
					r := xap_arg_name(it).trim_space()
					if r != '' {
						nn.from_refs << r
					}
				}
			}
			f.nouns << nn
		}
	}
	if vs0 := xap_gc_child(fe, 'verbs') {
		for ve in xap_gc_children(vs0, 'verb') {
			mut v := XapGVerb{
				feature: f.name
				name:    el_attr_str(ve, 'name')
			}
			for we in xap_gc_children(ve, 'writes') {
				for it in we.items {
					t := xap_arg_name(it).trim_space()
					if t != '' {
						v.writes << t
					}
				}
			}
			for re0 in xap_gc_children(ve, 'reads') {
				for it in re0.items {
					t := xap_arg_name(it).trim_space()
					if t != '' {
						v.reads << t
					}
				}
			}
			if ce := xap_gc_child(ve, 'constituents') {
				v.constituents = xap_gc_split_names(xap_gc_text_item(ce))
			}
			f.verbs << v
		}
	}
	if rs0 := xap_gc_child(fe, 'rules') {
		for rl in xap_gc_children(rs0, 'rule') {
			f.rules << XapGRule{
				feature:  f.name
				name:     el_attr_str(rl, 'name')
				kind:     el_attr_str(rl, 'kind')
				verb:     el_attr_str(rl, 'verb')
				after:    el_attr_str(rl, 'after')
				requires: el_attr_str(rl, 'requires')
				nouns:    xap_gc_split_names(el_attr_str(rl, 'nouns'))
			}
		}
	}
	// Nodes: nouns then verbs, bare names (one feature's own graph).
	mut node_ids := map[string]int{}
	mut node_names := []string{}
	mut noun_set0 := map[string]bool{}
	for nn in f.nouns {
		node_ids['noun:${nn.name}'] = node_names.len
		node_names << 'noun:${nn.name}'
		noun_set0[nn.name] = true
	}
	for v in f.verbs {
		node_ids['verb:${v.name}'] = node_names.len
		node_names << 'verb:${v.name}'
	}
	mut parent := []int{len: node_names.len, init: index}
	// Edge triples are COLLECTED first, then unioned in one plain loop —
	// no closures: a V closure captures the union-find array by value, so
	// unions inside one silently mutate a copy (found live: every node came
	// out its own component).
	mut ek := []string{}
	mut ea := []string{}
	mut eb := []string{}
	// verb ↔ noun — reads/writes
	for v in f.verbs {
		for t in v.reads {
			n0 := xap_coh_own(t, f.name)
			if n0 != '' && n0 in noun_set0 {
				ek << 'reads'
				ea << 'verb:${v.name}'
				eb << 'noun:${n0}'
			}
		}
		for t in v.writes {
			n0 := xap_coh_own(t, f.name)
			if n0 != '' && n0 in noun_set0 {
				ek << 'writes'
				ea << 'verb:${v.name}'
				eb << 'noun:${n0}'
			}
		}
		// verb ↔ verb — a derived verb's constituents (own-feature ones)
		for c in v.constituents {
			c0 := xap_coh_own(c, f.name)
			if c0 != '' {
				ek << 'constituent'
				ea << 'verb:${v.name}'
				eb << 'verb:${c0}'
			}
		}
	}
	// verb ↔ verb — ordering/dependency structured targets
	for r in f.rules {
		v0 := xap_coh_own(r.verb, f.name)
		a0 := xap_coh_own(r.after, f.name)
		q0 := xap_coh_own(r.requires, f.name)
		if v0 != '' && a0 != '' {
			ek << 'ordering'
			ea << 'verb:${v0}'
			eb << 'verb:${a0}'
		}
		if v0 != '' && q0 != '' {
			ek << 'dependency'
			ea << 'verb:${v0}'
			eb << if q0 in noun_set0 { 'noun:${q0}' } else { 'verb:${q0}' }
		}
		// noun ↔ noun — the checked nouns= list, pairwise-chained
		mut prev := ''
		for n1 in r.nouns {
			n0 := xap_coh_own(n1, f.name)
			if n0 == '' || n0 !in noun_set0 {
				continue
			}
			if prev != '' {
				ek << 'rule-nouns'
				ea << 'noun:${prev}'
				eb << 'noun:${n0}'
			}
			prev = n0
		}
	}
	// noun ↔ noun — sub-noun typing + own-feature [from …]
	for nn in f.nouns {
		for _, ftype in nn.fields {
			if ftype in noun_set0 && ftype != nn.name {
				ek << 'sub-noun'
				ea << 'noun:${nn.name}'
				eb << 'noun:${ftype}'
			}
		}
		for r0 in nn.from_refs {
			n0 := xap_coh_own(r0, f.name)
			if n0 != '' && n0 in noun_set0 {
				ek << 'from'
				ea << 'noun:${nn.name}'
				eb << 'noun:${n0}'
			}
		}
	}
	mut edges := []cx.Node{}
	for i in 0 .. ek.len {
		ai := node_ids[ea[i]] or { continue }
		bi := node_ids[eb[i]] or { continue }
		xap_coh_union(mut parent, ai, bi)
		edges << mk_elem('edge', [mk_attr('kind', ek[i]), mk_attr('a', ea[i]),
			mk_attr('b', eb[i])], [])
	}
	// Components: root → sorted member list; components sorted by first member.
	mut comp_members := map[int][]string{}
	for name, idx in node_ids {
		root := xap_coh_find(mut parent, idx)
		mut cur := comp_members[root] or { []string{} }
		cur << name
		comp_members[root] = cur
	}
	$if cx_coh_trace ? {
		eprintln("coh: nodes=${node_ids.len} groups=${comp_members.len}")
		for r0, ms in comp_members {
			eprintln("coh: root=${r0} members=${ms.len} ${ms}")
		}
	}
	mut comps := [][]string{}
	for _, mut members in comp_members {
		if members.len == 0 {
			continue
		}
		members.sort()
		// `comps << members` FLATTENS here (V treats an []string RHS on a
		// [][]string as append-all-elements when the value comes off a mut
		// map iteration) and corrupts memory — reproduced standalone. The
		// one-element wrap forces append-as-one; the clone detaches from
		// the map's storage.
		comps << [members.clone()]
	}
	comps.sort_with_compare(fn (a &[]string, b &[]string) int {
		if (*a).len == 0 || (*b).len == 0 {
			return (*a).len - (*b).len
		}
		return compare_strings((*a)[0], (*b)[0])
	})
	mut citems := []cx.Node{}
	for members in comps {
		mut mitems := []cx.Node{}
		for m in members {
			mitems << mk_elem('member', [mk_attr('kind', m.all_before(':')),
				mk_attr('name', m.all_after_first(':'))], [])
		}
		citems << mk_elem('component', [], mitems)
	}
	citems << edges
	return mk_elem('cohesion-report', [mk_attr('feature', f.name),
		mk_attr('components', comps.len.str())], citems)
}

// ── §4.3 archetype instantiation (#866, R8.5/R8.6) ───────────────────────────
// [$xap:instantiate ARCHETYPE BINDING] — PURE: an immutable, content-addressed
// [feature …] plus a tenant-owned [instance …] binding yields the EFFECTIVE
// [feature …] document, or refuses. The refinement contract is the whole
// vocabulary: rename presentation / add / tighten / select; repurposing an
// inherited name refuses CXER4877, loosening an inherited signature refuses
// CXER4878, a stale pin or malformed binding refuses CXER4879. Removal cannot
// be spelled. Compose's contract is untouched — it receives the result as an
// ordinary feature document.

const xap_err_archetype_repurpose = 'cx-err:CXER4877' // E_XAP_ARCHETYPE_REPURPOSE
const xap_err_archetype_loosen = 'cx-err:CXER4878' // E_XAP_ARCHETYPE_LOOSEN
const xap_err_instance_invalid = 'cx-err:CXER4879' // E_XAP_INSTANCE_INVALID

// xap_elem_set_attr returns the element with one attribute replaced-or-added
// (string value) — the presentation-override primitive of [rename].
fn xap_elem_set_attr(e cx.Element, name string, val string) cx.Element {
	mut out := e
	out.attrs = []cx.Attribute{}
	mut found := false
	for a in e.attrs {
		if a.name == name {
			out.attrs << cx.Attribute{
				name:  name
				value: cx.sv_of(val)
			}
			found = true
		} else {
			out.attrs << a
		}
	}
	if !found {
		out.attrs << cx.Attribute{
			name:  name
			value: cx.sv_of(val)
		}
	}
	return out
}

// xap_inst_presentation applies a [rename]'s presentation attrs
// (label/doc/summary) onto a member element.
fn xap_inst_presentation(e cx.Element, rn cx.Element) cx.Element {
	mut out := e
	for k in ['label', 'doc', 'summary'] {
		v := el_attr_str(rn, k)
		if v != '' {
			out = xap_elem_set_attr(out, k, v)
		}
	}
	return out
}

struct XapInstIndex {
mut:
	noun_fields map[string][]string // noun name → field names
	verbs       map[string]cx.Element
	rules       map[string]bool
}

fn xap_inst_index(arch cx.Element) XapInstIndex {
	mut ix := XapInstIndex{
		noun_fields: map[string][]string{}
		verbs:       map[string]cx.Element{}
		rules:       map[string]bool{}
	}
	if ns := xap_gc_child(arch, 'nouns') {
		for ne in xap_gc_children(ns, 'noun') {
			nn := el_attr_str(ne, 'name')
			mut flds := []string{}
			for fe in xap_gc_children(ne, 'field') {
				flds << el_attr_str(fe, 'name')
			}
			ix.noun_fields[nn] = flds
		}
	}
	if vs := xap_gc_child(arch, 'verbs') {
		for ve in xap_gc_children(vs, 'verb') {
			ix.verbs[el_attr_str(ve, 'name')] = ve
		}
	}
	if rs := xap_gc_child(arch, 'rules') {
		for re_ in xap_gc_children(rs, 'rule') {
			ix.rules[el_attr_str(re_, 'name')] = true
		}
	}
	return ix
}

// xap_inst_requalify rewrites a qualified self-reference: the archetype's
// own feature prefix follows the instance name (§4.3 — an archetype's
// internal ordering rules, constituents, and [from …] cite its OWN nouns
// and verbs by its own name; the derived feature is those same members
// under the instance's name, so the references move with it).
fn xap_inst_requalify(s string, aname string, iname string) string {
	if s.starts_with('${aname}/') {
		return '${iname}/${s.all_after_first('/')}'
	}
	return s
}

// XapInstFinding is one refinement's classification (#1255, RULED: 1255-a).
// `status` is one of three words and nothing else: `clean` (the refinement
// applies), `refused` (it may not, and `code` says which law refused it), and
// `redundant` (it applies to a floor that already holds, so it moves nothing).
// `at` names the refinement the way the binding spells it, so a fleet report
// can point a vendor at the line to change.
struct XapInstFinding {
	status string
	code   string
	at     string
	detail string
}

// XapInstPlan is the validation phase's whole answer: every refinement's
// classification, plus the operations the build phase applies. Splitting it out
// is what makes ONE gate serve TWO faces — `[$xap:instantiate]` raises on the
// refusals and builds, `[$xap:instantiate-preflight]` reports them and stops —
// so the agreement law holds by construction and not by two edits kept in step
// (the `compose`/`compose-report` precedent, §8.1, and the same shape
// `store_reconcile_impl` uses).
struct XapInstPlan {
mut:
	findings      []XapInstFinding
	rn_noun       map[string]cx.Element
	rn_verb       map[string]cx.Element
	rn_field      map[string]cx.Element
	add_fields    map[string][]cx.Element
	add_views     map[string][]cx.Node
	add_verbs     []cx.Element
	add_rules     []cx.Element
	tightens      map[string]cx.Element
	selection     cx.Element
	has_selection bool
}

// refused answers the refusals in binding order. The FIRST one carries the
// message the enforcing face raises, which is why the pin check stays first:
// every existing instantiate fixture pins exactly one violation, and its
// message is unchanged by totality.
fn (p &XapInstPlan) refused() []XapInstFinding {
	return p.findings.filter(it.status == 'refused')
}

// `err_code`, not `code`: `code` is an imported MODULE in this file (the
// eval ring), and a parameter of that name shadows it — V refuses with
// "duplicate of an import symbol".
fn xap_inst_refusal(err_code string, at string, detail string) XapInstFinding {
	return XapInstFinding{
		status: 'refused'
		code:   err_code
		at:     at
		detail: detail
	}
}

// xap_inst_ok classifies an ACCEPTED refinement. `redundant` is not a
// weaker refusal and not an error: it says the refinement applies to a floor
// that already holds it, so re-blessing without it would produce the same
// effective document. A vendor reads it as "this line is now yours, not the
// tenant's" — the shape `xap-compose-132` already pins as legal.
fn xap_inst_ok(redundant bool, at string, detail string) XapInstFinding {
	if redundant {
		return XapInstFinding{
			status: 'redundant'
			at:     at
			detail: '${detail} — but the archetype already holds this, so the refinement moves nothing'
		}
	}
	return XapInstFinding{
		status: 'clean'
		at:     at
		detail: detail
	}
}

fn xap_instantiate_builtin(args []cx.Node) ?cx.Node {
	return xap_instantiate_impl(args, true)
}

// xap_instantiate_preflight_builtin is the REPORT face over the same gate
// (#1255, RULED: 1255-a). It never refuses what the gate decides: a violation
// arrives as `[refinement status=refused code=… ]` rather than as an err, so a
// vendor can ask "which of my tenants would a candidate v2 break, and on which
// refinement" and get an answer for EVERY tenant instead of losing the fleet at
// the first one.
//
// Ill-formed INPUT still raises in both faces — a non-`[feature]` argument, a
// binding that is not an `[instance …]`, a missing `name=`/`of=`. That is the
// compose pair's own division (`xap_compose_report_builtin` raises CXER4873 on
// the same shapes) and it is the right one: a report about a document that is
// not a binding would be a report about nothing.
fn xap_instantiate_preflight_builtin(args []cx.Node) ?cx.Node {
	return xap_instantiate_impl(args, false)
}

fn xap_instantiate_impl(args []cx.Node, enforcing bool) ?cx.Node {
	if args.len < 2 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: instantiate expects (archetype, binding)')
	}
	arch_n := args[0]
	inst_n := args[1]
	if !(arch_n.is_element() && arch_n.element().name == 'feature') {
		return mk_err(xap_err_instance_invalid,
			'E_XAP_INSTANCE_INVALID: instantiate needs an archetype [feature …] document (§4.3)')
	}
	arch := *arch_n.element()
	if !(inst_n.is_element() && inst_n.element().name == 'instance') {
		return mk_err(xap_err_instance_invalid,
			'E_XAP_INSTANCE_INVALID: instantiate needs an [instance …] binding document (⊢ instance.cxs, §4.3)')
	}
	inst := inst_n.element()
	iname := el_attr_str(inst, 'name')
	pin := el_attr_str(inst, 'of')
	if iname == '' || pin == '' {
		return mk_err(xap_err_instance_invalid,
			'E_XAP_INSTANCE_INVALID: [instance] requires name= and of= (the archetype pin)')
	}
	addr := store.store_doc_hash(cx.mk_element(arch)) or {
		return mk_err(xap_err_instance_invalid, 'E_XAP_INSTANCE_INVALID: archetype hash failed: ${err.msg()}')
	}
	mut plan := XapInstPlan{}
	if pin != addr {
		// The FIRST finding, deliberately: a stale pin is what a candidate v2
		// always presents, so the report face has to carry it as a refusal
		// (keeping the agreement law — `instantiate` raises iff the report is
		// not ok) and then classify the refinements ANYWAY. That combination is
		// the whole value of the verb: the vendor learns both that the pin must
		// move and which refinements would survive the move.
		plan.findings << XapInstFinding{
			status: 'refused'
			code:   xap_err_instance_invalid
			at:     'instance of=${pin}'
			detail: 'E_XAP_INSTANCE_INVALID: of= pins ${pin} but the archetype presented is ${addr} — an instance derives from an EXACT base (§4.3); re-bless by moving the pin deliberately'
		}
	}
	ix := xap_inst_index(arch)
	// ── validate every refinement against the contract, collecting ops ──
	for rn in xap_gc_children(inst, 'rename') {
		tn := el_attr_str(rn, 'noun')
		tv := el_attr_str(rn, 'verb')
		tf := el_attr_str(rn, 'field')
		mut axes := 0
		if tn != '' { axes++ }
		if tv != '' { axes++ }
		if tf != '' { axes++ }
		if axes != 1 {
			plan.findings << xap_inst_refusal(xap_err_instance_invalid, 'rename',
				'E_XAP_INSTANCE_INVALID: [rename] takes exactly one of noun=/field=/verb= (§4.3)')
			continue
		}
		// A [rename] carrying no presentation attribute changes nothing:
		// xap_inst_presentation only ever writes label=/doc=/summary=, and it
		// skips an empty value, so such a rename is a no-op on any member.
		redundant := el_attr_str(rn, 'label') == '' && el_attr_str(rn, 'doc') == ''
			&& el_attr_str(rn, 'summary') == ''
		if tn != '' {
			if tn !in ix.noun_fields {
				plan.findings << xap_inst_refusal(xap_err_archetype_repurpose, 'rename noun=${tn}',
					'E_XAP_ARCHETYPE_REPURPOSE: [rename noun=${tn}] names no noun of the archetype — a refinement of nothing is a new meaning wearing a familiar shape (§4.3)')
				continue
			}
			plan.rn_noun[tn] = rn
			plan.findings << xap_inst_ok(redundant, 'rename noun=${tn}',
				'noun "${tn}" carries the binding\'s presentation')
		}
		if tv != '' {
			if tv !in ix.verbs {
				plan.findings << xap_inst_refusal(xap_err_archetype_repurpose, 'rename verb=${tv}',
					'E_XAP_ARCHETYPE_REPURPOSE: [rename verb=${tv}] names no verb of the archetype (§4.3)')
				continue
			}
			plan.rn_verb[tv] = rn
			plan.findings << xap_inst_ok(redundant, 'rename verb=${tv}',
				'verb "${tv}" carries the binding\'s presentation')
		}
		if tf != '' {
			parts := tf.split('/')
			if parts.len != 2 || parts[0] !in ix.noun_fields || parts[1] !in ix.noun_fields[parts[0]] {
				plan.findings << xap_inst_refusal(xap_err_archetype_repurpose, 'rename field=${tf}',
					'E_XAP_ARCHETYPE_REPURPOSE: [rename field=${tf}] names no field of the archetype (§4.3)')
				continue
			}
			plan.rn_field[tf] = rn
			plan.findings << xap_inst_ok(redundant, 'rename field=${tf}',
				'field "${tf}" carries the binding\'s presentation')
		}
	}
	for ad in xap_gc_children(inst, 'add') {
		if fe := xap_gc_child(ad, 'field') {
			on := el_attr_str(ad, 'on')
			if on == '' || on !in ix.noun_fields {
				plan.findings << xap_inst_refusal(xap_err_archetype_repurpose, 'add on=${on} [field]',
					'E_XAP_ARCHETYPE_REPURPOSE: [add [field …]] must extend an archetype noun via on= — "${on}" names none (§4.3)')
				continue
			}
			fname := el_attr_str(fe, 'name')
			if fname in ix.noun_fields[on] {
				plan.findings << xap_inst_refusal(xap_err_archetype_repurpose, 'add on=${on} [field name=${fname}]',
					'E_XAP_ARCHETYPE_REPURPOSE: field "${on}/${fname}" is inherited — an [add] may not give an inherited name a different meaning (§4.3)')
				continue
			}
			mut cur := plan.add_fields[on] or { []cx.Element{} }
			cur << fe
			plan.add_fields[on] = cur
			plan.findings << xap_inst_ok(false, 'add on=${on} [field name=${fname}]',
				'field "${on}/${fname}" is new to the derived feature')
		}
		// §4.5 (#1285, RULED: VG-1) — [add on=NOUN [views …]]: a binding may
		// declare what the clauses may do over an inherited noun; each child must
		// name a field the noun declares (inherited or added in this binding).
		if vw := xap_gc_child(ad, 'views') {
			on := el_attr_str(ad, 'on')
			if on == '' || on !in ix.noun_fields {
				plan.findings << xap_inst_refusal(xap_err_archetype_repurpose, 'add on=${on} [views]',
					'E_XAP_ARCHETYPE_REPURPOSE: [add [views …]] must extend an archetype noun via on= — "${on}" names none (§4.3/§4.5)')
				continue
			}
			mut known := ix.noun_fields[on].clone()
			for fe in plan.add_fields[on] or { []cx.Element{} } {
				known << el_attr_str(fe, 'name')
			}
			for ch in vw.items {
				if !ch.is_element() {
					continue
				}
				fld := el_attr_str(*ch.element(), 'field')
				if fld !in known {
					plan.findings << xap_inst_refusal(xap_err_archetype_repurpose,
						'add on=${on} [views [${ch.element().name} field=${fld}]]',
						'E_XAP_ARCHETYPE_REPURPOSE: [add [views [${ch.element().name} field=${fld}]]] on "${on}" names a field the archetype does not declare (§4.3/§4.5)')
					continue
				}
				mut cur := plan.add_views[on] or { []cx.Node{} }
				cur << ch
				plan.add_views[on] = cur
				plan.findings << xap_inst_ok(false, 'add on=${on} [views [${ch.element().name} field=${fld}]]',
					'the clause may read "${on}/${fld}"')
			}
		}
		if ve := xap_gc_child(ad, 'verb') {
			vname := el_attr_str(ve, 'name')
			if vname in ix.verbs {
				plan.findings << xap_inst_refusal(xap_err_archetype_repurpose, 'add [verb name=${vname}]',
					'E_XAP_ARCHETYPE_REPURPOSE: verb "${vname}" is inherited — an [add] may not repurpose it (§4.3)')
				continue
			}
			plan.add_verbs << ve
			plan.findings << xap_inst_ok(false, 'add [verb name=${vname}]',
				'verb "${vname}" is new to the derived feature')
		}
		if re_ := xap_gc_child(ad, 'rule') {
			rname := el_attr_str(re_, 'name')
			if rname in ix.rules {
				plan.findings << xap_inst_refusal(xap_err_archetype_repurpose, 'add [rule name=${rname}]',
					'E_XAP_ARCHETYPE_REPURPOSE: rule "${rname}" is inherited — an [add] may not repurpose it (§4.3)')
				continue
			}
			plan.add_rules << re_
			plan.findings << xap_inst_ok(false, 'add [rule name=${rname}]',
				'rule "${rname}" is new to the derived feature')
		}
	}
	for tg in xap_gc_children(inst, 'tighten') {
		tv := el_attr_str(tg, 'verb')
		if tv !in ix.verbs {
			plan.findings << xap_inst_refusal(xap_err_archetype_repurpose, 'tighten verb=${tv}',
				'E_XAP_ARCHETYPE_REPURPOSE: [tighten verb=${tv}] names no verb of the archetype (§4.3)')
			continue
		}
		av := ix.verbs[tv] or { cx.Element{} }
		ne := el_attr_str(tg, 'effect')
		if ne != '' && xap_gc_effect_rank(ne) < xap_gc_effect_rank(el_attr_str(av, 'effect')) {
			plan.findings << xap_inst_refusal(xap_err_archetype_loosen, 'tighten verb=${tv} effect=${ne}',
				'E_XAP_ARCHETYPE_LOOSEN: verb "${tv}" effect ${el_attr_str(av, 'effect')} → ${ne} widens — a derivation must not weaken what it derives from (§4.3)')
			continue
		}
		nsc := el_attr_str(tg, 'scope')
		asc := el_attr_str(av, 'scope')
		if nsc != '' && asc != '' && xap_gc_scope_rank(nsc) < xap_gc_scope_rank(asc) {
			plan.findings << xap_inst_refusal(xap_err_archetype_loosen, 'tighten verb=${tv} scope=${nsc}',
				'E_XAP_ARCHETYPE_LOOSEN: verb "${tv}" scope ${asc} → ${nsc} widens (§4.3)')
			continue
		}
		ncq := el_attr_str(tg, 'consequence')
		acq := el_attr_str(av, 'consequence')
		if ncq != '' && acq != '' && xap_gc_cons_rank(ncq) < xap_gc_cons_rank(acq) {
			plan.findings << xap_inst_refusal(xap_err_archetype_loosen, 'tighten verb=${tv} consequence=${ncq}',
				'E_XAP_ARCHETYPE_LOOSEN: verb "${tv}" consequence ${acq} → ${ncq} widens (§4.3)')
			continue
		}
		plan.tightens[tv] = tg
		// REDUNDANT is exactly rank EQUALITY, because the refusal above is
		// strict (`<`): a tighten whose every named axis already holds at the
		// archetype's floor passes the gate and writes the identical value back
		// (§4.3). That is the case a vendor v2 creates when it makes a tenant's
		// tighten the new floor — the shape `xap-compose-132` pins as legal —
		// and it is the one a re-bless can drop from the binding. A tighten
		// naming NO axis is the same answer for the trivial reason.
		named := (ne != '') || (nsc != '') || (ncq != '')
		moves := (ne != '' && xap_gc_effect_rank(ne) > xap_gc_effect_rank(el_attr_str(av, 'effect')))
			|| (nsc != '' && xap_gc_scope_rank(nsc) > xap_gc_scope_rank(asc))
			|| (ncq != '' && xap_gc_cons_rank(ncq) > xap_gc_cons_rank(acq))
		plan.findings << xap_inst_ok(!moves, 'tighten verb=${tv}', if named {
			'verb "${tv}" is narrowed by the binding'
		} else {
			'the tighten names no axis'
		})
	}
	if sel := xap_gc_child(inst, 'select') {
		for kid in sel.items {
			if kid.is_element() && kid.element().name in ['offer', 'not-offered'] {
				sv := el_attr_str(kid.element(), 'verb')
				if sv !in ix.verbs && !plan.add_verbs.any(el_attr_str(it, 'name') == sv) {
					plan.findings << xap_inst_refusal(xap_err_archetype_repurpose,
						'select [${kid.element().name} verb=${sv}]',
						'E_XAP_ARCHETYPE_REPURPOSE: [select] names verb "${sv}", which the instance does not have (§4.3)')
					continue
				}
				// §4.3a (RULED: AD-1) — the vocabulary is
				// `not-offered`-WITH-WHY, and instance.cxs marks why= [req].
				// Caught here rather than at compose so the refusal points at
				// the binding, which is the document that can fix it.
				if kid.element().name == 'not-offered' && el_attr_str(kid.element(), 'why') == '' {
					plan.findings << xap_inst_refusal(xap_err_instance_invalid,
						'select [not-offered verb=${sv}]',
						'E_XAP_INSTANCE_INVALID: [not-offered verb="${sv}"] requires why= — an unreasoned absence does not account for its verb (§4.3a)')
					continue
				}
				plan.findings << xap_inst_ok(false, 'select [${kid.element().name} verb=${sv}]',
					'the binding decides whether "${sv}" is offered')
			}
		}
		plan.selection = cx.Element{
			name:  'selection'
			items: sel.items
		}
		plan.has_selection = true
	}
	// ── the one fork between the two faces ──
	refused := plan.refused()
	if !enforcing {
		return xap_inst_preflight_report(iname, pin, addr, plan)
	}
	if refused.len > 0 {
		// TOTAL, and byte-compatible with every fixture: the first refusal's
		// code and sentence are what this verb has always raised (a binding
		// with one violation reads identically), and the further refusals are
		// NAMED rather than dropped, which is what `compose` already does for
		// W1–W15. The structured form of the same list is the report face.
		mut msg := refused[0].detail
		if refused.len > 1 {
			mut rest := []string{}
			for f in refused[1..] {
				rest << '${f.at} (${f.code})'
			}
			msg += ' — and ${rest.len} further refusal${if rest.len == 1 { '' } else { 's' }}: ' +
				rest.join('; ') + ' — [\$xap:instantiate-preflight] reports all of them per refinement'
		}
		return mk_err(refused[0].code, msg)
	}
	// ── build the effective document ──
	// The build phase reads the plan's operations under their original names:
	// the validation phase moved into `plan` so the report face can exist, and
	// the builder below is byte-for-byte the code that produced every green
	// instantiate fixture.
	rn_noun := plan.rn_noun.clone()
	rn_verb := plan.rn_verb.clone()
	rn_field := plan.rn_field.clone()
	add_fields := plan.add_fields.clone()
	add_views := plan.add_views.clone()
	add_verbs := plan.add_verbs.clone()
	mut add_rules := plan.add_rules.clone()
	tightens := plan.tightens.clone()
	selection := plan.selection
	has_selection := plan.has_selection
	bind_addr := store.store_doc_hash(cx.mk_element(inst)) or {
		return mk_err(xap_err_instance_invalid, 'E_XAP_INSTANCE_INVALID: binding hash failed: ${err.msg()}')
	}
	aname := el_attr_str(arch, 'name')
	mut eff := arch
	eff = xap_elem_set_attr(eff, 'name', iname)
	iver := el_attr_str(inst, 'version')
	if iver != '' {
		eff = xap_elem_set_attr(eff, 'version', iver)
	}
	mut items := []cx.Node{}
	for kid in eff.items {
		if !(kid.is_element()) {
			items << kid
			continue
		}
		ke := kid.element()
		match ke.name {
			'nouns' {
				mut nitems := []cx.Node{}
				for n0 in ke.items {
					if !(n0.is_element() && n0.element().name == 'noun') {
						nitems << n0
						continue
					}
					mut ne2 := *n0.element()
					nn := el_attr_str(ne2, 'name')
					if rn := rn_noun[nn] {
						ne2 = xap_inst_presentation(ne2, rn)
					}
					mut kids := []cx.Node{}
					for fk in ne2.items {
						if fk.is_element() && fk.element().name == 'field' {
							key := '${nn}/${el_attr_str(fk.element(), 'name')}'
							if rn := rn_field[key] {
								kids << cx.mk_element(xap_inst_presentation(fk.element(), rn))
								continue
							}
						}
						if fk.is_element() && fk.element().name == 'from' {
							// §4.3 — [from …] self-references follow the rename
							mut fitems := []cx.Node{}
							for fi in fk.element().items {
								fitems << xap_str(xap_inst_requalify(xap_arg_name(fi), aname, iname))
							}
							kids << mk_elem('from', [], fitems)
							continue
						}
						kids << fk
					}
					for fe in add_fields[nn] or { []cx.Element{} } {
						kids << cx.mk_element(fe)
					}
					// §4.5 — added [views] children merge into the noun's existing
					// [views] (or open one); the inherited declaration is kept.
					if extra := add_views[nn] {
						mut merged := false
						for ki, k in kids {
							if k.is_element() && k.element().name == 'views' {
								mut ve2 := *k.element()
								mut vk := ve2.items.clone()
								vk << extra
								ve2.items = vk
								kids[ki] = cx.mk_element(ve2)
								merged = true
							}
						}
						if !merged {
							kids << mk_elem('views', [], extra)
						}
					}
					ne2.items = kids
					nitems << cx.mk_element(ne2)
				}
				items << mk_elem('nouns', ke.attrs, nitems)
			}
			'verbs' {
				mut vitems := []cx.Node{}
				for v0 in ke.items {
					if !(v0.is_element() && v0.element().name == 'verb') {
						vitems << v0
						continue
					}
					mut ve2 := *v0.element()
					vn := el_attr_str(ve2, 'name')
					if rn := rn_verb[vn] {
						ve2 = xap_inst_presentation(ve2, rn)
					}
					if tg := tightens[vn] {
						for k in ['effect', 'scope', 'consequence'] {
							nv := el_attr_str(tg, k)
							if nv != '' {
								ve2 = xap_elem_set_attr(ve2, k, nv)
							}
						}
					}
					// §4.3 — [constituents …] self-references follow the rename
					mut vkids := []cx.Node{}
					for vk in ve2.items {
						if vk.is_element() && vk.element().name == 'constituents' {
							raw := xap_gc_text_item(vk.element())
							mut cs := []string{}
							for c0 in xap_gc_split_names(raw) {
								cs << xap_inst_requalify(c0, aname, iname)
							}
							vkids << mk_elem('constituents', [], [xap_str(cs.join(' '))])
							continue
						}
						vkids << vk
					}
					ve2.items = vkids
					vitems << cx.mk_element(ve2)
				}
				for ve in add_verbs {
					vitems << cx.mk_element(ve)
				}
				items << mk_elem('verbs', ke.attrs, vitems)
			}
			'rules' {
				mut ritems := []cx.Node{}
				for r0 in ke.items {
					if r0.is_element() && r0.element().name == 'rule' {
						// §4.3 — structured rule targets follow the rename
						mut re2 := *r0.element()
						for k in ['verb', 'after', 'requires'] {
							v0 := el_attr_str(re2, k)
							if v0 != '' {
								re2 = xap_elem_set_attr(re2, k, xap_inst_requalify(v0, aname, iname))
							}
						}
						ritems << cx.mk_element(re2)
						continue
					}
					ritems << r0
				}
				for re_ in add_rules {
					ritems << cx.mk_element(re_)
				}
				add_rules = []cx.Element{}
				items << mk_elem('rules', ke.attrs, ritems)
			}
			else {
				items << kid
			}
		}
	}
	// an archetype with no [rules] still accepts added rules
	if add_rules.len > 0 {
		mut ritems := []cx.Node{}
		for re_ in add_rules {
			ritems << cx.mk_element(re_)
		}
		items << mk_elem('rules', [], ritems)
	}
	if has_selection {
		items << cx.mk_element(selection)
	}
	items << mk_elem('instantiated-from', [mk_attr('archetype', addr),
		mk_attr('binding', bind_addr)], [])
	eff.items = items
	return cx.mk_element(eff)
}

// xap_inst_preflight_report renders the report face's answer (#1255,
// RULED: 1255-a). `ok=` follows the agreement law exactly — it is false iff
// `[$xap:instantiate]` would raise on the same two documents — and the children
// are one `[refinement]` per refinement in binding order, so a vendor reads
// down the list in the order they wrote it.
//
// The vocabulary follows `compose-report`'s (`code=` `at=` `detail=`, one child
// element name per kind) rather than inventing a second reporting shape for one
// grammar plane. `status=` is the one addition the three ruled classes need.
fn xap_inst_preflight_report(iname string, pin string, addr string, plan XapInstPlan) cx.Node {
	mut items := []cx.Node{}
	for f in plan.findings {
		mut attrs := [mk_attr('status', f.status)]
		if f.code != '' {
			attrs << mk_attr('code', f.code)
		}
		attrs << mk_attr('at', f.at)
		attrs << mk_attr('detail', f.detail)
		items << mk_elem('refinement', attrs, [])
	}
	return mk_elem('instantiate-preflight', [xap_attr_bool('ok', plan.refused().len == 0),
		mk_attr('instance', iname), mk_attr('of', pin), mk_attr('archetype', addr)], items)
}

fn xap_grammar_hash_builtin(args []cx.Node) ?cx.Node {
	if args.len < 1 {
		return mk_err(xap_err_arg_invalid, 'E_XAP: grammar-hash expects (grammar)')
	}
	g := xap_gc_grammar_arg(args[0]) or {
		return mk_err(xap_err_arg_invalid, 'E_XAP: grammar-hash expects a composed [grammar …]')
	}
	h := store.store_doc_hash(cx.mk_element(xap_grammar_sans_governance(g))) or {
		return mk_err(xap_err_arg_invalid, 'E_XAP: grammar-hash failed: ${err.msg()}')
	}
	return xap_str(h)
}

// ── bundled module source (the public cx-xap surface) ────────────────────────
// stdlib/xap.cx is embedded as stdlib_src_xap in Ring-1 stdlib_bundle.v
// with the other bundle sources (relocated at I3 seam H).

// ── the fold keyed by what the grammar declares (cx-private#1814; RULED: STREAM-1, GAPS-1) ──

// xap_gc_noun_named finds a noun of the composed grammar by its BARE name —
// the `/<noun>` route segment — or none.
fn xap_gc_noun_named(g cx.Element, bare string) ?cx.Element {
	if bare == '' {
		return none
	}
	ns := xap_gc_child(g, 'nouns') or { return none }
	for ne in xap_gc_children(ns, 'noun') {
		if el_attr_str(ne, 'name').all_after_last('/') == bare {
			return ne
		}
	}
	return none
}

// xap_noun_route keeps a commit on the route of the noun its verb WRITES
// (xap_grammar_composition.md §4.9 item 2, gap-035). A component claims the
// verbs its `emits` names and folds them under its bind, which is right while
// that bind IS the written noun's route — or names no noun at all (a feature's
// slice, a component wearing its own name, #1264). When the bind names ANOTHER
// noun of the grammar — one component registered for a feature with two
// nouns — a verb that `[writes decision]` was appended to `/request`, and
// `/decision` answered nothing: the reader of the noun got nothing, and the
// reader of the other noun got its rows mixed in. The route is then the
// written noun's own `/<noun>`, the convention a component-less grammar
// runtime and a derived noun already use. Every reader of the route — the
// fold, the emit's axis stamp, a law's `$row` — goes through here, so the
// row a rule reads and the row the fold writes are the same.
fn xap_noun_route(rt &XapRuntime, vname string, bind string) string {
	if !rt.has_grammar || bind == '' || vname == '' {
		return bind
	}
	writes := xap_gc_verb_writes(rt.grammar, vname)
	if writes.len == 0 {
		return bind
	}
	noun := writes[0].all_after_last('/')
	root := xap_bind_root(bind)
	if root == noun {
		return bind
	}
	if _ := xap_gc_noun_named(rt.grammar, root) {
		return '/' + noun
	}
	return bind
}

// xap_merge_by_identity answers a noun's slice as ONE current record per
// declared identity (gap-026; §4.8's `identity=`, §4.9a item 4's "as the
// state fold produces it"): records sharing the identity field's value merge
// into the first one's position, later records winning field by field —
// exactly the merge a law's `$row` already reads (xap_row_for), so a read of
// the state and a rule over it see one record, not the commit history. A
// record that carries no identity value, or a noun that declares no identity,
// is kept as it is.
fn xap_merge_by_identity(rt &XapRuntime, path string, entries []cx.Node) []cx.Node {
	if !rt.has_grammar || entries.len < 2 {
		return entries
	}
	ne := xap_gc_noun_named(rt.grammar, xap_bind_root(path)) or { return entries }
	ident := el_attr_str(ne, 'identity')
	if ident == '' {
		return entries
	}
	mut out := []cx.Node{}
	mut at := map[string]int{}
	for rec in entries {
		if !rec.is_map_node() {
			out << rec
			continue
		}
		idv := map_get_node(rec, ident) or {
			out << rec
			continue
		}
		key := xap_arg_name(idv)
		if i := at[key] {
			out[i] = xap_merge_fields(out[i], rec)
			continue
		}
		at[key] = out.len
		out << rec
	}
	return out
}

// ── governance under [$xap:run] (gap-027, cx-private#1814; RULED: STREAM-1, GAPS-1) ──

// xap_gc_governance_attachment carries the features' [governance] grants onto
// the composed grammar as ONE attachment (xap_grammar_composition.md §1:
// "governance grants are attached to a grammar … carried through composition
// unchanged", §6): `[governance features='<governed features>' [grant
// verb='<feature>/<verb>' to=<role>] …]`, each verb qualified by the feature
// that declared it and the rows in canonical order, so the attachment is a
// function of the feature set like every other part of the projection. It is
// an attachment, not a component: [$xap:grammar-hash] hashes the grammar
// without it. None when no feature declares a [governance] block — a
// governance-free composition is byte-for-byte what it was.
fn xap_gc_governance_attachment(feats []XapGFeature) ?cx.Node {
	mut governed := []string{}
	mut rows := []string{}
	mut grants := map[string]cx.Node{}
	for f in feats {
		if !f.doc.is_element() {
			continue
		}
		gov := xap_gc_child(f.doc.element(), 'governance') or { continue }
		if f.name !in governed {
			governed << f.name
		}
		for g in xap_gc_children(gov, 'grant') {
			v := el_attr_str(g, 'verb')
			to := el_attr_str(g, 'to')
			if v == '' || to == '' {
				continue
			}
			qv := if v.contains('/') { v } else { '${f.name}/${v}' }
			key := '${qv}\x00${to}'
			if key in grants {
				continue
			}
			rows << key
			grants[key] = mk_elem('grant', [mk_attr('verb', qv), mk_attr('to', to)], [])
		}
	}
	if governed.len == 0 {
		return none
	}
	governed.sort()
	rows.sort()
	mut items := []cx.Node{}
	for k in rows {
		items << grants[k] or { continue }
	}
	return mk_elem('governance', [mk_attr('features', governed.join(' '))], items)
}

// xap_grammar_governed reports whether a composed grammar carries the
// governance attachment.
fn xap_grammar_governed(g cx.Element) bool {
	if _ := xap_gc_child(g, 'governance') {
		return true
	}
	return false
}

// xap_grammar_sans_governance is the grammar a hash reads: the attachment
// removed (§1 — governance is attached to a grammar, not a component of it).
fn xap_grammar_sans_governance(g cx.Element) cx.Element {
	mut items := []cx.Node{}
	for it in g.items {
		if it.is_element() && it.element().name == 'governance' {
			continue
		}
		items << it
	}
	return cx.Element{
		name:  g.name
		attrs: g.attrs
		items: items
	}
}

// xap_principal_key spells an actor as the roles map keys it: a bare id is a
// principal (xap_actor_kind's reading), so `alice` and `principal:alice` are
// one principal.
fn xap_principal_key(actor string) string {
	if actor.contains(':') {
		return actor
	}
	return 'principal:' + actor
}

// xap_parse_run_roles reads `[$xap:run {roles: …}]`: a map from a role name to
// the principal id (a string) or ids (a sequence of strings) holding it.
// Anything else refuses at run assembly — a roles binding read wrongly would
// be a grant handed out or withheld silently.
// the grant_roles key `:authenticated` binds under — no principal key starts
// with a colon, so it collides with none.
const xap_roles_any_principal = ':authenticated'

fn xap_parse_run_roles(rv cx.Node) !map[string][]string {
	if !rv.is_map_node() {
		return error('takes a map of role → principal id or ids, :anonymous or :authenticated, e.g. {operator: ("principal:alice"), member: :authenticated}')
	}
	mut out := map[string][]string{}
	for e in rv.map_node().entries() {
		role := e.key_str()
		if role == '' {
			return error('a role name is empty')
		}
		mut vals := []cx.Node{}
		if e.value.is_element() && e.value.element().name == code.seq_marker_name {
			vals = e.value.element().items.clone()
		} else {
			vals << e.value
		}
		for v in vals {
			// `:authenticated` (the atom) holds the role for EVERY principal
			// actor — whoever the program authenticated and names as the
			// actor, never the anonymous one (cx-platform-xap#18: a member who
			// signs up at runtime has an id no assembly-time map can list).
			// It is the direct lane's spelling of a deployment role
			// `authority=self`, as `:anonymous` is of `authority=none`.
			if v.is_scalar_node() && v.scalar_node().data_type == .atom_type
				&& xap_arg_name(v).trim_left(':') == 'authenticated' {
				mut rp := out[xap_roles_any_principal] or { []string{} }
				if role !in rp {
					rp << role
				}
				out[xap_roles_any_principal] = rp
				continue
			}
			// `:anonymous` (the atom) is the one holder that is not a principal:
			// it binds the role to the ANONYMOUS actor — an emit with no actor,
			// the localhost dev-floor bridge's — explicitly, never by default.
			if v.is_scalar_node() && v.scalar_node().data_type == .atom_type
				&& xap_arg_name(v).trim_left(':') == 'anonymous' {
				mut ra := out[''] or { []string{} }
				if role !in ra {
					ra << role
				}
				out[''] = ra
				continue
			}
			if !v.is_scalar_node() && !v.is_text_node() {
				return error('role "${role}" names a holder that is not a principal id string')
			}
			id := xap_arg_name(v)
			if id == '' {
				return error('role "${role}" names an empty principal id')
			}
			k := xap_principal_key(id)
			mut rs := out[k] or { []string{} }
			if role !in rs {
				rs << role
			}
			out[k] = rs
		}
	}
	return out
}

// xap_grant_refusal is the governance half of the PEP under the direct
// `[$xap:run]` lane (gap-027): a verb of a GOVERNED feature — one whose
// document declares a [governance] block, so its grants are in the grammar's
// attachment — is admitted for a principal (or an anonymous) actor only when a
// grant names it `to=any` or to a role `roles:` binds that principal to. A
// verb of an ungoverned feature keeps the principal's inherent authority
// (N-TRUST-1), and an agent keeps the dial path (xap_pep_admits) — which runs
// first. Before this, under `[$xap:run]` every principal and the anonymous
// actor were admitted for every verb whatever the grammar's grants said; the
// grants bound only under `[$xap:host]`'s govern step. None when admitted.
fn xap_grant_refusal(rt &XapRuntime, actor string, gname string) ?cx.Node {
	if !rt.enforce_grants || xap_actor_kind(actor) != 'principal' {
		return none
	}
	gov := xap_gc_child(rt.grammar, 'governance') or { return none }
	feat := gname.all_before('/')
	if feat !in xap_gc_split_names(el_attr_str(gov, 'features')) {
		return none
	}
	mut granted := []string{}
	for g in xap_gc_children(gov, 'grant') {
		if el_attr_str(g, 'verb') != gname {
			continue
		}
		to := el_attr_str(g, 'to')
		if to == 'any' {
			return none
		}
		if to !in granted {
			granted << to
		}
	}
	key := if actor == '' { '' } else { xap_principal_key(actor) }
	for r in rt.grant_roles[key] or { []string{} } {
		if r in granted {
			return none
		}
	}
	if actor != '' {
		for r in rt.grant_roles[xap_roles_any_principal] or { []string{} } {
			if r in granted {
				return none
			}
		}
	}
	who := if actor == '' { 'an anonymous emit' } else { 'actor "${actor}"' }
	to_s := if granted.len == 0 { 'no role — the feature declares governance and grants this verb to nobody' } else { 'role ' + granted.join(', ') }
	return mk_err(xap_err_unauthorized, 'E_XAP_UNAUTHORIZED: ' + who + ' holds no role granted "' + gname + '" (granted to: ' + to_s + ') — the composed grammar\'s governance binds under [$xap:run]; bind principals to roles with {roles: …} (xap.md §4.2)')
}

// xap_state_acts is `[$xap:state $rt PATH {acts: true}]` (cx-private#1290;
// RULED: INT-13 letter (a), STREAM-1): the slice's ACT HISTORY — one
// `[act verb='<qualified verb>' seq=N RECORD]` per committed record, in log
// order, the record exactly as the fold holds it and NOT merged by identity
// (xap.md §4.3's one-record-per-identity read answers the current state; this
// answers how it got there). A record carries only its declared fields and the
// actor, so the verb and the commit position are kept beside it and read here.
// `at-seq` cuts the history at a journal point as it cuts the state; a
// compaction summary, which has no commit of its own, leads as
// `[act summary=true RECORD]`, and records a checkpoint restored (§3.1.1),
// whose commits the checkpoint does not carry, as `[act checkpoint=true
// RECORD]`. `valid-at` engages the correction collapse over
// what is CURRENTLY true, which a commit history is not, and refuses here.
fn xap_state_acts(rt &XapRuntime, path string, opts cx.Node) cx.Node {
	if _ := map_get_node(opts, 'valid-at') {
		return mk_err(xap_err_arg_invalid, 'E_XAP: state {acts: true} reads the commit history, and valid-at projects what is currently true — read the state without acts: for a valid-at view (xap.md §3.3)')
	}
	mut has_cut := false
	mut at_seq := u64(0)
	if sv := map_get_node(opts, 'at-seq') {
		has_cut = true
		at_seq = xap_arg_name(sv).u64()
	}
	entries := xap_slice_view(rt, path)
	details := rt.state[path] or { []cx.Node{} }
	seqs := rt.state_seq[path] or { []u64{} }
	verbs := rt.state_verb[path] or { []string{} }
	// The view is [summary?] + details; the details' bookkeeping (seq, verb)
	// covers their TAIL — records a §3.1.1 checkpoint restored carry no commit
	// of this process, so they lead the details with none.
	summary_lead := entries.len - details.len
	ckpt_lead := if details.len > verbs.len { details.len - verbs.len } else { 0 }
	mut out := []cx.Node{}
	for i, rec in entries {
		if i < summary_lead {
			out << mk_elem('act', [mk_attr('summary', 'true')], [rec])
			continue
		}
		if i < summary_lead + ckpt_lead {
			out << mk_elem('act', [mk_attr('checkpoint', 'true')], [rec])
			continue
		}
		k := i - summary_lead - ckpt_lead
		seq := if k < seqs.len { seqs[k] } else { u64(0) }
		if has_cut && seq > at_seq {
			continue
		}
		verb := if k < verbs.len { verbs[k] } else { '' }
		out << mk_elem('act', [mk_attr('verb', verb), mk_attr('seq', seq.str())], [rec])
	}
	if out.len == 0 {
		return store.jrn_empty()
	}
	return store.jrn_seq(out)
}
