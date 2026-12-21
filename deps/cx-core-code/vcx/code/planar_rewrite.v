module code

// planar_rewrite.v — the L96 execution-equivalence set with the err-totality
// rule (spec/03-approved/core/planar_algebra.md §2 L96; W5 of the I5 stream-2
// ledger). These are EXECUTOR rewrites: they never move the plan address
// (code.md §7.9 step 1), and every applied rewrite is REPORTABLE (the
// honest-reporting obligation, runtime_representation.md §7 — the
// columnar_pushdown status-flag precedent).
//
// The normative set: σ/σ commutation; σ-pushdown below τ; NEVER across λ
// (order-fixing barriers); π pruning; join reordering/placement over pure
// predicates.
//
// THE ERR RULE (L96, normative rationale): an err-valued predicate
// short-circuits the whole comprehension (§7.2's normative guard rule),
// and err-raising order is NOT declared unobservable — fail-loud fidelity
// outranks optimizer freedom. A rewrite is therefore admissible only when
// it can neither CREATE, DESTROY, nor REORDER an err observation.
//
// The engine's err-observability map (§7.2 verbatim + live ground truth,
// probed at W5): [where] guards and generator SOURCES surface
// whole-comprehension errs; [order-by]/[group-by] KEYS and [= …] BINDER
// values carry errs INERTLY (per-frame values under §9.2 operand
// propagation — observable only where read). The gates below are
// deliberately CONSERVATIVE — some also guard channels that are inert
// under shipped semantics (τ keys, binder exprs); a conservative decline
// is always sound, and the analyzer is the stream-16 seam:
//
//   - moving σ past τ changes σ's evaluation order (sorted vs source) —
//     the predicate must be established total; the τ key is ALSO gated
//     (conservative: key errs are inert today, the gate survives any
//     future loudening);
//   - commuting σ/σ reorders the two predicates' err observations — both
//     must be total;
//   - moving σ past a [= …] extension or a generator drops frames before
//     the crossed clause evaluates — generator sources surface comp-errs
//     (gate REQUIRED); binder exprs are gated conservatively;
//   - pruning an unread, γ-unobservable [= …] binder is sound today
//     (binder errs are inert and the binder is unread) — still gated
//     conservatively on totality;
//   - generator REORDERING changes the Cartesian result order (the algebra
//     is ordered), so v1 admits none — candidates are declined loudly;
//   - σ never crosses λ: within one comprehension λ is position-independent
//     (the §7.9 OFFSET/LIMIT reading — crossing a λ clause in the clause
//     list is a semantic no-op, not a rewrite), so the REAL λ barrier is
//     the nested-comprehension boundary: σ over a generator whose source
//     is a nested comprehension carrying λ is DECLINED (pushing inside
//     would filter before the truncation — a different relation).
//
// ESTABLISHED TOTALITY (the stream-16 seam): a predicate/key/expression is
// established total when this module can PROVE it cannot produce an err on
// any input; absent a proof it is treated as partial and the rewrite is
// declined with the reason named. v1 is deliberately conservative —
// structural equality, EBV coercion, binding-path navigation, and the
// whitelisted total builtins are proven; STRICT ordered comparison and
// arithmetic are partial without shape inference (stream 16 strengthens
// this analyzer; its inference plugs in here).
//
// Entry is membership-gated like every planar consumer (typed CXER0120).

import cx

// PlanarRewriteEntry — one applied rewrite (kind from the closed vocabulary
// below + a human-readable detail naming the clause).
pub struct PlanarRewriteEntry {
pub:
	kind   string
	detail string
}

// PlanarRewriteDecline — one candidate the err rule (or an order barrier)
// refused, with the reason named. Declines are part of the report: "no
// silent full-scan masquerading as pushdown" applies to rewrites too.
pub struct PlanarRewriteDecline {
pub:
	kind   string
	reason string
}

pub struct PlanarRewriteReport {
pub mut:
	applied  []PlanarRewriteEntry
	declined []PlanarRewriteDecline
}

