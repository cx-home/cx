module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx

// store_sql_shapes_test.v — the statement-shape census of area A6 (cx-platform-store#118,
// DESIGN-118 issuecomment-7382348188; #112's design issuecomment-7379421146).
//
// With `col-cache` set, a statement's source is bound to the kept column list (no document
// read), sought through it (#112: the documents the list finds), or left on $store:source and
// every document of the mount is decoded — the walk. Which one is decided source by source in
// store_colscan_plan / store_colscan_rewrite. This test runs every production of store_sql.v's
// grammar once, and the pairs the decline rules read (a lacking column x each WHERE kind,
// `SELECT *` x each, a write x each), on four table shapes, each a kept store and an uncached
// twin holding the same documents:
//   (E) every row carries every column;
//   (L) one row of each table lacks a column the statements name;
//   (N) not flat: a `products` element nested under another root;
//   (O) the col-cache cap is smaller than a table's list.
// Each cell prints ONE line:
//   SHAPE <table shape> <statement> class=<scan|seek|walk> decoded=<n> seek=<n> visits=+<n> rows=<EQUAL|UNEQUAL>
// decoded = the documents the statement decoded (MemStore.doc_loads less the visit /
// catch-up's ColCache.decoded, as store_colseek_test.v counts them); seek = ColCache.seek_decoded
// over it; class = scan when decoded 0, seek when decoded = seek > 0, walk otherwise. An UPDATE
// / DELETE is counted over its finder (SqlWrite.target_comp, as store_sql_write runs it), then
// written through pg_write on both stores (its tag is its rows).
//
// REPORT mode (slice C1): it asserts only that every cell's rows are EQUAL to the twin's; the
// table it prints is the area's measurement of which shapes walk.

fn testsuite_begin() {
	store_ring2_register()
	journal_ring2_register()
	audit_ring2_register()
	store_ft_ring2_register()
	live_ring2_register()
	store_ring2_register_env_main()
	live_ring2_register_env_main()
	ring2_registry_seal()
}

fn ss_open(url string, bytes string) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if bytes != '' {
		if e := store_col_cache_apply(h, bytes) {
			panic('col-cache: ${render_canonical(e)}')
		}
	}
	return h
}

fn ss_put(h cx.Node, text string) {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
}

fn ss_ms(h cx.Node) &MemStore {
	return store_for_guard(h) or { panic('no store') }
}

struct SsCount {
	visits  int
	decoded int
	seek    int
	loads   u64
}

fn ss_count(h cx.Node) SsCount {
	ms := ss_ms(h)
	if ms.col_cache == unsafe { nil } {
		return SsCount{
			loads: ms.doc_loads
		}
	}
	cc := unsafe { ms.col_cache }
	return SsCount{
		visits:  cc.visits
		decoded: cc.decoded
		seek:    cc.seek_decoded
		loads:   ms.doc_loads
	}
}

// a read through the Postgres wire's own path (pg_run: the visit ahead, the catalog summary):
// its rows, or its refusal's text
fn ss_pg(h cx.Node, q string) string {
	mut s := PgSession{
		local: h
	}
	rows, _, _, perr := pg_run(mut s, q, []?string{}, []int{})
	if m := perr {
		return 'refused: ${m.bytestr()}'
	}
	return rows.map(render_canonical(it)).join('\n')
}

// pg_write's answer: the command tag, or the refusal's text
fn ss_write(h cx.Node, q string) string {
	mut s := PgSession{
		local: h
	}
	tag, perr := pg_write(mut s, q, []?string{}, []int{})
	if m := perr {
		return 'refused: ${m.bytestr()}'
	}
	return tag
}

// the finder of an UPDATE / DELETE as store_sql_write runs it: its rows
fn ss_find(h cx.Node, q string) string {
	w := store_sql_parse_write(q, []?string{}, []int{}) or { return 'refused: ${err}' }
	src := w.target_comp() or { return 'refused: ${err}' }
	mut ms := ss_ms(h)
	store_lock_enter(mut ms)
	rows, rerr, rok := store_server_query_planar_rows(h, src)
	store_lock_exit(mut ms)
	if !rok {
		return 'refused: ${render_canonical(rerr)}'
	}
	return rows.map(render_canonical(it)).join('\n')
}

