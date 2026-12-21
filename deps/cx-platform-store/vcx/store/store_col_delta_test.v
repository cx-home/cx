module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os

// store_col_delta_test.v — cx-platform-store#109 slice T (DESIGN-109 issuecomment-7364519919
// section 5): the differential test of the column cache across writes. A store opened with
// `col-cache=BYTES` takes a seeded sequence of writes — puts into three tables, a put with a
// new attribute, a put of a new root name, deletes (the first row, the last row, a middle row,
// a hot row, a cold row), UPDATEs, refs checkpoints on a cxpack store with a lowered floor —
// and after EACH step its kept state is compared with that of a store opened fresh on the same
// documents in the same order (store_root_keys: the cold stack's order, then the hot keys):
// every kept list (each table's rows, every cell as name=value, in order) and the catalog
// summary (order, cols, vals, counts, present), field by field, plus `count(*)` of each table.
// Each step also reads ColCache.visits and .decoded: the design's rule is that a write costs
// what the write changed — after the first visit no step makes another.
//
// The two claims are asserted separately: EQUAL after every step (green on store main: the
// visit makes the state again), and NO VISIT after the first (red on store main: every step
// visits every document). Each sequence is its own test so each slice reads its own green:
// slice P the put-only one, D the deletes / updates, K the checkpoints, all three the random.
// The named-key overwrite probe (DESIGN-109 4, "a defect to probe") reports what it finds and
// asserts nothing: an inequality there is filed on its own.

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

const cd_cap = '100000000'

fn cd_open(url string, bytes string) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open ${url}: ${render_canonical(h)}'
	if bytes != '' {
		if e := store_col_cache_apply(h, bytes) {
			panic('col-cache: ${render_canonical(e)}')
		}
	}
	return h
}

fn cd_put_text(h cx.Node, text string) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put ${text}: ${render_canonical(r)}'
	return sw_scalar(r)
}

fn cd_delete(h cx.Node, hash string) {
	r := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(hash)]) or {
		panic('delete: ${err}')
	}
	assert !is_err_value(r), 'delete ${hash}: ${render_canonical(r)}'
}

// an UPDATE through the SQL write path (store_sql_write, as `[$store:sql h "UPDATE …" {writer:
// …}]` runs it: a put of the new record and a delete of the old one, under the op lock)
fn cd_sql_write(h cx.Node, q string) {
	w := store_sql_parse_write(q, []?string{}, []int{}) or { panic('${q}: ${err.msg()}') }
	mut ms := cd_ms(h)
	store_lock_enter(mut ms)
	res := store_sql_write(h, w, 'principal:cd-test', '', ms.url) or {
		store_lock_exit(mut ms)
		panic('${q}: ${err.msg()}')
	}
	store_lock_exit(mut ms)
	assert res.count == 1, '${q}: ${res.tag} count ${res.count}'
}

fn cd_ms(h cx.Node) &MemStore {
	return store_for_guard(h) or { panic('no store') }
}

fn cd_visits(h cx.Node) (int, int) {
	ms := cd_ms(h)
	if ms.col_cache == unsafe { nil } {
		return -1, -1
	}
	cc := unsafe { ms.col_cache }
	return cc.visits, cc.decoded
}

// the live keys in the store's order with their root names (blobs skipped, as the visit does)
fn cd_order(h cx.Node) [][]string {
	ms := cd_ms(h)
	mut m := unsafe { ms }
	store_lock_enter(mut m)
	keys := store_root_keys(ms).clone()
	store_lock_exit(mut m)
	mut out := [][]string{}
	for k in keys {
		if store_root_is_blob(ms, k) {
			continue
		}
		d := store_doc_node(ms, k) or { panic('doc ${k}: ${err.msg()}') }
		name := if d.is_element() { d.element().name } else { '' }
		out << [k, name]
	}
	return out
}

// a store opened fresh on the same documents, in the same order, with the same option
fn cd_fresh(h cx.Node, url string) cx.Node {
	f := cd_open(url, cd_cap)
	ms := cd_ms(h)
	for kn in cd_order(h) {
		d := store_doc_node(ms, kn[0]) or { panic('doc ${kn[0]}: ${err.msg()}') }
		r := store_stdlib_builtin_inner('store-put-doc', [f, d]) or { panic('fresh put: ${err}') }
		assert !is_err_value(r), 'fresh put: ${render_canonical(r)}'
	}
	return f
}

