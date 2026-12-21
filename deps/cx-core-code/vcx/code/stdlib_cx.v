@[has_globals]
module code

import cx
import sync

// stdlib_cx.v — the `cx:` self-host module surface (spec/03-approved/stdlib/cx.md §2.1).
//
// #437: nine of the ten "Core (always available)" functions had engine
// machinery but no module dispatch. This file wires the real functions:
//
//   cx:serialize    value → concrete-syntax text (grammar.ebnf bytes)
//   cx:canonical    value → strict canonical text (canonical.md §1.2)
//   cx:hash         value → SHA-256 hex of the strict canonical bytes
//   cx:diff         (a, b) → diff value (a [diff [change …]…] tree)
//   cx:patch        (value, diff) → patched value (apply is diff's inverse)
//   cx:to-format    (value, fmt) → text in the registry format
//   cx:from-format  (text, fmt) → parsed value
//   cx:equal        (a, b) → bool (canonical-aware, anchor/ID-resolving)
//   cx:select       (value, path) → sequence (runtime CXPath string)
//
// #1351 adds the one analysis verb the runtime alone can answer:
//
//   cx:carries-err  (text) → bool — does this RENDERED output carry an
//                   err value anywhere in it? Backed by the single
//                   text-side implementation `output_carries_err`
//                   (eval.v:505), beside the value-side
//                   `result_carries_err`.
//
// `cx:parse` (the tenth) lives in the codec registry dispatch
// (stdlib_codec.v → vcx/cx/codec.v codec_parse_node).
//
// Activation is "Always — no [?lib] required" (modules/cx.md §1): the
// dispatch hook accepts BOTH the namespaced `cx:<fn>` form and the flat
// `cx-<fn>` alias (mirroring `[$cx:parse]` / `[$cx-parse]`, §4), and is
// chained into the env-aware call fallback so it works with or without
// `[?lib 'cx-stdlib/cx']` (whose [?def] bodies forward to the flat names).
//
// String-as-source pivot: `cx:canonical` / `cx:hash` / `cx:equal` /
// `cx:diff` / `cx:patch` / `cx:to-format` / `cx:select` accept EITHER a
// CXDM value or a string of CX source text — a string argument reads as
// source (the CLI verbs `cx canonical` / `cx hash` / `cx eq` / `cx diff`
// operate on source text; this keeps the module functions verb-agreeing
// and makes the §4 identity `cx:serialize(cx:parse($t)) ≡ cx:canonical($t)`
// well-typed for a string $t). `cx:serialize` / `cx:from-format` keep
// pure value/text semantics (a string VALUE serializes as a quoted
// scalar; from-format's TEXT is always source).
//
// Error codes (modules/cx.md §6): CXER4100 malformed CX source, CXER4101
// non-serializable value, CXER4102 diff cannot apply, CXER4103 unknown
// format, CXER4104 not representable, CXER4105 source-format parse
// failure, CXER4106 malformed CXPath.

// ── dispatch ──────────────────────────────────────────────────────────────────

// cx_module_stdlib_builtin_env dispatches the §2.1 function surface.
// Env-aware because cx:select evaluates its runtime CXPath through the
// SAME inline binding-path engine (walk_binding_path_seq) the language
// uses for `$v//x` — so `[$cx:select $v "//x"]` ≡ `$v//x` by construction.
fn cx_module_stdlib_builtin_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	if !name.starts_with('cx:') && !name.starts_with('cx-') {
		return none
	}
	local := name[3..]
	match local {
		'serialize' { return cx_mod_serialize(args) }
		'canonical' { return cx_mod_canonical(args) }
		'ast' { return cx_mod_ast(args) }
		'schema-of' { return cx_mod_schema_of(args) }
		'schema-compat' { return cx_mod_schema_compat(args, mut env) }
		'hash' { return cx_mod_hash(args) }
		'version' { return cx_mod_version(args) }
		'env' { return cx_mod_env(args) }
		'builtins' { return cx_mod_builtins(args) }
		'computation-id' { return cx_mod_computation_id(args) }
		'plan-address' { return cx_mod_plan_address(args) }
		'plan-report' { return cx_mod_plan_report(args) }
		'equal' { return cx_mod_equal(args) }
		'type-binding' { return cx_mod_type_binding(args) }
		'type-binding-verify' { return cx_mod_type_binding_verify(args) }
		'diff' { return cx_mod_diff(args) }
		'patch' { return cx_mod_patch(args) }
		'merge' { return cx_mod_merge(args) }
		'to-format' { return cx_mod_to_format(args) }
		'from-format' { return cx_mod_from_format(args) }
		'select' { return cx_mod_select(args, mut env) }
		'propose' { return cx_mod_propose(args, mut env) }
		// §2.2 eval + analysis / §2.3 transform (#940, VC-6). The two
		// string-eval arms are env-aware; their wrappers convert a raise from
		// inside the sandbox into an err VALUE, because a `!` propagated out
		// of THIS function becomes `none` and the chain then reports
		// `no callable "cx:eval"` — see cx_mod_eval in dynamic_construction.v.
		'eval' {
			if e := cx_mod_eval_opts_check('[\$cx:eval]', args) {
				return e
			}
			return cx_mod_eval(args, mut env)
		}
		'render' {
			if e := cx_mod_eval_opts_check('[\$cx:render]', args) {
				return e
			}
			return cx_mod_render(args, mut env)
		}
		'validate' { return cx_mod_validate(args) }
		'anchors' { return cx_mod_anchors(args) }
		'ids' { return cx_mod_ids(args) }
		'references' { return cx_mod_references(args) }
		'resolve-includes' { return cx_mod_resolve_includes(args) }
		'strip-comments' { return cx_mod_strip_comments(args) }
		'strip-attrs' { return cx_mod_strip_attrs(args) }
		// #1351 — the err-result rule over RENDERED TEXT, published once.
		'carries-err' { return cx_mod_carries_err(args) }
		// cx-private#1812 gap-181 — `cx lint` as a verb (GAPS-1).
		'lint' { return cx_mod_lint(args) }
		'pretty-print' { return cx_mod_pretty_print(args) }
		// cx-core-code#457 — two whole-element questions in one walk each,
		// no string built (stdlib_cx_scan.v)
		'texts-contain-any' { return cx_mod_texts_contain_any(args) }
		'children-named' { return cx_mod_children_named(args) }
		else { return none }
	}
}

// ── closed option key sets (README §4.1, cx-private#1812, case cx-184; RULED: GAPS-1)
//
// cx:eval's (and, through it, cx:render's) `$opts` takes `max-depth` (cx.md
// §3.3); cx:propose's `$opts` takes `idempotency-key`, `tenant`, `via` (cx.md
// §cx:propose). A key outside the set is refused by name under CXER0100 —
// only a `{…}` map is read, so only a `{…}` map is checked. The `$context`
// map of cx:eval / cx:render and cx:propose's args map are NOT options: the
// first binds the caller's own names (§3), the second is the command's
// parameter record, refused key-by-key by the binder.
const cx_eval_opt_keys = ['max-depth']
const cx_propose_opt_keys = ['idempotency-key', 'tenant', 'via']

fn cx_mod_eval_opts_check(verb string, args []cx.Node) ?cx.Node {
	if args.len > 2 && args[2].is_map_node() {
		return opts_refuse_unknown(verb, 'cx-err:CXER0100', args[2], cx_eval_opt_keys)
	}
	return none
}

// ── cx:propose — the proposal-value constructor (stream 6 W6, L113) ─────────
//
// `[$cx:propose <command-fn> <args-map> <opts-map>?]` constructs the
// PROPOSAL VALUE for a command call WITHOUT executing it: the engine
// half of propose mode (the boundary decides the mode; approval +
// commit are cx-platform/authz-store's, §2.5 there — RS-13 split them
// out of authz, whose §3.10 still carries the disposition chain). The
// value carries:
//   [command tier1=… code=…]   — Tier-1 of the def TEXT is the TRUST
//                                 key (L139); Tier-2 rides for
//                                 cache/equivalence only.
//   [args {…}]                  — the param-name → value record AFTER
//                                 defaulting (one key basis with the
//                                 idempotency machinery).
//   [effects …]                 — the resolved effect set (v1:
//                                 resolved == declared, scopes as
//                                 declared — the honest note).
//   [preconditions [ok …]…]     — each predicate EVALUATED at propose;
//                                 a FALSE one refuses the proposal
//                                 (CXER4112 — nothing coherent to
//                                 approve); commit re-evaluates and
//                                 divergence refuses there.
//   [via …]                     — the authority basis, opts-supplied.
//   [idempotency-key …]         — explicit (opts) or derived; present
//                                 only for [idempotent] commands or an
//                                 explicit key.
//   [tenant …]                  — opts-supplied ('' default).
// The proposal is an ORDINARY CX value: its Tier-1 address (cx:hash)
// is what an approval binds — a re-lowering with different args is a
// DIFFERENT proposal (tamper = address movement).
fn cx_mod_propose(args []cx.Node, mut env MatchEnv) cx.Node {
	if args.len < 2 || args.len > 3 {
		return mk_err('cx-err:CXER4111', 'E_CX_PROPOSAL_INVALID: cx:propose requires (command-fn, args-map, opts-map?) (cx-err:CXER4111)')
	}
	fnv := args[0]
	if !is_fn_value(fnv) {
		return mk_err('cx-err:CXER4111', 'E_CX_PROPOSAL_INVALID: cx:propose argument 1 must be a command function value (cx-err:CXER4111)')
	}
	id := closure_id_of(fnv) or {
		return mk_err('cx-err:CXER4111', 'E_CX_PROPOSAL_INVALID: cx:propose could not resolve the function value (cx-err:CXER4111)')
	}
	cl := resolve_closure(fnv, env) or {
		return mk_err('cx-err:CXER4111', 'E_CX_PROPOSAL_INVALID: cx:propose could not resolve `${id}` to a definition (cx-err:CXER4111)')
	}
	if cl.command_meta() == unsafe { nil } || !cl.has_effects {
		return mk_err('cx-err:CXER4111', 'E_CX_PROPOSAL_INVALID: `${id}` is not a command — a command def carries an [effects …] clause (code.md §12.2.7) (cx-err:CXER4111)')
	}
	meta := cl.command_meta()
	// args-map → the §5 NAME-KEYED record: each key binds its param by NAME
	// (positional or named alike — the record is name-keyed over the whole
	// parameter list; defaults fill; unknown keys refuse loud). Stream 18 W2:
	// the general call surface binds positionals by position only, so the
	// propose/commit seam gets its own record builder.
	if !args[1].is_map_node() {
		return mk_err('cx-err:CXER4111', 'E_CX_PROPOSAL_INVALID: cx:propose argument 2 must be an args MAP (param-name → value) (cx-err:CXER4111)')
	}
	record := map_value_to_bindings(args[1])
	mut call_env := build_param_call_env_record(cl, record, mut env) or {
		return mk_err('cx-err:CXER4111', 'E_CX_PROPOSAL_INVALID: args do not bind `${id}`: ${err.msg()} (cx-err:CXER4111)')
	}
	// opts
	mut explicit_key := ''
	mut tenant := ''
	mut via := ?cx.Node(none)
	if args.len > 2 {
		if args[2].is_map_node() {
			if oe := opts_refuse_unknown('[\$cx:propose]', 'cx-err:CXER0100', args[2],
				cx_propose_opt_keys)
			{
				return oe
			}
		}
		for e in args[2].map_entries() {
			match e.key_str() {
				'idempotency-key' {
					if e.value.is_scalar_node() {
						explicit_key = cx.scalar_value_str_public(e.value.scalar_value())
					}
				}
				'tenant' {
					if e.value.is_scalar_node() {
						tenant = cx.scalar_value_str_public(e.value.scalar_value())
					}
				}
				'via' {
					via = e.value
				}
				else {}
			}
		}
	}
	// preconditions — evaluated at propose over the bound frame; FALSE
	// refuses (R16: nothing coherent to approve). Recorded verbatim.
	mut pre_items := []cx.Node{}
	for src in meta.preconditions {
		prog := code_parse_program(src) or {
			return mk_err('cx-err:CXER4111', 'E_CX_PROPOSAL_INVALID: precondition `${src}` does not parse: ${err.msg()} (cx-err:CXER4111)')
		}
		r := eval_node(prog.body, mut call_env) or {
			return mk_err('cx-err:CXER4112', 'E_CX_PRECONDITION_FAILED: precondition `${src}` faulted at propose: ${err.msg()} (cx-err:CXER4112)')
		}
		ok := node_ebv(r) or { false }
		if !ok {
			return mk_err('cx-err:CXER4112', 'E_CX_PRECONDITION_FAILED: precondition `${src}` is false at propose — the proposal is refused (cx-err:CXER4112)')
		}
		pre_items << cx.mk_element(cx.Element{
			name:  'ok'
			items: [codec_str_node(src)]
		})
	}
	// normalized args record — param order (the def's own, deterministic).
	mut arg_entries := []cx.MapEntry{}
	for spec in cl.param_specs {
		if v := call_env.bind_get(spec.name) {
			arg_entries << cx.mk_entry(spec.name, v)
		}
	}
	args_map := cx.mk_map(arg_entries)
	// resolved effect set (v1: resolved == declared, scopes as declared).
	mut eff_items := []cx.Node{}
	for item in meta.effects_items {
		mut sc := []cx.Node{}
		for sscope in item.scopes {
			sc << codec_str_node(sscope)
		}
		eff_items << cx.mk_element(cx.Element{
			name:  item.cap
			items: sc
		})
	}
	// idempotency key: explicit wins; derived only for [idempotent].
	mut key := ''
	if explicit_key != '' {
		key = 'x:' + explicit_key
	} else if cl.is_idempotent {
		key = idem_derive_key(cl, call_env)
	}
	mut items := [
		cx.mk_element(cx.Element{
			name:  'command'
			attrs: [
				cx.Attribute{
					name:  'tier1'
					value: cx.sv_of(meta.src_addr)
				},
				cx.Attribute{
					name:  'code'
					value: cx.sv_of(meta.code_addr)
				},
			]
		}),
		cx.mk_element(cx.Element{
			name:  'args'
			items: [args_map]
		}),
		cx.mk_element(cx.Element{
			name:  'effects'
			items: eff_items
		}),
		cx.mk_element(cx.Element{
			name:  'preconditions'
			items: pre_items
		}),
	]
	if v := via {
		items << cx.mk_element(cx.Element{
			name:  'via'
			items: [v]
		})
	}
	if key != '' {
		items << cx.mk_element(cx.Element{
			name:  'idempotency-key'
			items: [codec_str_node(key)]
		})
	}
	items << cx.mk_element(cx.Element{
		name:  'tenant'
		items: [codec_str_node(tenant)]
	})
	return cx.mk_element(cx.Element{
		name:  'proposal'
		items: items
	})
}

