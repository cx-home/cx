module store

import code { caps_set_all, is_err_value, render_canonical }
import cx

// store_spatial_index_test.v — store.md §6.8 (cx-platform-store#40): the
// spatial index. Indexed ≡ naive: every query over a store with a declared
// spatial index answers the relation the SAME documents answer on a store
// without one, a seek visits only the documents holding a point in the
// searched region (for a box: exactly the matching ones), and every shape
// §6.8 leaves to the scan is the scan.

fn six_open(url string, decl string) cx.Node {
	caps_set_all()
	mut auth := map[string]string{}
	h := store_open_impl(url, '', '', false, true, auth)
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if decl != '' {
		if e := store_spatial_apply(h, decl) {
			panic('declare: ${render_canonical(e)}')
		}
	}
	return h
}

fn six_put(h cx.Node, text string) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
	return sw_scalar(r)
}

fn six_query(h cx.Node, path string) string {
	r := store_stdlib_builtin_inner('store-query', [h, store_str(path)]) or { panic('query: ${err}') }
	mut rows := []string{}
	if r.is_element() && !is_err_value(r) {
		for it in r.element().items {
			if it.is_element() && it.element().name == 'result' {
				rows << '${sw_attr(it.element(), 'doc')} ${render_canonical(it.element().items[0])}'
			}
		}
	} else {
		rows << render_canonical(r)
	}
	return rows.join(' | ')
}

fn six_count(h cx.Node, path string) int {
	s := six_query(h, path)
	if s == '' {
		return 0
	}
	return s.split(' | ').len
}

fn six_witness(h cx.Node) (bool, int) {
	ms := store_for_guard(h) or { panic('no store') }
	if ms.spatial_ix == unsafe { nil } {
		return false, -1
	}
	return ms.spatial_ix.last_seek, ms.spatial_ix.last_candidates
}

// a deterministic spread of points over the globe: dense near the
// antimeridian and the north pole as well as everywhere else
fn six_points(n int) [][2]f64 {
	mut out := [][2]f64{cap: n}
	mut s := u64(0x9e3779b97f4a7c15)
	for _ in 0 .. n {
		s = s * 6364136223846793005 + 1442695040888963407
		a := f64(s >> 11) / f64(u64(1) << 53)
		s = s * 6364136223846793005 + 1442695040888963407
		b := f64(s >> 11) / f64(u64(1) << 53)
		out << [a * 180.0 - 90.0, b * 360.0 - 180.0]!
	}
	// the edges: both sides of the antimeridian, the poles, the box corners
	out << [10.0, 179.9]!
	out << [10.0, -179.9]!
	out << [89.99, 0.0]!
	out << [-89.99, 45.0]!
	out << [30.0, -125.0]!
	out << [39.0, -110.0]!
	return out
}

fn six_doc(i int, lat f64, lon f64) string {
	return '[place id=${i} [point [lat ${lat}] [lon ${lon}]]]'
}

const six_box_us = '[bbox [min-lat 30.0] [max-lat 39.0] [min-lon -125.0] [max-lon -110.0]]'

const six_box_am = '[bbox [min-lat -20.0] [max-lat 20.0] [min-lon 170.0] [max-lon -170.0]]'

const six_poly = '[polygon [ring [point [lat 0.0] [lon 0.0]] [point [lat 0.0] [lon 40.0]] [point [lat 30.0] [lon 20.0]] [point [lat 0.0] [lon 0.0]]]]'

const six_poly_hole = '[polygon [ring [point [lat -40.0] [lon -40.0]] [point [lat -40.0] [lon 40.0]] [point [lat 40.0] [lon 40.0]] [point [lat 40.0] [lon -40.0]] [point [lat -40.0] [lon -40.0]]] [hole [point [lat -10.0] [lon -10.0]] [point [lat 10.0] [lon -10.0]] [point [lat 10.0] [lon 10.0]] [point [lat -10.0] [lon 10.0]] [point [lat -10.0] [lon -10.0]]]]'