// the kept state of a store: the catalog summary field by field, then each table's kept
// list (rows, every cell name=value in the record's order) and its count(*). The summary is
// read first: on a store whose state is not current it is the read that makes the visit.
fn cd_snap(h cx.Node) []string {
	c := store_sql_catalog_summary(h) or { panic('summary: ${err.msg()}') }
	mut out := []string{}
	out << 'order ${c.order}'
	mut ck := c.cols.keys()
	ck.sort()
	out << 'cols-tables ${ck}'
	mut vk := c.vals.keys()
	vk.sort()
	out << 'vals-tables ${vk}'
	mut nk := c.counts.keys()
	nk.sort()
	out << 'counts-tables ${nk}'
	mut pk := c.present.keys()
	pk.sort()
	out << 'present-tables ${pk}'
	for t in c.order {
		cols := c.cols[t] or { []string{} }
		out << '${t} cols ${cols}'
		cnt := c.counts[t] or { -1 }
		out << '${t} count ${cnt}'
		mut tv := map[string][]string{}
		if t in c.vals {
			tv = c.vals[t].clone()
		}
		mut tvk := tv.keys()
		tvk.sort()
		out << '${t} vals-cols ${tvk}'
		for col in tvk {
			vs := tv[col] or { []string{} }
			out << '${t}.${col} vals ${vs}'
		}
		mut tp := map[string]int{}
		if t in c.present {
			tp = c.present[t].clone()
		}
		mut tpk := tp.keys()
		tpk.sort()
		out << '${t} present-cols ${tpk}'
		for col in tpk {
			pn := tp[col] or { -1 }
			out << '${t}.${col} present ${pn}'
		}
	}
	for t in c.order {
		if !store_colscan_ident(t) {
			continue
		}
		l := store_columns_cached(h, '//${t}', ['id'], []string{}) or { panic('//${t}: no list') }
		out << '//${t} rows'
		out << cd_rows(l)
		out << '//${t} count(*) ${cd_count(h, t)}'
	}
	return out
}

fn cd_rows(v cx.Node) []string {
	l := v.shaped_record_list() or { return ['not a list: ${render_canonical(v)}'] }
	mut out := []string{cap: l.len()}
	for i in 0 .. l.len() {
		r := l.record(i)
		mut cells := []string{cap: r.map_len()}
		for j in 0 .. r.map_len() {
			e := r.map_entry_at(j)
			cells << '${e.key_value.string_value()}=${render_canonical(e.value)}'
		}
		out << '  ${cells.join(' ')}'
	}
	return out
}

fn cd_count(h cx.Node, t string) string {
	mut env := code.new_sandbox_env()
	q := 'SELECT count(*) FROM ${t}'
	r := store_planar_query_env('store-sql', [h, cx.mk_string(q)], mut env) or {
		return 'error: ${err}'
	}
	return render_canonical(r)
}

// the first line two snapshots differ at (or '')
fn cd_diff(got []string, want []string) string {
	n := if got.len < want.len { got.len } else { want.len }
	for i in 0 .. n {
		if got[i] != want[i] {
			return 'line ${i}: kept ${got[i]} | fresh ${want[i]}'
		}
	}
	if got.len != want.len {
		return 'kept ${got.len} lines, fresh ${want.len}'
	}
	return ''
}

// a deterministic sequence (no clock, no global rand): a 32-bit LCG
struct CdRand {
mut:
	s u32
}

fn (mut r CdRand) next(n int) int {
	r.s = r.s * 1664525 + 1013904223
	return int((r.s >> 8) % u32(n))
}

// the run of one sequence: the store under test, its fresh twins, the record of each step
struct CdRun {
	name string
	h    cx.Node
mut:
	step    int
	next_id int = 1000
	base    int // visits after the first snapshot
	unequal []string
	visited []string
	lines   []string
}

// the measured run: its ids go on from the seeding run's (no put repeats a document)
fn cd_run_new(name string, h cx.Node, seeded &CdRun) CdRun {
	mut r := CdRun{
		name:    name
		h:       h
		next_id: seeded.next_id
	}
	// the first read: the one visit the sequence may make
	r.check('start')
	r.base, _ = cd_visits(h)
	return r
}

// check compares the store's kept state with a fresh store's after one step, and notes
// the visits / decoded the step's reads made
fn (mut r CdRun) check(kind string) {
	v0, d0 := cd_visits(r.h)
	got := cd_snap(r.h)
	v1, d1 := cd_visits(r.h)
	f := cd_fresh(r.h, 'mem://cd-fresh-${r.name}-${r.step}-${os.getpid()}')
	want := cd_snap(f)
	store_stdlib_builtin_inner('store-close', [f]) or {}
	diff := cd_diff(got, want)
	eq := if diff == '' { 'equal' } else { 'UNEQUAL' }
	line := '${r.name} step ${r.step} ${kind}: visits +${v1 - v0} decoded +${d1 - d0} ${eq}'
	r.lines << line
	println(line)
	if diff != '' {
		r.unequal << '${line}: ${diff}'
	}
	if kind != 'start' && v1 > v0 {
		r.visited << line
	}
	r.step++
}

fn (mut r CdRun) id() int {
	r.next_id++
	return r.next_id
}

fn (mut r CdRun) put_order() string {
	i := r.id()
	return cd_put_text(r.h,
		'[orders id=${i} customer_id=${i % 37 + 1} total=${(i * 37) % 900} paid=${i % 3 != 0}]')
}

fn (mut r CdRun) put_customer() string {
	i := r.id()
	return cd_put_text(r.h, '[customers id=${i} name="c${i}" city="t${i % 5}"]')
}

fn (mut r CdRun) put_product() string {
	i := r.id()
	return cd_put_text(r.h, '[products id=${i} sku="p${i}" price=${i % 97}]')
}