// one census cell's reading
struct SsCell {
	shape   string
	stmt    string
	class   string
	decoded int
	seek    int
	visits  int
	equal   bool
}

fn (c SsCell) line() string {
	return 'SHAPE ${c.shape} ${c.stmt} class=${c.class} decoded=${c.decoded} seek=${c.seek} visits=+${c.visits} rows=${if c.equal {
		'EQUAL'
	} else {
		'UNEQUAL'
	}}'
}

fn ss_cell(shape string, stmt string, a SsCount, b SsCount, equal bool) SsCell {
	n := int(b.loads - a.loads) - (b.decoded - a.decoded)
	sk := b.seek - a.seek
	class := if n == 0 {
		'scan'
	} else if n == sk {
		'seek'
	} else {
		'walk'
	}
	return SsCell{
		shape:   shape
		stmt:    stmt
		class:   class
		decoded: n
		seek:    sk
		visits:  b.visits - a.visits
		equal:   equal
	}
}

// the census's table shapes: (E) every row carries every column, (L) one row of each table
// lacks a column, (N) a products element nested under another root, (O) a cap smaller than a
// table's list
const ss_shapes = ['E', 'L', 'N', 'O']

fn ss_seed(h cx.Node, shape string) {
	for i in 1 .. 11 {
		ss_put(h, '[customers id=${i} name="c${i}" city="t${i % 4}"]')
	}
	for i in 1 .. 61 {
		ss_put(h, '[products id=${i} price=${(i * 37) % 900 + 1} name="p${i}" sku="s${i}"]')
	}
	for i in 1 .. 301 {
		ss_put(h, '[orders id=${i} total=${(i * 53) % 900} cust=${i % 10 + 1}]')
	}
	match shape {
		'L' {
			// one row of each table lacks a column the statements name
			ss_put(h, '[products id=61 price=5]')
			ss_put(h, '[orders id=301 cust=3]')
			ss_put(h, '[customers id=11 name="c11"]')
		}
		'N' {
			// a products element under another root: `//products` reaches it
			ss_put(h, '[shipments id=1 [products id=5001 price=7 name="n1" sku="n"]]')
		}
		else {}
	}
}

fn ss_cap(shape string) string {
	return if shape == 'O' { '2048' } else { '100000000' }
}

