module store

// store_pgcat_d_cx_db_sqlite.v — the catalog engine (cx-platform-store#92):
// one in-memory SQLite database per catalog statement holding every
// PostgreSQL 16 pg_catalog relation (store_pgcat_schema.v) in an attached
// schema named pg_catalog, filled from the per-query view, and the catalog
// functions tools call registered over it. Compiled with the SQLite the
// product links (`-d cx_db_sqlite`, the default engine set); without it the
// catalog refuses (store_pgcat_notd_cx_db_sqlite.v).

// The engine is the SQLite cx-platform-db links (cxdb's
// sql_sqlite_link_d_cx_db_sqlite.v: its header, the static upstream archive
// when the front door names one, and its C declarations) — importing vlib's
// db.sqlite instead would add the system dylib to the link on macOS, which
// wins over that archive (cx-platform-db#8).
import cxdb
import regex
import time

struct C.sqlite3_context {}

struct C.sqlite3_value {}

fn C.sqlite3_create_function_v2(db &C.sqlite3, name &char, nargs i32, enc i32, app voidptr, xfunc voidptr, xstep voidptr, xfinal voidptr, destroy voidptr) i32
fn C.sqlite3_user_data(ctx &C.sqlite3_context) voidptr
fn C.sqlite3_value_text(v &C.sqlite3_value) &u8
fn C.sqlite3_value_type(v &C.sqlite3_value) i32
fn C.sqlite3_value_int64(v &C.sqlite3_value) i64
fn C.sqlite3_result_text(ctx &C.sqlite3_context, s &char, n i32, d voidptr)
fn C.sqlite3_result_int64(ctx &C.sqlite3_context, v i64)
fn C.sqlite3_result_null(ctx &C.sqlite3_context)
fn C.sqlite3_result_error(ctx &C.sqlite3_context, s &char, n i32)
fn C.sqlite3_column_decltype(st &C.sqlite3_stmt, i i32) &char
fn C.sqlite3_bind_parameter_count(st &C.sqlite3_stmt) i32
fn C.sqlite3_exec(db &C.sqlite3, q &char, cb voidptr, arg voidptr, errmsg &&char) i32
fn C.sqlite3_column_type(st &C.sqlite3_stmt, i i32) i32
fn C.sqlite3_column_double(st &C.sqlite3_stmt, i i32) f64

// one in-memory database per catalog statement (cxdb is imported for its link)
fn pgcat_open() (&C.sqlite3, bool) {
	_ = cxdb.sql_stdlib_builtin
	conn := &C.sqlite3(unsafe { nil })
	ok := C.sqlite3_open(c':memory:', &conn) == 0
	return conn, ok
}

fn pgcat_x(db &C.sqlite3, q string) ! {
	if C.sqlite3_exec(db, &char(q.str), unsafe { nil }, unsafe { nil }, unsafe { nil }) != 0 {
		return error(unsafe { cstring_to_vstring(&char(C.sqlite3_errmsg(db))) })
	}
}

const pgcat_sqlite_null = 5
const pgcat_sqlite_integer = 1
const pgcat_sqlite_float = 2

// the oids the catalog hands out: the database, then the mount's tables, then
// the catalog's own relations (PostgreSQL's user-object range starts at 16384)
const pgcat_db_oid = 16384
const pgcat_table_oid0 = 16400
const pgcat_rel_oid0 = 12000

struct PgcatFn {
	name string
mut:
	cat &PgcatCtx = unsafe { nil }
}

struct PgcatCtx {
mut:
	view     PgcatView
	typname  map[i64]string // pg_type oid -> typname
	typoid   map[string]i64
	reloid   map[string]i64 // relation name -> oid
	relname  map[i64]string
	regexes  map[string]regex.RE
}

fn pgcat_arg(argv &&C.sqlite3_value, k int) ?string {
	v := unsafe { argv[k] }
	if C.sqlite3_value_type(v) == pgcat_sqlite_null {
		return none
	}
	p := C.sqlite3_value_text(v)
	if p == unsafe { nil } {
		return none
	}
	return unsafe { cstring_to_vstring(&char(p)) }
}

fn pgcat_res_text(ctx &C.sqlite3_context, s string) {
	C.sqlite3_result_text(ctx, &char(s.str), s.len, voidptr(-1)) // SQLITE_TRANSIENT
}

fn pgcat_res_opt(ctx &C.sqlite3_context, s ?string) {
	if v := s {
		pgcat_res_text(ctx, v)
	} else {
		C.sqlite3_result_null(ctx)
	}
}