fn (r &CdRun) has_row(table string, tier string) bool {
	ms := cd_ms(r.h)
	for kn in cd_order(r.h) {
		if kn[1] == table && (tier != 'hot' || kn[0] in ms.obj_roots)
			&& (tier != 'cold' || kn[0] !in ms.obj_roots) {
			return true
		}
	}
	return false
}

// the key of the first / last / middle live row of `table` in the store's order, with a
// predicate on the key's tier: 'hot' (in doc_order), 'cold' (in the cold stack), '' any
fn (r &CdRun) row_key(table string, at string, tier string) string {
	ms := cd_ms(r.h)
	mut ks := []string{}
	for kn in cd_order(r.h) {
		if kn[1] != table {
			continue
		}
		hot := kn[0] in ms.obj_roots
		if (tier == 'hot' && !hot) || (tier == 'cold' && hot) {
			continue
		}
		ks << kn[0]
	}
	assert ks.len > 0, '${r.name}: no ${tier} row of ${table}'
	return match at {
		'first' { ks[0] }
		'last' { ks[ks.len - 1] }
		else { ks[ks.len / 2] }
	}
}

fn (mut r CdRun) delete(table string, at string, tier string) {
	if tier == 'hot' && !r.has_row(table, 'hot') {
		// every row went cold at a checkpoint: a put makes one hot
		match table {
			'customers' { r.put_customer() }
			'products' { r.put_product() }
			else { r.put_order() }
		}

		r.check('put (a hot ${table} row to delete)')
	}
	k := r.row_key(table, at, tier)
	cd_delete(r.h, k)
	r.check('delete ${at} ${tier} ${table}')
}

fn (mut r CdRun) update(table string) {
	ms := cd_ms(r.h)
	k := r.row_key(table, 'middle', '')
	d := store_doc_node(ms, k) or { panic('doc: ${err.msg()}') }
	mut id := ''
	for a in d.element().attrs {
		if a.name == 'id' {
			id = render_canonical(cx.mk_scalar_node(store_attr_scalar(a)))
		}
	}
	nv := r.id()
	col := match table {
		'customers' { 'city' }
		'products' { 'price' }
		else { 'total' }
	}

	val := if table == 'customers' { "'u${nv}'" } else { '${nv}' }
	cd_sql_write(r.h, 'UPDATE ${table} SET ${col} = ${val} WHERE id = ${id}')
	r.check('update ${table} id=${id}')
}

// a refs checkpoint now: the flush (which takes one when the delta passed the floor), the
// background job joined and adopted, else a synchronous one; the cold stack is a new one
fn (mut r CdRun) checkpoint() {
	mut ms := cd_ms(r.h)
	before := voidptr(ms.cold)
	store_lock_enter(mut ms)
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	store_ckpt_join(mut ms)
	if voidptr(ms.cold) == before {
		store_cxpack_checkpoint_mode(mut ms, false) or { panic('checkpoint: ${err.msg()}') }
	}
	store_lock_exit(mut ms)
	assert voidptr(ms.cold) != before, '${r.name}: the checkpoint made no new cold stack'
	r.check('checkpoint')
}

// the end of a sequence: every step equal (asserted first), then no step visited
fn (r &CdRun) finish() {
	assert r.unequal.len == 0, '${r.name}: the kept state is not a fresh store\'s after ${r.unequal.len} steps:\n${r.unequal.join('\n')}'
	v, d := cd_visits(r.h)
	println('${r.name}: ${r.step} steps, visits ${v} (${v - r.base} after the first), decoded ${d}, ${r.visited.len} steps visited')
	assert r.visited.len == 0, '${r.name}: ${r.visited.len} of ${r.step - 1} steps made a visit after the first (DESIGN-109: a write costs what it changed):\n${r.visited.join('\n')}'
}

fn cd_seed(mut r CdRun, orders int, customers int, products int) {
	for _ in 0 .. customers {
		r.put_customer()
	}
	for _ in 0 .. products {
		r.put_product()
	}
	for _ in 0 .. orders {
		r.put_order()
	}
}

fn cd_file_store(tag string, floor int) (cx.Node, string) {
	base := os.join_path(os.temp_dir(), 'cx_cd_${tag}_${os.getpid()}')
	os.rmdir_all(base) or {}
	h := cd_open('file://${base}/s', cd_cap)
	mut ms := cd_ms(h)
	ms.refs_floor = floor
	return h, base
}

// slice P's sequence: puts only — into each of the three tables, singly and in runs, a put
// with an attribute no row had, a put of a root name no document had
fn test_col_delta_puts() {
	h := cd_open('mem://cd-puts-${os.getpid()}', cd_cap)
	mut r0 := CdRun{
		name: 'puts'
		h:    h
	}
	cd_seed(mut r0, 120, 30, 12)
	mut r := cd_run_new('puts', h, &r0)
	mut g := CdRand{
		s: 109
	}
	for _ in 0 .. 24 {
		n := g.next(3) + 1
		for _ in 0 .. n {
			match g.next(3) {
				0 { r.put_order() }
				1 { r.put_customer() }
				else { r.put_product() }
			}
		}
		r.check('put x${n}')
	}
	i := r.id()
	cd_put_text(h, '[orders id=${i} customer_id=3 total=12 paid=true coupon="spring"]')
	r.check('put new attribute orders.coupon')
	r.put_order()
	r.check('put after the new attribute')
	j := r.id()
	cd_put_text(h, '[returns id=${j} order_id=1001 reason="size"]')
	r.check('put new root name returns')
	cd_put_text(h, '[returns id=${r.id()} order_id=1002 reason="late"]')
	r.put_customer()
	r.check('put returns + customers')
	r.finish()
}

