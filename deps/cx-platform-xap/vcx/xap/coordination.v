module xap


import store
import cx
import code { MatchEnv, authz_decision_reason, authz_opt_str, authz_opts, authz_pep_decide, authz_store_from_arg, map_get_node, mk_err, resolve_closure }

// coordination.v — stream 10 (#682; cross_stream_coordination.md): the
// cross-stream coordination vocabulary's platform home — the [requires-at]
// admission read and the flow runner's act seam. Cross-stream atomic commit
// stays REJECTED on the §1 derivation — nothing here fabricates a fourth
// serialization point; the mechanism is choreography over the shipped
// per-stream locks.
//
// The saga runner that lived here (coord_saga_run / coord_saga_status, the
// [saga-def] document and the [saga] record) is RETIRED cutover-first with
// #1265 W1 (RULED: 789-WF-0 (a), flow.md §1.1): a linear flow with one pivot
// IS the saga, and every semantic it carried — ordered command steps, the
// record as durable step-dedup, one-pivot validation, the pre-pivot
// compensability check, reverse compensation through [compensates],
// forward-only past the pivot, the [conflict kind=:uncompensatable] value —
// is KEPT under cx-platform/flow's names. The two things it solved that no CX
// surface reaches are re-homed below, once, in coord_flow_perform.
//
// The CXER4950–4969 coordination band (governance §9.6, registered before
// first use):
//   CXER4950 E_COORD_PIN_STALE — a [requires-at] admission read failed:
//     the target stream's head is BEFORE the pinned seq, or the entry at
//     seq does not hash-match. The pin means "the fact I depend on was
//     committed at-or-before this position and had these bytes" — never a
//     live two-stream version conjunction (that conjunction is
//     unsatisfiable without a global serialization point, stated openly
//     in the spec).
//   CXER4951 E_COORD_PIN_UNEVALUATED — a pinned command invoked outside a
//     journal-bound commit (raised engine-side, vcx/code/eval.v: Ring 1
//     holds no journal, so an unadmitted invocation refuses fail-closed
//     rather than silently skipping the admission check).

// ── #1265 W1 packet B: `flow-perform` — the flow runner's ONE act seam ──────
//
// RULED: 1265-PB-1 (a) (ledger/rulings_2026_09_04_flow_w1_runner_seam_1265.md).
// cx-platform/flow is PURE CX apart from this one module-internal builtin. It
// exists because two things a journal-bound runner must do have no CX
// surface: labels in a call are SOURCE-STATIC ([125c] NamedArg ::= Name '='
// ProgramExpr — a step's field names are DATA), and the [requires-at]
// admission bracket (pin check → admit → invoke → clear) is a
// journal-bound commit site, not an expression. Both were already solved
// exactly once, in the retired saga runner; this is that code RE-HOMED, so
// [effects] narrowing, [idempotent] dedup, the pin admission and the PEP
// ride the SHIPPED invoke path by construction rather than by a second
// implementation. Packet D retired coord_saga_run / coord_saga_status
// (471 lines) against the ~110 this adds: the V surface shrank net.
//
// It is NOT a public module verb — no [?def] in stdlib/flow.cx exposes it;
// the impure verbs `start` / `advance` call it, and `stdlib-catalog-gate`
// counts the dispatch as flow's implementation.
//
//   [$flow-perform $journal $command $do::element $opts::map]
//
// `$command` is the callable the executing environment's resolver row
// carries ([act name= resolved= compensates=? idempotent=? [fn $cmd]]); `$do`
// is the step's canonical act form with its holes already filled from the record
// (RULED: #1260 CA-1/CA-2); `opts.compensate=true` invokes the command's
// [compensates] pairing instead, with the SAME fields; `opts.delegate=true`
// takes the `[peer …]` row's carriage and the `[delegated-intent …]` in
// their places (coord_flow_carry; RULED: BEX-1, flow.md §4.12b). `opts`
// carries nothing else.

const coord_err_flow_arg = 'cx-err:CXER4965'

// coord_flow_head answers the [do …] element's head — the act's qualified
// name, for the message of a refusal (the invocation itself goes through
// the command VALUE, never the name).
fn coord_flow_head(do_el cx.Element) string {
	for it in do_el.items {
		if !it.is_element() {
			return store.jrn_arg_str(it) or { '' }
		}
	}
	return ''
}

