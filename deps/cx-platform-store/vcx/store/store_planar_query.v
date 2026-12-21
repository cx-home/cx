module store

import code { MatchEnv, authz_check_impl, authz_err_with_cause, authz_opts, is_err_value, mk_err, render_canonical }
import cx

// store_planar_query.v — the Ring-2 orchestration of the L99 quoted planar
// store query (store.md §6.2; W6 of the I5 stream-2 ledger).
//
// [$store:query $s [?quote [?for …]] $opts?] — the quoted comprehension
// arrives as the `[cx:expr '<source>']` lowering; the pipeline is
// parse → §7.8 membership (typed CXER0120) → static slice extraction (the
// L100 which-sources walk; CXER5012 when the set cannot be static) →
// caller-scope handle resolution → the AUTHZ-SLICE layer (per-slice
// [$authz:check] when $opts carries an authz handle — any [deny] refuses
// CXER4700 carrying the deny, and nothing executes) → the L96 admissible
// rewrites (this executor is the rewriter's live consumer) → the sandboxed
// executor (code.planar_query_execute: the eval host-capability gate + the
// narrowed cap set + the handles-only environment).
//
// [$store:explain-query $s QUOTED] — the no-execution introspection twin:
// [query-plan plan= [slices …] [rewrites …]] — plan= is the §7.9 plan
// address (≡ cx:plan-address of the same source), slices the extracted
// source set, rewrites the applied/declined L96 report (the
// honest-reporting obligation).
//
// On a REMOTE handle the comprehension source rides the wire query op's
// comp= attribute (XSP) / comp field (gRPC); the SERVER applies its own
// layers and binds every source-ref handle name to the served store.

// store_planar_query_env is the env-aware dispatch arm (registered through
// store_stdlib_builtin_env): it claims store-query ONLY when the second
// argument is a quoted comprehension, and store-explain-query always.
fn store_planar_query_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	if name == 'store-explain-query' {
		return store_explain_query(args)
	}
	if name == 'store-sql' {
		// store.md §6.6: a SQL SELECT runs as the planar query it translates to
		return store_sql_builtin(args, mut env)
	}
	if name != 'store-query' || args.len < 2 {
		return none
	}
	if _ := code.planar_query_source(args[1]) {
		return store_query_planar(args, mut env)
	}
	return none
}

fn store_query_planar(args []cx.Node, mut env MatchEnv) cx.Node {
	pms, _, pok := store_get_open(args[0])
	if pok && pms.placed {
		return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: a planar comprehension is not served on a store over groups yet (distributed_store.md §5.5 serves a CXPath query)')
	}
	src := code.planar_query_source(args[1]) or {
		return mk_err('cx-err:CXER0100', 'store:query — the second argument must be a CXPath string or a quoted planar comprehension')
	}
	ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	// remote: the source text rides the wire; the SERVER applies both
	// layers and binds handle names to the served store.
	if store_remote_active(ms) {
		return store_remote_query_planar(ms.remote, src)
	}
	prog := cx.parse_program(src) or {
		return mk_err('cx-err:CXER4100', 'store:query — malformed comprehension source: ${err.msg()}')
	}
	if r := code.planar_membership(prog) {
		return code.planar_refusal_err(r)
	}
	slices := code.planar_extract_slices(prog) or {
		return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: store:query — ${err.msg()}')
	}
	// handle names in a quoted query are FORMAL parameters (portable text,
	// no captured environment): every store-source handle name binds to
	// THE QUERIED STORE — identically local and remote; a journal source
	// refuses (journals have their own surfaces). These are the ONLY names
	// the sandbox receives.
	mut bindings := map[string]cx.Node{}
	for s in slices {
		if s.kind != 'store' {
			return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: store:query — a ${s.kind} source cannot bind inside a quoted STORE query (journals have their own surfaces)')
		}
		bindings[s.handle] = args[0]
	}
	// the AUTHZ-SLICE layer (authorize-before-execute): configured through
	// $opts {authz: HANDLE, actor: …, tenant: …, as-of: …}.
	if args.len > 2 {
		if denial := store_query_authz_layer(args[2], slices) {
			return denial
		}
	}
	// the L96 admissible rewrites — this executor is their live consumer;
	// equivalence is engine-verified (the W5 battery), the report is
	// reachable through explain-query.
	comp0, report0 := code.planar_rewrite(prog) or {
		// unreachable after the membership gate above; loud if it ever is.
		return mk_err(code.planar_err_code, 'store:query — ${err.msg()}')
	}
	// §6.5 (cx-platform-store#42): a [where] over an indexed attribute seeks
	mut report := report0
	comp1 := store_range_rewrite(ms, comp0, mut report)
	// §6.6 (cx-platform-store#93): a source read only as `$v@name` is a column scan
	comp := store_colscan_rewrite(comp1, mut bindings)
	return code.planar_query_execute(cx.ProgramNode(comp), bindings, mut env)
}

