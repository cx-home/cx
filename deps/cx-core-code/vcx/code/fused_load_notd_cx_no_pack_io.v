@[has_globals]
module code

import cx
import os
import sync.stdatomic

__global (
	// g_fused_load_runs: the comprehensions the load pass answered (a test reads it)
	g_fused_load_runs u64
	// g_fused_load_text_chunks / g_fused_load_dict_chunks: the text fields' chunks the load pass
	// answered, and of them the ones that read a dictionary; g_fused_load_dicts: the distinct
	// dictionaries those read, a field at a time (fused_load_dict_test.v, cx-core-code#270)
	g_fused_load_text_chunks u64
	g_fused_load_dict_chunks u64
	g_fused_load_dicts       u64
)

// CX_FUSED_LOAD_STATS=1: each load writes a text field's chunks, its dictionary chunks and its
// distinct dictionaries to stderr ('fused-load: <field> chunks <n> dict <m> dictionaries <k>'), a
// measurement's reading of what the load kept (cx-core-code#270).
const fused_load_stats_env = os.getenv('CX_FUSED_LOAD_STATS') == '1'

// fused_load_notd_cx_no_pack_io.v — a CSV file's rows loaded straight into columns
// (cx-core-code#168's row; cx-core-data:spec/02-working/columnar.md §4.3, §4.4).
//
// A comprehension that only walks csv:rows of a file not yet read and yields one record per row,
//
//   [?for [in $r $rows] [yield {g: $r.g, t: [cast $r.t :int],
//                               v: [?if [= $r.v ''] [then null] [else [cast $r.v :int]]]}]]
//
// whose every field is a field's text, its [cast … :int] or [cast … :float], or that cast with an
// empty cell read as null, answers the shaped record list the reader's builder would collect
// (columnar_for.v), with no frame and no node per row: the plain CSV reader places each row's
// kept cells in the file's text (cx.csv_plain_cells), a cast field's cells are parsed from there
// straight into its number column — an empty cell's validity bit cleared — and only the fields
// read as text are built as text columns (one set per byte range, so a text column keeps one
// dictionary across the range's chunks). Anything else — another clause, another field
// expression, a line csv:rows does not read off its bytes, a cast that refuses, an effect trace
// being recorded — answers none before anything is committed (the file is read with pread and the
// handle is not moved), and the reader's builder walk runs the comprehension.

// LoadField is one field of the yielded record.
struct LoadField {
	name     string
	field    int  // the header index while planning, then the kept column's
	k        u8   // 0 the text, 1 [cast … :int], 2 [cast … :float], 3 a declared :date (rows-with-schema),
	// 4 [$time:parse-datetime …] (its ISO text, as the verb writes it; cx-core-code#298)
	nullable bool // [?if [= $r.F ''] [then null] [else CAST]]; a declared form's missing: null
	// a declared column of csv:rows-with-schema (csv.md §3.1): its int read as csv_int_field reads
	// it, its whole-field pattern, its day patterns (k 3)
	declared bool
	pattern  string
	days     [][]CsvDayPart
}

// fused_load_range_min — the fewest bytes a load's range reads: a smaller file loads on fewer
// threads, one below twice this
const fused_load_range_min = i64(4 * 1024 * 1024)

// fused_load_first_piece — the bytes a load range reads first, before it knows its bytes per row;
// fused_load_rows — the rows a later piece is sized to hold, under chunk_rows_max with room for
// longer lines
const fused_load_first_piece = 256 * 1024

const fused_load_rows = i64(cx.chunk_rows_max * 7 / 8)

// fused_load_cast answers the field and the kind of `[cast $r.F :int]` / `[cast $r.F :float]`.
fn fused_load_cast(n cx.ProgramNode, bind string, hn cx.Node) ?(int, u8) {
	if n !is cx.ProgramLiteral {
		return none
	}
	l := n as cx.ProgramLiteral
	if l.kind != .cx_element || l.name() != 'cast' || l.slots().len != 0 || l.attrs().len != 0
		|| l.items().len != 2 {
		return none
	}
	tag := l.items()[1]
	if tag !is cx.ProgramLiteral || (tag as cx.ProgramLiteral).kind != .atom_lit {
		return none
	}
	k := match (tag as cx.ProgramLiteral).str_val() {
		'int' { u8(1) }
		'float' { u8(2) }
		else { return none }
	}
	f := fused_field_of(l.items()[0], bind, hn)
	if f < 0 {
		return none
	}
	return f, k
}

// fused_load_is_null reports whether `n` is the bare `null` (the parser's zero-argument null
// call, program_parser.v bare_attr_value_literal), not rebound.
fn fused_load_is_null(n cx.ProgramNode, env &MatchEnv) bool {
	if n !is cx.ProgramCall {
		return false
	}
	c := n as cx.ProgramCall
	return c.name == 'null' && !c.explicit_call() && c.args().len == 0 && c.path().len == 0
		&& 'null' !in env.closures && !env.bind_has('null')
}