fn pgcat_res_bool(ctx &C.sqlite3_context, b bool) {
	C.sqlite3_result_int64(ctx, if b { 1 } else { 0 })
}

// pgcat_arr_items reads PostgreSQL's array text form '{a,b,"c d"}'.
fn pgcat_arr_items(s string) []string {
	t := s.trim_space()
	if !t.starts_with('{') || !t.ends_with('}') {
		return if t == '' { []string{} } else { [t] }
	}
	inner := t[1..t.len - 1]
	if inner == '' {
		return []string{}
	}
	mut out := []string{}
	mut cur := []u8{}
	mut q := false
	b := inner.bytes()
	mut i := 0
	for i < b.len {
		c := b[i]
		if q {
			if c == `\\` && i + 1 < b.len {
				cur << b[i + 1]
				i += 2
				continue
			}
			if c == `"` {
				q = false
			} else {
				cur << c
			}
		} else if c == `"` {
			q = true
		} else if c == `,` {
			out << cur.bytestr()
			cur = []u8{}
		} else {
			cur << c
		}
		i++
	}
	out << cur.bytestr()
	return out
}

fn pgcat_format_type(cat &PgcatCtx, oid i64) ?string {
	n := cat.typname[oid] or { return none }
	if n.starts_with('_') {
		b := cat.typoid[n[1..]] or { return n + '[]' }
		return (pgcat_format_type(cat, b) or { n[1..] }) + '[]'
	}
	return match n {
		'int8' { 'bigint' }
		'int4' { 'integer' }
		'int2' { 'smallint' }
		'bool' { 'boolean' }
		'float4' { 'real' }
		'float8' { 'double precision' }
		'varchar' { 'character varying' }
		'bpchar' { 'character' }
		'char' { '"char"' }
		'timestamp' { 'timestamp without time zone' }
		'timestamptz' { 'timestamp with time zone' }
		'time' { 'time without time zone' }
		'timetz' { 'time with time zone' }
		else { n }
	}
}

fn pgcat_is_num(s string) bool {
	if s == '' {
		return false
	}
	for c in s {
		if !c.is_digit() && c != `-` {
			return false
		}
	}
	return true
}

