module store

import code { MatchEnv, is_err_value, mk_attr, mk_err, render_canonical }
import cx
import rand
import time

// store_sql.v — the SQL read facade, translation rung (store.md §6.6;
// cx-private#800 member 4, #786). A SQL SELECT is TRANSLATED into one quoted
// planar comprehension (code.md §7.8) and executed by the shipped planar
// query path — locally, or over the wire as `query comp=` — so the facade
// adds no second executor, no second source of truth and no second
// identity: a SQL query IS a planar query, plan-addressed, authorized over
// its extracted slice set, cached and refused exactly as one. The planar
// algebra carries the whole read ladder natively: σ ([where]), π ([yield]),
// ⋈ (generators + [where]), γ ([group-by] + aggregates over $group), ω
// ([window], §7.2a), τ ([order-by]) and λ ([take]/[drop]) — which is the
// long-term reading of #786's rung 2 (no embedded off-the-shelf executor).
//
// Mapping. A table is the documents' elements of that name — `FROM orders o`
// is `[in $o [$store:source $srv "//orders"]]`; a column is an attribute —
// `o.total` is `$o@total`; SQL NULL is ABSENCE (the planar algebra's NULL
// duality: an element without the attribute), so a comparison with a NULL
// holds for no row, `IS NULL` is `[$empty …]`, COUNT(col) counts the rows
// that carry it. Unquoted identifiers fold to lower case, "quoted" ones keep
// theirs. Rows answer as `[row NAME=value …]`, NAME the alias or the column.
//
// Everything outside the subset refuses BY NAME, cx-err:CXER5012 (the
// refuse-to-lie posture of an unsupported store query) — never a partial or
// silently re-read query. Out, by design: writes (INSERT/UPDATE/DELETE —
// the bounded write side is a later rung), DISTINCT, LIKE, subqueries, outer
// joins, set operations, NULLS FIRST/LAST, and a RANGE frame (the facade's
// frames are ROWS; an aggregate window with ORDER BY and no frame clause —
// SQL's peer-RANGE default — refuses and asks for an explicit ROWS frame).

const sql_err = 'cx-err:CXER5012'

struct SqlTok {
	kind string // 'id' 'qid' 'str' 'num' 'op' 'eof'
	text string
	pos  int
}

fn sql_refuse(msg string) cx.Node {
	return mk_err(sql_err, 'E_XSP_STORE_UNSUPPORTED: sql — ${msg} (store.md §6.6)')
}