// fused_load_datetime answers the field of `[$time:parse-datetime $r.F]`, `time` an alias of
// cx-stdlib/time (cx-core-code#298), or -1.
fn fused_load_datetime(n cx.ProgramNode, bind string, hn cx.Node, env &MatchEnv) int {
	if n !is cx.ProgramCall {
		return -1
	}
	c := n as cx.ProgramCall
	if c.args().len != 1 || c.path().len > 0 || c.arg_labels().any(it != '') || isnil(env.state) {
		return -1
	}
	name := if c.name.starts_with('$') { c.name[1..] } else { c.name }
	idx := name.index(':') or { return -1 }
	if name[idx + 1..] != 'parse-datetime' {
		return -1
	}
	mut st := unsafe { env.state }
	m := st.module_alias_get(name[..idx]) or { return -1 }
	if m.name != 'cx-stdlib/time' {
		return -1
	}
	return fused_field_of(c.args()[0], bind, hn)
}

// fused_load_field answers the field `e` yields, or none.
fn fused_load_field(name string, e cx.ProgramNode, bind string, hn cx.Node, env &MatchEnv) ?LoadField {
	df := fused_load_datetime(e, bind, hn, env)
	if df >= 0 {
		return LoadField{
			name:  name
			field: df
			k:     4
		}
	}
	if f, k := fused_load_cast(e, bind, hn) {
		return LoadField{
			name:  name
			field: f
			k:     k
		}
	}
	f := fused_field_of(e, bind, hn)
	if f >= 0 {
		return LoadField{
			name:  name
			field: f
		}
	}
	// [?if [= $r.F ''] [then null] [else [cast $r.F :int|:float]]]
	if e !is cx.ProgramDirective {
		return none
	}
	d := e as cx.ProgramDirective
	if d.name != 'if' || d.path().len > 0 || !isnil(d.pre()) || d.slots().len == 0
		|| d.slots()[0].kind != .positional {
		return none
	}
	cond := d.slots()[0].value
	if cond !is cx.ProgramLiteral {
		return none
	}
	c := cond as cx.ProgramLiteral
	if c.kind != .cx_element || c.name() != '=' || c.items().len != 2 || c.slots().len != 0
		|| c.attrs().len != 0 || fused_name_rebound('=', env) {
		return none
	}
	cf := fused_field_of(c.items()[0], bind, hn)
	empty := c.items()[1]
	if cf < 0 || empty !is cx.ProgramLiteral || (empty as cx.ProgramLiteral).kind != .string_lit
		|| (empty as cx.ProgramLiteral).str_val() != '' {
		return none
	}
	then_e := directive_clause(d, 'then') or { return none }
	else_e := directive_clause(d, 'else') or { return none }
	if !fused_load_is_null(then_e, env) {
		return none
	}
	ef, k := fused_load_cast(else_e, bind, hn) or { return none }
	if ef != cf {
		return none
	}
	return LoadField{
		name:     name
		field:    cf
		k:        k
		nullable: true
	}
}

// fused_load_lib_call answers the function a call `[$A:F …]` names when `A` is an alias of the
// library `lib`, or ''.
fn fused_load_lib_call(n cx.ProgramNode, lib string, nargs int, env &MatchEnv) string {
	if n !is cx.ProgramCall || isnil(env.state) {
		return ''
	}
	c := n as cx.ProgramCall
	if c.args().len != nargs || c.path().len > 0 || c.arg_labels().any(it != '') {
		return ''
	}
	name := if c.name.starts_with('$') { c.name[1..] } else { c.name }
	idx := name.index(':') or { return '' }
	mut st := unsafe { env.state }
	m := st.module_alias_get(name[..idx]) or { return '' }
	if m.name != lib {
		return ''
	}
	return name[idx + 1..]
}

// fused_load_plain_bind reports whether `n` is the path-less binding `$name`.
fn fused_load_plain_bind(n cx.ProgramNode, name string) bool {
	if n !is cx.ProgramBinding {
		return false
	}
	b := n as cx.ProgramBinding
	return b.name == name && b.path().len == 0 && b.type_test() == '' && !b.is_rest()
}