// pgcat_cb is every catalog function: it dispatches on the registered name.
fn pgcat_cb(ctx &C.sqlite3_context, argc int, argv &&C.sqlite3_value) {
	mut f := unsafe { &PgcatFn(C.sqlite3_user_data(ctx)) }
	mut cat := f.cat
	a0 := if argc > 0 { pgcat_arg(argv, 0) } else { ?string(none) }
	a1 := if argc > 1 { pgcat_arg(argv, 1) } else { ?string(none) }
	match f.name {
		'regexp' {
			// X REGEXP Y calls regexp(Y, X): PostgreSQL's `~` (search, not full match)
			pat0 := a0 or { C.sqlite3_result_null(ctx); return }
			txt0 := a1 or { C.sqlite3_result_null(ctx); return }
			ci := pat0.starts_with('\x01')
			pat := if ci { pat0[1..].to_lower() } else { pat0 }
			txt := if ci { txt0.to_lower() } else { txt0 }
			mut re := cat.regexes[pat] or {
				r := regex.regex_opt(pat) or {
					msg := 'invalid regular expression: ${pat}'
					C.sqlite3_result_error(ctx, &char(msg.str), msg.len)
					return
				}
				cat.regexes[pat] = r
				r
			}
			st, _ := re.find(txt)
			pgcat_res_bool(ctx, st >= 0)
		}
		'format_type' {
			o := a0 or { C.sqlite3_result_null(ctx); return }
			pgcat_res_opt(ctx, pgcat_format_type(cat, o.i64()) or { '???' })
		}
		'pg_get_userbyid' {
			o := a0 or { C.sqlite3_result_null(ctx); return }
			pgcat_res_text(ctx, if o == '10' { cat.view.user } else { 'unknown (OID=${o})' })
		}
		'pg_encoding_to_char' {
			pgcat_res_text(ctx, 'UTF8')
		}
		'pg_char_to_encoding' {
			C.sqlite3_result_int64(ctx, 6)
		}
		'current_schemas' {
			all := (a0 or { '0' }) in ['1', 't', 'true']
			pgcat_res_text(ctx, if all { '{pg_catalog,public}' } else { '{public}' })
		}
		'current_schema' {
			pgcat_res_text(ctx, 'public')
		}
		'current_database' {
			pgcat_res_text(ctx, cat.view.db)
		}
		'version' {
			pgcat_res_text(ctx, 'PostgreSQL 16.0 (cx store SQL facade, store.md 6.6)')
		}
		'pg_backend_pid' {
			C.sqlite3_result_int64(ctx, cat.view.pid)
		}
		'current_setting' {
			n := (a0 or { '' }).to_lower()
			pgcat_res_opt(ctx, cat.view.settings[n] or { ?string(none) })
		}
		'set_config' {
			pgcat_res_opt(ctx, a1)
		}
		'now', 'pg_postmaster_start_time', 'statement_timestamp', 'transaction_timestamp',
		'clock_timestamp' {
			pgcat_res_text(ctx, time.utc().format_ss() + '+00')
		}
		'array_length', 'array_upper', 'cardinality' {
			s := a0 or { C.sqlite3_result_null(ctx); return }
			n := pgcat_arr_items(s).len
			if n == 0 && f.name != 'cardinality' {
				C.sqlite3_result_null(ctx)
			} else {
				C.sqlite3_result_int64(ctx, n)
			}
		}
		'array_lower' {
			C.sqlite3_result_int64(ctx, 1)
		}
		'array_to_string' {
			s := a0 or { C.sqlite3_result_null(ctx); return }
			pgcat_res_text(ctx, pgcat_arr_items(s).join(a1 or { '' }))
		}
		'pgcat_any_eq' {
			x := a0 or { C.sqlite3_result_null(ctx); return }
			arr := a1 or { C.sqlite3_result_null(ctx); return }
			pgcat_res_bool(ctx, x in pgcat_arr_items(arr))
		}
		'pgcat_array' {
			mut items := []string{}
			for k in 0 .. argc {
				items << pgcat_arg(argv, k) or { 'NULL' }
			}
			pgcat_res_text(ctx, '{' + items.join(',') + '}')
		}
		'pgcat_braces' {
			s := a0 or { C.sqlite3_result_null(ctx); return }
			pgcat_res_text(ctx, '{' + s + '}')
		}
		'pgcat_elem' {
			s := a0 or { C.sqlite3_result_null(ctx); return }
			k := (a1 or { '0' }).int()
			items := pgcat_arr_items(s)
			if k >= 1 && k <= items.len {
				pgcat_res_text(ctx, items[k - 1])
			} else {
				C.sqlite3_result_null(ctx)
			}
		}
		'pgcat_text' {
			pgcat_res_opt(ctx, a0)
		}
		'pgcat_bool' {
			s := a0 or { C.sqlite3_result_null(ctx); return }
			pgcat_res_bool(ctx, s.to_lower() in ['1', 't', 'true', 'on', 'yes', 'y'])
		}
		'pgcat_regclass' {
			s := a0 or { C.sqlite3_result_null(ctx); return }
			if pgcat_is_num(s) {
				C.sqlite3_result_int64(ctx, s.i64())
				return
			}
			mut n := s.trim('"')
			if n.contains('.') {
				n = n.all_after_last('.').trim('"')
			}
			o := cat.reloid[n] or {
				msg := 'relation "${s}" does not exist'
				C.sqlite3_result_error(ctx, &char(msg.str), msg.len)
				return
			}
			C.sqlite3_result_int64(ctx, o)
		}
		'pgcat_regtype' {
			s := a0 or { C.sqlite3_result_null(ctx); return }
			if pgcat_is_num(s) {
				pgcat_res_opt(ctx, pgcat_format_type(cat, s.i64()) or { s })
				return
			}
			C.sqlite3_result_int64(ctx, cat.typoid[s.to_lower()] or { 0 })
		}
		'pgcat_regnamespace' {
			s := a0 or { C.sqlite3_result_null(ctx); return }
			pgcat_res_text(ctx, match s {
				'11' { 'pg_catalog' }
				'2200' { 'public' }
				'13682' { 'information_schema' }
				else { s }
			})
		}
		'pgcat_regproc' {
			s := a0 or { C.sqlite3_result_null(ctx); return }
			pgcat_res_text(ctx, if s == '0' { '-' } else { s.all_after('pg_catalog.') })
		}
		'pgcat_regrole' {
			s := a0 or { C.sqlite3_result_null(ctx); return }
			pgcat_res_text(ctx, if s == '10' { cat.view.user } else { s })
		}
		'pg_table_is_visible', 'pg_type_is_visible', 'pg_function_is_visible',
		'pg_operator_is_visible', 'pg_opclass_is_visible', 'pg_collation_is_visible',
		'pg_conversion_is_visible', 'pg_opfamily_is_visible', 'pg_statistics_obj_is_visible',
		'pg_ts_config_is_visible', 'pg_ts_dict_is_visible', 'pg_ts_parser_is_visible',
		'pg_ts_template_is_visible' {
			// every relation the catalog shows lives in a schema on the
			// search path (public, pg_catalog)
			pgcat_res_bool(ctx, true)
		}
		'has_table_privilege', 'has_schema_privilege', 'has_database_privilege',
		'has_column_privilege', 'has_any_column_privilege', 'has_function_privilege',
		'has_sequence_privilege', 'has_tablespace_privilege', 'has_type_privilege',
		'has_language_privilege', 'has_server_privilege', 'has_foreign_data_wrapper_privilege',
		'pg_has_role' {
			// the catalog already holds only what the session may read: a
			// table it shows is one the read decision permits
			pgcat_res_bool(ctx, true)
		}
		'pg_is_in_recovery', 'pg_relation_is_publishable', 'pg_is_other_temp_schema' {
			pgcat_res_bool(ctx, false)
		}
		'pg_partition_ancestors', 'unnest' {
			// set-returning in PostgreSQL; the engine answers the first value
			// (the relations it is used over hold no rows here)
			s := a0 or { C.sqlite3_result_null(ctx); return }
			items := pgcat_arr_items(s)
			pgcat_res_opt(ctx, if f.name == 'unnest' { if items.len > 0 { ?string(items[0]) } else { ?string(none) } } else { ?string(s) })
		}
		'pg_total_relation_size', 'pg_relation_size', 'pg_table_size', 'pg_indexes_size',
		'pg_database_size', 'pg_tablespace_size', 'pg_column_size' {
			C.sqlite3_result_int64(ctx, 0)
		}
		'pg_size_pretty' {
			pgcat_res_text(ctx, '${(a0 or { '0' })} bytes')
		}
		'txid_current', 'pg_current_xact_id' {
			C.sqlite3_result_int64(ctx, 1)
		}
		'substring' {
			sv := a0 or { C.sqlite3_result_null(ctx); return }
			from := (a1 or { '1' }).int()
			mut st := if from < 1 { 0 } else { from - 1 }
			if st > sv.len {
				st = sv.len
			}
			mut en := sv.len
			if argc > 2 {
				n := (pgcat_arg(argv, 2) or { '0' }).int()
				en = if st + n < sv.len { st + n } else { sv.len }
			}
			pgcat_res_text(ctx, sv[st..en])
		}
		'quote_ident' {
			s := a0 or { C.sqlite3_result_null(ctx); return }
			plain := s.len > 0 && s.bytes().all(it.is_digit() || (it >= `a` && it <= `z`)
				|| it == `_`) && !s[0].is_digit()
			pgcat_res_text(ctx, if plain { s } else { '"' + s.replace('"', '""') + '"' })
		}
		else {
			// the definition / description functions: a cx store holds no
			// defaults, constraints, indexes, views, rules, triggers,
			// functions or comments — NULL, as PostgreSQL answers for an
			// object without one
			C.sqlite3_result_null(ctx)
		}
	}
}