// planar_rewrite applies the admissible L96 rewrites to a planar MEMBER,
// returning the rewritten comprehension and the full report. A non-member
// refuses with the typed CXER0120 message (planar consumers gate entry).
pub fn planar_rewrite(n cx.ProgramNode) !(cx.ProgramForComp, PlanarRewriteReport) {
	if r := planar_membership(n) {
		return error('comprehension is not planar: ${r.reason} (membership point ${r.point}, code.md §7.8) (${planar_err_code})')
	}
	comp := planar_rewrite_unwrap(n) or {
		return error('not a comprehension (${planar_err_code})')
	}
	mut report := PlanarRewriteReport{}
	out := planar_rewrite_comp(comp, mut report)
	return out, report
}

fn planar_rewrite_unwrap(n cx.ProgramNode) ?cx.ProgramForComp {
	if n is cx.ProgramForComp {
		return n
	}
	if n is cx.Program {
		return planar_rewrite_unwrap(n.body)
	}
	return none
}

// planar_rewrite_report_node renders a report as a CX element for status /
// introspection surfaces (the W6 store:query consumer).
pub fn planar_rewrite_report_node(r PlanarRewriteReport) cx.Node {
	mut items := []cx.Node{}
	for a in r.applied {
		items << cx.mk_element(cx.Element{
			name:  'applied'
			attrs: [
				cx.Attribute{
					name:  'kind'
					value: cx.sv_of(a.kind)
				},
				cx.Attribute{
					name:  'detail'
					value: cx.sv_of(a.detail)
				},
			]
		})
	}
	for d in r.declined {
		items << cx.mk_element(cx.Element{
			name:  'declined'
			attrs: [
				cx.Attribute{
					name:  'kind'
					value: cx.sv_of(d.kind)
				},
				cx.Attribute{
					name:  'reason'
					value: cx.sv_of(d.reason)
				},
			]
		})
	}
	return cx.mk_element(cx.Element{
		name:  'rewrites'
		items: items
	})
}

// ── the rewrite pass ──────────────────────────────────────────────────────────

fn planar_rewrite_comp(f cx.ProgramForComp, mut report PlanarRewriteReport) cx.ProgramForComp {
	// Recurse into nested planar comprehensions in generator-source
	// position first (each is its own relation).
	mut clauses := []cx.ProgramForClause{cap: f.clauses.len}
	for c in f.clauses {
		if c.kind == .generator {
			if src := c.source {
				if src is cx.ProgramForComp {
					rewritten := planar_rewrite_comp(src, mut report)
					clauses << cx.ProgramForClause{
						...c
						source: cx.ProgramNode(rewritten)
					}
					continue
				}
			}
		}
		clauses << c
	}
	clauses = planar_prune_extends(clauses, f, mut report)
	clauses = planar_place_filters(clauses, mut report)
	return cx.ProgramForComp{
		...f
		clauses: clauses
	}
}

// planar_placement_budget_kind — the decline recorded when the placement
// scan exceeds its step budget. A placement pass that does not terminate is
// the worst refusal shape there is (it took the `-j` jobserver with it for
// 63 minutes on 2026-09-05, the symptom that withdrew 1250-Q1), so the scan
// carries a bound and answers the ORIGINAL clause order when it breaches it
// — fail-closed, named, never silent.
pub const planar_placement_budget_kind = 'sigma-placement-budget'

// planar_place_filters_comp is THE entry point for the σ-placement pass over
// a comprehension that has NOT been through the membership gate — the general
// evaluator's caller (#1250). `planar_rewrite` keeps its own path for planar
// members.
pub fn planar_place_filters_comp(f cx.ProgramForComp) cx.ProgramForComp {
	mut report := PlanarRewriteReport{}
	placed := planar_place_filters(f.clauses, mut report)
	return cx.ProgramForComp{
		...f
		clauses: placed
	}
}

