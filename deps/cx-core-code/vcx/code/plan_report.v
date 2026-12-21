@[has_globals]
module code

import cx
import strings
import sync

// g_for_declined counts the comprehensions no fused pass answered (the
// walker's loop ran them), g_for_declined_why names the last — read around
// an .fcomp node's evaluation (fcomp_eval: the native 'fcomp' site names a
// comprehension the columnar pass declined as a fall, cx-private#2047)
__global (
	g_for_declined     u64
	g_for_declined_why string
)

// plan_report.v — honest reporting for comprehensions over the columnar layout (cx-private#1957;
// cx-core-data:spec/02-working/columnar.md §5.8, spec/03-approved/core/runtime_representation.md
// §7, spec/03-approved/stdlib/cx.md cx:plan-report, spec/03-approved/misc/cli.md --plans).
//
// The layout and the fused passes never change a result, so a program cannot see from its answer
// which of them ran. Each evaluation of a comprehension whose first generator walks a binding
// holding a columnar source — a shaped record list, or a reader's rows not yet read — leaves one
// plan record when it finishes: its plan address, the path that answered (a fused pass or the
// walker), its passes, the kernel or row kernel each clause ran, the source columns the pass read,
// the source's mixed columns and the cores it ran on. The run keeps the last plan_report_max
// records (cx:plan-report reads them); `cx run --plans` writes every record to STDERR as it is
// made.

// plan_report_max — the records a run keeps; a new record past them drops the oldest (seq= shows
// the gap)
const plan_report_max = 64

const plan_report_mu = sync.new_mutex()

__global (
	g_plan_runs   []PlanRun
	g_plan_seq    u64
	g_plan_stderr bool
)

// PlanClause is one clause's entry: its kind, its binder, what ran it and the kernel's name.
struct PlanClause {
mut:
	kind   string // the clause's kind as the record spells it (plan_clause_kind)
	name   string // the binder of a generator or a [= …]
	ran    string // kernel, row-kernel or walker
	kernel string // the kernel's name when ran is kernel
}

// PlanRun is what one comprehension's evaluation reports. A fused pass that answers fills it.
struct PlanRun {
mut:
	comp    &cx.ProgramForComp = unsafe { nil }
	seq     u64
	fused   bool
	empty   bool   // the walker's source held no item: no fused pass had anything to do (cx-private#2047)
	source  string // list or rows
	sink    string // columns or items
	passes  int
	cores   int = 1
	clauses []PlanClause
	columns []string
	mixed   []string
}

// plan_report_set_stderr turns `cx run --plans` on: every record is written to STDERR as it is
// made.
pub fn plan_report_set_stderr(on bool) {
	g_plan_stderr = on
}

// plan_clause_kind is a clause kind as the record spells it: the clause's own word.
fn plan_clause_kind(k cx.ProgramForClauseKind) string {
	return match k {
		.filter { 'where' }
		.order_by { 'order-by' }
		.group_by { 'group-by' }
		.fail_fast { 'fail-fast' }
		else { k.str().replace('_', '-') }
	}
}

// plan_source_of answers `list` or `rows`, and the source, when `f`'s first generator walks a
// binding holding a shaped record list or a reader's rows not yet read; '' when the comprehension
// reports nothing.
fn plan_source_of(f cx.ProgramForComp, mut env MatchEnv) (string, cx.Node) {
	if f.clauses.len == 0 || !plan_source_is_binding(f) {
		return '', cx.Node{}
	}
	src := f.clauses[0].source or { return '', cx.Node{} }
	sb := src as cx.ProgramBinding
	v := env.bind_get(sb.name) or { return '', cx.Node{} }
	if _ := v.shaped_record_list() {
		return 'list', v
	}
	if v.is_iterator_node() {
		it := v.iterator_node()
		if it.source_kind == .iter_host_pull && !it.exhausted && it.memo.len == 0
			&& it.memo_base == 0 && it.consumed == 0 && it.source_args.len > 0 {
			name := scalar_text_of(it.source_args[0])
			if name == host_pull_csv_rows || name == host_pull_xlsx_rows
				|| name == host_pull_csv_schema_rows || name == host_pull_csv_typed_rows {
				return 'rows', v
			}
		}
	}
	return '', cx.Node{}
}

// plan_source_is_binding reports whether `f`'s first clause is a generator over a plain binding
// (`[in $r $x]`), the source a plan record names.
fn plan_source_is_binding(f cx.ProgramForComp) bool {
	if f.clauses.len == 0 {
		return false
	}
	c0 := f.clauses[0]
	if c0.kind != .generator {
		return false
	}
	src := c0.source or { return false }
	if src !is cx.ProgramBinding {
		return false
	}
	sb := src as cx.ProgramBinding
	return sb.path().len == 0 && sb.type_test() == ''
}

// plan_run_begin is the record of `f` over `srcv` before it runs: the walker's, every clause and
// the yield run by it, which a fused pass that answers overwrites.
// `f` is a heap copy the record keeps (the caller makes it).
fn plan_run_begin(f &cx.ProgramForComp, source string, srcv cx.Node) PlanRun {
	mut pr := PlanRun{
		comp:   unsafe { f }
		source: source
		passes: plan_passes(*f)
	}
	for c in f.clauses {
		pr.clauses << PlanClause{
			kind: plan_clause_kind(c.kind)
			name: if c.kind == .generator || c.kind == .binding { c.bind } else { '' }
			ran:  'walker'
		}
	}
	pr.clauses << PlanClause{
		kind: 'yield'
		ran:  'walker'
	}
	if l := srcv.shaped_record_list() {
		pr.mixed = plan_mixed_columns(l)
	}
	return pr
}