// cx_mod_computation_id returns the COMPUTATION IDENTITY of a `[?def …]`
// source — "same function?" — as the distinct claim element
// `[computation-id sha2-256:<hex>]`. F1/A1 (2026-08-08): computation identity
// is a derived equivalence relation (alpha/name/comment/format-invariant),
// used only as an index or a recompute-and-refuse verification claim — NEVER
// an object address. The claim rides as this distinct element so it can never
// be mistaken for, or parsed as, a document address (the confusability that
// let the pre-F1 `code:`-address wart form). Pure: the hash is a function of
// the normalized program text alone (code-identity.md §2), no store, no
// effects.
fn cx_mod_computation_id(args []cx.Node) cx.Node {
	if args.len != 1 {
		return mk_err('cx-err:CXER0100', 'cx:computation-id requires exactly one [?def …] source argument')
	}
	src := cx_mod_value_source(args[0]) or {
		return mk_err('cx-err:CXER4101', 'cx:computation-id: ${err.msg()}')
	}
	hash := cx_code_tier2_hash(src) or {
		return mk_err('cx-err:CXER0100', 'cx:computation-id: ${err.msg()}')
	}
	// A1 (2026-08-08): the claim is a DISTINCT scalar token, spelled
	// `computes-as:<algo>:<hex>` — never the bare `<algo>:<hex>` document-address
	// form (indistinguishable at a glance) and never the retired `code:` address.
	// A string scalar so value-equality ($eq / $cx:equal) compares the claim by
	// content, exactly as the pre-F1 bare-hash string did. `hash` already carries
	// the `<algo>:<hex>` tag from cx_code_tier2_hash.
	return cx.mk_string('computes-as:${hash}')
}

// cx_mod_plan_address returns the PLAN ADDRESS of a planar comprehension —
// the caching-identity tier ABOVE E1 text identity (code.md §7.9, stream-2
// ruling L93) — as the distinct token `plan:<algo>:<hex>` (never a document
// address: the tagged-address reader refuses `plan` as an algorithm; never
// a `computes-as:` claim). This function is the §7.8 membership test's
// canonical runtime consumer: a non-member returns the typed
// cx-err:CXER0120 E_NOT_PLANAR whose message names the violated point —
// never a silent fallback. Pure: the address is a function of the source
// text alone (parse → membership → canonical plan encoding → hash), no
// store, no effects.
fn cx_mod_plan_address(args []cx.Node) cx.Node {
	if args.len != 1 {
		return mk_err('cx-err:CXER0100', 'cx:plan-address requires exactly one comprehension source argument')
	}
	src := cx_mod_value_source(args[0]) or {
		return mk_err('cx-err:CXER4101', 'cx:plan-address: ${err.msg()}')
	}
	prog := code_parse_program(src) or {
		return mk_err('cx-err:CXER4100', 'cx:plan-address: malformed CX source: ${err.msg()}')
	}
	if r := planar_membership(prog) {
		return planar_refusal_err(r)
	}
	addr := plan_address_of_node(prog) or {
		// unreachable after the membership gate above; loud if it ever is.
		return mk_err(planar_err_code, 'cx:plan-address: ${err.msg()}')
	}
	return cx.mk_string(addr)
}

// ── argument helpers ──────────────────────────────────────────────────────────

// cx_mod_source_text returns the text of a string-typed value (a string
// scalar or a text node) — the shapes the string-as-source pivot reads
// as CX source. Atoms and every other kind return none.
fn cx_mod_source_text(n cx.Node) ?string {
	if n.is_text_node() {
		n_txt := n.text_node()
		return n_txt.value
	}
	if n.is_scalar_node() {
		if n.scalar_kind() == cx.ScalarType.string_type {
			v := n.scalar_value()
			if v.is_string() {
				return v.string_value()
			}
		}
	}
	return none
}

// cx_mod_value_doc_source is the document a VALUE is, for the verbs that take
// a value as a value — cx:canonical, cx:hash, cx:equal (cx-core-code#22,
// canonical.md §1.2/§2.6a): a string is the string (its canonical bytes are
// the quoted scalar), never source text read as a document, so '7' and 7 are
// two addresses. A caller holding source text writes [$cx:hash [$cx:parse
// $text]]. The source-text pivot stays on the verbs whose input is source text
// by contract (cx:plan-address, cx:computation-id) and diff/patch/select.
fn cx_mod_value_doc_source(n cx.Node) !string {
	if n.is_scalar_node() && n.scalar_kind() == cx.ScalarType.string_type {
		return cx.codec_emit_node('cx', n, false)!
	}
	if n.is_text_node() {
		return cx.codec_emit_node('cx', cx.mk_scalar(cx.ScalarType.string_type, cx.sv_of(n.text_node().value)),
			false)!
	}
	return cx_mod_value_source(n)
}

// cx_mod_value_source projects an argument to CX source text: a string
// value IS the source; any other value serializes through the cx codec.
fn cx_mod_value_source(n cx.Node) !string {
	if s := cx_mod_source_text(n) {
		return s
	}
	// RULED: 1363-b — a `[?quote]` value's source IS its lowered source form
	// (canonical.md §11.4, semantic_value_model.md §2 L78), so cx:canonical,
	// cx:hash and cx:equal read authorable CX instead of the reserved-prefix
	// lift they used to hand the parser (CXER4100 carrying E210).
	if img := quote_lift_image(n) {
		return img
	}
	if cx_mod_contains_closure(n) {
		return error('a function value is not serialisable')
	}
	return cx.codec_emit_node('cx', cx_mod_lower_value(n), false)!
}

// cx_mod_lower_value rewrites evaluator-internal collection envelopes
// (`__cx_seq__` / `__cx_arr__` marker elements, map values, and lazy
// iterators) into the plain CXDM collection nodes before a value crosses
// into the data-codec layer (#564): the cx module has no knowledge of the
// evaluator's marker spellings, so an unlowered envelope emits as a
// literal `[__cx_seq__ …]` element — leaking an internal name into the
// serialized surface and breaking `serialize ∘ parse` identity for any
// value built from a sequence of elements (e.g. a `[?for]` body handed to
// `[?element]`). The renderer (render_element_to) unwraps the same
// markers for display; this is the codec-lane twin of that rule.
fn cx_mod_lower_value(n cx.Node) cx.Node {
	match n.kind() {
		.element {
			n_el := n.element()
			// #566: the ANONYMOUS wrapper (name == '', the multi-value shape a
			// [?for] comprehension yields) is a sequence in body position —
			// program-conc-018 pins the paren form, render_body_item_to emits
			// it as `(…)`, and walk_binding_path_seq expands it as a node-set.
			// Unlowered, the codec emitted it as a NAMELESS element `[ … ]`,
			// so put-doc (render lane) and cx:serialize (codec lane) disagreed
			// on the text form and the collection kind flipped through the
			// store. Attr-less only: a named-but-empty spelling never carries
			// attrs when it is the evaluator's wrapper.
			if n_el.name == '' && n_el.attrs.len == 0 {
				return cx.mk_sequence_node(cx.SequenceNode{ items: n_el.items.map(cx_mod_lower_value(it)) })
			}
			// I1 row 7 (#708, L85): Lane 1 is an INERT side-band EXCLUDED
			// from identity — the `[?meta]` wrapper must never reach the
			// codec surface. Unlowered it emitted as a literal
			// `[__cx_meta__ …]` element, so cx:hash / cx:equal /
			// cx:serialize of a meta-annotated value diverged from the
			// bare value — on the exact bytes that feed address-bound
			// approvals. The display renderer (render_element_to) already
			// unwraps; this is the codec-lane twin, at the ONE lowering
			// chokepoint (code.md §4.2).
			if n_el.name == meta_marker_name {
				if n_el.items.len >= 1 {
					return cx_mod_lower_value(n_el.items[0])
				}
				return cx.mk_text_node(cx.TextNode{})
			}
			if n_el.name == seq_marker_name {
				return cx.mk_sequence_node(cx.SequenceNode{ items: n_el.items.map(cx_mod_lower_value(it)) })
			}
			if n_el.name == arr_marker_name {
				return cx.mk_array_node(cx.ArrayNode{ items: n_el.items.map(cx_mod_lower_value(it)) })
			}
			// RULED: 1363-b — a quote value riding INSIDE a larger value
			// lowers to the parse of its source form, so no reserved-prefix
			// name reaches serialized bytes on the codec lane either. A
			// source the data reader declines keeps the lift untouched.
			if lowered := quote_lift_lowered(n) {
				return lowered
			}
			mut e := *n.element()
			e.items = n_el.items.map(cx_mod_lower_value(it))
			// cx-core-code#77: an element whose body is one bytes value
			// carries the `::bytes` head ascription the data reader reads it
			// from (`[c::bytes 0x41ff]`) — no bytes image auto-types to bytes
			// (`0x41ff` bare is the hex INT), so unascribed the canonical
			// text of `[x [$bytes:from-hex "41ff"]]` re-read as `[x 16895]`.
			if (e.data_type() or { '' }) == '' && e.items.len == 1 && e.items[0].is_scalar_node()
				&& e.items[0].scalar_kind() == .bytes_type {
				e.set_data_type('bytes')
			}
			return cx.mk_element(e)
		}
		.sequence_node {
			n_seq := n.sequence_node()
			return cx.mk_sequence_node(cx.SequenceNode{ items: n_seq.items.map(cx_mod_lower_value(it)) })
		}
		.array_node {
			n_arr := n.array_node()
			return cx.mk_array_node(cx.ArrayNode{ items: n_arr.items.map(cx_mod_lower_value(it)) })
		}
		.map_node {
			n_mp := n.map_node()
			mut entries := []cx.MapEntry{cap: n_mp.len()}
			for en in n_mp.entries() {
				entries << cx.MapEntry{ key_type: en.key_type, key_value: en.key_value, value: if en.is_decl() { en.value } else { cx_mod_lower_value(en.value) } }
			}
			return cx.mk_map_node(cx.MapNode{ es: entries })
		}
		.iterator_node {
			// materialize at the codec boundary — the memo is force-pulled
			// so the emitted sequence is the iterator's full item list.
			return cx.mk_sequence_node(cx.SequenceNode{ items: iterate(n).map(cx_mod_lower_value(it)) })
		}
		else {
			return n
		}
	}
}

// cx_mod_contains_closure deep-checks for a function value (closure
// sentinel) — no faithful data round-trip exists for it (CXER4101).
//
// #1147: the WALK is `cx.contains_fn_value` now, not a second copy. The copy
// that lived here descended ELEMENT ITEMS only, so it missed a callable held
// in a `cx.MapNode`, `SequenceNode`, `ArrayNode` or `DocumentNode` — and the
// map case is precisely the op-table idiom FE-1 made ordinary. `cx:serialize`
// keeps its OWN code (`CXER4101`, the module's documented band in
// spec/03-approved/stdlib/cx.md; pinned by conformance/stdlib/cx.cxd) rather than the
// generic CXER0291: this is a module contract, and the widened scan means it now
// answers 4101 for a nested callable too instead of one code at the top level
// and another from the codec seam underneath.
fn cx_mod_contains_closure(n cx.Node) bool {
	return cx.contains_fn_value(n)
}

// cx_mod_contains_iterator / cx_mod_contains_secret — the other two E1
// totality classes (I1 row 14, semantic_value_model §2, audit C4):
// identity acquisition REFUSES, never falls back. An iterator's identity
// would depend on consumption state (and an infinite source would hang
// the hash path); a secret-bearing value has NO Tier-1 address — hashing
// the plaintext would make every address a secret-confirmation oracle,
// hashing the redacted form would give two different secrets one address.
fn cx_mod_contains_iterator(n cx.Node) bool {
	if n.is_iterator_node() {
		return true
	}
	if n.is_element() {
		n_el := n.element()
		for it in n_el.items {
			if cx_mod_contains_iterator(it) {
				return true
			}
		}
	}
	if n.is_sequence_node() {
		n_seq := n.sequence_node()
		for it in n_seq.items {
			if cx_mod_contains_iterator(it) {
				return true
			}
		}
	}
	return false
}

fn cx_mod_contains_secret(n cx.Node) bool {
	if n.is_element() {
		n_el := n.element()
		if n_el.name == secret_marker_name {
			return true
		}
		for it in n_el.items {
			if cx_mod_contains_secret(it) {
				return true
			}
		}
	}
	if n.is_sequence_node() {
		n_seq := n.sequence_node()
		for it in n_seq.items {
			if cx_mod_contains_secret(it) {
				return true
			}
		}
	}
	return false
}

fn cx_mod_bool_node(b bool) cx.Node {
	return cx.mk_bool(b)
}

