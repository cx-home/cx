module code

import cx

// consistency_vocab.v — the ONE authority for the stream-7 declare-and-verify
// consistency vocabulary (spec/03-approved/core/consistency_vocabulary.md, letters
// L122–L125; campaign #679). Every consistency-bearing surface (journal open/
// attach floors first; store/fabric/xsp floors follow with their waves) parses
// declarations and builds refusals THROUGH this file — a second token list or
// a second refusal shape is a drift hole.
//
// The vocabulary is a CLOSED set of atoms (closure is a MUST: an unknown
// token is a typed error, never ignored) and a lattice of independent
// conjuncts, not a level ladder. Satisfy-or-reject, fail-loud, never
// approximate. `:exactly-once` and `:serializable` are in the closed set as
// PERMANENT teaching refusals — the refusal names the answer ([idempotent] /
// stream 10's coordination design) instead of leaving the caller to assume.
//
// RS-24 (owner D28a, D34a): moved DOWN from vcx/platform/ into Ring 1. Its
// callers are the store (journal, store, live, porcelain) and fabric, and it is
// pure — atoms, lists and refusal values, no socket, store or clock — so it
// lives below both instead of in the application host that neither may
// import. The three journal constructors it borrowed are the cx.mk_string,
// cx.mk_int and bus_empty they wrapped; no refusal text moved.

// ── error band CXER4990–4999 (consistency_vocabulary.md §5; governance §9.6) ─

const cst_err_unsatisfiable = 'cx-err:CXER4990' // E_CONSISTENCY_UNSATISFIABLE
const cst_err_pin_uncoverable = 'cx-err:CXER4991' // E_CONSISTENCY_PIN_UNCOVERABLE

// cst_closed_set — the L122 closed vocabulary, bare atom names (the surface
// spelling is `:name`). `snapshot-isolation`, `causal`, `eventual` are OUT
// entirely (admitting them as refusals implies roadmap); `valid-at` is a
// bitemporal query parameter, not a consistency token (the two axes never
// fuse).
const cst_closed_set = [
	'prefix-consistent',
	'at-seq-pinned',
	'at-head-set',
	'linearizable-ref',
	'read-your-writes',
	'monotonic-reads',
	'gapless',
	'at-least-once',
	'exactly-once',
	'serializable',
]

// cst_consumer_checkable — the two tokens whose checks a CONSUMER surface
// can run unconditionally against its own cursor (stream 3's live rung=
// opt accepts exactly these two alongside its adapter-ladder atoms — one
// name authority, no drift).
pub const cst_consumer_checkable = ['monotonic-reads', 'gapless']

// cst_atom builds an atom-typed scalar node (renders `:name`).
pub fn cst_atom(name string) cx.Node {
	return cx.mk_scalar(.atom_type, cx.sv_of(name))
}

// cst_kv builds a one-child context element, e.g. [token :gapless].
fn cst_kv(name string, child cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  name
		items: [child]
	})
}

// cst_context assembles the D-C1 structured naming children on a refusal:
// [context [stage :s] [token …] [surface '…'] [guarantees :a :b …] [answer '…']?].
// The token child is an ATOM for closed-set spellings and the offending
// VALUE verbatim for out-of-vocabulary ones (a string spelling renders
// quoted — visibly not an atom).
fn cst_context(stage string, token cx.Node, surface string, guarantees []string, answer string) cx.Node {
	mut items := []cx.Node{}
	items << cst_kv('stage', cst_atom(stage))
	items << cst_kv('token', token)
	items << cst_kv('surface', cx.mk_string(surface))
	if guarantees.len > 0 {
		mut g := []cx.Node{}
		for t in guarantees {
			g << cst_atom(t)
		}
		items << cx.mk_element(cx.Element{
			name:  'guarantees'
			items: g
		})
	}
	if answer != '' {
		items << cst_kv('answer', cx.mk_string(answer))
	}
	return cx.mk_element(cx.Element{
		name:  'context'
		items: items
	})
}

// cst_refusal builds the CXER4990 refusal err VALUE (declarations refuse
// loudly — §5): [err code= message= [context …]]. The message carries the
// human sentence; the context children carry the machine-checkable D-C1
// naming (failing stage + failing token + surface + the advertised set).
pub fn cst_refusal(stage string, token cx.Node, token_text string, surface string, guarantees []string, why string, answer string) cx.Node {
	msg := 'E_CONSISTENCY_UNSATISFIABLE: ${token_text} at ${surface} (stage ${stage}) — ${why}'
	e := mk_err(cst_err_unsatisfiable, msg)
	mut ee := *e.element()
	ee.items << cst_context(stage, token, surface, guarantees, answer)
	return cx.mk_element(ee)
}

// cst_pin_refusal builds the CXER4991 companion (a declared position no
// longer resolvable, AFTER the resolve-through-covering-snapshot rule):
// [err code= message= [context [stage :read] [token …] [surface '…']
// [requested N] [floor B] [resolve-through '…']]].
pub fn cst_pin_refusal(surface string, token string, requested int, floor int, resolve string) cx.Node {
	msg := 'E_CONSISTENCY_PIN_UNCOVERABLE: :${token} at ${surface} — position ${requested} needs the pruned prefix (retained floor is ${floor}); ${resolve}'
	e := mk_err(cst_err_pin_uncoverable, msg)
	mut ee := *e.element()
	mut items := []cx.Node{}
	items << cst_kv('stage', cst_atom('read'))
	items << cst_kv('token', cst_atom(token))
	items << cst_kv('surface', cx.mk_string(surface))
	items << cst_kv('requested', cx.mk_int(requested))
	items << cst_kv('floor', cx.mk_int(floor))
	items << cst_kv('resolve-through', cx.mk_string(resolve))
	ee.items << cx.mk_element(cx.Element{
		name:  'context'
		items: items
	})
	return cx.mk_element(ee)
}

