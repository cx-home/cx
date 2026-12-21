module code

import cx
import os

// fused_for_notd_cx_no_pack_io.v — the fused pass over a CSV file (cx-core-code#161 and
// cx-core-data#77; cx-core-data:spec/02-working/columnar.md §4.4, §4.6, §5.2, §5.3).
//
// A grouped comprehension whose first generator walks csv:rows of a file not yet read,
//
//   [?for [in $r $rows] [= $q [cast $r.qty :int]] [= $a [* $q [cast $r.price :decimal]]]
//         [group-by ($r.region, $r.method)] REST…]
//
// runs as one pass over the file's chunks, a column at a time: the file is split into byte ranges
// at line ends and each range is read by its own thread, a piece at a time, into chunks of the
// columns the comprehension reads (cx.csv_plain_range). The pieces and their chunks stay within
// the span's budget (fused_reader_budget_for) in all, whatever the core count (columnar.md §4.6). Each chunk's binding
// columns are computed by kernels over its columns — a field's text, its [cast … :int] or
// [cast … :decimal] (once per dictionary entry), and the product of a decimal and an int or
// decimal on the fixed point, as exact_dec_fold computes it — its rows are assigned their groups
// (a field or a tuple of fields), and each group keeps its count, its first row and the int and
// decimal sums the rest reads. The ranges' groups combine in range order, which is
// first-appearance order (L94). Each group's representative frame is then the walker's: its first
// row read again as csv:rows reads it, bound by the generator and run through the bindings by the
// evaluator, with $count, $key and $group bound as for_group_by_streamed binds them, and REST runs
// over those frames as it does after any [group-by].
//
// Anything outside that shape — another clause before the barrier, another binding expression,
// a $group read other than [$sum $group/NAME] of an int or decimal binding, a line csv:rows does
// not read off its bytes, a cast that refuses, a sum or a product past the int range or the
// decimal's fixed point, an effect trace being recorded, fewer than 64 rows — answers none
// before anything is committed: the file is read with pread and the handle is not moved, so the
// walker then runs the comprehension from its first row.

fn C.lseek(fd int, offset i64, whence int) i64

fn C.pread(fd int, buf voidptr, nbytes usize, offset i64) isize

// fused_reader_budget — the bytes a pass's pieces and their chunks hold in all, whatever the core
// count, for a file of up to fused_reader_share times it (columnar.md §4.6): a core's piece and the
// chunks read from it are about twice the piece
const fused_reader_budget = i64(512 * 1024)

// fused_reader_share — past fused_reader_budget * fused_reader_share bytes the budget is that share
// of the bytes the pass reads: a core per 32 MiB of a large file (columnar.md §4.6, cx-core-data#77)
const fused_reader_share = i64(256)

// fused_piece_min, fused_piece_max — the bytes a range's thread reads at a time, outside the
// collected heap; at the minimum the pass runs on fewer cores, never on more memory
const fused_piece_min = 64 * 1024

const fused_piece_max = 2 * 1024 * 1024

// fused_dict_carry — the dictionary entries a range's builder carries from piece to piece: a
// column of few values (an id, a region) is cast and grouped once per entry for the whole range;
// one of many values reads plain strings (RecordListBuilder.drain)
// (columnar.md §4.6)
const fused_dict_carry = 1024

// fused_reader_budget_for is the budget of a pass over `span` bytes: fused_reader_budget, or
// 1/fused_reader_share of the span when that is more (columnar.md §4.6).
fn fused_reader_budget_for(span i64) i64 {
	b := span / fused_reader_share
	return if b > fused_reader_budget { b } else { fused_reader_budget }
}

// fused_reader_cores is the cores a pass with `budget` reads on when `t` are free: as many as the
// budget holds at the smallest piece.
fn fused_reader_cores(t int, budget i64) int {
	m := int(budget / (2 * fused_piece_min))
	if t < 1 {
		return 1
	}
	return if t < m { t } else { m }
}

// fused_reader_piece is the piece each of fused_reader_cores(t, budget) cores reads.
fn fused_reader_piece(t int, budget i64) int {
	p := budget / (2 * i64(fused_reader_cores(t, budget)))
	if p > fused_piece_max {
		return fused_piece_max
	}
	if p < fused_piece_min {
		return fused_piece_min
	}
	return int(p)
}

// fused_one_core_bytes — a file under this many bytes reads on one core (columnar.md §4.6): each
// extra reader thread keeps about a megabyte resident at the peak for the whole pass (its span
// caches, one per size class a CSV pass touches, mostly garbage by then), which was the whole of
// the csv-aggregate row's excess over Python's peak (cx-private#1978), while one core reads a file
// of this size in a fraction of the reference's time. A count set explicitly (CX_FUSED_WORKERS, a
// test's override) is kept whatever the size: the core-count corpus runs its small files on 1 to 28.
const fused_one_core_bytes = i64(128) * 1024 * 1024

// fused_file_cores is the cores a pass over `span` bytes of a file reads on: one under
// fused_one_core_bytes unless the count is set explicitly, else as many of the cores fused_workers
// gives as the span's budget holds.
fn fused_file_cores(span i64) int {
	if span < fused_one_core_bytes && g_fused_workers == 0 && fused_workers_env == 0 {
		return 1
	}
	return fused_reader_cores(fused_workers(max_int), fused_reader_budget_for(span))
}