// ── carries-err — the err-result rule, asked of RENDERED TEXT (#1351) ─────────
//
// `[$cx:carries-err TEXT] -> bool`. The ONE public face of
// `output_carries_err` (eval.v:505), which is itself the ONE text-side
// implementation of the question `result_carries_err` answers about a
// VALUE: does the run surface's rendering of a top-level result carry an
// err anywhere in it?
//
// Why the argument is TEXT and not a value (RULED: 1351-a1). Two
// predicates exist and only one of them is inexpressible in CX. The
// VALUE question — "does this err, or does any item of this sequence /
// array err" — is already writable as `[?match]` plus a walk, and
// `stdlib/supervise.cx`'s `sup--is-err` writes the non-recursive half
// today; it gets no second spelling here (RULED: 1351-a2). The TEXT
// question is a claim about how the RUN SURFACE renders a top-level
// result, and nothing in CX can inspect that — a CX tool that spawns
// `cx` as a child and reads its stdout back holds text and never a
// value. So the runtime publishes the byte contract, because the thing
// that renders the bytes is the only thing that can own the rule.
//
// It is a TOLERANCE test, and the converse must NOT be asserted:
// "carries an err ⇒ the run must have exited 1" is FALSE, because a
// literal err in a data document is DATA echoing itself and exits 0
// (`program-cast-null-error`). #1058 T1.1 measured that inversion as two
// false failures.
//
// Before this verb the rule had FIVE independent implementations, three
// of them prefix scanners over rendered text, and each of the two
// scanners needed four rounds of widening — every round failing on a
// different err POSITION rather than a different err (#1351).
fn cx_mod_carries_err(args []cx.Node) cx.Node {
	if args.len != 1 {
		return mk_err('cx-err:CXER0100', 'cx:carries-err requires exactly one TEXT argument')
	}
	text := cx_mod_source_text(args[0]) or {
		return mk_err('cx-err:CXER0100', 'cx:carries-err: TEXT must be a string of rendered output (the VALUE question is [?match] plus a walk, not this verb)')
	}
	return cx_mod_bool_node(output_carries_err(text))
}

// ── lint — `cx lint` asked of a source string (cx-private#1812 gap-181) ───────
//
// `[$cx:lint SOURCE] -> [sequence any]`. The CLI's lint core (Ring 0,
// cx.cx_text_lint) run over a source TEXT, answered as DATA, never as an
// [err] (code.md §9.1.1: a linter reports problems as an inspectable outcome):
// one `[refusal message=… line=L col=C code=…]` when the source would be
// refused — the reader, a directive's shape, a `[?def]` or `[?const]` body
// that does not parse — else one `[finding check=… severity=… message=…
// line=L col=C suggestion=…]` per finding, in lint's order. A clean source
// answers the empty sequence. Default options (every check, no schema or
// module scope), as `cx lint FILE` with no flags.
fn cx_mod_lint(args []cx.Node) cx.Node {
	if args.len != 1 {
		return mk_err('cx-err:CXER0100', 'cx:lint requires exactly one SOURCE argument')
	}
	text := cx_mod_source_text(args[0]) or {
		return mk_err('cx-err:CXER0100', 'cx:lint: SOURCE must be a string of CX source text')
	}
	findings := cx.cx_text_lint(text, cx.LintOptions{}) or {
		return cx.mk_element(cx.Element{
			name:  seq_marker_name
			items: [cx_mod_lint_refusal(err.msg())]
		})
	}
	mut items := []cx.Node{cap: findings.len}
	for f in findings {
		items << cx.mk_element(cx.Element{
			name:  'finding'
			attrs: [
				cx.Attribute{ name: 'check', value: cx.sv_of(f.check) },
				cx.Attribute{ name: 'severity', value: cx.sv_of(cx.severity_str_pub(f.severity)) },
				cx.Attribute{ name: 'message', value: cx.sv_of(f.message) },
				cx.Attribute{ name: 'line', value: cx.sv_of(i64(f.line)) },
				cx.Attribute{ name: 'col', value: cx.sv_of(i64(f.col)) },
				cx.Attribute{ name: 'suggestion', value: cx.sv_of(f.suggestion) },
			]
		})
	}
	return cx.mk_element(cx.Element{
		name:  seq_marker_name
		items: items
	})
}

// cx_mod_lint_refusal reads lint's refusal sentence — `L:C: sentence (code)`
// or `sentence … at line L:C` — into a `[refusal]` element; a part the
// sentence does not carry is left out rather than invented.
fn cx_mod_lint_refusal(msg string) cx.Node {
	mut attrs := [cx.Attribute{ name: 'message', value: cx.sv_of(msg) }]
	mut line := 0
	mut col := 0
	head := msg.all_before(': ')
	if head != msg && head.contains(':') {
		line = head.all_before(':').int()
		col = head.all_after(':').int()
	}
	if line <= 0 {
		if at := msg.last_index(' at line ') {
			lc := msg[at + ' at line '.len..].all_before(' ')
			line = lc.all_before(':').int()
			col = lc.all_after(':').all_before(',').int()
		}
	}
	if line > 0 {
		attrs << cx.Attribute{ name: 'line', value: cx.sv_of(i64(line)) }
		attrs << cx.Attribute{ name: 'col', value: cx.sv_of(i64(col)) }
	}
	if ci := msg.index('cx-err:CXER') {
		if ci + 15 <= msg.len {
			attrs << cx.Attribute{ name: 'code', value: cx.sv_of(msg[ci..ci + 15]) }
		}
	}
	return cx.mk_element(cx.Element{
		name:  'refusal'
		attrs: attrs
	})
}

// ── serialize / canonical / hash / equal ──────────────────────────────────────

fn cx_mod_serialize(args []cx.Node) cx.Node {
	if args.len != 1 {
		return mk_err('cx-err:CXER0100', 'cx:serialize requires exactly one VALUE argument')
	}
	if cx_mod_contains_closure(args[0]) {
		return mk_err('cx-err:CXER4101', 'cx:serialize: a function value is not serialisable')
	}
	// RULED: 1363-b — §11.4's "Closure over quote results": cx:serialize of a
	// `[?quote]` value is authorable canonical CX with holes spelt `$x`, so
	// `parse ∘ serialize` closes over it and quote → serialize → hash yields a
	// real Tier-1 address.
	if img := quote_lift_image(args[0]) {
		return codec_str_node(img + '\n')
	}
	out := cx.codec_emit_node('cx', cx_mod_lower_value(args[0]), false) or {
		return mk_err('cx-err:CXER4101', 'cx:serialize: ${err.msg()}')
	}
	// #807(f): the §4 normative identity serialize∘parse ≡ canonical
	// holds at the BYTE level — canonical text carries the trailing LF
	// (the stream-12 ruling), so serialize emits it too.
	if !out.ends_with('\n') {
		return codec_str_node(out + '\n')
	}
	return codec_str_node(out)
}

// ── cx:ast — the declaration-AST projection (stream 18, L146) ────────────────
//
// `[$cx:ast SOURCE]` parses SOURCE's module-declaration header — the
// same `[?lib]` / `[?def]` / `[?const]` scan the module loader runs at
// Pass 1 — and returns the ast.md program-AST JSON projection:
//
//   {"type":"Program","libs":[LibNode…],"consts":[ConstNode…],"defs":[DefNode…]}
//
// Arrays are omitted when empty (the ast.md omit-when-absent
// convention); a source with no declarations projects as
// {"type":"Program"}. Each DefNode carries the full [152] surface
// including the [152d–h] command clauses (effects / requires /
// preconditions / idempotent / compensates / requires-at) — the
// structured view the agent-tool projection (x/tools.cx) consumes;
// the CX-callable twin of what the loader / identity / LSP lanes
// read via cx.parse_def. Module BODY expressions are not part of
// this projection — the contract is the declaration header, exactly
// the set the module system itself extracts.
//
// Argument: a SOURCE STRING only (`[$cx:ast [$io:read-file "mod.cx"]]`).
// A directive-as-data value (a `//effects/..`-recovered def focus) is
// NOT accepted: its canonical serialization quotes the def-head text
// run, which is not program-parseable — the module-source lane is the
// projection lane; the data lane pairs by def name.
fn cx_mod_ast(args []cx.Node) cx.Node {
	if args.len != 1 {
		return mk_err('cx-err:CXER0100', 'cx:ast requires exactly one SOURCE argument')
	}
	src := cx_mod_source_text(args[0]) or {
		return mk_err('cx-err:CXER0100', 'cx:ast: SOURCE must be a string of CX source text (a value focus does not carry program-parseable def source — project from the module source)')
	}
	spans := module_loader_scan_spans(src) or {
		return mk_err('cx-err:CXER4100', 'cx:ast: malformed CX source: ${err.msg()}')
	}
	mut libs := []string{}
	mut consts := []string{}
	mut defs := []string{}
	mut docs := []string{}
	for sp in spans {
		match sp.kind {
			.lib {
				n := cx.parse_lib(sp.text) or {
					return mk_err('cx-err:CXER4100', 'cx:ast: [?lib] parse failed: ${err.msg()}')
				}
				libs << cx.lib_node_to_json(n)
			}
			.def {
				n := cx.parse_def(sp.text) or {
					return mk_err('cx-err:CXER4100', 'cx:ast: [?def] parse failed: ${err.msg()}')
				}
				defs << cx.def_node_to_json(n)
			}
			.const_ {
				n := cx.parse_const(sp.text) or {
					return mk_err('cx-err:CXER4100', 'cx:ast: [?const] parse failed: ${err.msg()}')
				}
				consts << cx.const_node_to_json(n)
			}
			.plain {
				// The module's top-level plain elements (co-located doc
				// blocks among them), as VERBATIM SOURCE SPANS — each span
				// parses cleanly as DATA on its own, where a whole-module
				// data parse chokes on program-bearing def bodies (the
				// stream-18 W5 finding). Consumers ([$cx:parse] per span)
				// pair fn-docs by name.
				docs << cx.json_str_public(sp.text)
			}
			.other_directive {}
		}
	}
	mut pairs := []string{}
	pairs << '"type":"Program"'
	if libs.len > 0 {
		pairs << '"libs":[${libs.join(',')}]'
	}
	if consts.len > 0 {
		pairs << '"consts":[${consts.join(',')}]'
	}
	if defs.len > 0 {
		pairs << '"defs":[${defs.join(',')}]'
	}
	if docs.len > 0 {
		pairs << '"docs":[${docs.join(',')}]'
	}
	return codec_str_node('{${pairs.join(',')}}')
}

// ── cx:schema-of — corpus shape inference as a pure function ────────────────
//
// The modules/cx.md §2.2 row (spec'd since the table's authoring; wired at
// stream 14 with the §11 infer→validate corpus family as its live
// consumer): `[$cx:schema-of $value]` synthesizes the deterministic
// open-mode .cxs (shape_inference.md §8 — the SAME engine as `cx schema
// infer`) and returns its TEXT (the schema's identity form).
// A SEQUENCE argument reads as a corpus (one inference over all items —
// the join lattice engages); any other value infers over itself alone.
// Element-rooted items only (inference synthesizes element schemas).
fn cx_mod_schema_of(args []cx.Node) cx.Node {
	if args.len != 1 && args.len != 2 {
		return mk_err('cx-err:CXER0100', 'cx:schema-of takes a VALUE and an optional OPTS map {enums: N, root: NAME}')
	}
	// cx-private#697 (schema.md §16 rules 2, 9): {enums: N} and {root: NAME}.
	mut opts := cx.SchemaInferOpts{}
	if args.len == 2 {
		o := meta_unwrap(args[1])
		if !o.is_map_node() {
			return mk_err('cx-err:CXER0100', 'cx:schema-of: OPTS is a map {enums: N, root: NAME}')
		}
		for e in o.map_node().entries() {
			k := cx.scalar_value_str_public(e.key_value)
			match k {
				'enums' {
					n := scalar_int(e.value) or {
						return mk_err('cx-err:CXER0100', 'cx:schema-of: enums is a positive int')
					}
					if n <= 0 {
						return mk_err('cx-err:CXER0100', 'cx:schema-of: enums is a positive int')
					}
					opts.enums = int(n)
				}
				'root' {
					rv := meta_unwrap(e.value)
					if !rv.is_scalar_node() {
						return mk_err('cx-err:CXER0100', 'cx:schema-of: root is a string')
					}
					opts.root = cx.scalar_value_str_public(rv.scalar_node().value)
				}
				else {
					return mk_err('cx-err:CXER0100', 'cx:schema-of: unknown option `${k}` (enums, root)')
				}
			}
		}
	}
	mut items := []cx.Node{}
	arg := args[0]
	if arg.is_element() && arg.element_head().name == seq_marker_name {
		arg_el := arg.element()
		items = arg_el.items.clone()
	} else if arg.is_sequence_node() {
		arg_seq := arg.sequence_node()
		items = arg_seq.items.clone()
	} else {
		items << arg
	}
	mut docs := []cx.Document{}
	for it in items {
		// rule 2: an element or one value (a parsed JSON object) per item
		docs << cx.Document{
			elements: [cx_mod_lower_value(it)]
		}
	}
	text := cx.schema_infer(docs, opts) or {
		return mk_err('cx-err:CXER4101', 'cx:schema-of: ${err.msg()}')
	}
	// Return the synthesized .cxs TEXT (a string): byte-exact (determinism
	// is string equality), engine-faithful (schema_infer emits text), and
	// it composes directly with register-schema / validate-against's .cxs
	// lane. (Returning a PARSED carrier was tried and refused: canonical
	// re-serialization quotes the .cxs barewords with their trailing
	// spaces — 'email ' — which the validator then cannot match; the text
	// is the schema's identity form.) Navigate via [$cx:parse] when needed.
	return codec_str_node(text)
}

