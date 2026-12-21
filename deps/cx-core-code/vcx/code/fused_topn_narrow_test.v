module code

import os

// cx-platform-store#93 (core gap A of DESIGN-93): a comprehension over a shaped record list with
// [join]s, safe [where]s, an [order-by] of the generator's int / float fields and a [take N]
// ([drop D] before it) answers from the rows that can reach the N: the pass picks the best M rows
// by the keys over the key columns alone, narrows every source to them (and each joined list to
// the rows their keys name), and the walker answers the SAME comprehension over those few rows
// (fused_topn_narrow.v). It never evaluates a clause itself, so every arm here is the walker's
// answer, byte for byte: ties, a join that drops rows, a duplicate join key, a where that keeps
// one row in five (the pass widens until the N are found), a drop.

// tn_head writes the five lists as CSV files and answers the program head that loads each as a
// shaped record list (typed columns): 6,000 orders, 200 customers, the first 100 of them (`half`),
// 240 rows with 40 customer ids twice (`dup`), 137 products.
fn tn_head(dir string) string {
	mut o := ['id,cid,sku,qty,total,f,paid']
	for i in 1 .. 6001 {
		q := 1 + i % 5
		o << '${i},${1 + (7 * i) % 200},SKU-${1 + (11 * i) % 137},${q},${q * (100 + (13 * i) % 900)},${f64((i * 7919) % 1000) / 8.0},${i % 4 != 0}'
	}
	mut c := ['id,name,city']
	mut h := ['id,name']
	for i in 1 .. 201 {
		c << '${i},c${i},city${i % 5}'
		if i <= 100 {
			h << '${i},h${i}'
		}
	}
	mut d := ['id,name']
	for i in 1 .. 241 {
		d << '${1 + i % 200},d${i}'
	}
	mut p := ['sku,name,price']
	for i in 1 .. 138 {
		p << 'SKU-${i},p${i},${100 + i}'
	}
	mut opens := []string{}
	for name, rows in {
		'o': o
		'c': c
		'h': h
		'd': d
		'p': p
	} {
		path := os.join_path(dir, '${name}.csv')
		os.write_file(path, rows.join('\n') + '\n') or { panic(err) }
		opens << '[= \$x${name} [\$csv:rows [\$io:open \'${path}\' "r"]]]'
	}
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let " + opens.join(' ') +
		' [= \$os [?for [in \$r \$xo] [yield {id: [cast \$r.id :int], cid: [cast \$r.cid :int], sku: \$r.sku, qty: [cast \$r.qty :int], total: [cast \$r.total :int], f: [cast \$r.f :float], paid: [= \$r.paid "true"]}]]]' +
		' [= \$cs [?for [in \$r \$xc] [yield {id: [cast \$r.id :int], name: \$r.name, city: \$r.city}]]]' +
		' [= \$half [?for [in \$r \$xh] [yield {id: [cast \$r.id :int], name: \$r.name}]]]' +
		' [= \$dup [?for [in \$r \$xd] [yield {id: [cast \$r.id :int], name: \$r.name}]]]' +
		' [= \$ps [?for [in \$r \$xp] [yield {sku: \$r.sku, name: \$r.name, price: [cast \$r.price :int]}]]] '
}