const six_queries = [
	'//place/point[\$geo:within-bbox \$_ ${six_box_us}]',
	'//place/point[\$geo:within-bbox \$_ ${six_box_am}]',
	'//place/point[\$geo:point-in-polygon \$_ ${six_poly}]',
	'//place/point[\$geo:point-in-polygon \$_ ${six_poly_hole}]',
	'//place/point[<= [\$geo:distance \$_ [point [lat 40.7] [lon -74.0]] "km"] 1500]',
	'//place/point[< [\$geo:distance \$_ [point [lat 0.0] [lon 179.0]] "mi"] 900]',
	'//place/point[<= [\$geo:distance \$_ [point [lat 85.0] [lon 10.0]] "km"] 1200]',
	'//place/point[and [\$geo:within-bbox \$_ ${six_box_us}] [<= [\$geo:distance \$_ [point [lat 35.0] [lon -118.0]] "km"] 400]]',
	'//place/point[\$geo:within-bbox \$_ ${six_box_us}][<= [\$geo:distance \$_ [point [lat 35.0] [lon -118.0]] "km"] 400]',
]

// the shapes §6.8 leaves to the scan
const six_scans = [
	'//place/point[\$geo:within-bbox \$_ ${six_box_us}]/lat',
	'//place/point[or [\$geo:within-bbox \$_ ${six_box_us}] [\$geo:within-bbox \$_ ${six_box_am}]]',
	'//place/point[> [\$geo:distance \$_ [point [lat 40.7] [lon -74.0]] "km"] 15000]',
	'//place/point',
	'//point[\$geo:within-bbox \$_ ${six_box_us}]',
]

fn test_spatial_index_equals_scan() {
	plain := six_open('mem://six-plain', '')
	ix := six_open('mem://six-ix', '//place/point')
	pts := six_points(3000)
	for i, p in pts {
		d := six_doc(i, p[0], p[1])
		assert six_put(plain, d) == six_put(ix, d)
	}
	for q in six_queries {
		want := six_query(plain, q)
		got := six_query(ix, q)
		assert got == want, 'indexed ≠ scan for ${q}'
		assert !want.contains('err code='), 'the query must answer rows: ${q} -> ${want.limit(300)}'
		seek, cand := six_witness(ix)
		assert seek, 'a §6.8 shape seeks: ${q}'
		assert cand <= pts.len / 4, 'a seek visits a fraction: ${q} visited ${cand}'
		assert cand >= six_count(plain, q), 'candidates are a superset: ${q}'
	}
	// a box answers exactly its hits: the region IS the predicate
	{
		q := six_queries[0]
		_ := six_query(ix, q)
		_, cand := six_witness(ix)
		assert cand == six_count(plain, q), 'box candidates = hits'
	}
	for q in six_scans {
		assert six_query(ix, q) == six_query(plain, q), 'scan shape ≠ scan for ${q}'
		seek, _ := six_witness(ix)
		assert !seek, 'not a §6.8 shape — the scan answers: ${q}'
	}
}

// an element PATH reaches that is not a readable point makes the geo call
// raise in the scan; pruning could hide that, so the scan answers (raising)
fn test_spatial_non_point_scans() {
	plain := six_open('mem://six-np-plain', '')
	ix := six_open('mem://six-np-ix', '//place/point')
	for i, p in six_points(200) {
		d := six_doc(i, p[0], p[1])
		six_put(plain, d)
		six_put(ix, d)
	}
	bad := '[place id=bad [point [lat 1.0]]]'
	six_put(plain, bad)
	six_put(ix, bad)
	q := six_queries[0]
	assert six_query(ix, q) == six_query(plain, q)
	seek, _ := six_witness(ix)
	assert !seek, 'a non-point element under the path: the scan answers'
}

// a conjunct whose geo call raises on its own literal (a self-crossing
// polygon, an unknown unit) is left to the scan, which raises
fn test_spatial_raising_literal_scans() {
	plain := six_open('mem://six-rl-plain', '')
	ix := six_open('mem://six-rl-ix', '//place/point')
	for i, p in six_points(200) {
		d := six_doc(i, p[0], p[1])
		six_put(plain, d)
		six_put(ix, d)
	}
	for q in ['//place/point[<= [\$geo:distance \$_ [point [lat 1.0] [lon 1.0]] "leagues"] 100]',
		'//place/point[\$geo:within-bbox \$_ [box [min-lat 1.0]]]'] {
		want := six_query(plain, q)
		assert six_query(ix, q) == want, 'raising literal ≠ scan: ${q}'
		seek, _ := six_witness(ix)
		assert !seek, 'a literal the geo call refuses: the scan answers: ${q}'
	}
}