// ── the #1250 audit's probe surface ──────────────────────────────────────────
//
// PlanarPlacementProbe carries everything the σ-placement audit records for
// ONE comprehension, in PLAIN scalars. No AST value crosses this boundary on
// purpose: `cx.ProgramNode`'s zero value has no base case (`cx.Program.body`
// is itself a `ProgramNode`), so any type V's cgen must synthesize a default
// for — a multi-return carrying `[]cx.ProgramForClause`, a function whose
// flow falls off the end returning `cx.ProgramForComp` — recurses until
// "reached maximum levels of nesting". Measured three times on the planar
// umbrella before the boundary was drawn here.
pub struct PlanarPlacementProbe {
pub:
	// generator_binds — what the ONE #1150 walk collects for the first
	// generator, in pattern source order, plus the anonymous generator's own
	// name (`_` for `[in SRC]`, which bind_for_item really does bind).
	generator_binds []string
	// predicate_total — planar_established_total's verdict on the σ (the LAST
	// [where] in source order; a probe places one σ under test).
	predicate_total bool
	kinds_before    []string
	kinds_after     []string
	sigma_before    int
	sigma_after     int
	// placed_source — the rewritten comprehension, rendered, so a caller can
	// evaluate it against the original and compare answers byte for byte.
	placed_source string
	report        PlanarRewriteReport
}

// planar_placement_probe parses one comprehension SOURCE, runs the placement
// pass over its clause list, and answers what happened.
pub fn planar_placement_probe(src string) !PlanarPlacementProbe {
	prog := code_parse_program(src)!
	comp := planar_rewrite_unwrap(cx.ProgramNode(prog)) or {
		return error('planar_placement_probe: not a bare comprehension: ${src}')
	}
	mut binds := []string{}
	for c in comp.clauses {
		if c.kind != .generator {
			continue
		}
		mut has_pattern := false
		if pex := c.expr {
			has_pattern = true
			binds << planar_generator_pattern_binds_ordered(pex)
		} else if sx := c.source {
			if sx is cx.ProgramPattern {
				has_pattern = true
				binds << planar_generator_pattern_binds_ordered(sx)
			}
		}
		if !has_pattern && c.bind != '' {
			binds << c.bind
		}
		break
	}
	mut sigma_src := ''
	mut sigma_before := -1
	mut pred_total := false
	mut kinds_before := []string{cap: comp.clauses.len}
	for i, c in comp.clauses {
		kinds_before << c.kind.str()
		if c.kind == .filter {
			if e := c.expr {
				sigma_src = program_node_to_source(e)
				sigma_before = i
				pred_total = planar_established_total(e)
			}
		}
	}
	mut report := PlanarRewriteReport{}
	placed := planar_place_filters(comp.clauses, mut report)
	mut kinds_after := []string{cap: placed.len}
	mut sigma_after := -1
	for i, c in placed {
		kinds_after << c.kind.str()
		if sigma_after < 0 && c.kind == .filter {
			if e := c.expr {
				if program_node_to_source(e) == sigma_src {
					sigma_after = i
				}
			}
		}
	}
	return PlanarPlacementProbe{
		generator_binds: binds
		predicate_total: pred_total
		kinds_before:    kinds_before
		kinds_after:     kinds_after
		sigma_before:    sigma_before
		sigma_after:     sigma_after
		placed_source:   program_node_to_source(cx.ProgramNode(cx.ProgramForComp{
			...comp
			clauses: placed
		}))
		report: report
	}
}

// planar_for_comp_sources answers every `[?for]` a program contains, rendered
// — the termination self-test's input (it runs the pass over every
// comprehension in `scripts/gen_guide/stdlib_docs_check.cx`). Sources, again,
// so no AST value crosses the boundary.
pub fn planar_for_comp_sources(src string) ![]string {
	prog := code_parse_program(src)!
	mut out := []string{}
	planar_collect_for_comp_sources(cx.ProgramNode(prog), mut out)
	return out
}

fn planar_collect_for_comp_sources(n cx.ProgramNode, mut out []string) {
	match n {
		cx.Program {
			planar_collect_for_comp_sources(n.body, mut out)
		}
		cx.ProgramForComp {
			out << program_node_to_source(n)
			for item in cx.for_comp_children(n) {
				planar_collect_for_comp_sources(item.node, mut out)
			}
		}
		cx.ProgramDirective {
			for slot in n.slots() {
				planar_collect_for_comp_sources(slot.value, mut out)
			}
		}
		cx.ProgramCall {
			for arg in n.args() {
				planar_collect_for_comp_sources(arg, mut out)
			}
		}
		cx.ProgramLiteral {
			for child in n.items() {
				planar_collect_for_comp_sources(child, mut out)
			}
			for slot in n.slots() {
				planar_collect_for_comp_sources(slot.value, mut out)
			}
			for attr in n.attrs() {
				planar_collect_for_comp_sources(attr.value, mut out)
			}
		}
		cx.ProgramPattern {
			for child in n.body {
				planar_collect_for_comp_sources(child, mut out)
			}
		}
		else {}
	}
}