// store_join_hoist (cx-platform-store#93): a [join] clause's source is
// evaluated for every row (code.md §7.2), and the evaluator keeps its key
// hash per source VALUE — a [\$store:source H "//t"] read per row is a new
// value each time, so each row re-read the table and re-hashed it. Each such
// source is read once here, before the comprehension runs, and the clause
// reads it from a binding (`\$sql-src-N`): one read, one hash, every row
// probing it. The same rows: a planar query reads one store state. A source
// that answers an error is left in place (the comprehension answers it). With a
// doc-cache (§6.5d) every generator's source is hoisted, read through
// store_source_cached: a statement over an unchanged store reads no document.
fn store_join_hoist(comp cx.ProgramForComp, mut bindings map[string]cx.Node) cx.ProgramForComp {
	mut clauses := comp.clauses.clone()
	mut changed := false
	mut n := 0
	cached := store_has_doc_cache(bindings)
	for i, c in comp.clauses {
		if c.kind != .generator {
			continue
		}
		// a plain generator's source is read once anyway; it is hoisted only for the
		// doc-cache's source read (§6.5d), so a store without one is unchanged
		if !c.join && !cached {
			continue
		}
		src := c.source or { continue }
		if src !is cx.ProgramCall {
			continue
		}
		call := src as cx.ProgramCall
		if call.name != 'store:source' || call.args().len != 2 || call.args()[1] !is cx.ProgramLiteral {
			continue
		}
		lit := call.args()[1] as cx.ProgramLiteral
		h := cx.program_node_to_source(call.args()[0]).trim_space().trim_left('\$')
		if lit.kind != .string_lit || h !in bindings {
			continue
		}
		hv := bindings[h] or { continue }
		v := store_source_cached(hv, lit.str_val()) or { continue }
		if is_err_value(v) {
			continue
		}
		n++
		name := 'sql-src-${n}'
		ref := cx.parse_program('\$${name}') or { continue }
		bindings[name] = v
		clauses[i] = cx.ProgramForClause{
			...c
			source: ref.body
		}
		changed = true
	}
	if !changed {
		return comp
	}
	return cx.ProgramForComp{
		...comp
		clauses: clauses
	}
}

// store_has_doc_cache: a store a binding names keeps a doc-cache (§6.5d)
fn store_has_doc_cache(bindings map[string]cx.Node) bool {
	for _, hv in bindings {
		if ms := store_for_guard(hv) {
			if ms.doc_cache != unsafe { nil } {
				return true
			}
		}
	}
	return false
}