enum FusedK {
	text // the field's text
	int_ // its [cast … :int]
	dec  // its [cast … :decimal]
	mul  // the product of terms a and b, a decimal: one of them is
}

// FusedTerm is one value the pass computes per row.
struct FusedTerm {
	k     FusedK
	field int // text, int_, dec: the field (a header index while planning, then a kept column's)
	a     int // mul: its operand terms
	b     int
}

// is_dec reports whether the term's values are decimals (on the fixed point).
fn (t FusedTerm) is_dec() bool {
	return t.k == .dec || t.k == .mul
}

struct FusedPlan {
mut:
	fd        int
	start     i64 // the file offset of the first unread line
	size      i64 // the file's size
	hshape    &cx.MapShape = unsafe { nil } // the header's shape (every field)
	kshape    &cx.MapShape = unsafe { nil } // the kept fields' shape
	nf        int
	opts      cx.CsvPlainOpts
	terms     []FusedTerm // in dependency order: a product's operands before it
	cols      []int       // per binding clause before the barrier, in clause order: its term
	key       []int       // the key's fields (kept columns): one, or a tuple's
	tuple     bool        // the key is a tuple of the fields
	sum_cols  []int       // the terms whose [$sum $group/NAME] the rest reads
	sum_bind  []int       // binder index of each, for the $group columns
	barrier   int
	tw        int // the take-while clause bounding the range (fused_tell_bound), or -1
	file_size i64 // the file's size (size is the range's end when tw >= 0)
	binders   []string
	reads_grp bool
	dialect   CsvDialect
	piece     int // the bytes a range's thread reads at a time (fused_reader_piece)
}

// FusedPart is what one range's thread answers: its groups in first-appearance order.
struct FusedPart {
mut:
	tindex map[string]int
	keys   []string
	counts []int
	sums   []i64       // group g's int sum s at g * nsum + s
	dsums  []cx.DecFix // group g's decimal sum s at g * nsum + s
	first  []i64       // the file offset of group g's first row
	frow   []int       // its record number within the range
	rows   int
	bail   bool
}

// FusedVecs holds a range's term columns for the chunk it is on, reused from chunk to chunk.
struct FusedVecs {
mut:
	ints  [][]i64
	decs  [][]cx.DecFix
	gmap  []int // a key of dictionary columns: a chunk's index code -> its group, or -1
	kbuf  []u8  // a tuple key's bytes for one row
	// a term's casts of its column's dictionary entries, kept while the range's builder carries
	// that dictionary from piece to piece (entries are only appended): dsrc holds the dictionary,
	// so no other dictionary can take its address while the casts are kept
	dsrc []&cx.Column
	dint [][]i64
	ddec [][]cx.DecFix
}

// fused_field_of answers the header field `$r.F` reads, or -1.
fn fused_field_of(n cx.ProgramNode, bind string, hn cx.Node) int {
	if n !is cx.ProgramBinding {
		return -1
	}
	b := n as cx.ProgramBinding
	if b.name != bind || b.path().len != 1 || b.type_test() != '' || b.is_rest() {
		return -1
	}
	st := b.path()[0]
	if st.kind != .member || st.predicates.len > 0 || st.computed_name != '' {
		return -1
	}
	for i in 0 .. hn.map_len() {
		e := hn.map_entry_at(i)
		if e.key_type == .string_type && e.key_value.string_value() == st.name {
			return i
		}
	}
	return -1
}

// fused_cast_arg answers the argument and the kind of `[cast X :int]` / `[cast X :decimal]`.
fn fused_cast_arg(n cx.ProgramNode) ?(cx.ProgramNode, FusedK) {
	if n !is cx.ProgramLiteral {
		return none
	}
	l := n as cx.ProgramLiteral
	if l.kind != .cx_element || l.name() != 'cast' || l.slots().len != 0 || l.attrs().len != 0
		|| l.items().len != 2 {
		return none
	}
	tag := l.items()[1]
	if tag !is cx.ProgramLiteral {
		return none
	}
	t := tag as cx.ProgramLiteral
	if t.kind != .atom_lit {
		return none
	}
	if t.str_val() == 'int' {
		return l.items()[0], FusedK.int_
	}
	if t.str_val() == 'decimal' {
		return l.items()[0], FusedK.dec
	}
	return none
}

// fused_mul_args answers the two operands of `[* X Y]`.
fn fused_mul_args(n cx.ProgramNode) ?(cx.ProgramNode, cx.ProgramNode) {
	if n !is cx.ProgramLiteral {
		return none
	}
	l := n as cx.ProgramLiteral
	if l.kind != .cx_element || l.name() != '*' || l.slots().len != 0 || l.attrs().len != 0
		|| l.data_type() != '' || l.items().len != 2 {
		return none
	}
	return l.items()[0], l.items()[1]
}

