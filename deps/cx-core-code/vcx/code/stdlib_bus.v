@[has_globals]
module code

import cx

// stdlib_bus.v — native primitives for the `cx-stdlib/bus` in-process
// publish/subscribe module (spec/03-approved/stdlib/bus.md, band
// CXER4650–4699).
//
// The module's `[?def]` bodies (stdlib_src_bus in stdlib_bundle.v) forward
// to the `bus-*` primitives dispatched here. A `[bus]` owns an ordered,
// MUTABLE subscription list and a FIFO cascade queue — neither expressible
// as an immutable pure CX value — so each bus is a heap `BusState`
// registered in a process-global registry and referenced by an integer
// handle carried on the returned `[bus handle=N state=… …]` element. A
// `[subscription handle=N id=… …]` likewise carries its bus handle + id.
//
// CAPABILITY: bus introduces NO capability and gates nothing (§5). `bus` /
// `close` / `on` / `off` and all introspection are capability-free; `emit`
// itself reaches no OS resource (§2.3) — any effect is the HANDLER's own,
// gated at the handler's own effect point (a granted `[$store:put]` inside
// a handler succeeds; a denial surfaces as the handler's CXER0271, never a
// bus code). So no `bus-*` prim is in capability_gated_prims(); `bus-emit`
// is impure (it may invoke effectful handlers) and is therefore listed in
// effect_alignment.v::impure_without_capability_exceptions().
//
// THE ONE GUARANTEE (§4): dispatch is synchronous, deterministic, ordered
// — for a single message, matching subscribers fire in descending priority,
// ties by ascending registration order (§4.1) — with a re-entrant FIFO
// emission queue drained before the outer `emit` returns (§4.2), bounded by
// max-cascade-depth / max-cascade-events (§4.4). There is NO async mode
// (N-BUS-1): `emit sync=false` → CXER4665.
//
// emit needs the evaluator env to invoke handler closures, so it dispatches
// through bus_stdlib_builtin_env (wired in eval.v::dispatch_call_l, tried
// before the env-free chain). Every OTHER bus primitive (construction,
// subscribe, unsubscribe, introspection) is env-free and handled by
// bus_stdlib_builtin in the stdlib_dispatch.v chain.

// ── error codes (§8) ─────────────────────────────────────────────────

const bus_err_arg_invalid = 'cx-err:CXER4660' // E_BUS_ARG_INVALID
const bus_err_handle_race = 'cx-err:CXER4661' // E_BUS_HANDLE_RACE
const bus_err_duplicate_id = 'cx-err:CXER4662' // E_BUS_DUPLICATE_ID
const bus_err_cascade_limit = 'cx-err:CXER4663' // E_BUS_CASCADE_LIMIT
const bus_err_handle_closed = 'cx-err:CXER4664' // E_BUS_HANDLE_CLOSED
const bus_err_async_unsupported = 'cx-err:CXER4665' // E_BUS_ASYNC_UNSUPPORTED

// ── pattern model (§2.2) ─────────────────────────────────────────────

pub enum BusPatternKind {
	atom    // a topic atom; trailing `.*` is a prefix-glob
	head    // a string head-name
	pred    // a callable boolean predicate over the message tree
	all     // the WHOLE stream — no filter (the engine marker below)
}

// bus_pattern_all_marker is the engine's spelling of "no filter at all".
//
// It is NOT a fourth authorable pattern form: `bus.md` §2.2 still enumerates
// the three forms a caller writes (topic atom incl. terminal-`.*` glob, head
// name, predicate fn) and still says glob and predicate are the only
// wildcards. `__cx_`-prefixed heads are reserved ENGINE markers — the same
// reservation `__cx_seq__` / `__cx_arr__` ride — and this one is produced by
// exactly one caller: the xap source pump, for a §3.1.2 binding that declares
// no `pattern`, which xap.md gives "the whole stream". Every entry of a stream
// is not expressible in the authorable vocabulary, so the engine carries it as
// a marker rather than as a wildcard nobody can write. It travels over the XSP
// wire as itself, so a served subscription compiles it here too.
const bus_pattern_all_marker = '__cx_fabric_all__'

// bus_pattern_all builds that marker node.
pub fn bus_pattern_all() cx.Node {
	return cx.mk_element(cx.Element{
		name: bus_pattern_all_marker
	})
}

// BusPattern is the compiled form of one of the three §2.2 pattern forms.
pub struct BusPattern {
pub mut:
	kind   BusPatternKind
	// atom: the topic atom name (no leading `:`); `glob` when it ended `.*`
	// (then `text` is the prefix without the trailing `.*`).
	text   string
	glob   bool
	// pred: the predicate function VALUE (a closure sentinel node).
	pred   cx.Node
}

// ── subscription + bus state ─────────────────────────────────────────

// BusQueued is one message awaiting dispatch in the §4.2 FIFO cascade
// queue, carried with the re-entrancy depth at which it was enqueued.
struct BusQueued {
	msg   cx.Node
	depth int
}

@[heap]
pub struct BusSub {
mut:
	id        string
	reg_index int  // registration order (insertion index)
	priority  i64
	once      bool
	active    bool
	pattern   BusPattern
	handler   cx.Node // a function VALUE (closure sentinel)
}

@[heap]
pub struct BusState {
mut:
	handle      int
	open        bool
	dispatching bool
	subs        []&BusSub
	next_sub    int
	on_fault    string // :isolate | :halt | :collect
	max_depth   int
	max_events  int
	// §4.2 re-entrant cascade queue. While `dispatching`, a nested
	// `[$bus:emit]` from inside a handler ENQUEUES here (with depth+1)
	// instead of host-recursing — the outer bus_emit drains it FIFO before
	// returning. `cur_depth` is the depth of the message currently firing.
	pending     []BusQueued
	cur_depth   int
	// §2.1 single owner: the thread that constructed the bus. Every on / off /
	// emit / introspection checks it (bus_get_open); another thread's use is
	// CXER4661 E_BUS_HANDLE_RACE (cx-core-code#13).
	owner       u64
	// §3.1 `topic-of`: the caller's override of the §2.2 topic derivation (an
	// arity-1 pure callable message→atom), read by bus_msg_topic
	// (cx-core-code#14). has_topic_of false = the builtin derivation.
	topic_of     cx.Node
	has_topic_of bool
}