// store_query_authz_layer runs the per-slice authz check. Returns the
// refusal node on any [deny] (fail-closed — nothing executes), none when
// every slice is permitted or when no authz handle is configured.
fn store_query_authz_layer(opts cx.Node, slices []code.PlanarSliceRef) ?cx.Node {
	cfg := authz_opts(opts)
	ah := cfg['authz'] or { return none }
	actor := cfg['actor'] or {
		return mk_err(code.authz_err_arg_invalid, 'E_AUTHZ_ARG_INVALID: store:query — the authz-slice layer needs an `actor` alongside the `authz` handle')
	}
	tenant := cfg['tenant'] or { cx.mk_scalar_node(cx.ScalarNode{}) }
	mut check_opts := map[string]cx.Node{}
	if asof := cfg['as-of'] {
		check_opts['as-of'] = asof
	}
	for s in slices {
		mut req_items := []cx.Node{}
		req_items << cx.mk_element(cx.Element{
			name:  'actor'
			items: [actor]
		})
		req_items << cx.mk_element(cx.Element{
			name:  'capability'
			items: [store_str('read')]
		})
		req_items << cx.mk_element(cx.Element{
			name:  'slice'
			items: [store_str(s.path)]
		})
		if tenant.is_scalar_node() && tenant.scalar_node().value.is_string() {
			req_items << cx.mk_element(cx.Element{
				name:  'tenant'
				items: [tenant]
			})
		} else if tenant.is_element() {
			req_items << cx.mk_element(cx.Element{
				name:  'tenant'
				items: [tenant]
			})
		}
		req := cx.Element{
			name:  'authz-request'
			items: req_items
		}
		opts_node := authz_opts_node(check_opts)
		decision := authz_check_impl([ah, cx.mk_element(req), opts_node], false)
		if is_err_value(decision) {
			return decision
		}
		if decision.is_element() && decision.element().name == 'deny' {
			// fail-closed: the deny rides as the CAUSE of the canonical
			// CXER4700 — a [deny] inside a result relation could be
			// mistaken for data (store.md §6.2, the authz-slice layer).
			return code.authz_err_with_cause(code.authz_err_unauthorized,
				'E_AUTHZ_UNAUTHORIZED: store:query — the authz-slice layer denied `read` over slice `${s.path}` (authorize-before-execute: nothing was executed)',
				decision)
		}
	}
	return none
}

// authz_opts_node re-wraps a name→node map as the map opts value
// authz_check_impl expects (empty map → the empty map value).
fn authz_opts_node(m map[string]cx.Node) cx.Node {
	mut entries := []cx.MapEntry{cap: m.len}
	for k, v in m {
		entries << cx.mk_entry(k, v)
	}
	return cx.mk_map(entries)
}

// store_explain_query — [$store:explain-query $s QUOTED]: parse +
// membership + extraction + the rewrite REPORT, no execution (and no eval
// capability needed). Local introspection surface; a remote handle refuses
// honestly.
fn store_explain_query(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err('cx-err:CXER0100', 'store:explain-query expects (store, quoted-comprehension)')
	}
	// store.md §6.8: a CXPath string (a rooted path, `/…` or `//…`) reports which
	// index answers it; any other string is a SQL SELECT (below)
	if args[1].is_scalar_node() && args[1].scalar_value().is_string()
		&& args[1].scalar_value().string_value().trim_space().starts_with('/') {
		pms, perrn, pok := store_get_open(args[0])
		if !pok {
			return perrn
		}
		if pms.placed {
			// distributed_store.md §5.5: explain-query names the groups
			mut pm := pms
			return store_placed_explain(mut pm, args[1].scalar_value().string_value().trim_space())
		}
		if store_remote_active(pms) {
			return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: explain-query is a local introspection surface (run it against a local handle)')
		}
		return store_explain_path(pms, args[1].scalar_value().string_value().trim_space())
	}
	// a SQL SELECT string is explained as the comprehension sql-plan answers
	// for it (§6.2, §6.6, cx-platform-store#42)
	src := code.planar_query_source(args[1]) or {
		sql_text := store_arg_str(args[1]) or {
			return mk_err('cx-err:CXER0100', 'store:explain-query — the second argument must be a quoted planar comprehension ([?quote [?for …]]) or a SQL SELECT')
		}
		store_sql_translate(sql_text) or { return sql_refuse(err.msg()) }
	}
	ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	if store_remote_active(ms) {
		return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: explain-query is a local introspection surface (run it against a local handle; the remote executor reports through its own explain)')
	}
	prog := cx.parse_program(src) or {
		return mk_err('cx-err:CXER4100', 'store:explain-query — malformed comprehension source: ${err.msg()}')
	}
	if r := code.planar_membership(prog) {
		return code.planar_refusal_err(r)
	}
	slices := code.planar_extract_slices(prog) or {
		return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: store:explain-query — ${err.msg()}')
	}
	plan := code.plan_address_of_node(prog) or {
		return mk_err(code.planar_err_code, 'store:explain-query — ${err.msg()}')
	}
	comp0, report0 := code.planar_rewrite(prog) or {
		return mk_err(code.planar_err_code, 'store:explain-query — ${err.msg()}')
	}
	mut report := report0
	comp1 := store_range_rewrite(ms, comp0, mut report)
	// §6.5a (cx-platform-store#43): the name index's pruning of each source
	store_name_explain(ms, comp1, mut report)
	// §6.6 (cx-platform-store#93): each source's scan decision
	mut scan_bindings := map[string]cx.Node{}
	for s in slices {
		scan_bindings[s.handle] = args[0]
	}
	scans := store_colscan_explain(comp1, scan_bindings)
	mut slice_items := []cx.Node{}
	for s in slices {
		slice_items << cx.mk_element(cx.Element{
			name:  'slice'
			attrs: [
				cx.Attribute{
					name:  'kind'
					value: cx.sv_of(s.kind)
				},
				cx.Attribute{
					name:  'handle'
					value: cx.sv_of(s.handle)
				},
				cx.Attribute{
					name:  'path'
					value: cx.sv_of(s.path)
				},
			]
		})
	}
	return cx.mk_element(cx.Element{
		name:  'query-plan'
		attrs: [
			cx.Attribute{
				name:  'plan'
				value: cx.sv_of(plan)
			},
		]
		items: [
			cx.mk_element(cx.Element{
				name:  'slices'
				items: slice_items
			}),
			code.planar_rewrite_report_node(report),
			scans,
		]
	})
}