// cx_mod_node_lane — cx-core-code#376: the Tier-1 address and strict-canonical
// bytes of a VALUE without serializing it and re-reading the serialization.
// The text lane (cx_mod_value_doc_source, then cx_text_canonical) emits the
// value as CX source, parses that source and runs the canonical passes over
// the parse: ~75 % of a six-field record's 15-18 us. For an element tree whose
// emission reads back as the same tree (cx_mod_render_exact: the class the
// store's put-doc already hashes this way, cx-platform-store
// store_render_exact), cx-core-data's node lane (cx_node_hash_doc) writes the
// same bytes from the nodes as they stand; it answers none for any node whose
// passes would write a part of it, and the caller takes the text lane. Same
// bytes and address as the text lane wherever it answers
// (cx_canonical_node_lane_test.v).
fn cx_mod_node_lane(n cx.Node) ?(string, string) {
	if !cx_mod_render_exact(n) {
		return none
	}
	return cx.cx_node_hash_doc(n)
}

// cx_mod_render_exact — `n` is an element tree the cx emitter writes as plain
// `[name a=v … child …]` and the data reader reads back as the same tree:
// plain names (a letter, then letters, digits, `-`, `_`: no prefix, so no
// `cx:` quote value, and no evaluator marker), no metadata or table,
// attributes that are untyped strings, inline-typed integers, bools, nulls,
// finite floats, or strings the reader types from their image (decimal, atom,
// date, datetime, time, bigint, duration, period; no ref), and items
// that are elements, or one text or plain string scalar that is not empty and
// has no white space at either end, or one such typed scalar alone
// (cx-private#2169: the admission table in cx_canonical_node_lane_test.v).
// Not bytes: the reader reads a `0x…` image alone as an int, so a bytes value's
// canonical form carries its `::bytes` ascription, which the text lane writes
// and the node lane does not (cx.cxd cx-194 / cx-196; test_d).
// Conservative: anything else (maps, sequences, arrays, closures, iterators,
// quote values, mixed content) answers false.
fn cx_mod_render_exact(n cx.Node) bool {
	if !n.is_element() {
		return false
	}
	e := n.element()
	if !cx_mod_plain_name(e.name) || !isnil(e.table) || !isnil(e.meta) {
		return false
	}
	for a in e.attrs {
		if !cx_mod_plain_name(a.name) || a.is_ref || !isnil(a.meta) {
			return false
		}
		if a.value.is_string() {
			// https://github.com/cx-home/cx-private/issues/2169: a string the reader types
			// inline from its image alone — a decimal, an atom (`:name`), a date, a
			// datetime, a time, a bigint, a duration, a period — is emitted in that
			// image and read back as the same typed value; whether a canonical pass would
			// move it is cx_node_hash_doc's to judge. Not bytes: `0x…` alone reads back as
			// an int, so a bytes value keeps its `::bytes` ascription on the text lane
			if a.has_dtype && a.dtype !in [.decimal_type, .atom_type, .date_type,
				.datetime_type, .time_type, .bigint_type, .duration_type, .period_type] {
				return false
			}
		} else if a.value.is_float() && a.has_dtype && a.dtype == .float_type {
			f := a.value.float_value()
			if f != f || f - f != 0.0 {
				return false
			}
		} else if !(a.value.is_int() && a.has_dtype && a.dtype == .int_type)
			&& !(a.value.is_bool() && a.has_dtype && a.dtype == .bool_type)
			&& !(a.value.is_null() && a.has_dtype && a.dtype == .null_type) {
			return false
		}
	}
	for it in e.items {
		if it.kind() == .text_node {
			if !(e.items.len == 1 && cx_mod_text_untrimmed(it.text_node().value)) {
				return false
			}
			continue
		}
		if it.kind() == .scalar_node && it.scalar_kind() == .string_type {
			v := it.scalar_value()
			if !(e.items.len == 1 && v.is_string() && cx_mod_text_untrimmed(v.string_value())) {
				return false
			}
			continue
		}
		// cx-private#2169: one scalar child the reader types from its image alone (an int,
		// a finite float, a bool, null, a decimal, an atom, a date, a datetime, a time,
		// a bigint, a duration, a period), alone in its element. Not bytes: `[x 0x41ff]`
		// reads back as the int 16895; the text lane writes `[x::bytes 0x41ff]`
		if it.kind() == .scalar_node {
			if e.items.len != 1 || it.scalar_kind() !in [.int_type, .float_type, .bool_type,
				.null_type, .decimal_type, .atom_type, .date_type, .datetime_type, .time_type,
				.bigint_type, .duration_type, .period_type] {
				return false
			}
			v := it.scalar_value()
			if v.is_float() {
				f := v.float_value()
				if f != f || f - f != 0.0 {
					return false
				}
			}
			continue
		}
		if !cx_mod_render_exact(it) {
			return false
		}
	}
	return true
}

fn cx_mod_text_untrimmed(t string) bool {
	return t.len > 0 && !cx_mod_space_byte(t[0]) && !cx_mod_space_byte(t[t.len - 1])
}

fn cx_mod_space_byte(c u8) bool {
	return c == ` ` || (c >= 9 && c <= 13)
}

fn cx_mod_plain_name(s string) bool {
	if s.len == 0 || !s[0].is_letter() {
		return false
	}
	for c in s {
		if !(c.is_letter() || c.is_digit() || c == `-` || c == `_`) {
			return false
		}
	}
	return true
}

fn cx_mod_canonical(args []cx.Node) cx.Node {
	if args.len != 1 {
		return mk_err('cx-err:CXER0100', 'cx:canonical requires exactly one VALUE argument')
	}
	// a value holding a PathNode has no data-reader re-read: its canonical
	// text is computed over its nodes (canonical.md §2.12, cx-core-data#10)
	if cx.node_contains_path(args[0]) {
		out := cx.cx_node_canonical(cx_mod_lower_value(args[0])) or {
			return mk_err('cx-err:CXER4100', 'cx:canonical: ${err.msg()}')
		}
		return codec_str_node(out)
	}
	// cx-core-code#376: a plain element tree takes cx-core-data's node lane
	if _, canon := cx_mod_node_lane(args[0]) {
		return codec_str_node(canon)
	}
	src := cx_mod_value_doc_source(args[0]) or {
		return mk_err('cx-err:CXER4101', 'cx:canonical: ${err.msg()}')
	}
	out := cx.cx_text_canonical(src) or {
		return mk_err('cx-err:CXER4100', 'cx:canonical: malformed CX source: ${err.msg()}')
	}
	return codec_str_node(out)
}

fn cx_mod_hash(args []cx.Node) cx.Node {
	if args.len != 1 {
		return mk_err('cx-err:CXER0100', 'cx:hash requires exactly one VALUE argument')
	}
	// I1 row 14 (E1 totality, audit C4): identity acquisition refuses the
	// three value classes with typed errors — closures (CXER4101, below
	// via value_source), iterators (CXER4117 — identity would depend on
	// consumption state), and secret-bearing values (CXER4118 — no Tier-1
	// address, by construction: neither plaintext-oracle nor
	// redacted-collision addresses exist).
	if cx_mod_contains_iterator(args[0]) {
		return mk_err('cx-err:CXER4117', 'cx:hash: an iterator has no Tier-1 address — its identity would depend on consumption state; materialize deliberately ([?to-sequence]) and hash the value (cx-err:CXER4117)')
	}
	if cx_mod_contains_secret(args[0]) {
		return mk_err('cx-err:CXER4118', 'cx:hash: a secret-bearing value has no Tier-1 address (plaintext would be a confirmation oracle; the redacted form would alias distinct secrets) (cx-err:CXER4118)')
	}
	if cx.node_contains_path(args[0]) {
		addr := cx.cx_node_hash(cx_mod_lower_value(args[0])) or {
			return mk_err('cx-err:CXER4100', 'cx:hash: ${err.msg()}')
		}
		return codec_str_node(addr)
	}
	// cx-core-code#376: a plain element tree takes cx-core-data's node lane
	if addr, _ := cx_mod_node_lane(args[0]) {
		return codec_str_node(addr)
	}
	src := cx_mod_value_doc_source(args[0]) or {
		return mk_err('cx-err:CXER4101', 'cx:hash: ${err.msg()}')
	}
	out := cx.cx_text_hash(src) or {
		return mk_err('cx-err:CXER4100', 'cx:hash: malformed CX source: ${err.msg()}')
	}
	return codec_str_node(out)
}

// ── type identity (E2/L82–L83, semantic_value_model §3, I5 stream 1) ─────────

// cx_mod_type_anchor_check enforces the L83 anchoring preconditions
// (fail-closed, the #702 posture): the schema loads clean, declares
// EXACTLY ONE type, and both that type and the header's `of` root name
// the subject's root element. One-type-per-schema-document is
// NORMATIVE for identity-anchoring schemas — multi-type documents stay
// legal for validation but CANNOT anchor (editing one type's schema
// must never move another type's identity).
fn cx_mod_type_anchor_check(subject_root string, schema_text string) ! {
	sm := cx.parse_schema(schema_text) or {
		return error('the schema fails to load: ${err.msg()}')
	}
	if sm.types.len != 1 {
		return error('the schema declares ${sm.types.len} types — an identity-anchoring schema document MUST declare exactly one (L83; multi-type schemas validate, they cannot anchor)')
	}
	mut only := ''
	for k, _ in sm.types {
		only = k
	}
	if only != subject_root {
		return error('the schema\'s one declared type is \'${only}\' but the subject\'s root element is \'${subject_root}\'')
	}
	if sm.root != '' && sm.root != subject_root {
		return error('the schema header\'s of=\'${sm.root}\' does not name the subject\'s root element \'${subject_root}\'')
	}
}

// cx_mod_elem_body_text reads an element's body as text (bareword or
// quoted scalar) — claim children like `[name order]` / `[schema
// 'sha2-256:…']` carry their payload this way.
fn cx_mod_elem_body_text(e cx.Element) ?string {
	for it in e.items {
		if s := cx_mod_source_text(it) {
			return s
		}
	}
	return none
}

struct TypeBindingFields {
	subject string // Tier-1 address of the subject value
	tname   string // the element/type name (the pair's name half)
	saddr   string // Tier-1 address of the schema document
}

// cx_mod_type_binding_fields extracts the three fields of a
// `[type-binding [subject hash=…] [name …] [schema …]]` claim.
fn cx_mod_type_binding_fields(n cx.Node) !TypeBindingFields {
	v := cx_mod_lower_value(n)
	if v.is_element() {
		v_el := v.element()
		if v_el.name != 'type-binding' {
			return error('claim root must be [type-binding], got [${v_el.name}]')
		}
		mut subject := ''
		mut tname := ''
		mut saddr := ''
		for it in v_el.items {
			if it.is_element() {
				it_el := it.element()
				match it_el.name {
					'subject' {
						for a in it_el.attrs {
							if a.name == 'hash' {
								subject = cx.scalar_value_str_public(a.value)
							}
						}
					}
					'name' {
						tname = cx_mod_elem_body_text(*it.element()) or { '' }
					}
					'schema' {
						saddr = cx_mod_elem_body_text(*it.element()) or { '' }
					}
					else {}
				}
			}
		}
		if subject == '' || tname == '' || saddr == '' {
			return error('claim must carry [subject hash=…], [name …], and [schema …]')
		}
		return TypeBindingFields{ subject: subject, tname: tname, saddr: saddr }
	}
	return error('claim must be a [type-binding] element')
}

// cx:type-binding(value, schema-text) — constructs the Lane-2 type
// identity claim `[type-binding [subject hash=…] [name …] [schema …]]`
// (semantic_value_model §3). The pair is recoverable-by-computation:
// the NAME comes from the subject's root element, the schema address
// from the schema text in force. Anchoring preconditions are enforced
// fail-closed (CXER4116); the E1 totality refusals propagate through
// the cx:hash acquisition path — a value with no Tier-1 address cannot
// anchor a type identity.
fn cx_mod_type_binding(args []cx.Node) cx.Node {
	if args.len != 2 {
		return mk_err('cx-err:CXER0100', 'cx:type-binding requires VALUE and SCHEMA-TEXT arguments')
	}
	schema_text := cx_mod_source_text(args[1]) or {
		return mk_err('cx-err:CXER0100', 'cx:type-binding: SCHEMA-TEXT must be a string')
	}
	// Tier-1 subject address — the SAME acquisition path as cx:hash, so
	// closure/iterator/secret refusals (CXER4101/4117/4118) propagate.
	hashed := cx_mod_hash([args[0]])
	if is_err_value(hashed) {
		return hashed
	}
	subject_hash := cx_mod_source_text(hashed) or {
		return mk_err('cx-err:CXER4116', 'cx:type-binding: subject address unreadable (internal)')
	}
	// The pair's NAME half: the subject's root element name.
	src := cx_mod_value_source(args[0]) or {
		return mk_err('cx-err:CXER4101', 'cx:type-binding: ${err.msg()}')
	}
	parsed := cx.codec_parse_node('cx', src) or {
		return mk_err('cx-err:CXER4100', 'cx:type-binding: malformed CX source: ${err.msg()}')
	}
	if !parsed.is_element() {
		return mk_err('cx-err:CXER4116', 'cx:type-binding: only an element value can anchor a type identity (the pair\'s name half is the root element name)')
	}
	root_name := (parsed.element()).name
	cx_mod_type_anchor_check(root_name, schema_text) or {
		return mk_err('cx-err:CXER4116', 'cx:type-binding: schema cannot anchor: ${err.msg()}')
	}
	sh := cx.schema_content_hash(schema_text) or {
		return mk_err('cx-err:CXER4116', 'cx:type-binding: schema cannot anchor: ${err.msg()}')
	}
	schema_addr := 'sha2-256:' + sh.hex()
	subj := cx.mk_element(cx.Element{
		name:  'subject'
		attrs: [cx.Attribute{ name: 'hash', value: cx.sv_of(subject_hash) }]
	})
	nm := cx.mk_element(cx.Element{ name: 'name', items: [cx.mk_text_node(cx.TextNode{ value: root_name })] })
	sc := cx.mk_element(cx.Element{ name: 'schema', items: [cx.mk_text_node(cx.TextNode{ value: schema_addr })] })
	return cx.mk_element(cx.Element{ name: 'type-binding', items: [subj, nm, sc] })
}