// fused_term_of adds the term `e` computes to `terms` and answers its index: a field's text, its
// int or decimal cast, an earlier binding (`names`, whose terms are `cols`), or the product of two
// of those that is a decimal. none for any other expression.
fn fused_term_of(e cx.ProgramNode, bind string, hn cx.Node, names []string, cols []int, mut terms []FusedTerm) ?int {
	if arg, k := fused_cast_arg(e) {
		f := fused_field_of(arg, bind, hn)
		if f < 0 {
			return none
		}
		terms << FusedTerm{
			k:     k
			field: f
		}
		return terms.len - 1
	}
	if x, y := fused_mul_args(e) {
		a := fused_term_of(x, bind, hn, names, cols, mut terms)?
		b := fused_term_of(y, bind, hn, names, cols, mut terms)?
		ta := terms[a]
		tb := terms[b]
		if ta.k == .text || tb.k == .text || !(ta.is_dec() || tb.is_dec()) {
			return none
		}
		terms << FusedTerm{
			k: .mul
			a: a
			b: b
		}
		return terms.len - 1
	}
	if e is cx.ProgramBinding {
		b := e as cx.ProgramBinding
		if b.path().len == 0 && b.type_test() == '' && !b.is_rest() {
			j := names.index(b.name)
			if j >= 0 {
				return cols[j]
			}
			return none
		}
	}
	f := fused_field_of(e, bind, hn)
	if f < 0 {
		return none
	}
	terms << FusedTerm{
		k:     .text
		field: f
	}
	return terms.len - 1
}

// fused_tell_bound answers END of a take-while clause `[take-while [<= [$io:tell H] END]]` whose H
// is the handle `hnode` the generator's csv:rows reads and whose END is a literal or a `$name` read
// holding an int: the per-core ledger's range read (csv-aggregate on [par k], cx-private#2040).
// none for any other clause.
fn fused_tell_bound(c cx.ProgramForClause, hnode cx.Node, mut env MatchEnv) ?i64 {
	e := c.expr or { return none }
	if e !is cx.ProgramLiteral {
		return none
	}
	l := e as cx.ProgramLiteral
	if l.kind != .cx_element || l.name() != '<=' || l.slots().len != 0 || l.attrs().len != 0
		|| l.data_type() != '' || l.items().len != 2 {
		return none
	}
	x := l.items()[0]
	if x !is cx.ProgramCall {
		return none
	}
	call := x as cx.ProgramCall
	if call.args().len != 1 || call.fallible() || call.must_succeed() {
		return none
	}
	cl := lookup_closure(call.name, env) or { return none }
	if cl.fwd_native() != 'io-tell' {
		return none
	}
	a := call.args()[0]
	if a !is cx.ProgramBinding {
		return none
	}
	ab := a as cx.ProgramBinding
	if ab.path().len > 0 || ab.type_test() != '' || ab.is_rest() {
		return none
	}
	hv := env.bind_get(ab.name) or { return none }
	h1, _, ok1 := io_get_open(hv)
	h0, _, ok0 := io_get_open(hnode)
	if !ok0 || !ok1 || h0.file.fd != h1.file.fd {
		return none
	}
	y := l.items()[1]
	if !prog_plain_read(y) {
		return none
	}
	v := eval_node(y, mut env) or { return none }
	if !v.is_scalar_node() {
		return none
	}
	sv := v.scalar_value()
	if !sv.is_int() {
		return none
	}
	return sv.int_value()
}

// fused_at_line_start reports whether file offset `at` starts a line: the file's start, or the
// byte before it a line feed (the file's end answers by its last byte).
fn fused_at_line_start(fd int, at i64) bool {
	if at <= 0 {
		return true
	}
	mut one := []u8{len: 1}
	n := C.pread(fd, unsafe { &one[0] }, 1, at - 1)
	return n == 1 && one[0] == `\n`
}

// fused_line_end answers the offset just past the line starting at `at` (its line feed), or `size`.
fn fused_line_end(fd int, at i64, size i64) i64 {
	mut buf := []u8{len: 4096}
	mut off := at
	for off < size {
		n := C.pread(fd, unsafe { &buf[0] }, usize(buf.len), off)
		if n <= 0 {
			return size
		}
		for i in 0 .. int(n) {
			if buf[i] == `\n` {
				return off + i64(i) + 1
			}
		}
		off += i64(n)
	}
	return size
}