// slice D's sequence (on a mem store: every key hot): deletes of the first, the last and a
// middle row of each table, an UPDATE of each (a put and a delete), puts between
fn test_col_delta_deletes_and_updates() {
	h := cd_open('mem://cd-del-${os.getpid()}', cd_cap)
	mut r0 := CdRun{
		name: 'deletes'
		h:    h
	}
	cd_seed(mut r0, 150, 30, 12)
	mut r := cd_run_new('deletes', h, &r0)
	for t in ['orders', 'customers', 'products'] {
		for at in ['first', 'last', 'middle'] {
			r.delete(t, at, '')
		}
		r.update(t)
	}
	r.put_order()
	r.check('put')
	r.delete('orders', 'last', '')
	r.update('orders')
	r.put_customer()
	r.delete('customers', 'first', '')
	r.finish()
}

// slice K's sequence (a cxpack store, the floor lowered): puts with a checkpoint every few
// steps — the cold stack is replaced and the live order is the same
fn test_col_delta_checkpoints() {
	h, base := cd_file_store('ckpt', 16)
	defer {
		os.rmdir_all(base) or {}
	}
	mut r0 := CdRun{
		name: 'checkpoints'
		h:    h
	}
	cd_seed(mut r0, 80, 20, 8)
	r0.checkpoint()
	mut r := cd_run_new('checkpoints', h, &r0)
	mut g := CdRand{
		s: 1090
	}
	for round in 0 .. 6 {
		for _ in 0 .. g.next(4) + 2 {
			match g.next(3) {
				0 { r.put_order() }
				1 { r.put_customer() }
				else { r.put_product() }
			}
		}
		r.check('puts round ${round}')
		r.checkpoint()
	}
	r.finish()
}

// all of it at once, seeded: a cxpack store with a lowered floor, puts, deletes of hot and
// cold rows (first, last, middle), UPDATEs, checkpoints, a new attribute, a new root name
fn test_col_delta_random() {
	h, base := cd_file_store('rand', 24)
	defer {
		os.rmdir_all(base) or {}
	}
	mut r0 := CdRun{
		name: 'random'
		h:    h
	}
	cd_seed(mut r0, 100, 25, 10)
	r0.checkpoint()
	mut r := cd_run_new('random', h, &r0)
	mut g := CdRand{
		s: 20261202
	}
	tables := ['orders', 'customers', 'products']
	ats := ['first', 'last', 'middle']
	for s in 0 .. 40 {
		if s == 13 {
			cd_put_text(h, '[customers id=${r.id()} name="n" city="t1" tier="gold"]')
			r.check('put new attribute customers.tier')
			continue
		}
		if s == 27 {
			cd_put_text(h, '[refunds id=${r.id()} amount=5]')
			r.check('put new root name refunds')
			continue
		}
		match g.next(10) {
			0, 1, 2, 3 {
				n := g.next(3) + 1
				for _ in 0 .. n {
					match g.next(3) {
						0 { r.put_order() }
						1 { r.put_customer() }
						else { r.put_product() }
					}
				}
				r.check('put x${n}')
			}
			4 {
				r.delete(tables[g.next(3)], ats[g.next(3)], 'hot')
			}
			5, 6 {
				r.delete(tables[g.next(3)], ats[g.next(3)], 'cold')
			}
			7 {
				r.update(tables[g.next(3)])
			}
			else {
				r.put_order()
				r.checkpoint()
			}
		}
	}
	r.finish()
}

// DESIGN-109 4, "a defect to probe, not assumed": a named-key overwrite (store_root_put with
// overwrite, as a remote put's ref advance makes it) changes a document in place without
// changing doc_order or cold_dead. cx-platform-store#111 (DESIGN-111 S3): asserted — the kept
// state equals a fresh store's after the overwrite, and the overwrite makes the next statement
// visit every document once (store_root_replaced). Red before #111 S2: UNEQUAL, visits +0.
fn test_col_delta_overwrite_probe() {
	h := cd_open('mem://cd-over-${os.getpid()}', cd_cap)
	mut r0 := CdRun{
		name: 'overwrite'
		h:    h
	}
	cd_seed(mut r0, 40, 10, 5)
	ka := r0.put_order()
	r0.put_order()
	// C's root, C itself no longer a live document (its objects stay): after the overwrite
	// the store holds C at A's place, and a fresh store on the same documents does too
	kc := cd_put_text(h, '[orders id=99999 customer_id=2 total=1 paid=true]')
	mut ms := cd_ms(h)
	store_lock_enter(mut ms)
	rc := (ms.obj_roots[kc] or { panic('no root of ${kc}') }).clone()
	store_lock_exit(mut ms)
	cd_delete(h, kc)
	mut r := cd_run_new('overwrite', h, &r0)
	store_lock_enter(mut ms)
	store_ref_advance_local(mut ms, ka, rc)
	store_lock_exit(mut ms)
	d := store_doc_node(ms, ka) or {
		println('OVERWRITE-PROBE ${ka} does not read after the overwrite: ${err.msg()}')
		return
	}
	println('OVERWRITE-PROBE ${ka} now reads ${render_canonical(d)}')
	r.check('overwrite ${ka} with the root of ${kc}')
	verdict := if r.unequal.len == 0 { 'EQUAL' } else { 'UNEQUAL: ${r.unequal[0]}' }
	println('OVERWRITE-PROBE ${verdict}')
	v, _ := cd_visits(h)
	println('OVERWRITE-PROBE visits after the overwrite +${v - r.base}')
	assert r.unequal.len == 0, 'OVERWRITE-PROBE ${verdict} visits +${v - r.base}'
	assert v - r.base == 1, 'OVERWRITE-PROBE visits after the overwrite +${v - r.base} (want +1)'
}