// coord_flow_fields derives (labels, values) from `$do`'s child elements:
// element NAME = the label the grammar's parameter list names, element
// CONTENT = the value. An EMPTY child is REFUSED — an empty field is the
// one a PERFORMER supplies (§4.6), so a hole that reached the runner
// unfilled is never an act.
fn coord_flow_fields(do_el cx.Element) !([]string, []cx.Node) {
	mut labels := []string{}
	mut vals := []cx.Node{}
	for it in do_el.items {
		if !it.is_element() {
			continue
		}
		f := it.element()
		if f.items.len == 0 {
			return error('the act `${coord_flow_head(do_el)}` carries the EMPTY field `${f.name}` — an empty field is the one a PERFORMER supplies (flow.md §4.6, RULED: #1260 CA-2), and the performer axis is W3; a hole that reached the runner unfilled is never invoked')
		}
		labels << f.name
		if f.items.len == 1 {
			vals << f.items[0]
		} else {
			// a structured field contributes its own element as the value.
			vals << cx.mk_element(cx.Element{
				name:  f.name
				attrs: f.attrs
				items: f.items
			})
		}
	}
	return labels, vals
}

// coord_flow_err — an uninvokable act (or compensator) IS a failed step,
// never silent success: the failure is a VALUE the runner law then reads.
fn coord_flow_err(what string, msg string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'err'
		attrs: [
			cx.Attribute{
				name:  'code'
				value: cx.sv_of('cx-err:CXER0100')
			},
			cx.Attribute{
				name:  'message'
				value: cx.sv_of('${what}: ${msg}')
			},
		]
	})
}

// coord_flow_carry — the EMISSION of a delegated intent (flow.md §4.12b),
// `[$flow-perform $journal $carry [delegated-intent …] {delegate: true}]`.
// The `[peer …]` row's `[fn …]` is the executing environment's carriage of
// an intent over its session — on the deployment host an XSP POST, which
// needs `net` — and the runner reaches it inside `start` / `advance`, whose
// own `[effects [read] [write] [clock]]` is no grant of the environment's.
// It runs under the grant the runner verb's caller held, exactly as an act
// does below (RULED: BEX-1; cx-platform-flow#42), and nothing wider: the
// lift is caps_push_runner_caller_grant's, restored on every exit path.
// The seam decides nothing else — no PEP (the counterparty admits the
// intent at ITS PEP, xap_identity_model.md §5.3), no pin bracket. A
// carriage that raises answers its refusal as a VALUE with the raise's own
// code and message, so the step fails with it recorded (§4.8).
fn coord_flow_carry(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if !args[2].is_element() || (args[2].element()).name != 'delegated-intent' {
		return mk_err(coord_err_flow_arg, 'E_COORD_ARG_INVALID: flow-perform {delegate: true} expects the step\'s [delegated-intent …] element (flow.md §4.12b)')
	}
	saved := code.caps_push_runner_caller_grant()
	r := code.apply_fn_value(args[1], [args[2]], mut env) or {
		code.caps_pop_grant(saved)
		if err is code.EvalError {
			return mk_err(err.code, err.msg())
		}
		return mk_err('cx-err:CXER0100', err.msg())
	}
	code.caps_pop_grant(saved)
	return r
}