// fused_load_row_value answers the kind a row-map entry's value reads the cell of header field
// `h` as (fused_load_row_map): `$s` the text (0), `[cast $s :int]` (1) / `[cast $s :float]` (2),
// or `[?if [= $c "NAME"] [then V] [else V]]` — the branch the header name picks, read the same way.
fn fused_load_row_value(n cx.ProgramNode, cb string, sb string, h string, env &MatchEnv) ?u8 {
	if fused_load_plain_bind(n, sb) {
		return u8(0)
	}
	if n is cx.ProgramLiteral {
		l := n as cx.ProgramLiteral
		if l.kind != .cx_element || l.name() != 'cast' || l.slots().len != 0 || l.attrs().len != 0
			|| l.items().len != 2 || !fused_load_plain_bind(l.items()[0], sb) {
			return none
		}
		tag := l.items()[1]
		if tag !is cx.ProgramLiteral || (tag as cx.ProgramLiteral).kind != .atom_lit {
			return none
		}
		return match (tag as cx.ProgramLiteral).str_val() {
			'int' { u8(1) }
			'float' { u8(2) }
			else { none }
		}
	}
	if n !is cx.ProgramDirective {
		return none
	}
	d := n as cx.ProgramDirective
	if d.name != 'if' || d.path().len > 0 || !isnil(d.pre()) || d.slots().len == 0
		|| d.slots()[0].kind != .positional {
		return none
	}
	cond := d.slots()[0].value
	if cond !is cx.ProgramLiteral {
		return none
	}
	c := cond as cx.ProgramLiteral
	if c.kind != .cx_element || c.name() != '=' || c.items().len != 2 || c.slots().len != 0
		|| c.attrs().len != 0 || fused_name_rebound('=', env) {
		return none
	}
	mut lit := c.items()[1]
	if !fused_load_plain_bind(c.items()[0], cb) {
		if !fused_load_plain_bind(c.items()[1], cb) {
			return none
		}
		lit = c.items()[0]
	}
	if lit !is cx.ProgramLiteral || (lit as cx.ProgramLiteral).kind != .string_lit {
		return none
	}
	then_e := directive_clause(d, 'then') or { return none }
	else_e := directive_clause(d, 'else') or { return none }
	if (lit as cx.ProgramLiteral).str_val() == h {
		return fused_load_row_value(then_e, cb, sb, h, env)
	}
	return fused_load_row_value(else_e, cb, sb, h, env)
}

// fused_load_row_map answers the fields of a yield that rebuilds the row's map entry by entry
// (cx-core-code#298, the card's unpivot load — 1e5 rows x 101 columns),
//
//   [$map:merge [?for [in ($c, $s) [$map:entries $r]] [yield [$map:entry $c V]]]]
//
// `map` an alias of cx-stdlib/map, V a value fused_load_row_value reads: one field per header
// field, in header order, named by it — the entries map:merge answers, a key once each. Anything
// else answers none.
fn fused_load_row_map(y cx.ProgramNode, bind string, hn cx.Node, env &MatchEnv) ?[]LoadField {
	if fused_load_lib_call(y, 'cx-stdlib/map', 1, env) != 'merge' {
		return none
	}
	inner := (y as cx.ProgramCall).args()[0]
	if inner !is cx.ProgramForComp {
		return none
	}
	f := inner as cx.ProgramForComp
	if f.path.len > 0 || f.outer_form != .sequence || f.yield_form != .sequence
		|| f.clauses.len != 1 || f.projection.len > 0 {
		return none
	}
	if _ := f.yield_value {
		return none
	}
	c0 := f.clauses[0]
	if c0.kind != .generator || c0.bind != '_' {
		return none
	}
	if _ := c0.pattern {
		return none
	}
	src := c0.source or { return none }
	if fused_load_lib_call(src, 'cx-stdlib/map', 1, env) != 'entries'
		|| !fused_load_plain_bind((src as cx.ProgramCall).args()[0], bind) {
		return none
	}
	pat := c0.expr or { return none }
	if pat !is cx.ProgramLiteral {
		return none
	}
	pl := pat as cx.ProgramLiteral
	if pl.kind != .sequence_lit || pl.items().len != 2 || pl.slots().len != 0 || pl.attrs().len != 0
		|| pl.items()[0] !is cx.ProgramBinding || pl.items()[1] !is cx.ProgramBinding {
		return none
	}
	cb := (pl.items()[0] as cx.ProgramBinding).name
	sb := (pl.items()[1] as cx.ProgramBinding).name
	if cb == sb || cb == bind || sb == bind || cb == '_' || sb == '_'
		|| !fused_load_plain_bind(pl.items()[0], cb) || !fused_load_plain_bind(pl.items()[1], sb) {
		return none
	}
	if fused_load_lib_call(f.yield, 'cx-stdlib/map', 2, env) != 'entry' {
		return none
	}
	ya := (f.yield as cx.ProgramCall).args()
	if !fused_load_plain_bind(ya[0], cb) {
		return none
	}
	mut fields := []LoadField{cap: hn.map_len()}
	mut seen := map[string]bool{}
	for i in 0 .. hn.map_len() {
		e := hn.map_entry_at(i)
		if e.key_type != .string_type {
			return none
		}
		h := e.key_value.string_value()
		if h in seen {
			return none
		}
		seen[h] = true
		k := fused_load_row_value(ya[1], cb, sb, h, env)?
		fields << LoadField{
			name:  h
			field: i
			k:     k
		}
	}
	if fields.len == 0 {
		return none
	}
	return fields
}