// ---------------------------------------------------------------------------------------
// cx-platform-store#112 slice S4 (DESIGN-112 issuecomment-7379421146): the differential of
// the kept-list seek. WHERE reads and UPDATE / DELETE … WHERE run through the Postgres wire's
// own path (pg_run / pg_write on a PgSession: the visit ahead, `SELECT *` through the catalog
// summary, the write under the op lock) on THREE arms holding the same documents:
//   seek    — col-cache, the seek as built (on store main: the column scan / the walk),
//   noseek  — col-cache with the seek switched off (CX_STORE_COLSEEK=0's test global),
//   nocache — no col-cache: the answer of record.
// The noseek arm runs with g_store_colseek_off set (S2's test global); each statement's line
// prints the seek arm's ColCache.seek_decoded beside its visits / decoded.
// Every statement: the rows (columns + render_canonical of each row) equal on the three arms,
// a write's tag (or its refusal) equal, and after each write the stores' document sets equal.
// The kept arms make no visit after the first statement, except the statement right after a
// checkpoint (the stand drops there: that statement visits, the next ones do not).
// The test asserts answers, not decodes: it is green before the seek and stays green after.

fn cw_file_store(tag string, floor int, bytes string) (cx.Node, string) {
	base := os.join_path(os.temp_dir(), 'cx_cw_${tag}_${os.getpid()}')
	os.rmdir_all(base) or {}
	h := cd_open('file://${base}/s', bytes)
	mut ms := cd_ms(h)
	ms.refs_floor = floor
	return h, base
}

fn cw_pg_err(b []u8) string {
	return 'ERR ' + b.bytestr().replace('\0', '|')
}

// a SELECT as the wire runs it: the columns, then each row
fn cw_select(h cx.Node, q string) string {
	mut s := PgSession{
		local: h
		mount: 's'
	}
	rows, cols, _, perr := pg_run(mut s, q, []?string{}, []int{})
	if m := perr {
		return cw_pg_err(m)
	}
	mut out := ['cols ${cols}']
	for r in rows {
		out << render_canonical(r)
	}
	return out.join('\n')
}

// an UPDATE / DELETE as the wire runs it: its tag, or its refusal
fn cw_write(h cx.Node, q string) string {
	mut s := PgSession{
		local: h
		mount: 's'
		user:  'cw'
	}
	tag, perr := pg_write(mut s, q, []?string{}, []int{})
	if m := perr {
		return cw_pg_err(m)
	}
	return tag
}

// the id attribute of the document under key k, as text
fn cw_id_of(h cx.Node, k string) string {
	d := store_doc_node(cd_ms(h), k) or { panic('doc ${k}: ${err.msg()}') }
	for a in d.element().attrs {
		if a.name == 'id' {
			return render_canonical(cx.mk_scalar_node(store_attr_scalar(a)))
		}
	}
	return ''
}

// the table a statement reads or writes: the word after FROM, or UPDATE's table
fn cw_table(q string) string {
	w := q.split(' ')
	for i, x in w {
		if (x == 'FROM' || x == 'UPDATE') && i + 1 < w.len {
			return w[i + 1]
		}
	}
	return ''
}

fn cw_keys(h cx.Node) []string {
	mut ks := cd_order(h).map(it[0])
	ks.sort()
	return ks
}

fn cw_checkpoint(h cx.Node) {
	mut ms := cd_ms(h)
	before := voidptr(ms.cold)
	store_lock_enter(mut ms)
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	store_ckpt_join(mut ms)
	if voidptr(ms.cold) == before {
		store_cxpack_checkpoint_mode(mut ms, false) or { panic('checkpoint: ${err.msg()}') }
	}
	store_lock_exit(mut ms)
	assert voidptr(ms.cold) != before, 'the checkpoint made no new cold stack'
}

const cw_arm_names = ['seek', 'noseek', 'nocache']

fn cw_seek_decoded(h cx.Node) int {
	ms := cd_ms(h)
	if ms.col_cache == unsafe { nil } {
		return -1
	}
	cc := unsafe { ms.col_cache }
	return cc.seek_decoded
}

