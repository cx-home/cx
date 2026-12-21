module store

// store_pgcat.v — the standard pg_catalog over the Postgres wire listener
// (cx-platform-store#92; store.md §6.6). Tools such as DBeaver, psql's \d
// family and the PostgreSQL JDBC driver's DatabaseMetaData build their trees
// from pg_catalog with full PostgreSQL SQL (joins, CASE, regular-expression
// operators, ::casts, ANY, subqueries). A catalog statement therefore runs in
// a small SQL engine — the SQLite the product already links — over every
// PostgreSQL 16 pg_catalog relation (store_pgcat_schema.v, generated from a
// real server), whose rows are rebuilt for that one statement from the
// mount's documents (the same per-query view information_schema uses: an
// element name carrying an attribute is a `public` table, its attributes the
// columns). This file holds what needs no engine: the per-query view, the
// routing test, and the rewrite of PostgreSQL's dialect into the engine's.
// Never authority: the catalog is derived and dropped after the statement.

import code { is_err_value, render_canonical }
import cx

// PgcatTable is one `public` table of the per-query view.
pub struct PgcatTable {
pub mut:
	name     string
	cols     []string
	types    []string // 'bigint' | 'numeric' | 'boolean' | 'text'
	notnull  []bool
	rows     int
}

// PgcatView is what one catalog statement sees: the mount (the database),
// the session's user and backend id, and the tables the session may read.
pub struct PgcatView {
pub mut:
	db       string
	user     string
	pid      int
	tables   []PgcatTable
	settings map[string]string
}

// PgcatResult is a catalog statement's answer, text format.
pub struct PgcatResult {
pub mut:
	cols []string
	oids []int
	rows [][]?string
}

// pgcat_view derives the per-query view from the mount's catalog summary
// (store_sql_catalog_summary: kept for the mount's document set — no document is
// read while the mount holds the same documents).
pub fn pgcat_view(local cx.Node) !PgcatView {
	cat := store_sql_catalog_summary(local)!
	mut v := PgcatView{}
	for t in cat.order {
		mut tb := PgcatTable{
			name: t
			rows: cat.counts[t]
		}
		for c in cat.cols[t] {
			tb.cols << c
			tb.types << sql_catalog_type(cat.vals[t][c])
			tb.notnull << (cat.present[t][c] >= cat.counts[t])
		}
		v.tables << tb
	}
	return v
}

// ── routing ──────────────────────────────────────────────────────────────────

// the functions that make a statement a catalog statement even without a
// pg_catalog relation (tools call them bare: `SELECT current_schemas(false)`)
const pgcat_route_fns = ['format_type', 'current_schemas', 'has_table_privilege',
	'has_schema_privilege', 'has_database_privilege', 'has_column_privilege',
	'has_any_column_privilege', 'obj_description', 'col_description', 'shobj_description',
	'current_setting', 'set_config', 'array_to_string', 'array_length', 'array_upper']

// pgcat_is_catalog: the statement reads pg_catalog — it names a pg_catalog
// relation or a catalog function — or is a SELECT with no FROM that the
// subset does not answer (a tool's `SELECT 1`, `SELECT current_schema(),
// session_user`).
pub fn pgcat_is_catalog(q string) bool {
	toks := pgcat_lex(q) or { return false }
	if toks.len == 0 {
		return false
	}
	first := toks[0].low()
	if first !in ['select', 'with', '('] {
		return false
	}
	mut has_from := false
	for i, t in toks {
		if t.kind != .id {
			continue
		}
		l := t.low()
		if l == 'from' {
			has_from = true
		}
		if l == 'pg_catalog' && i + 1 < toks.len && toks[i + 1].text == '.' {
			return true
		}
		if l.starts_with('pg_') && pgcat_rel_known(l) {
			return true
		}
		if l.starts_with('pg_') && i + 1 < toks.len && toks[i + 1].text == '(' {
			return true
		}
		if l in pgcat_route_fns && i + 1 < toks.len && toks[i + 1].text == '(' {
			return true
		}
	}
	return !has_from
}

// pgcat_reads_tables: the statement may read the mount's tables — anything but a
// SELECT with no FROM that names no pg_ identifier and no catalog function (a tool's
// `SELECT 1`, `SELECT current_schema(), session_user`, `SELECT version()`), which is
// answered over a view with no tables and reads no document (cx-platform-store#101).
pub fn pgcat_reads_tables(q string) bool {
	toks := pgcat_lex(q) or { return true }
	if toks.len == 0 || toks[0].low() != 'select' {
		return true
	}
	for t in toks {
		if t.kind != .id {
			continue
		}
		l := t.low()
		if l == 'from' || l.starts_with('pg_') || l in pgcat_route_fns
			|| l == 'information_schema' {
			return true
		}
	}
	return false
}