// g_bus_reg holds every open bus keyed by integer handle. Process-global
// and impure — shared across all callers in the process (the proven
// stdlib_store.v form; @[has_globals] enables module-level state without
// the -enable-globals CLI flag).
__global (
	// cx-core-code#138: the locked table (handle_registry.v), allocated in code's init()
	// before any thread exists — `[par k]` workers register and look up BusStates concurrently.
	g_bus_reg &HandleRegistry
)

// bus_reg_init allocates this file's registry; called once from code's init().
fn bus_reg_init() {
	g_bus_reg = new_handle_registry()
}

fn bus_register(b &BusState) int {
	return g_bus_reg.add(voidptr(b))
}

fn bus_lookup(id int) ?&BusState {
	p := g_bus_reg.get(id)
	if p == unsafe { nil } {
		return none
	}
	return unsafe { &BusState(p) }
}

// ── value helpers ────────────────────────────────────────────────────

pub fn bus_str(s string) cx.Node {
	return cx.mk_string(s)
}

pub fn bus_atom(name string) cx.Node {
	return cx.mk_scalar(.atom_type, cx.sv_of(name))
}

fn bus_bool(b bool) cx.Node {
	return cx.mk_bool(b)
}

pub fn bus_int(i i64) cx.Node {
	return cx.mk_int(i)
}

pub fn bus_null() cx.Node {
	return cx.mk_null()
}

// bus_empty is the absence channel (§3.5 / code.md §9.1.2): the empty
// node-set, NOT `null` — a structural lookup that found nothing. KEEP
// distinct from bus_null (a successful unit return).
pub fn bus_empty() cx.Node {
	return cx.mk_element(cx.Element{
		name:  code.seq_marker_name
		items: []cx.Node{}
	})
}

pub fn bus_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  code.seq_marker_name
		items: items
	})
}

fn bus_err(err_code string, msg string) cx.Node {
	return mk_err(err_code, msg)
}

pub fn bus_attr(name string, value string) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(value)
	}
}

pub fn bus_attr_int(name string, value i64) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(value)
	}
}

fn bus_attr_atom(name string, atom_name string) cx.Attribute {
	mut a := cx.Attribute{
		name:  name
		value: cx.sv_of(atom_name)
	}
	a.set_data_type('atom')
	return a
}

pub fn bus_attr_bool(name string, value bool) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(value)
	}
}

// bus_atom_name reads an atom scalar's name (`:order.placed` → "order.placed").
fn bus_atom_name(n cx.Node) ?string {
	if n.is_scalar_node() {
		if n.scalar_kind() == cx.ScalarType.atom_type {
			v := n.scalar_node().value
			if v.is_string() {
				return v.string_value()
			}
		}
	}
	return none
}

// bus_plain_string reads a string-typed (NON-atom) scalar value.
pub fn bus_plain_string(n cx.Node) ?string {
	if n.is_scalar_node() {
		if n.scalar_kind() == cx.ScalarType.string_type {
			v := n.scalar_node().value
			if v.is_string() {
				return v.string_value()
			}
		}
	}
	return none
}

// bus_map_entries returns a map value's entries, or none if the node is not
// a map (so `if _ := bus_map_entries(n)` is the map shape test).
pub fn bus_map_entries(n cx.Node) ?[]cx.MapEntry {
	if n.is_map_node() {
		return n.map_entries()
	}
	return none
}

// bus_map_value returns the value node held under a map for the given key,
// or none when absent.
pub fn bus_map_value(m cx.Node, key string) ?cx.Node {
	return m.map_get(key)
}

// bus_handle_of reads the integer bus handle off a `[bus handle=N …]` or a
// `[subscription handle=N …]` element.
fn bus_handle_of(n cx.Node) ?int {
	if n.is_element() {
		for a in n.element().attrs {
			if a.name == 'handle' {
				return cx.scalar_value_str_public(a.value).int()
			}
		}
	}
	return none
}

// bus_sub_id_of reads the `id` attribute off a `[subscription id=… …]`
// element, or none for a non-subscription node.
fn bus_sub_id_of(n cx.Node) ?string {
	if n.is_element() {
		if n.element_head().name == 'subscription' {
			for a in n.element().attrs {
				if a.name == 'id' {
					return cx.scalar_value_str_public(a.value)
				}
			}
		}
	}
	return none
}

// bus_get_open resolves a bus argument to its live BusState. Returns the
// state + an ok flag; on failure the second return is the err node:
// CXER4660 for a non-bus arg / unknown handle, CXER4664 for a closed bus.
fn bus_get_open(arg cx.Node) (&BusState, cx.Node, bool) {
	id := bus_handle_of(arg) or {
		return unsafe { nil }, bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: not a [bus] handle'), false
	}
	b := bus_lookup(id) or {
		return unsafe { nil }, bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: unknown bus handle ${id}'), false
	}
	if !b.open {
		return unsafe { nil }, bus_err(bus_err_handle_closed, 'E_BUS_HANDLE_CLOSED: operation on a closed bus'), false
	}
	// §2.1: one owner per bus — a use from any other thread (an [?async]
	// body, a [?worker]) is the handle race, never a quiet delivery.
	if b.owner != cap_thread_id() {
		return unsafe { nil }, bus_err(bus_err_handle_race, 'E_BUS_HANDLE_RACE: a [bus] is single-owner (bus.md §2.1) — this use is not on the thread that constructed it'), false
	}
	return b, bus_null(), true
}

// BusTopic is a message's derived topic: `has` false when the message has
// none (a non-element; the builtin derivation's total answer otherwise).
struct BusTopic {
	has  bool
	text string
}