// fused_load_plan answers the load's reader plan and its fields, or none.
fn fused_load_plan(f cx.ProgramForComp, mut env MatchEnv) ?(FusedPlan, []LoadField) {
	if f.path.len > 0 || f.outer_form == .map || f.yield_form != .sequence || f.clauses.len != 1 {
		return none
	}
	if _ := f.yield_value {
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
	if it.source_kind == .iter_host_pull && !it.exhausted && it.memo.len == 0 && it.memo_base == 0
		&& it.consumed == 0 && it.source_args.len == 4
		&& scalar_text_of(it.source_args[0]) == host_pull_csv_schema_rows {
		return fused_load_schema_plan(f, it)
	}
	if it.source_kind != .iter_host_pull || it.exhausted || it.memo.len > 0 || it.memo_base > 0
		|| it.consumed > 0 || it.source_args.len != 4
		|| scalar_text_of(it.source_args[0]) != host_pull_csv_rows {
		return none
	}
	hn := it.source_args[3]
	if !hn.map_is_shaped() {
		return none
	}
	dl, derr := csv_resolve_dialect(it.source_args[2])
	if _ := derr {
		return none
	}
	if !dl.header || dl.delimiter.len != 1 || dl.quote_char.len != 1 {
		return none
	}
	h, _, ok := io_get_open(it.source_args[1])
	if !ok || !io_read_ahead_ok(h) || h.path == '' {
		return none
	}
	// the yield: a map literal of string keys, each value a load field — or the row's map rebuilt
	// entry by entry (fused_load_row_map)
	mut fields := fused_load_row_map(f.yield, c0.bind, hn, env) or { []LoadField{} }
	if fields.len == 0 {
		if f.yield !is cx.ProgramLiteral {
			return none
		}
		yl := f.yield as cx.ProgramLiteral
		if yl.kind != .map_lit || yl.items().len == 0 || isnil(yl.x()) || yl.x().keys.len != yl.items().len
			|| !yl.x().decl_kinds.all(it == '') {
			return none
		}
		mut seen := []string{}
		for i, key in yl.x().keys {
			kk := if i < yl.x().key_kinds.len { yl.x().key_kinds[i] } else { '' }
			if (kk != '' && kk != 'string') || key in seen {
				return none
			}
			seen << key
			fields << fused_load_field(key, yl.items()[i], c0.bind, hn, env)?
		}
	}
	// a datetime field's column is its own: no other field reads that header field as text
	for fl in fields {
		if fl.k == 4 && fields.any(it.field == fl.field && it.name != fl.name && (it.k == 0 || it.k == 4)) {
			return none
		}
	}
	// the kept columns, in header order
	nf := hn.map_len()
	mut keep := []bool{len: nf}
	for fl in fields {
		keep[fl.field] = true
	}
	mut kidx := []int{len: nf, init: -1}
	mut nk := 0
	for i in 0 .. nf {
		if keep[i] {
			kidx[i] = nk
			nk++
		}
	}
	for i, fl in fields {
		fields[i] = LoadField{
			...fl
			field: kidx[fl.field]
		}
	}
	size := i64(os.file_size(h.path))
	pos := C.lseek(h.file.fd, 0, C.SEEK_CUR)
	if pos < 0 {
		return none
	}
	return FusedPlan{
		fd:      h.file.fd
		start:   i64(pos) - i64(io_peek_avail(h))
		size:    size
		hshape:  hn.map_shape_or_nil()
		nf:      nf
		opts:    cx.CsvPlainOpts{
			delim:      dl.delimiter[0]
			quote:      dl.quote_char[0]
			trim:       dl.trim_whitespace
			skip_empty: dl.skip_empty_lines
			keep:       keep
		}
		dialect: dl
		piece:   fused_piece_max
	}, fields
}

// fused_load_schema_plan answers the load plan of `[?for [in $r $rows] [yield $r]]` over
// csv:rows-with-schema's rows (csv.md §3.1; columnar.md §4.4): every column kept in header order,
// an undeclared or :string column read as text (its pattern checked on its bytes), an :int column
// parsed into its number column (an empty field null under missing: null), a :date column written
// as its ISO text; any other declared kind, a :string column under missing: null, or any other
// yield answers none (the walker reads it). A field outside its form bails the load (no part is
// committed) and the walker answers the rows before it and the row's [err].
fn fused_load_schema_plan(f cx.ProgramForComp, it &cx.IteratorNode) ?(FusedPlan, []LoadField) {
	c0 := f.clauses[0]
	if f.yield !is cx.ProgramBinding {
		return none
	}
	yb := f.yield as cx.ProgramBinding
	if yb.name != c0.bind || yb.path().len > 0 || yb.type_test() != '' {
		return none
	}
	header := (csv_seq_items(it.source_args[3]) or { return none }).map(csv_node_str(it) or { '' })
	forms, serr := csv_schema_forms(it.source_args[2], header)
	if _ := serr {
		return none
	}
	sh := cx.mk_map_shape_strings(header) or { return none }
	h, _, ok := io_get_open(it.source_args[1])
	if !ok || !io_read_ahead_ok(h) || h.path == '' {
		return none
	}
	mut fields := []LoadField{cap: header.len}
	for i, name in header {
		fields << LoadField{
			name:  name
			field: i
		}
	}
	for fm in forms {
		k := match fm.typ {
			'string' { u8(0) }
			'int' { u8(1) }
			'date' { u8(3) }
			else { return none }
		}
		if k == 0 && fm.missing {
			return none
		}
		fields[fm.col] = LoadField{
			name:     fm.name
			field:    fm.col
			k:        k
			nullable: fm.missing
			declared: true
			pattern:  fm.pattern
			days:     if k == 3 && fm.days.len == 0 { [csv_iso_day] } else { fm.days }
		}
	}
	dl := CsvDialect{}
	size := i64(os.file_size(h.path))
	pos := C.lseek(h.file.fd, 0, C.SEEK_CUR)
	if pos < 0 {
		return none
	}
	return FusedPlan{
		fd:      h.file.fd
		start:   i64(pos) - i64(io_peek_avail(h))
		size:    size
		hshape:  sh
		nf:      header.len
		opts:    cx.CsvPlainOpts{
			delim:      dl.delimiter[0]
			quote:      dl.quote_char[0]
			trim:       dl.trim_whitespace
			skip_empty: dl.skip_empty_lines
			keep:       []bool{len: header.len, init: true}
		}
		dialect: dl
		piece:   fused_piece_max
	}, fields
}

// LoadPart is one byte range's load: per chunk, its rows and its columns in the yield's field
// order — the cast fields parsed, the text fields read through the range's own dictionary.
// bail: a line or a cast the load does not read (the walker runs the comprehension).
struct LoadPart {
mut:
	bail bool
	rows []int
	cols [][]&cx.Column
}

// fused_load_part loads the lines in [lo, hi) on the calling thread, a piece at a time: the plain
// CSV reader places each row's kept cells in the piece's text (cx.csv_plain_cells), a cast field's
// cells are parsed from there straight into its column, and only the kept columns a field reads
// as text are built as text columns (cx.TextColumns), sealed before they drain for the next
// piece and reuse their buffers (columnar.md §4.4). No record is built, so a load may keep one
// column. A piece's rows make chunks of at most
// chunk_rows_max rows; the pieces are sized to about fused_load_rows rows each, from the bytes per
// row read so far, so a piece is one chunk.
fn fused_load_part(p &FusedPlan, fields []LoadField, lo i64, hi i64) LoadPart {
	mut pt := LoadPart{}
	nk := p.opts.keep.filter(it).len
	// the kept columns a field reads as text, each with its text column
	mut tcol := []int{len: nk, init: -1}
	mut nt := 0
	// per kept column read as text: its declared pattern's handle (nil: none) and its day patterns
	// (a :date column of csv:rows-with-schema, k 3)
	mut tpat := []&cx.Re2Cached{len: nk, init: unsafe { nil }}
	mut tday := [][][]CsvDayPart{len: nk}
	// per kept column read as text: read as time:parse-datetime reads it (k 4)
	mut tdt := []bool{len: nk}
	defer {
		for mut e in tpat {
			if !isnil(e) {
				fused_pat_release(mut e)
			}
		}
	}
	for fl in fields {
		if (fl.k == 0 || fl.k == 3 || fl.k == 4) && tcol[fl.field] < 0 {
			tcol[fl.field] = nt
			nt++
			if fl.pattern != '' {
				tpat[fl.field] = fused_pat_acquire(fl.pattern) or {
					pt.bail = true
					return pt
				}
			}
			if fl.k == 3 {
				tday[fl.field] = fl.days
			}
			if fl.k == 4 {
				tdt[fl.field] = true
			}
		}
	}
	mut iso := []u8{len: 10}
	mut tb := cx.new_text_columns(nt)
	// per text column: it has left its dictionary in this range (cx-core-code#270 R1)
	mut tleft := []bool{len: nt}
	mut cells := cx.CsvCells{}
	mut scratch := LoadScratch{}
	mut buf := unsafe { &u8(C.malloc(p.piece)) }
	defer {
		unsafe { C.free(buf) }
	}
	mut piece := if p.piece < fused_load_first_piece { p.piece } else { fused_load_first_piece }
	mut pos := lo
	mut carry := 0
	mut bytes := i64(0)
	mut rows := i64(0)
	for pos < hi || carry > 0 {
		if piece < carry + 4096 {
			piece = if carry + 4096 < p.piece { carry + 4096 } else { p.piece }
		}
		mut want := i64(piece - carry)
		if want > hi - pos {
			want = hi - pos
		}
		mut n := i64(0)
		if want > 0 {
			n = i64(C.pread(p.fd, unsafe { buf + carry }, usize(want), pos))
			if n <= 0 {
				pt.bail = true
				return pt
			}
		}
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
				pt.bail = true // a line longer than a piece
				return pt
			}
		}
		r := cx.csv_plain_cells(mut cells, buf, 0, end, p.nf, nk, p.opts)
		if r.fallback || r.redo {
			pt.bail = true
			return pt
		}
		for r0 := 0; r0 < r.records; r0 += cx.chunk_rows_max {
			r1 := if r0 + cx.chunk_rows_max < r.records { r0 + cx.chunk_rows_max } else { r.records }
			mut texts := []&cx.Column{cap: nt}
			// the text columns that left their dictionary at this seal
			mut gone := []int{}
			if nt > 0 {
				for i in r0 .. r1 {
					for j, t in tcol {
						if t >= 0 {
							x, y := cells.cell(i, j)
							if !isnil(tpat[j]) && !fused_pat_match(tpat[j], unsafe { buf + x }, y - x) {
								pt.bail = true
								return pt
							}
							if tday[j].len > 0 {
								if !csv_day_iso_bytes(unsafe { buf + x }, y - x, tday[j], mut iso) {
									pt.bail = true
									return pt
								}
								tb.push_as(t, .date_type, iso.data, 10)
								continue
							}
							if tdt[j] {
								dt := time_parse_datetime_text(unsafe { tos(buf + x, y - x) }) or {
									pt.bail = true
									return pt
								}
								tb.push_as(t, .datetime_type, dt.str, dt.len)
								continue
							}
							tb.push(t, unsafe { buf + x }, y - x)
						}
					}
				}
				// the range's last piece's last chunk judges the dictionary cost rule on all the
				// range's rows (cx-core-code#270 R1: a short range of distinct texts seals plain)
				last := pos >= hi && r1 == r.records
				for t in 0 .. nt {
					texts << if last { tb.sealed_end(t) } else { tb.sealed(t) }
					if !tleft[t] && tb.dict_left(t) {
						tleft[t] = true
						gone << t
					}
				}
				tb.drain(max_int)
			}
			mut cols := []&cx.Column{cap: fields.len}
			for fl in fields {
				if fl.k == 0 || fl.k == 3 || fl.k == 4 {
					cols << texts[tcol[fl.field]]
				} else {
					cols << fused_load_cells_column(buf, &cells, r0, r1, fl, mut scratch) or {
						pt.bail = true
						return pt
					}
				}
			}
			// a column that leaves its dictionary leaves it for its whole range (cx-core-code#270
			// R1): the left column's chunks this range sealed before as a dictionary (at most
			// ~65,536 rows: the full-chunk judgement, the range's last seal or dict_push's bound
			// came by then) are re-sealed as utf8, once, so the range is utf8 in every chunk
			for t in gone {
				for c in 0 .. pt.cols.len {
					mut u := &cx.Column(unsafe { nil })
					for fi, fl in fields {
						if (fl.k == 0 || fl.k == 3 || fl.k == 4) && tcol[fl.field] == t {
							if isnil(u) {
								u = pt.cols[c][fi].as_utf8()
							}
							pt.cols[c][fi] = u
						}
					}
				}
			}
			pt.rows << r1 - r0
			pt.cols << cols
		}
		carry = total - end
		if carry > 0 {
			unsafe { vmemmove(buf, buf + end, carry) }
		}
		bytes += i64(end)
		rows += i64(r.records)
		if rows > 0 {
			per := bytes / rows + 1
			mut next := per * fused_load_rows
			if next > p.piece {
				next = p.piece
			}
			if next < fused_load_first_piece / 4 {
				next = fused_load_first_piece / 4
			}
			piece = int(next)
		}
	}
	return pt
}

