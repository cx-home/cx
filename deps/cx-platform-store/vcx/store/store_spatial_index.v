@[has_globals]
module store

import code { MatchEnv, is_err_value, mk_err }
import cx
import math
import sync

// store_spatial_index.v — the spatial index (store.md §6.8;
// cx-platform-store#40). A DERIVED, REBUILDABLE accelerator for the row-path
// CXPath scan (store_query_scan): for one declared point PATH it keeps the
// coordinates of every point PATH reaches in a two-dimensional tree, so a
// final-step geo conjunct — within a box, in a polygon, within a radius —
// answers its candidate documents by descending the tree instead of decoding
// every document.
//
// Like the range index (§6.5) it never decides a match. It only PRUNES: the
// candidate set is a SUPERSET of the documents the predicate can hold for
// (every point the predicate holds for lies inside the searched region), and
// every candidate runs the unchanged evaluation — but for a document whose one
// reached element is a plain point the conjunct's own test answered `true`
// on, which is its row as it stands (store_spatial_serves) — so indexed ≡
// naive by construction. A seek is taken only where pruning cannot change the answer:
//   - every element PATH reaches is a point geo reads (n_bad == 0) — another
//     element makes the geo call raise in the scan, and pruning could hide it;
//   - the geo call itself does not raise on the conjunct's literal (an
//     invalid polygon, an unknown unit): the planner calls it once on a probe
//     point through the real evaluator, and a raise leaves the scan to answer.
//
// The tree is an implicit k-d tree over an array (the node of [lo, hi) sits
// at the middle; even depths split on latitude, odd on longitude), built by
// median selection in O(n log n). Appends fold into an unordered tail that a
// seek searches point by point in memory (no document decoded); the tree is
// rebuilt with the tail once the tail outgrows the square root of the tree.

struct SpatialPoint {
	lat f64
	lon f64
	pos int // the doc's index in doc_order at fold time
	// row — this point is the ONLY element PATH reaches in its document and
	// is stored as [point [lat F] [lon F]] (no attribute, no other child, each
	// coordinate one float): the point a test builds from lat and lon IS the
	// element, so a seek that tests it answers the document's row without
	// decoding it (§6.8, "a row read from the index")
	row bool
}

@[heap]
struct SpatialIndex {
mut:
	spec      string
	path      cx.PathNode
	tree      []SpatialPoint
	tail      []SpatialPoint
	n_bad     int    // elements PATH reaches that are not readable points
	built_len int    // doc_order prefix folded in
	first     string // prefix witness: doc_order[0] at the last fold
	last      string // prefix witness: doc_order[built_len-1]
	// cx-platform-store#117: a live key's root was replaced since the last fold
	// (store_spatial_replaced) — the folded points are void, and the next refresh rebuilds;
	// rebuilds counts those rebuilds (the tests read it)
	replaced bool
	rebuilds int
}

@[heap]
struct SpatialIndexSet {
mut:
	ixs []&SpatialIndex
	// the last scan's accounting: whether a spatial seek pruned it, how many
	// documents it decoded, and how many index entries the seek examined.
	last_seek       bool
	last_candidates int
	last_entries    int
	last_served     int // candidates answered by a row read from the index, undecoded
	last_tested     int // points the seek tested through the evaluator
}

// SpatialBox is a search region: inclusive bounds; min_lon > max_lon is a
// box crossing the antimeridian (geo.md §2.2).
struct SpatialBox {
	min_lat f64
	max_lat f64
	min_lon f64
	max_lon f64
}

// SpatialSeek is one planned conjunct: the index answering it and its region.
struct SpatialCall {
	name string
	args []cx.ProgramNode
}

struct SpatialSeek {
	spec string
	box  SpatialBox
}

// SpatialExact is a conjunct's own test on one point (§6.8): the geo call —
// for a distance, with its comparison — over the conjunct's literal
// arguments, evaluated once per query (`binds`, read as `$__sp_a<i>`); a
// point the region search finds runs it on its indexed coordinates (bound as
// `$__sp_p`) before its document is decoded. A box tests too: its answer on a
// plain point is that document's row (§6.8). Only a region that holds nothing
// (a negative radius) has none (`on` false).
struct SpatialExact {
	on    bool
	src   string
	binds []cx.Node
	poly  SpatialPolygon // a plain polygon's rings, read once per query
}

// SpatialPolygon is a plain polygon literal's rings as geo reads them
// (store.md §6.8, "a plain polygon"): (lat, lon) pairs in ring order. `on` is
// false for a polygon of any other form — its points are tested through the
// evaluator.
struct SpatialPolygon {
	on    bool
	outer [][2]f64
	holes [][][2]f64
}

// within this much of a ring edge's crossing longitude (relative to its
// magnitude), the ray-casting test's answer is left to the evaluator
const spatial_cross_eps = 1e-9

const spatial_earth_radius_km = 6371.0088 // geo.md §3.2's Haversine sphere

const spatial_margin_deg = 1e-9

// store_spatial_spec_parse checks a spatial-index spec: a plain name path
// (no predicate, no attribute step) — the elements it reaches are points.
fn store_spatial_spec_parse(spec string) !cx.PathNode {
	s := spec.trim_space()
	attr, elem := store_query_split_attr(s)
	if attr != '' {
		return error('a spatial-index spec is a PATH to point elements — `${spec}` ends in an attribute step')
	}
	path, preds := store_query_plan(elem)!
	if preds.len > 0 {
		return error('a spatial-index spec carries no predicate — `${spec}`')
	}
	return path
}