// bus_msg_topic is a message's topic ON THIS BUS: the §3.1 `topic-of`
// override when the bus was built with one, else the builtin §2.2
// derivation. The override is a message→atom function, so its fault is the
// emit's, never a quiet "no topic": a raise is returned as that err, and a
// non-atom answer is CXER4660 naming the answer's kind (an error must not
// vanish into a dispatch that delivered nothing).
fn bus_msg_topic(b &BusState, msg cx.Node, mut env MatchEnv) !BusTopic {
	if b.has_topic_of {
		r := apply_fn_value(b.topic_of, [msg], mut env)!
		if is_err_value(r) {
			return EvalError{
				code:    err_code_of(r)
				message: 'topic-of answered an err'
			}
		}
		name := bus_atom_name(r) or {
			return EvalError{
				code:    bus_err_arg_invalid
				message: 'E_BUS_ARG_INVALID: topic-of must answer an atom (bus.md §3.1)'
			}
		}
		return BusTopic{
			has:  true
			text: name
		}
	}
	if t := bus_topic_of(msg) {
		return BusTopic{
			has:  true
			text: t
		}
	}
	return BusTopic{}
}

// bus_pattern_matches_topic is bus_pattern_matches with the message's topic
// already derived (bus_msg_topic) — the form a bus's own match / emit use,
// so a `topic-of` override routes every atom pattern.
fn bus_pattern_matches_topic(pat BusPattern, msg cx.Node, topic BusTopic, mut env MatchEnv) bool {
	if pat.kind == .atom {
		if !topic.has {
			return false
		}
		if pat.glob {
			return topic.text == pat.text || topic.text.starts_with(pat.text + '.')
		}
		return topic.text == pat.text
	}
	return bus_pattern_matches(pat, msg, mut env)
}

// bus_topic_of_option validates a §3.1 `topic-of` option value at
// construction, before any message reaches it (cx-core-code#14): a callable
// (CXER4660 otherwise) of arity 1 (a lambda's one parameter, a def's one
// required positional, a partial's one hole) that is pure (§3.1 "MUST be
// pure") — refused when it, or anything its body reaches TRANSITIVELY, is a
// def declared impure or carrying [effects], an impure built-in or an impure
// directive (bus_closure_reaches_impure).
fn bus_topic_of_option(v cx.Node, env MatchEnv) ?cx.Node {
	if !is_fn_value(v) {
		return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: topic-of must be an arity-1 pure callable message→atom')
	}
	cl := resolve_closure(v, env) or {
		return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: topic-of is not a resolvable callable')
	}
	if arity := bus_closure_arity(cl) {
		if arity != 1 {
			return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: topic-of must take exactly one argument (the message), not ${arity}')
		}
	}
	mut seen := map[string]bool{}
	if bus_closure_reaches_impure(cl, env, mut seen) {
		return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: topic-of MUST be pure (bus.md §3.1)')
	}
	return none
}

// bus_closure_arity is the number of positional arguments a callable takes —
// none when it cannot be known statically (a builtin, an operator head, a
// variadic), so only a provably wrong arity is refused.
fn bus_closure_arity(cl Closure) ?int {
	if cl.builtin_name != '' || cl.operator_head() != '' || cl.is_variadic {
		return none
	}
	if cl.partial_target().len > 0 {
		mut holes := 0
		for t in cl.partial_template() {
			if t.is_element() && t.element_head().name == '__cx_hole__' {
				holes++
			}
		}
		return holes
	}
	if cl.param_specs.len > 0 {
		mut req := 0
		for sp in cl.param_specs {
			if sp.is_rest {
				return none
			}
			if !sp.is_named && sp.default_src == '' {
				req++
			}
		}
		return req
	}
	return cl.params.len
}

// bus_closure_reaches_impure: the closure itself declared impure / a command,
// an impure builtin, a partial whose target is impure, or a body that reaches
// an impure callee through any def it calls (each def walked once).
fn bus_closure_reaches_impure(cl Closure, env MatchEnv, mut seen map[string]bool) bool {
	if cl.declared_impure || cl.has_effects {
		return true
	}
	if cl.builtin_name != '' && call_name_is_impure_builtin(cl.builtin_name) {
		return true
	}
	for t in cl.partial_target() {
		if tcl := resolve_closure(t, env) {
			if bus_closure_reaches_impure(tcl, env, mut seen) {
				return true
			}
		}
	}
	for b in cl.body() {
		if bus_node_reaches_impure(b, env, mut seen) {
			return true
		}
	}
	return false
}

fn bus_node_reaches_impure(node cx.ProgramNode, env MatchEnv, mut seen map[string]bool) bool {
	if node_calls_impure_builtin(node) {
		return true
	}
	match node {
		cx.ProgramCall {
			name := node.name.trim_left('$')
			if name !in seen {
				seen[name] = true
				if ccl := lookup_closure(name, env) {
					if bus_closure_reaches_impure(ccl, env, mut seen) {
						return true
					}
				}
			}
			for a in node.args() {
				if bus_node_reaches_impure(a, env, mut seen) {
					return true
				}
			}
		}
		cx.ProgramDirective {
			for slot in node.slots() {
				if bus_node_reaches_impure(slot.value, env, mut seen) {
					return true
				}
			}
		}
		cx.ProgramLiteral {
			for child in node.items() {
				if bus_node_reaches_impure(child, env, mut seen) {
					return true
				}
			}
			for slot in node.slots() {
				if bus_node_reaches_impure(slot.value, env, mut seen) {
					return true
				}
			}
			for attr in node.attrs() {
				if bus_node_reaches_impure(attr.value, env, mut seen) {
					return true
				}
			}
		}
		cx.ProgramForComp {
			for item in cx.for_comp_children(node) {
				if bus_node_reaches_impure(item.node, env, mut seen) {
					return true
				}
			}
		}
		cx.ProgramPattern {
			for child in node.body {
				if bus_node_reaches_impure(child, env, mut seen) {
					return true
				}
			}
		}
		else {}
	}
	return false
}

// ── pattern compilation + matching (§2.2) ────────────────────────────