// planar_place_filters moves each σ to its earliest admissible position
// (σ-pushdown below τ, σ/σ commutation, σ-placement across independent
// generators and extensions), gated clause-by-clause by the err rule.
fn planar_place_filters(clauses_in []cx.ProgramForClause, mut report PlanarRewriteReport) []cx.ProgramForClause {
	mut clauses := clauses_in.clone()
	// Termination bound (#1250): every accepted move strictly lowers the
	// number of NON-filter clauses standing to the left of some σ, so the
	// pass cannot take more than that many moves plus one pass over the
	// list. The bound is generous; breaching it means the progress
	// argument is wrong, and the honest answer then is the input order.
	mut budget := clauses.len * clauses.len + 4 * clauses.len + 64
	mut i := 0
	for i < clauses.len {
		if budget <= 0 {
			report.declined << PlanarRewriteDecline{
				kind:   planar_placement_budget_kind
				reason: 'the σ-placement scan exceeded its step budget — the clause list is answered UNCHANGED (a placement pass that does not terminate is a defect, not an optimization)'
			}
			return clauses_in.clone()
		}
		budget--
		c := clauses[i]
		if c.kind != .filter {
			i++
			continue
		}
		pred := c.expr or {
			i++
			continue
		}
		mut free := map[string]bool{}
		planar_free_bindings(pred, map[string]bool{}, mut free)
		// The IMPLICIT names (#1250, audit rows A3/A4). planar_free_bindings
		// drops `_`, `_position`, `_last`, `key`, `count` and `group` from a
		// predicate's free set, so the dependency check cannot vouch for a σ
		// that reads one. planar_group_reads sees them all.
		//   * `$_` IS a binder: `[in SRC]` carries bind `_` and bind_for_item
		//     binds it to each item, so a σ reading `$_` depends on that
		//     generator — put the name back into `free` and let the ordinary
		//     dependency floor stop it.
		//   * `$_position` / `$_last` are bound at the YIELD boundary and
		//     `$key` / `$count` / `$group` are γ products: no clause in this
		//     list is their binder, so the floor has nothing to catch. The σ
		//     does not move at all — fail-closed, named.
		mut implicit := map[string]bool{}
		planar_group_reads(pred, mut implicit)
		if '_' in implicit {
			free['_'] = true
		}
		mut sigma_pinned := ''
		for rn in planar_sigma_pinning_names {
			if rn in implicit {
				sigma_pinned = rn
				break
			}
		}
		if sigma_pinned != '' {
			report.declined << PlanarRewriteDecline{
				kind:   'sigma-placement'
				reason: 'the predicate reads `\$${sigma_pinned}`, an implicit name no clause in this list binds — the dependency floor cannot vouch for it, so the σ is not placed (the err rule\'s fail-safe side)'
			}
			i++
			continue
		}
		pred_total := planar_established_total(pred)
		// Scan left for the earliest admissible slot.
		mut target := i
		mut crossings := []PlanarRewriteEntry{}
		// σ/σ commutation is admissible in BOTH directions, so a pass that
		// takes it whenever it is admissible swaps two total filters forever
		// (#1250: `scripts/gen_guide/stdlib_docs_check.cx` lines 194 and 216 —
		// 63 minutes holding the -j jobserver on 2026-09-05). A commutation is
		// therefore PENDING until the scan crosses a NON-filter clause beyond
		// it; a trailing run of commutations is discarded and the filters keep
		// their relative order. Termination follows: every accepted move
		// strictly lowers the number of non-filter clauses standing left of
		// some σ. Admissible is not progress.
		mut pending := []PlanarRewriteEntry{}
		for j := i - 1; j >= 0; j-- {
			cj := clauses[j]
			match cj.kind {
				.par, .lazy, .ordered {
					// erased hints — crossing is invisible, not a rewrite.
					crossings << pending
					pending.clear()
					target = j
					continue
				}
				.limit, .take, .drop {
					// λ is position-independent within the clause list (the
					// §7.9 OFFSET/LIMIT reading) — crossing the CLAUSE is a
					// semantic no-op, not σ-across-λ. Not reported. In the
					// general evaluator the same holds by construction:
					// build_for_limit_state reads every λ clause up front and
					// run_for_clauses passes each through (#1250).
					crossings << pending
					pending.clear()
					target = j
					continue
				}
				.group_by {
					// γ barrier: a σ after [group-by] filters GROUP frames.
					break
				}
				.window, .pivot_by {
					// ω barrier (code.md §7.2a): a σ after a [window] filters
					// WINDOWED frames — hoisting it above would change which
					// rows every window holds. Never crossed. A [pivot-by]
					// (cx-core-code#250) is never crossed either.
					break
				}
				.generator {
					mut binds := map[string]bool{}
					mut has_pattern := false
					if pex := cj.expr {
						// EVERY pattern kind's captures, through the one walk
						// (RULED: 1150-a) — a σ hoisted above a generator whose
						// destructured capture it reads would read an unbound
						// name, which is exactly the dependency floor below.
						has_pattern = true
						planar_pattern_binds(pex, mut binds)
					} else if sx := cj.source {
						// The pattern-generator SHORTCUT (grammar [129b1],
						// #1250 audit row P7): `[row \$x]` carries its pattern
						// in the SOURCE slot and leaves `expr` empty, so a
						// dependency check that reads only the pattern slot
						// sees NO binds for a clause that binds. The same
						// 1150-a walk answers it.
						if sx is cx.ProgramPattern {
							has_pattern = true
							planar_pattern_binds(sx, mut binds)
						}
					}
					if !has_pattern && cj.bind != '' {
						// A generator with no pattern binds its name to each
						// item — INCLUDING the anonymous `[in SRC]`, whose name
						// is `_` (#1250 audit row P1: bind_for_item sets it,
						// and reading `\$_` is reading this generator's item).
						binds[cj.bind] = true
					}
					mut depends := false
					for name, _ in binds {
						if name in free {
							depends = true
							break
						}
					}
					if depends {
						// dependency floor; also THE cross-comprehension
						// barrier: a nested source carrying λ is where
						// σ-across-λ would happen — declined loudly.
						if src := cj.source {
							if src is cx.ProgramForComp {
								if src.clauses.any(it.kind in [.limit, .take, .drop]) {
									report.declined << PlanarRewriteDecline{
										kind:   'sigma-pushdown-into-source'
										reason: 'σ across λ (order-fixing barrier): the generator source is a nested comprehension carrying [limit]/[take]/[drop] — filtering below its truncation is a different relation'
									}
								}
							}
						}
						break
					}
					if !pred_total {
						report.declined << PlanarRewriteDecline{
							kind:   'sigma-placement'
							reason: 'predicate not established total (the err rule: dropping frames before the generator expands could destroy or reorder err observations)'
						}
						break
					}
					if has_pattern {
						// pattern-bind generator: match admissibility unproven
						// in v1, for EVERY pattern kind (RULED: 1150-a). An
						// element pattern's match is a per-item SKIP, so
						// hoisting σ above it changes which items the filter
						// sees; a destructuring pattern REFUSES on miss
						// (§7.5), so hoisting could destroy or reorder an err
						// observation — the err rule forbids it outright.
						report.declined << PlanarRewriteDecline{
							kind:   'sigma-placement'
							reason: 'pattern-bind generator crossing not established sound in v1'
						}
						break
					}
					src_total := if src := cj.source {
						planar_established_total(src)
					} else {
						false
					}
					if !src_total {
						report.declined << PlanarRewriteDecline{
							kind:   'sigma-placement'
							reason: 'generator source not established total (the err rule: frames dropped by the hoisted σ would skip a source evaluation that can err)'
						}
						break
					}
					crossings << pending
					pending.clear()
					target = j
					crossings << PlanarRewriteEntry{
						kind:   'sigma-placement'
						detail: 'σ hoisted above the independent generator at clause ${j + 1}'
					}
				}
				.binding {
					if cj.bind != '' && cj.bind in free {
						break
					}
					if !pred_total {
						report.declined << PlanarRewriteDecline{
							kind:   'sigma-placement'
							reason: 'predicate not established total (the err rule)'
						}
						break
					}
					bexpr_total := if be := cj.expr {
						planar_established_total(be)
					} else {
						false
					}
					if !bexpr_total {
						report.declined << PlanarRewriteDecline{
							kind:   'sigma-placement'
							reason: 'binder expression not established total (conservative decline — the err rule\'s fail-safe side)'
						}
						break
					}
					crossings << pending
					pending.clear()
					target = j
					crossings << PlanarRewriteEntry{
						kind:   'sigma-placement'
						detail: 'σ hoisted above the independent [= …] extension at clause ${j + 1}'
					}
				}
				.order_by {
					if !pred_total {
						report.declined << PlanarRewriteDecline{
							kind:   'sigma-pushdown-below-tau'
							reason: 'predicate not established total (the err rule: σ below τ changes the predicate\'s evaluation order from sorted to source order)'
						}
						break
					}
					// every key of the clause (RULED: ORDK-1) must be total
					mut key_total := true
					for ke in cj.order_keys {
						if !planar_established_total(ke.expr) {
							key_total = false
							break
						}
					}
					if !key_total {
						report.declined << PlanarRewriteDecline{
							kind:   'sigma-pushdown-below-tau'
							reason: 'order-by key not established total (conservative decline — key errs are inert under shipped semantics, but the gate survives any future loudening)'
						}
						break
					}
					crossings << pending
					pending.clear()
					target = j
					crossings << PlanarRewriteEntry{
						kind:   'sigma-pushdown-below-tau'
						detail: 'σ pushed below the [order-by] barrier at clause ${j + 1}'
					}
				}
				.filter {
					other_total := if oe := cj.expr {
						planar_established_total(oe)
					} else {
						false
					}
					if !pred_total || !other_total {
						report.declined << PlanarRewriteDecline{
							kind:   'sigma-commutation'
							reason: 'σ/σ commutation requires both predicates established total (the err rule: commuting reorders their err observations)'
						}
						break
					}
					pending << PlanarRewriteEntry{
						kind:   'sigma-commutation'
						detail: 'σ commuted with the σ at clause ${j + 1}'
					}
				}
				.takewhile, .dropwhile, .fail_fast {
					// Outside the planar fragment (§7.8 point 2) but reachable
					// from the general evaluator (#1250): both while-clauses
					// carry a PREDICATE whose evaluation order this σ would
					// change, and [fail-fast] changes which err surfaces.
					// Barrier, conservatively.
					break
				}
			}
		}
		if target < i {
			moved := clauses[i]
			clauses.delete(i)
			clauses.insert(target, moved)
			report.applied << crossings
			// the moved σ landed earlier; re-examine from the slot after it.
			i = target + 1
			continue
		}
		i++
	}
	return clauses
}