// appends fold in; a delete rebuilds — never a wrong row
fn test_spatial_folds_appends_and_rebuilds_on_delete() {
	plain := six_open('mem://six-f-plain', '')
	ix := six_open('mem://six-f-ix', '//place/point')
	pts := six_points(500)
	mut hs := []string{}
	for i, p in pts[..300] {
		d := six_doc(i, p[0], p[1])
		six_put(plain, d)
		hs << six_put(ix, d)
	}
	q := six_queries[4]
	assert six_query(ix, q) == six_query(plain, q)
	for i, p in pts[300..] {
		d := six_doc(300 + i, p[0], p[1])
		six_put(plain, d)
		six_put(ix, d)
	}
	assert six_query(ix, q) == six_query(plain, q), 'after appends'
	for h in hs[..20] {
		r1 := store_stdlib_builtin_inner('store-delete-doc', [plain, store_str(h)]) or { panic(err) }
		r2 := store_stdlib_builtin_inner('store-delete-doc', [ix, store_str(h)]) or { panic(err) }
		assert !is_err_value(r1) && !is_err_value(r2)
	}
	assert six_query(ix, q) == six_query(plain, q), 'after deletes'
	seek, _ := six_witness(ix)
	assert seek
}

// explain-query names the index answering a CXPath, without decoding
fn test_spatial_explain_query_reports_the_index() {
	ix := six_open('mem://six-x-ix', '//place/point')
	for i, p in six_points(300) {
		six_put(ix, six_doc(i, p[0], p[1]))
	}
	q := six_queries[0]
	r := store_explain_query([ix, store_str(q)])
	s := render_canonical(r)
	assert s.contains("[seek index=spatial spec='//place/point' candidates=${six_count(ix, q)}]"), s
	r2 := store_explain_query([ix, store_str('//place/point')])
	assert render_canonical(r2).contains('[scan]'), render_canonical(r2)
}

// the geo environment a seek evaluates in is pooled across queries
// (store_geo_env_take / _give): a query reads no name an earlier query's
// plan or scan bound — the seek's probe names and the last document stay
// unbound — and a query whose evaluation raised leaves the next ones exact
fn test_spatial_pooled_environment_reads_nothing_an_earlier_query_left() {
	plain := six_open('mem://six-pool-plain', '')
	ix := six_open('mem://six-pool-ix', '//place/point')
	for i, p in six_points(400) {
		d := six_doc(i, p[0], p[1])
		six_put(plain, d)
		six_put(ix, d)
	}
	// a polygon seek binds its probe's names while it plans
	for q in six_queries {
		assert six_query(ix, q) == six_query(plain, q)
	}
	box := '[\$geo:within-bbox \$_ [bbox [min-lat -90.0] [max-lat 90.0] [min-lon -180.0] [max-lon 180.0]]]'
	for name in ['__sp_p', '__sp_a0', 'doc', 'input'] {
		// `$doc` is the scan's own binding while it evaluates; read in the
		// seek's literal it is unbound, as in a new environment
		q := if name in ['doc', 'input'] {
			'//place/point[\$geo:within-bbox \$_ [bbox [min-lat [\$count \$${name}]] [max-lat 90.0] [min-lon -180.0] [max-lon 180.0]]]'
		} else {
			'//place/point[and ${box} [= \$${name} \$${name}]]'
		}
		got := six_query(ix, q)
		assert got == six_query(plain, q), 'pooled ≠ scan for ${q}'
		if name.starts_with('__sp_') {
			assert got.contains('err code='), 'an earlier seek left \$${name} bound: ${got.limit(200)}'
		}
	}
	// a raising evaluation, then the queries again: every answer still the scan's
	bad := '//place/point[<= [\$geo:distance \$_ [point [lat 1.0] [lon 1.0]] "leagues"] 100]'
	assert six_query(ix, bad) == six_query(plain, bad)
	for q in six_queries {
		assert six_query(ix, q) == six_query(plain, q), 'after a raising query: ${q}'
		seek, _ := six_witness(ix)
		assert seek
	}
}

