@[has_globals]
module code

// ── cx-stdlib/table natives (cx-core-code#165 #166 #167 #168) ────────────────
//
// The `table-` primitives stdlib/table.cx bottoms out in: pivot and unpivot,
// the window verbs, resample and the as-of join, and the missing-value verbs
// over a list of records (spec/03-approved/stdlib/table.md). Each verb is
// defined on any list of records, so a shaped record list is read through its
// records (Node.element()'s twin) and answers what a list of maps answers.
//
// The band (governance.md §9.6): CXER7600 E_TABLE_NOT_RECORDS, 7601
// E_TABLE_OPTION, 7602 E_TABLE_DUPLICATE, 7603 E_TABLE_KEY, 7604
// E_TABLE_TIME (table.md §7). An aggregate's own refusal is its value (§2.3).
import cx
import math

const table_e_records = 'cx-err:CXER7600'
const table_e_option = 'cx-err:CXER7601'
const table_e_duplicate = 'cx-err:CXER7602'
const table_e_key = 'cx-err:CXER7603'
const table_e_time = 'cx-err:CXER7604'

const table_aggs = ['sum', 'mean', 'min', 'max', 'count', 'first', 'last', 'median', 'stddev']

// TableError carries a refusal out of a helper: the code and its message, or
// an [err] item of the table answered as it is (table.md §2.1).
struct TableError {
	Error
	ecode string
	text string
	item cx.Node
	pass bool
}

fn (e TableError) msg() string {
	return e.text
}

fn terr(ecode string, text string) IError {
	return TableError{
		ecode: ecode
		text:  text
	}
}

fn terr_node(e IError) cx.Node {
	if e is TableError {
		if e.pass {
			return e.item
		}
		return mk_err(e.ecode, e.text)
	}
	return mk_err(table_e_option, e.msg())
}

fn table_ename(ecode string) string {
	return match ecode {
		table_e_records { 'E_TABLE_NOT_RECORDS' }
		table_e_duplicate { 'E_TABLE_DUPLICATE' }
		table_e_key { 'E_TABLE_KEY' }
		table_e_time { 'E_TABLE_TIME' }
		else { 'E_TABLE_OPTION' }
	}
}

fn tfail(ecode string, verb string, text string) IError {
	return terr(ecode, '${table_ename(ecode)}: [\$table:${verb}] ${text}')
}

// ── records ──────────────────────────────────────────────────────────────

// TRow is one record of a table: the node and its entries, normalized.
struct TRow {
	node cx.Node
	ents []MapNativeEntry
}

fn (r TRow) get(col string) ?cx.Node {
	for e in r.ents {
		if e.kind == 'string' && e.image == col && e.decl == '' {
			return e.value
		}
	}
	return none
}

fn (r TRow) has(col string) bool {
	_ := r.get(col) or { return false }
	return true
}

// with answers the record with `col` bound to `v`: the key added after the
// record's own keys, or its value replaced in place when present.
fn (r TRow) with(col string, v cx.Node) cx.Node {
	mut ents := r.ents.clone()
	for i, e in ents {
		if e.kind == 'string' && e.image == col {
			ents[i] = MapNativeEntry{
				...e
				value: v
				decl:  ''
			}
			return map_native_rebuild(ents)
		}
	}
	ents << MapNativeEntry{
		kind:  'string'
		image: col
		value: v
	}
	return map_native_rebuild(ents)
}

fn table_rows(verb string, t cx.Node) ![]TRow {
	src := meta_unwrap(t)
	if !(src.is_sequence_node() || src.is_array_node() || ckey_is_collection(src)) {
		if is_err_node(src) {
			return TableError{
				item: src
				pass: true
			}
		}
		return tfail(table_e_records, verb, 'the table must be a sequence or an array of records, got ${operand_kind_label(src)}')
	}
	items := iterate(src)
	mut rows := []TRow{cap: items.len}
	for i, it in items {
		m := meta_unwrap(it)
		if is_err_node(m) {
			return TableError{
				item: m
				pass: true
			}
		}
		if !m.is_map_node() {
			return tfail(table_e_records, verb, 'item ${i + 1} is ${operand_kind_label(m)}, not a record (a map)')
		}
		rows << TRow{
			node: m
			ents: map_native_entries(m) or { []MapNativeEntry{} }
		}
	}
	return rows
}

fn table_answer(src cx.Node, items []cx.Node) cx.Node {
	return sort_result_like(meta_unwrap(src), items)
}

// table_columns answers every column of the table in first-appearance order.
fn table_columns(rows []TRow) []string {
	mut seen := map[string]bool{}
	mut out := []string{}
	for r in rows {
		for e in r.ents {
			if e.kind == 'string' && e.decl == '' && e.image !in seen {
				seen[e.image] = true
				out << e.image
			}
		}
	}
	return out
}

fn is_null_cell(n cx.Node) bool {
	m := meta_unwrap(n)
	return m.is_scalar_node() && m.scalar_kind() == .null_type
}

// identity is a value's key for grouping: its canonical text, so two cells
// group together exactly when the language reads them as one value.
fn table_identity(n cx.Node) string {
	return cx.cx_node_canonical(meta_unwrap(n)) or { render_node(n) }
}

// TCol is a column of answers, one per row or bucket; has[i] false is absent.
struct TCol {
mut:
	vals []cx.Node
	has  []bool
}

fn tcol(n int) TCol {
	return TCol{
		vals: []cx.Node{len: n, init: cx.mk_null()}
		has:  []bool{len: n}
	}
}

fn (mut c TCol) set(i int, v cx.Node) {
	c.vals[i] = v
	c.has[i] = true
}

// ── options ──────────────────────────────────────────────────────────────

struct TOpts {
	verb string
	opts cx.Node
}

fn table_opts(verb string, opts cx.Node, allowed []string) !TOpts {
	if e := opts_refuse_unknown_named('[\$table:${verb}]', table_e_option, 'E_TABLE_OPTION',
		opts, allowed)
	{
		return TableError{
			item: e
			pass: true
		}
	}
	return TOpts{
		verb: verb
		opts: opts
	}
}

fn (o TOpts) get(key string) ?cx.Node {
	return similar_opt_get(o.opts, key)
}

fn (o TOpts) bad(key string, want string) IError {
	return tfail(table_e_option, o.verb, '${key}: must be ${want}')
}

fn (o TOpts) str_of(key string, def string) !string {
	v := o.get(key) or { return def }
	m := meta_unwrap(v)
	if m.is_scalar_node() && m.scalar_kind() == .string_type {
		return cx.scalar_value_str_public(m.scalar_value())
	}
	return o.bad(key, 'a string')
}

fn (o TOpts) required_str(key string) !string {
	if _ := o.get(key) {
		return o.str_of(key, '')!
	}
	return tfail(table_e_option, o.verb, '${key}: is required')
}

// cols_of reads a column or a list of columns; [] when the key is absent.
fn (o TOpts) cols_of(key string) ![]string {
	v := o.get(key) or { return []string{} }
	m := meta_unwrap(v)
	if m.is_scalar_node() && m.scalar_kind() == .string_type {
		return [cx.scalar_value_str_public(m.scalar_value())]
	}
	if ckey_is_collection(m) || m.is_sequence_node() || m.is_array_node() {
		mut out := []string{}
		for it in iterate(m) {
			im := meta_unwrap(it)
			if !(im.is_scalar_node() && im.scalar_kind() == .string_type) {
				return o.bad(key, 'a column (a string) or a list of columns')
			}
			out << cx.scalar_value_str_public(im.scalar_value())
		}
		if out.len == 0 {
			return o.bad(key, 'a column (a string) or a non-empty list of columns')
		}
		return out
	}
	return o.bad(key, 'a column (a string) or a list of columns')
}

fn (o TOpts) atom_of(key string, allowed []string, def string) !string {
	v := o.get(key) or { return def }
	m := meta_unwrap(v)
	// `null` is the null value, never an atom (:null is reserved): the rules that name it take
	// the bare null (table.md §5.2 fill:, §6 of:)
	if m.is_scalar_node() && m.scalar_kind() == .null_type && 'null' in allowed {
		return 'null'
	}
	if m.is_scalar_node() && m.scalar_kind() in [.atom_type, .string_type] {
		w := cx.scalar_value_str_public(m.scalar_value())
		if w in allowed {
			return w
		}
	}
	return o.bad(key, allowed.map(if it == 'null' { it } else { ':' + it }).join(', '))
}

fn (o TOpts) bool_of(key string, def bool) !bool {
	v := o.get(key) or { return def }
	m := meta_unwrap(v)
	if m.is_scalar_node() && m.scalar_kind() == .bool_type {
		return m.scalar_value().bool_value()
	}
	return o.bad(key, 'a bool')
}

fn (o TOpts) int_of(key string, def i64, min i64) !i64 {
	v := o.get(key) or { return def }
	m := meta_unwrap(v)
	if m.is_scalar_node() && m.scalar_kind() == .int_type {
		n := m.scalar_value().int_value()
		if n >= min {
			return n
		}
	}
	return o.bad(key, 'an int ≥ ${min}')
}

fn (o TOpts) skip_nulls() !bool {
	return o.atom_of('nulls', ['keep', 'skip'], 'keep')! == 'skip'
}

// agg_of reads `agg:` — an aggregate atom or a function (table.md §2.3).
// An optional aggregate that is absent answers null (no aggregate).
fn (o TOpts) agg_of(key string, required bool) !cx.Node {
	v := o.get(key) or {
		if required {
			return tfail(table_e_option, o.verb, '${key}: is required (an aggregate: ${table_aggs.map(':' + it).join(', ')}, or a function)')
		}
		return cx.mk_null()
	}
	return table_check_agg(o.verb, key, v)!
}

fn table_check_agg(verb string, key string, v cx.Node) !cx.Node {
	m := meta_unwrap(v)
	if m.is_scalar_node() && m.scalar_kind() == .atom_type
		&& cx.scalar_value_str_public(m.scalar_value()) in table_aggs {
		return m
	}
	if m.is_element() && m.element_head().name == closure_sentinel_name {
		return v
	}
	return tfail(table_e_option, verb, '${key}: must be an aggregate (${table_aggs.map(':' + it).join(', ')}) or a function')
}

// ── aggregates (table.md §2.3) ───────────────────────────────────────────

fn table_agg(cells_in []cx.Node, agg cx.Node, skip_nulls bool, mut env MatchEnv) cx.Node {
	cells := if skip_nulls { cells_in.filter(!is_null_cell(it)) } else { cells_in }
	m := meta_unwrap(agg)
	if m.is_scalar_node() {
		name := cx.scalar_value_str_public(m.scalar_value())
		match name {
			'count' {
				return cx.mk_int(i64(cells.len))
			}
			'first' {
				return if cells.len > 0 { cells[0] } else { cx.mk_null() }
			}
			'last' {
				return if cells.len > 0 { cells[cells.len - 1] } else { cx.mk_null() }
			}
			else {}
		}
		return table_agg_builtin(name, fp_mk_seq(cells)) or {
			mk_err('cx-err:CXER0100', '[\$table] aggregate :${name} does not apply to these cells')
		}
	}
	return apply_fn_value(agg, [fp_mk_seq(cells)], mut env) or {
		ecode := if err is EvalError { err.code } else { 'cx-err:CXER0100' }
		mk_err(ecode, err.msg())
	}
}

fn table_agg_builtin(name string, seq cx.Node) ?cx.Node {
	return match name {
		'sum', 'min', 'max' { invoke_builtin(name, [seq]) }
		'mean' { table_math('math-mean', seq) }
		'median' { table_math('math-median', seq) }
		else { table_math('math-stddev', seq) }
	}
}

// table_math is stdlib_builtin over math's own dispatcher, named so the
// aggregate keeps math linked in an executable whose closure names no
// `$math-` (cx-private#2008 slice 2.2: the kit's chain holds only the slots
// the closure names)
fn table_math(name string, seq cx.Node) ?cx.Node {
	clear_operand_fault()
	if r := math_stdlib_builtin(name, [seq]) {
		return r
	}
	if e := operand_fault_err(name, [seq]) {
		return e
	}
	return none
}

// ── partition and order (table.md §2.2) ──────────────────────────────────

struct TWindowSpec {
	part []string
	order []string
	desc  bool
}

fn table_window_spec(o TOpts) !TWindowSpec {
	return TWindowSpec{
		part:  o.cols_of('partition')!
		order: o.cols_of('order')!
		desc:  o.bool_of('descending', false)!
	}
}

fn table_need(verb string, r TRow, i int, col string) !cx.Node {
	return r.get(col) or {
		return tfail(table_e_key, verb, 'row ${i + 1} lacks the column ${col}')
	}
}

fn table_order_cmp(rows []TRow, order []string, desc bool, a int, b int) int {
	for col in order {
		va := rows[a].get(col) or { cx.mk_null() }
		vb := rows[b].get(col) or { cx.mk_null() }
		c := sort_value_cmp(va, vb)
		if c != 0 {
			return if desc { -c } else { c }
		}
	}
	return if a < b { -1 } else if a > b { 1 } else { 0 }
}

// table_groups answers the partitions in first-appearance order, each the row
// indexes in the partition's order (stable: ties keep table order).
fn table_groups(verb string, rows []TRow, w TWindowSpec) ![][]int {
	mut index := map[string]int{}
	mut groups := [][]int{}
	for i, r in rows {
		mut key := ''
		for col in w.part {
			key += table_identity(table_need(verb, r, i, col)!) + '\x00'
		}
		for col in w.order {
			_ := table_need(verb, r, i, col)!
		}
		// read in place: a new key's missed read built an error value (cx-core-code#225)
		g_at := unsafe { &int(index.value_ptr(key)) }
		if !isnil(g_at) {
			g := *g_at
			groups[g] << i
		} else {
			index[key] = groups.len
			groups << [i]
		}
	}
	if w.order.len > 0 {
		for gi in 0 .. groups.len {
			mut g := groups[gi].clone()
			// the comparing closure is released after the sort (fn_release, cx-core-code#330)
			g_cmp := fn [rows, w] (a &int, b &int) int {
				return table_order_cmp(rows, w.order, w.desc, *a, *b)
			}
			g.sort_with_compare(g_cmp)
			fn_release(voidptr(g_cmp))
			groups[gi] = g
		}
	}
	return groups
}

// ── time (table.md §4.1, §5.1) ──────────────────────────────────────────