struct CwRun {
mut:
	arms       []cx.Node
	n          int
	started    bool
	after_ckpt bool
	// the step before the next statement replaced a root (cx-platform-store#111): that
	// statement must visit exactly once on each kept arm, named by this text
	expect_visit string
	// after a replaced root every kept list is dropped (cx-platform-store#111 S2): each table's
	// first statement after it rebuilds that table's list, one visit, named
	dropped []string
	keys    map[string]string // products / orders id -> document key (every arm puts the same)
	unequal []string
	visited []string
	lines   []string
}

// one statement on each arm; the noseek arm with the seek off
fn (mut r CwRun) on_arms(f fn (cx.Node, string) string, q string) []string {
	mut outs := []string{}
	for i, h in r.arms {
		if i == 1 {
			g_store_colseek_off = true
		}
		outs << f(h, q)
		if i == 1 {
			g_store_colseek_off = false
		}
	}
	return outs
}

fn (mut r CwRun) note(kind string, q string, outs []string, v0 []int, d0 []int) {
	mut dv := []string{}
	mut visits := false
	for i in 0 .. 2 {
		v1, d1 := cd_visits(r.arms[i])
		dv << '${cw_arm_names[i]} visits +${v1 - v0[i]} decoded +${d1 - d0[i]}'
		if v1 > v0[i] {
			visits = true
		}
	}
	dv << 'seek_decoded ${cw_seek_decoded(r.arms[0])}'
	mut eq := 'EQUAL'
	for i in 0 .. 2 {
		if outs[i] != outs[2] {
			eq = 'UNEQUAL'
			r.unequal << '${kind} `${q}`: ${cw_arm_names[i]} answered\n${outs[i]}\nnocache answered\n${outs[2]}'
		}
	}
	first := outs[2].split('\n')
	more := if first.len > 1 { ' +${first.len - 1} rows' } else { '' }
	line := 'cw ${r.n} ${kind} `${q}` -> ${first[0]}${more} | ${dv.join(', ')} ${eq}'
	r.lines << line
	println(line)
	if r.expect_visit != '' {
		for i in 0 .. 2 {
			v1, _ := cd_visits(r.arms[i])
			if v1 - v0[i] != 1 {
				r.unequal << '${r.expect_visit}: the ${cw_arm_names[i]} arm visited +${v1 - v0[i]} on `${q}` (want +1: the replaced root drops the stand)'
			}
		}
		println('cw ${r.n} the visit after ${r.expect_visit}: expected +1 on each kept arm')
	} else if visits && r.started && !r.after_ckpt {
		t := cw_table(q)
		if t in r.dropped {
			println('cw ${r.n} the visit after the replaced root: ${t}\'s first statement rebuilds its list')
		} else {
			r.visited << line
		}
	}
	r.dropped = r.dropped.filter(it != cw_table(q))
	r.expect_visit = ''
	r.started = true
	r.after_ckpt = false
	r.n++
}

fn (r &CwRun) counters() ([]int, []int) {
	mut v := []int{}
	mut d := []int{}
	for i in 0 .. 2 {
		a, b := cd_visits(r.arms[i])
		v << a
		d << b
	}
	return v, d
}

fn (mut r CwRun) sel(q string) {
	v0, d0 := r.counters()
	outs := r.on_arms(cw_select, q)
	r.note('select', q, outs, v0, d0)
}

// a write: the tag (or the refusal) equal, then the document sets equal; want '' = any
fn (mut r CwRun) write(q string, want string) {
	v0, d0 := r.counters()
	outs := r.on_arms(cw_write, q)
	r.note('write', q, outs, v0, d0)
	if want != '' {
		assert outs[2].starts_with(want), '`${q}`: the uncached store answered ${outs[2]}, want ${want}'
	}
	k := cw_keys(r.arms[2])
	for i in 0 .. 2 {
		ki := cw_keys(r.arms[i])
		if ki != k {
			r.unequal << 'after `${q}`: the ${cw_arm_names[i]} store holds ${ki.len} documents, nocache ${k.len} (sets differ)'
		}
	}
}

fn (mut r CwRun) put(id string, text string) {
	mut ks := []string{}
	for h in r.arms {
		ks << cd_put_text(h, text)
	}
	assert ks[0] == ks[1] && ks[1] == ks[2], 'put ${text}: keys ${ks}'
	if id != '' {
		r.keys[id] = ks[0]
	}
}

fn (mut r CwRun) put_dup_attr() {
	el := cx.mk_element(cx.Element{
		name:  'products'
		attrs: [cx.Attribute{
			name:  'id'
			value: cx.sv_of(i64(33))
		}, cx.Attribute{
			name:  'price'
			value: cx.sv_of(i64(4))
		}, cx.Attribute{
			name:  'tag'
			value: cx.sv_of('a')
		}, cx.Attribute{
			name:  'tag'
			value: cx.sv_of('b')
		}]
	})
	mut outs := []string{}
	for h in r.arms {
		res := store_stdlib_builtin_inner('store-put-doc', [h, el]) or {
			cx.mk_string('error: ${err}')
		}
		outs << if is_err_value(res) { 'REFUSED ${render_canonical(res)}' } else { sw_scalar(res) }
	}
	println('cw ${r.n} between: put of an element repeating `tag` -> ${outs[2]}')
	assert outs[0] == outs[2] && outs[1] == outs[2], 'the repeated-name put answered unlike: ${outs}'
	if !outs[2].starts_with('REFUSED') {
		r.keys['p33'] = outs[2]
	}
}