fn pgcat_rel_known(name string) bool {
	for r in pgcat_relations {
		if r.all_before('|') == name {
			return true
		}
	}
	return false
}

// ── the lexer ────────────────────────────────────────────────────────────────

enum PgTokKind {
	id
	qid
	str
	num
	param
	op
}

struct PgTok {
	kind PgTokKind
	text string // an identifier as written; a string's VALUE (unescaped)
}

fn (t PgTok) low() string {
	return if t.kind == .id { t.text.to_lower() } else { t.text }
}

fn (t PgTok) is(word string) bool {
	return t.kind == .id && t.text.to_lower() == word
}

fn pgcat_lex(q string) ![]PgTok {
	mut out := []PgTok{}
	b := q.bytes()
	mut i := 0
	for i < b.len {
		c := b[i]
		if c == ` ` || c == `\t` || c == `\n` || c == `\r` || c == `\f` {
			i++
			continue
		}
		if c == `-` && i + 1 < b.len && b[i + 1] == `-` {
			for i < b.len && b[i] != `\n` {
				i++
			}
			continue
		}
		if c == `/` && i + 1 < b.len && b[i + 1] == `*` {
			mut depth := 0
			for i < b.len {
				if b[i] == `/` && i + 1 < b.len && b[i + 1] == `*` {
					depth++
					i += 2
					continue
				}
				if b[i] == `*` && i + 1 < b.len && b[i + 1] == `/` {
					depth--
					i += 2
					if depth == 0 {
						break
					}
					continue
				}
				i++
			}
			continue
		}
		// E'…' (backslash escapes) and '…'
		if (c == `E` || c == `e`) && i + 1 < b.len && b[i + 1] == `'` {
			i += 2
			mut s := []u8{}
			for {
				if i >= b.len {
					return error('unterminated string literal')
				}
				if b[i] == `\\` && i + 1 < b.len {
					n := b[i + 1]
					s << match n {
						`n` { u8(`\n`) }
						`t` { u8(`\t`) }
						`r` { u8(`\r`) }
						`b` { u8(8) }
						`f` { u8(12) }
						else { n }
					}
					i += 2
					continue
				}
				if b[i] == `'` {
					if i + 1 < b.len && b[i + 1] == `'` {
						s << `'`
						i += 2
						continue
					}
					i++
					break
				}
				s << b[i]
				i++
			}
			out << PgTok{.str, s.bytestr()}
			continue
		}
		if c == `'` {
			i++
			mut s := []u8{}
			for {
				if i >= b.len {
					return error('unterminated string literal')
				}
				if b[i] == `'` {
					if i + 1 < b.len && b[i + 1] == `'` {
						s << `'`
						i += 2
						continue
					}
					i++
					break
				}
				s << b[i]
				i++
			}
			out << PgTok{.str, s.bytestr()}
			continue
		}
		if c == `"` {
			i++
			mut s := []u8{}
			for {
				if i >= b.len {
					return error('unterminated quoted identifier')
				}
				if b[i] == `"` {
					if i + 1 < b.len && b[i + 1] == `"` {
						s << `"`
						i += 2
						continue
					}
					i++
					break
				}
				s << b[i]
				i++
			}
			out << PgTok{.qid, s.bytestr()}
			continue
		}
		if c == `$` && i + 1 < b.len && b[i + 1].is_digit() {
			mut j := i + 1
			for j < b.len && b[j].is_digit() {
				j++
			}
			out << PgTok{.param, b[i + 1..j].bytestr()}
			i = j
			continue
		}
		if c.is_digit() || (c == `.` && i + 1 < b.len && b[i + 1].is_digit()) {
			mut j := i
			for j < b.len && (b[j].is_digit() || b[j] == `.`
				|| ((b[j] == `e` || b[j] == `E`) && j + 1 < b.len && (b[j + 1].is_digit()
				|| b[j + 1] == `-` || b[j + 1] == `+`))) {
				if b[j] == `e` || b[j] == `E` {
					j++
				}
				j++
			}
			out << PgTok{.num, b[i..j].bytestr()}
			i = j
			continue
		}
		if c.is_letter() || c == `_` || c >= 0x80 {
			mut j := i
			for j < b.len && (b[j].is_letter() || b[j].is_digit() || b[j] == `_` || b[j] == `$`
				|| b[j] >= 0x80) {
				j++
			}
			out << PgTok{.id, b[i..j].bytestr()}
			i = j
			continue
		}
		// operators: the longest of the multi-character ones PostgreSQL's
		// catalog SQL uses, else one character
		mut matched := false
		for op in ['!~~*', '!~~', '!~*', '~~*', '::', '<>', '!=', '<=', '>=', '||', '!~', '~*', '~~',
			'->>', '->'] {
			if i + op.len <= b.len && b[i..i + op.len].bytestr() == op {
				out << PgTok{.op, op}
				i += op.len
				matched = true
				break
			}
		}
		if matched {
			continue
		}
		out << PgTok{.op, c.ascii_str()}
		i++
	}
	return out
}