// fused_plan answers the plan of `f` when the fused pass runs it.
fn fused_plan(f cx.ProgramForComp, mut env MatchEnv) ?FusedPlan {
	if f.path.len > 0 || f.outer_form == .map || f.yield_form == .map || f.clauses.len < 2 {
		return none
	}
	if fused_off || g_fused_force_off || !g_effects_trace_off || !cap_allowed('read')
		|| !isnil(env.eval_budget) || (!isnil(env.state) && env.state.strict) {
		return none
	}
	c0 := f.clauses[0]
	if c0.kind != .generator || c0.bind == '' || c0.bind == '_' {
		return none
	}
	if _ := c0.pattern {
		return none
	}
	if _ := c0.expr {
		return none
	}
	src := c0.source or { return none }
	if src !is cx.ProgramBinding {
		return none
	}
	sb := src as cx.ProgramBinding
	if sb.path().len > 0 || sb.type_test() != '' {
		return none
	}
	v := env.bind_get(sb.name) or { return none }
	if !v.is_iterator_node() {
		return none
	}
	it := v.iterator_node()
	if it.source_kind != .iter_host_pull || it.exhausted || it.memo.len > 0 || it.memo_base > 0
		|| it.consumed > 0 || it.source_args.len != 4 {
		return none
	}
	if scalar_text_of(it.source_args[0]) != host_pull_csv_rows {
		return none
	}
	hn := it.source_args[3]
	if !hn.map_is_shaped() {
		return none
	}
	d, derr := csv_resolve_dialect(it.source_args[2])
	if _ := derr {
		return none
	}
	if !d.header || d.delimiter.len != 1 || d.quote_char.len != 1 {
		return none
	}
	h, _, ok := io_get_open(it.source_args[1])
	if !ok || !io_read_ahead_ok(h) || h.path == '' {
		return none
	}
	// the barrier: one [group-by], every clause before it a plain binding, but for a take-while
	// on the handle's offset right after the generator (fused_tell_bound)
	mut barrier := -1
	mut tw := -1
	mut tw_end := i64(-1)
	for j in 1 .. f.clauses.len {
		c := f.clauses[j]
		if c.kind == .group_by {
			barrier = j
			break
		}
		if j == 1 && c.kind == .takewhile {
			tw_end = fused_tell_bound(c, it.source_args[1], mut env) or { return none }
			tw = j
			continue
		}
		if c.kind != .binding || c.bind == '' || c.bind == '_' || c.bind == c0.bind {
			return none
		}
		if _ := c.pattern {
			return none
		}
	}
	if barrier < 0 {
		return none
	}
	nf := hn.map_len()
	mut terms := []FusedTerm{}
	mut cols := []int{}
	mut names := []string{}
	for j in 1 .. barrier {
		if j == tw {
			continue
		}
		c := f.clauses[j]
		e := c.expr or { return none }
		if c.bind in names {
			return none
		}
		t := fused_term_of(e, c0.bind, hn, names, cols, mut terms) or { return none }
		names << c.bind
		cols << t
	}
	// the key: a field, or a tuple of fields
	kexpr := f.clauses[barrier].expr or { return none }
	mut kfields := []int{}
	mut tuple := false
	if kexpr is cx.ProgramLiteral && kexpr.kind == .sequence_lit {
		if kexpr.items().len == 0 || !group_key_is_inert(kexpr) {
			return none
		}
		for ki in kexpr.items() {
			kf := fused_field_of(ki, c0.bind, hn)
			if kf < 0 {
				return none
			}
			kfields << kf
		}
		tuple = true
	} else {
		kf := fused_field_of(kexpr, c0.bind, hn)
		if kf < 0 {
			return none
		}
		kfields << kf
	}
	// the kept columns, in header order
	mut keep := []bool{len: nf}
	for t in terms {
		if t.k != .mul {
			keep[t.field] = true
		}
	}
	for kf in kfields {
		keep[kf] = true
	}
	mut kidx := []int{len: nf, init: -1}
	mut knames := []string{}
	for i in 0 .. nf {
		if keep[i] {
			kidx[i] = knames.len
			e := hn.map_entry_at(i)
			knames << e.key_value.string_value()
		}
	}
	kshape := cx.mk_map_shape_strings(knames) or { return none }
	for i, t in terms {
		if t.k != .mul {
			terms[i] = FusedTerm{
				...t
				field: kidx[t.field]
			}
		}
	}
	mut key := []int{cap: kfields.len}
	for kf in kfields {
		key << kidx[kf]
	}
	spec := YieldSpec{
		expr:       f.yield
		value_expr: f.yield_value
		form:       f.yield_form
	}
	binders := for_group_binder_names(f.clauses, barrier)
	reads := for_rest_reads_name(f.clauses, barrier + 1, spec, env.state, 'group')
	mut sum_cols := []int{}
	mut sum_bind := []int{}
	if reads {
		col_idx, col_sum, col_avg, columnar := for_rest_group_columns(f.clauses, barrier + 1, spec,
			env.state, binders)
		if !columnar || fused_name_rebound('sum', &env) {
			return none
		}
		for ci, bi in col_idx {
			if !col_sum[ci] || col_avg[ci] {
				return none
			}
			// binders[bi] is a binding clause's name (the generator's binder is not summed)
			j := names.index(binders[bi])
			if j < 0 || terms[cols[j]].k == .text {
				return none
			}
			sum_cols << cols[j]
			sum_bind << bi
		}
	}
	fsize := i64(os.file_size(h.path))
	mut pos := i64(C.lseek(h.file.fd, 0, C.SEEK_CUR))
	if pos < 0 {
		return none
	}
	if tw >= 0 {
		// the caller's offset is io:tell's (the stream's, not the fd's): after [$io:seek] the
		// stream may have read ahead a block the fd offset counts (darwin's fseek fills one)
		ft := h.file.tell() or { return none }
		pos = i64(ft)
	}
	mut size := fsize
	if tw >= 0 {
		// the range ends at END when END is a line start (or the file's end): every row ending at
		// or before it is in, the walker's first row past it is the take-while's stop
		start := pos - i64(io_peek_avail(h))
		if tw_end < start || tw_end > fsize
			|| (tw_end < fsize && !fused_at_line_start(h.file.fd, tw_end)) {
			return none
		}
		size = tw_end
	}
	return FusedPlan{
		fd:        h.file.fd
		start:     pos - i64(io_peek_avail(h))
		size:      size
		file_size: fsize
		tw:        tw
		hshape:    hn.map_shape_or_nil()
		kshape:    kshape
		nf:        nf
		opts:      cx.CsvPlainOpts{
			delim:      d.delimiter[0]
			quote:      d.quote_char[0]
			trim:       d.trim_whitespace
			skip_empty: d.skip_empty_lines
			keep:       keep
			offsets:    true
		}
		terms:     terms
		cols:      cols
		key:       key
		tuple:     tuple
		sum_cols:  sum_cols
		sum_bind:  sum_bind
		barrier:   barrier
		binders:   binders
		reads_grp: reads
		dialect:   d
		piece:     fused_piece_max
	}
}