const pgcat_fn_names = ['regexp', 'format_type', 'pg_get_userbyid', 'pg_encoding_to_char',
	'pg_char_to_encoding', 'current_schemas', 'current_schema', 'current_database', 'version',
	'pg_backend_pid', 'current_setting', 'set_config', 'now', 'pg_postmaster_start_time',
	'statement_timestamp', 'transaction_timestamp', 'clock_timestamp', 'array_length',
	'array_upper', 'array_lower', 'cardinality', 'array_to_string', 'pgcat_any_eq', 'pgcat_array',
	'pgcat_braces', 'pgcat_elem', 'pgcat_text', 'pgcat_bool', 'pgcat_regclass', 'pgcat_regtype',
	'pgcat_regnamespace', 'pgcat_regproc', 'pgcat_regrole', 'pg_table_is_visible',
	'pg_type_is_visible', 'pg_function_is_visible', 'pg_operator_is_visible',
	'pg_opclass_is_visible', 'pg_collation_is_visible', 'pg_conversion_is_visible',
	'pg_opfamily_is_visible', 'pg_statistics_obj_is_visible', 'pg_ts_config_is_visible',
	'pg_ts_dict_is_visible', 'pg_ts_parser_is_visible', 'pg_ts_template_is_visible',
	'has_table_privilege', 'has_schema_privilege', 'has_database_privilege',
	'has_column_privilege', 'has_any_column_privilege', 'has_function_privilege',
	'has_sequence_privilege', 'has_tablespace_privilege', 'has_type_privilege',
	'has_language_privilege', 'has_server_privilege', 'has_foreign_data_wrapper_privilege',
	'pg_has_role', 'pg_is_in_recovery', 'pg_relation_is_publishable', 'pg_is_other_temp_schema',
	'pg_partition_ancestors', 'unnest', 'pg_total_relation_size', 'pg_relation_size', 'pg_table_size',
	'pg_indexes_size', 'pg_database_size', 'pg_tablespace_size', 'pg_column_size',
	'pg_size_pretty', 'txid_current', 'pg_current_xact_id', 'quote_ident', 'substring',
	// NULL: definitions and descriptions a cx store does not hold
	'pg_get_expr', 'pg_get_constraintdef', 'pg_get_indexdef', 'pg_get_viewdef',
	'pg_get_triggerdef', 'pg_get_ruledef', 'pg_get_functiondef', 'pg_get_function_arguments',
	'pg_get_function_identity_arguments', 'pg_get_function_result',
	'pg_get_statisticsobjdef_columns', 'pg_get_partkeydef', 'pg_get_serial_sequence',
	'pg_get_partition_constraintdef', 'obj_description', 'col_description', 'shobj_description',
	'pg_relation_filenode', 'pg_tablespace_location', 'pg_partition_root',
	'pg_get_publication_tables', 'pgcat_field', '_pg_expandarray', 'pg_stat_get_numscans', 'inet_server_addr', 'inet_client_addr', 'inet_server_port',
	'inet_client_port', 'pg_conf_load_time', 'pg_get_function_sqlbody']