// cx:type-binding-verify(claim, value, schema-text) — fail-closed
// verification of a presented claim at a trust boundary: the claim is
// recomputed from the value + schema in force and compared field by
// field. Any malformation or mismatch is CXER4119; anchoring-precondition
// failures surface as the CXER4116 they are.
fn cx_mod_type_binding_verify(args []cx.Node) cx.Node {
	if args.len != 3 {
		return mk_err('cx-err:CXER0100', 'cx:type-binding-verify requires CLAIM, VALUE, and SCHEMA-TEXT arguments')
	}
	got := cx_mod_type_binding_fields(args[0]) or {
		return mk_err('cx-err:CXER4119', 'cx:type-binding-verify: malformed claim: ${err.msg()}')
	}
	expected_node := cx_mod_type_binding([args[1], args[2]])
	if is_err_value(expected_node) {
		return expected_node
	}
	want := cx_mod_type_binding_fields(expected_node) or {
		return mk_err('cx-err:CXER4119', 'cx:type-binding-verify: internal recomputation malformed: ${err.msg()}')
	}
	if got.subject != want.subject {
		return mk_err('cx-err:CXER4119', 'cx:type-binding-verify: subject address mismatch — claim ${got.subject}, value ${want.subject}')
	}
	if got.tname != want.tname {
		return mk_err('cx-err:CXER4119', 'cx:type-binding-verify: type name mismatch — claim \'${got.tname}\', value root \'${want.tname}\'')
	}
	if got.saddr != want.saddr {
		return mk_err('cx-err:CXER4119', 'cx:type-binding-verify: schema address mismatch — claim ${got.saddr}, schema in force ${want.saddr}')
	}
	return cx_mod_bool_node(true)
}

fn cx_mod_equal(args []cx.Node) cx.Node {
	if args.len != 2 {
		return mk_err('cx-err:CXER0100', 'cx:equal requires exactly two arguments')
	}
	if cx.node_contains_path(args[0]) || cx.node_contains_path(args[1]) {
		ca := cx_mod_canonical(args[..1])
		cb := cx_mod_canonical(args[1..])
		for c in [ca, cb] {
			if is_err_node(c) {
				return c
			}
		}
		return cx_mod_bool_node(cx_mod_source_text(ca) or { '' } == cx_mod_source_text(cb) or { '' })
	}
	sa := cx_mod_value_doc_source(args[0]) or {
		return mk_err('cx-err:CXER4101', 'cx:equal: ${err.msg()}')
	}
	sb := cx_mod_value_doc_source(args[1]) or {
		return mk_err('cx-err:CXER4101', 'cx:equal: ${err.msg()}')
	}
	eq := cx.cx_text_eq(sa, sb) or {
		return mk_err('cx-err:CXER4100', 'cx:equal: malformed CX source: ${err.msg()}')
	}
	return cx_mod_bool_node(eq)
}

// ── to-format / from-format (conversions.md registry) ────────────────────────

fn cx_mod_to_format(args []cx.Node) cx.Node {
	if args.len != 2 {
		return mk_err('cx-err:CXER0100', 'cx:to-format requires VALUE and FORMAT arguments')
	}
	fmt := codec_name_of(args[1]) or {
		return mk_err('cx-err:CXER4103', 'cx:to-format: FORMAT must be a string or atom')
	}
	if _ := cx.codec_lookup(fmt) {
	} else {
		return mk_err('cx-err:CXER4103', 'cx:to-format: unknown format "${fmt}" (registry: ${cx.codec_names().join(', ')})')
	}
	mut value := args[0]
	if s := cx_mod_source_text(args[0]) {
		value = cx.codec_parse_node('cx', s) or {
			return mk_err('cx-err:CXER4100', 'cx:to-format: malformed CX source: ${err.msg()}')
		}
	}
	out := cx.codec_emit_node(fmt, value, false) or {
		return mk_err('cx-err:CXER4104', 'cx:to-format: value not representable in "${fmt}": ${err.msg()}')
	}
	return codec_str_node(out)
}

fn cx_mod_from_format(args []cx.Node) cx.Node {
	if args.len != 2 {
		return mk_err('cx-err:CXER0100', 'cx:from-format requires TEXT and FORMAT arguments')
	}
	fmt := codec_name_of(args[1]) or {
		return mk_err('cx-err:CXER4103', 'cx:from-format: FORMAT must be a string or atom')
	}
	if _ := cx.codec_lookup(fmt) {
	} else {
		return mk_err('cx-err:CXER4103', 'cx:from-format: unknown format "${fmt}" (registry: ${cx.codec_names().join(', ')})')
	}
	text := cx_mod_source_text(args[0]) or {
		return mk_err('cx-err:CXER0100', 'cx:from-format: TEXT must be a string')
	}
	return codec_program_value(cx.codec_parse_node(fmt, text) or {
		return mk_err('cx-err:CXER4105', 'cx:from-format: ${fmt} parse failure: ${err.msg()}')
	})
}

// ── select — runtime CXPath (code.md §5.5) ────────────────────────────────────

// cx_mod_select evaluates a runtime CXPath string against a value by
// splicing the path onto a fresh binding and running the INLINE
// binding-path engine — so a select result is identical to the
// equivalent compile-time `$v//x` path by construction (predicates,
// attribute axes, descendant semantics included). The result is always
// a sequence per the §2.1 signature `[sequence any]`.
pub fn cx_mod_select(args []cx.Node, mut env MatchEnv) cx.Node {
	if args.len != 2 {
		return mk_err('cx-err:CXER0100', 'cx:select requires VALUE and PATH arguments')
	}
	path_s := cx_mod_source_text(args[1]) or {
		return mk_err('cx-err:CXER4106', 'cx:select: PATH must be a string')
	}
	mut value := args[0]
	if s := cx_mod_source_text(args[0]) {
		value = cx.codec_parse_node('cx', s) or {
			return mk_err('cx-err:CXER4100', 'cx:select: malformed CX source: ${err.msg()}')
		}
	}
	p := path_s.trim_space()
	if p == '' {
		return mk_err('cx-err:CXER4106', 'cx:select: empty CXPath expression')
	}
	steps := cx_select_steps(p, path_s) or { return mk_err('cx-err:CXER4106', err.msg()) }
	// cx-core-code#379 (a): a selector the parser read as ONE plain child step
	// (no predicate, no kind test, not computed), over a plain element, is the
	// static child step — every direct child element of that name, as a
	// sequence — answered by a scan of the element's items, with no walk. No match (the walk's
	// labeled-slot fallback), and every other root (a sequence, array,
	// document, map or directive node) or selector, take the walk.
	if steps.len == 1 && value.is_element() {
		st := steps[0]
		e := value.element()
		if st.kind == .child && st.predicates.len == 0 && st.kind_test == .none
			&& st.computed_name == '' && st.name != '' && e.name != ''
			&& e.name != seq_marker_name && e.name != arr_marker_name {
			mut matched := []cx.Node{}
			for c in e.items {
				if c.is_element() && c.element_head().name == st.name {
					matched << c
				}
			}
			if matched.len > 0 {
				return cx.mk_element(cx.Element{ name: seq_marker_name, items: matched })
			}
		}
	}
	res := walk_binding_path_seq(value, steps, mut env, false) or {
		return mk_err('cx-err:CXER4106', 'cx:select: ${err.msg()}')
	}
	if is_err_value(res) {
		return res
	}
	// Normalize to a sequence: node-set wrappers re-tag as a sequence;
	// a single node wraps as a one-item sequence; absence is empty.
	if res.is_element() {
		e := res.element()
		if e.name == '' || e.name == seq_marker_name {
			return cx.mk_element(cx.Element{ name: seq_marker_name, items: e.items })
		}
	}
	mut items := []cx.Node{}
	items << res
	return cx.mk_element(cx.Element{ name: seq_marker_name, items: items })
}

// cx-core-code#379: a selector's parse was ~95 % of a `$cx:select` call (1.62
// us vs 0.07 us for the same static step): every call spliced the path onto a
// fresh binding and ran the whole program parser over it. A program reads the
// same few selectors per record, so the parsed steps are kept by the trimmed
// selector text and reused — the walk is the same engine on the same steps, so
// the result is the one the parse gave, call for call. Computed steps
// (predicates over `$vars`) are resolved by the walk per call, never here.
// Bounded: the table is cleared when it reaches cx_select_cache_max entries
// (a program that builds a fresh selector per record pays the parse, as
// before, and never grows the table without bound).
const cx_select_cache_max = 512

const cx_select_mu = sync.new_mutex()

__global (
	g_cx_select_steps map[string][]cx.ProgramPathStep
)

// cx_select_steps answers the parsed CXPath steps of a trimmed, non-empty
// selector `p` (`path_s` as the caller gave it, for the messages), from the
// table when it was parsed before.
fn cx_select_steps(p string, path_s string) ![]cx.ProgramPathStep {
	cx_select_mu.lock()
	if steps := g_cx_select_steps[p] {
		cx_select_mu.unlock()
		return steps
	}
	cx_select_mu.unlock()
	joiner := if p.starts_with('/') || p.starts_with('@') || p.starts_with('.') { '' } else { '/' }
	src := '\$__cxsel__${joiner}${p}'
	prog := code_parse_program(src) or {
		return error('cx:select: malformed CXPath "${path_s}": ${err.msg()}')
	}
	body := prog.body
	if body !is cx.ProgramBinding {
		return error('cx:select: "${path_s}" is not a CXPath expression')
	}
	b := body as cx.ProgramBinding
	if b.name != '__cxsel__' || b.path().len == 0 {
		return error('cx:select: "${path_s}" is not a CXPath expression')
	}
	cx_select_mu.lock()
	if g_cx_select_steps.len >= cx_select_cache_max {
		g_cx_select_steps.clear()
	}
	g_cx_select_steps[p] = b.path()
	cx_select_mu.unlock()
	return b.path()
}

// ── diff — structural diff as a navigable CX value ────────────────────────────

// cx_mod_diff computes the strict-canonical structural diff (vcx/cx/diff.v,
// the same engine as `cx diff`) and lifts the change records into a
// navigable CX value:
//
//   [diff
//     [change kind='attribute-changed' path='/a/@x' before='1' after='2'
//       payload='attr' [before [v x=1]] [after [v x=2]]]
//     …]
//
// `kind`/`path`/`before`/`after` mirror the CLI JSON record shape;
// the `before`/`after` CHILDREN carry the apply-grade payloads (parsed,
// navigable) when the record has them. An empty diff is `[diff]`.
pub fn cx_mod_diff(args []cx.Node) cx.Node {
	if args.len != 2 {
		return mk_err('cx-err:CXER0100', 'cx:diff requires exactly two arguments')
	}
	sa := cx_mod_value_source(args[0]) or {
		return mk_err('cx-err:CXER4101', 'cx:diff: ${err.msg()}')
	}
	sb := cx_mod_value_source(args[1]) or {
		return mk_err('cx-err:CXER4101', 'cx:diff: ${err.msg()}')
	}
	changes := cx.cx_text_diff(sa, sb) or {
		return mk_err('cx-err:CXER4100', 'cx:diff: malformed CX source: ${err.msg()}')
	}
	mut items := []cx.Node{}
	for ch in changes {
		mut attrs := []cx.Attribute{}
		attrs << cx.Attribute{ name: 'kind', value: cx.sv_of(cx.change_kind_str(ch.kind)) }
		attrs << cx.Attribute{ name: 'path', value: cx.sv_of(ch.path) }
		if ch.before != '' {
			attrs << cx.Attribute{ name: 'before', value: cx.sv_of(ch.before) }
		}
		if ch.after != '' {
			attrs << cx.Attribute{ name: 'after', value: cx.sv_of(ch.after) }
		}
		mut kids := []cx.Node{}
		if ch.payload_kind != '' {
			attrs << cx.Attribute{ name: 'payload', value: cx.sv_of(ch.payload_kind) }
			if ch.before_payload != '' {
				if n := cx_mod_parse_single(ch.before_payload) {
					kids << wrap_cx('before', n)
				}
			}
			if ch.after_payload != '' {
				if n := cx_mod_parse_single(ch.after_payload) {
					kids << wrap_cx('after', n)
				}
			}
		}
		items << cx.mk_element(cx.Element{ name: 'change', attrs: attrs, items: kids })
	}
	return cx.mk_element(cx.Element{ name: 'diff', items: items })
}

// cx_mod_parse_single parses a compact canonical payload back to its
// single element (payloads are the diff engine's own emission — a parse
// failure here is structurally unreachable for engine-built diffs).
fn cx_mod_parse_single(src string) ?cx.Node {
	doc := cx.parse(src) or { return none }
	for el in doc.elements {
		if el.is_element() {
			return el
		}
	}
	return none
}

// ── patch — apply a diff value (the inverse of cx:diff) ──────────────────────

// CxPatchChange is one lowered change record from a diff value.
struct CxPatchChange {
	kind        string
	path        string
	payload     string
	before_node ?cx.Node
	after_node  ?cx.Node
}