// store_spatial_declare adds the specs of a `spatial-index` declaration
// (whitespace-separated) to the store; a spec already declared is kept once.
fn store_spatial_declare(mut ms MemStore, decl string) ! {
	if ms.spatial_ix == unsafe { nil } {
		ms.spatial_ix = &SpatialIndexSet{}
	}
	for spec in decl.fields() {
		path := store_spatial_spec_parse(spec)!
		if ms.spatial_ix.ixs.any(it.spec == spec) {
			continue
		}
		ms.spatial_ix.ixs << &SpatialIndex{
			spec: spec
			path: path
		}
	}
}

// store_spatial_apply declares `decl` on the store an open just answered —
// the open-opt and the daemon mount share it. A malformed spec refuses the
// open by name (CXER0108), never a silently dropped index.
fn store_spatial_apply(handle cx.Node, decl string) ?cx.Node {
	mut ms := store_for_guard(handle) or { return none }
	store_spatial_declare(mut ms, decl) or {
		return mk_err('cx-err:CXER0108', 'E_ARG: spatial-index: ${err.msg()}')
	}
	return none
}

// ── reading a point the way geo reads one (geo.md §2) ───────────────────

// spatial_scalar_f64 reads a numeric scalar exactly as the geo module does:
// a float, an int, or a numeral carried as a string.
fn spatial_scalar_f64(v cx.ScalarValue) ?f64 {
	match v.kind() {
		.float_kind { return v.float_value() }
		.int_kind { return f64(v.int_value()) }
		.string_kind { return v.string_value().f64() }
		else {}
	}
	return none
}

// spatial_field reads a geometry field in either spelling: the attribute
// (`lat=`) first, else the first non-empty child element of that name.
fn spatial_field(el cx.Element, name string) ?f64 {
	for a in el.attrs {
		if a.name == name {
			return spatial_scalar_f64(a.value)
		}
	}
	for c in el.items {
		if c.is_element() && c.element_head().name == name && c.element().items.len > 0 {
			first := c.element().items[0]
			if first.is_scalar_node() {
				return spatial_scalar_f64(first.scalar_value())
			}
			return none
		}
	}
	return none
}

fn spatial_point(n cx.Node) ?(f64, f64) {
	if !n.is_element() || n.element_head().name != 'point' {
		return none
	}
	el := n.element()
	lat := spatial_field(el, 'lat') or { return none }
	lon := spatial_field(el, 'lon') or { return none }
	return lat, lon
}

// ── maintenance: a fold over insertion order ────────────────────────────

fn (mut ix SpatialIndex) add_doc(pos int, text string) {
	doc := store_decode_doc(text)
	reached := store_query_walk(doc, ix.path)
	for e in reached {
		lat, lon := spatial_point(e) or {
			ix.n_bad++
			continue
		}
		ix.tail << SpatialPoint{
			lat: lat
			lon: lon
			pos: pos
			row: reached.len == 1 && spatial_plain_point(e)
		}
	}
}

// spatial_plain_point reports whether a point element is exactly
// [point [lat F] [lon F]]: no attribute, no metadata, the two children in
// that order, each holding one float and nothing else — the element
// spatial_point_node rebuilds from the two numbers spatial_point reads off it.
fn spatial_plain_point(n cx.Node) bool {
	if !n.is_element() {
		return false
	}
	el := n.element()
	if el.name != 'point' || el.attrs.len != 0 || !isnil(el.meta) || !isnil(el.table)
		|| el.items.len != 2 {
		return false
	}
	for i, want in ['lat', 'lon'] {
		c := el.items[i]
		if !c.is_element() {
			return false
		}
		ce := c.element()
		if ce.name != want || ce.attrs.len != 0 || !isnil(ce.meta) || !isnil(ce.table)
			|| ce.items.len != 1 || !ce.items[0].is_scalar_node()
			|| ce.items[0].scalar_value().kind() != .float_kind {
			return false
		}
	}
	return true
}

// spatial_point_node is the point a test evaluates on: [point [lat …] [lon …]]
// in the child form the geo constructors answer, carrying the indexed
// coordinates (for a plain point, the stored element itself).
fn spatial_point_node(lat f64, lon f64) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'point'
		items: [cx.mk_element(cx.Element{
			name:  'lat'
			items: [cx.mk_float(lat)]
		}), cx.mk_element(cx.Element{
			name:  'lon'
			items: [cx.mk_float(lon)]
		})]
	})
}

// fold indexes doc_order[from..] (the append tail).
fn (mut ix SpatialIndex) fold(ms &MemStore, keys []string, from int) ! {
	for pos in from .. keys.len {
		h := keys[pos]
		if store_root_is_blob(ms, h) {
			continue // opaque documents carry no queryable structure
		}
		ix.add_doc(pos, store_doc_text(ms, h)!)
	}
	ix.built_len = keys.len
	ix.first = if keys.len > 0 { keys[0] } else { '' }
	ix.last = if keys.len > 0 { keys[keys.len - 1] } else { '' }
	// the tail is searched point by point until it outgrows sqrt(tree); the
	// square is taken in i64 (a tail past 46,340 points squares past 2^31)
	if ix.tail.len > 64 && i64(ix.tail.len) * i64(ix.tail.len) > i64(ix.tree.len) {
		ix.tree << ix.tail
		ix.tail = []SpatialPoint{}
		spatial_build(mut ix.tree, 0, ix.tree.len, 0)
	}
}