// the reads: every production of store_sql.v's grammar once — select list {column, expression,
// *, aggregate, window} x FROM {one table, JOIN … ON, comma join} x WHERE {none, =, range, IN,
// BETWEEN, IS NULL, IS NOT NULL, AND, OR, NOT, column against column} x GROUP BY / HAVING x
// ORDER BY x LIMIT / OFFSET — and the pairs the decline rules read: `name` (the column (L)'s
// products row lacks) x each WHERE kind, `SELECT *` x each WHERE kind
const ss_reads = [
	// select list
	'SELECT name FROM products ORDER BY name LIMIT 5',
	'SELECT price FROM products ORDER BY id LIMIT 5',
	'SELECT price * 2 AS p2 FROM products WHERE id = 7',
	'SELECT * FROM products LIMIT 5',
	'SELECT count(*) FROM products',
	'SELECT sum(price) AS s FROM products',
	'SELECT id, row_number() OVER (ORDER BY price, id) AS r FROM products ORDER BY id LIMIT 5',
	// FROM
	'SELECT o.id, c.name FROM orders o JOIN customers c ON c.id = o.cust ORDER BY o.id LIMIT 5',
	'SELECT o.id, c.city FROM orders o JOIN customers c ON c.id = o.cust ORDER BY o.id LIMIT 5',
	'SELECT o.id, c.name FROM orders o, customers c WHERE c.id = o.cust AND o.id < 5 ORDER BY o.id',
	// WHERE x a column every row carries
	'SELECT price FROM products WHERE id = 7',
	'SELECT id FROM products WHERE price > 500 ORDER BY id',
	// WHERE x `name` (lacking on (L)'s one products row)
	'SELECT name FROM products WHERE id = 7',
	'SELECT name FROM products WHERE price > 500 ORDER BY id',
	'SELECT name FROM products WHERE id IN (3, 5, 7) ORDER BY id',
	'SELECT name FROM products WHERE price BETWEEN 100 AND 300 ORDER BY id',
	'SELECT count(*) FROM products WHERE name IS NULL',
	'SELECT count(*) FROM products WHERE name IS NOT NULL',
	'SELECT name FROM products WHERE price > 100 AND id < 20 ORDER BY id',
	'SELECT name FROM products WHERE id = 3 OR price > 800 ORDER BY id',
	'SELECT name FROM products WHERE NOT price > 100 ORDER BY id',
	'SELECT name FROM products WHERE price > id ORDER BY id LIMIT 5',
	"SELECT id FROM products WHERE name = 'p9'",
	// `SELECT *` x each WHERE kind
	'SELECT * FROM products WHERE id = 7',
	'SELECT * FROM products WHERE price > 800 ORDER BY id',
	'SELECT * FROM products WHERE id IN (3, 5) ORDER BY id',
	'SELECT * FROM products WHERE price BETWEEN 100 AND 200 ORDER BY id',
	'SELECT * FROM products WHERE name IS NULL',
	'SELECT * FROM products WHERE price > 100 AND id < 10 ORDER BY id',
	'SELECT * FROM products WHERE id = 3 OR id = 4 ORDER BY id',
	'SELECT * FROM products WHERE NOT id > 3 ORDER BY id',
	'SELECT * FROM products WHERE price > id ORDER BY id LIMIT 3',
	// GROUP BY / HAVING, ORDER BY, LIMIT / OFFSET; orders.total lacks on (L)'s one orders row
	'SELECT cust, count(*) AS n FROM orders GROUP BY cust HAVING count(*) > 20 ORDER BY cust',
	'SELECT cust, sum(total) AS t FROM orders GROUP BY cust ORDER BY cust',
	'SELECT id FROM orders ORDER BY total DESC, id LIMIT 5 OFFSET 3',
	'SELECT count(*) FROM orders WHERE total IS NULL',
]

// the writes, last (they move both stores alike): INSERT, then UPDATE / DELETE x the WHERE kinds
const ss_writes = [
	"INSERT INTO products (id, price, name, sku) VALUES (70, 9, 'p70', 's70')",
	'UPDATE products SET price = 2 WHERE id = 41',
	'UPDATE products SET price = 3 WHERE price > 890',
	'UPDATE products SET price = 4 WHERE id IN (42, 43)',
	'UPDATE products SET price = 5 WHERE price BETWEEN 880 AND 889',
	'UPDATE products SET price = 6 WHERE name IS NULL',
	'UPDATE products SET price = 7 WHERE id > 44 AND id < 46',
	'UPDATE products SET price = 8 WHERE id = 47 OR id = 48',
	'UPDATE products SET price = 9 WHERE NOT id < 60',
	'UPDATE products SET price = 10 WHERE price = id',
	"UPDATE products SET price = 11 WHERE name = 'p30'",
	'DELETE FROM orders WHERE id = 1',
	'DELETE FROM orders WHERE total > 898',
	'DELETE FROM orders WHERE id IN (2)',
	'DELETE FROM orders WHERE id BETWEEN 3 AND 3',
	'DELETE FROM orders WHERE total IS NULL',
	'DELETE FROM orders WHERE id > 3 AND id < 5',
	'DELETE FROM orders WHERE id = 5 OR id = 999',
	'DELETE FROM orders WHERE NOT id < 300',
	'DELETE FROM orders WHERE total = cust',
]