// a cell of '\\N' is the NULL cell (PostgreSQL's COPY spelling)
fn pgcat_lit(v string) string {
	return if v == '\\N' { 'NULL' } else { pgcat_quote_str(v) }
}

fn pgcat_insert(db &C.sqlite3, rel string, vals map[string]string) ! {
	mut cols := []string{}
	mut lits := []string{}
	for k, v in vals {
		cols << '"${k}"'
		lits << pgcat_lit(v)
	}
	q := 'INSERT INTO pg_catalog."${rel}" (${cols.join(', ')}) VALUES (${lits.join(', ')})'
	pgcat_x(db, q) or { return error('catalog fill ${rel}: ${err.msg()}') }
}

fn pgcat_type_oid(t string) string {
	return match t {
		'bigint' { '20' }
		'numeric' { '1700' }
		'boolean' { '16' }
		else { '25' }
	}
}

// pgcat_fill creates the catalog relations and their rows for one statement.
fn pgcat_fill(db &C.sqlite3, mut cat PgcatCtx) ! {
	v := cat.view
	pgcat_x(db, "ATTACH DATABASE ':memory:' AS pg_catalog")!
	mut ddl := []string{}
	ddl << 'BEGIN'
	for k, r in pgcat_relations {
		name := r.all_before('|')
		cols := r.all_after('|').split(', ').map('"${it.all_before(' ')}" ${it.all_after(' ')}').join(', ')
		ddl << 'CREATE TABLE pg_catalog."${name}" (${cols})'
		cat.reloid[name] = pgcat_rel_oid0 + k
		cat.relname[pgcat_rel_oid0 + k] = name
	}
	ddl << 'CREATE TABLE pg_catalog.pg_get_keywords (word TEXT_text, catcode TEXT_char, barelabel INT_bool, catdesc TEXT_text, baredesc TEXT_text)'
	ddl << 'CREATE TABLE pg_catalog.pgcat_series (value INTEGER)'
	ddl << 'WITH RECURSIVE s(n) AS (SELECT 0 UNION ALL SELECT n + 1 FROM s WHERE n < 1599) INSERT INTO pg_catalog.pgcat_series SELECT n FROM s'
	for w in ['all', 'analyse', 'analyze', 'array', 'asymmetric', 'both', 'do', 'ilike', 'limit',
		'offset', 'returning', 'similar', 'variadic', 'verbose'] {
		ddl << "INSERT INTO pg_catalog.pg_get_keywords VALUES ('${w}', 'R', 1, 'reserved', 'can be bare label')"
	}
	for q in ddl {
		pgcat_x(db, q) or { return error('catalog schema: ${err.msg()}') }
	}
	// the fixed rows (built-in types, access methods, schemas, …)
	for rel, rows in pgcat_seed_rows {
		cols := pgcat_rel_cols(rel)
		for row in rows {
			cells := row.split('\t')
			mut m := map[string]string{}
			for k, c in cols {
				if k < cells.len {
					m[c] = cells[k]
				}
			}
			if rel == 'pg_type' {
				o := (m['oid'] or { '0' }).i64()
				tn := m['typname'] or { '' }
				cat.typname[o] = tn
				cat.typoid[tn] = o
			}
			pgcat_insert(db, rel, m)!
		}
	}
	for alias, tn in {
		'integer': 'int4'
		'bigint':  'int8'
		'boolean': 'bool'
	} {
		cat.typoid[alias] = cat.typoid[tn] or { 0 }
	}
	// the catalog's own relations, in pg_catalog
	for k, r in pgcat_relations {
		name := r.all_before('|')
		kind := if name in pgcat_rel_views { 'v' } else { 'r' }
		pgcat_insert(db, 'pg_class', {
			'oid':          '${pgcat_rel_oid0 + k}'
			'relname':      name
			'relnamespace': '11'
			'relkind':      kind
			'relowner':     '10'
			'relam':        if kind == 'r' { '2' } else { '0' }
			'relnatts':     '${r.all_after('|').split(', ').len}'
			'relpersistence': 'p'
			'relhasindex':  '0'
			'relisshared':  '0'
			'relchecks':    '0'
			'relhasrules':  '0'
			'relhastriggers': '0'
			'relhassubclass': '0'
			'relrowsecurity': '0'
			'relforcerowsecurity': '0'
			'relispopulated': '1'
			'relreplident': 'n'
			'relispartition': '0'
			'reltype':      '0'
			'reloftype':    '0'
			'reltablespace': '0'
			'reltoastrelid': '0'
			'relfilenode':  '0'
			'relpages':     '0'
			'reltuples':    '-1'
			'relallvisible': '0'
			'relrewrite':   '0'
		})!
	}
	// the database: this mount
	pgcat_insert(db, 'pg_database', {
		'oid':            '${pgcat_db_oid}'
		'datname':        v.db
		'datdba':         '10'
		'encoding':       '6'
		'datlocprovider': 'c'
		'datistemplate':  '0'
		'datallowconn':   '1'
		'datconnlimit':   '-1'
		'datfrozenxid':   '0'
		'datminmxid':     '1'
		'dattablespace':  '1663'
		'datcollate':     'C'
		'datctype':       'C'
	})!
	// the session's role
	pgcat_insert(db, 'pg_authid', {
		'oid':            '10'
		'rolname':        v.user
		'rolsuper':       '0'
		'rolinherit':     '1'
		'rolcreaterole':  '0'
		'rolcreatedb':    '0'
		'rolcanlogin':    '1'
		'rolreplication': '0'
		'rolbypassrls':   '0'
		'rolconnlimit':   '-1'
	})!
	pgcat_insert(db, 'pg_roles', {
		'oid':            '10'
		'rolname':        v.user
		'rolsuper':       '0'
		'rolinherit':     '1'
		'rolcreaterole':  '0'
		'rolcreatedb':    '0'
		'rolcanlogin':    '1'
		'rolreplication': '0'
		'rolbypassrls':   '0'
		'rolconnlimit':   '-1'
		'rolpassword':    '********'
	})!
	pgcat_insert(db, 'pg_user', {
		'usesysid':     '10'
		'usename':      v.user
		'usecreatedb':  '0'
		'usesuper':     '0'
		'userepl':      '0'
		'usebypassrls': '0'
		'passwd':       '********'
	})!
	for name, val in v.settings {
		pgcat_insert(db, 'pg_settings', {
			'name':            name
			'setting':         val
			'category':        'cx store SQL facade'
			'short_desc':      ''
			'context':         'user'
			'vartype':         'string'
			'source':          'default'
			'boot_val':        val
			'reset_val':       val
			'pending_restart': '0'
		})!
	}
	pgcat_insert(db, 'pg_stat_activity', {
		'datid':            '${pgcat_db_oid}'
		'datname':          v.db
		'pid':              '${v.pid}'
		'usesysid':         '10'
		'usename':          v.user
		'application_name': ''
		'state':            'active'
		'backend_type':     'client backend'
	})!
	// the mount's tables
	for k, t in v.tables {
		oid := pgcat_table_oid0 + k
		cat.reloid[t.name] = oid
		cat.relname[oid] = t.name
		pgcat_insert(db, 'pg_class', {
			'oid':            '${oid}'
			'relname':        t.name
			'relnamespace':   '2200'
			'reltype':        '0'
			'reloftype':      '0'
			'relowner':       '10'
			'relam':          '2'
			'relfilenode':    '${oid}'
			'reltablespace':  '0'
			'relpages':       '${(t.rows + 99) / 100}'
			'reltuples':      '${t.rows}'
			'relallvisible':  '0'
			'reltoastrelid':  '0'
			'relhasindex':    '0'
			'relisshared':    '0'
			'relpersistence': 'p'
			'relkind':        'r'
			'relnatts':       '${t.cols.len}'
			'relchecks':      '0'
			'relhasrules':    '0'
			'relhastriggers': '0'
			'relhassubclass': '0'
			'relrowsecurity': '0'
			'relforcerowsecurity': '0'
			'relispopulated': '1'
			'relreplident':   'd'
			'relispartition': '0'
			'relrewrite':     '0'
			'relfrozenxid':   '0'
			'relminmxid':     '1'
		})!
		pgcat_insert(db, 'pg_tables', {
			'schemaname':  'public'
			'tablename':   t.name
			'tableowner':  v.user
			'hasindexes':  '0'
			'hasrules':    '0'
			'hastriggers': '0'
			'rowsecurity': '0'
		})!
		for rel in ['pg_stat_user_tables', 'pg_stat_all_tables'] {
			pgcat_insert(db, rel, {
				'relid':      '${oid}'
				'schemaname': 'public'
				'relname':    t.name
				'n_live_tup': '${t.rows}'
				'n_dead_tup': '0'
			})!
		}
		for c, col in t.cols {
			ty := pgcat_type_oid(t.types[c])
			len_, byval, align, storage := match ty {
				'20' { '8', '1', 'd', 'p' }
				'16' { '1', '1', 'c', 'p' }
				'1700' { '-1', '0', 'i', 'm' }
				else { '-1', '0', 'i', 'x' }
			}
			pgcat_insert(db, 'pg_attribute', {
				'attrelid':       '${oid}'
				'attname':        col
				'atttypid':       ty
				'attlen':         len_
				'attnum':         '${c + 1}'
				'attcacheoff':    '-1'
				'atttypmod':      '-1'
				'attndims':       '0'
				'attbyval':       byval
				'attalign':       align
				'attstorage':     storage
				'attcompression': ''
				'attnotnull':     if t.notnull[c] { '1' } else { '0' }
				'atthasdef':      '0'
				'atthasmissing':  '0'
				'attidentity':    ''
				'attgenerated':   ''
				'attisdropped':   '0'
				'attislocal':     '1'
				'attinhcount':    '0'
				'attstattarget':  '-1'
				'attcollation':   if ty == '25' { '100' } else { '0' }
			})!
		}
	}
	pgcat_x(db, 'COMMIT')!
}