// cx_mod_patch applies a cx:diff value to a value. The target is reduced
// to strict canonical first (diff paths are canonical positions), each
// record is verified against the current state and applied — a record
// whose target already carries the AFTER state is skipped as
// already-applied (idempotent re-patch); a record that matches neither
// side raises CXER4102 naming the path. The §5 identity is
// `cx:equal(cx:patch($a [$cx:diff $a $b]) $b)` for canonical inputs.
fn cx_mod_patch(args []cx.Node) cx.Node {
	if args.len != 2 {
		return mk_err('cx-err:CXER0100', 'cx:patch requires VALUE and DIFF arguments')
	}
	src := cx_mod_value_source(args[0]) or {
		return mk_err('cx-err:CXER4101', 'cx:patch: ${err.msg()}')
	}
	can := cx.cx_text_canonical(src) or {
		return mk_err('cx-err:CXER4100', 'cx:patch: malformed CX source: ${err.msg()}')
	}
	doc := cx.parse(can) or {
		return mk_err('cx-err:CXER4100', 'cx:patch: malformed CX source: ${err.msg()}')
	}
	changes := cx_mod_diff_value_changes(args[1]) or {
		return mk_err('cx-err:CXER4102', 'cx:patch: DIFF is not a cx:diff value (expected [diff [change …]…])')
	}
	// Virtual root: apply against a wrapper so document-level paths
	// (`/name`) resolve like any other parent.
	mut vroot := cx.Element{ name: '__cx_patch_root__', items: doc.elements }
	// Same-parent removals are emitted in ascending tail order; apply
	// each consecutive removal run in REVERSE so earlier removals don't
	// shift the later records' 1-based positions.
	ordered := cx_mod_patch_order(changes)
	mut done_table_paths := map[string]bool{}
	for ch in ordered {
		if ch.payload == 'table' && done_table_paths[ch.path] {
			// Whole-element replacement already applied for this path —
			// the remaining per-row records are satisfied by it.
			continue
		}
		vroot = cx_mod_apply_change(vroot, ch) or {
			return mk_err('cx-err:CXER4102', 'cx:patch: ${err.msg()}')
		}
		if ch.payload == 'table' {
			done_table_paths[ch.path] = true
		}
	}
	if vroot.items.len == 1 {
		return vroot.items[0]
	}
	return cx.doc_to_node(cx.Document{ elements: vroot.items })
}

// ── cx:merge — the value-level deep merge, conflicts as VALUES ──────────────
//
// (Stream 9, #719 item 3 — the ruled edit map: cx:merge's conflict posture
// ALIGNED to conflicts-as-values.) Policies per modules/cx.md §2.3:
// 'last-wins' (b shadows a — the default), 'first-wins' (a shadows b), and
// 'error-on-conflict' — which raises CXER4110 CARRYING every collision as a
// typed [conflict subject=<path> kind=:merge-value [ours <a-side>] [theirs
// <b-side>]] child (ours = $a's value, theirs = $b's; base absent — a
// two-input merge has no recorded ancestor), never a bare message.
// Semantics: elements of the SAME name merge — attrs union (a value
// collision is one policy point at `<path>/@name`), element children pair
// BY NAME (first unpaired match) and merge recursively, unpaired children
// keep source order (a's, then b's), and differing non-element bodies are
// ONE policy point at the element's path; elements of different names,
// differing scalars, arrays, and mixed kinds are one policy point each;
// maps union per-key, colliding keys recurse.

struct CxMergeCtx {
	policy string
mut:
	conflicts []cx.Node
}

fn cx_merge_conflict(mut ctx CxMergeCtx, path string, ours cx.Node, theirs cx.Node) {
	ctx.conflicts << cx.mk_element(cx.Element{
		name:  'conflict'
		attrs: [
			cx.Attribute{
				name:  'subject'
				value: cx.sv_of(path)
			},
			cx.new_attribute('kind', cx.sv_of('merge-value'), cx.AttributeMeta{
				data_type: 'atom'
			}),
		]
		items: [
			cx.mk_element(cx.Element{
				name:  'ours'
				items: [ours]
			}),
			cx.mk_element(cx.Element{
				name:  'theirs'
				items: [theirs]
			}),
		]
	})
}

fn cx_merge_pick(mut ctx CxMergeCtx, path string, a cx.Node, b cx.Node) cx.Node {
	if ctx.policy == 'error-on-conflict' {
		cx_merge_conflict(mut ctx, path, a, b)
	}
	if ctx.policy == 'first-wins' {
		return a
	}
	return b
}

fn cx_merge_eq(a cx.Node, b cx.Node) bool {
	return render_canonical(a) == render_canonical(b)
}

fn cx_merge_values(mut ctx CxMergeCtx, path string, a cx.Node, b cx.Node) cx.Node {
	if cx_merge_eq(a, b) {
		return a
	}
	if a.is_element() && b.is_element() {
		a_el := a.element()
		b_el := b.element()
		if a_el.name != b_el.name {
			return cx_merge_pick(mut ctx, path, a, b)
		}
		p := path + '/' + a_el.name
		// attrs: a's order, b's values per policy on collision, b's new
		// attrs appended in b's order.
		mut attrs := []cx.Attribute{}
		for aa in a_el.attrs {
			mut out := aa
			for ba in b_el.attrs {
				if ba.name == aa.name {
					if cx.scalar_value_str_public(ba.value) != cx.scalar_value_str_public(aa.value) {
						picked := cx_merge_pick(mut ctx, '${p}/@${aa.name}', cx.mk_scalar_node(cx.ScalarNode{
							value: aa.value
						}), cx.mk_scalar_node(cx.ScalarNode{
							value: ba.value
						}))
						if picked.is_scalar_node() {
							out = cx.Attribute{
								...aa
								value: picked.scalar_value()
							}
						}
					}
					break
				}
			}
			attrs << out
		}
		for ba in b_el.attrs {
			mut seen := false
			for aa in a_el.attrs {
				if aa.name == ba.name {
					seen = true
					break
				}
			}
			if !seen {
				attrs << ba
			}
		}
		// children: element children pair by name; non-element bodies are
		// one policy point when both sides carry one and they differ.
		mut a_elems := []cx.Element{}
		mut a_others := []cx.Node{}
		for it in a_el.items {
			if it.is_element() {
				a_elems << *it.element()
			} else {
				a_others << it
			}
		}
		mut b_elems := []cx.Element{}
		mut b_others := []cx.Node{}
		for it in b_el.items {
			if it.is_element() {
				b_elems << *it.element()
			} else {
				b_others << it
			}
		}
		mut paired := []int{len: b_elems.len, init: -1}
		mut used := []bool{len: a_elems.len}
		for bi, be in b_elems {
			for ai, ae in a_elems {
				if !used[ai] && ae.name == be.name {
					paired[bi] = ai
					used[ai] = true
					break
				}
			}
		}
		mut items := []cx.Node{}
		// body scalars/text first (positional content leads).
		if a_others.len > 0 && b_others.len > 0 {
			mut same := a_others.len == b_others.len
			if same {
				for i in 0 .. a_others.len {
					if !cx_merge_eq(a_others[i], b_others[i]) {
						same = false
						break
					}
				}
			}
			if same {
				items << a_others
			} else {
				oursb := if a_others.len == 1 { a_others[0] } else { cx.mk_element(cx.Element{
						name:  'body'
						items: a_others
					}) }
				theirsb := if b_others.len == 1 { b_others[0] } else { cx.mk_element(cx.Element{
						name:  'body'
						items: b_others
					}) }
				picked := cx_merge_pick(mut ctx, p, oursb, theirsb)
				if picked.is_element() && picked.element_head().name == 'body' {
					picked_el := picked.element()
					items << picked_el.items
				} else {
					items << picked
				}
			}
		} else {
			items << a_others
			items << b_others
		}
		for ai, ae in a_elems {
			mut merged := cx.mk_element(ae)
			for bi, be in b_elems {
				if paired[bi] == ai {
					merged = cx_merge_values(mut ctx, p, cx.mk_element(ae), cx.mk_element(be))
					break
				}
			}
			items << merged
		}
		for bi, be in b_elems {
			if paired[bi] == -1 {
				items << cx.mk_element(be)
			}
		}
		return cx.mk_element(cx.Element{
			...(*a_el)
			attrs: attrs
			items: items
		})
	}
	if a.is_map_node() && b.is_map_node() {
		a_mp := a.map_node()
		b_mp := b.map_node()
		mut entries := a_mp.entries().clone()
		for be in b_mp.entries() {
			bkey := cx.scalar_value_str_public(be.key_value)
			mut found := false
			for i, ae in entries {
				if ae.key_type == be.key_type
					&& cx.scalar_value_str_public(ae.key_value) == bkey {
					mv := cx_merge_values(mut ctx, '${path}/${bkey}', ae.value, be.value)
					// a declared entry keeps its placeholder (its value is ABSENT)
					if !ae.is_decl() {
						entries[i] = cx.MapEntry{
							...ae
							value: mv
						}
					}
					found = true
					break
				}
			}
			if !found {
				entries << be
			}
		}
		return cx.mk_map_node(cx.MapNode{
			...(*a_mp)
			es: entries
		})
	}
	return cx_merge_pick(mut ctx, path, a, b)
}

fn cx_mod_merge(args []cx.Node) cx.Node {
	if args.len < 2 || args.len > 3 {
		return mk_err('cx-err:CXER0100', 'cx:merge requires A and B arguments (policy optional)')
	}
	mut policy := 'last-wins'
	if args.len == 3 {
		if args[2].is_scalar_node() {
			policy = cx.scalar_value_str_public(args[2].scalar_value())
		} else {
			return mk_err('cx-err:CXER0100', 'cx:merge: POLICY must be a string')
		}
	}
	if policy !in ['last-wins', 'first-wins', 'error-on-conflict'] {
		return mk_err('cx-err:CXER0100', 'cx:merge: unknown policy `${policy}` (last-wins | first-wins | error-on-conflict)')
	}
	mut ctx := CxMergeCtx{
		policy: policy
	}
	merged := cx_merge_values(mut ctx, '', args[0], args[1])
	if policy == 'error-on-conflict' && ctx.conflicts.len > 0 {
		first := if ctx.conflicts[0].is_element() {
			(ctx.conflicts[0].element()).attr('subject')
		} else {
			''
		}
		return cx.mk_element(cx.Element{
			name:  'err'
			attrs: [
				cx.Attribute{
					name:  'code'
					value: cx.sv_of('cx-err:CXER4110')
				},
				cx.Attribute{
					name:  'message'
					value: cx.sv_of('E_CX_MERGE_CONFLICT: ${ctx.conflicts.len} collision(s) under error-on-conflict (first at `${first}`) — each [conflict] child carries ours/theirs as values (modules/cx.md §2.3; conflicts-as-values, stream 9)')
				},
			]
			items: ctx.conflicts
		})
	}
	return merged
}

// cx_mod_diff_value_changes lowers a diff VALUE back to change records.
fn cx_mod_diff_value_changes(v cx.Node) ?[]CxPatchChange {
	if !v.is_element() {
		return none
	}
	root := v.element()
	if root.name != 'diff' {
		return none
	}
	mut out := []CxPatchChange{}
	for it in root.items {
		if !it.is_element() {
			continue
		}
		el := it.element()
		if el.name != 'change' {
			return none
		}
		mut kind := ''
		mut path := ''
		mut payload := ''
		for a in el.attrs {
			av := cx.scalar_value_str_public(a.value)
			match a.name {
				'kind' { kind = av }
				'path' { path = av }
				'payload' { payload = av }
				else {}
			}
		}
		if kind == '' || path == '' {
			return none
		}
		mut before_node := ?cx.Node(none)
		mut after_node := ?cx.Node(none)
		for ch in el.items {
			if ch.is_element() {
				ch_el := ch.element()
				if ch_el.name == 'before' && ch_el.items.len > 0 {
					before_node = ch_el.items[0]
				}
				if ch_el.name == 'after' && ch_el.items.len > 0 {
					after_node = ch_el.items[0]
				}
			}
		}
		out << CxPatchChange{
			kind:        kind
			path:        path
			payload:     payload
			before_node: before_node
			after_node:  after_node
		}
	}
	return out
}

// cx_mod_patch_order reverses each consecutive run of element-removed
// records (tail removals are emitted in ascending position; applying in
// reverse keeps the remaining records' positions stable). Reversing a
// mixed-parent run reverses each parent's subsequence — parents are
// independent, so the cross-parent order is irrelevant.
fn cx_mod_patch_order(changes []CxPatchChange) []CxPatchChange {
	mut out := []CxPatchChange{cap: changes.len}
	mut i := 0
	for i < changes.len {
		if changes[i].kind == 'element-removed' {
			mut j := i
			for j < changes.len && changes[j].kind == 'element-removed' {
				j++
			}
			for k := j - 1; k >= i; k-- {
				out << changes[k]
			}
			i = j
		} else {
			out << changes[i]
			i++
		}
	}
	return out
}

// ── patch path resolution + application ───────────────────────────────────────

struct CxPatchSeg {
	name string
	idx  int // 1-based among same-name element siblings; -1 = first/only
}

// cx_mod_split_path parses a diff record path (`/users/user[2]/name`,
// attribute tail `/@x` already stripped by the caller) into segments.
fn cx_mod_split_path(path string) ?[]CxPatchSeg {
	p := path.trim_string_left('/')
	if p == '' {
		return none
	}
	mut segs := []CxPatchSeg{}
	for raw in p.split('/') {
		if raw == '' {
			return none
		}
		mut name := raw
		mut idx := -1
		if raw.ends_with(']') {
			open := raw.index('[') or { return none }
			name = raw[..open]
			idx_s := raw[open + 1..raw.len - 1]
			idx = idx_s.int()
			if idx <= 0 {
				return none
			}
		}
		segs << CxPatchSeg{ name: name, idx: idx }
	}
	return segs
}