// a replaced root, the overwrite probe's move: the live key k advanced (store_ref_advance_local)
// to the root of `text`'s document, which no key holds (put, its root copied, deleted) — the
// row under k changes its cells, its key stays
fn (mut r CwRun) replace_root(k string, text string) {
	for h in r.arms {
		kc := cd_put_text(h, text)
		mut ms := cd_ms(h)
		store_lock_enter(mut ms)
		rc := (store_root(ms, kc) or { panic('no root of ${kc}') }).clone()
		store_lock_exit(mut ms)
		cd_delete(h, kc)
		store_lock_enter(mut ms)
		store_ref_advance_local(mut ms, k, rc)
		store_lock_exit(mut ms)
	}
	println('cw ${r.n} between: replace the root of ${k} with ${text}\'s')
	r.expect_visit = 'the replaced root of ${k}'
	r.dropped = ['products', 'orders', 'customers']
}

fn (mut r CwRun) delete_key(k string, why string) {
	for h in r.arms {
		cd_delete(h, k)
	}
	println('cw ${r.n} between: delete ${why} ${k}')
}

fn (mut r CwRun) checkpoint() {
	for h in r.arms {
		cw_checkpoint(h)
	}
	println('cw ${r.n} between: checkpoint (each arm a new cold stack)')
	r.after_ckpt = true
}

// the WHERE shapes over every kind of cell the seed holds
fn (mut r CwRun) reads() {
	for q in [
		'SELECT price FROM products WHERE id = 7',
		'SELECT name FROM products WHERE id = 7',
		'SELECT name FROM products WHERE id = 31',
		"SELECT id, sku FROM products WHERE sku = 'p9'",
		'SELECT id FROM products WHERE code = 4',
		"SELECT id FROM products WHERE code = '5'",
		'SELECT id FROM products WHERE code = 5',
		'SELECT id, weight FROM products WHERE weight = 6',
		'SELECT id, qty FROM products WHERE qty = 3.0',
		"SELECT id FROM products WHERE name = 'n3'",
		'SELECT id FROM products WHERE name IS NULL',
		'SELECT id FROM products WHERE name IS NOT NULL',
		'SELECT id FROM products WHERE id = 999999',
		'SELECT id FROM products WHERE price = 3',
		'SELECT * FROM products WHERE id = 7',
		'SELECT * FROM products WHERE id = 31',
		'SELECT id FROM products WHERE id = 7 AND price = 0',
		'SELECT id FROM products WHERE id = 7 OR id = 9',
		'SELECT id FROM products WHERE id IN (3, 5, 31)',
		'SELECT id FROM products WHERE id BETWEEN 5 AND 9',
		'SELECT id FROM products WHERE id < 4',
		'SELECT id FROM products WHERE id >= 30',
		"SELECT id FROM products WHERE tag = 'a'",
		"SELECT id FROM products WHERE tag = 'b'",
		'SELECT price, name FROM products WHERE id = 34',
		'SELECT total FROM orders WHERE id = 17',
		'SELECT * FROM orders WHERE id = 18',
		'SELECT name FROM customers WHERE id = 3',
		'SELECT count(*) FROM products',
		'SELECT count(*) FROM orders',
	] {
		r.sel(q)
	}
}

fn cw_seed(mut r CwRun) {
	for i in 1 .. 21 {
		r.put('', '[customers id=${i} name="c${i}" city="t${i % 4}"]')
	}
	for i in 1 .. 31 {
		cv := if i % 2 == 0 { '${i}' } else { '"${i}"' }
		weight := if i % 3 == 0 { '${i}.0' } else { '${i}.25' }
		r.put('p${i}',
			'[products id=${i} sku="p${i}" name="n${i}" price=${i % 7} code=${cv} weight=${weight} qty=${i % 5}]')
	}
	// two rows put as (id, price) only: `name` (and the rest) lacks on them
	r.put('p31', '[products id=31 price=1]')
	r.put('p32', '[products id=32 price=2]')
	// an element that repeats an attribute name: the text form is refused at the parse (E214),
	// so the element is built as a node and put as one; each arm must answer alike (a refusal
	// on all three, or the same key on all three)
	r.put_dup_attr()
	// a store that is not flat: `//products` holds this one, `/products` does not
	r.put('', '[catalog id=900 [products id=34 price=9 name="nested"]]')
	for i in 1 .. 201 {
		r.put('o${i}', '[orders id=${i} total=${(i * 37) % 900} cust=${i % 20 + 1}]')
	}
}