// planar_prune_extends removes [= …] extensions that are provably
// unobservable (π pruning): the binder is read by no later clause, no
// yield, and is not observable through γ's $group columns — and the
// binder expression is established total (the err rule: pruning a partial
// extension would destroy its errs).
fn planar_prune_extends(clauses_in []cx.ProgramForClause, f cx.ProgramForComp, mut report PlanarRewriteReport) []cx.ProgramForClause {
	mut clauses := clauses_in.clone()
	// ω observability (code.md §7.2a): every binder before a [window] is a
	// named child of its $W rows, so `$W/NAME` reads it — π pruning would
	// drop a column a window aggregate reads (measured: [= $v …] [window $w]
	// [yield [$sum $w/v]] answered 0). Conservative: no pruning with a window.
	if clauses.any(it.kind == .window) {
		return clauses
	}
	has_group := clauses.any(it.kind == .group_by)
	// $group observability: with a [group-by], every binder is a named
	// $group child (§7.2) — any $group read downstream makes ALL binders
	// observable.
	mut group_read := false
	if has_group {
		mut free := map[string]bool{}
		for c in clauses {
			// expr_nodes: an [order-by] clause's keys too (RULED: ORDK-1)
			for e in c.expr_nodes() {
				planar_group_reads(e, mut free)
			}
		}
		planar_group_reads(f.yield, mut free)
		if yv := f.yield_value {
			planar_group_reads(yv, mut free)
		}
		group_read = 'group' in free
	}
	mut i := 0
	for i < clauses.len {
		c := clauses[i]
		if c.kind != .binding || c.bind == '' || c.bind == '_' {
			i++
			continue
		}
		if has_group && group_read {
			i++
			continue
		}
		// rebinding the same name later makes positional reasoning fragile —
		// skip the whole name in that case.
		mut bind_sites := 0
		for cj in clauses {
			if cj.kind == .binding && cj.bind == c.bind {
				bind_sites++
			}
			if cj.kind == .generator && cj.bind == c.bind {
				bind_sites++
			}
			// a generator PATTERN capture is a bind site too (RULED: 1150-a) —
			// counting it keeps the "rebound name" skip honest for every
			// pattern kind, not just the element one.
			if cj.kind == .generator {
				if pex := cj.expr {
					if c.bind in planar_generator_pattern_binds_ordered(pex) {
						bind_sites++
					}
				}
			}
		}
		if bind_sites > 1 {
			i++
			continue
		}
		mut read := false
		for j := i + 1; j < clauses.len; j++ {
			// expr_nodes: an [order-by] clause's keys too (RULED: ORDK-1)
			for e in clauses[j].expr_nodes() {
				if planar_reads_name(e, c.bind) {
					read = true
				}
			}
			if read {
				break
			}
			if s := clauses[j].source {
				if planar_reads_name(s, c.bind) {
					read = true
					break
				}
			}
		}
		if !read && planar_reads_name(f.yield, c.bind) {
			read = true
		}
		if !read {
			if yv := f.yield_value {
				if planar_reads_name(yv, c.bind) {
					read = true
				}
			}
		}
		if read {
			i++
			continue
		}
		expr_total := if e := c.expr {
			planar_established_total(e)
		} else {
			false
		}
		if !expr_total {
			report.declined << PlanarRewriteDecline{
				kind:   'pi-prune-extend'
				reason: 'binder `\$${c.bind}` is unread but its expression is not established total (conservative decline — the err rule\'s fail-safe side; binder errs are inert per §7.2\'s guard-scoped rule, so this gate may relax with stream-16 inference)'
			}
			i++
			continue
		}
		report.applied << PlanarRewriteEntry{
			kind:   'pi-prune-extend'
			detail: 'unread total [= \$${c.bind} …] extension pruned'
		}
		clauses.delete(i)
	}
	return clauses
}