// fused_plan_report fills the plan record (plan_report.v) of the pass over a file's rows: the
// generator scans the file's chunks on `t` cores, each binding is its kernel, the group-by hashes,
// and the clauses after it and the yield run per group (row kernels).
fn fused_plan_report(mut pr PlanRun, p &FusedPlan, t int) {
	pr.fused = true
	pr.cores = t
	pr.set(0, 'kernel', 'scan')
	for j, ti in p.cols {
		k := match p.terms[ti].k {
			.text { 'field' }
			.int_ { 'cast-int' }
			.dec { 'cast-decimal' }
			.mul { 'mul' }
		}
		pr.set(j + 1, 'kernel', k)
	}
	pr.set(p.barrier, 'kernel', 'hash-group')
	for j in p.barrier + 1 .. pr.clauses.len {
		pr.set(j, 'row-kernel', '')
	}
	pr.columns = p.kshape.keys.map(it.key_value.string_value())
}

fn fused_bad_row(row int, got int, want int) cx.Node {
	return cx.mk_null()
}

// fused_part reads the lines of the file's bytes [lo, hi) (lo at a line start) into `part`.
fn fused_part(p &FusedPlan, lo i64, hi i64) FusedPart {
	mut part := FusedPart{}
	mut vecs := FusedVecs{
		ints: [][]i64{len: p.terms.len}
		decs: [][]cx.DecFix{len: p.terms.len}
		dsrc: []&cx.Column{len: p.terms.len, init: unsafe { nil }}
		dint: [][]i64{len: p.terms.len}
		ddec: [][]cx.DecFix{len: p.terms.len}
	}
	// one builder for the range: each piece is read into it, run through the kernels as its
	// chunks, and drained, so its buffers and dictionaries serve the next piece (columnar.md §4.6)
	mut b := cx.new_record_list_builder()
	mut offs := []int{}
	mut buf := unsafe { &u8(C.malloc(p.piece)) }
	defer {
		unsafe { C.free(buf) }
	}
	mut pos := lo
	mut carry := 0
	for pos < hi || carry > 0 {
		mut want := i64(p.piece - carry)
		if want > hi - pos {
			want = hi - pos
		}
		mut n := i64(0)
		if want > 0 {
			n = i64(C.pread(p.fd, unsafe { buf + carry }, usize(want), pos))
			if n <= 0 {
				part.bail = true
				return part
			}
		}
		base := pos - carry // the file offset of buf[0]
		pos += n
		total := carry + int(n)
		mut end := total
		if pos < hi {
			end = 0
			for j := total - 1; j >= 0; j-- {
				if unsafe { buf[j] } == `\n` {
					end = j + 1
					break
				}
			}
			if end == 0 {
				part.bail = true // a line longer than a piece
				return part
			}
		}
		b.drain(fused_dict_carry)
		offs.clear()
		r := cx.csv_plain_range_into(mut b, mut offs, buf, 0, end, p.kshape, p.nf, p.opts, -1,
			fused_bad_row)
		if r.fallback || r.redo {
			part.bail = true
			return part
		}
		chunks := b.pieces() or {
			part.bail = true
			return part
		}
		mut at := 0 // record index within this piece
		for ch in chunks {
			if !fused_chunk(p, ch, base, offs, at, mut part, mut vecs) {
				part.bail = true
				return part
			}
			at += ch.rows
		}
		part.rows += r.records
		// the bytes after the last whole line move to the front
		carry = total - end
		if carry > 0 {
			unsafe { vmemmove(buf, buf + end, carry) }
		}
	}
	return part
}

// fused_dec_of is [cast TEXT :decimal] of a cell on the fixed point, as cast_to_decimal answers
// it, or none when the cast refuses or its value is past the fixed point (the walker answers then).
fn fused_dec_of(s string) ?cx.DecFix {
	norm := cx.normalize_decimal_token(s) or { return none }
	return cx.cx_exact_fix_of_image(norm)
}

// fused_int_fix is an int's fixed point, as cx_exact_dec_fix answers it for an int operand.
fn fused_int_fix(v i64) ?cx.DecFix {
	if v == min_i64 {
		return none
	}
	return cx.DecFix{
		neg:   v < 0
		scale: 0
		mant:  if v < 0 { u64(-v) } else { u64(v) }
	}
}

// fused_terms computes every int, decimal and product term over the chunk's rows into `vecs`.
// False when a cast refuses or a value leaves the fixed point, as the walker's would not answer
// on it.
fn fused_terms(p &FusedPlan, ch &cx.Chunk, rows int, mut vecs FusedVecs) bool {
	for ti, t in p.terms {
		match t.k {
			.text {}
			.int_ {
				c := ch.col(t.field)
				if !c.all_valid() || !fused_vec_ints(c, rows, mut vecs, ti) {
					return false
				}
			}
			.dec {
				c := ch.col(t.field)
				if !c.all_valid() || !fused_vec_decs(c, rows, mut vecs, ti) {
					return false
				}
			}
			.mul {
				vecs.decs[ti].clear()
				ta := p.terms[t.a]
				tb := p.terms[t.b]
				for i in 0 .. rows {
					x := if ta.is_dec() {
						vecs.decs[t.a][i]
					} else {
						fused_int_fix(vecs.ints[t.a][i]) or { return false }
					}
					y := if tb.is_dec() {
						vecs.decs[t.b][i]
					} else {
						fused_int_fix(vecs.ints[t.b][i]) or { return false }
					}
					vecs.decs[ti] << cx.cx_exact_fix_mul(x, y) or { return false }
				}
			}
		}
	}
	return true
}