// cx_mod_child_pos returns the position in `items` of the seg-addressed
// element child (idx-th same-name element, 1-based; -1 = first).
fn cx_mod_child_pos(items []cx.Node, seg CxPatchSeg) ?int {
	mut nth := 0
	for i, it in items {
		if it.is_element() {
			if (it.element()).name == seg.name {
				nth++
				if seg.idx == -1 || nth == seg.idx {
					return i
				}
			}
		}
	}
	return none
}

// cx_mod_emit_compact renders a node in the compact canonical form used
// for state-vs-payload verification (both sides are canonical, so byte
// comparison is exact).
fn cx_mod_emit_compact(n cx.Node) string {
	return cx.cx_emit_node_str(n, true)
}

// cx_mod_apply_change routes one change record into the tree under the
// virtual root, returning the rebuilt root. Every failure is an error
// naming the record — patch is fail-loud (CXER4102 at the caller).
fn cx_mod_apply_change(root cx.Element, ch CxPatchChange) !cx.Element {
	// Attribute records address `parent-path/@name`.
	if ch.kind.starts_with('attribute-') {
		at := ch.path.last_index('/@') or {
			return error('${ch.kind} at "${ch.path}": missing /@ attribute tail')
		}
		attr_name := ch.path[at + 2..]
		parent_path := ch.path[..at]
		mut segs := []CxPatchSeg{}
		if parent_path != '' && parent_path != '/' {
			segs = cx_mod_split_path(parent_path) or {
				return error('${ch.kind} at "${ch.path}": unresolvable path')
			}
		}
		return cx_mod_rebuild(root, segs, ch, attr_name)
	}
	segs := cx_mod_split_path(ch.path) or {
		return error('${ch.kind} at "${ch.path}": unresolvable path')
	}
	return cx_mod_rebuild(root, segs, ch, '')
}

// cx_mod_rebuild walks `segs` down from `el`, applies the record at the
// terminal position, and rebuilds the spine immutably.
fn cx_mod_rebuild(el cx.Element, segs []CxPatchSeg, ch CxPatchChange, attr_name string) !cx.Element {
	if segs.len == 0 {
		// Terminal parent reached: body / attribute records apply to
		// THIS element.
		return cx_mod_apply_here(el, ch, attr_name)
	}
	seg := segs[0]
	if segs.len == 1 {
		match ch.kind {
			'element-added' {
				// The added element does not exist yet — verify nothing,
				// append the payload subtree to THIS parent (positional
				// diff adds are tail appends).
				an := ch.after_node or {
					return error('element-added at "${ch.path}": record carries no [after] payload')
				}
				if !an.is_element() {
					return error('element-added at "${ch.path}": payload is not an element')
				}
				if (an.element()).name != seg.name {
					return error('element-added at "${ch.path}": payload element is [${(an.element()).name}]')
				}
				mut new_items := el.items.clone()
				new_items << an
				return cx_mod_with_items(el, new_items)
			}
			'element-removed' {
				pos := cx_mod_child_pos(el.items, seg) or {
					return error('element-removed at "${ch.path}": no such element')
				}
				mut new_items := []cx.Node{cap: el.items.len - 1}
				for i, it in el.items {
					if i != pos {
						new_items << it
					}
				}
				return cx_mod_with_items(el, new_items)
			}
			'element-renamed', 'type-changed', 'body-changed' {
				if ch.kind == 'body-changed' && ch.payload != 'table' {
					// Leaf-body change applies INTO the child.
					pos := cx_mod_child_pos(el.items, seg) or {
						return error('${ch.kind} at "${ch.path}": no such element')
					}
					child := el.items[pos].element()
					new_child := cx_mod_apply_here(child, ch, '')!
					mut new_items := el.items.clone()
					new_items[pos] = cx.mk_element(new_child)
					return cx_mod_with_items(el, new_items)
				}
				// Whole-subtree replacement (rename / type-change /
				// table): verify current equals BEFORE (apply) or AFTER
				// (already applied → skip).
				pos := cx_mod_child_pos_any(el.items, seg, ch) or {
					return error('${ch.kind} at "${ch.path}": no such element')
				}
				cur := cx_mod_emit_compact(el.items[pos])
				an := ch.after_node or {
					return error('${ch.kind} at "${ch.path}": record carries no [after] payload')
				}
				if cur == cx_mod_emit_compact(an) {
					return el // already applied
				}
				bn := ch.before_node or {
					return error('${ch.kind} at "${ch.path}": record carries no [before] payload')
				}
				if cur != cx_mod_emit_compact(bn) {
					return error('${ch.kind} at "${ch.path}": target does not match the diff BEFORE state')
				}
				mut new_items := el.items.clone()
				new_items[pos] = an
				return cx_mod_with_items(el, new_items)
			}
			else {
				// Attribute records route here with segs consumed down to
				// the OWNING element.
				pos := cx_mod_child_pos(el.items, seg) or {
					return error('${ch.kind} at "${ch.path}": no such element')
				}
				child := el.items[pos].element()
				new_child := cx_mod_apply_here(child, ch, attr_name)!
				mut new_items := el.items.clone()
				new_items[pos] = cx.mk_element(new_child)
				return cx_mod_with_items(el, new_items)
			}
		}
	}
	pos := cx_mod_child_pos(el.items, segs[0]) or {
		return error('${ch.kind} at "${ch.path}": unresolvable path (no [${segs[0].name}])')
	}
	child := el.items[pos].element()
	new_child := cx_mod_rebuild(child, segs[1..], ch, attr_name)!
	mut new_items := el.items.clone()
	new_items[pos] = cx.mk_element(new_child)
	return cx_mod_with_items(el, new_items)
}

// cx_mod_child_pos_any resolves a rename-record position: the child may
// carry the BEFORE name (not yet applied) or the AFTER name (already
// applied) — element-renamed paths address the BEFORE name.
fn cx_mod_child_pos_any(items []cx.Node, seg CxPatchSeg, ch CxPatchChange) ?int {
	if pos := cx_mod_child_pos(items, seg) {
		return pos
	}
	if ch.kind == 'element-renamed' {
		if an := ch.after_node {
			if an.is_element() {
				return cx_mod_child_pos(items, CxPatchSeg{ name: (an.element()).name, idx: seg.idx })
			}
		}
	}
	return none
}

fn cx_mod_with_items(el cx.Element, items []cx.Node) cx.Element {
	return cx.Element{
		name:  el.name
		attrs: el.attrs
		items: items
		meta:  el.meta
		table: el.table
	}
}

// cx_mod_apply_here applies a body/attribute record to the element it
// addresses (attribute records carry `attr_name`; body-changed carries
// the leaves payloads).
fn cx_mod_apply_here(el cx.Element, ch CxPatchChange, attr_name string) !cx.Element {
	match ch.kind {
		'attribute-added', 'attribute-changed', 'attribute-removed' {
			return cx_mod_apply_attr(el, ch, attr_name)
		}
		'body-changed' {
			return cx_mod_apply_leaves(el, ch)
		}
		else {
			return error('${ch.kind} at "${ch.path}": record kind not applicable here')
		}
	}
}

// cx_mod_payload_attr extracts the typed attribute from a `[v name=value]`
// payload carrier.
fn cx_mod_payload_attr(n ?cx.Node, attr_name string) ?cx.Attribute {
	pn := n or { return none }
	if pn.is_element() {
		for a in (pn.element()).attrs {
			if a.name == attr_name {
				return a
			}
		}
	}
	return none
}

fn cx_mod_attr_eq(a cx.Attribute, b cx.Attribute) bool {
	return cx_mod_emit_compact(cx.mk_element(cx.Element{ name: 'v', attrs: [a] })) == cx_mod_emit_compact(cx.mk_element(cx.Element{
		name:  'v'
		attrs: [b]
	}))
}

fn cx_mod_apply_attr(el cx.Element, ch CxPatchChange, attr_name string) !cx.Element {
	mut cur_pos := -1
	for i, a in el.attrs {
		if a.name == attr_name {
			cur_pos = i
			break
		}
	}
	match ch.kind {
		'attribute-added' {
			na := cx_mod_payload_attr(ch.after_node, attr_name) or {
				return error('attribute-added at "${ch.path}": record carries no [after] payload')
			}
			if cur_pos >= 0 {
				if cx_mod_attr_eq(el.attrs[cur_pos], na) {
					return el // already applied
				}
				return error('attribute-added at "${ch.path}": attribute already present with a different value')
			}
			mut new_attrs := el.attrs.clone()
			new_attrs << na
			return cx_mod_with_attrs(el, new_attrs)
		}
		'attribute-changed' {
			na := cx_mod_payload_attr(ch.after_node, attr_name) or {
				return error('attribute-changed at "${ch.path}": record carries no [after] payload')
			}
			ba := cx_mod_payload_attr(ch.before_node, attr_name) or {
				return error('attribute-changed at "${ch.path}": record carries no [before] payload')
			}
			if cur_pos < 0 {
				return error('attribute-changed at "${ch.path}": no such attribute')
			}
			if cx_mod_attr_eq(el.attrs[cur_pos], na) {
				return el // already applied
			}
			if !cx_mod_attr_eq(el.attrs[cur_pos], ba) {
				return error('attribute-changed at "${ch.path}": target does not match the diff BEFORE state')
			}
			mut new_attrs := el.attrs.clone()
			new_attrs[cur_pos] = na
			return cx_mod_with_attrs(el, new_attrs)
		}
		'attribute-removed' {
			if cur_pos < 0 {
				return el // already applied
			}
			ba := cx_mod_payload_attr(ch.before_node, attr_name) or {
				return error('attribute-removed at "${ch.path}": record carries no [before] payload')
			}
			if !cx_mod_attr_eq(el.attrs[cur_pos], ba) {
				return error('attribute-removed at "${ch.path}": target does not match the diff BEFORE state')
			}
			mut new_attrs := []cx.Attribute{cap: el.attrs.len - 1}
			for i, a in el.attrs {
				if i != cur_pos {
					new_attrs << a
				}
			}
			return cx_mod_with_attrs(el, new_attrs)
		}
		else {
			return error('${ch.kind} at "${ch.path}": not an attribute record')
		}
	}
}

fn cx_mod_with_attrs(el cx.Element, attrs []cx.Attribute) cx.Element {
	return cx.Element{
		name:  el.name
		attrs: attrs
		items: el.items
		meta:  el.meta
		table: el.table
	}
}

// cx_mod_apply_leaves replaces the element's non-element body items with
// the AFTER payload's items (a `[v <leaf …>]` carrier), verifying the
// current leaves against BEFORE first. The new leaves land at the first
// old leaf position (or lead the body when there were none) — leaf
// interleaving finer than that is beneath the diff engine's own
// resolution (bodies compare by concatenated leaf text).
fn cx_mod_apply_leaves(el cx.Element, ch CxPatchChange) !cx.Element {
	an := ch.after_node or {
		return error('body-changed at "${ch.path}": record carries no [after] payload')
	}
	bn := ch.before_node or {
		return error('body-changed at "${ch.path}": record carries no [before] payload')
	}
	mut cur_leaves := []cx.Node{}
	mut first_leaf_pos := -1
	for i, it in el.items {
		if !it.is_element() {
			if first_leaf_pos < 0 {
				first_leaf_pos = i
			}
			cur_leaves << it
		}
	}
	cur_carrier := cx_mod_emit_compact(cx.mk_element(cx.Element{ name: 'v', items: cur_leaves }))
	if cur_carrier == cx_mod_emit_compact(an) {
		return el // already applied
	}
	if cur_carrier != cx_mod_emit_compact(bn) {
		return error('body-changed at "${ch.path}": target does not match the diff BEFORE state')
	}
	new_leaves := if an.is_element() { (an.element()).items } else { []cx.Node{} }
	insert_at := if first_leaf_pos < 0 { 0 } else { first_leaf_pos }
	mut new_items := []cx.Node{cap: el.items.len}
	mut inserted := false
	for i, it in el.items {
		if i == insert_at && !inserted {
			for nl in new_leaves {
				new_items << nl
			}
			inserted = true
		}
		if !it.is_element() {
			continue
		}
		new_items << it
	}
	if !inserted {
		for nl in new_leaves {
			new_items << nl
		}
	}
	return cx_mod_with_items(el, new_items)
}

// ── the environment quadrant (L103, stream 5 — computation_identity.md §3) ───
//
// Three PURE builtins (constants of the runtime build — same value on every
// run, on every host, for a given build; a colon-qualified module call is
// purity-unconstrained by the checker, and these honor that by construction):
//
//   [$cx:version]  — the FULL runtime semver (cx_version build define; the
//                    repo-root VERSION file is the single source; unreleased
//                    dev/test builds default '0.0.0-dev'). A patch can fix a
//                    determinism bug, so a patch MUST invalidate computation
//                    addresses — correct-by-construction beats hit rate.
//   [$cx:builtins] — the canonical CX value listing the two closed,
//                    governance-amended spec tables: the §4.1 program-
//                    directive registry (cx.directive_names — gate-3-bound
//                    to grammar.ebnf [127e] and code.md) and the §6.5.x
//                    purity classification (builtin_purity_table — the
//                    effect-alignment gate's drift-canaried source, bare
//                    names + module prims). Host-independent by
//                    construction — NEVER cx_features or a binary hash.
//   [$cx:env]      — the canonical environment record of the stream-5
//                    [computation] identity: {builtins: <Tier-1 of
//                    [$cx:builtins]>, runtime: [$cx:version],
//                    schema-dialect: cx.schema_dialect_version (the S020
//                    single source)}. Map-shaped = self-canonicalizing.
//
// The additivity contract (L103): a new env field APPENDS — every
// computation address changes exactly once, the old cache is cold, never
// wrong, no negotiation.