// plan_passes is the plan's passes (columnar.md §5.2): one, and one for each [group-by], each
// [order-by] and each generator after the first (a join's build side).
fn plan_passes(f cx.ProgramForComp) int {
	mut n := 1
	for i, c in f.clauses {
		if c.kind == .group_by || c.kind == .order_by || (c.kind == .generator && i > 0) {
			n++
		}
	}
	return n
}

// plan_mixed_columns is the list's mixed columns — a column whose rows disagree in kind (a dense
// union) or have no columnar form — in key order, each named once.
fn plan_mixed_columns(l &cx.ShapedRecordList) []string {
	mut out := []string{}
	for ch in l.chunks {
		if !ch.is_records() {
			continue
		}
		ks := ch.keys()
		for j in 0 .. ch.col_count() {
			k := ch.col(j).kind()
			if (k == .dense_union || k == .nodes) && j < ks.len {
				nm := ks[j].key_value.string_value()
				if nm !in out {
					out << nm
				}
			}
		}
	}
	return out
}

// set sets clause `i`'s entry (the yield is clauses.len): what ran it, and the kernel.
fn (mut pr PlanRun) set(i int, ran string, kernel string) {
	if i >= 0 && i < pr.clauses.len {
		pr.clauses[i].ran = ran
		pr.clauses[i].kernel = kernel
	}
}

// plan_record keeps the finished evaluation's record (its seq the run's next) and, under --plans,
// writes it to STDERR.
fn plan_record(mut pr PlanRun, result cx.Node) {
	pr.sink = if _ := result.shaped_record_list() { 'columns' } else { 'items' }
	plan_report_mu.lock()
	g_plan_seq++
	pr.seq = g_plan_seq
	if g_plan_runs.len >= plan_report_max {
		g_plan_runs.delete(0)
	}
	g_plan_runs << pr
	plan_report_mu.unlock()
	if g_plan_stderr {
		eprintln(plan_run_text(pr))
	}
}

// plan_record_address is a record's address (code.md §7.9, the owner's decision of 2026-10-23):
// the plan address of the comprehension's plan form with its first generator's let-bound source
// kept as a named input — membership (§7.8) is tested with that one name admitted as the source
// and every other point as written, and the source encodes as the plan parameter it is (a free
// name, verbatim). '' for a non-member: the record then reads planar=false. Planarity itself and
// cx:plan-address are unchanged.
fn plan_record_address(f &cx.ProgramForComp) string {
	mut inherited := map[string]bool{}
	if plan_source_is_binding(*f) {
		src := f.clauses[0].source or { return '' }
		sb := src as cx.ProgramBinding
		inherited[sb.name] = true
	}
	if _ := planar_membership_comp(*f, inherited) {
		return ''
	}
	return plan_address_of_encoding(plan_encode(cx.ProgramNode(*f)))
}

// plan_quote is a string as a CX literal.
fn plan_quote(s string) string {
	t := cx.codec_emit_node('cx', cx.mk_string(s), false) or { return "''" }
	return t.trim_space()
}

// plan_report_reset empties the run's records: each top-level evaluation is a run of its own.
pub fn plan_report_reset() {
	plan_report_mu.lock()
	g_plan_runs.clear()
	g_plan_seq = 0
	plan_report_mu.unlock()
}

// plan_run_text is the record in CX text, one line: what --plans writes and cx:plan-report reads.
fn plan_run_text(pr PlanRun) string {
	mut b := strings.new_builder(256)
	b.write_string('[plan seq=${pr.seq} ')
	addr := if isnil(pr.comp) { '' } else { plan_record_address(pr.comp) }
	if addr != '' {
		b.write_string('address=${plan_quote(addr)} ')
	} else {
		b.write_string('planar=false ')
	}
	path := if pr.fused { 'fused' } else { 'walker' }
	b.write_string('path=:${path} source=:${pr.source} sink=:${pr.sink} passes=${pr.passes} cores=${pr.cores}')
	for i, c in pr.clauses {
		b.write_string(' [clause at=${i + 1} kind=:${c.kind}')
		if c.name != '' {
			b.write_string(' name=${plan_quote(c.name)}')
		}
		b.write_string(' ran=:${c.ran}')
		if c.kernel != '' {
			b.write_string(' kernel=:${c.kernel}')
		}
		b.write_string(']')
	}
	b.write_string(' [columns')
	for c in pr.columns {
		b.write_string(' ${plan_quote(c)}')
	}
	b.write_string('] [mixed')
	for c in pr.mixed {
		b.write_string(' ${plan_quote(c)}')
	}
	b.write_string(']]')
	return b.str()
}

// cx_mod_plan_report is `[$cx:plan-report]`: the run's kept records, oldest first.
fn cx_mod_plan_report(args []cx.Node) cx.Node {
	if args.len != 0 {
		return mk_err('cx-err:CXER0100', 'cx:plan-report takes no argument')
	}
	plan_report_mu.lock()
	runs := g_plan_runs.clone()
	plan_report_mu.unlock()
	mut items := []cx.Node{cap: runs.len}
	for pr in runs {
		n := cx.codec_parse_node('cx', plan_run_text(pr)) or {
			return mk_err('cx-err:CXER0001', 'cx:plan-report: a record did not read back: ${err.msg()}')
		}
		items << n
	}
	return cx.mk_element(cx.Element{
		name:  seq_marker_name
		items: items
	})
}