// table_instant answers a date's or datetime's instant in ns, or none.
fn table_instant(n cx.Node) ?i64 {
	m := meta_unwrap(n)
	if !m.is_scalar_node() {
		return none
	}
	match m.scalar_kind() {
		.date_type {
			return (decode_date(m) or { return none }).instant_ns()
		}
		.datetime_type {
			return (decode_datetime(m) or { return none }).instant_ns()
		}
		else {
			return none
		}
	}
}

fn table_duration(n cx.Node) ?i64 {
	m := meta_unwrap(n)
	if m.is_scalar_node() && m.scalar_kind() == .duration_type {
		return atomize_duration_ns(m)
	}
	return none
}

fn floor_div(a i64, b i64) i64 {
	q := a / b
	return if (a % b != 0) && ((a < 0) != (b < 0)) { q - 1 } else { q }
}

// table_bucket answers the start of t's bucket of width every (ns) on t's own
// clock, the same kind as t (table.md §5.1), and its order key.
fn table_bucket(verb string, t cx.Node, every i64) !(cx.Node, i64) {
	m := meta_unwrap(t)
	if m.is_scalar_node() && m.scalar_kind() == .date_type {
		if every % ns_per_day != 0 {
			return tfail(table_e_time, verb, 'every: a date buckets by whole days, got ${format_duration_canonical(every)}')
		}
		dt := decode_date(m) or { return tfail(table_e_time, verb, 'a date that does not read') }
		local := dt.instant_ns()
		b := floor_div(local, every) * every
		res := time_shift_dt(dt, b - local, 0) or {
			return tfail(table_e_time, verb, 'a bucket outside the time range')
		}
		return time_date_node(res.date_string()), b
	}
	if m.is_scalar_node() && m.scalar_kind() == .datetime_type {
		dt := decode_datetime(m) or {
			return tfail(table_e_time, verb, 'a datetime that does not read')
		}
		local := dt.instant_ns() + dt.offset * ns_per_s
		b := floor_div(local, every) * every
		res := time_shift_dt(dt, b - local, dt.offset) or {
			return tfail(table_e_time, verb, 'a bucket outside the time range')
		}
		return time_datetime_node(TDateTime{
			...res
			zoneless: dt.zoneless
		}.iso_string()), b - dt.offset * ns_per_s
	}
	return tfail(table_e_time, verb, 'on: buckets a date or a datetime, got ${operand_kind_label(m)}')
}

// ── §3 pivot ─────────────────────────────────────────────────────────────

fn table_pivot(args []cx.Node, mut env MatchEnv) !cx.Node {
	verb := 'pivot'
	o := table_opts(verb, args[1], ['index', 'columns', 'values', 'agg', 'nulls'])!
	// a shaped record list's every item is a record, so table_rows answers no refusal: its records
	// are read only when the column kernel does not answer
	shaped := table_shaped_records(args[0])
	mut rows := if shaped { []TRow{} } else { table_rows(verb, args[0])! }
	index := o.cols_of('index')!
	if index.len == 0 {
		return tfail(table_e_option, verb, 'index: is required')
	}
	colkey := o.required_str('columns')!
	valkey := o.required_str('values')!
	agg := o.agg_of('agg', false)!
	has_agg := !is_null_cell(agg)
	skip := o.skip_nulls()!
	if shaped {
		if r := table_pivot_columns(args[0], index, colkey, valkey, agg) {
			return r
		}
		rows = table_rows(verb, args[0])!
	}
	mut idx_order := []string{}
	mut idx_rows := map[string]int{}
	mut col_order := []string{}
	mut col_val := map[string]cx.Node{}
	mut col_kind := map[string]string{}
	mut cells := map[string][]cx.Node{} // index id + \x01 + column id
	mut firsts := []int{}
	for i, r in rows {
		mut ikey := ''
		for c in index {
			ikey += table_identity(table_need(verb, r, i, c)!) + '\x00'
		}
		cv := table_need(verb, r, i, colkey)!
		kind, image := map_native_key_of(cv) or {
			return tfail(table_e_key, verb, 'row ${i + 1}: the ${colkey} cell ${render_node(cv)} is not an admissible map key')
		}
		ckey := kind + '\x00' + image
		mut v := cx.mk_null()
		mut has_v := false
		if x := r.get(valkey) {
			v = x
			has_v = true
		} else if !has_agg {
			return tfail(table_e_key, verb, 'row ${i + 1} lacks the column ${valkey}')
		}
		if ikey !in idx_rows {
			idx_rows[ikey] = i
			idx_order << ikey
			firsts << i
		}
		if ckey !in col_val {
			col_val[ckey] = cv
			col_kind[ckey] = kind
			col_order << ckey
		}
		cell := ikey + '\x01' + ckey
		// read in place: a new cell's missed read built an error value (cx-core-code#225)
		held_at := unsafe { &[]cx.Node(cells.value_ptr(cell)) }
		mut held := if isnil(held_at) { []cx.Node{} } else { *held_at }
		seen := cell in cells
		if seen && !has_agg {
			mut shown := []string{}
			for c in index {
				shown << render_node(r.get(c) or { cx.mk_null() })
			}
			return tfail(table_e_duplicate, verb, 'two rows for index ${shown.join(', ')} and ${colkey} ${render_node(cv)} — give agg: to combine them')
		}
		if has_v {
			held << v
		}
		cells[cell] = held
	}
	mut out := []cx.Node{cap: idx_order.len}
	for k, ikey in idx_order {
		r := rows[firsts[k]]
		mut ents := []MapNativeEntry{}
		for c in index {
			ents << MapNativeEntry{
				kind:  'string'
				image: c
				value: r.get(c) or { cx.mk_null() }
			}
		}
		for ckey in col_order {
			vs := cells[ikey + '\x01' + ckey] or { continue }
			if vs.len == 0 {
				continue
			}
			value := if has_agg { table_agg(vs, agg, skip, mut env) } else { vs[0] }
			kind := col_kind[ckey]
			ents << MapNativeEntry{
				kind:  kind
				image: ckey.all_after('\x00')
				value: value
			}
		}
		out << map_native_rebuild(ents)
	}
	return table_answer(args[0], out)
}

// table_pivot_columns is pivot over a shaped record list read from its columns (cx-core-code#165,
// table.md §3.1): each row's index value and column value are numbered in the order each first
// appears (an index value through a slot per value of its range, a dictionary entry once per
// dictionary), then each pair's `values` cells are aggregated in row order, and the answer's chunks
// are written column by column — the index gathered at each value's first row, one column per column
// value, a pair no row fills absent. No record is built and no node made per cell. It reads one
// integer index column, a text `columns` column and an integer or float `values` column, every cell
// present and not null, under no agg: (one row a pair) or :sum, :count, :first, :last; it answers
// what table_pivot answers, as a shaped record list, and none outside that reading (or on a pair
// with two rows and no agg:, an int sum past the int range, or a column value naming the index),
// where table_pivot reads the records and answers or refuses as they do.
fn table_pivot_columns(src cx.Node, index []string, colkey string, valkey string, agg cx.Node) ?cx.Node {
	m := meta_unwrap(src)
	l := m.shaped_record_list() or { return none }
	if index.len != 1 {
		return none
	}
	keys := table_record_keys(l)?
	ji := keys.index(index[0])
	jk := keys.index(colkey)
	jv := keys.index(valkey)
	if ji < 0 || jk < 0 || jv < 0 {
		return none
	}
	// 0: no agg: (one row a pair), 1 :sum, 2 :count, 3 :first, 4 :last
	mut op := 0
	if !is_null_cell(agg) {
		am := meta_unwrap(agg)
		if !am.is_scalar_node() {
			return none
		}
		op = match cx.scalar_value_str_public(am.scalar_value()) {
			'sum' { 1 }
			'count' { 2 }
			'first' { 3 }
			'last' { 4 }
			else { return none }
		}
	}
	mut vfloat := false
	mut lo := i64(0)
	mut hi := i64(0)
	mut nrows := 0
	for ch in l.chunks {
		ci := ch.col(ji)
		ck := ch.col(jk)
		cv := ch.col(jv)
		if ch.rows == 0 {
			continue
		}
		if ci.kind() != .integer || ci.scalar_type() != .int_type || ci.absent_count() != 0
			|| ci.null_count() != 0 {
			return none
		}
		if ck.kind() !in [.utf8, .dict] || ck.scalar_type() != .string_type || ck.absent_count() != 0
			|| ck.null_count() != 0 {
			return none
		}
		if cv.absent_count() != 0 || cv.null_count() != 0 {
			return none
		}
		f := if cv.kind() == .float64 && cv.scalar_type() == .float_type {
			true
		} else if cv.kind() == .integer && cv.scalar_type() == .int_type {
			false
		} else {
			return none
		}
		if nrows > 0 && f != vfloat {
			return none
		}
		vfloat = f
		for i in 0 .. ch.rows {
			x := ci.int_value(i)
			if (nrows == 0 && i == 0) || x < lo {
				lo = x
			}
			if (nrows == 0 && i == 0) || x > hi {
				hi = x
			}
		}
		nrows += ch.rows
	}
	// each row's index value and column value, numbered in first-appearance order. The slot table and
	// the per-row numbers hold no pointer, so they are written through their buffers: an indexed store
	// paid the collector's write barrier per row, a third of the kernel's samples (cx-core-code#165)
	use_slots := nrows > 0 && u64(hi - lo) < u64(4 * nrows + 1024) && u64(hi - lo) < u64(1) << 24
	mut slot := []i32{len: if use_slots { int(hi - lo) + 1 } else { 0 }, init: -1}
	mut gmap := map[i64]int{}
	mut cmap := map[string]int{}
	mut cnames := []string{}
	mut firsts := []int{}
	mut gid := []i32{len: nrows}
	mut cid := []i32{len: nrows}
	mut remap := []int{}
	mut rdict := voidptr(unsafe { nil })
	pslot := unsafe { &i32(slot.data) }
	pg := unsafe { &i32(gid.data) }
	pc := unsafe { &i32(cid.data) }
	for k, ch in l.chunks {
		ci := ch.col(ji)
		ck := ch.col(jk)
		base := l.starts[k]
		is_dict := ck.kind() == .dict
		mut d := &cx.Column(unsafe { nil })
		if is_dict {
			d = ck.dictionary() or { return none }
			if voidptr(d) != rdict {
				rdict = voidptr(d)
				remap = []int{len: d.len(), init: -1}
			}
		}
		for i in 0 .. ch.rows {
			x := ci.int_value(i)
			mut g := 0
			if use_slots {
				s := int(x - lo)
				g = int(unsafe { pslot[s] })
				if g < 0 {
					g = firsts.len
					unsafe {
						pslot[s] = i32(g)
					}
					firsts << base + i
				}
			} else {
				g = gmap[x] or { -1 }
				if g < 0 {
					g = firsts.len
					gmap[x] = g
					firsts << base + i
				}
			}
			mut c := 0
			if is_dict {
				ix := ck.dict_index(i)
				c = remap[ix]
				if c < 0 {
					t := d.text_at(ix).clone()
					c = cmap[t] or { -1 }
					if c < 0 {
						c = cnames.len
						cmap[t] = c
						cnames << t
					}
					remap[ix] = c
				}
			} else {
				t := ck.text_at(i)
				c = cmap[t] or { -1 }
				if c < 0 {
					c = cnames.len
					tc := t.clone()
					cmap[tc] = c
					cnames << tc
				}
			}
			unsafe {
				pg[base + i] = i32(g)
				pc[base + i] = i32(c)
			}
		}
	}
	if index[0] in cmap {
		return none // a column value naming the index: the records answer it
	}
	ng := firsts.len
	nc := cnames.len
	// each pair's cells in row order: its count and its value side by side (cell 2p the count, 2p + 1
	// the value), one line a row where a count array and a value array were two, written through the
	// buffer (no pointer, no barrier). The pairs are split by index number among the workers, each
	// reading every row and folding the rows of its own index numbers, so each pair's cells fold in
	// row order on one worker and every answer is the one-core pass's, whatever the worker count; a
	// worker's pairs are an nth of the table, held in its core's cache where the whole table was not
	mut accf := []f64{len: if vfloat { 2 * ng * nc } else { 0 }}
	mut acci := []i64{len: if vfloat { 0 } else { 2 * ng * nc }}
	pf := unsafe { &f64(accf.data) }
	pi := unsafe { &i64(acci.data) }
	nw := if ng >= 64 && nrows >= cx.chunk_rows_max { fused_workers(l.chunks.len) } else { 1 }
	if nw <= 1 {
		if !pivot_fold_part(l, jv, pg, pc, nc, op, vfloat, pf, pi, 0, ng) {
			return none
		}
	} else {
		mut ths := []thread bool{cap: nw}
		for w in 0 .. nw {
			ths << spawn pivot_fold_part(l, jv, pg, pc, nc, op, vfloat, pf, pi, ng * w / nw,
				ng * (w + 1) / nw)
		}
		for ok in ths.wait() {
			if !ok {
				return none
			}
		}
	}
	g_table_column_runs++
	if ng == 0 {
		return table_answer(src, []cx.Node{})
	}
	mut names := [index[0]]
	names << cnames
	mut chunks := []&cx.Chunk{}
	for gs := 0; gs < ng; gs += cx.chunk_rows_max {
		ge := if gs + cx.chunk_rows_max < ng { gs + cx.chunk_rows_max } else { ng }
		n := ge - gs
		mut cols := []&cx.Column{cap: names.len}
		cols << l.gather_field(ji, firsts[gs..ge]) or { return none }
		for c in 0 .. nc {
			mut present := []bool{len: n}
			mut vf := []f64{len: if vfloat && op != 2 { n } else { 0 }}
			mut vi := []i64{len: if vfloat && op != 2 { 0 } else { n }}
			pp := unsafe { &bool(present.data) }
			pvf := unsafe { &f64(vf.data) }
			pvi := unsafe { &i64(vi.data) }
			for r in 0 .. n {
				p := 2 * ((gs + r) * nc + c)
				cnt := if vfloat { i64(unsafe { pf[p] }) } else { unsafe { pi[p] } }
				unsafe {
					pp[r] = cnt > 0
					if op == 2 {
						pvi[r] = cnt
					} else if vfloat {
						pvf[r] = pf[p + 1]
					} else {
						pvi[r] = pi[p + 1]
					}
				}
			}
			col := if vfloat && op != 2 { cx.column_of_floats(vf) } else { cx.column_of_ints(vi) }
			cols << cx.column_with_absent(col, present)
		}
		chunks << cx.chunk_over(names, cols, n) or { return none }
	}
	name := if m.element_head().name == arr_marker_name { arr_marker_name } else { seq_marker_name }
	return cx.mk_shaped_record_list(name, cx.list_of_chunks(chunks))
}