// ── the wire (client side) ────────────────────────────────────────────────────

// store_remote_query_planar routes a quoted planar query to a remote
// backend: the comprehension SOURCE rides the query op (comp= / the comp
// field); only the service tier supports it.
fn store_remote_query_planar(rb &RemoteBackend, src string) cx.Node {
	match rb.scheme {
		'cx-store', 'cx-store+xsp' {
			return xsp_client_query_planar(rb, src)
		}
		'cx-store+grpc', 'cx-store+grpcs' {
			return grpc_client_query_planar(rb, src)
		}
		else {
			return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: planar query pushdown is not supported by the ${rb.scheme}:// backend')
		}
	}
}

// xsp_client_query_planar sends `[query comp="…"]` and reassembles the
// streamed relation items. Each top-level item of the comprehension's
// relation rides ONE event frame inside an `[item …]` envelope (lossless
// for scalar rows — the wire framing is element-shaped) and is unwrapped
// here, so the remote relation is byte-identical to the local one (the
// G13 parity posture).
fn xsp_client_query_planar(rb &RemoteBackend, src string) cx.Node {
	events, errn, ok := xcl_stream(rb, 'query', '[query comp="${sw_msg_esc(src)}"]')
	if !ok || xcl_is_err(errn) {
		return errn
	}
	mut results := []cx.Node{}
	for ev in events {
		if ev.name != 'item' {
			continue
		}
		if row := store_planar_unwrap_item(ev) {
			results << row
		}
	}
	return store_seq(results)
}

// grpc_client_query_planar sends the comp field (3) of QueryRequest and
// reassembles the streamed rows.
fn grpc_client_query_planar(rb &RemoteBackend, src string) cx.Node {
	res, errn, ok := grpc_client_call(rb, 'Query', pb_encode_query_request(GrpcQueryRequest{
		store: rb.dir
		comp:  src.bytes()
	}))
	if !ok {
		return errn
	}
	if res.grpc_status == 12 {
		return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: the gRPC server does not support the query op')
	}
	if res.grpc_status != 0 {
		return grpc_client_status_err('query', '', res)
	}
	mut results := []cx.Node{}
	for m in res.messages {
		qr := pb_decode_query_row(m) or { continue }
		doc := cx.parse(qr.row.bytestr()) or { continue }
		for el in doc.elements {
			// each row rides the [item [body::bytes …]] framed-ast_bin
			// envelope (typed, byte-exact).
			if el.is_element() && el.element().name == 'item' {
				if row := store_planar_unwrap_item(el.element()) {
					results << row
				}
			}
		}
	}
	return store_seq(results)
}