fn pgcat_rel_cols(rel string) []string {
	for r in pgcat_relations {
		if r.all_before('|') == rel {
			return r.all_after('|').split(', ').map(it.all_before(' '))
		}
	}
	return []string{}
}

// pgcat_sqlstate maps an engine error to the SQLSTATE PostgreSQL answers.
fn pgcat_sqlstate(msg string) string {
	return if msg.contains('no such function') {
		'42883'
	} else if msg.contains('no such table') || msg.contains('does not exist') {
		'42P01'
	} else if msg.contains('no such column') {
		'42703'
	} else if msg.contains('syntax error') || msg.contains('incomplete input') {
		'42601'
	} else {
		'0A000'
	}
}

// pgcat_exec runs one catalog statement over the view: its columns, their
// type oids and its rows (text format), or a refusal 'SQLSTATE|message'.
// describe = prepare only (the columns, no rows).
pub fn pgcat_exec(view PgcatView, q string, params []?string, describe bool) !PgcatResult {
	mut cat := &PgcatCtx{
		view: view
	}
	esql := pgcat_rewrite(q, view) or { return error('42601|${err.msg()}') }
	db, opened := pgcat_open()
	if !opened {
		return error('0A000|cannot open the catalog engine')
	}
	defer {
		C.sqlite3_close(db)
	}
	pgcat_fill(db, mut cat) or { return error('0A000|${err.msg()}') }
	mut keep := []&PgcatFn{}
	for n in pgcat_fn_names {
		f := &PgcatFn{
			name: n
			cat:  cat
		}
		keep << f
		C.sqlite3_create_function_v2(db, &char(n.str), -1, 1, voidptr(f), voidptr(pgcat_cb),
			unsafe { nil }, unsafe { nil }, unsafe { nil })
	}
	stmt := &C.sqlite3_stmt(unsafe { nil })
	rc := C.sqlite3_prepare_v2(db, &char(esql.str), esql.len, &stmt, unsafe { nil })
	if rc != 0 {
		msg := unsafe { cstring_to_vstring(&char(C.sqlite3_errmsg(db))) }
		return error('${pgcat_sqlstate(msg)}|${pgcat_pg_msg(msg)}')
	}
	defer {
		C.sqlite3_finalize(stmt)
	}
	np := int(C.sqlite3_bind_parameter_count(stmt))
	for k in 0 .. np {
		if k < params.len {
			if p := params[k] {
				C.sqlite3_bind_text(stmt, k + 1, &char(p.str), p.len, voidptr(-1))
			}
		}
	}
	ncol := int(C.sqlite3_column_count(stmt))
	mut res := PgcatResult{}
	mut decl := []string{}
	for k in 0 .. ncol {
		res.cols << unsafe { cstring_to_vstring(&char(C.sqlite3_column_name(stmt, k))) }
		d := C.sqlite3_column_decltype(stmt, k)
		decl << if d == unsafe { nil } { '' } else { unsafe { cstring_to_vstring(d) } }
	}
	mut kinds := []int{len: ncol, init: 0}
	bools := pgcat_bool_names(q)
	mut isbool := []bool{len: ncol, init: false}
	for k in 0 .. ncol {
		isbool[k] = decl[k].ends_with('_bool') || (decl[k] == '' && res.cols[k] in bools)
	}
	if !describe {
		for {
			src := C.sqlite3_step(stmt)
			if src == 101 {
				break
			}
			if src != 100 {
				msg := unsafe { cstring_to_vstring(&char(C.sqlite3_errmsg(db))) }
				return error('${pgcat_sqlstate(msg)}|${pgcat_pg_msg(msg)}')
			}
			mut row := []?string{}
			for k in 0 .. ncol {
				ty := int(C.sqlite3_column_type(stmt, k))
				if ty == pgcat_sqlite_null {
					row << ?string(none)
					continue
				}
				if kinds[k] == 0 {
					kinds[k] = ty
				}
				if isbool[k] {
					row << if C.sqlite3_column_int64(stmt, k) != 0 { 't' } else { 'f' }
				} else if ty == pgcat_sqlite_float {
					fv := C.sqlite3_column_double(stmt, k)
					row << if fv == f64(i64(fv)) { '${i64(fv)}' } else { '${fv}' }
				} else {
					p := C.sqlite3_column_text(stmt, k)
					row << unsafe { cstring_to_vstring(&char(p)) }
				}
			}
			res.rows << row
		}
	}
	for k in 0 .. ncol {
		d := decl[k]
		res.oids << if isbool[k] {
			16
		} else if d.contains('_') {
			// an array column travels as its text form ('{a,b}'): the type
			// text, so no client asks for its binary array encoding
			if d.all_after('_').starts_with('_') || d.ends_with('vector') {
				25
			} else {
				int(cat.typoid[d.all_after('_')] or { 25 })
			}
		} else if kinds[k] == pgcat_sqlite_integer {
			20
		} else if kinds[k] == pgcat_sqlite_float {
			701
		} else {
			25
		}
	}
	return res
}

// pgcat_pg_msg words an engine error as PostgreSQL would.
fn pgcat_pg_msg(msg string) string {
	if msg.starts_with('no such table: ') {
		return 'relation "${msg.all_after('no such table: ')}" does not exist — the catalog serves pg_catalog (store.md §6.6)'
	}
	if msg.starts_with('no such function: ') {
		return 'function ${msg.all_after('no such function: ')} does not exist in the cx store catalog (store.md §6.6)'
	}
	if msg.starts_with('no such column: ') {
		return 'column ${msg.all_after('no such column: ')} does not exist'
	}
	return msg
}