// §6.8: the folded tail is rebuilt into the tree once it outgrows the square
// root of the tree, so a seek examines O(log n + hits) index entries. A first
// seek that folds 50,000 points at once (any tail past 46,340 points: its
// square is past 2^31) must leave them in the tree, not in the tail searched
// point by point.
fn test_spatial_a_large_first_fold_goes_into_the_tree() {
	ix := six_open('mem://six-big-ix', '//place/point')
	pts := six_points(50000)
	for i, p in pts {
		six_put(ix, six_doc(i, p[0], p[1]))
	}
	q := six_queries[0] // the box 30..39 N, 125..110 W
	got := six_count(ix, q)
	mut want := 0
	for p in pts {
		if p[0] >= 30.0 && p[0] <= 39.0 && p[1] >= -125.0 && p[1] <= -110.0 {
			want++
		}
	}
	assert got == want, 'rows: ${got} vs the points in the box ${want}'
	ms := store_for_guard(ix) or { panic('no store') }
	assert ms.spatial_ix.last_seek
	assert ms.spatial_ix.ixs[0].tail.len == 0, 'tail ${ms.spatial_ix.ixs[0].tail.len} points after the first fold'
	entries := ms.spatial_ix.last_entries
	assert entries <= 4 * want + 400, 'a seek examined ${entries} index entries for ${want} hits in ${pts.len} points'
}

// §12: the scan reads each document's tree straight from the object graph
// (store_doc_node), not by rendering its canonical text and parsing it again —
// the tree it reads must be the one the text parses to, for every kind of
// content a document carries.
fn test_spatial_scan_reads_the_tree_the_text_parses_to() {
	h := six_open('mem://six-node', '//place/point')
	docs := [
		six_doc(1, 12.5, -7.25),
		'[place id=2 name="Café ✓" [point lat=1.0e1 lon=-2.0e1] [tags "a" "b c"]]',
		'[a x="s p" y=3 z=true [b "text"] [c 1.5e3] [d 12345678901234567890] [e -0.0] [f "q \\" esc"]]',
		'[p "Hello " [b "world"] "!" [i] [n 1.10] [m -42]]',
		'[root [x [y [z [w "deep"]]]] [x 2] [x 3.25]]',
		'[place id=3 [point [lat -89.99] [lon 179.99]] [point [lat 0.0] [lon 0.0]]]',
	]
	ms := store_for_guard(h) or { panic('no store') }
	for d in docs {
		hash := six_put(h, d)
		text := store_doc_text(ms, hash) or { panic(err) }
		n := store_doc_node(ms, hash) or { panic(err) }
		assert render_canonical(n) == text, 'tree renders its text: ${d}'
		assert code.nodes_equal(n, store_decode_doc(text)), 'tree = parse(text): ${d}'
	}
	assert six_query(h, '//place/point[\$geo:within-bbox \$_ [bbox [min-lat 0.0] [max-lat 20.0] [min-lon -30.0] [max-lon 0.0]]]') != ''
}

// store_whole_doc_root (read on every document a scan visits) answers what
// its definition says: the root key's tagged form equals the doc hash.
fn test_spatial_whole_doc_root_compares_the_tagged_key_in_place() {
	mut s := u64(0x2545f4914f6cdd1d)
	for n in [0, 1, 16, 32, 48] {
		mut root := []u8{len: n}
		for i in 0 .. n {
			s = s * 6364136223846793005 + 1442695040888963407
			root[i] = u8(s >> 56)
		}
		want := cx.cx_tag_address(cx.cx_default_hash_algo, root.hex())
		assert store_whole_doc_root(want, root)
		mut cases := [
			want.to_upper(),
			'sha2-384:${root.hex()}',
			'sha2-256${root.hex()}',
			'${want}0',
			want[..want.len - 1],
			'',
		]
		for i in 0 .. root.len * 2 {
			b := want.bytes()
			mut c := b.clone()
			at := 'sha2-256:'.len + i
			c[at] = if b[at] == `0` { `1` } else { `0` }
			cases << c.bytestr()
		}
		for c in cases {
			assert store_whole_doc_root(c, root) == (c == want), '${c} vs ${want}'
		}
	}
}