// bus_compile_pattern turns a pattern argument value into a BusPattern, or
// returns an err node (CXER4660) for a malformed pattern. The three forms:
// an atom (topic, trailing `.*` = prefix-glob); a plain string (head-name);
// a callable function value (boolean predicate over the message).
pub fn bus_compile_pattern(p cx.Node) (BusPattern, cx.Node, bool) {
	// the reserved engine marker first — "the whole stream", the filter a
	// §3.1.2 source binding with no `pattern` carries (see the const above).
	if p.is_element() && p.element_head().name == bus_pattern_all_marker {
		return BusPattern{
			kind: .all
		}, bus_null(), true
	}
	if name := bus_atom_name(p) {
		// §2.2 prefix-glob, in the spec's own spelling (#397 owner ruling
		// 2026-07-13: lexicon [L40] atoms now carry dotted segments plus an
		// optional terminal `.*` glob segment): `:order.*` matches
		// `:order.placed` / `:order.cancelled` (and `:order` itself). The
		// earlier `-`-separator workaround for the pre-ruling atom grammar
		// is retired — cutover, no dual accept.
		if name.len > 2 && name.ends_with('.*') {
			return BusPattern{
				kind: .atom
				text: name#[..-2] // strip the trailing `.*` glob segment
				glob: true
			}, bus_null(), true
		}
		return BusPattern{
			kind: .atom
			text: name
			glob: false
		}, bus_null(), true
	}
	if s := bus_plain_string(p) {
		return BusPattern{
			kind: .head
			text: s
		}, bus_null(), true
	}
	if is_fn_value(p) {
		return BusPattern{
			kind: .pred
			pred: p
		}, bus_null(), true
	}
	return BusPattern{}, bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: pattern must be a topic atom, a head-name string, or a predicate function'), false
}

// bus_topic_of computes a message's topic per the §2.2 derivation: the
// leading-atom argument when present, else the head name. Total.
pub fn bus_topic_of(msg cx.Node) ?string {
	if msg.is_element() {
		// a leading atom argument (the `[do :verb …]` verb) is the topic.
		for it in msg.element().items {
			if a := bus_atom_name(it) {
				return a
			}
			// only the FIRST positional item is considered the topic atom;
			// stop at the first non-atom item.
			break
		}
		return msg.element_head().name
	}
	return none
}

// bus_pattern_matches reports whether `msg` matches `pat`. The atom/head
// forms are pure structural checks; the predicate form applies the callable
// (pure by contract, §2.2) and reads its boolean result. A predicate that
// raises or returns a non-bool is treated as non-matching (the matcher
// never faults — matching is referentially transparent, §3.4).
pub fn bus_pattern_matches(pat BusPattern, msg cx.Node, mut env MatchEnv) bool {
	match pat.kind {
		.all {
			return true
		}
		.atom {
			topic := bus_topic_of(msg) or { return false }
			if pat.glob {
				return topic == pat.text || topic.starts_with(pat.text + '.')
			}
			return topic == pat.text
		}
		.head {
			if msg.is_element() {
				return msg.element_head().name == pat.text
			}
			return false
		}
		.pred {
			r := apply_fn_value(pat.pred, [msg], mut env) or { return false }
			if r.is_scalar_node() {
				v := r.scalar_node().value
				if v.is_bool() {
					return v.bool_value()
				}
			}
			return false
		}
	}
}

// bus_pattern_at_least_as_specific reports whether `sub_pat` (a subscriber's
// registered pattern) is at least as specific as the `query` filter pattern
// — the §3.5 `subscribers` registry query. A subscriber is selected when its
// pattern would be SELECTED-BY the query: same kind + the query is an
// equal-or-broader matcher of the subscriber's own topic/head.
fn bus_pattern_at_least_as_specific(sub_pat BusPattern, query BusPattern) bool {
	match query.kind {
		.all {
			// an unfiltered query selects every registration; only an
			// unfiltered subscriber is as broad as one.
			return true
		}
		.atom {
			if sub_pat.kind != .atom {
				return false
			}
			if query.glob {
				return sub_pat.text == query.text || sub_pat.text.starts_with(query.text + '.')
					|| (sub_pat.glob && sub_pat.text.starts_with(query.text))
			}
			// exact query: only an exact subscriber on the same topic.
			return !sub_pat.glob && sub_pat.text == query.text
		}
		.head {
			return sub_pat.kind == .head && sub_pat.text == query.text
		}
		.pred {
			// predicate queries are not statically comparable — match by
			// identity only (same predicate value).
			return sub_pat.kind == .pred && nodes_equal(sub_pat.pred, query.pred)
		}
	}
}

// ── subscription element rendering ────────────────────────────────────

// bus_handle_elem builds the `[bus handle=N state=… dispatching=… on-close=…]`
// handle value returned by `bus` (§2.1).
fn bus_handle_elem(b &BusState) cx.Node {
	return cx.mk_element(cx.Element{
		name: 'bus'
		attrs: [
			bus_attr_int('handle', b.handle),
			bus_attr('state', if b.open { 'open' } else { 'closed' }),
			bus_attr_bool('dispatching', b.dispatching),
			bus_attr('on-close', 'bus/close'),
		]
	})
}

// bus_sub_elem builds the `[subscription handle=N id=… topic=… state=…
// on-close="bus/off"]` handle value returned by `on` / enumerated by
// introspection (§2.1). `topic` carries the registered pattern's atom (when
// the pattern is an atom form); head/predicate patterns omit it.
pub fn bus_sub_elem(b &BusState, s &BusSub) cx.Node {
	mut attrs := [
		bus_attr_int('handle', b.handle),
		bus_attr('id', s.id),
	]
	if s.pattern.kind == .atom {
		topic_atom := if s.pattern.glob { s.pattern.text + '-' } else { s.pattern.text }
		attrs << bus_attr_atom('topic', topic_atom)
	}
	attrs << bus_attr('state', if s.active { 'active' } else { 'cancelled' })
	attrs << bus_attr('on-close', 'bus/off')
	return cx.mk_element(cx.Element{
		name:  'subscription'
		attrs: attrs
	})
}