// pivot_fold_part folds the cells of the pivot's pairs whose index number is in g_lo .. g_hi, in row
// order: row r's pair is gid[r] * nc + cid[r] (pg, pc), its count and value at cells 2p and 2p + 1 of
// pf (float values) or pi (int values). It answers false where table_pivot_columns answers none: a
// pair's second row under no agg:, or an int sum past the int range.
fn pivot_fold_part(l &cx.ShapedRecordList, jv int, pg &i32, pc &i32, nc int, op int, vfloat bool,
	pf &f64, pi &i64, g_lo int, g_hi int) bool {
	for k, ch in l.chunks {
		cv := ch.col(jv)
		base := l.starts[k]
		for i in 0 .. ch.rows {
			g := int(unsafe { pg[base + i] })
			if g < g_lo || g >= g_hi {
				continue
			}
			p := 2 * (g * nc + int(unsafe { pc[base + i] }))
			if vfloat {
				n := unsafe { pf[p] }
				if op == 0 && n > 0 {
					return false // a second row for the pair: the records refuse it
				}
				if op == 1 {
					unsafe {
						pf[p + 1] += cv.float_value(i)
					}
				} else if (op == 0 || op == 3 || op == 4) && (op != 3 || n == 0) {
					unsafe {
						pf[p + 1] = cv.float_value(i)
					}
				}
				unsafe {
					pf[p] = n + 1
				}
			} else {
				n := unsafe { pi[p] }
				if op == 0 && n > 0 {
					return false // a second row for the pair: the records refuse it
				}
				if op == 1 {
					s := checked_add_i64(unsafe { pi[p + 1] }, cv.int_value(i)) or { return false }
					unsafe {
						pi[p + 1] = s
					}
				} else if (op == 0 || op == 3 || op == 4) && (op != 3 || n == 0) {
					unsafe {
						pi[p + 1] = cv.int_value(i)
					}
				}
				unsafe {
					pi[p] = n + 1
				}
			}
		}
	}
	return true
}

fn table_unpivot(args []cx.Node) !cx.Node {
	verb := 'unpivot'
	o := table_opts(verb, args[1], ['index', 'on', 'variable', 'value'])!
	// a shaped record list's every item is a record, so table_rows answers no refusal: its records
	// are read only when the column kernel does not answer
	shaped := table_shaped_records(args[0])
	mut rows := if shaped { []TRow{} } else { table_rows(verb, args[0])! }
	index := o.cols_of('index')!
	vname := o.str_of('variable', 'variable')!
	wname := o.str_of('value', 'value')!
	if vname in index || wname in index || vname == wname {
		return tfail(table_e_option, verb, 'variable: and value: must name two columns that are not index columns')
	}
	on0 := o.cols_of('on')!
	if shaped {
		if r := table_unpivot_columns(args[0], index, on0, vname, wname) {
			return r
		}
		rows = table_rows(verb, args[0])!
	}
	on := if on0.len > 0 { on0 } else { table_columns(rows).filter(it !in index) }
	mut out := []cx.Node{}
	for c in on {
		for r in rows {
			v := r.get(c) or { continue }
			mut ents := []MapNativeEntry{}
			for ic in index {
				iv := r.get(ic) or { continue }
				ents << MapNativeEntry{
					kind:  'string'
					image: ic
					value: iv
				}
			}
			ents << MapNativeEntry{
				kind:  'string'
				image: vname
				value: cx.mk_string(c)
			}
			ents << MapNativeEntry{
				kind:  'string'
				image: wname
				value: v
			}
			out << map_native_rebuild(ents)
		}
	}
	return table_answer(args[0], out)
}

// table_unpivot_columns is unpivot over a shaped record list read from its columns (cx-core-code#165,
// table.md §3.2): for each `on` column in order and each source chunk in order, one answer chunk
// whose index columns are the source chunk's, whose `variable` column reads the column's name at
// every row (one dictionary entry, no string per row), and whose `value` column is the source
// chunk's column — no record built, no node per cell, no cell copied. A chunk where some rows lack
// the column gathers the rows that have it; a chunk where none has it, and a column no chunk has,
// give no rows. It answers the records table_unpivot answers, as a shaped record list; none when
// the list is outside that reading (chunks of other key vectors, flags, a column that does not
// gather, index columns that do not make one record shape), and table_unpivot reads the records.
fn table_unpivot_columns(src cx.Node, index []string, on0 []string, vname string, wname string) ?cx.Node {
	m := meta_unwrap(src)
	l := m.shaped_record_list() or { return none }
	keys := table_record_keys(l)?
	mut on := on0.clone()
	if on0.len == 0 {
		// every column some record has, in the order each first appears (table_columns): a key's
		// first row that has it, the keys of one row in key order
		mut first := []int{len: keys.len, init: -1}
		for k, ch in l.chunks {
			for j in 0 .. keys.len {
				if first[j] >= 0 {
					continue
				}
				c := ch.col(j)
				if c.absent_count() == ch.rows {
					continue
				}
				for i in 0 .. ch.rows {
					if c.present_at(i) {
						first[j] = l.starts[k] + i
						break
					}
				}
			}
		}
		// ordered by (first row, key position), one i64 each
		mut js := []i64{}
		for j in 0 .. keys.len {
			if first[j] >= 0 && keys[j] !in index {
				js << i64(first[j]) * i64(keys.len) + i64(j)
			}
		}
		js.sort()
		for x in js {
			on << keys[int(x % i64(keys.len))]
		}
	}
	idx := index.map(keys.index(it))
	mut names := index.clone()
	names << vname
	names << wname
	mut chunks := []&cx.Chunk{}
	for cname in on {
		jc := keys.index(cname)
		if jc < 0 {
			continue // no record has the column: it gives no record
		}
		for k, ch in l.chunks {
			c := ch.col(jc)
			lack := c.absent_count()
			if lack == ch.rows {
				continue
			}
			mut cols := []&cx.Column{cap: names.len}
			mut n := ch.rows
			if lack == 0 {
				for j in idx {
					cols << if j < 0 { cx.column_absent(n) } else { ch.col(j) }
				}
				cols << cx.column_of_text_repeated(cname, n)
				cols << c
			} else {
				mut keep := []int{cap: ch.rows - lack}
				for i in 0 .. ch.rows {
					if c.present_at(i) {
						keep << l.starts[k] + i
					}
				}
				n = keep.len
				for j in idx {
					cols << if j < 0 {
						cx.column_absent(n)
					} else {
						l.gather_field(j, keep) or { return none }
					}
				}
				cols << cx.column_of_text_repeated(cname, n)
				cols << l.gather_field(jc, keep) or { return none }
			}
			chunks << cx.chunk_over(names, cols, n) or { return none }
		}
	}
	g_table_column_runs++
	if chunks.len == 0 {
		return table_answer(src, []cx.Node{})
	}
	// the answer's kind is the table's, read from the head name (table_drop_missing_columns)
	name := if m.element_head().name == arr_marker_name { arr_marker_name } else { seq_marker_name }
	return cx.mk_shaped_record_list(name, cx.list_of_chunks(chunks))
}

// ── §4 window ────────────────────────────────────────────────────────────

fn table_as(o TOpts, rows []TRow) !string {
	as_ := o.required_str('as')!
	for i, r in rows {
		if r.has(as_) {
			return tfail(table_e_option, o.verb, 'as: ${as_} — row ${i + 1} already has that column; a window verb adds a column, it never overwrites one')
		}
	}
	return as_
}

fn table_column_arg(verb string, n cx.Node) !string {
	m := meta_unwrap(n)
	if m.is_scalar_node() && m.scalar_kind() == .string_type {
		return cx.scalar_value_str_public(m.scalar_value())
	}
	return tfail(table_e_option, verb, 'the column must be a string, got ${operand_kind_label(m)}')
}

// table_window runs `f` over each partition's rows in order and writes the
// answers (absent: none) as the `as:` column, rows in table order.
fn table_put_column(args []cx.Node, rows []TRow, as_ string, vals TCol) cx.Node {
	mut out := []cx.Node{cap: rows.len}
	for i, r in rows {
		if vals.has[i] {
			out << r.with(as_, vals.vals[i])
		} else {
			out << r.node
		}
	}
	return table_answer(args[0], out)
}

fn table_rolling(args []cx.Node, mut env MatchEnv) !cx.Node {
	verb := 'rolling'
	o := table_opts(verb, args[2], ['size', 'agg', 'as', 'on', 'partition', 'order', 'descending',
		'nulls'])!
	if r := table_rolling_columns(args, o) {
		return r
	}
	rows := table_rows(verb, args[0])!
	col := table_column_arg(verb, args[1])!
	agg := o.agg_of('agg', true)!
	skip := o.skip_nulls()!
	as_ := table_as(o, rows)!
	size := o.get('size') or { return tfail(table_e_option, verb, 'size: is required (an int ≥ 1 or a positive duration)') }
	mut vals := tcol(rows.len)
	if dur := table_duration(size) {
		if dur <= 0 {
			return o.bad('size', 'an int ≥ 1 or a positive duration')
		}
		on := o.required_str('on')!
		mut w := table_window_spec(o)!
		if w.order.len == 0 {
			w = TWindowSpec{
				...w
				order: [on]
			}
		}
		for g in table_groups(verb, rows, w)! {
			mut ts := []i64{cap: g.len}
			for k, i in g {
				tv := table_need(verb, rows[i], i, on)!
				t := table_instant(tv) or {
					return tfail(table_e_time, verb, 'row ${i + 1}: on: ${on} is ${operand_kind_label(meta_unwrap(tv))}, not a date or a datetime')
				}
				if k > 0 && t < ts[k - 1] {
					return tfail(table_e_time, verb, 'row ${i + 1}: on: ${on} is not ascending in its partition — a time window reads rows in time order')
				}
				ts << t
			}
			mut lo := 0
			for k, i in g {
				for ts[lo] <= ts[k] - dur {
					lo++
				}
				mut cells := []cx.Node{}
				for j in lo .. k + 1 {
					if v := rows[g[j]].get(col) {
						cells << v
					}
				}
				vals.set(i, table_agg(cells, agg, skip, mut env))
			}
		}
		return table_put_column(args, rows, as_, vals)
	}
	sm := meta_unwrap(size)
	if !(sm.is_scalar_node() && sm.scalar_kind() == .int_type && sm.scalar_value().int_value() >= 1) {
		return o.bad('size', 'an int ≥ 1 or a positive duration')
	}
	n := int(sm.scalar_value().int_value())
	if _ := o.get('on') {
		return tfail(table_e_option, verb, 'on: names the time column of a duration size; a count size reads no time')
	}
	for g in table_groups(verb, rows, table_window_spec(o)!)! {
		for k, i in g {
			if k + 1 < n {
				vals.set(i, cx.mk_null())
				continue
			}
			mut cells := []cx.Node{}
			for j in k + 1 - n .. k + 1 {
				if v := rows[g[j]].get(col) {
					cells << v
				}
			}
			vals.set(i, table_agg(cells, agg, skip, mut env))
		}
	}
	return table_put_column(args, rows, as_, vals)
}

fn table_expanding(args []cx.Node, mut env MatchEnv) !cx.Node {
	verb := 'expanding'
	o := table_opts(verb, args[2], ['agg', 'as', 'partition', 'order', 'descending', 'nulls'])!
	rows := table_rows(verb, args[0])!
	col := table_column_arg(verb, args[1])!
	agg := o.agg_of('agg', true)!
	skip := o.skip_nulls()!
	as_ := table_as(o, rows)!
	mut vals := tcol(rows.len)
	for g in table_groups(verb, rows, table_window_spec(o)!)! {
		mut cells := []cx.Node{}
		for i in g {
			if v := rows[i].get(col) {
				cells << v
			}
			vals.set(i, table_agg(cells.clone(), agg, skip, mut env))
		}
	}
	return table_put_column(args, rows, as_, vals)
}

fn table_rank(args []cx.Node) !cx.Node {
	verb := 'rank'
	o := table_opts(verb, args[1], ['order', 'method', 'as', 'partition', 'descending'])!
	if r := table_rank_columns(args, o) {
		return r
	}
	rows := table_rows(verb, args[0])!
	order := o.cols_of('order')!
	if order.len == 0 {
		return tfail(table_e_option, verb, 'order: is required')
	}
	method := o.atom_of('method', ['ordinal', 'min', 'dense'], 'ordinal')!
	as_ := table_as(o, rows)!
	w0 := table_window_spec(o)!
	w := TWindowSpec{
		...w0
		order: order
	}
	mut vals := tcol(rows.len)
	for g in table_groups(verb, rows, w)! {
		mut rank := 0
		mut dense := 0
		for k, i in g {
			eq := k > 0 && table_ties(rows, order, g[k - 1], i)
			if !eq {
				rank = k + 1
				dense++
			}
			pos := match method {
				'min' { rank }
				'dense' { dense }
				else { k + 1 }
			}
			vals.set(i, cx.mk_int(i64(pos)))
		}
	}
	return table_put_column(args, rows, as_, vals)
}

// table_ties reports whether two rows hold equal values in every order column.
fn table_ties(rows []TRow, order []string, a int, b int) bool {
	for col in order {
		va := rows[a].get(col) or { cx.mk_null() }
		vb := rows[b].get(col) or { cx.mk_null() }
		if sort_value_cmp(va, vb) != 0 {
			return false
		}
	}
	return true
}

fn table_shift(args []cx.Node, lead bool) !cx.Node {
	verb := if lead { 'lead' } else { 'lag' }
	o := table_opts(verb, if args.len > 2 { args[2] } else { cx.mk_map([]cx.MapEntry{}) },
		['n', 'default', 'as', 'partition', 'order', 'descending'])!
	rows := table_rows(verb, args[0])!
	col := table_column_arg(verb, args[1])!
	n := int(o.int_of('n', 1, 0)!)
	def := o.get('default') or { cx.mk_null() }
	as_ := table_as(o, rows)!
	mut vals := tcol(rows.len)
	for g in table_groups(verb, rows, table_window_spec(o)!)! {
		for k, i in g {
			j := if lead { k + n } else { k - n }
			if j < 0 || j >= g.len {
				vals.set(i, def)
				continue
			}
			if v := rows[g[j]].get(col) {
				vals.set(i, v)
			}
		}
	}
	return table_put_column(args, rows, as_, vals)
}

// ── §4 window over a shaped record list's columns (cx-core-code#166) ─────