// store_spatial_replaced — store_root_replaced (cx-platform-store#117): the document at `key`
// changed in place, which a declared index cannot see (its witness is the order's keys): each
// index's folded points are void, and the next refresh rebuilds them from the documents. The
// write folds nothing; the spatial indexes keep no stored form.
fn store_spatial_replaced(mut ms MemStore, key string) {
	if ms.spatial_ix == unsafe { nil } {
		return
	}
	mut set := unsafe { ms.spatial_ix }
	for i in 0 .. set.ixs.len {
		mut ix := set.ixs[i]
		if ix.built_len > 0 {
			ix.replaced = true
		}
	}
}

// refresh brings the index up to the store's current doc_order: the append
// tail is folded in; a prefix that no longer matches (a delete, a reorder)
// rebuilds from the documents.
fn (mut ix SpatialIndex) refresh(ms &MemStore) ! {
	keys := store_root_keys(ms)
	n := keys.len
	intact := !ix.replaced && ix.built_len <= n && (ix.built_len == 0
		|| (keys[0] == ix.first && keys[ix.built_len - 1] == ix.last))
	if !intact {
		ix.replaced = false
		ix.rebuilds++
		ix.tree = []SpatialPoint{}
		ix.tail = []SpatialPoint{}
		ix.n_bad = 0
		ix.built_len = 0
	}
	if ix.built_len < n {
		ix.fold(ms, keys, ix.built_len)!
	}
}

// ── the implicit k-d tree ───────────────────────────────────────────────

@[inline]
fn spatial_key(p SpatialPoint, axis int) f64 {
	return if axis == 0 { p.lat } else { p.lon }
}

// spatial_select places the k-th smallest (by axis) of a[lo..hi) at k, the
// smaller ones before it and the larger after (Hoare selection, median of
// three pivots).
fn spatial_select(mut a []SpatialPoint, lo0 int, hi0 int, k int, axis int) {
	mut lo := lo0
	mut hi := hi0 - 1
	for hi > lo {
		mid := lo + (hi - lo) / 2
		// median of three into a[mid]
		if spatial_key(a[mid], axis) < spatial_key(a[lo], axis) {
			a[mid], a[lo] = a[lo], a[mid]
		}
		if spatial_key(a[hi], axis) < spatial_key(a[lo], axis) {
			a[hi], a[lo] = a[lo], a[hi]
		}
		if spatial_key(a[hi], axis) < spatial_key(a[mid], axis) {
			a[hi], a[mid] = a[mid], a[hi]
		}
		pivot := spatial_key(a[mid], axis)
		mut i := lo
		mut j := hi
		for i <= j {
			for spatial_key(a[i], axis) < pivot {
				i++
			}
			for spatial_key(a[j], axis) > pivot {
				j--
			}
			if i <= j {
				a[i], a[j] = a[j], a[i]
				i++
				j--
			}
		}
		if k <= j {
			hi = j
		} else if k >= i {
			lo = i
		} else {
			return
		}
	}
}

fn spatial_build(mut a []SpatialPoint, lo int, hi int, depth int) {
	if hi - lo <= 1 {
		return
	}
	mid := lo + (hi - lo) / 2
	axis := depth % 2
	spatial_select(mut a, lo, hi, mid, axis)
	spatial_build(mut a, lo, mid, depth + 1)
	spatial_build(mut a, mid + 1, hi, depth + 1)
}

// spatial_in reports whether (lat, lon) lies in the (non-wrapping) box.
@[inline]
fn spatial_in(p SpatialPoint, b SpatialBox) bool {
	return p.lat >= b.min_lat && p.lat <= b.max_lat && p.lon >= b.min_lon && p.lon <= b.max_lon
}

fn spatial_range(a []SpatialPoint, lo int, hi int, depth int, b SpatialBox, mut out []SpatialPoint, mut visited &int) {
	if lo >= hi {
		return
	}
	mid := lo + (hi - lo) / 2
	p := a[mid]
	unsafe {
		*visited = *visited + 1
	}
	if spatial_in(p, b) {
		out << p
	}
	axis := depth % 2
	key := spatial_key(p, axis)
	lo_b := if axis == 0 { b.min_lat } else { b.min_lon }
	hi_b := if axis == 0 { b.max_lat } else { b.max_lon }
	if lo_b <= key {
		spatial_range(a, lo, mid, depth + 1, b, mut out, mut visited)
	}
	if key <= hi_b {
		spatial_range(a, mid + 1, hi, depth + 1, b, mut out, mut visited)
	}
}

// candidates answers the doc positions holding a point in `box` (a box
// crossing the antimeridian is searched as its two halves) that the
// conjunct's own test `ex` holds for, and how many index entries were
// examined.
// With `rows` given (serve), a plain point (SpatialPoint.row) its test
// answers `true` for is also its document's row, recorded under its position.
fn (ix &SpatialIndex) candidates(box SpatialBox, ex SpatialExact, mut env MatchEnv, serve bool, mut rows map[int]cx.Node) (map[int]bool, int, int) {
	mut parts := []SpatialBox{}
	if box.min_lon > box.max_lon {
		parts << SpatialBox{box.min_lat, box.max_lat, box.min_lon, 180.0 + spatial_margin_deg}
		parts << SpatialBox{box.min_lat, box.max_lat, -180.0 - spatial_margin_deg, box.max_lon}
	} else {
		parts << box
	}
	mut pts := []SpatialPoint{}
	mut visited := 0
	for b in parts {
		spatial_range(ix.tree, 0, ix.tree.len, 0, b, mut pts, mut &visited)
		for p in ix.tail {
			visited++
			if spatial_in(p, b) {
				pts << p
			}
		}
	}
	mut out := map[int]bool{}
	mut tested := 0
	if ex.on {
		tested = spatial_exact_keep(pts, ex, mut out, mut env, serve, mut rows)
	} else {
		for p in pts {
			out[p.pos] = true
		}
	}
	return out, visited, tested
}