// planar_reads_name reports whether the expression reads `name` (free-read
// analysis, shadowing-aware via planar_free_bindings).
fn planar_reads_name(n cx.ProgramNode, name string) bool {
	mut free := map[string]bool{}
	planar_free_bindings(n, map[string]bool{}, mut free)
	return name in free
}

// planar_group_reads collects reads INCLUDING the γ-reserved names (which
// planar_free_bindings deliberately excludes) — the $group observability
// scan needs them.
fn planar_group_reads(n cx.ProgramNode, mut out map[string]bool) {
	match n {
		cx.ProgramBinding {
			if n.name != '' {
				out[n.name] = true
			}
		}
		cx.ProgramDirective {
			for slot in n.slots() {
				planar_group_reads(slot.value, mut out)
			}
		}
		cx.ProgramCall {
			for arg in n.args() {
				planar_group_reads(arg, mut out)
			}
		}
		cx.ProgramLiteral {
			for child in n.items() {
				planar_group_reads(child, mut out)
			}
			for slot in n.slots() {
				planar_group_reads(slot.value, mut out)
			}
			for attr in n.attrs() {
				planar_group_reads(attr.value, mut out)
			}
		}
		cx.ProgramForComp {
			for item in cx.for_comp_children(n) {
				planar_group_reads(item.node, mut out)
			}
		}
		cx.ProgramPattern {
			for attr in n.attrs {
				if v := attr.value {
					planar_group_reads(v, mut out)
				}
			}
			for child in n.body {
				planar_group_reads(child, mut out)
			}
		}
		cx.ProgramSliceAccess {
			planar_group_reads(cx.ProgramNode(n.binding), mut out)
			for ax in n.axes {
				if s := ax.start {
					planar_group_reads(s, mut out)
				}
				if s := ax.stop {
					planar_group_reads(s, mut out)
				}
				if s := ax.step {
					planar_group_reads(s, mut out)
				}
			}
		}
		cx.Program {
			planar_group_reads(n.body, mut out)
		}
		else {}
	}
}