fn test_col_delta_where_seek() {
	mut r := CwRun{}
	mut bases := []string{}
	for i, name in cw_arm_names {
		h, base := cw_file_store('where-${name}', 24, if i < 2 { cd_cap } else { '' })
		r.arms << h
		bases << base
	}
	defer {
		for b in bases {
			os.rmdir_all(b) or {}
		}
	}
	cw_seed(mut r)
	r.checkpoint()
	r.after_ckpt = false
	// the warm statements: each table's first read makes its one visit (as dw112 warms the
	// 1M set); every statement after them must make none
	for t in ['products', 'orders', 'customers'] {
		r.sel('SELECT count(*) FROM ${t}')
	}
	r.visited.clear()
	r.reads()
	// writes that select one row, none, two (refused, nothing written)
	r.write('UPDATE products SET price = 50 WHERE id = 7', 'UPDATE 1')
	r.write("UPDATE products SET price = 51 WHERE name = 'n8'", 'UPDATE 1')
	r.write('UPDATE products SET price = 52 WHERE code = 10', '')
	r.write('UPDATE products SET price = 53 WHERE weight = 12', '')
	r.write('UPDATE products SET price = 54 WHERE id = 31', 'UPDATE 1')
	r.write('UPDATE products SET price = 55 WHERE id = 999999', 'UPDATE 0')
	r.write('UPDATE products SET price = 56 WHERE id = 34', 'UPDATE 0')
	r.write('UPDATE products SET price = 57 WHERE id IN (3, 5)', 'ERR')
	r.write("UPDATE products SET price = 58 WHERE tag = 'b'", '')
	r.write("UPDATE products SET price = 59 WHERE id = 11 AND sku = 'p11'", 'UPDATE 1')
	r.write('UPDATE products SET price = 60 WHERE id = 12 OR id = 999998', 'UPDATE 1')
	r.reads()
	// between statements: a put, a delete of a document an earlier seek found, a delete of a
	// table's first row
	r.put('p40', '[products id=40 sku="p40" name="n40" price=3 code=40 weight=40.0 qty=0]')
	r.sel('SELECT id, price FROM products WHERE id = 40')
	r.sel('SELECT price FROM products WHERE id = 9')
	r.delete_key(r.keys['p9'], 'products id=9 (found by the read before)')
	r.sel('SELECT price FROM products WHERE id = 9')
	first := cd_order(r.arms[2]).filter(it[1] == 'orders')[0][0]
	first_id := cw_id_of(r.arms[2], first)
	r.delete_key(first, "orders' first row (id ${first_id})")
	// two orders the first-row delete did not take: each DELETE below finds exactly one row,
	// whichever row the checkpoint's cold stack put first
	others := [2, 3, 4].filter(it.str() != first_id)
	r.sel('SELECT count(*) FROM orders')
	r.reads()
	// a replaced root (DESIGN-112 R3 (iii), cx-platform-store#111's move): products id=20's
	// live key now holds [products id=62 …]; the reads and the writes find the NEW value only
	r.replace_root(r.keys['p20'],
		'[products id=62 sku="p62" name="n62" price=6 code=62 weight=62.0 qty=2]')
	r.sel('SELECT price, name FROM products WHERE id = 62')
	r.sel('SELECT price, name FROM products WHERE id = 20')
	r.sel("SELECT id FROM products WHERE name = 'n62'")
	r.reads()
	r.write('UPDATE products SET price = 63 WHERE id = 62', '')
	r.write('UPDATE products SET price = 64 WHERE id = 20', 'UPDATE 0')
	r.sel('SELECT price FROM products WHERE id = 62')
	r.write('DELETE FROM products WHERE id BETWEEN 13 AND 13', 'DELETE 1')
	r.write('DELETE FROM products WHERE id < 2', 'DELETE 1')
	r.write('DELETE FROM products WHERE id = 34', 'DELETE 0')
	r.write('DELETE FROM products WHERE id >= 29 AND id <= 30', 'ERR')
	r.write('DELETE FROM products WHERE id = 999999', 'DELETE 0')
	r.write('DELETE FROM products WHERE name IS NULL', 'ERR')
	r.write('DELETE FROM orders WHERE id = ${others[0]}', 'DELETE 1')
	r.write('DELETE FROM products WHERE qty = 4.0', 'ERR')
	// the checkpoint: the stand drops, the next statement visits, the ones after do not
	r.checkpoint()
	r.reads()
	r.write('UPDATE products SET price = 61 WHERE id = 14', 'UPDATE 1')
	r.write('DELETE FROM products WHERE id = 15', 'DELETE 1')
	r.write('DELETE FROM orders WHERE id = ${others[1]}', 'DELETE 1')
	r.reads()
	assert r.unequal.len == 0, 'where-seek: ${r.unequal.len} statements differ from the uncached store:\n${r.unequal.join('\n')}'
	println('where-seek: ${r.n} statements EQUAL on the three arms, ${r.visited.len} visited after the first (outside the checkpoint), seek arm seek_decoded ${cw_seek_decoded(r.arms[0])}, noseek arm ${cw_seek_decoded(r.arms[1])}')
	assert r.visited.len == 0, 'where-seek: ${r.visited.len} statements made a visit after the first:\n${r.visited.join('\n')}'
}