// ── the rewrite: PostgreSQL's dialect -> the engine's ────────────────────────

fn pgcat_quote_str(s string) string {
	return "'" + s.replace("'", "''") + "'"
}

fn pgcat_tok_sql(t PgTok) string {
	return match t.kind {
		.str { pgcat_quote_str(t.text) }
		.qid { '"' + t.text.replace('"', '""') + '"' }
		.param { '?' + t.text }
		else { t.text }
	}
}

fn pgcat_join(toks []PgTok) string {
	return toks.map(pgcat_tok_sql(it)).join(' ')
}

// pgcat_match: the index of the token closing the group opened at `at`.
fn pgcat_match(toks []PgTok, at int) int {
	open := toks[at].text
	close := if open == '(' { ')' } else { ']' }
	mut depth := 0
	for k := at; k < toks.len; k++ {
		if toks[k].kind == .op {
			if toks[k].text == open {
				depth++
			} else if toks[k].text == close {
				depth--
				if depth == 0 {
					return k
				}
			}
		}
	}
	return toks.len - 1
}

// pgcat_split_commas splits a token run on its top-level commas.
fn pgcat_split_commas(toks []PgTok) [][]PgTok {
	mut parts := [][]PgTok{}
	mut cur := []PgTok{}
	mut depth := 0
	for t in toks {
		if t.kind == .op && (t.text == '(' || t.text == '[') {
			depth++
		} else if t.kind == .op && (t.text == ')' || t.text == ']') {
			depth--
		}
		if depth == 0 && t.kind == .op && t.text == ',' {
			parts << cur
			cur = []PgTok{}
			continue
		}
		cur << t
	}
	parts << cur
	return parts
}

// pgcat_primary_start: where the primary expression ending `out` begins (a
// literal, a parameter, a dotted name, a call, a parenthesized group, a
// subscript) — what a `::` cast or an `= ANY` applies to.
fn pgcat_primary_start(out []PgTok) int {
	if out.len == 0 {
		return 0
	}
	mut k := out.len - 1
	last := out[k]
	if last.kind == .op && (last.text == ')' || last.text == ']') {
		open := if last.text == ')' { '(' } else { '[' }
		mut depth := 0
		for k >= 0 {
			if out[k].kind == .op && out[k].text == last.text {
				depth++
			} else if out[k].kind == .op && out[k].text == open {
				depth--
				if depth == 0 {
					break
				}
			}
			k--
		}
		if k > 0 && out[k - 1].kind in [.id, .qid] && !pgcat_is_keyword(out[k - 1]) {
			k--
		} else if k > 0 && out[k - 1].kind == .op && out[k - 1].text == ')' && open == '[' {
			return pgcat_primary_start(out[..k])
		} else {
			return k
		}
	}
	// a dotted name: a.b.c
	for k >= 2 && out[k - 1].kind == .op && out[k - 1].text == '.' && out[k - 2].kind in [.id, .qid] {
		k -= 2
	}
	return k
}

const pgcat_keywords = ['select', 'from', 'where', 'and', 'or', 'not', 'in', 'is', 'as', 'on',
	'join', 'left', 'right', 'inner', 'outer', 'case', 'when', 'then', 'else', 'end', 'union',
	'all', 'any', 'exists', 'by', 'order', 'group', 'having', 'limit', 'offset', 'like', 'between',
	'null', 'distinct', 'values', 'with', 'array', 'over']

fn pgcat_is_keyword(t PgTok) bool {
	return t.kind == .id && t.text.to_lower() in pgcat_keywords && t.text.to_lower() !in ['left', 'right']
}

// pgcat_cast_call: the engine's spelling of `expr::type`.
fn pgcat_cast_call(prim []PgTok, ty string) []PgTok {
	inner := prim
	base := ty.trim_left('_').all_before('(').trim_space()
	if ty.ends_with('[]') || ty.starts_with('_') || base in ['int2vector', 'oidvector', 'aclitem'] {
		return inner // arrays travel as their text form
	}
	fname := match base {
		'regclass' { 'pgcat_regclass' }
		'regtype' { 'pgcat_regtype' }
		'regnamespace' { 'pgcat_regnamespace' }
		'regproc', 'regprocedure' { 'pgcat_regproc' }
		'regrole' { 'pgcat_regrole' }
		'bool', 'boolean' { 'pgcat_bool' }
		'oid', 'int', 'int2', 'int4', 'int8', 'integer', 'bigint', 'smallint', 'xid', 'cid' { 'CAST:INTEGER' }
		'text', 'varchar', 'name', 'char', 'bpchar', 'character varying', 'character', 'citext' { 'pgcat_text' }
		'numeric', 'decimal', 'float4', 'float8', 'real', 'double precision' { 'CAST:REAL' }
		else { '' }
	}
	if fname == '' {
		return inner
	}
	mut out := []PgTok{}
	if fname.starts_with('CAST:') {
		out << PgTok{.id, 'CAST'}
		out << PgTok{.op, '('}
		out << inner
		out << PgTok{.id, 'AS'}
		out << PgTok{.id, fname.all_after(':')}
		out << PgTok{.op, ')'}
		return out
	}
	out << PgTok{.id, fname}
	out << PgTok{.op, '('}
	out << inner
	out << PgTok{.op, ')'}
	return out
}