// spatial_exact_keep adds the position of every point in `pts` the
// conjunct's own test holds for, run through the real evaluator on a point in
// the child form the geo constructors answer, carrying the indexed
// coordinates — the values geo reads off the stored point (§6.8). Only a test
// answering `false` drops a point; anything else keeps it, so the set stays a
// superset of the documents the predicate holds for. With `serve`, a plain
// point the test answers exactly `true` for is its document's one row: the
// tested node is the stored element (spatial_plain_point), recorded in `rows`.
fn spatial_exact_keep(pts0 []SpatialPoint, ex SpatialExact, mut out map[int]bool, mut env MatchEnv, serve bool, mut rows map[int]cx.Node) int {
	mut tested := 0
	// a plain polygon (§6.8): each point is decided on its coordinates by
	// geo's own ray-casting test over the rings read once per query; only a
	// point within rounding of an edge's crossing goes to the evaluator below
	mut pts := unsafe { pts0 }
	if ex.poly.on {
		mut rest := []SpatialPoint{}
		for p in pts0 {
			if p.pos in out {
				continue
			}
			inside, sure := spatial_polygon_decide(p.lat, p.lon, ex.poly)
			if !sure {
				rest << p
				continue
			}
			if !inside {
				continue
			}
			if serve && p.row {
				rows[p.pos] = spatial_point_node(p.lat, p.lon)
			}
			out[p.pos] = true
		}
		if rest.len == 0 {
			return 0
		}
		pts = unsafe { rest }
	}
	prog := cx.parse_program(ex.src) or {
		for p in pts {
			out[p.pos] = true
		}
		return 0
	}
	mut names := []string{}
	// the test's names leave the environment as they came (the scan
	// evaluates in it next, and a pooled one serves the next query)
	defer {
		env.bind_delete('__sp_p')
		for nm in names {
			env.bind_delete(nm)
		}
	}
	for i, x in ex.binds {
		nm := '__sp_a${i}'
		env.bind_set(nm, x)
		names << nm
	}
	for p in pts {
		if p.pos in out {
			continue
		}
		pn := spatial_point_node(p.lat, p.lon)
		env.bind_set('__sp_p', pn)
		tested++
		r := code.eval_node(prog.body, mut env) or {
			out[p.pos] = true
			continue
		}
		if r.is_scalar_node() && r.scalar_value().kind() == .bool_kind {
			if !r.scalar_value().bool_value() {
				continue
			}
			if serve && p.row {
				rows[p.pos] = pn
			}
		}
		out[p.pos] = true
	}
	return tested
}

// spatial_plain_polygon reads a polygon literal's rings when it is plain:
// [polygon] with no attribute holding exactly one [ring] and any [hole]s and
// nothing else, each ring a list of [point [lat N] [lon N]] (no attribute, no
// other child, each coordinate one integer or float) — the pairs geo's
// polygon reader takes off it, in order. Any other form answers `on` false.
fn spatial_plain_polygon(n cx.Node) SpatialPolygon {
	if !n.is_element() {
		return SpatialPolygon{}
	}
	el := n.element()
	if el.name != 'polygon' || el.attrs.len != 0 || !isnil(el.meta) || !isnil(el.table) {
		return SpatialPolygon{}
	}
	mut outer := [][2]f64{}
	mut holes := [][][2]f64{}
	mut rings := 0
	for c in el.items {
		if !c.is_element() {
			return SpatialPolygon{}
		}
		ce := c.element()
		if ce.name !in ['ring', 'hole'] || ce.attrs.len != 0 || !isnil(ce.meta) || !isnil(ce.table) {
			return SpatialPolygon{}
		}
		mut pts := [][2]f64{cap: ce.items.len}
		for q in ce.items {
			lat, lon := spatial_plain_vertex(q) or { return SpatialPolygon{} }
			pts << [lat, lon]!
		}
		if ce.name == 'ring' {
			rings++
			outer = unsafe { pts }
		} else {
			holes << pts
		}
	}
	if rings != 1 {
		return SpatialPolygon{}
	}
	return SpatialPolygon{
		on:    true
		outer: outer
		holes: holes
	}
}

// spatial_plain_vertex reads [point [lat N] [lon N]] with N one integer or
// float (as geo reads a number: an integer widens to float), or none.
fn spatial_plain_vertex(n cx.Node) ?(f64, f64) {
	if !n.is_element() {
		return none
	}
	el := n.element()
	if el.name != 'point' || el.attrs.len != 0 || !isnil(el.meta) || !isnil(el.table)
		|| el.items.len != 2 {
		return none
	}
	mut v := [0.0, 0.0]!
	for i, want in ['lat', 'lon'] {
		c := el.items[i]
		if !c.is_element() {
			return none
		}
		ce := c.element()
		if ce.name != want || ce.attrs.len != 0 || !isnil(ce.meta) || !isnil(ce.table)
			|| ce.items.len != 1 || !ce.items[0].is_scalar_node() {
			return none
		}
		sv := ce.items[0].scalar_value()
		v[i] = match sv.kind() {
			.float_kind { sv.float_value() }
			.int_kind { f64(sv.int_value()) }
			else { return none }
		}
	}
	return v[0], v[1]
}