// ── the wire (server side, shared) ────────────────────────────────────────────

// store_server_query_planar executes a comp= wire query against the SERVED
// store: parse + membership + extraction server-side; every source-ref
// handle name binds to the served store (one store per wire — a journal
// source or any non-store slice refuses CXER5012); the server's own two
// layers apply (its host caps gate the executor; its authz config, when
// wired, is the server-side PEP). Returns the relation or an err value.
fn store_server_query_planar(local cx.Node, src string) cx.Node {
	b, berr, bok := store_server_query_planar_bind(local, src)
	if !bok {
		return berr
	}
	return b.run()
}

// StorePlanarBound is a comp= query after its BIND (cx-platform-store#103 piece C):
// parsed, its membership checked, rewritten, and every source the rewrites read
// bound — the column scans and the hoisted reads are values in `bindings`. Under
// the op lock, so every source of the statement is read from one document set.
struct StorePlanarBound {
	comp     &cx.ProgramForComp = unsafe { nil } // nil when the bind refused
	bindings map[string]cx.Node
}

// store_server_query_planar_bind is the BIND half of store_server_query_planar:
// (bound, err, ok)
fn store_server_query_planar_bind(local cx.Node, src string) (StorePlanarBound, cx.Node, bool) {
	prog := cx.parse_program(src) or {
		return StorePlanarBound{}, mk_err('cx-err:CXER4100', 'query comp= — malformed comprehension source: ${err.msg()}'), false
	}
	if r := code.planar_membership(prog) {
		return StorePlanarBound{}, code.planar_refusal_err(r), false
	}
	slices := code.planar_extract_slices(prog) or {
		return StorePlanarBound{}, mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: query comp= — ${err.msg()}'), false
	}
	mut bindings := map[string]cx.Node{}
	for s in slices {
		if s.kind != 'store' {
			return StorePlanarBound{}, mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: query comp= — a ${s.kind} source cannot bind over the store wire (one store per wire)'), false
		}
		bindings[s.handle] = local
	}
	comp0, report0 := code.planar_rewrite(prog) or {
		return StorePlanarBound{}, mk_err(code.planar_err_code, 'query comp= — ${err.msg()}'), false
	}
	// §6.5 (cx-platform-store#42): the served store's indexes seek too
	mut report := report0
	comp1 := if lms := store_for_guard(local) { store_range_rewrite(lms, comp0, mut report) } else { comp0 }
	// cx-platform-store#93: a source read only as `$v@name` is a column scan; a
	// joined table that is not one is read once per statement
	comp := store_colscan_rewrite(comp1, mut bindings)
	return StorePlanarBound{
		comp:     &cx.ProgramForComp{
			...comp
		}
		bindings: bindings
	}, cx.mk_scalar_node(cx.ScalarNode{}), true
}

// store_planar_scan_paths names the paths a comp= query's BIND would read as column scans
// (cx-platform-store#108 slice L): the bind's own steps up to the scan plan — parse,
// membership, the rewrites, store_colscan_plan / _decide — with no document read, under a
// short hold of the op lock. The Postgres wire makes the visit those paths need before it
// takes its hold for the bind (store_visit_ahead). Empty when the bind would refuse, the
// store keeps no column cache, or no source is a column scan.
fn store_planar_scan_paths(local cx.Node, src string) []string {
	mut out := []string{}
	lms := store_for_guard(local) or { return out }
	if lms.col_cache == unsafe { nil } {
		return out
	}
	prog := cx.parse_program(src) or { return out }
	if _ := code.planar_membership(prog) {
		return out
	}
	slices := code.planar_extract_slices(prog) or { return out }
	mut bindings := map[string]cx.Node{}
	for s in slices {
		if s.kind != 'store' {
			return out
		}
		bindings[s.handle] = local
	}
	comp0, report0 := code.planar_rewrite(prog) or { return out }
	mut report := report0
	mut m := unsafe { lms }
	store_lock_enter(mut m)
	comp1 := store_range_rewrite(lms, comp0, mut report)
	mut plan := store_colscan_plan(comp1)
	store_colscan_decide(mut plan, bindings)
	store_lock_exit(mut m)
	for d in plan {
		if d.ok && d.path !in out {
			out << d.path
		}
	}
	return out
}