// pgcat_read_type reads a type name at toks[i..]: (the name, the index after it).
fn pgcat_read_type(toks []PgTok, at int) (string, int) {
	mut i := at
	if i + 1 < toks.len && toks[i].is('pg_catalog') && toks[i + 1].text == '.' {
		i += 2
	}
	if i >= toks.len {
		return '', i
	}
	mut name := toks[i].text.to_lower()
	i++
	for multi in [['character', 'varying'], ['double', 'precision']] {
		if name == multi[0] && i < toks.len && toks[i].is(multi[1]) {
			name += ' ' + multi[1]
			i++
		}
	}
	if name in ['timestamp', 'time'] && i + 2 < toks.len && (toks[i].is('with')
		|| toks[i].is('without')) && toks[i + 1].is('time') && toks[i + 2].is('zone') {
		i += 3
	}
	if i < toks.len && toks[i].kind == .op && toks[i].text == '(' {
		i = pgcat_match(toks, i) + 1
	}
	for i + 1 < toks.len && toks[i].kind == .op && toks[i].text == '[' && toks[i + 1].text == ']' {
		name += '[]'
		i += 2
	}
	return name, i
}

// pgcat_kw_values: PostgreSQL's niladic session functions, spelled without
// parentheses (the store depends on no session symbol, RS-6: the one name is
// assembled, as pg_fn_session_user).
fn pgcat_kw_value(t PgTok, v PgcatView) ?string {
	if t.kind != .id {
		return none
	}
	l := t.text.to_lower()
	if l == 'current_user' || l == pg_fn_session_user || l == 'current_role' {
		return v.user
	}
	if l == 'current_catalog' {
		return v.db
	}
	if l == 'current_schema' {
		return 'public'
	}
	return none
}

// pgcat_rewrite turns one PostgreSQL statement into the engine's dialect.
pub fn pgcat_rewrite(q string, v PgcatView) !string {
	toks := pgcat_lex(q)!
	mut body := toks.clone()
	for body.len > 0 && body.last().kind == .op && body.last().text == ';' {
		body.delete_last()
	}
	return pgcat_join(pgcat_rw(pgcat_name_items(body), v)!)
}

// ── PostgreSQL's names for unnamed select items (FigureColname) ─────────────

const pgcat_list_end = ['from', 'where', 'group', 'order', 'limit', 'union', 'having', 'window',
	'offset', 'into', 'intersect', 'except', 'fetch', 'for']

const pgcat_bin_ops = ['=', '<>', '!=', '<', '>', '<=', '>=', '+', '-', '*', '/', '%', '||', '~',
	'!~', '~*', '!~*', '~~', '!~~', '->', '->>', '^']

const pgcat_bin_words = ['and', 'or', 'not', 'is', 'in', 'like', 'ilike', 'between', 'similar',
	'operator', 'isnull', 'notnull', 'overlaps', 'collate']

// pgcat_name_items gives every unnamed item of the statement's outermost
// select list the name PostgreSQL gives it (`AS "name"`), so the engine's
// columns are PostgreSQL's.
fn pgcat_name_items(toks []PgTok) []PgTok {
	mut depth := 0
	mut sel := -1
	for k, t in toks {
		if t.kind == .op && t.text == '(' {
			depth++
		} else if t.kind == .op && t.text == ')' {
			depth--
		} else if depth == 0 && t.is('select') {
			sel = k
			break
		}
	}
	if sel < 0 {
		return toks
	}
	mut start := sel + 1
	if start < toks.len && toks[start].is('distinct') {
		start++
		if start < toks.len && toks[start].is('on') && start + 1 < toks.len {
			start = pgcat_match(toks, start + 1) + 1
		}
	} else if start < toks.len && toks[start].is('all') {
		start++
	}
	mut end := toks.len
	depth = 0
	for k := start; k < toks.len; k++ {
		t := toks[k]
		if t.kind == .op && (t.text == '(' || t.text == '[') {
			depth++
		} else if t.kind == .op && (t.text == ')' || t.text == ']') {
			depth--
		} else if depth == 0 && t.kind == .id && t.text.to_lower() in pgcat_list_end {
			end = k
			break
		}
	}
	mut out := toks[..start].clone()
	items := pgcat_split_commas(toks[start..end])
	for n, it in items {
		if n > 0 {
			out << PgTok{.op, ','}
		}
		out << it
		if it.len == 0 || pgcat_has_alias(it) {
			continue
		}
		last := it.last()
		if last.kind == .op && last.text == '*' {
			continue
		}
		out << PgTok{.id, 'AS'}
		out << PgTok{.qid, pgcat_figure(it)}
	}
	out << toks[end..]
	return out
}