// spatial_ring_decide is geo's ray-casting test (lon = x, lat = y) on one
// ring — (inside, sure). The crossing comparisons are exact; the crossing's
// longitude is computed, so a point within spatial_cross_eps of one answers
// sure = false and is left to the evaluator.
fn spatial_ring_decide(lat f64, lon f64, pts [][2]f64) (bool, bool) {
	n := pts.len
	if n < 3 {
		return false, true
	}
	mut inside := false
	mut j := n - 1
	for i in 0 .. n {
		yi := pts[i][0]
		xi := pts[i][1]
		yj := pts[j][0]
		xj := pts[j][1]
		if (yi > lat) != (yj > lat) {
			x := (xj - xi) * (lat - yi) / (yj - yi) + xi
			if math.abs(lon - x) <= spatial_cross_eps * (1.0 + math.abs(x)) {
				return false, false
			}
			if lon < x {
				inside = !inside
			}
		}
		j = i
	}
	return inside, true
}

// spatial_polygon_decide answers geo's point-in-polygon on a plain polygon:
// inside the outer ring and inside no hole (the first hole holding the point
// decides) — (answer, sure).
fn spatial_polygon_decide(lat f64, lon f64, poly SpatialPolygon) (bool, bool) {
	inside, sure := spatial_ring_decide(lat, lon, poly.outer)
	if !sure {
		return false, false
	}
	if !inside {
		return false, true
	}
	for h in poly.holes {
		hin, hsure := spatial_ring_decide(lat, lon, h)
		if !hsure {
			return false, false
		}
		if hin {
			return false, true
		}
	}
	return true, true
}

// ── planning: which final-step conjuncts a spatial index answers ────────

// spatial_is_data reports whether a program node is pure literal data — an
// element / scalar literal with no call and no binding anywhere inside, so
// its value is the same at plan time as at every evaluation.
fn spatial_is_data(n cx.ProgramNode) bool {
	match n {
		cx.ProgramLiteral {
			for it in n.items() {
				if !spatial_is_data(it) {
					return false
				}
			}
			for s in n.slots() {
				if !spatial_is_data(s.value) {
					return false
				}
			}
			for a in n.attrs() {
				if !spatial_is_data(a.value) {
					return false
				}
			}
			return true
		}
		else {
			return false
		}
	}
}

fn spatial_is_context(n cx.ProgramNode) bool {
	if n is cx.ProgramBinding {
		return n.name == '_' && n.path().len == 0
	}
	return false
}

// spatial_probe runs the geo call `fname` once on a probe point with the
// conjunct's own literal arguments through the real evaluator: true when it
// answers a value (so a readable point never makes it raise), false when it
// raises (the scan must answer, raising).
fn spatial_probe(fname string, extra []cx.Node, mut env MatchEnv) bool {
	mut names := []string{}
	// the probe's names leave the environment as they came (the scan
	// evaluates in it next, and a pooled one serves the next query)
	defer {
		env.bind_delete('__sp_p')
		for nm in names {
			env.bind_delete(nm[1..])
		}
	}
	// the probe point in the child form the geo constructors answer
	env.bind_set('__sp_p', spatial_point_node(0.0, 0.0))
	for i, x in extra {
		nm := '__sp_a${i}'
		env.bind_set(nm, x)
		names << '\$' + nm
	}
	src := '[\$geo:${fname} \$__sp_p ${names.join(' ')}]'
	prog := cx.parse_program(src) or { return false }
	r := code.eval_node(prog.body, mut env) or { return false }
	return !is_err_value(r)
}

// spatial_box_of reads a box from a geometry value in either spelling.
fn spatial_box_of(n cx.Node) ?SpatialBox {
	if !n.is_element() || n.element_head().name != 'bbox' {
		return none
	}
	el := n.element()
	return SpatialBox{
		min_lat: spatial_field(el, 'min-lat')?
		max_lat: spatial_field(el, 'max-lat')?
		min_lon: spatial_field(el, 'min-lon')?
		max_lon: spatial_field(el, 'max-lon')?
	}
}

// spatial_polygon_box: the planar bounds of the polygon's outer ring — every
// point the ray-casting test can hold for lies inside them.
fn spatial_polygon_box(n cx.Node) ?SpatialBox {
	if !n.is_element() || n.element_head().name != 'polygon' {
		return none
	}
	mut b := SpatialBox{90.0, -90.0, 180.0, -180.0}
	mut any := false
	for c in n.element().items {
		if !c.is_element() || c.element_head().name != 'ring' {
			continue
		}
		for p in c.element().items {
			lat, lon := spatial_point(p) or { continue }
			b = SpatialBox{math.min(b.min_lat, lat), math.max(b.max_lat, lat), math.min(b.min_lon,
				lon), math.max(b.max_lon, lon)}
			any = true
		}
		break // the first ring is the outer boundary
	}
	if !any {
		return none
	}
	return SpatialBox{b.min_lat - spatial_margin_deg, b.max_lat + spatial_margin_deg, b.min_lon - spatial_margin_deg, b.max_lon +
		spatial_margin_deg}
}