// fused_load_one_dict re-indexes text field `fi`'s dictionary columns so that every chunk reads
// one dictionary (columnar.md §4.1, §4.4): the ranges' dictionaries united in range order
// (cx.dict_union), the first range with one read as it is, each other range re-indexed on its own
// thread. A range's text column keeps one dictionary that only grows, so its longest is the one
// every other of its chunks is a prefix of. A chunk sealed as plain strings stays plain.
fn fused_load_one_dict(mut parts []LoadPart, fi int) ? {
	mut dicts := []&cx.Column{}
	mut owner := []int{}
	for pi, pt in parts {
		mut best := &cx.Column(unsafe { nil })
		for cols in pt.cols {
			d := cols[fi].dictionary() or { continue }
			if isnil(best) || d.len() > best.len() {
				best = d
			}
		}
		if !isnil(best) {
			dicts << best
			owner << pi
		}
	}
	if dicts.len < 2 {
		return
	}
	u, maps := cx.dict_union(dicts)
	// cx-core-code#309 piece 124 (load_one_ptr): the first range onto the union too — its map is
	// the union's own first entries — so every chunk reads one dictionary, and a plan that keeps a
	// dictionary's work from the list's first chunk keeps it for every chunk
	d0 := if fused_load_one_ptr_env_off || g_fused_load_one_ptr_off { 1 } else { 0 }
	// cx-core-code#273 piece P1a: on the kept workers (fw_run), where each made a thread; each
	// worker writes its own part's columns (a part owns one dictionary)
	pcols := parts.map(it.cols)
	mut bad := u32(0)
	badp := &bad
	fw_run(dicts.len - d0, fn [pcols, owner, fi, u, maps, d0, badp] (k int) {
		di := k + d0
		pc := pcols[owner[di]]
		out := fused_load_reindex(pc, fi, u, maps[di])
		if out.len != pc.len {
			C.atomic_store_u32(badp, 1)
			return
		}
		for ci, c in out {
			unsafe {
				mut row := &&cx.Column(pc[ci].data)
				row[fi] = c
			}
		}
	})
	if bad != 0 {
		return none
	}
	if d0 == 0 {
		g_fused_load_one_ptr++
	}
}