// fused_vec_ints sets term `ti`'s column to a text column's [cast … :int], row by row (each
// dictionary entry cast once while the dictionary is carried); false when a cast refuses.
fn fused_vec_ints(c &cx.Column, rows int, mut vecs FusedVecs, ti int) bool {
	vecs.ints[ti].clear()
	if c.kind() == .dict {
		d := c.dictionary() or { return false }
		if voidptr(vecs.dsrc[ti]) != voidptr(d) {
			vecs.dsrc[ti] = d
			vecs.dint[ti].clear()
		}
		for e in vecs.dint[ti].len .. d.len() {
			vecs.dint[ti] << fused_int_of(d.text_at(e)) or { return false }
		}
		for i in 0 .. rows {
			vecs.ints[ti] << vecs.dint[ti][c.dict_index(i)]
		}
	} else if c.kind() == .utf8 {
		for i in 0 .. rows {
			vecs.ints[ti] << fused_int_of(c.text_at(i)) or { return false }
		}
	} else {
		return false
	}
	return true
}

// fused_vec_decs sets term `ti`'s column to a text column's [cast … :decimal] on the fixed point,
// row by row (each dictionary entry cast once while the dictionary is carried); false when a cast
// refuses or a value is past the fixed point.
fn fused_vec_decs(c &cx.Column, rows int, mut vecs FusedVecs, ti int) bool {
	vecs.decs[ti].clear()
	if c.kind() == .dict {
		d := c.dictionary() or { return false }
		if voidptr(vecs.dsrc[ti]) != voidptr(d) {
			vecs.dsrc[ti] = d
			vecs.ddec[ti].clear()
		}
		for e in vecs.ddec[ti].len .. d.len() {
			vecs.ddec[ti] << fused_dec_of(d.text_at(e)) or { return false }
		}
		for i in 0 .. rows {
			vecs.decs[ti] << vecs.ddec[ti][c.dict_index(i)]
		}
	} else if c.kind() == .utf8 {
		for i in 0 .. rows {
			vecs.decs[ti] << fused_dec_of(c.text_at(i)) or { return false }
		}
	} else {
		return false
	}
	return true
}

// fused_chunk runs one chunk's rows through the kernels and into the range's groups. False when a
// kernel cannot answer as the walker would (a cast that refuses, a sum or a product past the int
// range or the fixed point).
fn fused_chunk(p &FusedPlan, ch &cx.Chunk, base i64, offs []int, at int, mut part FusedPart, mut vecs FusedVecs) bool {
	rows := ch.rows
	nsum := p.sum_cols.len
	if !fused_terms(p, ch, rows, mut vecs) {
		return false
	}
	// the key's columns: text, each a dictionary or utf8, every row present and not null
	mut kcs := []&cx.Column{cap: p.key.len}
	mut all_dict := true
	for kf in p.key {
		kc := ch.col(kf)
		if !kc.all_valid() {
			return false
		}
		if kc.kind() != .dict {
			if kc.kind() != .utf8 {
				return false
			}
			all_dict = false
		}
		kcs << kc
	}
	// a row's group through its dictionary indices when every key column has one and their
	// combinations are no more than the chunk's rows: each combination's group is found once per
	// chunk, and the table is no larger than the chunk
	mut radix := []int{len: kcs.len}
	mut combos := 1
	if all_dict {
		for i, kc in kcs {
			d := kc.dictionary() or { return false }
			radix[i] = d.len()
			if combos > rows / (d.len() + 1) {
				all_dict = false
				break
			}
			combos *= d.len()
		}
	}
	if all_dict {
		vecs.gmap.clear()
		for _ in 0 .. combos {
			vecs.gmap << -1
		}
	}
	for i in 0 .. rows {
		mut g := -1
		mut kcode := 0
		if all_dict {
			for j, kc in kcs {
				kcode = kcode * radix[j] + kc.dict_index(i)
			}
			g = vecs.gmap[kcode]
		}
		if g < 0 {
			if p.tuple {
				vecs.kbuf.clear()
				for kc in kcs {
					s := if kc.kind() == .dict {
						d := kc.dictionary() or { return false }
						d.text_at(kc.dict_index(i))
					} else {
						kc.text_at(i)
					}
					fused_key_part(mut vecs.kbuf, s)
				}
				g = fused_group(mut part, unsafe { tos(vecs.kbuf.data, vecs.kbuf.len) },
					base + offs[at + i], part.rows + at + i, nsum)
			} else {
				kc := kcs[0]
				s := if kc.kind() == .dict {
					d := kc.dictionary() or { return false }
					d.text_at(kc.dict_index(i))
				} else {
					kc.text_at(i)
				}
				g = fused_group(mut part, s, base + offs[at + i], part.rows + at + i, nsum)
			}
			if all_dict {
				vecs.gmap[kcode] = g
			}
		}
		part.counts[g]++
		for s, ti in p.sum_cols {
			at_s := g * nsum + s
			if p.terms[ti].is_dec() {
				part.dsums[at_s] = cx.cx_exact_fix_add(part.dsums[at_s], vecs.decs[ti][i]) or {
					return false
				}
			} else {
				a := part.sums[at_s]
				b := vecs.ints[ti][i]
				r := a + b
				if (a >= 0) == (b >= 0) && (r >= 0) != (a >= 0) {
					return false
				}
				part.sums[at_s] = r
			}
		}
	}
	return true
}