// one shape's census: its pair of stores, the visit kept by the wire, every read then every
// write; the cells in statement order
fn ss_census(shape string) []SsCell {
	plain := ss_open('mem://ss-${shape}-plain', '')
	kept := ss_open('mem://ss-${shape}-kept', ss_cap(shape))
	ss_seed(plain, shape)
	ss_seed(kept, shape)
	// the wire's visit keeps the lists and the summary (the standing visit of #109)
	for t in ['products', 'orders', 'customers'] {
		q := 'SELECT count(*) FROM ${t}'
		assert ss_pg(kept, q) == ss_pg(plain, q), '${shape}: ${q}'
	}
	mut out := []SsCell{}
	for q in ss_reads {
		a := ss_count(kept)
		got := ss_pg(kept, q)
		b := ss_count(kept)
		exp := ss_pg(plain, q)
		out << ss_cell(shape, q, a, b, got == exp)
		if got != exp {
			eprintln('  ${shape} ${q}\n    kept:  ${got}\n    plain: ${exp}')
		}
	}
	for q in ss_writes {
		a := ss_count(kept)
		found := if q.starts_with('INSERT') { '' } else { ss_find(kept, q) }
		b := ss_count(kept)
		exp := if q.starts_with('INSERT') { '' } else { ss_find(plain, q) }
		// INSERT has no finder: its own write is the statement
		tag := ss_write(kept, q)
		c := ss_count(kept)
		etag := ss_write(plain, q)
		if q.starts_with('INSERT') {
			out << ss_cell(shape, q, a, c, tag == etag)
		} else {
			out << ss_cell(shape, q, a, b, found == exp && tag == etag)
		}
		if found != exp || tag != etag {
			eprintln('  ${shape} ${q}\n    kept:  ${found} | ${tag}\n    plain: ${exp} | ${etag}')
		}
	}
	return out
}

fn test_the_statement_shape_census_report() {
	mut walks := []string{}
	mut unequal := []string{}
	for shape in ss_shapes {
		for c in ss_census(shape) {
			println(c.line())
			if c.class == 'walk' {
				walks << '${c.shape} | ${c.stmt}'
			}
			if !c.equal {
				unequal << c.line()
			}
		}
	}
	println('CENSUS walks ${walks.len}:')
	for w in walks {
		println('  WALK ${w}')
	}
	assert unequal.len == 0, 'rows differ from the uncached twin:\n${unequal.join('\n')}'
}