// bus_dispatch_order returns the bus's ACTIVE subscriptions in dispatch
// order (§4.1): descending priority, ties by ascending registration index.
// A stable selection sort over a copy (the sort is total + deterministic).
fn bus_dispatch_order(b &BusState) []&BusSub {
	mut active := []&BusSub{}
	for s in b.subs {
		if s.active {
			active << s
		}
	}
	// stable sort by (-priority, reg_index). reg_index is unique + ascending,
	// so the order is total and deterministic.
	active.sort_with_compare(fn (a &&BusSub, b &&BusSub) int {
		pa := (*a).priority
		pb := (*b).priority
		if pa > pb {
			return -1
		}
		if pa < pb {
			return 1
		}
		ia := (*a).reg_index
		ib := (*b).reg_index
		if ia < ib {
			return -1
		}
		if ia > ib {
			return 1
		}
		return 0
	})
	return active
}

// ── construction (§3.1) ───────────────────────────────────────────────

// bus_new constructs a fresh `[bus]` with no subscriptions, honoring the
// §3.1 opts (on-fault / max-cascade-depth / max-cascade-events). Pure
// (referentially transparent: two calls yield independent equal-shaped
// empty buses) — though it allocates a handle, it touches no OS resource.
fn bus_new(args []cx.Node) cx.Node {
	mut on_fault := 'isolate'
	mut max_depth := 1000
	mut max_events := 100000
	mut topic_of := bus_null()
	mut has_topic_of := false
	if args.len > 0 {
		opts := args[0]
		if _ := bus_map_entries(opts) {
			if v := bus_map_value(opts, 'on-fault') {
				if a := bus_atom_name(v) {
					if a != 'isolate' && a != 'halt' && a != 'collect' {
						return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: on-fault must be :isolate, :halt, or :collect')
					}
					on_fault = a
				}
			}
			if v := bus_map_value(opts, 'max-cascade-depth') {
				if v.is_scalar_node() {
					iv := v.scalar_node().value
					if iv.is_int() {
						max_depth = int(iv.int_value())
					}
				}
			}
			if v := bus_map_value(opts, 'max-cascade-events') {
				if v.is_scalar_node() {
					iv := v.scalar_node().value
					if iv.is_int() {
						max_events = int(iv.int_value())
					}
				}
			}
			// §3.1 topic-of — its purity is judged by bus_new_env (it needs
			// the env to resolve the callable) before this runs.
			if v := bus_map_value(opts, 'topic-of') {
				if !is_fn_value(v) {
					return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: topic-of must be an arity-1 pure callable message→atom')
				}
				topic_of = v
				has_topic_of = true
			}
		}
	}
	mut b := &BusState{
		open:         true
		dispatching:  false
		subs:         []&BusSub{}
		on_fault:     on_fault
		max_depth:    max_depth
		max_events:   max_events
		owner:        cap_thread_id()
		topic_of:     topic_of
		has_topic_of: has_topic_of
	}
	b.handle = bus_register(b)
	return bus_handle_elem(b)
}

// bus_close marks the bus closed and cancels every active subscription
// (§3.1). Idempotent — closing a closed bus is a no-op null. Impure only
// because it mutates handle state (no I/O).
fn bus_close(args []cx.Node) cx.Node {
	if args.len < 1 {
		return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: close expects a [bus]')
	}
	id := bus_handle_of(args[0]) or {
		return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: not a [bus] handle')
	}
	mut b := bus_lookup(id) or {
		// unknown handle is also idempotent-friendly: nothing to close.
		return bus_null()
	}
	if !b.open {
		return bus_null()
	}
	// §2.1: closing is use — only the owner closes (CXER4661 otherwise).
	if b.owner != cap_thread_id() {
		return bus_err(bus_err_handle_race, 'E_BUS_HANDLE_RACE: a [bus] is single-owner (bus.md §2.1) — this close is not on the thread that constructed it')
	}
	// §2.1: closing a [subscription] is exactly `off` (§3.3) — it carries its
	// bus's handle too, and must never close the whole bus.
	if sid := bus_sub_id_of(args[0]) {
		for mut s in b.subs {
			if s.id == sid {
				s.active = false
			}
		}
		return bus_null()
	}
	b.open = false
	for mut s in b.subs {
		s.active = false
	}
	return bus_null()
}

// ── subscribe / unsubscribe (§3.2 / §3.3) ─────────────────────────────

// bus_on registers a handler on a pattern, returning a [subscription]
// handle (§3.2). Appends to the ordered list (registration order = default
// fire order); opts.priority overrides; opts.once makes it a one-shot;
// opts.id chooses a stable id (CXER4662 if already active).
fn bus_on(args []cx.Node) cx.Node {
	if args.len < 3 {
		return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: on expects (bus, pattern, handler)')
	}
	mut b, errv, ok := bus_get_open(args[0])
	if !ok {
		return errv
	}
	pat, perr, pok := bus_compile_pattern(args[1])
	if !pok {
		return perr
	}
	handler := args[2]
	if !is_fn_value(handler) {
		return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: handler must be callable')
	}
	mut priority := i64(0)
	mut once := false
	mut chosen_id := ''
	if args.len > 3 {
		opts := args[3]
		if _ := bus_map_entries(opts) {
			if v := bus_map_value(opts, 'priority') {
				if v.is_scalar_node() {
					iv := v.scalar_node().value
					if iv.is_int() {
						priority = iv.int_value()
					}
				}
			}
			if v := bus_map_value(opts, 'once') {
				if v.is_scalar_node() {
					bv := v.scalar_node().value
					if bv.is_bool() {
						once = bv.bool_value()
					}
				}
			}
			if v := bus_map_value(opts, 'id') {
				if s := scalar_string(v) {
					chosen_id = s
				}
			}
		}
	}
	if chosen_id != '' {
		for s in b.subs {
			if s.active && s.id == chosen_id {
				return bus_err(bus_err_duplicate_id, 'E_BUS_DUPLICATE_ID: subscription id `${chosen_id}` already active')
			}
		}
	}
	b.next_sub++
	reg_index := b.next_sub
	id := if chosen_id != '' { chosen_id } else { 's-${reg_index}' }
	sub := &BusSub{
		id:        id
		reg_index: reg_index
		priority:  priority
		once:      once
		active:    true
		pattern:   pat
		handler:   handler
	}
	b.subs << sub
	return bus_sub_elem(b, sub)
}