// TWin is a window verb's partitions read from a shaped record list's columns (table.md §2.2): the
// rows of partition p, in the partition's order, are at[offs[p] .. offs[p + 1]], each written as its
// chunk << 16 | its row in the chunk (a chunk holds at most chunk_rows_max = 65,536 rows).
struct TWin {
	ng   int
	offs []int
	at   []i32
}

// TWinKey is a row's order key beside the row (TWin.at's form), the pair a partition's sort moves.
struct TWinKey {
	k u64
	a i32
}

// table_win_int_col reports whether a partition column reads an int in every row: no absent, no null.
fn table_win_int_col(c &cx.Column) bool {
	return c.kind() == .integer && c.scalar_type() == .int_type && c.absent_count() == 0
		&& c.null_count() == 0
}

// table_win_part_kind answers 0 for a partition column of ints and 1 for one of strings (plain or
// dictionary text), each present and not null in every row; -1 for any other column. Two cells of
// one such column are one partition exactly when they hold the same int or the same text, as the
// language's key identity reads them (table_identity).
fn table_win_part_kind(c &cx.Column) int {
	if table_win_int_col(c) {
		return 0
	}
	if c.kind() in [.utf8, .dict] && c.scalar_type() == .string_type && c.absent_count() == 0
		&& c.null_count() == 0 {
		return 1
	}
	return -1
}

// table_win_order_kind answers 1 for an order column of floats and 0 for one of ints, each present
// and not null in every row; -1 for any other column.
fn table_win_order_kind(c &cx.Column) int {
	if c.absent_count() != 0 || c.null_count() != 0 {
		return -1
	}
	if c.kind() == .float64 && c.scalar_type() == .float_type {
		return 1
	}
	return if table_win_int_col(c) { 0 } else { -1 }
}

// table_win_key is a cell's order key: two cells compare as their keys compare, as the language's
// value order compares them (sort_float_cmp: IEEE order, -0.0 = 0.0, NaN after every other float
// and equal to NaN), and descending reverses it.
@[inline]
fn table_win_key(c &cx.Column, i int, ofloat bool, desc bool) u64 {
	mut k := u64(0)
	if ofloat {
		x := c.float_value(i)
		k = if math.is_nan(x) {
			~u64(0)
		} else if x == 0.0 {
			u64(1) << 63
		} else {
			b := math.f64_bits(x)
			if b >> 63 == 1 { ~b } else { b | (u64(1) << 63) }
		}
	} else {
		k = u64(c.int_value(i)) ^ (u64(1) << 63)
	}
	return if desc { ~k } else { k }
}

// table_win_columns reads a window's partitions from a shaped record list's columns: at most one
// partition column of ints or of strings (none: the table is one partition) and at most one order column of ints
// or floats (none: table order), each present and not null in every row. Partitions are numbered
// in first-appearance order and each holds its rows in table order; with an order column each
// partition is then sorted by it, ties kept in table order (a stable sort), as table_groups orders
// them. With rank_method >= 0 (0 ordinal, 1 min, 2 dense) the sort also writes each row's rank
// into ranks (one array a chunk, written through their buffers). none outside that reading.
fn table_win_columns(l &cx.ShapedRecordList, keys []string, w TWindowSpec, rank_method int, ranks []&i64) ?TWin {
	if w.part.len > 1 || w.order.len > 1 || l.chunks.len >= 32768 {
		return none
	}
	jp := if w.part.len == 1 { keys.index(w.part[0]) } else { -1 }
	jo := if w.order.len == 1 { keys.index(w.order[0]) } else { -1 }
	if (w.part.len == 1 && jp < 0) || (w.order.len == 1 && jo < 0) {
		return none
	}
	mut ok_ := -1
	mut pk := -1
	for ch in l.chunks {
		if ch.rows == 0 {
			continue
		}
		if ch.rows > cx.chunk_rows_max {
			return none
		}
		if jp >= 0 {
			k := table_win_part_kind(ch.col(jp))
			if k < 0 || (pk >= 0 && k != pk) {
				return none
			}
			pk = k
		}
		if jo >= 0 {
			k := table_win_order_kind(ch.col(jo))
			if k < 0 || (ok_ >= 0 && k != ok_) {
				return none
			}
			ok_ = k
		}
	}
	n := l.len()
	mut ng := 1
	mut gid := []i32{}
	if jp >= 0 && pk == 1 {
		// each row's partition number, in first-appearance order, by its text: a dictionary column's
		// indices numbered once per dictionary (table_pivot_columns' numbering of its column values)
		gid = []i32{len: n}
		pg := unsafe { &i32(gid.data) }
		mut tmap := map[string]int{}
		mut remap := []int{}
		mut rdict := voidptr(unsafe { nil })
		ng = 0
		for k, ch in l.chunks {
			c := ch.col(jp)
			base := l.starts[k]
			is_dict := c.kind() == .dict
			mut d := &cx.Column(unsafe { nil })
			if is_dict {
				d = c.dictionary() or { return none }
				if voidptr(d) != rdict {
					rdict = voidptr(d)
					remap = []int{len: d.len(), init: -1}
				}
			}
			for i in 0 .. ch.rows {
				mut g := 0
				if is_dict {
					ix := c.dict_index(i)
					g = remap[ix]
					if g < 0 {
						t := d.text_at(ix)
						g = tmap[t] or { -1 }
						if g < 0 {
							g = ng
							ng++
							tmap[t.clone()] = g
						}
						remap[ix] = g
					}
				} else {
					t := c.text_at(i)
					g = tmap[t] or { -1 }
					if g < 0 {
						g = ng
						ng++
						tmap[t.clone()] = g
					}
				}
				unsafe {
					pg[base + i] = i32(g)
				}
			}
		}
	} else if jp >= 0 {
		// each row's partition number, in first-appearance order: a slot table over the ints' range
		// where it is small, else a map (table_pivot_columns' numbering)
		mut lo := i64(0)
		mut hi := i64(0)
		mut seen := false
		for ch in l.chunks {
			c := ch.col(jp)
			for i in 0 .. ch.rows {
				x := c.int_value(i)
				if !seen || x < lo {
					lo = x
				}
				if !seen || x > hi {
					hi = x
				}
				seen = true
			}
		}
		use_slots := seen && u64(hi - lo) < u64(4 * n + 1024) && u64(hi - lo) < u64(1) << 24
		mut slot := []i32{len: if use_slots { int(hi - lo) + 1 } else { 0 }, init: -1}
		mut gmap := map[i64]int{}
		gid = []i32{len: n}
		pslot := unsafe { &i32(slot.data) }
		pg := unsafe { &i32(gid.data) }
		ng = 0
		for k, ch in l.chunks {
			c := ch.col(jp)
			base := l.starts[k]
			for i in 0 .. ch.rows {
				x := c.int_value(i)
				mut g := 0
				if use_slots {
					g = int(unsafe { pslot[int(x - lo)] })
					if g < 0 {
						g = ng
						ng++
						unsafe {
							pslot[int(x - lo)] = i32(g)
						}
					}
				} else {
					g = gmap[x] or { -1 }
					if g < 0 {
						g = ng
						ng++
						gmap[x] = g
					}
				}
				unsafe {
					pg[base + i] = i32(g)
				}
			}
		}
	}
	// the rows of each partition in table order: a counting sort by partition number
	mut offs := []int{len: ng + 1}
	mut at := []i32{len: n}
	pat := unsafe { &i32(at.data) }
	if jp >= 0 {
		pg := unsafe { &i32(gid.data) }
		for r in 0 .. n {
			offs[int(unsafe { pg[r] }) + 1]++
		}
		for p in 0 .. ng {
			offs[p + 1] += offs[p]
		}
		mut cur := offs[..ng].clone()
		for k, ch in l.chunks {
			base := l.starts[k]
			for i in 0 .. ch.rows {
				g := int(unsafe { pg[base + i] })
				unsafe {
					pat[cur[g]] = i32(k << 16 | i)
				}
				cur[g]++
			}
		}
	} else {
		offs[1] = n
		mut r := 0
		for k, ch in l.chunks {
			for i in 0 .. ch.rows {
				unsafe {
					pat[r] = i32(k << 16 | i)
				}
				r++
			}
		}
	}
	unsafe { gid.free() }
	win := TWin{
		ng:   ng
		offs: offs
		at:   at
	}
	if jo >= 0 {
		// each partition sorted by its order key on the workers, a worker a run of partitions of
		// about an nth of the rows; a partition is sorted and ranked on one worker
		t := table_win_workers(l, ng)
		if t <= 1 {
			table_win_sort_part(l, jo, ok_ == 1, w.desc, win, 0, ng, rank_method, ranks)
		} else {
			cuts := table_win_cuts(win, t)
			mut ths := []thread{cap: t}
			for x in 0 .. t {
				ths << spawn table_win_sort_part(l, jo, ok_ == 1, w.desc, win, cuts[x], cuts[x + 1],
					rank_method, ranks)
			}
			ths.wait()
		}
	} else if rank_method >= 0 {
		return none // rank reads an order
	}
	return win
}

// table_win_workers is the worker count of a window kernel over ng partitions.
fn table_win_workers(l &cx.ShapedRecordList, ng int) int {
	if l.len() < cx.chunk_rows_max {
		return 1
	}
	t := fused_workers(l.chunks.len)
	return if t > ng { ng } else { t }
}

// table_win_cuts splits the partitions into t runs of about an nth of the rows each: run x is the
// partitions cuts[x] .. cuts[x + 1].
fn table_win_cuts(win TWin, t int) []int {
	n := win.offs[win.ng]
	mut cuts := []int{len: t + 1}
	mut p := 0
	for x in 1 .. t {
		want := i64(n) * i64(x) / i64(t)
		for p < win.ng && i64(win.offs[p]) < want {
			p++
		}
		cuts[x] = p
	}
	cuts[t] = win.ng
	return cuts
}

// table_win_sort_part sorts the rows of partitions p_lo .. p_hi by their order key (column jo),
// ties in table order — a merge sort, stable — and with rank_method >= 0 writes each row's rank in
// its partition (table.md §4.3) into ranks.
fn table_win_sort_part(l &cx.ShapedRecordList, jo int, ofloat bool, desc bool, win TWin, p_lo int, p_hi int,
	rank_method int, ranks []&i64) {
	mut big := 0
	for p in p_lo .. p_hi {
		m := win.offs[p + 1] - win.offs[p]
		if m > big {
			big = m
		}
	}
	mut buf := []TWinKey{len: big}
	mut tmp := []TWinKey{len: big}
	pat := unsafe { &i32(win.at.data) }
	cols := l.chunks.map(it.col(jo))
	for p in p_lo .. p_hi {
		s := win.offs[p]
		m := win.offs[p + 1] - s
		for j in 0 .. m {
			a := unsafe { pat[s + j] }
			buf[j] = TWinKey{
				k: table_win_key(cols[int(a) >> 16], int(a) & 0xffff, ofloat, desc)
				a: a
			}
		}
		table_win_merge_sort(mut buf, mut tmp, m)
		mut rank := 0
		mut dense := 0
		for j in 0 .. m {
			a := buf[j].a
			unsafe {
				pat[s + j] = a
			}
			if rank_method >= 0 {
				if j == 0 || buf[j].k != buf[j - 1].k {
					rank = j + 1
					dense++
				}
				pos := match rank_method {
					1 { rank }
					2 { dense }
					else { j + 1 }
				}
				unsafe {
					ranks[int(a) >> 16][int(a) & 0xffff] = i64(pos)
				}
			}
		}
	}
}

// table_win_merge_sort sorts buf[0 .. m] by key, ties kept in their order (runs of 16 sorted by
// insertion, then a bottom-up merge between buf and tmp).
fn table_win_merge_sort(mut buf []TWinKey, mut tmp []TWinKey, m int) {
	pb := unsafe { &TWinKey(buf.data) }
	pt := unsafe { &TWinKey(tmp.data) }
	for lo := 0; lo < m; lo += 16 {
		hi := if lo + 16 < m { lo + 16 } else { m }
		for i in lo + 1 .. hi {
			x := unsafe { pb[i] }
			mut j := i
			for j > lo && unsafe { pb[j - 1].k } > x.k {
				unsafe {
					pb[j] = pb[j - 1]
				}
				j--
			}
			unsafe {
				pb[j] = x
			}
		}
	}
	mut src := unsafe { pb }
	mut dst := unsafe { pt }
	mut in_tmp := false
	mut width := 16
	for width < m {
		for lo := 0; lo < m; lo += 2 * width {
			mid := if lo + width < m { lo + width } else { m }
			hi := if lo + 2 * width < m { lo + 2 * width } else { m }
			mut i := lo
			mut j := mid
			mut o := lo
			unsafe {
				for i < mid && j < hi {
					if src[j].k < src[i].k {
						dst[o] = src[j]
						j++
					} else {
						dst[o] = src[i]
						i++
					}
					o++
				}
				for i < mid {
					dst[o] = src[i]
					i++
					o++
				}
				for j < hi {
					dst[o] = src[j]
					j++
					o++
				}
			}
		}
		src, dst = dst, src
		in_tmp = !in_tmp
		width *= 2
	}
	if in_tmp {
		unsafe { vmemcpy(pb, pt, m * int(sizeof(TWinKey))) }
	}
}

// table_win_roll_part writes the count-size rolling window's answer (table.md §4.1) for partitions
// p_lo .. p_hi: a row with fewer than n rows in its window is null (valid false), any other the
// window's :mean (op 0: the float cells summed in row order, over n), :sum (op 1: summed in row
// order; int cells in checked int arithmetic) or :count (op 2: n) of column jv — the values
// $math:mean, $sum and $count answer over the window's cells. outs (float answers), iouts (int
// answers) and valid are one array a chunk, written through their buffers. It answers false when
// an int sum leaves the int range (the records answer it).
fn table_win_roll_part(l &cx.ShapedRecordList, jv int, vint bool, n int, op int, win TWin, p_lo int, p_hi int,
	outs []&f64, iouts []&i64, valid []&bool) bool {
	pat := unsafe { &i32(win.at.data) }
	cols := l.chunks.map(it.col(jv))
	mut big := 0
	for p in p_lo .. p_hi {
		m := win.offs[p + 1] - win.offs[p]
		if m > big {
			big = m
		}
	}
	mut buf := []f64{len: if op == 2 || vint { 0 } else { big }}
	mut ibuf := []i64{len: if op != 2 && vint { big } else { 0 }}
	pb := unsafe { &f64(buf.data) }
	pi := unsafe { &i64(ibuf.data) }
	for p in p_lo .. p_hi {
		s := win.offs[p]
		m := win.offs[p + 1] - s
		if op != 2 {
			for j in 0 .. m {
				a := int(unsafe { pat[s + j] })
				c := cols[a >> 16]
				unsafe {
					if vint {
						pi[j] = c.int_value(a & 0xffff)
					} else {
						pb[j] = c.float_value(a & 0xffff)
					}
				}
			}
		}
		for j in 0 .. m {
			a := int(unsafe { pat[s + j] })
			c := a >> 16
			i := a & 0xffff
			if j + 1 < n {
				unsafe {
					valid[c][i] = false
				}
				continue
			}
			if op == 2 {
				unsafe {
					iouts[c][i] = i64(n)
				}
				continue
			}
			if vint {
				mut x := i64(0)
				for q in j + 1 - n .. j + 1 {
					x = checked_add_i64(x, unsafe { pi[q] }) or { return false }
				}
				unsafe {
					iouts[c][i] = x
				}
				continue
			}
			mut x := 0.0
			for q in j + 1 - n .. j + 1 {
				x += unsafe { pb[q] }
			}
			unsafe {
				outs[c][i] = if op == 0 { x / f64(n) } else { x }
			}
		}
	}
	return true
}