// cst_read_declared reads the `consistency` opts key (a map value's entry, or
// the unevaluated `[map …]` literal): one atom or a `(…, …)` sequence of
// atoms. Tokens are TYPE-STRICT atoms — a string spelling is refused (stage
// `vocabulary`), so a quoted near-miss can never silently declare. Absent key
// → (empty, ok).
// Returns (tokens, refusal-err, ok).
pub fn cst_read_declared(opts cx.Node, surface string) ([]string, cx.Node, bool) {
	empty := bus_empty()
	m := opts
	if m.is_map_node() {
		for e in m.map_entries() {
			if e.key_image_is('consistency') {
				mut toks := []string{}
				for v in m_key_values([e.value]) {
					if v.is_scalar_node() {
						if v.scalar_kind() == .atom_type {
							sv := v.scalar_node().value
							if sv.is_string() {
								toks << sv.string_value()
								continue
							}
						}
					}
					// non-atom value: refuse with the offending value verbatim
					return []string{}, cst_refusal('vocabulary', v, cst_value_text(v),
						surface, [], 'consistency tokens are atoms from the closed vocabulary — a non-atom spelling never declares silently', ''), false
				}
				return toks, empty, true
			}
		}
	}
	if m.is_element() {
		if m.element_head().name == 'map' {
			for it in m.element().items {
				if it.is_element() && it.element_head().name == 'consistency' {
					mut toks := []string{}
					for v in m_key_values(it.element().items) {
						if v.is_scalar_node() {
							if v.scalar_kind() == .atom_type {
								sv := v.scalar_node().value
								if sv.is_string() {
									toks << sv.string_value()
									continue
								}
							}
						}
						// non-atom value: refuse with the offending value verbatim
						return []string{}, cst_refusal('vocabulary', v, cst_value_text(v),
							surface, [], 'consistency tokens are atoms from the closed vocabulary — a non-atom spelling never declares silently', ''), false
					}
					return toks, empty, true
				}
			}
		}
	}
	return []string{}, empty, true
}

// m_key_values flattens a map entry's value position: a single scalar value,
// or the items of a sequence value.
fn m_key_values(items []cx.Node) []cx.Node {
	mut out := []cx.Node{}
	for v in items {
		if v.is_element() && (v.element_head().name == code.seq_marker_name || v.element_head().name == '') {
			for s in v.element().items {
				out << s
			}
		} else {
			out << v
		}
	}
	return out
}

// cst_value_text renders a token value for the refusal message (`:name` for
// atoms, the quoted image otherwise).
fn cst_value_text(v cx.Node) string {
	if v.is_scalar_node() {
		sv := v.scalar_node().value
		if sv.is_string() {
			if v.scalar_kind() == .atom_type {
				return ':${sv.string_value()}'
			}
			return '"${sv.string_value()}"'
		}
	}
	return 'non-atom value'
}

// cst_check_floor validates a declared token list ONCE, at declaration time,
// against the surface's advertised guarantee set (L123 — the handle/session
// floor; the store HTTP plane pre-flight model). Order of scrutiny per token: closed-set
// membership (unknown → stage `vocabulary`), the two teaching refusals, then
// the advert. Returns the first refusal, or none when every token is
// satisfied.
pub fn cst_check_floor(declared []string, surface string, advert []string) ?cx.Node {
	for t in declared {
		if t !in cst_closed_set {
			return cst_refusal('vocabulary', cst_atom(t), ':${t}', surface, [],
				'unknown token — the consistency vocabulary is a closed set; unknown tokens are typed errors, never ignored', '')
		}
		if t == 'exactly-once' {
			return cst_refusal('floor', cst_atom(t), ':${t}', surface, advert,
				'permanently refused — exactly-once delivery is not a property any substrate can promise end-to-end; declare the command [idempotent] (code.md command clauses) and retry: effect-boundary dedup answers the replay',
				'[idempotent]')
		}
		if t == 'serializable' {
			// stream 10 SHIPPED (L160): the refusal retargets to the live
			// escrow/choreography pattern — the intent :serializable names is
			// satisfiable as reserve-then-confirm without a global
			// serialization point. The choreography verb is cx-platform/flow's
			// `start` since #1265 W1 retired `journal saga-run` (RULED:
			// 789-WF-0 (a)): an answer may only name a verb that exists.
			return cst_refusal('floor', cst_atom(t), ':${t}', surface, advert,
				'refused — no surface advertises a global serial order; the intent is the stream-10 escrow/choreography pattern: reserve-then-confirm ([$authz:allocate] escrow), a [requires-at] admission pin at the commit point, and [$flow:start] choreography (cross_stream_coordination; platform/flow.md)',
				'the stream-10 escrow/choreography pattern (reserve-then-confirm; [requires-at]; flow start)')
		}
		if t !in advert {
			return cst_refusal('floor', cst_atom(t), ':${t}', surface, advert,
				'the surface does not advertise this guarantee — satisfy-or-reject, never approximate', '')
		}
	}
	return none
}