// bus_off cancels a subscription by handle or by id string (§3.3). Returns
// true iff an ACTIVE subscription was found + cancelled, false if already
// cancelled / unknown (idempotent value, never a fault). On a closed bus →
// CXER4664.
pub fn bus_off(args []cx.Node) cx.Node {
	if args.len < 2 {
		return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: off expects (bus, subscription|id)')
	}
	mut b, errv, ok := bus_get_open(args[0])
	if !ok {
		return errv
	}
	mut target_id := ''
	if sid := bus_sub_id_of(args[1]) {
		target_id = sid
	} else if s := scalar_string(args[1]) {
		target_id = s
	} else {
		return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: off expects a [subscription] or an id string')
	}
	for mut s in b.subs {
		if s.id == target_id {
			if s.active {
				s.active = false
				return bus_bool(true)
			}
			return bus_bool(false)
		}
	}
	return bus_bool(false)
}

// ── introspection (§3.5, pure) ────────────────────────────────────────

// bus_subscribers returns active subscriptions in dispatch order (§4.1);
// with a $pattern filter, only those whose registered pattern is at least as
// specific as the filter. Empty node-set when none (absence channel).
fn bus_subscribers(args []cx.Node) cx.Node {
	if args.len < 1 {
		return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: subscribers expects a [bus]')
	}
	b, errv, ok := bus_get_open(args[0])
	if !ok {
		return errv
	}
	ordered := bus_dispatch_order(b)
	mut has_filter := false
	mut filter := BusPattern{}
	if args.len > 1 {
		// an empty-map second arg means "no filter" (the §3.5 `{}` default);
		// a real pattern filters.
		if _ := bus_map_entries(args[1]) {
			has_filter = false
		} else {
			fp, ferr, fok := bus_compile_pattern(args[1])
			if !fok {
				return ferr
			}
			filter = fp
			has_filter = true
		}
	}
	mut out := []cx.Node{}
	for s in ordered {
		if has_filter && !bus_pattern_at_least_as_specific(s.pattern, filter) {
			continue
		}
		out << bus_sub_elem(b, s)
	}
	if out.len == 0 {
		return bus_empty()
	}
	return bus_seq(out)
}

// bus_topics returns the distinct topic atoms currently subscribed, in
// registration order of first appearance (§3.5). Head/predicate patterns
// contribute no topic atom.
fn bus_topics(args []cx.Node) cx.Node {
	if args.len < 1 {
		return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: topics expects a [bus]')
	}
	b, errv, ok := bus_get_open(args[0])
	if !ok {
		return errv
	}
	mut seen := map[string]bool{}
	mut out := []cx.Node{}
	for s in b.subs {
		if !s.active {
			continue
		}
		if s.pattern.kind == .atom {
			name := if s.pattern.glob { s.pattern.text + '-' } else { s.pattern.text }
			if name !in seen {
				seen[name] = true
				out << bus_atom(name)
			}
		}
	}
	if out.len == 0 {
		return bus_empty()
	}
	return bus_seq(out)
}

// bus_topic computes the topic atom of $msg per §2.2 (total). Returns an
// atom value.
fn bus_topic(args []cx.Node) cx.Node {
	if args.len < 1 {
		return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: topic expects a message element')
	}
	topic := bus_topic_of(args[0]) or {
		return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: topic expects a message element')
	}
	return bus_atom(topic)
}

// ── primitive dispatch ────────────────────────────────────────────────

// bus_stdlib_builtin is the env-free chain entry (stdlib_dispatch.v). It
// handles construction / subscribe / unsubscribe / and all introspection
// EXCEPT the two env-needing ones (`match` / `matches`, which evaluate
// predicate patterns) and `emit` (which invokes handlers) — those return
// none here and are taken by bus_stdlib_builtin_env (tried first in
// dispatch_call_l).
pub fn bus_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'bus-close' {
			return bus_close(args)
		}
		'bus-off' {
			return bus_off(args)
		}
		'bus-subscribers' {
			return bus_subscribers(args)
		}
		'bus-topics' {
			return bus_topics(args)
		}
		'bus-topic' {
			return bus_topic(args)
		}
		else {
			return none
		}
	}
}

// ── env-aware dispatch (emit + predicate-pattern introspection) ───────

const bus_new_opt_keys = ['on-fault', 'max-cascade-depth', 'max-cascade-events', 'topic-of']
const bus_on_opt_keys = ['priority', 'once', 'id']
// `sync` is §3.4's reserved-and-rejected key: admitted here so `sync=false`
// keeps its own CXER4665 answer.
const bus_emit_opt_keys = ['on-fault', 'sync']

// bus_stdlib_builtin_env handles the bus primitives that need the evaluator
// env: `emit` (invokes handler closures), and `match` / `matches` (evaluate
// predicate patterns, which apply a callable). Tried before the env-free
// chain in dispatch_call_l; returns none for every other name.
pub fn bus_stdlib_builtin_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	// bus.md §3.1 / §3.2 / §3.4's opts tables — closed key sets (README §4.1;
	// cx-private#1812 gap-172, RULED: GAPS-1): an unknown key is refused by
	// name before anything is constructed, registered or dispatched.
	oi := match name {
		'bus-bus' { 0 }
		'bus-on' { 3 }
		'bus-emit' { 2 }
		else { -1 }
	}
	if oi >= 0 && args.len > oi {
		keys := match name {
			'bus-bus' { bus_new_opt_keys }
			'bus-on' { bus_on_opt_keys }
			else { bus_emit_opt_keys }
		}
		short := name.all_after('bus-')
		if e := opts_refuse_unknown('[\$bus:${short}]', 'cx-err:CXER0100', args[oi], keys) {
			return e
		}
	}
	match name {
		'bus-bus' {
			return bus_new_env(args, mut env)
		}
		'bus-on' {
			return bus_on_env(args, mut env)
		}
		'bus-emit' {
			return bus_emit(args, mut env)
		}
		'bus-match' {
			return bus_match(args, mut env)
		}
		'bus-matches' {
			return bus_matches(args, mut env)
		}
		else {
			return none
		}
	}
}