const pgcat_cmp_ops = ['=', '<>', '!=', '<', '>', '<=', '>=', '~', '!~', '~*', '!~*', '~~', '!~~']

const pgcat_bool_words = ['and', 'or', 'not', 'is', 'in', 'like', 'ilike', 'between', 'exists',
	'isnull', 'notnull', 'true', 'false']

// pgcat_is_bool_expr: the expression yields a boolean (a comparison, AND /
// OR / NOT, IS, IN, LIKE, a regular-expression match, a boolean literal).
fn pgcat_is_bool_expr(it []PgTok) bool {
	if it.len == 0 {
		return false
	}
	if it.len == 1 {
		return it[0].is('true') || it[0].is('false')
	}
	for k in pgcat_top_level(it) {
		t := it[k]
		if t.kind == .op && t.text in pgcat_cmp_ops {
			return true
		}
		if t.kind == .id && t.text.to_lower() in pgcat_bool_words {
			return true
		}
		// OPERATOR(pg_catalog.=) and friends
		if t.is('operator') && k + 1 < it.len && it[k + 1].text == '(' {
			close := pgcat_match(it, k + 1)
			if close > k + 1 && it[close - 1].kind == .op && it[close - 1].text in pgcat_cmp_ops {
				return true
			}
		}
	}
	if it[0].kind == .op && it[0].text == '(' && pgcat_match(it, 0) == it.len - 1 {
		return pgcat_is_bool_expr(it[1..it.len - 1])
	}
	return false
}

// pgcat_bool_names: the names of the select items, in any select list of
// the statement, whose expression is boolean — the engine answers them as
// 0 / 1, the wire as PostgreSQL's bool (t / f).
pub fn pgcat_bool_names(q string) []string {
	toks0 := pgcat_lex(q) or { return []string{} }
	toks := pgcat_name_items(toks0)
	mut out := []string{}
	for k, t in toks {
		if !t.is('as') || k + 1 >= toks.len || toks[k + 1].kind !in [.id, .qid] {
			continue
		}
		// the expression: back to the previous comma / SELECT at this depth
		mut depth := 0
		mut st := k - 1
		for st >= 0 {
			x := toks[st]
			if x.kind == .op && (x.text == ')' || x.text == ']') {
				depth++
			} else if x.kind == .op && (x.text == '(' || x.text == '[') {
				if depth == 0 {
					break
				}
				depth--
			} else if depth == 0 && ((x.kind == .op && x.text == ',') || x.is('select')
				|| x.is('distinct')) {
				break
			}
			st--
		}
		// CAST(x AS type) is not an alias
		if st >= 1 && toks[st].kind == .op && toks[st].text == '(' && toks[st - 1].is('cast') {
			continue
		}
		if pgcat_is_bool_expr(toks[st + 1..k]) {
			n := toks[k + 1]
			out << if n.kind == .id { n.text.to_lower() } else { n.text }
		}
	}
	return out
}

fn pgcat_has_alias(it []PgTok) bool {
	if it.len >= 2 && it[it.len - 2].is('as') {
		return true
	}
	if it.len >= 2 {
		l := it.last()
		p := it[it.len - 2]
		if (l.kind == .qid || (l.kind == .id && !pgcat_is_keyword(l)))
			&& !(p.kind == .op && p.text in ['.', '::']) && !(p.kind == .op && p.text in pgcat_bin_ops)
			&& !(p.kind == .id && p.text.to_lower() in pgcat_bin_words) && !(p.kind == .id && p.is('case')) {
			// `expr name`: an implicit alias follows a complete expression
			return p.kind in [.id, .qid, .str, .num, .param] || (p.kind == .op && p.text in [')', ']'])
		}
	}
	return false
}

// pgcat_top_level: the indices of the tokens at nesting depth 0 (parentheses,
// brackets, CASE … END).
fn pgcat_top_level(it []PgTok) []int {
	mut out := []int{}
	mut depth := 0
	for k, t in it {
		if t.kind == .op && (t.text == '(' || t.text == '[') {
			depth++
			continue
		}
		if t.kind == .op && (t.text == ')' || t.text == ']') {
			depth--
			continue
		}
		if t.is('case') {
			if depth == 0 {
				out << k
			}
			depth++
			continue
		}
		if t.is('end') {
			depth--
			continue
		}
		if depth == 0 {
			out << k
		}
	}
	return out
}