fn tn_dir() string {
	dir := os.join_path(os.temp_dir(), 'cx-fused-topn-narrow-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

fn tn_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	mark := g_io_reg.next_id
	defer {
		g_fused_force_off = false
		for id in mark + 1 .. g_io_reg.next_id + 1 {
			io_close_id(id)
		}
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_join_ordered_and_taken_answers_from_the_narrowed_sources_as_the_walker_does() {
	dir := tn_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	tn_lists := tn_head(dir)
	caps_set_all()
	effects_trace_disable()
	shapes := {
		// store#93 q1: an int key, two order keys (desc, asc), a row element yielded
		'q1':            '[?for [in \$o \$os] [join \$cs on [= \$c.id \$o.cid] as=c] [order-by \$o.total desc \$o.id] [take 3] [yield [row id=\$o.id name=\$c.name total=\$o.total]]]'
		// q2: a text key
		'q2':            '[?for [in \$o \$os] [join \$ps on [= \$p.sku \$o.sku] as=p] [order-by \$o.id] [take 3] [yield [row id=\$o.id name=\$p.name qty=\$o.qty]]]'
		// q3: two joins and a where on a bool field
		'q3':            '[?for [in \$o \$os] [join \$cs on [= \$c.id \$o.cid] as=c] [join \$ps on [= \$p.sku \$o.sku] as=p] [where [= \$o.paid true]] [order-by \$o.total desc \$o.id] [take 10] [yield [row id=\$o.id customer=\$c.name product=\$p.name qty=\$o.qty total=\$o.total]]]'
		// the key written on the other side of the equality
		'on-flipped':    '[?for [in \$o \$os] [join \$cs on [= \$o.cid \$c.id] as=c] [order-by \$o.total desc \$o.id] [take 4] [yield {id: \$o.id, n: \$c.name}]]'
		// ties: 5 values of qty over 6,000 rows — the first rows in the list's order
		'ties':          '[?for [in \$o \$os] [join \$cs on [= \$c.id \$o.cid] as=c] [order-by \$o.qty desc] [take 7] [yield (\$o.id, \$c.name)]]'
		// a float key
		'float-key':     '[?for [in \$o \$os] [join \$cs on [= \$c.id \$o.cid] as=c] [order-by \$o.f desc \$o.qty] [take 9] [yield (\$o.id, \$o.f, \$c.city)]]'
		// a drop before the take
		'drop-take':     '[?for [in \$o \$os] [join \$cs on [= \$c.id \$o.cid] as=c] [order-by \$o.total \$o.id desc] [drop 5] [take 6] [yield (\$o.id, \$o.total)]]'
		// an inner join that drops half the rows
		'join-drops':    '[?for [in \$o \$os] [join \$half on [= \$c.id \$o.cid] as=c] [order-by \$o.total desc \$o.id] [take 5] [yield (\$o.id, \$c.name)]]'
		// a duplicate key on the joined side: a row answers once per match
		'join-dup':      '[?for [in \$o \$os] [join \$dup on [= \$c.id \$o.cid] as=c] [order-by \$o.total desc \$o.id] [take 5] [yield (\$o.id, \$c.name)]]'
		// a where that keeps one row in five of the first by id: the pass widens once
		'where-widens':  '[?for [in \$o \$os] [join \$cs on [= \$c.id \$o.cid] as=c] [where [> \$o.qty 4]] [order-by \$o.id] [take 20] [yield (\$o.id, \$c.name)]]'
		// a where on the joined side and a conjunction
		'where-joined':  '[?for [in \$o \$os] [join \$cs on [= \$c.id \$o.cid] as=c] [where [and [= \$c.city "city3"] [> \$o.qty 1]]] [order-by \$o.id desc] [take 4] [yield (\$o.id, \$c.city, \$o.qty)]]'
		// cx-platform-store#107 P2 (topn-text-null): a text key of the generator's list, #93's shape
		'key-text':      '[?for [in \$o \$os] [join \$cs on [= \$c.id \$o.cid] as=c] [order-by \$o.sku \$o.id] [take 3] [yield (\$o.id, \$o.sku, \$c.name)]]'
	}
	for name, q in shapes {
		prog := tn_lists + '[?to-array ' + q + ']]'
		walk := tn_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(300)}'
		assert walk.len > 4, '${name}: no rows'
		r0 := g_fused_topn_runs
		fused := tn_eval(prog, false)
		assert fused == walk, '${name}: ${fused.limit(200)} differs from the walker\'s ${walk.limit(200)}'
		assert g_fused_topn_runs == r0 + 1, '${name}: the narrowing pass did not take it'
	}
}

// a [where] that keeps too few rows for the take however far the pass widens: past half the list
// it stops and the walker runs the comprehension whole — the answer is the walker's either way
fn test_a_take_the_narrowing_cannot_fill_is_the_walkers_answer() {
	dir := tn_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	tn_lists := tn_head(dir)
	caps_set_all()
	effects_trace_disable()
	shapes := {
		// a where that keeps one row in 6,000: the pass widens, then stops
		'where-rare':    '[?for [in \$o \$os] [join \$cs on [= \$c.id \$o.cid] as=c] [where [= \$o.id 17]] [order-by \$o.total desc] [take 3] [yield (\$o.id, \$c.name)]]'
		// fewer rows than the take asks for
		'take-past-end': '[?for [in \$o \$os] [join \$cs on [= \$c.id \$o.cid] as=c] [where [< \$o.id 3]] [order-by \$o.id desc] [take 50] [yield \$o.id]]'
	}
	for name, q in shapes {
		prog := tn_lists + '[?to-array ' + q + ']]'
		walk := tn_eval(prog, true)
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(300)}'
		assert walk.len > 4, '${name}: no rows'
		r0 := g_fused_topn_runs
		fused := tn_eval(prog, false)
		assert fused == walk, '${name}: ${fused.limit(200)} differs from the walker\'s ${walk.limit(200)}'
		assert g_fused_topn_runs == r0, '${name}: answered from narrowed sources that cannot hold the take'
	}
}

// what the pass leaves the walker, whole: a key it cannot rank over a column (a joined field, an
// expression), a [where] that could refuse on a row the narrowing would never read
// (arithmetic), a left join, no [take]
fn test_a_shape_the_narrowing_cannot_prove_stays_the_walkers() {
	dir := tn_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	tn_lists := tn_head(dir)
	caps_set_all()
	effects_trace_disable()
	walker_only := {
		'key-joined':  '[?for [in \$o \$os] [join \$cs on [= \$c.id \$o.cid] as=c] [order-by \$c.name \$o.id] [take 3] [yield (\$o.id, \$c.name)]]'
		'key-expr':    '[?for [in \$o \$os] [join \$cs on [= \$c.id \$o.cid] as=c] [order-by [* \$o.total 2] \$o.id] [take 3] [yield \$o.id]]'
		'where-arith': '[?for [in \$o \$os] [join \$cs on [= \$c.id \$o.cid] as=c] [where [> [/ 100 \$o.qty] 30]] [order-by \$o.total desc \$o.id] [take 3] [yield \$o.id]]'
		'join-left':   '[?for [in \$o \$os] [join \$half on [= \$c.id \$o.cid] as=c left=true] [order-by \$o.total desc \$o.id] [take 3] [yield \$o.id]]'
		'no-take':     '[?for [in \$o \$os] [join \$half on [= \$c.id \$o.cid] as=c] [where [< \$o.id 40]] [order-by \$o.total desc \$o.id] [yield \$o.id]]'
		'key-kinds':   '[?for [in \$o \$os] [join \$cs on [= \$c.name \$o.cid] as=c] [order-by \$o.total desc \$o.id] [take 3] [yield \$o.id]]'
	}
	for name, q in walker_only {
		prog := tn_lists + '[?to-array ' + q + ']]'
		walk := tn_eval(prog, true)
		r0 := g_fused_topn_runs
		fused := tn_eval(prog, false)
		assert fused == walk, '${name}: ${fused.limit(200)} differs from the walker\'s ${walk.limit(200)}'
		assert g_fused_topn_runs == r0, '${name}: the narrowing pass took a shape it cannot prove'
	}
}

// cx-platform-store#107 (P1 topn-nojoin): a single-table ORDER BY … LIMIT — the store writes
// [in $o $list] ([where …])* [order-by KEYS] ([drop D])? [take N] — answers from the best D + N
// rows on the bounded heap, with no join. Before P1 the pass declined it (no join, three
// clauses) and the walker framed and sorted every one of the rows to keep the N.
fn tn_big_head(dir string, n int) string {
	mut o := ['id,total,qty,f,paid,code,name']
	for i in 1 .. n + 1 {
		o << '${i},${(i * 7919) % 100003},${1 + i % 5},${f64((i * 7919) % 1000) / 8.0},${i % 4 != 0},${i % 1000},n${i % 9973}'
	}
	path := os.join_path(dir, 'big.csv')
	os.write_file(path, o.join('\n') + '\n') or { panic(err) }
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$xb [\$csv:rows [\$io:open '${path}' \"r\"]]]" +
		' [= \$os [?for [in \$r \$xb] [yield {id: [cast \$r.id :int], total: [cast \$r.total :int], qty: [cast \$r.qty :int], f: [cast \$r.f :float], paid: [= \$r.paid "true"], code: [cast \$r.code :int], name: \$r.name}]]] '
}

fn test_a_single_table_order_by_and_take_answers_from_the_heap_as_the_walker_does() {
	dir := tn_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	n := 200000
	head := tn_big_head(dir, n)
	caps_set_all()
	effects_trace_disable()
	shapes := {
		// SELECT * FROM t ORDER BY id LIMIT 200: the record itself yielded
		'id-take':        '[?for [in \$o \$os] [order-by \$o.id] [take 200] [yield \$o]]'
		// ORDER BY total DESC, id LIMIT 200 OFFSET 50: two keys, desc, a drop
		'desc-two-drop':  '[?for [in \$o \$os] [order-by \$o.total desc \$o.id] [drop 50] [take 200] [yield [row id=\$o.id total=\$o.total]]]'
		// ties: 5 values of qty over 200,000 rows — the first rows in the list's order
		'ties':           '[?for [in \$o \$os] [order-by \$o.qty desc] [take 300] [yield (\$o.id, \$o.qty)]]'
		// a float key, then an int key descending
		'float-key':      '[?for [in \$o \$os] [order-by \$o.f \$o.id desc] [take 100] [yield (\$o.id, \$o.f)]]'
		// a [where] the columns answer, before the order and a drop
		'where-cols':     '[?for [in \$o \$os] [where [> \$o.qty 3]] [order-by \$o.total desc \$o.id] [drop 50] [take 200] [yield (\$o.id, \$o.total, \$o.qty)]]'
		// a [where] keeping 1 row in 1,000
		'where-rare':     '[?for [in \$o \$os] [where [= \$o.code 7]] [order-by \$o.id desc] [take 150] [yield (\$o.id, \$o.code)]]'
		// a [where] on a text field
		'where-text':     '[?for [in \$o \$os] [where [= \$o.name "n17"]] [order-by \$o.total \$o.id] [take 10] [yield (\$o.id, \$o.name)]]'
		// a [where] on a bool field and a conjunction
		'where-bool':     '[?for [in \$o \$os] [where [and [= \$o.paid true] [> \$o.qty 1]]] [order-by \$o.id] [take 200] [yield \$o.id]]'
		// D + N past half the list
		'past-half':      '[?for [in \$o \$os] [order-by \$o.total \$o.id] [drop 90000] [take 20000] [yield \$o.id]]'
		// D + N past the list's end (DBeaver's deep OFFSET)
		'past-end':       '[?for [in \$o \$os] [order-by \$o.id desc] [drop 199900] [take 500] [yield \$o.id]]'
		// a rare [where] with a take past the rows it keeps
		'where-past-end': '[?for [in \$o \$os] [where [= \$o.code 7]] [order-by \$o.total desc] [take 500] [yield \$o.id]]'
	}
	for name, q in shapes {
		prog := head + '[?to-array ' + q + ']]'
		c0 := g_for_topn_cut
		walk := tn_eval(prog, true)
		walk_cut := g_for_topn_cut - c0
		assert !walk.starts_with('ERR '), '${name}: ${walk.limit(300)}'
		assert walk.len > 4, '${name}: no rows'
		r0 := g_fused_topn_runs
		c1 := g_for_topn_cut
		fused := tn_eval(prog, false)
		cut := g_for_topn_cut - c1
		assert fused == walk, '${name}: ${fused.limit(200)} differs from the walker\'s ${walk.limit(200)}'
		assert g_fused_topn_runs == r0 + 1, '${name}: the pass did not take it — ${cut} frames built past the take (the walker alone: ${walk_cut})'
	}
}

// what a single-table statement still leaves the walker, whole: a key that is an expression, a
// [where] that could refuse on a row the heap never reads, no [take]
fn test_a_single_table_shape_the_heap_cannot_prove_stays_the_walkers() {
	dir := tn_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	head := tn_big_head(dir, 20000)
	caps_set_all()
	effects_trace_disable()
	walker_only := {
		'key-expr':    '[?for [in \$o \$os] [order-by [* \$o.total 2] \$o.id] [take 3] [yield \$o.id]]'
		'where-arith': '[?for [in \$o \$os] [where [> [/ 100 \$o.qty] 30]] [order-by \$o.total desc \$o.id] [take 3] [yield \$o.id]]'
		'no-take':     '[?for [in \$o \$os] [where [< \$o.id 40]] [order-by \$o.total desc \$o.id] [yield \$o.id]]'
	}
	for name, q in walker_only {
		prog := head + '[?to-array ' + q + ']]'
		walk := tn_eval(prog, true)
		r0 := g_fused_topn_runs
		fused := tn_eval(prog, false)
		assert fused == walk, '${name}: ${fused.limit(200)} differs from the walker\'s ${walk.limit(200)}'
		assert g_fused_topn_runs == r0, '${name}: the pass took a shape it cannot prove'
	}
}

// cx-platform-store#107 P2 (topn-text-null): the store's ORDER BY name — a text key — and a key
// column with null cells answer from the bounded heap too. The i64 heap keeps the keys that are
// all-valid ints and floats; a text key or a key with a null cell takes a second heap of row
// places that compares two rows through the columns, as the walker's sort does: a null key LAST
// in both directions, two nulls tied on that key; text by V's string `<` (bytewise), never as the
// number, duration or time of day it looks like; `desc` inverting the value only; a full tie by
// the row's place. Before P2 the pass declined each.
//
// tn_text_head: n rows — id; total, qty, code ints; name utf8 text (9,973 values, ~20 rows each);
// g a dict text of five values; s strings that look like other kinds ('10' '9' '5s' '12:30' '')
// beside non-ASCII ones; sn = s with a null on one row in 13; qn an int with a null on one row in
// 7; fv a float with a null on one row in 11; z null on every row. With `extra`: mx an int or a
// text by row (a mixed column), paid a bool, ka an int ABSENT on one row in 3, km null on one row
// in 5 and absent where ka is.
fn tn_text_head(dir string, n int, extra bool) string {
	strs := ['10', '9', '5s', '12:30', '', 'é', 'Zebra', 'zebra', 'Ω1', '日本', 'a b', 'e', '-3', '0.5']
	gs := ['pear', 'apple', 'fig', 'Apple', 'kiwi']
	mut o := ['id,total,qty,code,name,g,s,sn,qn,fv,ka,km,mx,paid']
	for i in 1 .. n + 1 {
		s := strs[(i * 7) % strs.len]
		sn := if i % 13 == 0 { '~' } else { s }
		qn := if i % 7 == 0 { '' } else { '${(i * 7919) % 100003}' }
		fv := if i % 11 == 0 { '' } else { '${f64((i * 104729) % 1000) / 8.0}' }
		ka := if i % 3 == 0 { 'A' } else { '${(i * 31) % 1009}' }
		km := if i % 5 == 0 { '' } else { '${(i * 17) % 997}' }
		o << '${i},${(i * 7919) % 100003},${1 + i % 5},${i % 1000},n${(i * 13) % 9973},${gs[(i * 3) % gs.len]},${s},${sn},${qn},${fv},${ka},${km},${i % 50},${i % 4 != 0}'
	}
	path := os.join_path(dir, 'text.csv')
	os.write_file(path, o.join('\n') + '\n') or { panic(err) }
	mut common := 'id: [cast \$r.id :int], total: [cast \$r.total :int], qty: [cast \$r.qty :int], code: [cast \$r.code :int], name: \$r.name, g: \$r.g, s: \$r.s, sn: [?if [= \$r.sn "~"] [then null] [else \$r.sn]], qn: [?if [= \$r.qn ""] [then null] [else [cast \$r.qn :int]]], fv: [?if [= \$r.fv ""] [then null] [else [cast \$r.fv :float]]], z: null'
	open := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$xt [\$csv:rows [\$io:open '${path}' \"r\"]]]"
	if !extra {
		return open + ' [= \$os [?for [in \$r \$xt] [yield {${common}}]]] '
	}
	common += ', mx: [?if [= [cast \$r.mx :int] 7] [then "seven"] [else [cast \$r.mx :int]]], paid: [= \$r.paid "true"]'
	km := 'km: [?if [= \$r.km ""] [then null] [else [cast \$r.km :int]]]'
	return open +
		' [= \$os [?for [in \$r \$xt] [yield [?if [= \$r.ka "A"] [then {${common}}] [else {${common}, ka: [cast \$r.ka :int], ${km}}]]]]] '
}

fn test_a_text_key_or_a_key_with_null_cells_answers_from_the_place_heap_as_the_walker_does() {
	dir := tn_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	n := 200000
	head := tn_text_head(dir, n, false)
	caps_set_all()
	effects_trace_disable()
	keys := {
		'utf8-asc':      '\$o.name'
		'utf8-desc':     '\$o.name desc'
		'dict-ties':     '\$o.g'
		'dict-desc':     '\$o.g desc'
		'text-then-int': '\$o.g \$o.total desc'
		'int-then-text': '\$o.qty desc \$o.name'
		'int-null-asc':  '\$o.qn'
		'int-null-desc': '\$o.qn desc'
		'float-null':    '\$o.fv'
		'float-null-d':  '\$o.fv desc \$o.id desc'
		'all-null':      '\$o.z'
		'all-null-then': '\$o.z \$o.total'
		'look-alikes':   '\$o.s'
		'look-alikes-d': '\$o.s desc'
		'text-null':     '\$o.sn \$o.id desc'
		'text-null-d':   '\$o.sn desc'
	}
	// each ORDER BY four ways in one program (the list is built once a key): a take, a drop before
	// it, a column [where] (code 7: 200 rows, so the take reaches the rows whose key is null), and
	// a deep drop past every non-null key
	forms := ['[take 200]', '[drop 50] [take 200]', '[take 190]', '[drop 185000] [take 400]']
	for kname, k in keys {
		mut qs := []string{}
		for fi, tail in forms {
			wh := if fi == 2 { '[where [= \$o.code 7]] ' } else { '' }
			qs << '[?to-array [?for [in \$o \$os] ${wh}[order-by ${k}] ${tail} [yield (\$o.id, \$o.name, \$o.g, \$o.s, \$o.sn, \$o.qn, \$o.fv)]]]'
		}
		prog := head + '[' + qs.join(', ') + ']]'
		walk := tn_eval(prog, true)
		assert !walk.starts_with('ERR '), '${kname}: ${walk.limit(300)}'
		assert walk.len > 4, '${kname}: no rows'
		r0 := g_fused_topn_runs
		fused := tn_eval(prog, false)
		if fused != walk {
			mut at := 0
			for at < fused.len && at < walk.len && fused[at] == walk[at] {
				at++
			}
			lo := if at > 120 { at - 120 } else { 0 }
			assert false, '${kname}: from byte ${at} ${fused[lo..].limit(300)} differs from the walker\'s ${walk[lo..].limit(300)}'
		}
		assert g_fused_topn_runs == r0 + forms.len, '${kname}: the pass took ${g_fused_topn_runs - r0} of ${forms.len}'
	}
}

// what P2 still leaves the walker: a key column whose cells are of two kinds (an int on some rows,
// a text on others), a bool key, and a key column with an ABSENT cell — the walker's `$o.ka`
// refuses a record without the key ('no member'), so the pass declines and the walker answers
// its error, alone or beside a null
fn test_a_key_of_mixed_kinds_a_bool_key_or_an_absent_key_stays_the_walkers() {
	dir := tn_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	head := tn_text_head(dir, 20000, true)
	caps_set_all()
	effects_trace_disable()
	walker_only := {
		'key-mixed':       '[?for [in \$o \$os] [order-by \$o.mx \$o.id] [take 30] [yield (\$o.id, \$o.mx)]]'
		'key-bool':        '[?for [in \$o \$os] [order-by \$o.paid \$o.id] [take 30] [yield \$o.id]]'
		'key-absent':      '[?for [in \$o \$os] [order-by \$o.ka] [take 30] [yield \$o.id]]'
		'key-null-absent': '[?for [in \$o \$os] [order-by \$o.km desc \$o.id] [drop 5] [take 30] [yield \$o.id]]'
	}
	for name, q in walker_only {
		prog := head + '[?to-array ' + q + ']]'
		walk := tn_eval(prog, true)
		assert walk.starts_with('ERR ') == name.contains('absent'), '${name}: ${walk.limit(300)}'
		r0 := g_fused_topn_runs
		fused := tn_eval(prog, false)
		assert fused == walk, '${name}: ${fused.limit(200)} differs from the walker\'s ${walk.limit(200)}'
		assert g_fused_topn_runs == r0, '${name}: the pass took a key it cannot rank'
	}
}