// bus_stamp_closeable registers a CloseableRecord whose close_fn fires
// `close_fn`, and returns `el` with a `__cx_close_id__` attribute appended so
// `[?with-open]` recognizes it (SAP §5.1 / code.md §8.10.7). The handle keeps
// its declared `on-close` attribute for documentation; the runtime contract
// is carried by the stamped id. `el` MUST be an `[bus]` / `[subscription]`
// element (an err value passes through unstamped).
pub fn bus_stamp_closeable(el cx.Node, label string, close_fn fn () !, mut env MatchEnv) cx.Node {
	if !el.is_element() {
		return el
	}
	mut e := *el.element()
	if e.name == 'err' {
		return el
	}
	id := env.state.closeable_register(&CloseableRecord{
		label:    label
		closed:   false
		close_fn: close_fn
	})
	e.attrs << cx.Attribute{
		name:  code.close_id_attr
		value: cx.sv_of(id)
	}
	return cx.mk_element(e)
}

// bus_new_env constructs a bus (§3.1) and stamps it closeable: its close_fn
// marks the bus closed + cancels all subscriptions (= `bus/close`, §2.1),
// reached via the process-global registry (no env needed at close time).
fn bus_new_env(args []cx.Node, mut env MatchEnv) cx.Node {
	if args.len > 0 {
		if _ := bus_map_entries(args[0]) {
			if v := bus_map_value(args[0], 'topic-of') {
				if e := bus_topic_of_option(v, env) {
					return e
				}
			}
		}
	}
	el := bus_new(args)
	hid := bus_handle_of(el) or { return el }
	return bus_stamp_closeable(el, 'bus/close', fn [hid] () ! {
		mut b := bus_lookup(hid) or { return }
		if !b.open {
			return
		}
		b.open = false
		for mut s in b.subs {
			s.active = false
		}
	}, mut env)
}

// bus_on_env subscribes (§3.2) and stamps the [subscription] closeable: its
// close_fn cancels exactly that subscription (= `bus/off`, §2.1/§3.3),
// idempotent, via the process-global registry.
fn bus_on_env(args []cx.Node, mut env MatchEnv) cx.Node {
	el := bus_on(args)
	if el.is_element() && el.element_head().name != 'subscription' {
		// an err value (or anything not a subscription) — pass through.
		return el
	}
	hid := bus_handle_of(el) or { return el }
	sid := bus_sub_id_of(el) or { return el }
	return bus_stamp_closeable(el, 'bus/off', fn [hid, sid] () ! {
		mut b := bus_lookup(hid) or { return }
		for mut s in b.subs {
			if s.id == sid && s.active {
				s.active = false
				return
			}
		}
	}, mut env)
}

// bus_match returns the subscriptions that WOULD fire for $msg, in fire
// order, WITHOUT firing them (§3.5 dry-run). Empty node-set when none.
fn bus_match(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 2 {
		return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: match expects (bus, msg)')
	}
	b, errv, ok := bus_get_open(args[0])
	if !ok {
		return errv
	}
	msg := args[1]
	if !msg.is_element() {
		return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: message must be an element')
	}
	ordered := bus_dispatch_order(b)
	topic := bus_msg_topic(b, msg, mut env) or { return bus_err_value_of(err) }
	mut out := []cx.Node{}
	for s in ordered {
		if bus_pattern_matches_topic(s.pattern, msg, topic, mut env) {
			out << bus_sub_elem(b, s)
		}
	}
	if out.len == 0 {
		return bus_empty()
	}
	return bus_seq(out)
}

// bus_matches reports whether $msg matches $pattern (§3.5, the bare matcher).
fn bus_matches(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 2 {
		return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: matches expects (msg, pattern)')
	}
	msg := args[0]
	if !msg.is_element() {
		return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: message must be an element')
	}
	pat, perr, pok := bus_compile_pattern(args[1])
	if !pok {
		return perr
	}
	return bus_bool(bus_pattern_matches(pat, msg, mut env))
}