fn pgcat_figure(it []PgTok) string {
	if it.len == 0 {
		return '?column?'
	}
	top := pgcat_top_level(it)
	// a binary operator at the top: an expression PostgreSQL leaves unnamed
	for k in top {
		t := it[k]
		if k > 0 && t.kind == .op && t.text in pgcat_bin_ops {
			return '?column?'
		}
		if t.kind == .id && t.text.to_lower() in pgcat_bin_words {
			return '?column?'
		}
	}
	// expr::type — the argument's name, else the type's
	for k in top {
		if it[k].kind == .op && it[k].text == '::' {
			n := pgcat_figure(it[..k])
			if n != '?column?' {
				return n
			}
			ty, _ := pgcat_read_type(it, k + 1)
			mut last := it.len - 1
			for kk in top {
				if kk > k && it[kk].kind == .op && it[kk].text == '::' {
					last = kk
				}
			}
			if last != it.len - 1 {
				ty2, _ := pgcat_read_type(it, last + 1)
				return ty2.trim_right('[]')
			}
			return ty.trim_right('[]')
		}
	}
	f := it[0]
	// CASE … END: the ELSE's name, else "case"
	if f.is('case') && it.last().is('end') {
		mut depth := 0
		for k := 1; k < it.len - 1; k++ {
			t := it[k]
			if t.kind == .op && t.text == '(' {
				depth++
			} else if t.kind == .op && t.text == ')' {
				depth--
			} else if t.is('case') {
				depth++
			} else if t.is('end') {
				depth--
			} else if depth == 0 && t.is('else') {
				n := pgcat_figure(it[k + 1..it.len - 1])
				return if n == '?column?' { 'case' } else { n }
			}
		}
		return 'case'
	}
	// ( subquery ) — its first item's name; ( expr ) — the expression's
	if f.kind == .op && f.text == '(' && pgcat_match(it, 0) == it.len - 1 {
		inner := it[1..it.len - 1]
		if inner.len > 0 && inner[0].is('select') {
			named := pgcat_name_items(inner)
			sub := pgcat_split_commas(named[1..])
			if sub.len > 0 {
				first := sub[0]
				// the name the alias gave, else the item's own name
				mut items := []PgTok{}
				for t in first {
					if t.kind == .id && t.text.to_lower() in pgcat_list_end {
						break
					}
					items << t
				}
				if items.len >= 2 && items[items.len - 2].is('as') {
					return items.last().text
				}
				return pgcat_figure(items)
			}
		}
		return pgcat_figure(inner)
	}
	if f.is('array') {
		return 'array'
	}
	if f.is('exists') {
		return 'exists'
	}
	if f.is('true') || f.is('false') {
		return 'bool'
	}
	// a call: name ( … ), optionally schema-qualified
	mut k := 0
	for k + 2 < it.len && it[k + 1].kind == .op && it[k + 1].text == '.' {
		k += 2
	}
	if it[k].kind in [.id, .qid] && k + 1 < it.len && it[k + 1].kind == .op && it[k + 1].text == '('
		&& pgcat_match(it, k + 1) == it.len - 1 {
		return if it[k].kind == .id { it[k].text.to_lower() } else { it[k].text }
	}
	// a column reference: its last name
	last := it.last()
	if (last.kind == .id && !pgcat_is_keyword(last)) || last.kind == .qid {
		return if last.kind == .id { last.text.to_lower() } else { last.text }
	}
	// arr[i]: the array's name
	if last.kind == .op && last.text == ']' {
		mut d := 0
		for kk := it.len - 1; kk >= 0; kk-- {
			if it[kk].kind == .op && it[kk].text == ']' {
				d++
			} else if it[kk].kind == .op && it[kk].text == '[' {
				d--
				if d == 0 {
					return pgcat_figure(it[..kk])
				}
			}
		}
	}
	return '?column?'
}