// §6.8: a point the region search finds is tested with the conjunct's own geo
// call on the indexed coordinates before its document is decoded — so a
// polygon or radius seek visits only the documents holding a point the
// conjunct holds for (each document here holds one point: candidates = hits),
// and the relation is still the scan's.
fn test_spatial_polygon_and_radius_seeks_visit_only_the_documents_the_conjunct_holds_for() {
	plain := six_open('mem://six-exact-plain', '')
	ix := six_open('mem://six-exact-ix', '//place/point')
	pts := six_points(3000)
	for i, p in pts {
		d := six_doc(i, p[0], p[1])
		assert six_put(plain, d) == six_put(ix, d)
	}
	for q in six_queries {
		want := six_query(plain, q)
		assert six_query(ix, q) == want, 'indexed ≠ scan for ${q}'
		seek, cand := six_witness(ix)
		assert seek, 'a §6.8 shape seeks: ${q}'
		assert cand == six_count(plain, q), 'candidates = hits: ${q} visited ${cand} for ${six_count(plain,
			q)} hits'
	}
	// a document is visited when ANY of its points holds: one inside the
	// triangle, one in its bounding box only; a document with points in the
	// bounding box only is not visited
	m := six_open('mem://six-exact-multi', '//place/point')
	six_put(m, '[place id=1 [point [lat 1.0] [lon 20.0]] [point [lat 25.0] [lon 2.0]]]')
	six_put(m, '[place id=2 [point [lat 25.0] [lon 38.0]] [point [lat 29.0] [lon 1.0]]]')
	six_put(m, '[place id=3 [point [lat 25.0] [lon 3.0]]]')
	q := six_queries[2] // the triangle (0,0) (0,40) (30,20)
	got := six_query(m, q)
	assert got.contains('[point [lat 1.0] [lon 20.0]]') && six_count(m, q) == 1, 'only the point in the triangle: ${got}'
	_, cand := six_witness(m)
	assert cand == 1, 'only the document holding a point in the triangle is decoded: ${cand}'
	// the probe's names leave the environment as they came
	assert six_query(m, '//place/point[\$geo:within-bbox \$_ [bbox [min-lat 0.0] [max-lat 2.0] [min-lon 19.0] [max-lon 21.0]]]') != ''
}

// a coordinate as a float lexeme (an exponent): `35.0` alone reads as a decimal
fn six_f(x f64) string {
	s := '${x}'
	return if s.contains('e') { s } else { s + 'e0' }
}

fn six_served(h cx.Node) int {
	ms := store_for_guard(h) or { panic('no store') }
	return ms.spatial_ix.last_served
}