// bus_emit publishes $msg and synchronously drives the full ordered
// dispatch (§4), returning a `[dispatch …]` VALUE (§3.4). The re-entrant
// emission queue is drained FIFO before returning (§4.2), bounded by
// max-cascade-depth / max-cascade-events (§4.4). on-fault governs handler
// faults (§4.3). With zero matching subscribers it is a pure no-op
// returning `[dispatch delivered=0 …]` (§2.3). `emit sync=false` → CXER4665.
fn bus_emit(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 2 {
		return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: emit expects (bus, msg)')
	}
	mut b, errv, ok := bus_get_open(args[0])
	if !ok {
		return errv
	}
	msg := args[1]
	if !msg.is_element() {
		return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: message must be an element')
	}
	mut on_fault := b.on_fault
	if args.len > 2 {
		opts := args[2]
		if _ := bus_map_entries(opts) {
			// `sync=false` (or any async opt) is the explicit no-fire-and-forget
			// guard (§3.4/§4.1, N-BUS-1).
			if v := bus_map_value(opts, 'sync') {
				if v.is_scalar_node() {
					bv := v.scalar_node().value
					if bv.is_bool() {
						if !bv.bool_value() {
							return bus_err(bus_err_async_unsupported, 'E_BUS_ASYNC_UNSUPPORTED: emit has no async mode (N-BUS-1)')
						}
					}
				}
			}
			if v := bus_map_value(opts, 'on-fault') {
				if a := bus_atom_name(v) {
					if a != 'isolate' && a != 'halt' && a != 'collect' {
						return bus_err(bus_err_arg_invalid, 'E_BUS_ARG_INVALID: on-fault must be :isolate, :halt, or :collect')
					}
					on_fault = a
				}
			}
		}
	}

	// §4.2 re-entrancy — a handler's own `[$bus:emit]` runs while the bus is
	// already `dispatching`. It is ENQUEUED on the active cascade's pending
	// list (depth+1), NOT host-recursed, and returns a deferred `[dispatch]`
	// value; the OUTER bus_emit (below) drains it. This is the breadth-first
	// FIFO drain-before-the-next-external-message guarantee.
	if b.dispatching {
		// the topic first: a topic-of fault is this emit's err and the
		// message is never queued.
		t := bus_msg_topic(b, msg, mut env) or { return bus_err_value_of(err) }
		b.pending << BusQueued{
			msg:   msg
			depth: b.cur_depth + 1
		}
		// the deferred outcome is summarized when actually drained; the
		// handler's emit just reports that the message was queued.
		return bus_dispatch_value(t.text, 0, b.cur_depth + 1, 0, []cx.Node{}, []cx.Node{}, false)
	}

	// The topmost (external) message's topic + its delivered count + fired
	// list are reported on the [dispatch] (§3.4). Re-entrant emissions
	// contribute to events/depth/faults but not delivered/fired.
	outer := bus_msg_topic(b, msg, mut env) or { return bus_err_value_of(err) }
	outer_topic := outer.text

	mut queue := []BusQueued{}
	queue << BusQueued{
		msg:   msg
		depth: 0
	}
	b.pending = []BusQueued{}
	mut events := 0
	mut max_reached_depth := 0
	mut delivered := 0
	mut fired := []cx.Node{}
	mut faults := []cx.Node{}
	mut faulted := false
	mut halted := false
	mut halt_err := bus_null()

	b.dispatching = true

	for queue.len > 0 {
		head := queue[0]
		queue.delete(0)
		events++
		if head.depth > max_reached_depth {
			max_reached_depth = head.depth
		}
		// §4.4 caps — bound every cascade; never unbounded.
		if events > b.max_events || head.depth > b.max_depth {
			b.dispatching = false
			b.pending = []BusQueued{}
			partial := bus_dispatch_value(outer_topic, delivered, max_reached_depth,
				events - 1, fired, faults, faulted)
			mut e := bus_err(bus_err_cascade_limit, 'E_BUS_CASCADE_LIMIT: cascade exceeded max-cascade-depth/max-cascade-events')
			if e.is_element() {
				mut ee := *e.element()
				ee.items << partial
				return cx.mk_element(ee)
			}
			return e
		}
		is_outer := head.depth == 0
		b.cur_depth = head.depth
		// §2.1/§4.2 — snapshot the matching subscribers when delivery of THIS
		// message begins; mutations during its dispatch take effect for the
		// NEXT message (an `off` of a not-yet-fired peer shrinks the live
		// list, honored below by re-checking active before firing).
		snapshot := bus_dispatch_order(b)
		head_topic := bus_msg_topic(b, head.msg, mut env) or { BusTopic{} } // pure: it answered when the message was enqueued
		mut matched := []&BusSub{}
		for s in snapshot {
			if bus_pattern_matches_topic(s.pattern, head.msg, head_topic, mut env) {
				matched << s
			}
		}
		for mut s in matched {
			// honor a mid-cascade cancel of a not-yet-fired peer (§3.3): a peer
			// that a prior handler in THIS message cancelled is skipped.
			if !s.active {
				continue
			}
			// fire the handler. Its return value is discarded (§4.5). Any
			// re-entrant emit it makes appends to b.pending (above).
			apply_fn_value(s.handler, [head.msg], mut env) or {
				// a handler raised. isolate/collect/halt it (§4.3).
				faulted = true
				if on_fault == 'collect' {
					faults << bus_err_value_of(err)
				} else if on_fault == 'halt' {
					halted = true
					halt_err = bus_err_value_of(err)
				}
				if is_outer {
					delivered++
					fired << bus_sub_elem(b, s)
				}
				once_consume(mut s)
				if halted {
					break
				}
				continue
			}
			// a handler may return an [err] VALUE (not raised) — bus treats any
			// returned value as success (§4.5), so this is NOT a fault.
			if is_outer {
				delivered++
				fired << bus_sub_elem(b, s)
			}
			once_consume(mut s)
		}
		if halted {
			break
		}
		// §4.2 — drain this message's re-entrant emissions (FIFO) into the
		// cascade queue BEFORE the next already-queued message.
		for q in b.pending {
			queue << q
		}
		b.pending = []BusQueued{}
	}

	b.dispatching = false
	b.pending = []BusQueued{}

	if halted && on_fault == 'halt' {
		// §4.3 :halt — surface the handler's [err] on the failure channel.
		return halt_err
	}

	return bus_dispatch_value(outer_topic, delivered, max_reached_depth, events,
		fired, faults, faulted)
}

// once_consume cancels a `once` subscription after it fires (§3.2). Returns
// true when it consumed (was a one-shot).
fn once_consume(mut s BusSub) bool {
	if s.once {
		s.active = false
		return true
	}
	return false
}

// bus_err_value_of normalizes a caught EvalError (or any error) into an
// `err` element VALUE for the §4.3 fault record / :halt surface.
pub fn bus_err_value_of(e IError) cx.Node {
	if e is EvalError {
		return mk_err_quiet(e.code, e.message)
	}
	return mk_err_quiet('cx-err:CXER0001', e.msg())
}

// bus_dispatch_value builds the `[dispatch delivered=N topic=… depth=D
// events=E [fired …] [faults …]]` value (§3.4). `faulted` is carried as an
// attribute so :isolate callers can observe a fault occurred without
// :collect.
fn bus_dispatch_value(topic string, delivered int, depth int, events int, fired []cx.Node, faults []cx.Node, faulted bool) cx.Node {
	mut attrs := [
		bus_attr_int('delivered', delivered),
	]
	if topic != '' {
		attrs << bus_attr_atom('topic', topic)
	}
	attrs << bus_attr_int('depth', depth)
	attrs << bus_attr_int('events', events)
	attrs << bus_attr_bool('faulted', faulted)
	mut items := []cx.Node{}
	items << cx.mk_element(cx.Element{
		name:  'fired'
		items: fired
	})
	items << cx.mk_element(cx.Element{
		name:  'faults'
		items: faults
	})
	return cx.mk_element(cx.Element{
		name:  'dispatch'
		attrs: attrs
		items: items
	})
}