// table_rolling_columns is a count-size rolling window over a shaped record list read from its
// columns (cx-core-code#166, table.md §4.1): the partitions and their order from table_win_columns,
// each row's window the row and the n - 1 rows before it in its partition, and the answer each
// source chunk's columns with the `as:` column added after them — no record built, no node per
// cell. It answers what table_rolling answers over the records; none when the options or the list
// are outside that reading (a duration size, an aggregate other than :mean, :sum and :count, a
// column that is not floats or ints present and not null in every row, :mean of ints, `as:` a
// column the records have, see table_win_columns), and table_rolling reads the records.
fn table_rolling_columns(args []cx.Node, o TOpts) ?cx.Node {
	if !table_shaped_records(args[0]) {
		return none
	}
	m := meta_unwrap(args[0])
	l := m.shaped_record_list() or { return none }
	keys := table_record_keys(l)?
	col := table_column_arg(o.verb, args[1]) or { return none }
	agg := o.agg_of('agg', true) or { return none }
	_ := o.skip_nulls() or { return none }
	as_ := o.required_str('as') or { return none }
	size := o.get('size') or { return none }
	sm := meta_unwrap(size)
	if !(sm.is_scalar_node() && sm.scalar_kind() == .int_type && sm.scalar_value().int_value() >= 1
		&& sm.scalar_value().int_value() <= i64(1073741824)) {
		return none
	}
	if _ := o.get('on') {
		return none
	}
	w := table_window_spec(o) or { return none }
	am := meta_unwrap(agg)
	if !am.is_scalar_node() {
		return none
	}
	op := match cx.scalar_value_str_public(am.scalar_value()) {
		'mean' { 0 }
		'sum' { 1 }
		'count' { 2 }
		else { return none }
	}
	jv := keys.index(col)
	if jv < 0 || as_ in keys {
		return none
	}
	mut vk := -1
	for ch in l.chunks {
		if ch.rows == 0 {
			continue
		}
		k := table_win_order_kind(ch.col(jv))
		if k < 0 || (vk >= 0 && k != vk) {
			return none
		}
		vk = k
	}
	vint := vk == 0
	if vint && op == 0 {
		return none
	}
	win := table_win_columns(l, keys, w, -1, []&i64{})?
	n := int(sm.scalar_value().int_value())
	iout := op == 2 || vint
	mut fcols := []&cx.Column{}
	mut icols := [][]i64{}
	mut outs := []&f64{}
	mut iouts := []&i64{}
	mut valids := [][]bool{}
	mut pvalid := []&bool{}
	zero := []f64{len: if iout { 0 } else { cx.chunk_rows_max }}
	for ch in l.chunks {
		valids << []bool{len: ch.rows, init: true}
		pvalid << unsafe { &bool(valids[valids.len - 1].data) }
		if iout {
			icols << []i64{len: ch.rows}
			iouts << unsafe { &i64(icols[icols.len - 1].data) }
		} else {
			c := cx.column_of_floats(zero[..ch.rows])
			fcols << c
			outs << unsafe { &f64(c.values_ptr()) }
		}
	}
	t := table_win_workers(l, win.ng)
	if t <= 1 {
		if !table_win_roll_part(l, jv, vint, n, op, win, 0, win.ng, outs, iouts, pvalid) {
			return none
		}
	} else {
		cuts := table_win_cuts(win, t)
		mut ths := []thread bool{cap: t}
		for x in 0 .. t {
			ths << spawn table_win_roll_part(l, jv, vint, n, op, win, cuts[x], cuts[x + 1], outs,
				iouts, pvalid)
		}
		for ok in ths.wait() {
			if !ok {
				return none
			}
		}
	}
	mut out := []&cx.Column{cap: l.chunks.len}
	for k, _ in l.chunks {
		c := if iout { cx.column_of_ints(icols[k]) } else { fcols[k] }
		out << cx.column_with_nulls(c, valids[k])
	}
	return table_win_answer(m, l, keys, as_, out)
}

// table_win_answer is the window verb's answer: each source chunk's columns, the `as:` column added
// after them (table.md §4: a record gains the column after its own keys), in the table's kind.
fn table_win_answer(m cx.Node, l &cx.ShapedRecordList, keys []string, as_ string, out []&cx.Column) ?cx.Node {
	mut names := keys.clone()
	names << as_
	mut chunks := []&cx.Chunk{cap: l.chunks.len}
	for k, ch in l.chunks {
		mut cols := []&cx.Column{cap: names.len}
		for j in 0 .. keys.len {
			cols << ch.col(j)
		}
		cols << out[k]
		chunks << cx.chunk_over(names, cols, ch.rows)?
	}
	g_table_column_runs++
	// the answer's kind is the table's, read from the head name (table_drop_missing_columns)
	name := if m.element_head().name == arr_marker_name { arr_marker_name } else { seq_marker_name }
	return cx.mk_shaped_record_list(name, cx.list_of_chunks(chunks))
}

// table_rank_columns is rank over a shaped record list read from its columns (cx-core-code#166,
// table.md §4.3): each partition sorted by its order column on the workers (table_win_columns),
// each row's rank written as it is placed, and the answer each source chunk's columns with the
// `as:` int column added — no record built, no node per cell. It answers what table_rank answers
// over the records; none when the options or the list are outside that reading (more than one order
// or partition column, `as:` a column the records have, see table_win_columns), and table_rank
// reads the records.
fn table_rank_columns(args []cx.Node, o TOpts) ?cx.Node {
	if !table_shaped_records(args[0]) {
		return none
	}
	m := meta_unwrap(args[0])
	l := m.shaped_record_list() or { return none }
	keys := table_record_keys(l)?
	order := o.cols_of('order') or { return none }
	if order.len != 1 {
		return none
	}
	method := o.atom_of('method', ['ordinal', 'min', 'dense'], 'ordinal') or { return none }
	as_ := o.required_str('as') or { return none }
	w0 := table_window_spec(o) or { return none }
	if as_ in keys {
		return none
	}
	w := TWindowSpec{
		...w0
		order: order
	}
	rm := match method {
		'min' { 1 }
		'dense' { 2 }
		else { 0 }
	}
	mut rk := [][]i64{}
	mut pr := []&i64{}
	for ch in l.chunks {
		rk << []i64{len: ch.rows}
		pr << unsafe { &i64(rk[rk.len - 1].data) }
	}
	table_win_columns(l, keys, w, rm, pr)?
	return table_win_answer(m, l, keys, as_, rk.map(cx.column_of_ints(it)))
}

// ── §5 resample and the as-of join ──────────────────────────────────────

struct TBucket {
	start cx.Node
	key   i64
mut:
	rows []int
}

fn table_resample(args []cx.Node, mut env MatchEnv) !cx.Node {
	verb := 'resample'
	o := table_opts(verb, args[1], ['on', 'every', 'agg', 'fill', 'partition', 'nulls'])!
	// a shaped record list's every item is a record, so table_rows answers no refusal: its records
	// are read only when the column kernel does not answer (cx-core-code#167)
	shaped := table_shaped_records(args[0])
	mut rows := if shaped { []TRow{} } else { table_rows(verb, args[0])! }
	on := o.required_str('on')!
	everyv := o.get('every') or { return tfail(table_e_option, verb, 'every: is required (a positive duration)') }
	every := table_duration(everyv) or { return o.bad('every', 'a positive duration') }
	if every <= 0 {
		return o.bad('every', 'a positive duration')
	}
	aggv := o.get('agg') or { return tfail(table_e_option, verb, 'agg: is required (a map from a column to an aggregate)') }
	akeys, avals := similar_map_pairs(meta_unwrap(aggv))
	if !meta_unwrap(aggv).is_map_node() || akeys.len == 0 {
		return o.bad('agg', 'a non-empty map from a column to an aggregate')
	}
	mut aggs := []cx.Node{}
	for k, v in avals {
		aggs << table_check_agg(verb, 'agg: ${akeys[k]}', v)!
	}
	fill := o.atom_of('fill', ['null', 'forward', 'backward', 'interpolate'], '')!
	skip := o.skip_nulls()!
	part := o.cols_of('partition')!
	if shaped {
		if r := table_resample_columns(args[0], on, every, akeys, aggs, fill, part) {
			return r
		}
		rows = table_rows(verb, args[0])!
	}
	groups := table_groups(verb, rows, TWindowSpec{ part: part })!
	mut out := []cx.Node{}
	for g in groups {
		mut buckets := []TBucket{}
		mut at := map[i64]int{}
		for i in g {
			tv := table_need(verb, rows[i], i, on)!
			start, key := table_bucket(verb, tv, every)!
			// read in place: a new key's missed read built an error value (cx-core-code#225)
			b_at := unsafe { &int(at.value_ptr(key)) }
			if !isnil(b_at) {
				b := *b_at
				buckets[b].rows << i
			} else {
				at[key] = buckets.len
				buckets << TBucket{
					start: start
					key:   key
					rows:  [i]
				}
			}
		}
		buckets.sort(a.key < b.key)
		mut series := []TBucket{}
		if fill != '' && buckets.len > 0 {
			mut k := buckets[0].key
			mut bi := 0
			for k <= buckets[buckets.len - 1].key {
				if buckets[bi].key == k {
					series << buckets[bi]
					bi++
				} else {
					series << TBucket{
						start: table_shift_start(buckets[0].start, k - buckets[0].key)!
						key:   k
					}
				}
				k += every
			}
		} else {
			series = buckets.clone()
		}
		// per agg column: its values across the series, then the fill rule
		mut cols := []TCol{}
		for ai, col in akeys {
			mut vs := tcol(series.len)
			for bi, b in series {
				if b.rows.len == 0 {
					continue
				}
				mut cells := []cx.Node{}
				for i in b.rows {
					if v := rows[i].get(col) {
						cells << v
					}
				}
				vs.set(bi, table_agg(cells, aggs[ai], skip, mut env))
			}
			cols << table_fill_series(vs, fill)
		}
		first := rows[g[0]]
		for bi, b in series {
			mut ents := []MapNativeEntry{}
			for pc in part {
				ents << MapNativeEntry{
					kind:  'string'
					image: pc
					value: first.get(pc) or { cx.mk_null() }
				}
			}
			ents << MapNativeEntry{
				kind:  'string'
				image: on
				value: b.start
			}
			for ai, col in akeys {
				ents << MapNativeEntry{
					kind:  'string'
					image: col
					value: cols[ai].vals[bi]
				}
			}
			out << map_native_rebuild(ents)
		}
	}
	return table_answer(args[0], out)
}

// table_shift_start answers a bucket start moved by delta ns (the empty buckets
// of an upsampled series), in the start's own kind and clock.
fn table_shift_start(start cx.Node, delta i64) !cx.Node {
	m := meta_unwrap(start)
	if m.scalar_kind() == .date_type {
		dt := decode_date(m) or { return terr(table_e_time, 'E_TABLE_TIME: a bucket that does not read') }
		res := time_shift_dt(dt, delta, 0) or { return terr(table_e_time, 'E_TABLE_TIME: a bucket outside the time range') }
		return time_date_node(res.date_string())
	}
	dt := decode_datetime(m) or { return terr(table_e_time, 'E_TABLE_TIME: a bucket that does not read') }
	res := time_shift_dt(dt, delta, dt.offset) or { return terr(table_e_time, 'E_TABLE_TIME: a bucket outside the time range') }
	return time_datetime_node(TDateTime{
		...res
		zoneless: dt.zoneless
	}.iso_string())
}

// table_fill_series fills the empty positions of a series by the rule; an
// interpolated position is linear in its index between the nearest numeric
// values (table.md §5.2, §6), and stays empty outside them.
fn table_fill_series(vs TCol, rule string) TCol {
	mut out := TCol{
		vals: vs.vals.clone()
		has:  vs.has.clone()
	}
	n := vs.vals.len
	match rule {
		'null' {
			for i in 0 .. n {
				if !vs.has[i] {
					out.set(i, cx.mk_null())
				}
			}
		}
		'forward' {
			mut last := -1
			for i in 0 .. n {
				if vs.has[i] {
					last = i
				} else if last >= 0 {
					out.set(i, vs.vals[last])
				}
			}
		}
		'backward' {
			mut next := -1
			for i := n - 1; i >= 0; i-- {
				if vs.has[i] {
					next = i
				} else if next >= 0 {
					out.set(i, vs.vals[next])
				}
			}
		}
		'interpolate' {
			for i in 0 .. n {
				if vs.has[i] {
					continue
				}
				mut a := i - 1
				for a >= 0 && !table_is_num(vs, a) {
					a--
				}
				mut b := i + 1
				for b < n && !table_is_num(vs, b) {
					b++
				}
				if a < 0 || b >= n {
					continue
				}
				fa := table_num_of(vs.vals[a]) or { continue }
				fb := table_num_of(vs.vals[b]) or { continue }
				out.set(i, cx.mk_float(fa + (fb - fa) * f64(i - a) / f64(b - a)))
			}
		}
		else {}
	}
	return out
}

fn table_is_num(vs TCol, i int) bool {
	if !vs.has[i] {
		return false
	}
	_ := table_num_of(vs.vals[i]) or { return false }
	return true
}

fn table_num_of(x cx.Node) ?f64 {
	m := meta_unwrap(x)
	if !m.is_scalar_node() {
		return none
	}
	sv := m.scalar_value()
	if sv.is_int() {
		return f64(sv.int_value())
	}
	if sv.is_float() {
		return sv.float_value()
	}
	if m.scalar_kind() == .decimal_type {
		return cx.scalar_value_str_public(sv).f64()
	}
	return none
}