// g_fused_load_one_ptr counts the text fields fused_load_one_dict loaded onto one dictionary for
// every chunk, the first range's included (cx-core-code#309 piece 124, fused_load_one_ptr_test.v).
// fused_load_one_ptr_env_off (CX_FUSED_LOAD_ONE_PTR=0) and g_fused_load_one_ptr_off (a test's):
// the first range keeps its own dictionary, a prefix of the union, as before (a measurement reads
// both).
__global g_fused_load_one_ptr = u64(0)
__global g_fused_load_one_ptr_off = false

const fused_load_one_ptr_env_off = os.getenv('CX_FUSED_LOAD_ONE_PTR') == '0'

// fused_load_count_dicts counts text field `fi`'s chunks, those that read a dictionary and the
// distinct dictionaries they read (g_fused_load_text_chunks, CX_FUSED_LOAD_STATS).
fn fused_load_count_dicts(parts []LoadPart, fi int, name string) {
	mut n := 0
	mut m := 0
	mut seen := []voidptr{}
	for pt in parts {
		for cols in pt.cols {
			n++
			d := cols[fi].dictionary() or { continue }
			m++
			p := d.values_ptr()
			if p !in seen {
				seen << p
			}
		}
	}
	g_fused_load_text_chunks += u64(n)
	g_fused_load_dict_chunks += u64(m)
	g_fused_load_dicts += u64(seen.len)
	if fused_load_stats_env {
		eprintln('fused-load: ${name} chunks ${n} dict ${m} dictionaries ${seen.len}')
	}
}