// fused_key_part appends one field of a tuple key: its length, then its bytes, so two tuples'
// bytes are equal only when every field is.
fn fused_key_part(mut kb []u8, s string) {
	n := u32(s.len)
	kb << u8(n)
	kb << u8(n >> 8)
	kb << u8(n >> 16)
	kb << u8(n >> 24)
	unsafe { kb.push_many(s.str, s.len) }
}

// fused_group answers the range's group of key `k`, opening it at this row when it is new.
fn fused_group(mut part FusedPart, k string, off i64, row int, nsum int) int {
	// read in place: a new key's missed read built an error value (cx-core-code#225)
	g_at := unsafe { &int(part.tindex.value_ptr(k)) }
	if !isnil(g_at) {
		g := *g_at
		return g
	}
	g := part.keys.len
	ks := k.clone()
	part.tindex[ks] = g
	part.keys << ks
	part.counts << 0
	part.first << off
	part.frow << row
	for _ in 0 .. nsum {
		part.sums << 0
		part.dsums << cx.DecFix{}
	}
	return g
}

// fused_line_record reads the record at file offset `off` as csv:rows reads it.
fn fused_line_record(p &FusedPlan, off i64) ?cx.Node {
	mut line := []u8{}
	mut buf := []u8{len: 4096}
	mut at := off
	for {
		n := i64(C.pread(p.fd, unsafe { &buf[0] }, usize(buf.len), at))
		if n <= 0 {
			break
		}
		mut stop := -1
		for j in 0 .. int(n) {
			if buf[j] == `\n` {
				stop = j
				break
			}
		}
		if stop >= 0 {
			line << buf[..stop]
			break
		}
		line << buf[..int(n)]
		at += n
	}
	mut ln := line.len
	if ln > 0 && line[ln - 1] == `\r` {
		ln--
	}
	cells := csv_rows_split_plain(line, ln, p.dialect, p.dialect.quote_char[0]) or { return none }
	if cells.len != p.nf {
		return none
	}
	return cx.mk_shaped_map(p.hshape, cells)
}

// eval_for_comp_fused answers the comprehension's items computed by the fused pass, or none (the
// walker runs it).
// fused_line_cuts splits the file's lines from p.start into `t` byte ranges of about equal size,
// each starting at a line start: t + 1 offsets, the first p.start and the last p.size (a range may
// be empty). none when a read fails.
fn fused_line_cuts(p &FusedPlan, t int) ?[]i64 {
	span := p.size - p.start
	mut cut := []i64{cap: t + 1}
	cut << p.start
	mut one := []u8{len: 1}
	for k in 1 .. t {
		mut c := p.start + span * k / t
		if c <= cut.last() {
			c = cut.last()
		}
		// the first line start at or after c
		for c < p.size {
			n := C.pread(p.fd, unsafe { &one[0] }, 1, c - 1)
			if n != 1 {
				return none
			}
			if one[0] == `\n` {
				break
			}
			c++
		}
		cut << c
	}
	cut << p.size
	return cut
}