fn sql_lex(src string) ![]SqlTok {
	mut out := []SqlTok{}
	mut i := 0
	for i < src.len {
		c := src[i]
		if c == ` ` || c == `\t` || c == `\n` || c == `\r` {
			i++
			continue
		}
		if c == `-` && i + 1 < src.len && src[i + 1] == `-` {
			for i < src.len && src[i] != `\n` {
				i++
			}
			continue
		}
		start := i
		if c.is_letter() || c == `_` {
			for i < src.len && (src[i].is_letter() || src[i].is_digit() || src[i] == `_`) {
				i++
			}
			out << SqlTok{'id', src[start..i], start}
			continue
		}
		if c == `$` && i + 1 < src.len && src[i + 1].is_digit() {
			i++
			for i < src.len && src[i].is_digit() {
				i++
			}
			out << SqlTok{'param', src[start + 1..i], start}
			continue
		}
		if c.is_digit() {
			for i < src.len && src[i].is_digit() {
				i++
			}
			if i + 1 < src.len && src[i] == `.` && src[i + 1].is_digit() {
				i++
				for i < src.len && src[i].is_digit() {
					i++
				}
			}
			out << SqlTok{'num', src[start..i], start}
			continue
		}
		if c == `'` || c == `"` {
			q := c
			i++
			mut sb := []u8{}
			mut closed := false
			for i < src.len {
				if src[i] == q {
					if i + 1 < src.len && src[i + 1] == q {
						sb << q
						i += 2
						continue
					}
					i++
					closed = true
					break
				}
				sb << src[i]
				i++
			}
			if !closed {
				return error('an unterminated ${if q == `'` { 'string' } else { 'quoted identifier' }} at ${start}')
			}
			out << SqlTok{if q == `'` { 'str' } else { 'qid' }, sb.bytestr(), start}
			continue
		}
		two := if i + 1 < src.len { src[i..i + 2] } else { '' }
		if two in ['<=', '>=', '<>', '!=', '||'] {
			out << SqlTok{'op', two, start}
			i += 2
			continue
		}
		if c in [`=`, `<`, `>`, `,`, `(`, `)`, `*`, `.`, `+`, `-`, `/`, `%`, `;`] {
			out << SqlTok{'op', c.ascii_str(), start}
			i++
			continue
		}
		return error('an unexpected character `${c.ascii_str()}` at ${start}')
	}
	out << SqlTok{'eof', '', src.len}
	return out
}

// ── the AST ──────────────────────────────────────────────────────────────────

struct SqlExpr {
mut:
	kind string // col lit bin un fn star isnull in between
	op   string
	// col: tbl ('' when unqualified) + name; lit: text (+ is_str); fn: name +
	// args (+ star for COUNT(*)) + over
	tbl    string
	name   string
	text   string
	is_str bool
	args   []SqlExpr
	not    bool
	over   ?SqlOver
}

struct SqlOver {
mut:
	partition []SqlExpr
	order     []SqlOrder
	has_frame bool
	lo        string // 'u' unbounded, else a signed offset
	hi        string
}

struct SqlOrder {
mut:
	e    SqlExpr
	desc bool
}

struct SqlItem {
mut:
	e     SqlExpr
	alias string
}

struct SqlTable {
	name   string
	alias  string
	schema string // '' / 'public' (the documents) or 'information_schema'
mut:
	on int = -1 // a JOIN's table: its ON condition's index in SqlSelect.joins
}

struct SqlSelect {
mut:
	star    bool
	items   []SqlItem
	tables  []SqlTable
	joins   []SqlExpr // INNER JOIN … ON conditions (cx-platform-store#93: an equality is the [join] key)
	where   ?SqlExpr
	group   []SqlExpr
	having  ?SqlExpr
	order   []SqlOrder
	limit   string
	offset  string
}

struct SqlParser {
	toks []SqlTok
	// cx-private#1844: an extended-protocol statement's bound parameters —
	// `$n` reads params[n-1] as a literal: a number when its declared type is
	// numeric (or undeclared and the text is an exact numeral), else a string.
	params []?string
	ptypes []int
mut:
	i int
}

fn (p &SqlParser) peek() SqlTok {
	return p.toks[p.i]
}

fn (p &SqlParser) kw(w string) bool {
	t := p.toks[p.i]
	return t.kind == 'id' && t.text.to_lower() == w
}

fn (mut p SqlParser) eat_kw(w string) bool {
	if p.kw(w) {
		p.i++
		return true
	}
	return false
}

fn (mut p SqlParser) want_kw(w string) ! {
	if !p.eat_kw(w) {
		return error('expected ${w.to_upper()} at ${p.peek().pos}, got `${p.peek().text}`')
	}
}

fn (p &SqlParser) is_op(o string) bool {
	t := p.toks[p.i]
	return t.kind == 'op' && t.text == o
}

fn (mut p SqlParser) eat_op(o string) bool {
	if p.is_op(o) {
		p.i++
		return true
	}
	return false
}

fn (mut p SqlParser) want_op(o string) ! {
	if !p.eat_op(o) {
		return error('expected `${o}` at ${p.peek().pos}, got `${p.peek().text}`')
	}
}

const sql_reserved = ['select', 'from', 'where', 'group', 'by', 'having', 'order', 'limit',
	'offset', 'join', 'inner', 'on', 'as', 'and', 'or', 'not', 'is', 'null', 'in', 'between',
	'asc', 'desc', 'over', 'partition', 'rows', 'left', 'right', 'full', 'outer', 'cross',
	'union', 'distinct', 'like', 'nulls', 'range', 'groups', 'case', 'exists', 'insert',
	'update', 'delete', 'with']

// ident reads an identifier: unquoted folds to lower case, "quoted" keeps it.
fn (mut p SqlParser) ident() !string {
	t := p.peek()
	if t.kind == 'qid' {
		p.i++
		return t.text
	}
	if t.kind == 'id' && t.text.to_lower() !in sql_reserved {
		p.i++
		return t.text.to_lower()
	}
	return error('expected a name at ${t.pos}, got `${t.text}`')
}

fn (mut p SqlParser) parse_select() !SqlSelect {
	if p.kw('insert') || p.kw('update') || p.kw('delete') {
		return error('${p.peek().text.to_upper()} is a write — run it through the write path (store.md §6.6, cx-private#1846)')
	}
	if p.kw('with') {
		return error('WITH (a common table expression) is outside the subset')
	}
	p.want_kw('select')!
	mut s := SqlSelect{}
	if p.kw('distinct') {
		return error('SELECT DISTINCT is outside the subset — GROUP BY the selected columns')
	}
	p.eat_kw('all')
	// `t.*` alone (DBeaver's data tab: SELECT t.* FROM public.orders t) is
	// `*` over that table (cx-platform-store#92)
	if p.i + 3 < p.toks.len && p.toks[p.i].kind in ['id', 'qid'] && p.toks[p.i + 1].kind == 'op'
		&& p.toks[p.i + 1].text == '.' && p.toks[p.i + 2].kind == 'op' && p.toks[p.i + 2].text == '*'
		&& p.toks[p.i + 3].kind == 'id' && p.toks[p.i + 3].text.to_lower() == 'from' {
		p.i += 3
		s.star = true
	} else if p.eat_op('*') {
		s.star = true
	} else {
		for {
			e := p.parse_expr()!
			mut alias := ''
			if p.eat_kw('as') {
				alias = p.ident()!
			} else if p.peek().kind == 'qid'
				|| (p.peek().kind == 'id' && p.peek().text.to_lower() !in sql_reserved) {
				alias = p.ident()!
			}
			s.items << SqlItem{e, alias}
			if !p.eat_op(',') {
				break
			}
		}
	}
	p.want_kw('from')!
	s.tables << p.parse_table()!
	for {
		if p.eat_op(',') {
			s.tables << p.parse_table()!
			continue
		}
		for w in ['left', 'right', 'full', 'cross'] {
			if p.kw(w) {
				return error('${w.to_upper()} JOIN is outside the subset — the facade joins INNER (an outer join\'s NULL rows have no planar spelling yet)')
			}
		}
		inner := p.eat_kw('inner')
		if p.eat_kw('join') {
			mut t := p.parse_table()!
			p.want_kw('on')!
			t.on = s.joins.len
			s.tables << t
			s.joins << p.parse_expr()!
			continue
		}
		if inner {
			return error('INNER without JOIN at ${p.peek().pos}')
		}
		break
	}
	if p.eat_kw('where') {
		s.where = p.parse_expr()!
	}
	if p.eat_kw('group') {
		p.want_kw('by')!
		for {
			s.group << p.parse_expr()!
			if !p.eat_op(',') {
				break
			}
		}
	}
	if p.eat_kw('having') {
		s.having = p.parse_expr()!
	}
	if p.eat_kw('order') {
		p.want_kw('by')!
		s.order = p.parse_order_list()!
	}
	if p.eat_kw('limit') {
		t := p.peek()
		if t.kind != 'num' || t.text.contains('.') {
			return error('LIMIT takes a non-negative integer')
		}
		p.i++
		s.limit = t.text
	}
	if p.eat_kw('offset') {
		t := p.peek()
		if t.kind != 'num' || t.text.contains('.') {
			return error('OFFSET takes a non-negative integer')
		}
		p.i++
		s.offset = t.text
	}
	p.eat_op(';')
	if p.peek().kind != 'eof' {
		t := p.peek()
		if t.kind == 'id' && t.text.to_lower() in ['union', 'intersect', 'except'] {
			return error('${t.text.to_upper()} is outside the subset')
		}
		return error('unexpected `${t.text}` at ${t.pos}')
	}
	return s
}

fn (mut p SqlParser) parse_table() !SqlTable {
	if p.is_op('(') {
		return error('a subquery in FROM is outside the subset')
	}
	mut schema := ''
	mut name := p.ident()!
	if p.eat_op('.') {
		schema = name
		name = p.ident()!
		if schema !in ['public', 'information_schema'] {
			return error('the schema `${schema}` names nothing — the documents are `public`, the catalog `information_schema`')
		}
		if schema == 'information_schema' && name !in ['tables', 'columns'] {
			return error('information_schema.${name} is outside the subset (tables, columns)')
		}
	}
	mut alias := name
	if p.eat_kw('as') {
		alias = p.ident()!
	} else if p.peek().kind == 'qid'
		|| (p.peek().kind == 'id' && p.peek().text.to_lower() !in sql_reserved) {
		alias = p.ident()!
	}
	return SqlTable{
		name:   name
		alias:  alias
		schema: schema
	}
}

fn (mut p SqlParser) parse_order_list() ![]SqlOrder {
	mut out := []SqlOrder{}
	for {
		e := p.parse_expr()!
		mut desc := false
		if p.eat_kw('desc') {
			desc = true
		} else {
			p.eat_kw('asc')
		}
		if p.kw('nulls') {
			return error('NULLS FIRST/LAST is outside the subset')
		}
		out << SqlOrder{e, desc}
		if !p.eat_op(',') {
			break
		}
	}
	return out
}

fn (mut p SqlParser) parse_expr() !SqlExpr {
	return p.parse_or()
}

fn (mut p SqlParser) parse_or() !SqlExpr {
	mut l := p.parse_and()!
	for p.eat_kw('or') {
		r := p.parse_and()!
		l = SqlExpr{
			kind: 'bin'
			op:   'or'
			args: [l, r]
		}
	}
	return l
}

fn (mut p SqlParser) parse_and() !SqlExpr {
	mut l := p.parse_not()!
	for p.eat_kw('and') {
		r := p.parse_not()!
		l = SqlExpr{
			kind: 'bin'
			op:   'and'
			args: [l, r]
		}
	}
	return l
}

fn (mut p SqlParser) parse_not() !SqlExpr {
	if p.eat_kw('not') {
		e := p.parse_not()!
		return SqlExpr{
			kind: 'un'
			op:   'not'
			args: [e]
		}
	}
	return p.parse_cmp()
}

fn (mut p SqlParser) parse_cmp() !SqlExpr {
	l := p.parse_add()!
	if p.eat_kw('is') {
		neg := p.eat_kw('not')
		p.want_kw('null')!
		return SqlExpr{
			kind: 'isnull'
			not:  neg
			args: [l]
		}
	}
	neg := p.eat_kw('not')
	if p.eat_kw('in') {
		p.want_op('(')!
		if p.kw('select') {
			return error('IN (SELECT …) — a subquery is outside the subset')
		}
		mut args := [l]
		for {
			args << p.parse_add()!
			if !p.eat_op(',') {
				break
			}
		}
		p.want_op(')')!
		return SqlExpr{
			kind: 'in'
			not:  neg
			args: args
		}
	}
	if p.eat_kw('between') {
		lo := p.parse_add()!
		p.want_kw('and')!
		hi := p.parse_add()!
		return SqlExpr{
			kind: 'between'
			not:  neg
			args: [l, lo, hi]
		}
	}
	if p.kw('like') {
		return error('LIKE is outside the subset')
	}
	if neg {
		return error('NOT here takes IN or BETWEEN at ${p.peek().pos}')
	}
	for o in ['=', '<>', '!=', '<=', '>=', '<', '>'] {
		if p.eat_op(o) {
			r := p.parse_add()!
			return SqlExpr{
				kind: 'bin'
				op:   o
				args: [l, r]
			}
		}
	}
	return l
}

fn (mut p SqlParser) parse_add() !SqlExpr {
	mut l := p.parse_mul()!
	for {
		mut op := ''
		for o in ['+', '-', '||'] {
			if p.eat_op(o) {
				op = o
				break
			}
		}
		if op == '' {
			break
		}
		r := p.parse_mul()!
		l = SqlExpr{
			kind: 'bin'
			op:   op
			args: [l, r]
		}
	}
	return l
}

fn (mut p SqlParser) parse_mul() !SqlExpr {
	mut l := p.parse_unary()!
	for {
		mut op := ''
		for o in ['*', '/', '%'] {
			if p.eat_op(o) {
				op = o
				break
			}
		}
		if op == '' {
			break
		}
		r := p.parse_unary()!
		l = SqlExpr{
			kind: 'bin'
			op:   op
			args: [l, r]
		}
	}
	return l
}

fn (mut p SqlParser) parse_unary() !SqlExpr {
	if p.eat_op('-') {
		t := p.peek()
		if t.kind == 'num' {
			p.i++
			return SqlExpr{
				kind: 'lit'
				text: '-' + t.text
			}
		}
		e := p.parse_unary()!
		return SqlExpr{
			kind: 'bin'
			op:   '-'
			args: [SqlExpr{
				kind: 'lit'
				text: '0'
			}, e]
		}
	}
	return p.parse_primary()
}

const sql_aggregates = ['count', 'sum', 'avg', 'min', 'max']
const sql_rankers = ['row_number', 'rank', 'dense_rank']

fn (mut p SqlParser) parse_primary() !SqlExpr {
	t := p.peek()
	if p.eat_op('(') {
		if p.kw('select') {
			return error('a scalar subquery is outside the subset')
		}
		e := p.parse_expr()!
		p.want_op(')')!
		return e
	}
	if t.kind == 'num' {
		p.i++
		return SqlExpr{
			kind: 'lit'
			text: t.text
		}
	}
	if t.kind == 'param' {
		p.i++
		n := t.text.int()
		if n < 1 || n > p.params.len {
			return error('the parameter \$${t.text} is not bound (${p.params.len} bound)')
		}
		v := p.params[n - 1] or {
			return error('a NULL parameter (\$${t.text}) is outside the subset — test absence with IS NULL')
		}
		ty := if n - 1 < p.ptypes.len { p.ptypes[n - 1] } else { 0 }
		numeric := ty in [20, 21, 23, 700, 701, 1700] || (ty == 0 && range_is_numeral(v))
		if numeric && !range_is_numeral(v) {
			return error('the parameter \$${t.text} is declared numeric and `${v}` is not an exact numeral')
		}
		if ty == 16 || (ty == 0 && v in ['true', 'false']) {
			return SqlExpr{
				kind: 'lit'
				text: if v in ['t', 'true', '1'] { 'true' } else { 'false' }
			}
		}
		return SqlExpr{
			kind:   'lit'
			text:   v
			is_str: !numeric
		}
	}
	if t.kind == 'str' {
		p.i++
		return SqlExpr{
			kind:   'lit'
			text:   t.text
			is_str: true
		}
	}
	if t.kind == 'id' {
		low := t.text.to_lower()
		if low in ['true', 'false'] {
			p.i++
			return SqlExpr{
				kind: 'lit'
				text: low
			}
		}
		if low == 'null' {
			return error('a NULL literal is outside the subset — test absence with IS NULL')
		}
		if low in ['case', 'exists', 'cast'] {
			return error('${low.to_upper()} is outside the subset')
		}
		// a call
		if p.toks[p.i + 1].kind == 'op' && p.toks[p.i + 1].text == '(' {
			p.i += 2
			if low !in sql_aggregates && low !in sql_rankers {
				return error('the function ${low}() is outside the subset (aggregates: count sum avg min max; windows: row_number rank dense_rank)')
			}
			mut f := SqlExpr{
				kind: 'fn'
				name: low
			}
			if p.kw('distinct') {
				return error('${low}(DISTINCT …) is outside the subset')
			}
			if p.eat_op('*') {
				if low != 'count' {
					return error('${low}(*) — only COUNT takes *')
				}
				f.text = '*'
			} else if !p.is_op(')') {
				f.args << p.parse_expr()!
				if p.is_op(',') {
					return error('${low}() takes one argument')
				}
			}
			p.want_op(')')!
			if low in sql_rankers && (f.args.len > 0 || f.text == '*') {
				return error('${low}() takes no argument')
			}
			if p.eat_kw('over') {
				f.over = p.parse_over()!
			} else if low in sql_rankers {
				return error('${low}() is a window function — it takes OVER (…)')
			}
			return f
		}
	}
	if t.kind == 'id' || t.kind == 'qid' {
		first := p.ident()!
		if p.eat_op('.') {
			if p.eat_op('*') {
				return error('${first}.* is outside the subset — name the columns')
			}
			col := p.ident()!
			return SqlExpr{
				kind: 'col'
				tbl:  first
				name: col
			}
		}
		return SqlExpr{
			kind: 'col'
			name: first
		}
	}
	return error('unexpected `${t.text}` at ${t.pos}')
}

fn (mut p SqlParser) parse_over() !SqlOver {
	p.want_op('(')!
	mut o := SqlOver{}
	if p.eat_kw('partition') {
		p.want_kw('by')!
		for {
			o.partition << p.parse_expr()!
			if !p.eat_op(',') {
				break
			}
		}
	}
	if p.eat_kw('order') {
		p.want_kw('by')!
		o.order = p.parse_order_list()!
	}
	if p.kw('range') || p.kw('groups') {
		return error('a ${p.peek().text.to_upper()} frame is outside the subset — the facade\'s frames are ROWS')
	}
	if p.eat_kw('rows') {
		o.has_frame = true
		if p.eat_kw('between') {
			o.lo = p.parse_bound()!
			p.want_kw('and')!
			o.hi = p.parse_bound()!
		} else {
			o.lo = p.parse_bound()!
			o.hi = '0'
		}
	}
	p.want_op(')')!
	return o
}

// parse_bound: UNBOUNDED PRECEDING|FOLLOWING → 'u'; CURRENT ROW → '0';
// n PRECEDING → '-n'; n FOLLOWING → 'n'.
fn (mut p SqlParser) parse_bound() !string {
	if p.eat_kw('unbounded') {
		if !p.eat_kw('preceding') {
			p.want_kw('following')!
		}
		return 'u'
	}
	if p.eat_kw('current') {
		p.want_kw('row')!
		return '0'
	}
	t := p.peek()
	if t.kind != 'num' || t.text.contains('.') {
		return error('a ROWS bound is UNBOUNDED, CURRENT ROW or an integer PRECEDING/FOLLOWING')
	}
	p.i++
	if p.eat_kw('preceding') {
		return if t.text == '0' { '0' } else { '-' + t.text }
	}
	p.want_kw('following')!
	return t.text
}

// ── the translation ──────────────────────────────────────────────────────────

struct SqlCtx {
mut:
	tables  []SqlTable
	grouped bool
	group   []string // the GROUP BY expressions' canonical keys
	pre     []string // [= …] binders the aggregate and window arguments need
	windows []string // [window …] clauses
	nbind   int
}

fn sql_cx_string(s string) string {
	return '"' + s.replace('\\', '\\\\').replace('"', '\\"') + '"'
}

// key renders an expression canonically, so GROUP BY members and their
// uses in the select list, HAVING and ORDER BY are recognized as one.
fn sql_key(e SqlExpr) string {
	return match e.kind {
		'col' { 'c:${e.tbl}.${e.name}' }
		'lit' { 'l:${e.is_str}:${e.text}' }
		else { '${e.kind}:${e.op}:${e.name}:${e.not}(${e.args.map(sql_key(it)).join(',')})' }
	}
}

fn (c &SqlCtx) table_var(e SqlExpr) !string {
	if e.tbl != '' {
		for t in c.tables {
			if t.alias == e.tbl {
				return t.alias
			}
		}
		return error('`${e.tbl}.${e.name}` names no table of the FROM clause')
	}
	if c.tables.len == 1 {
		return c.tables[0].alias
	}
	return error('the column `${e.name}` is ambiguous across ${c.tables.len} tables — qualify it (t.${e.name})')
}

fn sql_var(alias string) string {
	return '\$t-' + alias
}

fn sql_has_agg(e SqlExpr) bool {
	if e.kind == 'fn' && e.name in sql_aggregates {
		if _ := e.over {
			return false
		}
		return true
	}
	for a in e.args {
		if sql_has_agg(a) {
			return true
		}
	}
	return false
}

fn sql_has_window(e SqlExpr) bool {
	if e.kind == 'fn' {
		if _ := e.over {
			return true
		}
	}
	for a in e.args {
		if sql_has_window(a) {
			return true
		}
	}
	return false
}

// row_expr translates an expression over the current row (no aggregate).
fn (mut c SqlCtx) row_expr(e SqlExpr) !string {
	match e.kind {
		'col' {
			return '${sql_var(c.table_var(e)!)}@${e.name}'
		}
		'lit' {
			return if e.is_str { sql_cx_string(e.text) } else { e.text }
		}
		'bin' {
			l := c.row_expr(e.args[0])!
			r := c.row_expr(e.args[1])!
			return sql_bin(e.op, l, r)
		}
		'un' {
			return '[not ${c.row_expr(e.args[0])!}]'
		}
		'isnull' {
			v := c.row_expr(e.args[0])!
			return if e.not { '[\$present ${v}]' } else { '[not [\$present ${v}]]' }
		}
		'in' {
			v := c.row_expr(e.args[0])!
			mut alts := []string{}
			for a in e.args[1..] {
				alts << '[= ${v} ${c.row_expr(a)!}]'
			}
			x := if alts.len == 1 { alts[0] } else { '[or ${alts.join(' ')}]' }
			return if e.not { '[not ${x}]' } else { x }
		}
		'between' {
			v := c.row_expr(e.args[0])!
			x := '[and [>= ${v} ${c.row_expr(e.args[1])!}] [<= ${v} ${c.row_expr(e.args[2])!}]]'
			return if e.not { '[not ${x}]' } else { x }
		}
		'fn' {
			if over := e.over {
				return c.window_expr(e, over)!
			}
			return error('the aggregate ${e.name}() needs GROUP BY or a whole-table aggregate select')
		}
		else {
			return error('an expression the facade cannot read')
		}
	}
}

// sql_conjuncts: the AND-ed parts of a condition, in order.
fn sql_conjuncts(e SqlExpr) []SqlExpr {
	if e.kind == 'bin' && e.op == 'and' {
		mut out := sql_conjuncts(e.args[0])
		out << sql_conjuncts(e.args[1])
		return out
	}
	return [e]
}

// sql_tables_read adds the table aliases an expression's columns read.
fn (c &SqlCtx) sql_tables_read(e SqlExpr, mut out map[string]bool) ! {
	if e.kind == 'col' {
		out[c.table_var(e)!] = true
	}
	for a in e.args {
		c.sql_tables_read(a, mut out)!
	}
}

// join_key: e is `x = y` with one side reading the joined table `alias`
// alone and the other side not reading it, only (and at least one of) the
// tables already bound.
fn (c &SqlCtx) join_key(e SqlExpr, alias string, bound map[string]bool) !bool {
	if e.kind != 'bin' || e.op != '=' {
		return false
	}
	for side in [0, 1] {
		mut mine := map[string]bool{}
		c.sql_tables_read(e.args[side], mut mine)!
		mut other := map[string]bool{}
		c.sql_tables_read(e.args[1 - side], mut other)!
		// the other side reads at least one table bound before: an equality with
		// a constant (`c.vip = true`) keys nothing across the tables
		if mine.len == 1 && alias in mine && alias !in other && other.len > 0
			&& other.keys().all(it in bound) {
			return true
		}
	}
	return false
}

fn sql_bin(op string, l string, r string) string {
	return match op {
		'and' { '[and ${l} ${r}]' }
		'or' { '[or ${l} ${r}]' }
		'=' { '[= ${l} ${r}]' }
		'<>', '!=' { '[!= ${l} ${r}]' }
		'<', '<=', '>', '>=', '+', '-', '*', '/', '%' { '[${op} ${l} ${r}]' }
		'||' { '[\$concat ${l} ${r}]' }
		else { '[${op} ${l} ${r}]' }
	}
}

// bind adds a pre-barrier [= $sql-N EXPR] binder and answers its name.
fn (mut c SqlCtx) bind(expr string) string {
	c.nbind++
	name := 'sql-${c.nbind}'
	c.pre << '[= \$${name} ${expr}]'
	return name
}

fn sql_agg_fn(name string) string {
	return match name {
		'count' { '\$count' }
		'sum' { '\$sum' }
		'avg' { '\$avg' }
		'min' { '\$min' }
		'max' { '\$max' }
		else { '\$' + name }
	}
}

// window_expr translates FN(…) OVER (…) into a [window] clause and its read.
fn (mut c SqlCtx) window_expr(e SqlExpr, o SqlOver) !string {
	if e.name in sql_aggregates && o.order.len > 0 && !o.has_frame {
		return error('${e.name}() OVER (ORDER BY …) with no frame is SQL\'s peer-RANGE default — write the ROWS frame you mean (ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)')
	}
	mut arg := ''
	if e.name in sql_aggregates && e.text != '*' {
		arg = c.bind(c.row_expr(e.args[0])!)
	}
	w := 'w${c.windows.len + 1}'
	mut sb := '[window \$${w}'
	if o.partition.len == 1 {
		sb += ' [partition-by ${c.row_expr(o.partition[0])!}]'
	} else if o.partition.len > 1 {
		sb += ' [partition-by [${o.partition.map(c.row_expr(it) or { '' }).join(', ')}]]'
	}
	if o.order.len > 0 {
		mut ks := []string{}
		for k in o.order {
			ks << c.row_expr(k.e)! + if k.desc { ' desc' } else { '' }
		}
		sb += ' [order-by ${ks.join(' ')}]'
	}
	if o.has_frame {
		lo := if o.lo == 'u' { 'unbounded' } else { o.lo }
		hi := if o.hi == 'u' { 'unbounded' } else { o.hi }
		sb += ' [rows ${lo} ${hi}]'
	}
	sb += ']'
	c.windows << sb
	return match e.name {
		'row_number' { '\$${w}-row' }
		'rank' { '\$${w}-rank' }
		'dense_rank' { '\$${w}-dense-rank' }
		'count' { if e.text == '*' { '[\$count \$${w}]' } else { '[\$count \$${w}/${arg}]' } }
		else { '[${sql_agg_fn(e.name)} \$${w}/${arg}]' }
	}
}

// group_expr translates an expression over a GROUP (after [group-by]): an
// aggregate reads the group's column, a GROUP BY member reads the group's
// (shared) value, anything else is SQL's "must appear in GROUP BY" refusal.
fn (mut c SqlCtx) group_expr(e SqlExpr) !string {
	k := sql_key(e)
	if k in c.group {
		// every row of the group holds the key's value: read it off the first
		v := c.bind(c.row_expr(e)!)
		return '[\$first \$group/${v}]'
	}
	match e.kind {
		'fn' {
			if _ := e.over {
				return error('a window function together with GROUP BY is outside the subset')
			}
			if e.text == '*' {
				return '\$count'
			}
			v := c.bind(c.row_expr(e.args[0])!)
			return '[${sql_agg_fn(e.name)} \$group/${v}]'
		}
		'lit' {
			return c.row_expr(e)!
		}
		'col' {
			return error('the column `${if e.tbl != '' { e.tbl + '.' } else { '' }}${e.name}` must appear in GROUP BY or inside an aggregate')
		}
		'bin' {
			return sql_bin(e.op, c.group_expr(e.args[0])!, c.group_expr(e.args[1])!)
		}
		'un' {
			return '[not ${c.group_expr(e.args[0])!}]'
		}
		'isnull' {
			v := c.group_expr(e.args[0])!
			return if e.not { '[\$present ${v}]' } else { '[not [\$present ${v}]]' }
		}
		'in' {
			v := c.group_expr(e.args[0])!
			mut alts := []string{}
			for a in e.args[1..] {
				alts << '[= ${v} ${c.group_expr(a)!}]'
			}
			x := if alts.len == 1 { alts[0] } else { '[or ${alts.join(' ')}]' }
			return if e.not { '[not ${x}]' } else { x }
		}
		'between' {
			v := c.group_expr(e.args[0])!
			x := '[and [>= ${v} ${c.group_expr(e.args[1])!}] [<= ${v} ${c.group_expr(e.args[2])!}]]'
			return if e.not { '[not ${x}]' } else { x }
		}
		else {
			return error('an expression the facade cannot read')
		}
	}
}

// sql_nullable makes a select-list value total: an absent value (SQL NULL)
// answers the `null` scalar, so the row carries the column with a NULL cell
// instead of the construction refusing an empty attribute (store.md §6.6).
fn sql_nullable(e SqlExpr, v string) string {
	if e.kind == 'lit' {
		return v
	}
	return '[\$coalesce ${v} null]'
}

fn sql_col_name(it SqlItem, i int) string {
	if it.alias != '' {
		return it.alias
	}
	if it.e.kind == 'col' {
		return it.e.name
	}
	if it.e.kind == 'fn' {
		return it.e.name
	}
	return 'col${i + 1}'
}

// store_sql_translate answers the planar comprehension source a SQL SELECT
// reads as — its store handle spelled `$srv` (a formal parameter: every
// source-ref handle binds to the queried store, store.md §6.2).
pub fn store_sql_translate(sql_text string) !string {
	src, _ := store_sql_translate_cols(sql_text)!
	return src
}

// store_sql_translate_cols is store_sql_translate plus the result columns'
// names in select-list order — empty for `SELECT *`, whose columns are the
// elements' own attributes (the Postgres listener's RowDescription, #1844).
pub fn store_sql_translate_cols(sql_text string) !(string, []string) {
	return store_sql_translate_params(sql_text, []?string{}, []int{})
}

// sql_param_count answers the highest `$n` placeholder a statement names.
pub fn sql_param_count(sql_text string) int {
	toks := sql_lex(sql_text) or { return 0 }
	mut n := 0
	for t in toks {
		if t.kind == 'param' && t.text.int() > n {
			n = t.text.int()
		}
	}
	return n
}

// store_sql_translate_params translates a statement with its bound
// parameters (`$n`, the Postgres extended protocol's placeholders, #1844).
pub fn store_sql_translate_params(sql_text string, params []?string, ptypes []int) !(string, []string) {
	return store_sql_translate_cat(sql_text, params, ptypes, unsafe { nil })
}

// store_sql_translate_cat is store_sql_translate_params with the mount's catalog summary
// (cx-platform-store#102; nil: none): `SELECT *` (and `t.*`) over one table the summary
// holds is that table's columns, in the summary's first-appearance order (the order
// information_schema.columns reports) — a named-column statement, which takes the column
// path; a row lacking a column answers NULL for it. A table the summary does not hold
// keeps `*` (the rows' own attributes).
fn store_sql_translate_cat(sql_text string, params []?string, ptypes []int, summ &SqlCatalogSummary) !(string, []string) {
	toks := sql_lex(sql_text)!
	mut p := SqlParser{
		toks:   toks
		params: params
		ptypes: ptypes
	}
	mut s := p.parse_select()!
	if s.star && summ != unsafe { nil } && s.tables.len == 1 && s.tables[0].schema != 'information_schema' {
		tcols := summ.cols[s.tables[0].name] or { []string{} }
		if tcols.len > 0 {
			s.star = false
			for c in tcols {
				s.items << SqlItem{
					e: SqlExpr{
						kind: 'col'
						tbl:  s.tables[0].alias
						name: c
					}
				}
			}
		}
	}
	mut c := SqlCtx{
		tables: s.tables
	}
	mut cat := 0
	for t in s.tables {
		if t.schema == 'information_schema' {
			cat++
		}
	}
	if cat > 0 && cat < s.tables.len {
		return error('a query reads the catalog (information_schema) or the documents, not both')
	}
	mut seen := map[string]bool{}
	for t in s.tables {
		if t.alias in seen {
			return error('the table name `${t.alias}` is used twice — alias one of them')
		}
		seen[t.alias] = true
	}
	for j in s.joins {
		if sql_has_agg(j) || sql_has_window(j) {
			return error('an aggregate or a window in an ON condition')
		}
	}
	if w := s.where {
		if sql_has_agg(w) {
			return error('an aggregate in WHERE — filter groups with HAVING')
		}
		if sql_has_window(w) {
			return error('a window function in WHERE — SQL evaluates windows after WHERE')
		}
	}
	// cx-platform-store#93: a table after the first whose condition holds an
	// equality between a side reading only that table and a side reading only
	// the tables before it is a [join SRC on EQ as=NAME] clause (code.md §7.2:
	// SRC hashed by its key once, each row probing it). A JOIN's condition is
	// its ON (the rest of it a [where]); a comma table's is the WHERE, whose
	// key conjunct leaves the WHERE (the rest stays, one [where] a conjunct).
	// Any other table keeps the nested form — a generator of its own, a JOIN's
	// whole ON condition a [where]. The first equality found is the key.
	wconj := if w := s.where { sql_conjuncts(w) } else { []SqlExpr{} }
	mut wused := []bool{len: wconj.len}
	mut keys := []int{len: s.tables.len, init: -1} // a JOIN's ON conjunct
	mut wkeys := []int{len: s.tables.len, init: -1} // a comma table's WHERE conjunct
	mut bound := map[string]bool{}
	for ti, t in s.tables {
		if ti > 0 && t.on >= 0 {
			for ki, e in sql_conjuncts(s.joins[t.on]) {
				if c.join_key(e, t.alias, bound)! {
					keys[ti] = ki
					break
				}
			}
		} else if ti > 0 {
			for ki, e in wconj {
				if !wused[ki] && c.join_key(e, t.alias, bound)! {
					wkeys[ti] = ki
					wused[ki] = true
					break
				}
			}
		}
		bound[t.alias] = true
	}
	mut gens := []string{}
	mut joins := []string{}
	mut wheres := []string{}
	for ti, t in s.tables {
		src := '[\$store:source \$srv ${sql_cx_string('//' + t.name)}]'
		as_ := sql_var(t.alias)[1..]
		if wkeys[ti] >= 0 {
			joins << '[join ${src} on ${c.row_expr(wconj[wkeys[ti]])!} as=${as_}]'
			continue
		}
		if keys[ti] < 0 {
			gens << '[in ${sql_var(t.alias)} ${src}]'
			if t.on >= 0 {
				wheres << '[where ${c.row_expr(s.joins[t.on])!}]'
			}
			continue
		}
		for ki, e in sql_conjuncts(s.joins[t.on]) {
			if ki == keys[ti] {
				joins << '[join ${src} on ${c.row_expr(e)!} as=${as_}]'
			} else {
				wheres << '[where ${c.row_expr(e)!}]'
			}
		}
	}
	if w := s.where {
		if wused.any(it) {
			for ki, e in wconj {
				if !wused[ki] {
					wheres << '[where ${c.row_expr(e)!}]'
				}
			}
		} else {
			wheres << '[where ${c.row_expr(w)!}]'
		}
	}
	mut aggregated := s.group.len > 0
	for it in s.items {
		if sql_has_agg(it.e) {
			aggregated = true
		}
	}
	if h := s.having {
		aggregated = true
		_ = h
	}
	if s.star && (aggregated || s.tables.len > 1) {
		return error('SELECT * reads one table\'s elements — name the columns')
	}
	mut post := []string{}
	mut yield_body := ''
	mut cols := []string{}
	mut names := []string{}
	for i, it in s.items {
		names << sql_col_name(it, i)
	}
	if aggregated {
		for it in s.items {
			if sql_has_window(it.e) {
				return error('a window function together with GROUP BY or an aggregate is outside the subset')
			}
		}
		c.grouped = true
		c.group = s.group.map(sql_key(it))
		mut gkey := '0'
		if s.group.len == 1 {
			gkey = c.row_expr(s.group[0])!
		} else if s.group.len > 1 {
			mut ks := []string{}
			for g in s.group {
				ks << c.row_expr(g)!
			}
			gkey = '[${ks.join(', ')}]'
		}
		for i, it in s.items {
			cols << '${sql_col_name(it, i)}=${sql_nullable(it.e, c.group_expr(it.e)!)}'
		}
		post << '[group-by ${gkey}]'
		if h := s.having {
			post << '[where ${c.group_expr(h)!}]'
		}
		if s.order.len > 0 {
			mut ks := []string{}
			for k in s.order {
				ks << sql_order_key(mut c, s.items, k, true)! + if k.desc { ' desc' } else { '' }
			}
			post << '[order-by ${ks.join(' ')}]'
		}
	} else {
		if s.star {
			yield_body = sql_var(s.tables[0].alias)
		} else {
			for i, it in s.items {
				cols << '${sql_col_name(it, i)}=${sql_nullable(it.e, c.row_expr(it.e)!)}'
			}
		}
		if s.order.len > 0 {
			mut ks := []string{}
			for k in s.order {
				ks << sql_order_key(mut c, s.items, k, false)! + if k.desc { ' desc' } else { '' }
			}
			post << '[order-by ${ks.join(' ')}]'
		}
	}
	if yield_body == '' {
		yield_body = '[row ${cols.join(' ')}]'
	}
	if s.offset != '' {
		post << '[drop ${s.offset}]'
	}
	if s.limit != '' {
		post << '[take ${s.limit}]'
	}
	mut parts := []string{}
	parts << gens
	parts << joins
	parts << wheres
	parts << c.pre
	parts << c.windows
	parts << post
	return '[?for ${parts.join(' ')} [yield ${yield_body}]]', names
}

// sql_order_key resolves an ORDER BY key: a select-list alias or ordinal
// names that item's expression; anything else is read in place.
fn sql_order_key(mut c SqlCtx, items []SqlItem, k SqlOrder, grouped bool) !string {
	mut e := k.e
	if e.kind == 'col' && e.tbl == '' {
		for it in items {
			if it.alias != '' && it.alias == e.name {
				e = it.e
				break
			}
		}
	}
	if e.kind == 'lit' && !e.is_str && !e.text.contains('.') {
		n := e.text.int()
		if n >= 1 && n <= items.len {
			e = items[n - 1].e
		} else {
			return error('ORDER BY ${e.text} names no select-list item')
		}
	}
	return if grouped { c.group_expr(e)! } else { c.row_expr(e)! }
}

// ── the builtins ─────────────────────────────────────────────────────────────

// store_sql_plan_builtin: [$store:sql-plan SQL] → the comprehension source
// (pure — no store is read).
fn store_sql_plan_builtin(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER0108', 'E_ARG: sql-plan expects (sql)')
	}
	sql_text := store_arg_str(args[0]) or {
		return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-plan expects the SQL text (a string)')
	}
	src := store_sql_translate(sql_text) or { return sql_refuse(err.msg()) }
	return store_str(src)
}

// store_sql_builtin: [$store:sql STORE SQL OPTS?] → the rows — the
// translated comprehension run by the planar query path (local or remote).
fn store_sql_builtin(args []cx.Node, mut env MatchEnv) cx.Node {
	if args.len < 2 {
		return mk_err('cx-err:CXER0108', 'E_ARG: sql expects (store, sql)')
	}
	sql_text := store_arg_str(args[1]) or {
		return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql expects the SQL text (a string)')
	}
	if store_sql_is_write(sql_text) {
		return store_sql_write_builtin(args, sql_text)
	}
	src := store_sql_translate(sql_text) or { return sql_refuse(err.msg()) }
	quoted := cx.mk_element(cx.Element{
		name:  'cx:expr'
		items: [cx.mk_string(src)]
	})
	target := store_sql_target(args[0], sql_text) or { return sql_refuse(err.msg()) }
	mut qargs := [target, quoted]
	if args.len > 2 {
		qargs << args[2]
	}
	r := store_query_planar(qargs, mut env)
	if store_sql_is_catalog(sql_text) {
		// the derived catalog lives for this one query
		store_stdlib_builtin_inner('store-close', [target]) or {}
	}
	return r
}

// ── the catalog (#1844 piece five) ───────────────────────────────────────────

// store_sql_is_catalog: the statement reads information_schema.
pub fn store_sql_is_catalog(sql_text string) bool {
	toks := sql_lex(sql_text) or { return false }
	for i, t in toks {
		if t.kind == 'id' && t.text.to_lower() == 'information_schema' && i + 1 < toks.len
			&& toks[i + 1].text == '.' {
			return true
		}
	}
	return false
}

// store_sql_catalog builds the facade's catalog as a derived, rebuildable
// mem store over the mount's documents: one [tables table_schema=public
// table_name= table_type='BASE TABLE'] per element name that carries an
// attribute, one [columns table_schema=public table_name= column_name=
// ordinal_position= data_type= is_nullable=] per attribute name of it, in
// first-appearance order — the types inferred from the values as the wire's
// RowDescription infers them (bigint / numeric / boolean / text). Never
// authority: it is rebuilt on every catalog query, from the mount's kept catalog
// summary (store_sql_catalog_summary — no document is read while the mount holds the
// same documents).
pub fn store_sql_catalog(local cx.Node) !cx.Node {
	cat := store_sql_catalog_summary(local)!
	h := store_open_impl('mem://cx-sql-catalog-${time.now().unix_nano()}-${rand.u32()}', '', '', false, true,
		map[string]string{})
	if is_err_value(h) {
		return error(render_canonical(h))
	}
	for t in cat.order {
		store_stdlib_builtin_inner('store-put-doc', [h, cx.mk_element(cx.Element{
			name:  'tables'
			attrs: [mk_attr('table_schema', 'public'), mk_attr('table_name', t),
				mk_attr('table_type', 'BASE TABLE')]
		})]) or {}
		for i, c in cat.cols[t] {
			nullable := if cat.present[t][c] < cat.counts[t] { 'YES' } else { 'NO' }
			store_stdlib_builtin_inner('store-put-doc', [h, cx.mk_element(cx.Element{
				name:  'columns'
				attrs: [mk_attr('table_schema', 'public'), mk_attr('table_name', t),
					mk_attr('column_name', c), cx.Attribute{
					name:  'ordinal_position'
					value: cx.sv_of(i64(i + 1))
				}, mk_attr('data_type', sql_catalog_type(cat.vals[t][c])),
					mk_attr('is_nullable', nullable)]
			})]) or {}
		}
	}
	return h
}

// SqlCatalogSummary is what both catalogs (information_schema here, pg_catalog in
// store_pgcat.v) are built from (cx-platform-store#101): the tables (element names
// carrying an attribute) in first-appearance order, each table's columns in
// first-appearance order, the first 64 values a column (its type's inference), the
// rows a table has and the rows carrying each column — a few KB, kept on the store for
// the document set it was read from (DocSet, the column cache's validity rule): a put
// or delete only makes the next catalog statement read the documents again.
@[heap]
struct SqlCatalogSummary {
mut:
	set     DocSet
	order   []string
	cols    map[string][]string
	vals    map[string]map[string][]string
	counts  map[string]int
	present map[string]map[string]int
	// firsts: the documents (col_key_id of their key) that gave one of a column's first 64
	// values — a delete of any other document is an un-walk (cx-platform-store#109 slice D);
	// unkeyed: a document was walked without its key, so no delete is known to be simple
	firsts  map[u64]u32
	unkeyed bool
	// fords: each column's first 64 values' documents (their ordinals in the store's order,
	// parallel to vals); tfirst: each table's first element's document — a delete of a first
	// carrier refills them from the table's kept list (cx-platform-store#109 slice D2)
	fords  map[string]map[string][]u32
	tfirst map[string]u32
}

// clone: a summary of its own (a put's catch-up walks the copy; a statement that holds the
// one kept before reads it unchanged — cx-platform-store#109)
fn (c &SqlCatalogSummary) clone() &SqlCatalogSummary {
	mut cols := map[string][]string{}
	for t, cs in c.cols {
		cols[t] = cs.clone()
	}
	mut vals := map[string]map[string][]string{}
	for t, m in c.vals {
		mut vm := map[string][]string{}
		for name, vs in m {
			vm[name] = vs.clone()
		}
		vals[t] = vm.move()
	}
	mut present := map[string]map[string]int{}
	for t, m in c.present {
		present[t] = m.clone()
	}
	mut fords := map[string]map[string][]u32{}
	for t, m in c.fords {
		mut fm := map[string][]u32{}
		for name, fs in m {
			fm[name] = fs.clone()
		}
		fords[t] = fm.move()
	}
	return &SqlCatalogSummary{
		set:     c.set
		order:   c.order.clone()
		cols:    cols
		vals:    vals
		counts:  c.counts.clone()
		present: present
		firsts:  c.firsts.clone()
		unkeyed: c.unkeyed
		fords:   fords
		tfirst:  c.tfirst.clone()
	}
}

fn (mut c SqlCatalogSummary) walk(n cx.Node) {
	c.unkeyed = true
	sql_catalog_walk(n, mut c.order, mut c.cols, mut c.vals, mut c.counts, mut c.present)
}

// walk_key walks the document whose key's id is `id` and whose place in the store's order is
// `ord` (sql_catalog_walk's summary, plus fords and tfirst), and keeps it in firsts when it gave
// one of a column's first 64 values
fn (mut c SqlCatalogSummary) walk_key(id u64, ord u32, n cx.Node) {
	if c.walk_at(n, ord) {
		c.firsts[id] = ord
	}
}

fn (mut c SqlCatalogSummary) walk_at(n cx.Node, ord u32) bool {
	if !n.is_element() {
		return false
	}
	e := n.element()
	mut took := false
	if e.attrs.len > 0 {
		if e.name !in c.cols {
			c.order << e.name
			c.cols[e.name] = []string{}
			c.vals[e.name] = map[string][]string{}
			c.present[e.name] = map[string]int{}
			c.fords[e.name] = map[string][]u32{}
			c.tfirst[e.name] = ord
		}
		c.counts[e.name] = c.counts[e.name] + 1
		for a in e.attrs {
			if a.name !in c.cols[e.name] {
				c.cols[e.name] << a.name
			}
			mut vs := c.vals[e.name][a.name] or { []string{} }
			if vs.len < 64 {
				vs << cx.scalar_value_str_public(a.value)
				mut fs := c.fords[e.name][a.name] or { []u32{} }
				fs << ord
				c.fords[e.name][a.name] = fs
				took = true
			}
			c.vals[e.name][a.name] = vs
			c.present[e.name][a.name] = c.present[e.name][a.name] + 1
		}
	}
	for ch in e.items {
		if c.walk_at(ch, ord) {
			took = true
		}
	}
	return took
}

// drop_table: a table no document has an element of any more
fn (mut c SqlCatalogSummary) drop_table(t string) {
	c.order = c.order.filter(it != t)
	c.cols.delete(t)
	c.vals.delete(t)
	c.counts.delete(t)
	c.present.delete(t)
	c.fords.delete(t)
	c.tfirst.delete(t)
}

// drop_col: a column no element of `t` has any more
fn (mut c SqlCatalogSummary) drop_col(t string, a string) {
	if t in c.cols {
		c.cols[t] = c.cols[t].filter(it != a)
	}
	if t in c.vals {
		mut vm := c.vals[t].clone()
		vm.delete(a)
		c.vals[t] = vm.move()
	}
	if t in c.present {
		mut pm := c.present[t].clone()
		pm.delete(a)
		c.present[t] = pm.move()
	}
	if t in c.fords {
		mut fm := c.fords[t].clone()
		fm.delete(a)
		c.fords[t] = fm.move()
	}
}

// order_by_first: the tables in the order of their first elements' documents, and `t`'s
// columns in the order of their first values' documents (a stable sort: one document's ties
// keep the order they had)
fn (mut c SqlCatalogSummary) order_by_first(t string) {
	if t in c.cols {
		mut cs := c.cols[t].clone()
		for i in 1 .. cs.len {
			mut j := i
			for j > 0 {
				a := c.fords[t][cs[j - 1]] or { [u32(0)] }
				b := c.fords[t][cs[j]] or { [u32(0)] }
				if a.len > 0 && b.len > 0 && a[0] > b[0] {
					cs[j - 1], cs[j] = cs[j], cs[j - 1]
					j--
				} else {
					break
				}
			}
		}
		c.cols[t] = cs
	}
	mut o := c.order.clone()
	for i in 1 .. o.len {
		mut j := i
		for j > 0 && (c.tfirst[o[j - 1]] or { 0 }) > (c.tfirst[o[j]] or { 0 }) {
			o[j - 1], o[j] = o[j], o[j - 1]
			j--
		}
	}
	c.order = o
}

// unwalk takes a deleted document's elements out of the counts — only for a document not in
// firsts: every column it has keeps its place, its type's values and at least 64 others
fn (mut c SqlCatalogSummary) unwalk(n cx.Node) {
	if !n.is_element() {
		return
	}
	e := n.element()
	if e.attrs.len > 0 {
		c.counts[e.name] = c.counts[e.name] - 1
		for a in e.attrs {
			c.present[e.name][a.name] = c.present[e.name][a.name] - 1
		}
	}
	for ch in e.items {
		c.unwalk(ch)
	}
}

// store_sql_catalog_summary answers the mount's catalog summary: the kept one while the
// store holds the same documents; else ONE visit of the documents (store_col_cache_visit
// when the store keeps a column cache — the visit that fills the cache reads the summary
// too — or the summary's own, ColVisit.run): document by document, decoded, walked and
// dropped, never a list of every document. A remote, columnar or placed store (no visit)
// walks store-iter-docs for each statement, as before.
fn store_sql_catalog_summary(local cx.Node) !&SqlCatalogSummary {
	ms := store_for_guard(local) or { return sql_catalog_summary_by_iter(local)! }
	if store_remote_active(ms) || ms.backend == 'columnar' || ms.placed
		|| (store_columnar_pending(ms) && !ms.read_only) {
		return sql_catalog_summary_by_iter(local)!
	}
	mut m := unsafe { ms }
	// the documents put since the kept summary was read join it first (cx-platform-store#109)
	store_col_catch_up(ms, false)
	k0 := store_doc_set(ms)
	if c := store_sql_catalog_kept(mut m, k0) {
		return c
	}
	if ms.col_cache != unsafe { nil } {
		store_col_cache_visit(ms, k0, '', []string{})
		if c := store_sql_catalog_kept(mut m, k0) {
			return c
		}
	}
	mut v := ColVisit{
		tables: false
		cat:    &SqlCatalogSummary{
			set: k0
		}
	}
	if !v.run(ms, k0) {
		// a document that does not read: store-iter-docs answers why
		return sql_catalog_summary_by_iter(local)!
	}
	// the visit's garbage back, and the pages it faulted in out of the resident set
	gc_collect()
	store_lock_enter(mut m)
	store_renew_maps(mut m)
	store_lock_exit(mut m)
	store_lock_enter(mut m)
	if v.read_stands(ms, k0) {
		m.sql_cat = v.cat
		store_col_stand_keep(mut m, v, k0)
	}
	store_lock_exit(mut m)
	return v.cat
}

// store_sql_catalog_kept: the kept summary when it is of the document set `k`
fn store_sql_catalog_kept(mut ms MemStore, k DocSet) ?&SqlCatalogSummary {
	store_lock_enter(mut ms)
	c := ms.sql_cat
	store_lock_exit(mut ms)
	if c != unsafe { nil } && k.same_set(c.set) {
		return c
	}
	return none
}

// sql_catalog_summary_by_iter: the summary of every document store-iter-docs answers
// (a store the visit cannot read; not kept)
fn sql_catalog_summary_by_iter(local cx.Node) !&SqlCatalogSummary {
	docs := store_stdlib_builtin_inner('store-iter-docs', [local]) or {
		return error('iter failed')
	}
	if is_err_value(docs) {
		return error(render_canonical(docs))
	}
	mut c := &SqlCatalogSummary{}
	if docs.is_element() {
		for entry in docs.element().items {
			if entry.is_element() {
				for n in entry.element().items {
					c.walk(n)
				}
			}
		}
	}
	return c
}

fn sql_catalog_walk(n cx.Node, mut order []string, mut cols map[string][]string, mut vals map[string]map[string][]string, mut counts map[string]int, mut present map[string]map[string]int) bool {
	if !n.is_element() {
		return false
	}
	mut took := false
	e := n.element()
	if e.attrs.len > 0 {
		if e.name !in cols {
			order << e.name
			cols[e.name] = []string{}
			vals[e.name] = map[string][]string{}
			present[e.name] = map[string]int{}
		}
		counts[e.name] = counts[e.name] + 1
		for a in e.attrs {
			if a.name !in cols[e.name] {
				cols[e.name] << a.name
			}
			mut vs := vals[e.name][a.name] or { []string{} }
			if vs.len < 64 {
				vs << cx.scalar_value_str_public(a.value)
				took = true
			}
			vals[e.name][a.name] = vs
			present[e.name][a.name] = present[e.name][a.name] + 1
		}
	}
	for c in e.items {
		if sql_catalog_walk(c, mut order, mut cols, mut vals, mut counts, mut present) {
			took = true
		}
	}
	return took
}

fn sql_catalog_type(vs []string) string {
	mut all_int := true
	mut all_num := true
	mut all_bool := true
	for v in vs {
		if !range_is_numeral(v) {
			all_num = false
			all_int = false
		} else if v.contains('.') {
			all_int = false
		}
		if v !in ['true', 'false'] {
			all_bool = false
		}
	}
	if vs.len == 0 {
		return 'text'
	}
	return if all_int {
		'bigint'
	} else if all_num {
		'numeric'
	} else if all_bool {
		'boolean'
	} else {
		'text'
	}
}

// store_sql_target answers the store a statement runs on: the mount itself,
// or — for a catalog query — the catalog derived from it.
pub fn store_sql_target(local cx.Node, sql_text string) !cx.Node {
	if store_sql_is_catalog(sql_text) {
		return store_sql_catalog(local)!
	}
	return local
}

// ── the bounded write side (cx-private#1846) ─────────────────────────────────
// INSERT / UPDATE / DELETE of ONE per-entity record (#768: the root element
// IS the record), attributed. A statement that would touch more than one
// record refuses BEFORE anything is written — the store has no
// cross-aggregate atomicity, so a spanning statement would be a lie.

struct SqlSet {
	col string
	e   SqlExpr
}

pub struct SqlWrite {
mut:
	kind  string // 'insert' 'update' 'delete'
	table string
	cols  []string
	vals  []SqlExpr
	sets  []SqlSet
	where ?SqlExpr
}

// store_sql_is_write: the statement is INSERT / UPDATE / DELETE.
pub fn store_sql_is_write(sql_text string) bool {
	toks := sql_lex(sql_text) or { return false }
	return toks.len > 0 && toks[0].kind == 'id'
		&& toks[0].text.to_lower() in ['insert', 'update', 'delete']
}

fn (mut p SqlParser) write_table() !string {
	mut name := p.ident()!
	if p.eat_op('.') {
		if name == 'information_schema' {
			return error('the catalog is derived — it is not written')
		}
		if name != 'public' {
			return error('the schema `${name}` names nothing — the documents are `public`')
		}
		name = p.ident()!
	}
	return name
}

fn (mut p SqlParser) write_literal() !SqlExpr {
	e := p.parse_add()!
	if e.kind != 'lit' {
		return error('a written value is a literal or a parameter')
	}
	return e
}

fn (mut p SqlParser) parse_write() !SqlWrite {
	mut w := SqlWrite{}
	if p.eat_kw('insert') {
		w.kind = 'insert'
		p.want_kw('into')!
		w.table = p.write_table()!
		if !p.eat_op('(') {
			return error('INSERT names its columns: INSERT INTO t (a, b) VALUES (…) — a document has no column order to fill')
		}
		for {
			w.cols << p.ident()!
			if !p.eat_op(',') {
				break
			}
		}
		p.want_op(')')!
		p.want_kw('values')!
		p.want_op('(')!
		for {
			w.vals << p.write_literal()!
			if !p.eat_op(',') {
				break
			}
		}
		p.want_op(')')!
		if p.is_op(',') {
			return error('INSERT writes ONE record per statement — several VALUES rows would span records the store cannot write atomically')
		}
		if w.cols.len != w.vals.len {
			return error('INSERT names ${w.cols.len} column(s) and gives ${w.vals.len} value(s)')
		}
		mut seen := map[string]bool{}
		for c in w.cols {
			if c in seen {
				return error('the column `${c}` is named twice')
			}
			seen[c] = true
		}
	} else if p.eat_kw('update') {
		w.kind = 'update'
		w.table = p.write_table()!
		p.want_kw('set')!
		for {
			col := p.ident()!
			p.want_op('=')!
			e := p.parse_add()!
			w.sets << SqlSet{col, e}
			if !p.eat_op(',') {
				break
			}
		}
		if p.eat_kw('where') {
			w.where = p.parse_expr()!
		}
	} else {
		p.want_kw('delete')!
		w.kind = 'delete'
		p.want_kw('from')!
		w.table = p.write_table()!
		if p.eat_kw('where') {
			w.where = p.parse_expr()!
		}
	}
	p.eat_op(';')
	if p.peek().kind != 'eof' {
		return error('unexpected `${p.peek().text}` at ${p.peek().pos}')
	}
	if p.kw('returning') {
		return error('RETURNING is outside the subset')
	}
	return w
}

// store_sql_parse_write parses a write statement with its bound parameters.
pub fn store_sql_parse_write(sql_text string, params []?string, ptypes []int) !SqlWrite {
	toks := sql_lex(sql_text)!
	mut p := SqlParser{
		toks:   toks
		params: params
		ptypes: ptypes
	}
	return p.parse_write()
}

// target_comp answers the comprehension that finds an UPDATE / DELETE's
// records — root elements named the table (`/T`, never a nested one) that
// pass WHERE — yielding each as [sql-target [old RECORD] [new ATTRS]].
fn (w SqlWrite) target_comp() !string {
	mut c := SqlCtx{
		tables: [SqlTable{
			name:  w.table
			alias: w.table
		}]
	}
	v := sql_var(w.table)
	mut parts := ['[in ${v} [\$store:source \$srv ${sql_cx_string('/' + w.table)}]]']
	if wh := w.where {
		if sql_has_agg(wh) || sql_has_window(wh) {
			return error('an aggregate or a window in a write\'s WHERE')
		}
		parts << '[where ${c.row_expr(wh)!}]'
	}
	mut news := []string{}
	for st in w.sets {
		if sql_has_agg(st.e) || sql_has_window(st.e) {
			return error('an aggregate or a window in SET')
		}
		news << '${st.col}=${sql_nullable(st.e, c.row_expr(st.e)!)}'
	}
	parts << c.pre
	return '[?for ${parts.join(' ')} [yield [sql-target [old ${v}] [new ${news.join(' ')}]]]]'
}

fn sql_lit_source(e SqlExpr) string {
	if e.is_str {
		return sql_cx_string(e.text)
	}
	return e.text
}

pub struct SqlWriteResult {
pub:
	tag     string // the Postgres command tag: INSERT 0 1, UPDATE n, DELETE n
	count   int
	old     string // the record's address before (update/delete)
	new     string // after (insert/update)
}

fn sql_doc_hash(n cx.Node) !string {
	return cx.cx_text_hash(render_canonical(n))
}

// store_sql_write runs one write on a LOCAL store handle under its op lock
// and records it: the attribution (`writer`, `authority`) is mandatory — a
// write the facade cannot attribute refuses (#786). The audit record is the
// cx-platform/audit `module=sql` row (audit.md §11), emitted after the
// write lands (`:applied`).
pub fn store_sql_write(local cx.Node, w SqlWrite, writer string, authority string, mount string) !SqlWriteResult {
	if ms0 := store_for_guard(local) {
		if store_remote_active(ms0) {
			return error('a SQL write runs on a local handle or through the daemon\'s Postgres listener — not over a remote handle')
		}
	}
	if writer == '' {
		return error('a write carries its writer — pass {writer: "principal:<id>"} (an unattributed write is refused, #786)')
	}
	// cx-platform-store#182: a DELETE, and an UPDATE (it deletes the old record), on a store a
	// replication group serves would remove on this node only: refused before anything is
	// written, naming delete-doc
	if w.kind in ['delete', 'update'] {
		if r := grp_removal_refusal(local, 'SQL ${w.kind.to_upper()}') {
			return error(svc_err_msg(r))
		}
	}
	mut res := SqlWriteResult{}
	match w.kind {
		'insert' {
			mut attrs := []string{}
			for i, c in w.cols {
				attrs << '${c}=${sql_lit_source(w.vals[i])}'
			}
			text := '[${w.table} ${attrs.join(' ')}]'
			parsed := cx.parse(text) or { return error('the record does not read: ${err.msg()}') }
			if parsed.elements.len != 1 {
				return error('the record does not read as one element')
			}
			h := sql_doc_hash(parsed.elements[0])!
			ms := store_for_guard(local) or { return error('not a local store') }
			if store_doc_present(ms, h) {
				return error('an identical ${w.table} record already exists — the store is content-addressed, one record per distinct content')
			}
			r := store_stdlib_builtin_inner('store-put-doc', [local, parsed.elements[0]]) or {
				return error('put failed')
			}
			if is_err_value(r) {
				return error(render_canonical(r))
			}
			res = SqlWriteResult{
				tag:   'INSERT 0 1'
				count: 1
				new:   sw_scalar(r)
			}
		}
		'update', 'delete' {
			src := w.target_comp()!
			rows, rerr, rok := store_server_query_planar_rows(local, src)
			if !rok {
				return error(render_canonical(rerr))
			}
			if rows.len > 1 {
				return error('${w.kind.to_upper()} matches ${rows.len} ${w.table} records — the facade writes ONE record per statement (nothing was written); narrow WHERE to one record')
			}
			if rows.len == 0 {
				return SqlWriteResult{
					tag: '${w.kind.to_upper()} 0'
				}
			}
			t := rows[0].element()
			mut old := cx.mk_scalar_node(cx.ScalarNode{})
			mut newattrs := []cx.Attribute{}
			for it in t.items {
				if it.is_element() && it.element().name == 'old' && it.element().items.len == 1 {
					old = it.element().items[0]
				}
				if it.is_element() && it.element().name == 'new' {
					newattrs = it.element().attrs.clone()
				}
			}
			if !old.is_element() {
				return error('the matched record is not an element')
			}
			oh := sql_doc_hash(old)!
			ms := store_for_guard(local) or { return error('not a local store') }
			if !store_doc_present(ms, oh) {
				return error('the matched ${w.table} record is not a document of its own — a nested record is written through its document')
			}
			if w.kind == 'delete' {
				r := store_stdlib_builtin_inner('store-delete-doc', [local, store_str(oh)]) or {
					return error('delete failed')
				}
				if is_err_value(r) {
					return error(render_canonical(r))
				}
				res = SqlWriteResult{
					tag:   'DELETE 1'
					count: 1
					old:   oh
				}
			} else {
				oe := old.element()
				mut attrs := oe.attrs.clone()
				for na in newattrs {
					mut idx := -1
					for i, a in attrs {
						if a.name == na.name {
							idx = i
						}
					}
					if na.value.kind() == .null_kind {
						// SET c = an absent value: the record loses c (NULL is absence)
						if idx >= 0 {
							attrs.delete(idx)
						}
						continue
					}
					if idx >= 0 {
						attrs[idx] = na
					} else {
						attrs << na
					}
				}
				ne := cx.mk_element(cx.Element{
					...oe
					attrs: attrs
				})
				nh := sql_doc_hash(ne)!
				if nh != oh {
					if store_doc_present(ms, nh) {
						return error('the updated ${w.table} record would be identical to another — the store is content-addressed (nothing was written)')
					}
					r := store_stdlib_builtin_inner('store-put-doc', [local, ne]) or {
						return error('put failed')
					}
					if is_err_value(r) {
						return error(render_canonical(r))
					}
					d := store_stdlib_builtin_inner('store-delete-doc', [local, store_str(oh)]) or {
						return error('delete failed')
					}
					if is_err_value(d) {
						return error(render_canonical(d))
					}
				}
				res = SqlWriteResult{
					tag:   'UPDATE 1'
					count: 1
					old:   oh
					new:   nh
				}
			}
		}
		else {
			return error('not a write')
		}
	}
	sql_audit(w, res, writer, authority, mount)!
	return res
}

// sql_audit emits the write's audit record (audit.md §11 row `sql`):
// [audit module=sql action=:insert|:update|:delete actor= authority= subject=
// decision=:applied at= [detail [sql-write table= old=? new=?]]] — through
// cx-platform/audit's own emit (the binding's sink, or its §2.7 fallback).
fn sql_audit(w SqlWrite, res SqlWriteResult, writer string, authority string, mount string) ! {
	if res.count == 0 {
		return
	}
	mut detail := [mk_attr('table', w.table)]
	if res.old != '' {
		detail << mk_attr('old', res.old)
	}
	if res.new != '' {
		detail << mk_attr('new', res.new)
	}
	at := time.now().format_rfc3339().all_before('.') + 'Z'
	auth := if authority == '' { 'boot' } else { authority }
	mut dsrc := ''
	for a in detail {
		dsrc += ' ${a.name}=${sql_cx_string(cx.scalar_value_str_public(a.value))}'
	}
	subject := sql_cx_string('store:' + mount + '/' + w.table)
	actor_s := sql_cx_string(writer)
	auth_s := sql_cx_string(auth)
	at_s := sql_cx_string(at)
	text := '[audit module=sql action=:' + w.kind + ' actor=' + actor_s + ' authority=' + auth_s +
		' subject=' + subject + ' decision=:applied at=' + at_s + ' [detail [sql-write' + dsrc + ']]]'
	parsed := cx.parse(text) or { return error('audit record: ${err.msg()}') }
	if parsed.elements.len != 1 {
		return error('audit record does not read as one element')
	}
	prog := cx.parse_program("[?lib 'cx-platform/audit'] [\$audit:emit \$sql-audit-record]") or {
		return error('audit program: ${err.msg()}')
	}
	mut env := code.new_env()
	env.bind_set('sql-audit-record', parsed.elements[0])
	r := code.eval(prog.body, mut env) or { return error('audit emit: ${err.msg()}') }
	if is_err_value(r) {
		return error('audit emit: ${render_canonical(r)}')
	}
}


// store_sql_write_builtin: [$store:sql STORE "INSERT …" {writer: … authority: …}]
// → [sql-write-result tag= count= old=? new=?].
fn store_sql_write_builtin(args []cx.Node, sql_text string) cx.Node {
	w := store_sql_parse_write(sql_text, []?string{}, []int{}) or { return sql_refuse(err.msg()) }
	mut writer := ''
	mut authority := ''
	if args.len > 2 {
		for e in args[2].map_entries() {
			if e.is_decl() {
				continue
			}
			v := if e.value.is_scalar_node() {
				cx.scalar_value_str_public(e.value.scalar_node().value)
			} else if e.value.is_text_node() {
				e.value.text_node().value
			} else {
				''
			}
			match e.key_str() {
				'writer' { writer = v }
				'authority' { authority = v }
				else {}
			}
		}
	}
	mut ms := store_for_guard(args[0]) or { return sql_refuse('not a store handle') }
	store_lock_enter(mut ms)
	res := store_sql_write(args[0], w, writer, authority, ms.url) or {
		store_lock_exit(mut ms)
		return sql_refuse(err.msg())
	}
	store_lock_exit(mut ms)
	mut attrs := [mk_attr('tag', res.tag), cx.Attribute{
		name:  'count'
		value: cx.sv_of(i64(res.count))
	}]
	if res.old != '' {
		attrs << mk_attr('old', res.old)
	}
	if res.new != '' {
		attrs << mk_attr('new', res.new)
	}
	return cx.mk_element(cx.Element{
		name:  'sql-write-result'
		attrs: attrs
	})
}