// fused_load_reindex answers field `fi`'s column of each of a range's chunks read through the
// united dictionary `u` (`remap`: the range's entries in `u`), or no columns when one refuses.
fn fused_load_reindex(cols [][]&cx.Column, fi int, u &cx.Column, remap []int) []&cx.Column {
	mut out := []&cx.Column{cap: cols.len}
	for cs in cols {
		c := cs[fi]
		if c.kind() != .dict {
			out << c
			continue
		}
		out << cx.column_over_dict(c, u, remap) or { return []&cx.Column{} }
	}
	return out
}

// fused_load_pow10 — the powers of ten a double holds exactly
const fused_load_pow10 = [1.0e0, 1.0e1, 1.0e2, 1.0e3, 1.0e4, 1.0e5, 1.0e6, 1.0e7, 1.0e8, 1.0e9,
	1.0e10, 1.0e11, 1.0e12, 1.0e13, 1.0e14, 1.0e15, 1.0e16, 1.0e17, 1.0e18, 1.0e19, 1.0e20, 1.0e21,
	1.0e22]

// fused_load_float_fast is [cast TEXT :float] of a plain decimal — an optional sign, digits, an
// optional point and digits, at most 15 digits in all, no exponent, no `_`, no space — or none
// (parse_float_string answers then). Its mantissa (< 10^15 < 2^53) and the power of ten are both
// exact doubles, so the one division is the correctly rounded value f64_nearest answers (Clinger's
// fast path).
fn fused_load_float_fast(s string) ?f64 {
	mut i := 0
	mut neg := false
	if s.len > 0 && (s[0] == `-` || s[0] == `+`) {
		neg = s[0] == `-`
		i = 1
	}
	mut mant := u64(0)
	mut digits := 0
	mut frac := 0
	mut point := false
	for ; i < s.len; i++ {
		c := s[i]
		if c >= `0` && c <= `9` {
			mant = mant * 10 + u64(c - `0`)
			digits++
			if point {
				frac++
			}
		} else if c == `.` && !point {
			point = true
		} else {
			return none
		}
	}
	if digits == 0 || digits > 15 {
		return none
	}
	v := f64(mant) / fused_load_pow10[frac]
	return if neg { -v } else { v }
}

// fused_load_cast_one answers the cast of one cell's text: (value, a null cell, refused).
fn fused_load_cast_one(s string, k u8, nullable bool, declared bool) (i64, f64, bool, bool) {
	if nullable && s == '' {
		return 0, 0.0, false, false
	}
	if declared {
		// a declared :int of csv:rows-with-schema reads as its walker reads it (csv_int_field)
		v := csv_int_field(s) or { return 0, 0.0, true, true }
		return v, 0.0, true, false
	}
	if k == 1 {
		v := fused_int_of(s) or { return 0, 0.0, true, true }
		return v, 0.0, true, false
	}
	if fv := fused_load_float_fast(s) {
		return 0, fv, true, false
	}
	r := parse_float_string(s)
	if is_err_value(r) || !r.is_scalar_node() || r.scalar_value().kind() != .float_kind {
		return 0, 0.0, true, true
	}
	return 0, r.scalar_value().float_value(), true, false
}