fn coord_flow_perform(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len < 3 {
		return mk_err(coord_err_flow_arg, 'E_COORD_ARG_INVALID: flow-perform expects (journal, command, [do …], opts?)')
	}
	if args.len > 3 {
		if v := store.jrn_map_get(args[3], 'delegate') {
			if v == 'true' {
				return coord_flow_carry(args, mut env)
			}
		}
	}
	if !args[2].is_element() || (args[2].element()).name != 'do' {
		return mk_err(coord_err_flow_arg, 'E_COORD_ARG_INVALID: flow-perform expects the step\'s [do \'ns/verb\' [field value]…] element (RULED: #1260 CA-1)')
	}
	do_el := args[2].element()
	mut labels, mut vals := coord_flow_fields(do_el) or {
		return mk_err(coord_err_flow_arg, 'E_COORD_ARG_INVALID: ${err.msg()}')
	}
	// ── the STORE SLOT of a projected feature verb (RULED: CK-3, HOST-1) ──
	//
	// `$store` is NOT a parameter of a projected command def (HOST-1 retires
	// that shape) — it is bound in the def's environment BY THE LOADER, the
	// way a connector reaches `$host`. `coord_flow_perform` is that loader's
	// one caller for a projected verb, so it is where the binding happens:
	// straight into the projected def's own `defining_scope.bindings`, from
	// `opts.store`, before the invocation below resolves the body's free
	// `$store` reference against that scope. The RUNNER supplies it and the
	// record never carries it — the same posture as `opts.authz` below: the
	// deployment context on the XAP host, the `[store url=]` row's handle
	// under `cx flow serve`. Filled before the compensate branch too, since
	// a projected verb's compensator is projected from the same module and
	// shares its scope. A projected verb with no `opts.store` is refused
	// loud, never invoked with a hole where its store belongs. The write is
	// guarded (only when the scope carries none yet): every call of every
	// verb of one loaded module hands the SAME live handle for that module's
	// whole lifetime, so the guard makes this a one-time bind, not a write
	// on every act.
	if mut cl := resolve_closure(args[1], env) {
		if xap_ck3_is_projection(cl) && 'store' !in labels {
			mut slot := ?cx.Node(none)
			if args.len > 3 {
				slot = map_get_node(args[3], 'store')
			}
			if s := slot {
				if cl.defining_scope != unsafe { nil } && 'store' !in cl.defining_scope.bindings {
					mut ds := cl.defining_scope
					ds.bindings['store'] = s
				}
			} else {
				return mk_err(coord_err_flow_arg, 'E_COORD_ARG_INVALID: the act `${coord_flow_head(do_el)}` is a feature package\'s projected command def and the run names no `opts.store` — its body hands the feature\'s `apply` the environment\'s store binding: the deployment context on the XAP host, the `[store url=]` row under `cx flow serve` (RULED: CK-3)')
			}
		}
	}
	mut compensate := false
	if args.len > 3 {
		if v := store.jrn_map_get(args[3], 'compensate') {
			compensate = v == 'true'
		}
	}
	if compensate {
		// the paired compensator (§4.8) — the pairing lives on the command
		// DEF (commands_effects.md), never on the step.
		comp := code.command_compensator_name(args[1], mut env)
		if comp == '' {
			return mk_err(coord_err_flow_arg, 'E_COORD_ARG_INVALID: the act `${coord_flow_head(do_el)}` declares no [compensates] pairing, so it cannot be reversed — a pre-pivot step must be compensable (flow.md §4.7; `validate` refuses this document with CXER4954 before anything runs)')
		}
		// the compensator runs under the same grant as the forward act (below).
		csaved := code.caps_push_runner_caller_grant()
		r := code.command_invoke_compensator(args[1], comp, labels, vals, mut env) or {
			code.caps_pop_grant(csaved)
			return coord_flow_err('compensator `${comp}`', err.msg())
		}
		code.caps_pop_grant(csaved)
		return r
	}
	// ── the PEP: every step is admitted against the RUN'S RECORDED BASIS ──
	//
	// RULED: 1265-WF-40b. This is the seam the whole admission sentence hangs
	// on, and it is ONE seam on purpose: `cx flow run` and `cx flow serve`
	// both reach it through `advance`, so the two faces are byte-identical for
	// free and neither face carries a second decision point.
	//
	// Flow decides NOTHING here. It reads the act's own authority declaration
	// (`[requires …]`, the command DEF's, never the step's), and asks the ONE
	// PEP routine, which asks the ONE decider (`authz_decide`) — `authz.cx:5-8`:
	// authz decides, the bus is the single enforcement point, and flow adds no
	// capability of its own. What flow contributes is the BASIS: the run's
	// recorded `actor`/`authority`, threaded here by `f--perform-act`, never
	// the courier's own and never a binding row's (§4.5's courier rule).
	//
	// FAIL-CLOSED exactly where authority is DECLARED: an act with `[requires]`
	// and no `opts.authz` handle is refused, because a courier that omits one
	// opts key must not thereby bypass the PEP (1265-PB-1). An act that
	// declares NO `[requires]` declares no authority requirement and runs —
	// the same reading `[idempotent]` and `[effects]` get, where an absent
	// clause is an absent obligation. Measured on landing: zero flow fixtures
	// declared `[requires]`, so no case that predates this moved.
	//
	// WHERE THIS SITS, and the fork it decides: AFTER the compensate branch
	// returns, so a COMPENSATOR is NOT admitted at the PEP — only the forward
	// act is. 1265-WF-40b ruled the mechanism for "every step", and a
	// compensation is §4.8's reversal of one, not a step of its own, so this
	// is a real fork and the placement should not make it silently. The
	// argument for the placement is that a compensator the PEP refuses would
	// strand the run `[conflict kind=:uncompensatable]` for an authority
	// reason rather than an effect one, and §4.8's reverse path is the
	// runner's own obligation to complete once the forward act has run. The
	// argument against is symmetry: `[compensates]` names an ordinary command
	// which may declare its own `[requires]`. Put to Fable on #1265 as a
	// letter; if it rules the other way this call moves ABOVE the compensate
	// branch and nothing else here changes.
	if refusal := coord_flow_admit(args, do_el, mut env) {
		return refusal
	}
	// [requires-at] admission: the pin bracket, per act, leak-proof — the
	// flow runner is a journal-bound commit site exactly as the saga runner
	// was (a pinned command invoked outside one refuses CXER4951).
	mut pin_src := ''
	if pstream, pseq, phash := code.command_pin_of(args[1], mut env) {
		if refusal := store.coord_pin_check(args[0], pstream, pseq, phash) {
			return refusal
		}
		if sa := code.command_pin_src_addr(args[1], mut env) {
			pin_src = sa
			code.command_pin_admit(mut env, sa)
		}
	}
	// ── the act's grant (RULED: BEX-1 — cx-platform-flow#12 (a)) ──────────
	//
	// This seam is reached inside the RUNNER verb's own `[effects]` extent
	// (`start` / `advance` declare `[read] [write] [clock]` and a command body
	// runs under caller's grant ∩ declared set, code.md §12.2.7), and the act
	// is not the runner's effect. It runs under the grant the runner verb's
	// caller held — the process grant of `cx flow run` / `cx flow serve` / the
	// XAP host — and the act def's OWN `[effects]`, where one is declared,
	// narrows it again on the ordinary command path (flow.md §5: "a step's act
	// needs whatever its own `[effects]` declare … never widened by the flow").
	// Restored on every exit path; nothing wider than that caller's grant is
	// ever installed (caps_push_runner_caller_grant).
	asaved := code.caps_push_runner_caller_grant()
	res := code.command_invoke_labeled(args[1], labels, vals, mut env) or {
		code.caps_pop_grant(asaved)
		if pin_src != '' {
			code.command_pin_clear(mut env, pin_src)
		}
		return coord_flow_err('the act `${coord_flow_head(do_el)}`', err.msg())
	}
	code.caps_pop_grant(asaved)
	if pin_src != '' {
		code.command_pin_clear(mut env, pin_src)
	}
	return res
}