// spatial_circle_box: the exact bounds of the spherical cap of radius
// `r_km` around (lat, lon) on geo's sphere — latitude ± d, longitude
// ± asin(sin d / cos lat); a cap reaching a pole spans every longitude.
fn spatial_circle_box(lat f64, lon f64, r_km f64) SpatialBox {
	d := r_km / spatial_earth_radius_km // radians
	dd := d * 180.0 / math.pi
	min_lat := lat - dd - spatial_margin_deg
	max_lat := lat + dd + spatial_margin_deg
	if d >= math.pi || max_lat >= 90.0 || min_lat <= -90.0 {
		return SpatialBox{math.max(min_lat, -90.0), math.min(max_lat, 90.0), -180.0, 180.0}
	}
	s := math.sin(d) / math.cos(lat * math.pi / 180.0)
	if s >= 1.0 {
		return SpatialBox{min_lat, max_lat, -180.0, 180.0}
	}
	dl := math.asin(s) * 180.0 / math.pi + spatial_margin_deg
	mut w := lon - dl
	mut e := lon + dl
	if w < -180.0 {
		w += 360.0 // wraps: a box crossing the antimeridian (w > e)
	}
	if e > 180.0 {
		e -= 360.0
	}
	return SpatialBox{min_lat, max_lat, w, e}
}

fn spatial_unit_per_km(unit string) ?f64 {
	return match unit {
		'km' { 1.0 }
		'm' { 1000.0 }
		'mi' { 1.0 / 1.609344 }
		'nm' { 1.0 / 1.852 }
		else { none }
	}
}

fn spatial_scalar_node_f64(n cx.Node) ?f64 {
	if n.is_scalar_node() {
		return spatial_scalar_f64(n.scalar_value())
	}
	return none
}

// spatial_op reads an operator form in either shape the parser gives it in
// predicate position: a call (`$geo:…`), or an operator-named element
// (`[<= A B]`, `[and A B]`), which the evaluator applies as the operator.
fn spatial_op(n cx.ProgramNode) ?(string, []cx.ProgramNode) {
	if n is cx.ProgramCall {
		return n.name, n.args()
	}
	if n is cx.ProgramLiteral {
		if n.kind == .cx_element && n.attrs().len == 0 && n.name() in ['<', '<=', 'and'] {
			return n.name(), n.items()
		}
	}
	return none
}

// spatial_conjunct_box answers the region of one final-step conjunct, or
// none when the conjunct is not one of §6.8's three shapes.
fn spatial_conjunct_box(c cx.ProgramNode, mut env MatchEnv) ?(SpatialBox, SpatialExact) {
	cname, cargs := spatial_op(c) or { return none }
	call := SpatialCall{
		name: cname
		args: cargs
	}
	match call.name {
		'geo:within-bbox', 'geo:point-in-polygon' {
			if call.args.len != 2 || !spatial_is_context(call.args[0]) || !spatial_is_data(call.args[1]) {
				return none
			}
			g := code.eval_node(call.args[1], mut env) or { return none }
			if is_err_value(g) {
				return none
			}
			fname := call.name.all_after(':')
			if !spatial_probe(fname, [g], mut env) {
				return none
			}
			if call.name == 'geo:within-bbox' {
				return spatial_box_of(g)?, SpatialExact{
					on:    true
					src:   '[\$geo:within-bbox \$__sp_p \$__sp_a0]'
					binds: [g]
				}
			}
			return spatial_polygon_box(g)?, SpatialExact{
				on:    true
				src:   '[\$geo:point-in-polygon \$__sp_p \$__sp_a0]'
				binds: [g]
				poly:  spatial_plain_polygon(g)
			}
		}
		'<=', '<' {
			if call.args.len != 2 || !spatial_is_data(call.args[1]) {
				return none
			}
			dname, dargs := spatial_op(call.args[0]) or { return none }
			dcall := SpatialCall{
				name: dname
				args: dargs
			}
			if dcall.name != 'geo:distance' || dcall.args.len != 3
				|| !spatial_is_context(dcall.args[0]) || !spatial_is_data(dcall.args[1])
				|| !spatial_is_data(dcall.args[2]) {
				return none
			}
			center := code.eval_node(dcall.args[1], mut env) or { return none }
			unit := code.eval_node(dcall.args[2], mut env) or { return none }
			rn := code.eval_node(call.args[1], mut env) or { return none }
			if is_err_value(center) || is_err_value(unit) || is_err_value(rn) {
				return none
			}
			// the radius must be a number the comparison orders against a float
			if !rn.is_scalar_node() || rn.scalar_value().kind() !in [.float_kind, .int_kind] {
				return none
			}
			r := spatial_scalar_node_f64(rn) or { return none }
			if !spatial_probe('distance', [center, unit], mut env) {
				return none
			}
			clat, clon := spatial_point(center) or { return none }
			if !unit.is_scalar_node() || !unit.scalar_value().is_string() {
				return none
			}
			per_km := spatial_unit_per_km(unit.scalar_value().string_value()) or { return none }
			if r < 0 {
				return SpatialBox{1.0, -1.0, 1.0, -1.0}, SpatialExact{} // nothing is within a negative radius
			}
			return spatial_circle_box(clat, clon, r / per_km), SpatialExact{
				on:    true
				src:   '[${call.name} [\$geo:distance \$__sp_p \$__sp_a0 \$__sp_a1] \$__sp_a2]'
				binds: [center, unit, rn]
			}
		}
		else {
			return none
		}
	}
}

// spatial_final_conjuncts flattens the final step's expression predicates
// and the operands of a top-level [and …] into one conjunct list.
fn spatial_final_conjuncts(step cx.ProgramPathExprStep) []cx.ProgramNode {
	mut out := []cx.ProgramNode{}
	for p in step.predicates {
		if p.kind != .expr {
			continue
		}
		b := p.body or { continue }
		spatial_and_flatten(b, mut out)
	}
	return out
}