// LoadScratch is a range's buffers for its cast columns' values and validity, reused from column
// to column (the sealed column copies them).
struct LoadScratch {
mut:
	ints  []i64
	flts  []f64
	valid []bool
}

// fused_load_cells_column answers cast field `fl`'s column over rows [r0, r1) of a piece's cells,
// each cell parsed from the text where it lies, or none when a cast refuses. The validity is kept
// from the first null cell on.
@[direct_array_access]
fn fused_load_cells_column(buf &u8, cells &cx.CsvCells, r0 int, r1 int, fl LoadField, mut s LoadScratch) ?&cx.Column {
	n := r1 - r0
	if fl.k == 1 && s.ints.len < n {
		s.ints = []i64{len: n}
	}
	if fl.k == 2 && s.flts.len < n {
		s.flts = []f64{len: n}
	}
	mut nulls := false
	for i in 0 .. n {
		x, y := cells.cell(r0 + i, fl.field)
		if fl.pattern != '' && !(fl.nullable && y == x) {
			// a declared pattern is checked on the field's text before it is converted, as the
			// walker checks it (csv_schema_field)
			hit := fused_pat_text(fl.pattern, unsafe { tos(buf + x, y - x) }) or {
				false
			}
			if !hit {
				return none
			}
		}
		iv, fv, ok, bad := fused_load_cast_one(unsafe { tos(buf + x, y - x) }, fl.k, fl.nullable,
			fl.declared)
		if bad {
			return none
		}
		if fl.k == 1 {
			s.ints[i] = iv
		} else {
			s.flts[i] = fv
		}
		if !ok && !nulls {
			nulls = true
			if s.valid.len < n {
				s.valid = []bool{len: n}
			}
			for v in 0 .. i {
				s.valid[v] = true
			}
		}
		if nulls {
			s.valid[i] = ok
		}
	}
	col := if fl.k == 1 { cx.column_of_ints(s.ints[..n]) } else { cx.column_of_floats(s.flts[..n]) }
	return if nulls { cx.column_with_nulls(col, s.valid[..n]) } else { col }
}

// eval_for_comp_fused_load answers `f` (columnar_for_sink_ok) loaded by the plain reader into
// columns, or none (the reader's builder walk runs it).
fn eval_for_comp_fused_load(f cx.ProgramForComp, mut env MatchEnv, mut pr PlanRun) ?cx.Node {
	p, fields := fused_load_plan(f, mut env)?
	// the file's byte ranges, each starting at a line start, each read by its own thread into its
	// own builder (columnar.md §4.4); a range is at least fused_load_range_min bytes
	span := p.size - p.start
	t := if g_fused_workers > 0 {
		g_fused_workers
	} else {
		fused_workers(int(span / fused_load_range_min))
	}
	cut := fused_line_cuts(&p, t)?
	mut parts := []LoadPart{}
	if t == 1 {
		parts << fused_load_part(&p, fields, cut[0], cut[1])
	} else {
		// cx-core-code#273 piece P1a: the parts run on the kept workers (fw_run), which the load
		// starts for the passes after it, where each part was a thread of its own
		parts = []LoadPart{len: t}
		lpp := unsafe { &LoadPart(parts.data) }
		pp := &p
		fw_run(t, fn [lpp, pp, fields, cut] (k int) {
			unsafe {
				lpp[k] = fused_load_part(pp, fields, cut[k], cut[k + 1])
			}
		})
	}
	// the workers of the passes after the load (piece P1a): started now, outside the program's
	// statements over the list
	// CX_FUSED_POOL_WIDE=1: at the widest pass's part count (fw_pool_load_width)
	fw_pool_start(fw_pool_load_width(fused_workers(fw_pool_max)))
	mut total := 0
	for pt in parts {
		if pt.bail {
			return none
		}
		for n in pt.rows {
			total += n
		}
	}
	if total < fused_floor() {
		return none
	}
	for fi, fl in fields {
		if fl.k == 0 || fl.k == 3 || fl.k == 4 {
			fused_load_one_dict(mut parts, fi)?
		}
	}
	for fi, fl in fields {
		if fl.k == 0 || fl.k == 3 || fl.k == 4 {
			fused_load_count_dicts(parts, fi, fl.name)
		}
	}
	names := fields.map(it.name)
	mut chunks := []&cx.Chunk{}
	mut nrows := 0
	for pt in parts {
		for ci, cols in pt.cols {
			chunks << cx.chunk_over(names, cols, pt.rows[ci])?
			nrows += pt.rows[ci]
		}
	}
	// cx-core-code#309 slice B2: a big table's load makes the statement arena's reserve resident
	st_load_rows(nrows)
	pr.fused = true
	pr.cores = t
	pr.set(0, 'kernel', 'scan')
	pr.set(1, 'kernel', 'cast')
	pr.columns = names
	g_fused_runs++
	g_fused_load_runs++
	g_fused_load_threads_at = stdatomic.load_u64(&g_fused_threads)
	name := if f.outer_form == .array { arr_marker_name } else { '' }
	return cx.mk_shaped_record_list(name, cx.list_of_chunks(chunks))
}