// table_asof_key reads an as-of cell: (time ns | number, is_time).
// TAsofKey is an as-of key: kind 1 a time (ns), 2 a number, 3 a string (table.md §5.3).
struct TAsofKey {
	kind int
	time bool
	ns   i64
	num  f64
	node cx.Node
}

fn table_asof_key(verb string, n cx.Node) !TAsofKey {
	if t := table_instant(n) {
		return TAsofKey{
			kind: 1
			time: true
			ns:   t
			node: n
		}
	}
	if f := table_num_of(n) {
		return TAsofKey{
			kind: 2
			num:  f
			node: n
		}
	}
	m := meta_unwrap(n)
	if m.is_scalar_node() && m.scalar_kind() == .string_type {
		return TAsofKey{
			kind: 3
			node: n
		}
	}
	return tfail(table_e_time, verb, 'on: ${render_node(n)} is neither a date, a datetime, a number nor a string')
}

fn table_asof_cmp(verb string, a TAsofKey, b TAsofKey) !int {
	if a.kind != b.kind {
		return tfail(table_e_time, verb, 'on: ${render_node(a.node)} and ${render_node(b.node)} do not order — two times, two numbers or two strings')
	}
	if a.time {
		return if a.ns < b.ns { -1 } else if a.ns > b.ns { 1 } else { 0 }
	}
	c := sort_value_cmp(a.node, b.node)
	return c
}

fn table_asof_join(args []cx.Node) !cx.Node {
	verb := 'asof-join'
	o := table_opts(verb, args[2], ['on', 'by', 'tolerance', 'suffix'])!
	if r := table_asof_columns(args, o) {
		return r
	}
	left := table_rows(verb, args[0])!
	right := table_rows(verb, args[1])!
	onv := o.get('on') or { return tfail(table_e_option, verb, 'on: is required') }
	mut lon := ''
	mut ron := ''
	onm := meta_unwrap(onv)
	if onm.is_map_node() {
		lo := TOpts{
			verb: verb
			opts: onm
		}
		lon = lo.required_str('left')!
		ron = lo.required_str('right')!
	} else {
		lon = o.required_str('on')!
		ron = lon
	}
	by := o.cols_of('by')!
	suffix := o.str_of('suffix', '_right')!
	mut tol := cx.mk_null()
	mut has_tol := false
	mut tol_kind := 0
	if tv := o.get('tolerance') {
		tol = tv
		has_tol = true
		if d := table_duration(tv) {
			if d < 0 {
				return o.bad('tolerance', 'a non-negative duration or number')
			}
			tol_kind = 1
		} else if f := table_num_of(tv) {
			if f < 0 {
				return o.bad('tolerance', 'a non-negative duration or number')
			}
			tol_kind = 2
		} else {
			return o.bad('tolerance', 'a non-negative duration (time keys) or number (number keys)')
		}
	}
	// the right side by `by:` identity, each group ordered by on (stable)
	mut groups := map[string][]int{}
	mut rkeys := []TAsofKey{cap: right.len}
	for i, r in right {
		mut key := ''
		for c in by {
			key += table_identity(table_need(verb, r, i, c)!) + '\x00'
		}
		rkeys << table_asof_key(verb, table_need(verb, r, i, ron)!)!
		// read in place: a new key's missed read built an error value (cx-core-code#225)
		gl_at := unsafe { &[]int(groups.value_ptr(key)) }
		mut gl := if isnil(gl_at) { []int{} } else { *gl_at }
		gl << i
		groups[key] = gl
	}
	for key, g in groups {
		for j in g {
			if rkeys[j].kind != rkeys[g[0]].kind {
				return tfail(table_e_time, verb, 'on: ${render_node(rkeys[g[0]].node)} and ${render_node(rkeys[j].node)} do not order — two times, or two numbers')
			}
		}
		mut s := g.clone()
		// the comparing closure is released after the sort (fn_release, cx-core-code#330)
		s_cmp := fn [rkeys] (a &int, b &int) int {
			ka := rkeys[*a]
			kb := rkeys[*b]
			c := if ka.time {
				if ka.ns < kb.ns { -1 } else if ka.ns > kb.ns { 1 } else { 0 }
			} else {
				sort_value_cmp(ka.node, kb.node)
			}
			return if c != 0 { c } else if *a < *b { -1 } else { 1 }
		}
		s.sort_with_compare(s_cmp)
		fn_release(voidptr(s_cmp))
		groups[key] = s
	}
	mut out := []cx.Node{cap: left.len}
	for i, l in left {
		mut key := ''
		for c in by {
			key += table_identity(table_need(verb, l, i, c)!) + '\x00'
		}
		lk := table_asof_key(verb, table_need(verb, l, i, lon)!)!
		if has_tol && lk.kind != tol_kind {
			return o.bad('tolerance', if lk.kind == 1 {
				'a duration for time keys'
			} else if lk.kind == 2 {
				'a number for number keys'
			} else {
				'absent for string keys'
			})
		}
		// read in place: a new key's missed read built an error value (cx-core-code#225)
		g_at := unsafe { &[]int(groups.value_ptr(key)) }
		g := if isnil(g_at) { []int{} } else { *g_at }
		// the group is ordered by on, stably: the match is the last row at or before lk, found by
		// halving (cx-core-code#167), where walking the group from its start for every left row
		// made the join quadratic in a group's rows. The group's first key is compared first, as
		// the walk did, so keys that do not order refuse naming the same two cells.
		mut best := -1
		if g.len > 0 {
			table_asof_cmp(verb, rkeys[g[0]], lk)!
			mut lo := 0
			mut hi := g.len
			for lo < hi {
				mid := (lo + hi) / 2
				if table_asof_cmp(verb, rkeys[g[mid]], lk)! <= 0 {
					lo = mid + 1
				} else {
					hi = mid
				}
			}
			if lo > 0 {
				best = g[lo - 1]
			}
		}
		if best >= 0 && has_tol && !table_within(verb, o, lk, rkeys[best], tol)! {
			best = -1
		}
		if best < 0 {
			out << l.node
			continue
		}
		mut ents := l.ents.clone()
		for e in right[best].ents {
			if e.kind == 'string' && (e.image == ron || e.image in by) {
				continue
			}
			mut name := e.image
			if e.kind == 'string' && l.has(e.image) {
				name = e.image + suffix
			}
			ents << MapNativeEntry{
				...e
				image: name
			}
		}
		out << map_native_rebuild(ents)
	}
	return table_answer(args[0], out)
}

// ── §5.3 the as-of join over shaped record lists' columns (cx-core-code#167) ──

// TAsofCols is the right side of an as-of join read from its columns: the rows of by-group p, in
// on: order (stable), at pos offs[p] .. offs[p + 1], each with its instant ns[pos] and its record
// index row[pos]; gint / gtext number the groups by their by: cell (an int or a string), or, for
// ints of a span at most a few times the row count, slot[x - smin] is group + 1 (0: no group).
struct TAsofCols {
mut:
	offs  []int
	ns    []i64
	row   []int
	gint  map[i64]int
	gtext map[string]int
	slot  []int
	smin  i64
	smax  i64
}

// group is the right group of a by: int x; -1 when the right has none.
@[inline]
fn (r &TAsofCols) group(x i64) int {
	if r.slot.len > 0 {
		return if x >= r.smin && x <= r.smax { r.slot[x - r.smin] - 1 } else { -1 }
	}
	return r.gint[x] or { -1 }
}

// table_asof_instants writes the instant of each row of chunks k_lo .. k_hi's on: column at the
// row's index in out; false when a cell does not read as a datetime.
fn table_asof_instants(l &cx.ShapedRecordList, jo int, out &i64, k_lo int, k_hi int) bool {
	for k in k_lo .. k_hi {
		ch := l.chunks[k]
		co := ch.col(jo)
		base := l.starts[k]
		mut nf := 0
		for i in 0 .. ch.rows {
			t := table_text_at(co, i)
			mut v, ok := table_iso_instant(t)
			if ok {
				nf++
			} else {
				v = table_text_general(t) or { return false }
			}
			unsafe {
				out[base + i] = v
			}
		}
		g_table_iso_fast += u64(nf)
	}
	return true
}

// table_text_at is row i's text in a utf8 column or a dictionary column (a view, no copy).
@[inline]
fn table_text_at(c &cx.Column, i int) string {
	if c.kind() == .dict {
		d := c.dictionary() or { return '' }
		return d.text_at(c.dict_index(i))
	}
	return c.text_at(i)
}

// table_text_instant is the instant of a datetime's text as table_instant reads it: the text as
// decode_datetime parses it (a datetime, else a date); none when it does not parse. The canonical
// form is read in place (table_iso_instant).
fn table_text_instant(t string) ?i64 {
	v, ok := table_iso_instant(t)
	if ok {
		g_table_iso_fast++
		return v
	}
	return table_text_general(t)
}

// table_text_general is the general parse of a datetime's text: a datetime, else a date.
fn table_text_general(t string) ?i64 {
	if dt := parse_datetime_iso(t) {
		return dt.instant_ns()
	}
	d := parse_date_iso(t) or { return none }
	return d.instant_ns()
}

// table_two is the two decimal digits at p[i], p[i + 1] as a number, or -1.
@[inline]
fn table_two(p &u8, i int) int {
	a := unsafe { u32(p[i]) } - 48
	b := unsafe { u32(p[i + 1]) } - 48
	return if a > 9 || b > 9 { -1 } else { int(a * 10 + b) }
}

// table_iso_instant reads the canonical text a datetime column holds, YYYY-MM-DDTHH:MM:SSZ (20
// bytes: four-digit year, `T`, whole seconds, `Z`), in place: true and the instant
// parse_datetime_iso answers for it — the same fields under the same rules (valid_date,
// valid_time_of_day), through the same TDateTime.instant_ns. false for any other text, and for a
// text of that form the rules refuse: the general parse decides those (cx-core-code#310: the
// as-of join read every row's instant through the general parse, two thirds of its worker time).
@[inline]
fn table_iso_instant(t string) (i64, bool) {
	if t.len != 20 {
		return 0, false
	}
	p := t.str
	unsafe {
		if p[4] != `-` || p[7] != `-` || p[10] != `T` || p[13] != `:` || p[16] != `:` || p[19] != `Z` {
			return 0, false
		}
	}
	y1 := table_two(p, 0)
	y2 := table_two(p, 2)
	mo := table_two(p, 5)
	d := table_two(p, 8)
	h := table_two(p, 11)
	mi := table_two(p, 14)
	sc := table_two(p, 17)
	if y1 < 0 || y2 < 0 || mo < 0 || d < 0 || h < 0 || mi < 0 || sc < 0 {
		return 0, false
	}
	year := i64(y1 * 100 + y2)
	if !valid_date(year, mo, d) || !valid_time_of_day(h, mi, sc) {
		return 0, false
	}
	return TDateTime{
		year:   year
		month:  mo
		day:    d
		hour:   h
		minute: mi
		second: sc
	}.instant_ns(), true
}

// table_asof_time_col reports whether an on: column holds a datetime in every row (text read as a
// datetime, present and not null).
fn table_asof_time_col(c &cx.Column) bool {
	return c.kind() in [.utf8, .dict] && c.scalar_type() == .datetime_type && c.absent_count() == 0
		&& c.null_count() == 0
}

// table_asof_columns is the as-of join of two shaped record lists read from their columns
// (cx-core-code#167, table.md §5.3): the right rows grouped by their by: cell (at most one by:
// column, of ints or of strings) and ordered within each group by their on: instant, stably; each
// left row's match found by halving its group on its own instant (the last right row at or before
// it) on the workers, a run of left chunks each; and the answer each left chunk's columns followed
// by the match's columns other than on: and by:, gathered at the matched rows, absent where a row
// has no match, a name the left has written with suffix: — no record built, no node per cell. It
// answers what table_asof_join answers over the records; none outside that reading (on: columns
// that are not datetimes in every row, a tolerance:, more than one by: column or one of another
// kind, a name the suffix does not make unique, an empty right side), and table_asof_join reads the
// records.
fn table_asof_columns(args []cx.Node, o TOpts) ?cx.Node {
	if !table_shaped_records(args[0]) || !table_shaped_records(args[1]) {
		return none
	}
	ml := meta_unwrap(args[0])
	mr := meta_unwrap(args[1])
	ll := ml.shaped_record_list() or { return none }
	rl := mr.shaped_record_list() or { return none }
	lkeys := table_record_keys(ll)?
	rkeys := table_record_keys(rl)?
	if _ := o.get('tolerance') {
		return none
	}
	onv := o.get('on') or { return none }
	mut lon := ''
	mut ron := ''
	onm := meta_unwrap(onv)
	if onm.is_map_node() {
		lo := TOpts{
			verb: o.verb
			opts: onm
		}
		lon = lo.required_str('left') or { return none }
		ron = lo.required_str('right') or { return none }
	} else {
		lon = o.required_str('on') or { return none }
		ron = lon
	}
	by := o.cols_of('by') or { return none }
	suffix := o.str_of('suffix', '_right') or { return none }
	if by.len > 1 || rl.len() == 0 {
		return none
	}
	jlo := lkeys.index(lon)
	jro := rkeys.index(ron)
	jlb := if by.len == 1 { lkeys.index(by[0]) } else { -1 }
	jrb := if by.len == 1 { rkeys.index(by[0]) } else { -1 }
	if jlo < 0 || jro < 0 || (by.len == 1 && (jlb < 0 || jrb < 0)) {
		return none
	}
	// the by: cells: ints on both sides or strings on both sides
	mut bk := -1
	for side in 0 .. 2 {
		l := if side == 0 { ll } else { rl }
		jo := if side == 0 { jlo } else { jro }
		jb := if side == 0 { jlb } else { jrb }
		for ch in l.chunks {
			if ch.rows == 0 {
				continue
			}
			if !table_asof_time_col(ch.col(jo)) {
				return none
			}
			if jb >= 0 {
				k := table_win_part_kind(ch.col(jb))
				if k < 0 || (bk >= 0 && k != bk) {
					return none
				}
				bk = k
			}
		}
	}
	// the answer's names: the left's keys, then each right column other than on: and by: — a name
	// the left has written with suffix:. A right column some right row lacks, or a left column of
	// a clashing name some left row lacks, is the records' reading (a record's own keys decide).
	mut names := lkeys.clone()
	mut rcols := []int{}
	for j, k in rkeys {
		if j == jro || j == jrb {
			continue
		}
		jl := lkeys.index(k)
		name := if jl >= 0 { k + suffix } else { k }
		if name in names {
			return none
		}
		for ch in rl.chunks {
			if ch.col(j).absent_count() != 0 {
				return none
			}
		}
		if jl >= 0 {
			for ch in ll.chunks {
				if ch.col(jl).absent_count() != 0 {
					return none
				}
			}
		}
		names << name
		rcols << j
	}
	r := table_asof_right(rl, jro, jrb, bk == 1)?
	// each left chunk's matches on the workers, a run of chunks each
	t := fused_workers(ll.chunks.len)
	mut parts := []TAsofPart{}
	if t <= 1 {
		parts << table_asof_match(ll, jlo, jlb, bk == 1, &r, rl, rcols, 0, ll.chunks.len)
	} else {
		mut ths := []thread TAsofPart{cap: t}
		for x in 0 .. t {
			ths << spawn table_asof_match(ll, jlo, jlb, bk == 1, &r, rl, rcols, ll.chunks.len * x / t,
				ll.chunks.len * (x + 1) / t)
		}
		parts = ths.wait()
	}
	mut chunks := []&cx.Chunk{cap: ll.chunks.len}
	mut k := 0
	for pt in parts {
		if pt.bail {
			return none
		}
		for rc in pt.cols {
			ch := ll.chunks[k]
			mut cols := []&cx.Column{cap: names.len}
			for j in 0 .. lkeys.len {
				cols << ch.col(j)
			}
			cols << rc
			chunks << cx.chunk_over(names, cols, ch.rows) or { return none }
			k++
		}
	}
	g_table_column_runs++
	name := if ml.element_head().name == arr_marker_name { arr_marker_name } else { seq_marker_name }
	return cx.mk_shaped_record_list(name, cx.list_of_chunks(chunks))
}