fn spatial_and_flatten(n cx.ProgramNode, mut out []cx.ProgramNode) {
	name, args := spatial_op(n) or {
		out << n
		return
	}
	if name == 'and' {
		for a in args {
			spatial_and_flatten(a, mut out)
		}
		return
	}
	out << n
}

// store_spatial_plan answers the doc_order positions a scan must visit for
// the query text — (positions, true, seeks), or (_, false, _) when no
// declared spatial index answers a final-step conjunct (the full scan runs).
// Positions ascend, so the scan keeps doc_order. `entries` is the number of
// index entries the seek examined. The explain form compiles the path and
// takes a geo environment itself; the scan passes its own (store_spatial_plan).
fn store_spatial_plan_text(ms &MemStore, path_text string) !([]int, bool, []SpatialSeek, int) {
	if ms.spatial_ix == unsafe { nil } || ms.spatial_ix.ixs.len == 0 {
		return []int{}, false, []SpatialSeek{}, 0
	}
	q := store_path_compile(path_text) or { return []int{}, false, []SpatialSeek{}, 0 }
	mut env := store_geo_env_take()
	r0, r1, r2, r3, _ := store_spatial_plan(ms, path_text, &q, mut env, false)!
	store_geo_env_give(mut env)
	return r0, r1, r2, r3
}

// store_spatial_plan is store_spatial_plan_text over the scan's compiled path
// and its geo environment (one environment and one compile per query). With
// `serve` (the scan's call), its fifth answer holds the rows read from the
// index (§6.8): position → the document's one row, for each document whose
// only element PATH reaches is a plain point the conjunct holds for, when the
// query is PATH with that conjunct as its only predicate
// (store_spatial_serves). Those documents are not decoded.
fn store_spatial_plan(ms &MemStore, path_text string, q &StorePathQuery, mut env MatchEnv, serve bool) !([]int, bool, []SpatialSeek, int, map[int]cx.Node) {
	mut rows := map[int]cx.Node{}
	if ms.spatial_ix == unsafe { nil } || ms.spatial_ix.ixs.len == 0 {
		return []int{}, false, []SpatialSeek{}, 0, rows
	}
	path := spatial_bare_path(path_text) or { return []int{}, false, []SpatialSeek{}, 0, rows }
	if q.body !is cx.ProgramPathExpr {
		return []int{}, false, []SpatialSeek{}, 0, rows
	}
	body := q.body as cx.ProgramPathExpr
	if body.steps.len == 0 {
		return []int{}, false, []SpatialSeek{}, 0, rows
	}
	// the conjuncts sit on the final ELEMENT step (a trailing attribute step
	// reads the element's attribute after the predicates held)
	mut fi := body.steps.len - 1
	if q.attr_tail && fi > 0 {
		fi--
	}
	conj := spatial_final_conjuncts(body.steps[fi])
	if conj.len == 0 {
		return []int{}, false, []SpatialSeek{}, 0, rows
	}
	served := serve && store_spatial_serves(q, body, conj)
	mut set := unsafe { ms.spatial_ix }
	mut have := false
	mut best := map[int]bool{}
	mut seeks := []SpatialSeek{}
	mut entries := 0
	mut tested := 0
	for i in 0 .. set.ixs.len {
		mut ix := set.ixs[i]
		if !store_range_path_eq(ix.path, path) {
			continue
		}
		for c in conj {
			box, ex := spatial_conjunct_box(c, mut env) or { continue }
			ix.refresh(ms)!
			if ix.n_bad > 0 {
				break // an element that is not a point: the scan answers (and raises)
			}
			// one seek serves rows; a second (another index on PATH) would
			// leave them to the evaluation of every conjunct
			cand, seen, nt := ix.candidates(box, ex, mut env, served && !have, mut rows)
			entries += seen
			tested += nt
			seeks << SpatialSeek{
				spec: ix.spec
				box:  box
			}
			if have {
				mut inter := map[int]bool{}
				for k, _ in cand {
					if k in best {
						inter[k] = true
					}
				}
				best = inter.clone()
			} else {
				best = cand.clone()
				have = true
			}
		}
	}
	set.last_tested = tested
	if !have {
		return []int{}, false, []SpatialSeek{}, 0, map[int]cx.Node{}
	}
	if seeks.len > 1 {
		rows = map[int]cx.Node{}
	}
	mut ps := best.keys()
	ps.sort()
	return ps, true, seeks, entries, rows
}

// store_spatial_serves reports whether the query is PATH with one §6.8
// conjunct as its only predicate: no predicate on an earlier step, exactly one
// expression predicate on the final step holding one conjunct, and no
// attribute step after it — so a document's rows are the elements PATH reaches
// that the conjunct holds for, and nothing else is evaluated on them.
fn store_spatial_serves(q &StorePathQuery, body cx.ProgramPathExpr, conj []cx.ProgramNode) bool {
	if q.attr_tail || conj.len != 1 {
		return false
	}
	last := body.steps.len - 1
	for i, st in body.steps {
		if i < last && st.predicates.len != 0 {
			return false
		}
	}
	p := body.steps[last].predicates
	return p.len == 1 && p[0].kind == .expr
}

// store_geo_env is the per-scan evaluation environment: the sandbox with the
// pure geo module active under its default name (store.md §6.8, as the
// quoted-query sandbox of §6.2), so a geo predicate in a CXPath answers in a
// store as it does in memory.
// Building one parses and registers the geo module, most of a seek's time, so
// the environments are pooled: a query takes one (store_geo_env_take) and
// gives it back (store_geo_env_give) when its evaluation answered. Every
// document's evaluation already re-binds `doc` and `input` in one
// environment, so the next query reads nothing the last one left; a query
// whose evaluation raised drops its environment instead. The pool is
// process-wide behind a lock, so two queries on two threads never share one.
__global (
	g_store_geo_pool voidptr
)