fn eval_for_comp_fused(f cx.ProgramForComp, spec YieldSpec, mut frame MatchEnv, mut out []cx.Node, mut pr PlanRun) !bool {
	mut p := fused_plan(f, mut frame) or { return false }
	nsum := p.sum_cols.len
	// the ranges, each starting at a line start, on the cores the budget holds (columnar.md §4.6)
	span := p.size - p.start
	if span <= 0 {
		return false
	}
	// one core under fused_one_core_bytes; else the cores fused_workers gives a list's pass
	// (CX_FUSED_WORKERS and the tests' override included), as many as the budget holds
	mut t := fused_file_cores(span)
	p.piece = fused_reader_piece(t, fused_reader_budget_for(span))
	if span < i64(t) * p.piece / 2 {
		t = int(span / (p.piece / 2)) + 1
	}
	cut := fused_line_cuts(&p, t) or { return false }
	mut ths := []thread FusedPart{cap: t}
	for k in 0 .. t {
		ths << spawn fused_part(&p, cut[k], cut[k + 1])
	}
	parts := ths.wait()
	mut total := 0
	for pt in parts {
		if pt.bail {
			return false
		}
		total += pt.rows
	}
	if total < fused_min_rows {
		return false
	}
	// the groups in first-appearance order: range order, then each range's own
	mut gindex := map[string]int{}
	mut keys := []string{}
	mut counts := []int{}
	mut sums := []i64{}
	mut dsums := []cx.DecFix{}
	mut first := []i64{}
	mut frow := []int{}
	mut prefix := 0
	for pt in parts {
		for g, k in pt.keys {
			// read in place: a new key's missed read built an error value (cx-core-code#225)
			gi_at := unsafe { &int(gindex.value_ptr(k)) }
			mut gi := if isnil(gi_at) { -1 } else { *gi_at }
			if gi < 0 {
				gi = keys.len
				gindex[k] = gi
				keys << k
				counts << 0
				first << pt.first[g]
				frow << prefix + pt.frow[g]
				for _ in 0 .. nsum {
					sums << 0
					dsums << cx.DecFix{}
				}
			}
			counts[gi] += pt.counts[g]
			for s, ti in p.sum_cols {
				at_s := gi * nsum + s
				if p.terms[ti].is_dec() {
					dsums[at_s] = cx.cx_exact_fix_add(dsums[at_s], pt.dsums[g * nsum + s]) or {
						return false
					}
				} else {
					a := sums[at_s]
					b := pt.sums[g * nsum + s]
					r := a + b
					if (a >= 0) == (b >= 0) && (r >= 0) != (a >= 0) {
						return false
					}
					sums[at_s] = r
				}
			}
		}
		prefix += pt.rows
	}
	// the representative records, read before anything is committed
	mut recs := []cx.Node{cap: keys.len}
	for gi in 0 .. keys.len {
		recs << fused_line_record(&p, first[gi]) or { return false }
	}
	// committed: the reader's rows are walked and its handle is at the end, as after a walk
	fused_plan_report(mut pr, &p, t)
	c0 := f.clauses[0]
	src := (c0.source or { return false }) as cx.ProgramBinding
	sv := frame.bind_get(src.name) or { return false }
	mut hit := unsafe { &cx.IteratorNode(sv.iterator_node()) }
	hit.consumed = total + 1
	if p.tw >= 0 && p.size < p.file_size {
		// a bounded range: the walker read the row after it, which the take-while refused, and stops
		// with the handle past that row and the iterator not exhausted
		hit.memo_base = hit.consumed
	} else {
		columnar_reader_walked(mut hit)
	}
	mut h, _, ok := io_get_open(hit.source_args[1])
	if ok {
		h.peeked = []u8{}
		h.peek_pos = 0
		if p.tw >= 0 {
			// through the stream, so the block it read ahead is dropped and io:tell answers it
			at := if p.size < p.file_size {
				fused_line_end(p.fd, p.size, p.file_size)
			} else {
				p.file_size
			}
			h.file.seek(at, .start) or { return false }
		} else {
			C.lseek(h.file.fd, 0, C.SEEK_END)
		}
	}
	kexpr := f.clauses[p.barrier].expr or { return false }
	mut reps := []MatchEnv{cap: keys.len}
	for gi in 0 .. keys.len {
		mut fenv := frame.clone_frame_sharing_closures()
		if !bind_for_item(c0, recs[gi], frow[gi], mut fenv)! {
			return EvalError{
				code:    'cx-err:CXER0001'
				message: 'fused pass: the generator refused a row the reader read'
			}
		}
		for j in 1 .. p.barrier {
			if j == p.tw {
				continue
			}
			c := f.clauses[j]
			e := c.expr or { return false }
			v := eval_node(e, mut fenv)!
			if is_err_value(v) {
				return mk_guard_passthrough(v)
			}
			fenv.bind_set(c.bind, v)
		}
		fenv.bind_set('count', cx.mk_int(i64(counts[gi])))
		// $key: a field's text, or the tuple the key expression makes of the group's first row
		if p.tuple {
			kv := eval_node(kexpr, mut fenv)!
			if is_err_value(kv) {
				return mk_guard_passthrough(kv)
			}
			fenv.bind_set('key', kv)
		} else {
			fenv.bind_set('key', cx.mk_string(keys[gi]))
		}
		fenv.bind_set(group_binders_bind, group_binders_value(p.binders))
		if p.reads_grp {
			mut colels := []cx.Node{cap: nsum}
			for s, bi in p.sum_bind {
				sum := if p.terms[p.sum_cols[s]].is_dec() {
					cx.mk_decimal_fix(dsums[gi * nsum + s])
				} else {
					cx.mk_int(sums[gi * nsum + s])
				}
				colels << cx.mk_element(cx.Element{
					name:  p.binders[bi]
					items: [sum]
				})
			}
			fenv.bind_set('group', cx.mk_element(cx.Element{
				name:  group_cols_marker
				items: colels
			}))
		}
		reps << fenv
	}
	eval_for_buffered_frames(f.clauses, p.barrier + 1, spec, mut reps, mut out)!
	g_fused_runs++
	return true
}

// eval_for_comp_fused_value is eval_for_comp's value of `f` run by the fused pass, and true; or
// false when the fused pass does not run it.
fn eval_for_comp_fused_value(f cx.ProgramForComp, mut env MatchEnv, mut pr PlanRun) !(cx.Node, bool) {
	for i, c in f.clauses {
		match c.kind {
			.generator, .binding, .group_by, .filter, .order_by {}
			// the bounded range's [take-while [<= [$io:tell $h] END]] right after the generator
			// (fused_tell_bound; fused_plan refuses any other)
			.takewhile {
				if i != 1 {
					return cx.mk_null(), false
				}
			}
			else {
				return cx.mk_null(), false
			}
		}
	}
	mut fc := f
	if for_comp_wants_placement(f.clauses) {
		fc = cx.ProgramForComp{
			...f
			clauses: planar_placed_clauses(f.clauses)
		}
	}
	mut frame := env.clone_frame_sharing_closures()
	spec := YieldSpec{
		expr:       fc.yield
		value_expr: fc.yield_value
		form:       fc.yield_form
	}
	mut results := []cx.Node{}
	ran := eval_for_comp_fused(fc, spec, mut frame, mut results, mut pr) or {
		return unwrap_guard_err(err)!, true
	}
	if !ran {
		return cx.mk_null(), false
	}
	v := for_comp_shape(fc, results) or { return unwrap_guard_err(err)!, true }
	return v, true
}