// table_asof_right reads the right side: each row's instant and by: group (numbered in first-
// appearance order), the rows gathered by group in right order (a counting sort), then each group
// sorted by instant, ties in right order (a stable merge sort). none when an on: cell does not
// read as a datetime.
fn table_asof_right(rl &cx.ShapedRecordList, jro int, jrb int, btext bool) ?TAsofCols {
	n := rl.len()
	mut r := TAsofCols{}
	mut gid := []int{len: n}
	mut inst := []i64{len: n}
	// the instants on the workers, a run of chunks each
	tw := table_win_workers(rl, rl.chunks.len)
	pin := unsafe { &i64(inst.data) }
	if tw <= 1 {
		if !table_asof_instants(rl, jro, pin, 0, rl.chunks.len) {
			return none
		}
	} else {
		mut ths := []thread bool{cap: tw}
		for x in 0 .. tw {
			ths << spawn table_asof_instants(rl, jro, pin, rl.chunks.len * x / tw, rl.chunks.len * (x +
				1) / tw)
		}
		if false in ths.wait() {
			return none
		}
	}
	// by: ints of a span at most four times the rows (and 64 Ki) are numbered through a slot table
	if jrb >= 0 && !btext {
		mut mn := i64(0)
		mut mx := i64(0)
		mut first := true
		for ch in rl.chunks {
			cb := ch.col(jrb)
			for i in 0 .. ch.rows {
				x := cb.int_value(i)
				if first || x < mn {
					mn = x
				}
				if first || x > mx {
					mx = x
				}
				first = false
			}
		}
		lim := i64(1) << 60
		if mn > -lim && mx < lim && mx - mn < i64(4) * n + 65536 {
			r.slot = []int{len: int(mx - mn) + 1}
			r.smin = mn
			r.smax = mx
		}
	}
	mut ng := if jrb < 0 { 1 } else { 0 }
	for k, ch in rl.chunks {
		base := rl.starts[k]
		if jrb < 0 {
			continue
		}
		cb := ch.col(jrb)
		for i in 0 .. ch.rows {
			mut g := 0
			if r.slot.len > 0 {
				s := int(cb.int_value(i) - r.smin)
				g = r.slot[s] - 1
				if g < 0 {
					g = ng
					ng++
					r.slot[s] = g + 1
				}
			} else if btext {
				t := table_text_at(cb, i)
				g = r.gtext[t] or { -1 }
				if g < 0 {
					g = ng
					ng++
					r.gtext[t.clone()] = g
				}
			} else {
				x := cb.int_value(i)
				g = r.gint[x] or { -1 }
				if g < 0 {
					g = ng
					ng++
					r.gint[x] = g
				}
			}
			gid[base + i] = g
		}
	}
	r.offs = []int{len: ng + 1}
	for x in 0 .. n {
		r.offs[gid[x] + 1]++
	}
	for p in 0 .. ng {
		r.offs[p + 1] += r.offs[p]
	}
	mut cur := r.offs[..ng].clone()
	mut keyed := []TWinKey{len: n}
	for x in 0 .. n {
		g := gid[x]
		keyed[cur[g]] = TWinKey{
			k: u64(inst[x]) ^ (u64(1) << 63)
			a: i32(x)
		}
		cur[g]++
	}
	// each group is sorted in a scratch pair as long as the largest group and copied back in place
	// (a sort of `keyed[s..s + m]` bound to a mut name left keyed in right order: the halving then
	// matched an earlier row than the last at or before)
	mut most := 0
	for p in 0 .. ng {
		if r.offs[p + 1] - r.offs[p] > most {
			most = r.offs[p + 1] - r.offs[p]
		}
	}
	// cx-core-code#310: the groups' sorts on the workers, a run of groups each with its own scratch
	// pair (the groups do not overlap in keyed; one thread sorted the 1e6 right rows of the r2 row)
	pkeyed := unsafe { &TWinKey(keyed.data) }
	ts := if n < cx.chunk_rows_max { 1 } else { fused_workers(ng) }
	if ts <= 1 {
		table_asof_sort_groups(pkeyed, r.offs, 0, ng, most)
	} else {
		mut sths := []thread{cap: ts}
		for x in 0 .. ts {
			sths << spawn table_asof_sort_groups(pkeyed, r.offs, ng * x / ts, ng * (x + 1) / ts, most)
		}
		sths.wait()
	}
	r.ns = keyed.map(i64(it.k ^ (u64(1) << 63)))
	r.row = keyed.map(int(it.a))
	return r
}

// table_asof_sort_groups sorts groups p_lo .. p_hi of `keyed` (group p at offs[p] .. offs[p + 1]) by
// instant, ties in right order (the stable merge sort), each in a scratch pair as long as the
// largest group and copied back in place.
fn table_asof_sort_groups(keyed &TWinKey, offs []int, p_lo int, p_hi int, most int) {
	mut seg := []TWinKey{len: most}
	mut tmp := []TWinKey{len: most}
	for p in p_lo .. p_hi {
		s := offs[p]
		m := offs[p + 1] - s
		if m < 2 {
			continue
		}
		unsafe { vmemcpy(seg.data, &keyed[s], m * int(sizeof(TWinKey))) }
		table_win_merge_sort(mut seg, mut tmp, m)
		unsafe { vmemcpy(&keyed[s], seg.data, m * int(sizeof(TWinKey))) }
	}
}

// TAsofPart is one worker's left chunks: each chunk's right columns gathered at its matched rows,
// absent where a row has no match; bail when a left on: cell does not read as a datetime or a
// gather fails.
struct TAsofPart {
mut:
	bail bool
	cols [][]&cx.Column
}

// table_asof_match finds the match of every row of left chunks k_lo .. k_hi: the last right row of
// the row's by: group whose instant is at or before the row's (table.md §5.3).
fn table_asof_match(ll &cx.ShapedRecordList, jlo int, jlb int, btext bool, r &TAsofCols, rl &cx.ShapedRecordList, rcols []int, k_lo int, k_hi int) TAsofPart {
	mut pt := TAsofPart{}
	for k in k_lo .. k_hi {
		ch := ll.chunks[k]
		co := ch.col(jlo)
		cb := if jlb >= 0 { ch.col(jlb) } else { co }
		mut rows := []int{len: ch.rows}
		mut present := []bool{len: ch.rows}
		// cx-core-code#310: the group's halving and the match's stores on raw lanes
		pns := unsafe { &i64(r.ns.data) }
		prow := unsafe { &int(r.row.data) }
		poffs := unsafe { &int(r.offs.data) }
		prows := unsafe { &int(rows.data) }
		ppres := unsafe { &bool(present.data) }
		mut nf := 0
		for i in 0 .. ch.rows {
			t := table_text_at(co, i)
			mut lk, fast := table_iso_instant(t)
			if fast {
				nf++
			} else {
				lk = table_text_general(t) or {
					pt.bail = true
					return pt
				}
			}
			mut g := 0
			if jlb >= 0 {
				g = if btext {
					r.gtext[table_text_at(cb, i)] or { -1 }
				} else {
					r.group(cb.int_value(i))
				}
				if g < 0 {
					continue
				}
			}
			unsafe {
				mut lo := poffs[g]
				mut hi := poffs[g + 1]
				base := lo
				for lo < hi {
					mid := (lo + hi) / 2
					if pns[mid] <= lk {
						lo = mid + 1
					} else {
						hi = mid
					}
				}
				if lo > base {
					prows[i] = prow[lo - 1]
					ppres[i] = true
				}
			}
		}
		g_table_iso_fast += u64(nf)
		mut cols := []&cx.Column{cap: rcols.len}
		for j in rcols {
			c := rl.gather_field(j, rows) or {
				pt.bail = true
				return pt
			}
			cols << cx.column_with_absent(c, present)
		}
		pt.cols << cols
	}
	return pt
}

fn table_within(verb string, o TOpts, l TAsofKey, r TAsofKey, tol cx.Node) !bool {
	if l.time {
		d := table_duration(tol) or { return o.bad('tolerance', 'a non-negative duration for time keys') }
		if d < 0 {
			return o.bad('tolerance', 'a non-negative duration')
		}
		return l.ns - r.ns <= d
	}
	t := table_num_of(tol) or { return o.bad('tolerance', 'a non-negative number for number keys') }
	if t < 0 {
		return o.bad('tolerance', 'a non-negative number')
	}
	return l.num - r.num <= t
}

// ── §6 missing values ────────────────────────────────────────────────────

fn table_missing_of(o TOpts) !string {
	return o.atom_of('of', ['either', 'absent', 'null'], 'either')!
}

fn table_is_missing_in(r TRow, col string, of string) bool {
	v := r.get(col) or { return of != 'null' }
	return of != 'absent' && is_null_cell(v)
}

fn table_is_missing(args []cx.Node) !cx.Node {
	verb := 'is-missing'
	o := table_opts(verb, if args.len > 2 { args[2] } else { cx.mk_map([]cx.MapEntry{}) }, ['of'])!
	m := meta_unwrap(args[0])
	if !m.is_map_node() {
		return tfail(table_e_records, verb, 'the record must be a map, got ${operand_kind_label(m)}')
	}
	r := TRow{
		node: m
		ents: map_native_entries(m) or { []MapNativeEntry{} }
	}
	return cx.mk_bool(table_is_missing_in(r, table_column_arg(verb, args[1])!, table_missing_of(o)!))
}

fn table_drop_missing(args []cx.Node) !cx.Node {
	verb := 'drop-missing'
	o := table_opts(verb, if args.len > 1 { args[1] } else { cx.mk_map([]cx.MapEntry{}) },
		['columns', 'of', 'how'])!
	if table_shaped_records(args[0]) {
		// every item a record, so table_rows answers no refusal: the options are read in its
		// order, then the columns answer
		cols0 := o.cols_of('columns')!
		of := table_missing_of(o)!
		how := o.atom_of('how', ['any', 'all'], 'any')!
		if r := table_drop_missing_columns(args[0], cols0, of, how) {
			return r
		}
	}
	rows := table_rows(verb, args[0])!
	cols0 := o.cols_of('columns')!
	cols := if cols0.len > 0 { cols0 } else { table_columns(rows) }
	of := table_missing_of(o)!
	how := o.atom_of('how', ['any', 'all'], 'any')!
	mut out := []cx.Node{}
	for r in rows {
		n := cols.filter(table_is_missing_in(r, it, of)).len
		drop := if how == 'any' { n > 0 } else { cols.len > 0 && n == cols.len }
		if !drop {
			out << r.node
		}
	}
	return table_answer(args[0], out)
}

// table_shaped_records reports whether `src` is a shaped record list whose every item is a record.
__global (
	// g_table_column_runs: the verbs a column kernel answered (a test reads it)
	g_table_column_runs u64
	// g_table_iso_fast: the datetime texts table_text_instant read in their canonical form with no
	// general parse (cx-core-code#309 / #310; a test reads it — a race between workers only miscounts)
	g_table_iso_fast u64
	// g_table_shape_inputs: a test sets it to read every table a verb takes as the shaped record
	// list of its records (table_shape_input) — the conformance corpus through the column path
	g_table_shape_inputs bool
	// g_table_shaped_inputs: the tables table_shape_input read as shaped record lists (a test reads it)
	g_table_shaped_inputs u64
)

// table_shape_input answers a sequence or an array of records as the shaped record list of the same
// records, in the same kind (a test's second path through the corpus, g_table_shape_inputs); any
// other value, and a list with an item that is not a record, as it is.
fn table_shape_input(n cx.Node) cx.Node {
	m := meta_unwrap(n)
	if _ := m.shaped_record_list() {
		return n
	}
	if !(m.is_sequence_node() || m.is_array_node() || ckey_is_collection(m)) {
		return n
	}
	l := cx.shaped_record_list_of(iterate(m).map(meta_unwrap(it))) or { return n }
	g_table_shaped_inputs++
	return cx.mk_shaped_record_list(if sj_is_array(m) { arr_marker_name } else { seq_marker_name }, l)
}

fn table_shaped_records(src cx.Node) bool {
	l := meta_unwrap(src).shaped_record_list() or { return false }
	for ch in l.chunks {
		if !ch.is_records() {
			return false
		}
	}
	return l.chunks.len > 0
}