const g_store_geo_pool_lock = &sync.Mutex(sync.new_mutex())

// at most this many idle environments are kept
const store_geo_pool_cap = 8

struct StoreGeoPool {
mut:
	envs []MatchEnv
}

fn store_geo_env_take() MatchEnv {
	mut l := unsafe { g_store_geo_pool_lock }
	l.@lock()
	if g_store_geo_pool != unsafe { nil } {
		mut p := unsafe { &StoreGeoPool(g_store_geo_pool) }
		if p.envs.len > 0 {
			env := p.envs.pop()
			l.unlock()
			return env
		}
	}
	l.unlock()
	return store_geo_env()
}

fn store_geo_env_give(mut env MatchEnv) {
	// an idle environment binds what a new one binds: the last document is
	// unbound (and reachable from no idle environment)
	env.bind_delete('doc')
	env.bind_delete('input')
	mut l := unsafe { g_store_geo_pool_lock }
	l.@lock()
	if g_store_geo_pool == unsafe { nil } {
		g_store_geo_pool = voidptr(&StoreGeoPool{})
	}
	mut p := unsafe { &StoreGeoPool(g_store_geo_pool) }
	if p.envs.len < store_geo_pool_cap {
		p.envs << env
	}
	l.unlock()
}

fn store_geo_env() MatchEnv {
	mut env := code.new_sandbox_env()
	prelude := cx.parse_program("[?lib 'cx-stdlib/geo']") or { return env }
	code.eval_node(prelude.body, mut env) or {}
	return env
}

// store_explain_path — `[$store:explain-query $s "CXPATH"]` (store.md §6.8):
// which index answers the query and how many documents the scan will visit,
// without decoding a document.
fn store_explain_path(ms &MemStore, path_text string) cx.Node {
	if _ := store_path_compile(path_text) {
	} else {
		return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: explain-query CXPath `${path_text}` is not a path the evaluator answers (${err.msg()})')
	}
	mut items := []cx.Node{}
	sp_pos, sp_seek, seeks, _ := store_spatial_plan_text(ms, path_text) or {
		return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: spatial index: ${err.msg()}')
	}
	rg_pos, rg_seek := store_range_plan_text(ms, path_text) or {
		return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: range index: ${err.msg()}')
	}
	n := store_plan_visit_count(sp_pos, sp_seek, rg_pos, rg_seek)
	if sp_seek {
		for s in seeks {
			items << store_seek_node('spatial', s.spec, n)
		}
	}
	if rg_seek {
		items << store_seek_node('range', store_range_answering_specs(ms, path_text), n)
	}
	if items.len == 0 {
		items << cx.mk_element(cx.Element{
			name: 'scan'
		})
	}
	return cx.mk_element(cx.Element{
		name:  'query-plan'
		attrs: [cx.Attribute{
			name:  'path'
			value: cx.sv_of(path_text)
		}]
		items: items
	})
}

fn store_seek_node(kind string, spec string, n int) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'seek'
		attrs: [
			cx.Attribute{
				name:  'index'
				value: cx.sv_of(kind)
			},
			cx.Attribute{
				name:  'spec'
				value: cx.sv_of(spec)
			},
			cx.Attribute{
				name:  'candidates'
				value: cx.sv_of(i64(n))
			},
		]
	})
}

// store_plan_visit_count: how many documents the scan visits under the two
// plans (their intersection when both seek).
fn store_plan_visit_count(sp []int, sp_seek bool, rg []int, rg_seek bool) int {
	if sp_seek && rg_seek {
		mut m := map[int]bool{}
		for p in rg {
			m[p] = true
		}
		mut n := 0
		for p in sp {
			if p in m {
				n++
			}
		}
		return n
	}
	if sp_seek {
		return sp.len
	}
	return rg.len
}

// store_range_answering_specs names the range-index specs declared on the
// query's path (the ones §6.5's planner consults).
fn store_range_answering_specs(ms &MemStore, path_text string) string {
	if ms.range_ix == unsafe { nil } {
		return ''
	}
	path := spatial_bare_path(path_text) or { return '' }
	mut specs := []string{}
	for ix in ms.range_ix.ixs {
		if store_range_path_eq(ix.path, path) {
			specs << ix.spec
		}
	}
	return specs.join(' ')
}

// spatial_bare_path parses the query's element path with every predicate
// removed — the path an index's spec is compared with (store_range_path_eq).
// The predicates themselves are read from the compiled program.
fn spatial_bare_path(path_text string) ?cx.PathNode {
	_, elem_path := store_query_split_attr(path_text)
	mut sb := []u8{cap: elem_path.len}
	mut depth := 0
	mut quote := u8(0)
	for c in elem_path.bytes() {
		if quote != 0 {
			if c == quote {
				quote = 0
			}
			continue
		}
		if depth > 0 && (c == `'` || c == `"`) {
			quote = c
			continue
		}
		if c == `[` {
			depth++
			continue
		}
		if c == `]` {
			if depth == 0 {
				return none
			}
			depth--
			continue
		}
		if depth == 0 {
			sb << c
		}
	}
	if depth != 0 || quote != 0 {
		return none
	}
	path, _ := store_query_plan(sb.bytestr()) or { return none }
	return path
}