// coord_flow_admit is the flow act path's PEP call: none when the act is
// admitted (including the common case of an act that declares no authority
// requirement), or the step's own refusal value when it is not.
//
// The capability asked for is the requirement token with its `cap:` domain
// separator stripped — `[requires cap:orders/pick]` asks for `orders/pick`.
// `cap:` is the trust-input separator (`core/commands_effects.md` §6, L114) and
// this is one rule with no branch: the token after it names what the basis must
// convey, whether that is a capability name or an artifact address a grant
// lists. `authz_commit_impl`'s extra live re-resolution of a `cap:` clause is
// the COMMIT point's own rule and stays there, unchanged.
//
// The request's slice is the run's home stream (the step writes there) and its
// tenant is `opts.tenant` when the caller names one — absent, the store's own
// tenant governs, which is the same partition the handle already chose (§4.6).
fn coord_flow_admit(args []cx.Node, do_el cx.Element, mut env MatchEnv) ?cx.Node {
	reqs := code.command_requires_of(args[1], mut env)
	opts := if args.len > 3 { authz_opts(args[3]) } else { map[string]cx.Node{} }
	// X2 on the deployment face (RULED: XAP-1a, 1265-WF-40b). A feature
	// verb's authority requirement at the XAP face is the VERB itself — the
	// capability the host's PEP decides for a direct emit (N-COMPOSE-2) — so
	// a projected feature verb is admitted "only where that actor could have
	// emitted the act directly" when the runner hands the PEP an authority
	// store: the deployment host passes its runtime's, and a principal is the
	// root of its own chain there exactly as at the cascade's PEP
	// (xap_pep_admits, N-TRUST-1). `cx flow serve` holds no composed grammar
	// and passes no store, so it decides only what a def DECLARES — the
	// difference the gate's fixtures stay clear of (acts that declare no
	// [requires], flag 3 of the XAP-1 draft).
	mut verb := ''
	if cl := resolve_closure(args[1], env) {
		if xap_ck3_is_projection(cl) {
			verb = coord_flow_head(do_el)
		}
	}
	if reqs.len == 0 && (verb == '' || 'authz' !in opts) {
		return none // no declared authority requirement, nothing to decide
	}
	actor := authz_opt_str(opts, 'actor', '')
	basis := authz_opt_str(opts, 'authority', '')
	slice := authz_opt_str(opts, 'stream', '')
	tenant := authz_opt_str(opts, 'tenant', '')
	handle := opts['authz'] or {
		return mk_err(code.authz_err_unauthorized, 'E_AUTHZ_UNAUTHORIZED: the act `${coord_flow_head(do_el)}` declares [requires ${reqs.join(' ')}] and the run names no `opts.authz` authority store, so its basis cannot be decided — [requires] is fail-closed at the trust boundary (core/commands_effects.md §6; flow.md §4.5, RULED: 1265-WF-40b) (cx-err:CXER4700)')
	}
	s := authz_store_from_arg(handle) or {
		return mk_err(code.authz_err_unauthorized, 'E_AUTHZ_UNAUTHORIZED: the act `${coord_flow_head(do_el)}` declares [requires ${reqs.join(' ')}] and `opts.authz` is not an open [authz-store] handle, so its basis cannot be decided (flow.md §4.5, RULED: 1265-WF-40b) (cx-err:CXER4700)')
	}
	if verb != '' && xap_actor_kind(actor) != 'principal' {
		decision := authz_pep_decide(s, xap_actor_kind(actor), actor, verb, slice, tenant, basis)
		if !(decision.is_element() && (decision.element()).name == 'permit') {
			return mk_err(code.authz_err_unauthorized, 'E_AUTHZ_UNAUTHORIZED: the act `${verb}` is a feature verb the deployment host admits at its PEP, and the run\'s recorded basis does not convey it to `${actor}` (${authz_decision_reason(decision)}) — a step is admitted only where its actor could have emitted the act directly (flow.md §4.5, X2; RULED: 1265-WF-40b, XAP-1a) (cx-err:CXER4700)')
		}
	}
	for req in reqs {
		capability := if req.starts_with('cap:') { req[4..] } else { req }
		decision := authz_pep_decide(s, '', actor, capability, slice, tenant, basis)
		if decision.is_element() && (decision.element()).name == 'permit' {
			continue
		}
		// the denial's own REASON travels with the refusal: D-C1 says the
		// denial names the failing conjunct, and a step whose record says only
		// "denied" leaves an operator with nothing to act on. `:no-grant` and
		// `:basis-not-in-chain` are different operational facts.
		return mk_err(code.authz_err_unauthorized, 'E_AUTHZ_UNAUTHORIZED: the act `${coord_flow_head(do_el)}` requires `${capability}` and the run\'s recorded basis does not convey it (${authz_decision_reason(decision)}) — a step is admitted against the RUN\'s basis, never the courier\'s and never authority the actor holds elsewhere (flow.md §4.5, RULED: 1265-WF-40b) (cx-err:CXER4700)')
	}
	return none
}

// flow_stdlib_builtin is the env-aware cx-platform/flow dispatcher (the act
// seam executes a command body — it needs the evaluator). Registered via
// ring2_env_register_main (ring2_register.v), beside authz-commit.
pub fn flow_stdlib_builtin(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	match name {
		'flow-perform' { return coord_flow_perform(args, mut env) }
		else { return none }
	}
}