// the stated walks (slice C2): "<table shape> | <statement> | <reason>" — what still reads every
// document in the census, word for word the list store.md §6.6 prints
const ss_stated_walks = [
	'O | SELECT name FROM products ORDER BY name LIMIT 5 | the list is larger than col-cache allows: the statement reads every document',
	'O | SELECT price FROM products ORDER BY id LIMIT 5 | the list is larger than col-cache allows: the statement reads every document',
	'O | SELECT * FROM products LIMIT 5 | the list is larger than col-cache allows: the statement reads every document',
	'O | SELECT o.id, c.name FROM orders o JOIN customers c ON c.id = o.cust ORDER BY o.id LIMIT 5 | the list is larger than col-cache allows: the statement reads every document',
	'O | SELECT o.id, c.city FROM orders o JOIN customers c ON c.id = o.cust ORDER BY o.id LIMIT 5 | the list is larger than col-cache allows: the statement reads every document',
	'O | SELECT price FROM products WHERE id = 7 | the list is larger than col-cache allows: the statement reads every document',
	'O | SELECT name FROM products WHERE id = 7 | the list is larger than col-cache allows: the statement reads every document',
	'O | SELECT * FROM products WHERE id = 7 | the list is larger than col-cache allows: the statement reads every document',
	'O | SELECT cust, count(*) AS n FROM orders GROUP BY cust HAVING count(*) > 20 ORDER BY cust | the list is larger than col-cache allows: the statement reads every document',
	'O | SELECT cust, sum(total) AS t FROM orders GROUP BY cust ORDER BY cust | the list is larger than col-cache allows: the statement reads every document',
	'O | SELECT id FROM orders ORDER BY total DESC, id LIMIT 5 OFFSET 3 | the list is larger than col-cache allows: the statement reads every document',
	'O | UPDATE products SET price = 2 WHERE id = 41 | the list is larger than col-cache allows: the statement reads every document',
	'O | UPDATE products SET price = 3 WHERE price > 890 | the list is larger than col-cache allows: the statement reads every document',
	'O | UPDATE products SET price = 4 WHERE id IN (42, 43) | the list is larger than col-cache allows: the statement reads every document',
	'O | UPDATE products SET price = 5 WHERE price BETWEEN 880 AND 889 | the list is larger than col-cache allows: the statement reads every document',
	'O | UPDATE products SET price = 6 WHERE name IS NULL | the list is larger than col-cache allows: the statement reads every document',
	'O | UPDATE products SET price = 7 WHERE id > 44 AND id < 46 | the list is larger than col-cache allows: the statement reads every document',
	'O | UPDATE products SET price = 8 WHERE id = 47 OR id = 48 | the list is larger than col-cache allows: the statement reads every document',
	'O | UPDATE products SET price = 9 WHERE NOT id < 60 | the list is larger than col-cache allows: the statement reads every document',
	'O | UPDATE products SET price = 10 WHERE price = id | the list is larger than col-cache allows: the statement reads every document',
	'O | UPDATE products SET price = 11 WHERE name = \'p30\' | the list is larger than col-cache allows: the statement reads every document',
	'O | DELETE FROM orders WHERE id = 1 | the list is larger than col-cache allows: the statement reads every document',
	'O | DELETE FROM orders WHERE total > 898 | the list is larger than col-cache allows: the statement reads every document',
	'O | DELETE FROM orders WHERE id IN (2) | the list is larger than col-cache allows: the statement reads every document',
	'O | DELETE FROM orders WHERE id BETWEEN 3 AND 3 | the list is larger than col-cache allows: the statement reads every document',
	'O | DELETE FROM orders WHERE total IS NULL | the list is larger than col-cache allows: the statement reads every document',
	'O | DELETE FROM orders WHERE id > 3 AND id < 5 | the list is larger than col-cache allows: the statement reads every document',
	'O | DELETE FROM orders WHERE id = 5 OR id = 999 | the list is larger than col-cache allows: the statement reads every document',
	'O | DELETE FROM orders WHERE NOT id < 300 | the list is larger than col-cache allows: the statement reads every document',
	'O | DELETE FROM orders WHERE total = cust | the list is larger than col-cache allows: the statement reads every document',
]

// slice C2 — the census ASSERTED: each cell's class against the stated walks below (store.md
// §6.6 prints this list as "what still reads every document"). A cell that walks and is not
// listed fails 'SHAPE … walks and is not a stated walk'; a listed walk that no longer walks
// fails too (the list stays true). A cell that reads a column some row lacks and has no
// conjunct to seek by is NOT listed: it reads the kept list (cx-platform-store#118).
fn ss_stated(entry string) (string, string) {
	p := entry.split(' | ')
	return '${p[0]} | ${p[1]}', p[2]
}

fn test_the_statement_shape_census_asserted() {
	mut stated := map[string]string{}
	for e in ss_stated_walks {
		k, why := ss_stated(e)
		stated[k] = why
	}
	mut bad := []string{}
	mut seen := map[string]bool{}
	for shape in ss_shapes {
		for c in ss_census(shape) {
			k := '${c.shape} | ${c.stmt}'
			if !c.equal {
				bad << '${c.line()} — rows differ from the uncached twin'
			}
			if c.class == 'walk' {
				seen[k] = true
				if k !in stated {
					bad << '${c.line()} — walks and is not a stated walk'
				}
			} else if k in stated {
				bad << '${c.line()} — a stated walk (${stated[k]}) that no longer walks'
			}
		}
	}
	for k, _ in stated {
		if k !in seen && !bad.any(it.contains('SHAPE ${k.replace(' | ', ' ')} ')) {
			bad << 'SHAPE ${k} — a stated walk no cell of the census reads'
		}
	}
	for b in bad {
		println('C2 ${b}')
	}
	assert bad.len == 0, 'the census: ${bad.len} cells off the stated list:\n${bad.join('\n')}'
}