// code_runtime_version is the module-code mirror of the cx_version build
// define (cmd/main.v, cx/cabi.v read the same define — one source, three
// readers, zero copies).
const code_runtime_version = $d('cx_version', '0.0.0-dev')

// runtime_version answers the same mirror to a module outside code — a product
// verb that reports cx's version (the store daemon's /metrics) reads it here
// rather than from cmd's own `version` const, which lives in `module main`
// (RULED: D73a).
pub fn runtime_version() string {
	return code_runtime_version
}

fn cx_mod_version(args []cx.Node) cx.Node {
	if args.len != 0 {
		return mk_err('cx-err:CXER0100', 'cx:version takes no arguments')
	}
	return cx.mk_string(code_runtime_version)
}

// cx_mod_builtins_value constructs the two-tables value (shared by
// [$cx:builtins] and the env record's builtins-id derivation).
fn cx_mod_builtins_value() cx.Node {
	mut dirs := cx.directive_names.clone()
	dirs.sort()
	mut dir_items := []cx.Node{cap: dirs.len}
	for d in dirs {
		dir_items << cx.mk_string(d)
	}
	rows := builtin_purity_rows_map()
	mut names := rows.keys()
	names.sort()
	mut purity_entries := []cx.MapEntry{cap: names.len}
	for n in names {
		p := if rows[n] == cx.Purity.pure_ { 'pure' } else { 'impure' }
		purity_entries << cx.mk_entry(n, cx.mk_string(p))
	}
	return cx.mk_map([
		cx.mk_entry('directives', cx.mk_element(cx.Element{
			name:  seq_marker_name
			items: dir_items
		})),
		cx.mk_entry('purity', cx.mk_map(purity_entries)),
	])
}

fn cx_mod_builtins(args []cx.Node) cx.Node {
	if args.len != 0 {
		return mk_err('cx-err:CXER0100', 'cx:builtins takes no arguments')
	}
	return cx_mod_builtins_value()
}

// cx_mod_builtins_id derives the builtin-set id: the plain Tier-1 address
// of the two-tables value (the same acquisition path as [$cx:hash], so the
// M5 re-hash-to-verify property holds by construction).
fn cx_mod_builtins_id() !string {
	src := cx_mod_value_source(cx_mod_builtins_value())!
	return cx.cx_text_hash(src)!
}

fn cx_mod_env(args []cx.Node) cx.Node {
	if args.len != 0 {
		return mk_err('cx-err:CXER0100', 'cx:env takes no arguments')
	}
	bid := cx_mod_builtins_id() or {
		return mk_err('cx-err:CXER4100', 'cx:env: builtin-set id derivation failed: ${err.msg()}')
	}
	// keys pre-sorted: builtins < runtime < schema-dialect.
	return cx.mk_map([
		cx.mk_entry('builtins', cx.mk_string(bid)),
		cx.mk_entry('runtime', cx.mk_string(code_runtime_version)),
		cx.mk_entry('schema-dialect', cx.mk_string(cx.schema_dialect_version)),
	])
}

// ── stream 6 W6b: the engine half of COMMIT (consumed by authz §3.9) ────────

// value_tier1_address exposes the cx:hash acquisition path to the
// platform layer (authz approve/commit/resolve-cap bind and verify
// proposal + authority-artifact addresses). Returns the tagged address
// as a string node, or the E1-totality err VALUE.
pub fn value_tier1_address(n cx.Node) cx.Node {
	return cx_mod_hash([n])
}

// CommandCommitResult is command_commit_execute's verdict: `refusal`
// names the engine-side failure class ('' = executed), so the authz
// commit verb (the ONE surface that owns the typed commit codes) maps
// it without a second spelling of the checks.
pub struct CommandCommitResult {
pub:
	refusal  string // '' | 'not-command' | 'version-mismatch' | 'precondition-divergence: <src>' | 'args-invalid: <detail>'
	outcome  cx.Node
	idem_key string
}

// command_commit_execute runs the ENGINE half of a proposal commit
// (stream 6 W6b, R17 steps b/e/i): verifies the presented command fn's
// def-text Tier-1 address equals the proposal's trust key (commit runs
// the EXACT approved version — L139), re-evaluates the preconditions
// over the proposal's args (divergence = refusal; they were recorded
// TRUE at propose), then executes the body through the ordinary invoke
// path (effects narrowing + idempotent dedup included). The authority
// checks (approval binding, tier, propose-only, PEP, debit, journal)
// are the CALLER's — cx-platform/authz-store §2.5 over authz.md §3.10.
// The two-pass protocol (W7 — the M5 ordering rule "preconditions →
// debit → execute"): the VERIFY pass (run_preconditions=true,
// do_execute=false) checks version binding + re-evaluates preconditions
// exactly ONCE; the caller then debits under the commit lock; the
// EXECUTE pass (false, true) re-verifies the version and runs the body.
// A refused commit therefore exercises no authority (no debit, no
// body); a debited crash is correct — budgets meter authority
// EXERCISED, not net economic effect (L112).
pub fn command_commit_execute(fnv cx.Node, proposal cx.Element, run_preconditions bool, do_execute bool, mut env MatchEnv) CommandCommitResult {
	_ := closure_id_of(fnv) or {
		return CommandCommitResult{
			refusal: 'not-command'
		}
	}
	cl := resolve_closure(fnv, env) or {
		return CommandCommitResult{
			refusal: 'not-command'
		}
	}
	if cl.command_meta() == unsafe { nil } || !cl.has_effects {
		return CommandCommitResult{
			refusal: 'not-command'
		}
	}
	meta := cl.command_meta()
	// (b) the trust key: proposal [command tier1=…] vs the presented def.
	mut prop_tier1 := ''
	mut args_map := cx.mk_element(cx.Element{})
	mut idem_key := ''
	for it in proposal.items {
		if it.is_element() {
			it_el := it.element()
			match it_el.name {
				'command' {
					for a in it_el.attrs {
						if a.name == 'tier1' {
							prop_tier1 = cx.scalar_value_str_public(a.value)
						}
					}
				}
				'args' {
					if it_el.items.len == 1 {
						args_map = it_el.items[0]
					}
				}
				'idempotency-key' {
					if it_el.items.len == 1 {
						v := it_el.items[0]
						if v.is_scalar_node() {
							idem_key = cx.scalar_value_str_public(v.scalar_value())
						}
					}
				}
				else {}
			}
		}
	}
	if prop_tier1 == '' || prop_tier1 != meta.src_addr {
		return CommandCommitResult{
			refusal: 'version-mismatch'
		}
	}
	// args → the §5 NAME-KEYED record (same builder as propose — the two
	// binding passes MUST agree or propose-predicts-commit breaks).
	record := map_value_to_bindings(args_map)
	mut call_env := build_param_call_env_record(cl, record, mut env) or {
		return CommandCommitResult{
			refusal: 'args-invalid: ${err.msg()}'
		}
	}
	// (e) re-evaluate preconditions — recorded TRUE at propose; any
	// now-false/faulting one is the divergence refusal (the two-times
	// enforcement table: live facts re-check at commit). Verify pass
	// only — evaluated exactly once per commit.
	pre_list := if run_preconditions { meta.preconditions } else { []string{} }
	for src in pre_list {
		prog := code_parse_program(src) or {
			return CommandCommitResult{
				refusal: 'precondition-divergence: ${src}'
			}
		}
		r := eval_node(prog.body, mut call_env) or {
			return CommandCommitResult{
				refusal: 'precondition-divergence: ${src}'
			}
		}
		ok := node_ebv(r) or { false }
		if !ok {
			return CommandCommitResult{
				refusal: 'precondition-divergence: ${src}'
			}
		}
	}
	if !do_execute {
		return CommandCommitResult{
			idem_key: idem_key
		}
	}
	// (i) execute through the ordinary invoke path (effects narrowing +
	// the in-process idempotent dedup ride along). The record-resolved
	// values (defaults already evaluated ONCE by the record builder) are
	// laid out in spec order — positionals by position, named by label —
	// so the invoke binds value-identically to the verify pass.
	mut call_vals := []cx.Node{}
	mut call_labels := []string{}
	for spec in cl.param_specs {
		if spec.is_rest {
			continue
		}
		bound := call_env.bind_get(spec.name) or { continue }
		call_labels << if spec.is_named { spec.name } else { '' }
		call_vals << bound
	}
	outcome := invoke_closure_l(cl, call_vals, call_labels, mut env) or {
		return CommandCommitResult{
			outcome: mk_err('cx-err:CXER0001', err.msg())
		}
	}
	return CommandCommitResult{
		outcome:  outcome
		idem_key: idem_key
	}
}

// ── cx:schema-compat — the compatibility verdict as a value ───────────────────
//
// cx-core-code#178 (cx-private#1987 §5, RULED: 1987-q2a): `[$cx:schema-compat $old $new $opts?]`
// is `cx schema compat` asked in a program — the shipped predicate (cx-core-data schema_compat,
// schema.md §16.5) over two schemas, each a schema text, a parsed schema element, or a
// `sha2-256:` address resolved through the §13.3 registry (fail-closed, CXER1600). `$opts` is the
// CLI's two flags: `{renames: {"TYPE/OLD": "NEW"}, allow-remove: ["TYPE/FIELD"]}`. The answer is
// the §16.5.3 report as a value — `[schema-compat from= to= verdict=identical|derivable|refused
// [change …]* [missing-rule …]* [upcaster NAME]?]` — with the derived `[schema-lineage …]` claim as
// a child when the verdict is derivable. Pure: the same inputs answer byte-identical reports.
fn cx_mod_schema_compat(args []cx.Node, mut env MatchEnv) cx.Node {
	if args.len != 2 && args.len != 3 {
		return mk_err('cx-err:CXER0100', 'cx:schema-compat takes OLD, NEW and an optional OPTS map {renames: {"TYPE/OLD": "NEW"}, allow-remove: ["TYPE/FIELD"]}')
	}
	mut texts := []string{}
	for i in 0 .. 2 {
		which := if i == 0 { 'OLD' } else { 'NEW' }
		t := cx_compat_schema_text(args[i], mut env) or {
			return mk_err('cx-err:CXER1600', 'E_VALIDATE_SCHEMA_NOT_FOUND: cx:schema-compat ${which}: ${err.msg()}')
		}
		texts << t
	}
	mut renames := map[string]string{}
	mut allow_remove := []string{}
	if args.len == 3 {
		o := meta_unwrap(args[2])
		if !o.is_map_node() {
			return mk_err('cx-err:CXER0100', 'cx:schema-compat: OPTS is a map {renames: {"TYPE/OLD": "NEW"}, allow-remove: ["TYPE/FIELD"]}')
		}
		for e in o.map_node().entries() {
			k := cx.scalar_value_str_public(e.key_value)
			match k {
				'renames' {
					rv := meta_unwrap(e.value)
					if !rv.is_map_node() {
						return mk_err('cx-err:CXER0100', 'cx:schema-compat: renames is a map {"TYPE/OLD": "NEW"}')
					}
					for re in rv.map_node().entries() {
						from := cx.scalar_value_str_public(re.key_value)
						to := val_arg_str(meta_unwrap(re.value)) or { '' }
						if !from.contains('/') || to == '' {
							return mk_err('cx-err:CXER0100', 'cx:schema-compat: a rename is "TYPE/OLD": "NEW"')
						}
						renames[from] = to
					}
				}
				'allow-remove' {
					for it in iterate(meta_unwrap(e.value)) {
						f := val_arg_str(meta_unwrap(it)) or { '' }
						if !f.contains('/') {
							return mk_err('cx-err:CXER0100', 'cx:schema-compat: allow-remove holds "TYPE/FIELD" strings')
						}
						allow_remove << f
					}
				}
				else {
					return mk_err('cx-err:CXER0100', 'cx:schema-compat: unknown option `${k}` (renames, allow-remove)')
				}
			}
		}
	}
	rep := cx.schema_compat(texts[0], texts[1], cx.SchemaCompatOpts{
		renames:      renames
		allow_remove: allow_remove
	}) or { return mk_err('cx-err:CXER1603', 'E_VALIDATE_SCHEMA_MALFORMED: cx:schema-compat: ${err.msg()}') }
	mut text := cx.schema_compat_report_text(rep).trim_right('\n')
	// the derived claim, a child of the report on a derivable verdict
	if rep.verdict == 'derivable' && rep.translator != '' {
		at := rep.translator.index('[schema-lineage') or { -1 }
		if at >= 0 {
			text = text[..text.len - 1] + '\n' + rep.translator[at..].trim_right('\n') + ']'
		}
	}
	return codec_program_value(cx.codec_parse_node('cx', text) or {
		return mk_err('cx-err:CXER0100', 'cx:schema-compat: the report did not read back: ${err.msg()}')
	})
}

// cx_compat_schema_text answers a schema argument's text: the text itself, a parsed schema
// element's emitted text, or a `sha2-256:` address's content from the registry (fail-closed).
fn cx_compat_schema_text(n cx.Node, mut env MatchEnv) !string {
	v := meta_unwrap(n)
	if v.is_scalar_node() && v.scalar_value().is_string() {
		s := v.scalar_value().string_value()
		if s.starts_with('sha2-256:') {
			hex := s['sha2-256:'.len..]
			if !isnil(env.state) {
				if t := schema_registry_resolve_content(mut env, hex) {
					return t
				}
			} else if t := schema_store_read(hex) {
				return t
			}
			return error('${s} resolves to no schema text (registry, then CX_SCHEMA_STORE)')
		}
		return s
	}
	if v.is_element() {
		return cx.emit_cx(cx.Document{
			elements: [v]
		})
	}
	return error('a schema is a schema text, a schema element or a sha2-256: address')
}