// store.md §6.8, "a row read from the index": a query that is PATH with one
// conjunct as its only predicate answers a document whose only element PATH
// reaches is a plain [point [lat F] [lon F]] with the tested point itself,
// undecoded — the rows are the scan's, row for row, as nodes and as text; a
// document with two points, a point with an attribute or another child, or a
// coordinate that is not one float is decoded and evaluated as before.
fn test_spatial_a_plain_point_is_its_documents_row_read_from_the_index() {
	plain := six_open('mem://six-row-plain', '')
	ix := six_open('mem://six-row-ix', '//place/point')
	pts := six_points(2000)
	for i, p in pts {
		d := '[place id=${i} [point [lat ${six_f(p[0])}] [lon ${six_f(p[1])}]]]'
		assert six_put(plain, d) == six_put(ix, d)
	}
	// the documents the index does not answer a row for, all inside the US box
	odd := [
		'[place id=a [point [lat 35.0e0] [lon -118.0e0]] [point [lat 36.0e0] [lon -117.0e0]]]', // two points
		'[place id=b [point name=x [lat 35.5e0] [lon -118.5e0]]]', // an attribute
		'[place id=c [point [lat 35.25e0] [lon -118.25e0] [alt 3.0e0]]]', // another child
		'[place id=d [point [lat 34] [lon -117]]]', // int coordinates
		'[place id=e [point [lat 34.5] [lon -117.5]]]', // decimal coordinates
		'[place id=f [point [lon -117.75e0] [lat 34.75e0]]]', // lon before lat
		// served: the one point PATH reaches is plain
		'[place id=h [point [lat 33.5e0] [lon -116.25e0]] [note [point [lat 0.0e0] [lon 0.0e0]]]]',
	]
	for d in odd {
		assert six_put(plain, d) == six_put(ix, d)
	}
	for q in six_queries {
		want := six_query(plain, q)
		assert six_query(ix, q) == want, 'indexed ≠ scan for ${q}'
	}
	us := six_queries[0]
	want := six_query(plain, us)
	assert six_query(ix, us) == want
	seek, cand := six_witness(ix)
	assert seek && cand == six_count(plain, us) - 1, "candidates ${cand}: one per document holding a row (a holds two)"
	// every candidate but the odd ones reached the row through the index;
	// the odd ones (h: its one reached point is plain, so it is served) decoded
	served := six_served(ix)
	assert served == cand - 6, 'served ${served} of ${cand}'
	// the rows are the scan's nodes: the same relation through store-query
	// compared as values, and the same doc= provenance
	rp := store_stdlib_builtin_inner('store-query', [plain, store_str(us)]) or { panic(err) }
	ri := store_stdlib_builtin_inner('store-query', [ix, store_str(us)]) or { panic(err) }
	assert rp.element().items.len == ri.element().items.len
	for k, it in ri.element().items {
		a := rp.element().items[k].element().items[0]
		b := it.element().items[0]
		assert code.nodes_equal(a, b) && cx.node_structural_eq(a, b), 'row ${k}: ${render_canonical(a)} vs ${render_canonical(b)}'
	}
	// a query with a second predicate, an earlier-step predicate or a
	// trailing step reads no row from the index (and answers the scan)
	for q2 in [
		'//place/point[\$geo:within-bbox \$_ ${six_box_us}][<= [\$geo:distance \$_ [point [lat 35.0] [lon -118.0]] "km"] 400]',
		'//place[@id]/point[\$geo:within-bbox \$_ ${six_box_us}]',
		'//place/point[and [\$geo:within-bbox \$_ ${six_box_us}] [\$geo:within-bbox \$_ ${six_box_us}]]',
	] {
		assert six_query(ix, q2) == six_query(plain, q2), 'indexed ≠ scan for ${q2}'
		assert six_served(ix) == 0, 'no row from the index for ${q2}'
	}
	// a point the box holds is a row; one it does not hold is no candidate
	m := six_open('mem://six-row-edge', '//place/point')
	six_put(m, '[place id=1 [point [lat 3.0e1] [lon -1.25e2]]]') // a corner: inclusive
	six_put(m, '[place id=2 [point [lat 2.9999999e1] [lon -1.25e2]]]')
	got := six_query(m, us)
	assert got.contains('[point [lat 3.0e1] [lon -1.25e2]]') && six_count(m, us) == 1, got
	_, c2 := six_witness(m)
	assert c2 == 1 && six_served(m) == 1
}

fn six_tested(h cx.Node) int {
	ms := store_for_guard(h) or { panic('no store') }
	return ms.spatial_ix.last_tested
}