// table_drop_missing_columns is drop-missing over a shaped record list read from its columns
// (cx-core-code#168, columnar.md §6.6): each row's missing cells come from the columns' presence
// and validity bitmaps, and the kept rows are gathered column by column into the answer's chunks —
// no record built, no node per cell. It answers the records table_drop_missing answers, as a shaped
// record list; none when the list is outside that reading (chunks of other key vectors, items
// that are not records, flags, a column of mixed or nested values, a column every row lacks when
// the columns are not named), and table_drop_missing reads the records instead.
fn table_drop_missing_columns(src cx.Node, cols0 []string, of string, how string) ?cx.Node {
	m := meta_unwrap(src)
	l := m.shaped_record_list() or { return none }
	keys := table_record_keys(l)?
	for ch in l.chunks {
		for j in 0 .. keys.len {
			c := ch.col(j)
			if c.kind() in [.nodes, .dense_union, .list, .struct_col] {
				return none
			}
			if cols0.len == 0 && c.absent_count() == c.len() {
				return none // table_columns lists only a key some record has
			}
		}
	}
	cols := if cols0.len > 0 { cols0 } else { keys }
	idx := cols.map(keys.index(it))
	// each source chunk's kept rows, gathered into one answer chunk of its own, on the cores: the
	// source chunks are immutable and each answer chunk reads only its own (columnar.md §4.3, §5.6)
	t := fused_workers(l.chunks.len)
	mut parts := []TableGatherPart{}
	if t == 1 {
		parts << table_drop_chunks(l, keys, idx, of, how, 0, l.chunks.len)
	} else {
		mut ths := []thread TableGatherPart{cap: t}
		for w in 0 .. t {
			ths << spawn table_drop_chunks(l, keys, idx, of, how, l.chunks.len * w / t,
				l.chunks.len * (w + 1) / t)
		}
		parts = ths.wait()
	}
	mut chunks := []&cx.Chunk{cap: l.chunks.len}
	for pt in parts {
		if pt.bail {
			return none
		}
		chunks << pt.chunks
	}
	if chunks.len == 0 {
		g_table_column_runs++
		return table_answer(src, []cx.Node{})
	}
	// the answer's kind is the table's, as table_answer gives it (sort_result_like), read from the
	// head name: element() would build the list's records as maps (cx-platform-store#30)
	name := if m.element_head().name == arr_marker_name { arr_marker_name } else { seq_marker_name }
	g_table_column_runs++
	return cx.mk_shaped_record_list(name, cx.list_of_chunks(chunks))
}

// TableGatherPart is one worker's answer chunks, in order; bail when a column does not gather.
struct TableGatherPart {
mut:
	bail   bool
	chunks []&cx.Chunk
}

// table_drop_chunks answers the kept rows of source chunks [k_lo, k_hi), each chunk's kept rows
// gathered into one answer chunk (none for a chunk that keeps no row): a row is dropped when any
// (how: any) or every (how: all) column of `idx` is missing — absent or null as `of` names, a
// column no record has read as absent.
fn table_drop_chunks(l &cx.ShapedRecordList, keys []string, idx []int, of string, how string, k_lo int, k_hi int) TableGatherPart {
	mut pt := TableGatherPart{}
	for k in k_lo .. k_hi {
		ch := l.chunks[k]
		mut keep := []int{cap: ch.rows}
		for i in 0 .. ch.rows {
			mut n := 0
			for j in idx {
				missing := if j < 0 {
					of != 'null'
				} else {
					c := ch.col(j)
					if !c.present_at(i) {
						of != 'null'
					} else {
						of != 'absent' && !c.valid_at(i)
					}
				}
				if missing {
					n++
				}
			}
			drop := if how == 'any' { n > 0 } else { idx.len > 0 && n == idx.len }
			if !drop {
				keep << l.starts[k] + i
			}
		}
		if keep.len == 0 {
			continue
		}
		mut gathered := []&cx.Column{cap: keys.len}
		for j in 0 .. keys.len {
			gathered << l.gather_field(j, keep) or {
				pt.bail = true
				return pt
			}
		}
		pt.chunks << cx.chunk_over(keys, gathered, keep.len) or {
			pt.bail = true
			return pt
		}
	}
	return pt
}

// table_record_keys answers the string keys every chunk of a shaped record list reads, in key
// order; none when the list carries flags, is empty, or its chunks are not records of one key vector.
fn table_record_keys(l &cx.ShapedRecordList) ?[]string {
	if l.flags != 0 || l.chunks.len == 0 || !l.chunks[0].is_records() {
		return none
	}
	mut keys := []string{}
	for e in l.chunks[0].keys() {
		if e.key_type != .string_type {
			return none
		}
		keys << e.key_value.string_value()
	}
	for ch in l.chunks {
		if !ch.is_records() || ch.col_count() != keys.len {
			return none
		}
		for j, e in ch.keys() {
			if e.key_type != .string_type || e.key_value.string_value() != keys[j] {
				return none
			}
		}
	}
	return keys
}

// table_fill_columns is fill with: forward or backward over a shaped record list read from its
// columns (cx-core-code#168, columnar.md §6.6), the table in one partition in its own order: each
// filled column is gathered by a source row per row — a missing cell's the nearest earlier (later)
// cell the series holds, every other cell its own — so no record is built and no node made per
// cell. It answers the records table_fill answers, as a shaped record list; none when the list is
// outside that reading (see table_record_keys; a filled column of nested, mixed or decimal values)
// or a fill would bind an absent key before a key the record has — table_fill adds the key after
// the record's own keys, which the shape's key order cannot hold — and table_fill reads the records.
fn table_fill_columns(src cx.Node, cols0 []string, of string, with string) ?cx.Node {
	m := meta_unwrap(src)
	l := m.shaped_record_list() or { return none }
	keys := table_record_keys(l)?
	// over[k][j]: chunk k's gathered column of key j, or nil where the chunk's cells stay
	mut over := [][]&cx.Column{len: l.chunks.len, init: []&cx.Column{len: keys.len, init: unsafe { nil }}}
	mut any := false
	mut done := []bool{len: keys.len}
	cols := if cols0.len > 0 { cols0 } else { keys }
	fwd := with == 'forward'
	for col in cols {
		j := keys.index(col)
		if j < 0 || done[j] {
			continue // a column no record has: every cell missing, nothing to fill from
		}
		done[j] = true
		// enter[k]: the list row the series holds last as the walk enters chunk k, or -1 — the
		// chunk's last cell it holds decides what the next chunk enters with, so the chunks then
		// fill on the cores, each on its own (columnar.md §5.6)
		mut enter := []int{len: l.chunks.len, init: -1}
		mut last := -1
		for step in 0 .. l.chunks.len {
			k := if fwd { step } else { l.chunks.len - 1 - step }
			c := l.chunks[k].col(j)
			if c.kind() in [.nodes, .dense_union, .list, .struct_col] {
				return none
			}
			enter[k] = last
			rows := l.chunks[k].rows
			for s in 0 .. rows {
				i := if fwd { rows - 1 - s } else { s }
				present := c.present_at(i)
				missing := if present { of != 'absent' && !c.valid_at(i) } else { of != 'null' }
				if !missing {
					// an absent cell the series holds (of: null) fills with null: its cell stays
					last = if present { l.starts[k] + i } else { -1 }
					break
				}
			}
		}
		t := fused_workers(l.chunks.len)
		mut parts := []TableFillPart{}
		if t == 1 {
			parts << table_fill_chunks(l, j, keys.len, of, fwd, enter, 0, l.chunks.len)
		} else {
			mut ths := []thread TableFillPart{cap: t}
			for w in 0 .. t {
				ths << spawn table_fill_chunks(l, j, keys.len, of, fwd, enter, l.chunks.len * w / t,
					l.chunks.len * (w + 1) / t)
			}
			parts = ths.wait()
		}
		for pt in parts {
			if pt.bail {
				return none
			}
			for x, k in pt.ks {
				over[k][j] = pt.cols[x]
				any = true
			}
		}
	}
	// the answer's kind is the table's, as table_answer gives it (sort_result_like), read from the
	// head name: element() would build the list's records as maps (cx-platform-store#30)
	name := if m.element_head().name == arr_marker_name { arr_marker_name } else { seq_marker_name }
	if !any {
		g_table_column_runs++
		return cx.mk_shaped_record_list(name, l)
	}
	mut chunks := []&cx.Chunk{cap: l.chunks.len}
	for k, ch in l.chunks {
		mut gathered := []&cx.Column{cap: keys.len}
		for j in 0 .. keys.len {
			gathered << if isnil(over[k][j]) { ch.col(j) } else { over[k][j] }
		}
		chunks << cx.chunk_over(keys, gathered, ch.rows)?
	}
	g_table_column_runs++
	return cx.mk_shaped_record_list(name, cx.list_of_chunks(chunks))
}

// TableFillPart is one worker's filled columns of one key: the chunks it filled and their columns;
// bail when a fill would bind an absent key before a key the record has, or a column does not
// gather (table_fill_columns answers none).
struct TableFillPart {
mut:
	bail bool
	ks   []int
	cols []&cx.Column
}

// table_fill_chunks fills key j's column of chunks [k_lo, k_hi), each entered with enter[k]: a
// missing cell's source row is the nearest earlier (later) cell the series holds, every other
// cell its own, and a chunk with a filled cell is gathered by those rows.
fn table_fill_chunks(l &cx.ShapedRecordList, j int, nkeys int, of string, fwd bool, enter []int, k_lo int, k_hi int) TableFillPart {
	mut pt := TableFillPart{}
	for k in k_lo .. k_hi {
		c := l.chunks[k].col(j)
		rows := l.chunks[k].rows
		mut last := enter[k]
		// the chunk's source rows, made only once one of its cells is filled
		mut from := []int{}
		for s in 0 .. rows {
			i := if fwd { s } else { rows - 1 - s }
			row := l.starts[k] + i
			present := c.present_at(i)
			missing := if present { of != 'absent' && !c.valid_at(i) } else { of != 'null' }
			if !missing {
				last = if present { row } else { -1 }
			} else if last >= 0 {
				if !present && j != nkeys - 1 {
					pt.bail = true
					return pt
				}
				if from.len == 0 {
					from = []int{len: rows, init: l.starts[k] + index}
				}
				from[i] = last
			}
		}
		if from.len > 0 {
			pt.ks << k
			pt.cols << l.gather_field(j, from) or {
				pt.bail = true
				return pt
			}
		}
	}
	return pt
}

fn table_fill(args []cx.Node) !cx.Node {
	verb := 'fill'
	o := table_opts(verb, args[1], ['columns', 'value', 'with', 'of', 'partition', 'order',
		'descending'])!
	// a shaped record list's every item is a record, so table_rows answers no refusal: its
	// records are read only when the column kernel does not answer
	shaped := table_shaped_records(args[0])
	mut rows := if shaped { []TRow{} } else { table_rows(verb, args[0])! }
	cols0 := o.cols_of('columns')!
	of := table_missing_of(o)!
	mut value := cx.mk_null()
	mut has_value := false
	if v := o.get('value') {
		value = v
		has_value = true
	}
	has_with := if _ := o.get('with') { true } else { false }
	if has_value == has_with {
		return tfail(table_e_option, verb, 'give exactly one of value: and with:')
	}
	with := if has_with { o.atom_of('with', ['forward', 'backward', 'interpolate'], '')! } else { '' }
	w := table_window_spec(o)!
	if shaped {
		if with in ['forward', 'backward'] && w.part.len == 0 && w.order.len == 0 {
			if r := table_fill_columns(args[0], cols0, of, with) {
				return r
			}
		}
		rows = table_rows(verb, args[0])!
	}
	cols := if cols0.len > 0 { cols0 } else { table_columns(rows) }
	groups := table_groups(verb, rows, w)!
	mut cur := rows.clone()
	for col in cols {
		mut fills := tcol(rows.len)
		for g in groups {
			mut series := tcol(g.len)
			for k, i in g {
				if !table_is_missing_in(cur[i], col, of) {
					series.set(k, cur[i].get(col) or { cx.mk_null() })
				}
			}
			filled := if has_value {
				mut f := TCol{
					vals: series.vals.clone()
					has:  series.has.clone()
				}
				for k in 0 .. g.len {
					if !series.has[k] {
						f.set(k, value)
					}
				}
				f
			} else {
				table_fill_series(series, with)
			}
			for k, i in g {
				if !series.has[k] && filled.has[k] {
					fills.set(i, filled.vals[k])
				}
			}
		}
		for i in 0 .. cur.len {
			if fills.has[i] {
				node := cur[i].with(col, fills.vals[i])
				cur[i] = TRow{
					node: node
					ents: map_native_entries(node) or { []MapNativeEntry{} }
				}
			}
		}
	}
	return table_answer(args[0], cur.map(it.node))
}

fn table_agg_verb(args []cx.Node, mut env MatchEnv) !cx.Node {
	verb := 'agg'
	o := table_opts(verb, if args.len > 2 { args[2] } else { cx.mk_map([]cx.MapEntry{}) }, ['nulls'])!
	agg := table_check_agg(verb, 'the aggregate', args[1])!
	mut cells := []cx.Node{}
	for it in iterate(meta_unwrap(args[0])) {
		if is_absence_node(it) {
			continue
		}
		cells << it
	}
	return table_agg(cells, agg, o.skip_nulls()!, mut env)
}

// ── dispatch ─────────────────────────────────────────────────────────────

fn table_stdlib_builtin_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	if !name.starts_with('table-') {
		return none
	}
	if g_table_shape_inputs && args.len > 0 {
		mut shaped := args.clone()
		shaped[0] = table_shape_input(args[0])
		if name == 'table-asof-join' && args.len > 1 {
			shaped[1] = table_shape_input(args[1])
		}
		g_table_shape_inputs = false
		defer {
			g_table_shape_inputs = true
		}
		return table_stdlib_builtin_env(name, shaped, mut env)
	}
	return match name {
		'table-pivot' { table_pivot(args, mut env) or { terr_node(err) } }
		'table-unpivot' { table_unpivot(args) or { terr_node(err) } }
		'table-rolling' { table_rolling(args, mut env) or { terr_node(err) } }
		'table-expanding' { table_expanding(args, mut env) or { terr_node(err) } }
		'table-rank' { table_rank(args) or { terr_node(err) } }
		'table-lag' { table_shift(args, false) or { terr_node(err) } }
		'table-lead' { table_shift(args, true) or { terr_node(err) } }
		'table-resample' { table_resample(args, mut env) or { terr_node(err) } }
		'table-asof-join' { table_asof_join(args) or { terr_node(err) } }
		'table-is-missing' { table_is_missing(args) or { terr_node(err) } }
		'table-drop-missing' { table_drop_missing(args) or { terr_node(err) } }
		'table-fill' { table_fill(args) or { terr_node(err) } }
		'table-agg' { table_agg_verb(args, mut env) or { terr_node(err) } }
		// cx pivots (cx-core-code#256): a result as a plain-text table (stdlib_table_print.v)
		'table-render' { table_render(args) or { terr_node(err) } }
		'table-print' { table_print(args) or { terr_node(err) } }
		// cx pivots (cx-core-code#256): rows to a Parquet file ([\$parquet:write], stdlib_parquet_write.v)
		'table-parquet-write' { parquet_write(args) }
		else { none }
	}
}