fn pgcat_rw(toks []PgTok, v PgcatView) ![]PgTok {
	mut out := []PgTok{}
	mut i := 0
	for i < toks.len {
		t := toks[i]
		nxt := if i + 1 < toks.len { toks[i + 1] } else { PgTok{.op, ''} }
		// OPERATOR(pg_catalog.~) -> ~
		if t.is('operator') && nxt.text == '(' {
			close := pgcat_match(toks, i + 1)
			op := toks[close - 1]
			ops, ni := pgcat_rw_op(op, toks, close + 1)
			out << ops
			i = ni
			continue
		}
		if t.kind == .op && t.text in ['~', '!~', '~*', '!~*', '~~', '!~~', '~~*', '!~~*'] {
			ops, ni := pgcat_rw_op(t, toks, i + 1)
			out << ops
			i = ni
			continue
		}
		// pg_catalog.fn( -> fn(   (the engine has no schema-qualified functions)
		if (t.is('pg_catalog') || t.is('information_schema')) && nxt.text == '.'
			&& i + 3 < toks.len && toks[i + 3].text == '(' {
			i += 2
			continue
		}
		// (composite).field -> pgcat_field(composite, 'field')
		if t.kind == .op && t.text == '.' && out.len > 0 && out.last().kind == .op
			&& out.last().text == ')' && nxt.kind in [.id, .qid] {
			st := pgcat_primary_start(out)
			prim := out[st..].clone()
			out = out[..st].clone()
			out << PgTok{.id, 'pgcat_field'}
			out << PgTok{.op, '('}
			out << prim
			out << PgTok{.op, ','}
			out << PgTok{.str, nxt.text}
			out << PgTok{.op, ')'}
			i += 2
			continue
		}
		// COLLATE x  -> (dropped: names compare by their bytes)
		if t.is('collate') {
			i++
			if i < toks.len {
				i++
				if i + 1 < toks.len && toks[i].text == '.' {
					i += 2
				}
			}
			continue
		}
		// expr::type
		if t.kind == .op && t.text == '::' {
			ty, after := pgcat_read_type(toks, i + 1)
			st := pgcat_primary_start(out)
			prim := out[st..].clone()
			out = out[..st].clone()
			out << pgcat_cast_call(prim, ty)
			i = after
			continue
		}
		// CAST(expr AS type)
		if t.is('cast') && nxt.text == '(' {
			close := pgcat_match(toks, i + 1)
			inner := toks[i + 2..close]
			mut depth := 0
			mut as_at := -1
			for k, it in inner {
				if it.kind == .op && it.text == '(' {
					depth++
				} else if it.kind == .op && it.text == ')' {
					depth--
				} else if depth == 0 && it.is('as') {
					as_at = k
				}
			}
			if as_at > 0 {
				ty, _ := pgcat_read_type(inner, as_at + 1)
				out << pgcat_cast_call(pgcat_wrap_group(pgcat_rw(inner[..as_at], v)!), ty)
				i = close + 1
				continue
			}
		}
		// x = ANY (arr | subquery), x <> ALL (…)
		if (t.is('any') || t.is('all') || t.is('some')) && nxt.text == '(' && out.len > 0
			&& out.last().kind == .op && out.last().text in ['=', '<>', '!='] {
			cmp := out.last().text
			out.delete_last()
			close := pgcat_match(toks, i + 1)
			inner := toks[i + 2..close]
			want_neg := cmp != '='
			if inner.len > 0 && (inner[0].is('select') || inner[0].is('values')
				|| inner[0].is('with')) {
				if want_neg {
					out << PgTok{.id, 'NOT'}
				}
				out << PgTok{.id, 'IN'}
				out << PgTok{.op, '('}
				out << pgcat_rw(inner, v)!
				out << PgTok{.op, ')'}
			} else {
				st := pgcat_primary_start(out)
				prim := out[st..].clone()
				out = out[..st].clone()
				if want_neg {
					out << PgTok{.id, 'NOT'}
				}
				out << PgTok{.id, 'pgcat_any_eq'}
				out << PgTok{.op, '('}
				out << prim
				out << PgTok{.op, ','}
				out << pgcat_rw(inner, v)!
				out << PgTok{.op, ')'}
			}
			i = close + 1
			continue
		}
		// ARRAY[a, b] -> pgcat_array(a, b); ARRAY(SELECT …) -> a CTE folded to text
		if t.is('array') && nxt.text == '[' {
			close := pgcat_match(toks, i + 1)
			out << PgTok{.id, 'pgcat_array'}
			out << PgTok{.op, '('}
			out << pgcat_rw(toks[i + 2..close], v)!
			out << PgTok{.op, ')'}
			i = close + 1
			continue
		}
		if t.is('array') && nxt.text == '(' {
			close := pgcat_match(toks, i + 1)
			sub := pgcat_join(pgcat_rw(toks[i + 2..close], v)!)
			out << pgcat_lex('(WITH pgcat_a(c) AS (${sub}) SELECT pgcat_braces(group_concat(c, \',\')) FROM pgcat_a)')!
			i = close + 1
			continue
		}
		// arr[i] -> pgcat_elem(arr, i)   (in the engine `[` quotes a name)
		if t.kind == .op && t.text == '[' && out.len > 0 && (out.last().kind in [.id, .qid]
			|| (out.last().kind == .op && out.last().text == ')')) {
			close := pgcat_match(toks, i)
			st := pgcat_primary_start(out)
			prim := out[st..].clone()
			out = out[..st].clone()
			out << PgTok{.id, 'pgcat_elem'}
			out << PgTok{.op, '('}
			out << prim
			out << PgTok{.op, ','}
			out << pgcat_rw(toks[i + 1..close], v)!
			out << PgTok{.op, ')'}
			i = close + 1
			continue
		}
		// generate_series(a, b) in FROM -> rows of the engine's series table
		if t.is('generate_series') && nxt.text == '(' {
			close := pgcat_match(toks, i + 1)
			args := pgcat_split_commas(toks[i + 2..close])
			if args.len >= 2 {
				a := pgcat_join(pgcat_rw(args[0], v)!)
				b := pgcat_join(pgcat_rw(args[1], v)!)
				// PostgreSQL lets the alias of a function in FROM name its column
				mut col := 'generate_series'
				mut at := close + 1
				if at < toks.len && toks[at].is('as') {
					at++
				}
				mut alias := ''
				if at < toks.len && toks[at].kind in [.id, .qid] && !pgcat_is_keyword(toks[at])
					&& toks[at].text.to_lower() !in pgcat_list_end && !toks[at].is('join') {
					col = toks[at].text
					alias = toks[at].text
					// alias(col): the column list names the column
					if at + 3 < toks.len && toks[at + 1].text == '(' && toks[at + 3].text == ')' {
						col = toks[at + 2].text
					}
				}
				out << pgcat_lex('(SELECT value AS "${col}" FROM pgcat_series WHERE value >= (${a}) AND value <= (${b}))')!
				i = close + 1
				if alias != '' && col != alias {
					// keep the alias, drop its column list
					if i < toks.len && toks[i].is('as') {
						i++
					}
					out << toks[i]
					i += 4
				}
				continue
			}
		}
		// set-returning catalog functions used as relations
		if t.is('pg_get_keywords') && nxt.text == '(' {
			out << PgTok{.id, 'pg_get_keywords'}
			i = pgcat_match(toks, i + 1) + 1
			continue
		}
		if t.is('string_agg') && nxt.text == '(' {
			out << PgTok{.id, 'group_concat'}
			i++
			continue
		}
		if t.is('array_agg') && nxt.text == '(' {
			close := pgcat_match(toks, i + 1)
			out << pgcat_lex('pgcat_braces(group_concat(')!
			out << pgcat_rw(toks[i + 2..close], v)!
			out << pgcat_lex(", ','))")!
			i = close + 1
			continue
		}
		if t.is('ilike') {
			out << PgTok{.id, 'LIKE'}
			i++
			continue
		}
		// IS [NOT] DISTINCT FROM
		if t.is('is') && nxt.is('distinct') && i + 2 < toks.len && toks[i + 2].is('from') {
			out << PgTok{.id, 'IS'}
			out << PgTok{.id, 'NOT'}
			i += 3
			continue
		}
		if t.is('is') && nxt.is('not') && i + 3 < toks.len && toks[i + 2].is('distinct')
			&& toks[i + 3].is('from') {
			out << PgTok{.id, 'IS'}
			i += 4
			continue
		}
		// niladic session functions
		prev_dot := out.len > 0 && out.last().kind == .op && out.last().text == '.'
		if !prev_dot && nxt.text != '(' && nxt.text != '.' {
			if kv := pgcat_kw_value(t, v) {
				out << PgTok{.str, kv}
				i++
				continue
			}
		}
		// "name"( -> name(   (a quoted function name)
		if t.kind == .qid && nxt.text == '(' {
			out << PgTok{.id, t.text}
			i++
			continue
		}
		// a group: rewrite its inside
		if t.kind == .op && t.text == '(' {
			close := pgcat_match(toks, i)
			out << PgTok{.op, '('}
			out << pgcat_rw(toks[i + 1..close], v)!
			out << PgTok{.op, ')'}
			i = close + 1
			continue
		}
		out << t
		i++
	}
	return out
}

fn pgcat_wrap_group(toks []PgTok) []PgTok {
	mut out := [PgTok{.op, '('}]
	out << toks
	out << PgTok{.op, ')'}
	return out
}

// pgcat_rw_op: a regular-expression / LIKE operator; `i` is past it. A
// case-insensitive match marks its literal pattern with a \x01 prefix the
// engine's regexp() reads.
fn pgcat_rw_op(op PgTok, toks []PgTok, at int) ([]PgTok, int) {
	mut i := at
	mut out := []PgTok{}
	o := op.text
	if o !in ['~', '!~', '~*', '!~*', '~~', '!~~', '~~*', '!~~*'] {
		out << op // OPERATOR(pg_catalog.=) and the like: the operator itself
		return out, at
	}
	neg := o.starts_with('!')
	ci := o.ends_with('*')
	like := o.contains('~~')
	if neg {
		out << PgTok{.id, 'NOT'}
	}
	out << PgTok{.id, if like { 'LIKE' } else { 'REGEXP' }}
	if ci && !like && i < toks.len && toks[i].kind == .str {
		out << PgTok{.str, '\x01' + toks[i].text}
		i++
	}
	return out, i
}