// store.md §6.8, "a plain polygon": a polygon literal with one ring (and any
// holes), each ring point [point [lat N] [lon N]] with an integer or float
// coordinate, is read once per query, and a point the region search finds is
// decided on its indexed coordinates by geo's own ray-casting test — the
// evaluator runs only for a point lying within rounding of a ring edge's
// crossing. The rows are the scan's, row for row, as nodes and as text; a
// polygon of any other form tests every point through the evaluator as before.
fn test_spatial_a_plain_polygon_decides_its_points_without_the_evaluator() {
	plain := six_open('mem://six-pp-plain', '')
	ix := six_open('mem://six-pp-ix', '//place/point')
	mut pts := six_points(3000)
	// points on the rings: every vertex, edge midpoints, the hole's corners
	for p in [[0.0, 0.0]!, [0.0, 40.0]!, [30.0, 20.0]!, [0.0, 20.0]!, [15.0, 10.0]!, [15.0, 30.0]!,
		[10.0, 10.0]!, [-10.0, -10.0]!, [10.0, 0.0]!, [-40.0, 0.0]!, [40.0, -40.0]!] {
		pts << p
	}
	for i, p in pts {
		d := '[place id=${i} [point [lat ${six_f(p[0])}] [lon ${six_f(p[1])}]]]'
		assert six_put(plain, d) == six_put(ix, d)
	}
	tri := '[polygon [ring [point [lat 0.0e0] [lon 0.0e0]] [point [lat 0.0e0] [lon 4.0e1]] [point [lat 3.0e1] [lon 2.0e1]] [point [lat 0.0e0] [lon 0.0e0]]]]'
	tri_int := '[polygon [ring [point [lat 0] [lon 0]] [point [lat 0] [lon 40]] [point [lat 30] [lon 20]] [point [lat 0] [lon 0]]]]'
	holed := '[polygon [ring [point [lat -4.0e1] [lon -4.0e1]] [point [lat -4.0e1] [lon 4.0e1]] [point [lat 4.0e1] [lon 4.0e1]] [point [lat 4.0e1] [lon -4.0e1]] [point [lat -4.0e1] [lon -4.0e1]]] [hole [point [lat -1.0e1] [lon -1.0e1]] [point [lat 1.0e1] [lon -1.0e1]] [point [lat 1.0e1] [lon 1.0e1]] [point [lat -1.0e1] [lon 1.0e1]] [point [lat -1.0e1] [lon -1.0e1]]]]'
	// far from every stored point: no point lies near an edge
	small := '[polygon [ring [point [lat 5.05e1] [lon 1.005e2]] [point [lat 5.05e1] [lon 1.095e2]] [point [lat 5.85e1] [lon 1.05e2]] [point [lat 5.05e1] [lon 1.005e2]]]]'
	for poly in [tri, tri_int, holed, small] {
		q := '//place/point[\$geo:point-in-polygon \$_ ${poly}]'
		want := six_query(plain, q)
		assert want != '' || poly == small
		assert six_query(ix, q) == want, 'indexed ≠ scan for ${q}'
		seek, cand := six_witness(ix)
		assert seek && cand == six_count(plain, q), 'candidates = hits: ${q}'
		// only a point within rounding of an edge's crossing reaches the
		// evaluator: at most the ring points stored above
		assert six_tested(ix) <= 11, 'evaluator tests ${six_tested(ix)} for ${q}'
		// the rows are the scan's nodes
		rp := store_stdlib_builtin_inner('store-query', [plain, store_str(q)]) or { panic(err) }
		ri := store_stdlib_builtin_inner('store-query', [ix, store_str(q)]) or { panic(err) }
		assert rp.element().items.len == ri.element().items.len
		for k, it in ri.element().items {
			a := rp.element().items[k].element().items[0]
			b := it.element().items[0]
			assert code.nodes_equal(a, b) && cx.node_structural_eq(a, b), 'row ${k}: ${render_canonical(a)} vs ${render_canonical(b)}'
		}
	}
	// a region holding no point near an edge runs no evaluator test at all
	m := six_open('mem://six-pp-mid', '//place/point')
	for i, p in six_points(3000) {
		six_put(m, '[place id=${i} [point [lat ${six_f(p[0])}] [lon ${six_f(p[1])}]]]')
	}
	qt := '//place/point[\$geo:point-in-polygon \$_ ${tri}]'
	assert six_query(m, qt) != ''
	assert six_tested(m) == 0, 'evaluator tests ${six_tested(m)}'
	// a polygon of any other form — a string coordinate, a ring point with
	// an attribute, two rings — tests every point it finds through the
	// evaluator, and answers the scan
	mp := six_open('mem://six-pp-mid-plain', '')
	for i, p in six_points(3000) {
		six_put(mp, '[place id=${i} [point [lat ${six_f(p[0])}] [lon ${six_f(p[1])}]]]')
	}
	for poly in [
		'[polygon [ring [point [lat "0"] [lon 0.0]] [point [lat 0.0] [lon 40.0]] [point [lat 30.0] [lon 20.0]] [point [lat 0.0] [lon 0.0]]]]',
		'[polygon [ring [point k=1 [lat 0.0e0] [lon 0.0e0]] [point [lat 0.0e0] [lon 4.0e1]] [point [lat 3.0e1] [lon 2.0e1]] [point [lat 0.0e0] [lon 0.0e0]]]]',
		'[polygon [ring [point [lat 0.0e0] [lon 0.0e0]] [point [lat 0.0e0] [lon 4.0e1]] [point [lat 3.0e1] [lon 2.0e1]] [point [lat 0.0e0] [lon 0.0e0]]] [ring [point [lat 0.0e0] [lon 0.0e0]] [point [lat 0.0e0] [lon 4.0e1]] [point [lat 3.0e1] [lon 2.0e1]] [point [lat 0.0e0] [lon 0.0e0]]]]',
	] {
		q := '//place/point[\$geo:point-in-polygon \$_ ${poly}]'
		want := six_query(mp, q)
		assert six_query(m, q) == want, 'indexed ≠ scan for ${q}'
		assert want != '' && six_tested(m) > six_count(mp, q), 'every found point tested: ${q} (${six_tested(m)})'
	}
}