// ── established totality (the stream-16 seam) ─────────────────────────────────

// planar_total_call_names — builtins proven total for ANY argument values
// (given total arguments): structural equality (never errs, #753),
// EBV-coercing logic, counting. STRICT ordered comparison ([>] and
// friends) and arithmetic are deliberately absent — they err on
// non-numeric operands, and without shape inference (stream 16) no
// argument shape is provable.
const planar_total_call_names = ['=', '!=', 'eq', 'not', 'and', 'or', 'count']

// planar_sigma_pinning_names — the implicit names a σ may read that NO clause
// in a comprehension's own list binds (#1250): the yield-boundary ordinals and
// the γ products. planar_free_bindings drops them, so the dependency floor
// cannot see them; a σ that reads one is pinned where it stands.
const planar_sigma_pinning_names = ['_position', '_last', 'key', 'count', 'group']

// planar_established_total reports whether the engine can PROVE the
// expression err-free on every input. Conservative: false means
// "unproven", never "impure/erring".
pub fn planar_established_total(n cx.ProgramNode) bool {
	match n {
		cx.Program {
			return planar_established_total(n.body)
		}
		cx.ProgramBinding {
			// binding-path navigation is total (absent → empty); step
			// predicates: position and equality-class attr tests are
			// total, general expr predicates are unproven.
			for step in n.path() {
				for pred in step.predicates {
					match pred.kind {
						.position {}
						.attr_test {
							if pred.attr_op !in ['', '=', '!='] {
								return false
							}
							if av := pred.attr_value {
								if !planar_established_total(av) {
									return false
								}
							}
						}
						.expr {
							return false
						}
					}
				}
			}
			return true
		}
		cx.ProgramLiteral {
			match n.kind {
				.string_lit, .int_lit, .bigint_lit, .decimal_lit, .float_lit, .bool_lit,
				.duration_lit, .period_lit, .date_lit, .datetime_lit, .time_lit, .atom_lit, .node_lit {
					return true
				}
				.sequence_lit, .array_lit, .block, .map_lit {
					for it in n.items() {
						if !planar_established_total(it) {
							return false
						}
					}
					return true
				}
				.cx_element {
					// operator-headed S-expressions parse as cx_element
					// literals (eval_operator_element): classify by head.
					// Equality and EBV logic are total; STRICT ordered
					// comparison, arithmetic, and the set operators are
					// unproven without shape inference.
					if n.name() in ['<', '<=', '>', '>=', '+', '-', '*', '/', '%', '~', 'union',
						'intersect', 'except'] {
						return false
					}
					// '=' / '!=' / 'and' / 'or' / 'not' operator forms and
					// plain element CONSTRUCTION: total given total children.
					if ne := n.name_expr() {
						if !planar_established_total(ne) {
							return false
						}
					}
					for a in n.attrs() {
						if !planar_established_total(a.value) {
							return false
						}
					}
					for it in n.items() {
						if !planar_established_total(it) {
							return false
						}
					}
					return true
				}
			}
		}
		cx.ProgramCall {
			if n.name == 'range' {
				// total exactly when the bounds are int literals (an
				// open-end range is non-planar anyway).
				for a in n.args() {
					if a is cx.ProgramLiteral && a.kind == .int_lit {
						continue
					}
					return false
				}
				return n.args().len >= 2
			}
			if n.name !in planar_total_call_names {
				return false
			}
			for a in n.args() {
				if !planar_established_total(a) {
					return false
				}
			}
			return true
		}
		cx.ProgramWildcard {
			return true
		}
		cx.ProgramSliceLiteral {
			return true
		}
		else {
			// directives, nested comprehensions, path expressions (ambient),
			// slice application, patterns: unproven in v1 — stream 16's
			// inference strengthens this seam.
			return false
		}
	}
	return false
}