// run is the RUN half: the comprehension over its bound sources
fn (b StorePlanarBound) run() cx.Node {
	mut env := code.new_sandbox_env()
	return code.planar_query_execute(cx.ProgramNode(*b.comp), b.bindings, mut env)
}

// reads_no_store: the bound comprehension reads nothing of the store as it runs —
// no store verb is called in its text, and every `$name` it reads is bound to a
// shaped record list (a column scan's list: sealed, immutable, held by the
// collector for as long as the run references it, whatever the col-cache drops
// meanwhile). A source left on $store:source, a hoisted document read, an index
// seek, or the store handle itself keeps the whole-run hold (piece C item 3).
fn (b StorePlanarBound) reads_no_store() bool {
	if b.comp == unsafe { nil } {
		return false
	}
	text := cx.program_node_to_source(cx.ProgramNode(*b.comp))
	if text.contains('store:') {
		return false
	}
	toks := cx.tokenize(text) or { return false }
	for i, t in toks {
		if t.kind != .dollar || i + 1 >= toks.len {
			continue
		}
		v := toks[i + 1]
		if v.kind != .ident || !store_colscan_adjacent(t, v) {
			continue
		}
		bv := b.bindings[v.text] or { continue }
		if _ := bv.shaped_record_list() {
			continue
		}
		return false
	}
	return true
}

// store_planar_rows_of is a relation as its typed rows: (rows, err, ok)
fn store_planar_rows_of(r cx.Node) ([]cx.Node, cx.Node, bool) {
	if is_err_value(r) {
		return []cx.Node{}, r, false
	}
	if r.is_element() && r.element().name == '__cx_seq__' {
		// the multi-row relation (an empty one sends no frames, just eos).
		return r.element().items.clone(), cx.mk_scalar_node(cx.ScalarNode{}), true
	}
	return [r], cx.mk_scalar_node(cx.ScalarNode{}), true
}

// store_server_query_planar_items renders a comp= wire query's relation as
// per-frame `[item [body::bytes 0x…]]` envelopes — each row rides FRAMED
// ast_bin (the doc-body lane: typed, byte-exact end-to-end — a text lane
// would collapse scalar rows to text nodes). The client unwraps; remote ≡
// local byte-identity. (items, err, ok).
fn store_server_query_planar_items(local cx.Node, src string) ([]string, cx.Node, bool) {
	rows, rerr, rok := store_server_query_planar_rows(local, src)
	if !rok {
		return []string{}, rerr, false
	}
	return store_planar_wrap_rows(rows), cx.mk_scalar_node(cx.ScalarNode{}), true
}

// store_server_query_planar_rows is a comp= query's relation as its typed
// rows, in the relation's order — what `query comp=` streams one per frame
// and what the §4.4 document pushdown family (query-fold / query-map) folds
// or maps. (rows, err, ok).
fn store_server_query_planar_rows(local cx.Node, src string) ([]cx.Node, cx.Node, bool) {
	return store_planar_rows_of(store_server_query_planar(local, src))
}

// store_planar_wrap_rows images each typed row as one `[item [body::bytes
// 0x…]]` envelope (the row-env framing store_planar_unwrap_item reverses).
fn store_planar_wrap_rows(rows []cx.Node) []string {
	mut items := []string{}
	for it in rows {
		bin := cx.emit_ast_bin(cx.Document{
			elements: [
				cx.mk_element(cx.Element{
					name:  'row-env'
					items: [it]
				}),
			]
		})
		items << '[item [body::bytes 0x${bin.hex()}]]'
	}
	return items
}

// store_planar_unwrap_item decodes one wire `[item [body::bytes 0x…]]`
// envelope back into the typed row.
fn store_planar_unwrap_item(ev cx.Element) ?cx.Node {
	body := sx_bytes_child(ev, 'body')?
	doc := cx.bin_to_doc(body) or { return none }
	if doc.elements.len == 1 {
		env := doc.elements[0]
		if env.is_element() && env.element().name == 'row-env' && env.element().items.len == 1 {
			return env.element().items[0]
		}
	}
	return none
}
