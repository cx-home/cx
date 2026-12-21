module store

import code { FtSearchOpts, ft_build_index, ft_index_of, ft_match_places, ft_query_arg, ft_search_impl, is_err_value, mk_attribute_node, mk_err, nodes_equal_pub }
import cx

// store_facets.v — [$store:facets STORE SPEC OPTS?] (store.md §6.5b;
// cx-platform-store#44): one attribute's values counted by value, or by
// declared ranges, over the store — optionally over only the documents a text
// query matches. On a store with the range index for SPEC (§6.5) the counts
// come from its ordered values and the stored full-text index (§6.9) answers
// the query's documents: no document is decoded (answered="index"). Where
// the index's order is not the evaluator's (a mix of families, a float, a
// boolean …), or no index answers, the same counts come from a scan
// (answered="scan"): the grouping query's partition by `=`, the path query's
// counts per range. Equal to the grouping query over the same documents
// either way.

const sfc_err_shape = 'cx-err:CXER0108'

struct FacetReq {
mut:
	spec       string
	attr       string
	elem_path  string // PATH, the spec without its /@attr
	path       cx.PathNode
	has_ranges bool
	bounds     []cx.ScalarValue // the range bounds as given, ascending
	bound_imgs []string         // their images (a numeral's digits, a string's text)
	str_bounds bool             // every bound a string (else every bound a numeral)
	has_query  bool
	query      cx.Node // a [query …] element (ft.md §2.2)
}

// FacetGroup is one value's count: its first value in insertion order (the
// grouping query keeps its key so) and how many elements carry it.
struct FacetGroup {
mut:
	val   cx.ScalarValue
	img   string
	fam   int     // range_family: 0 an exact numeral, 1 a string, 2 another kind
	node  cx.Node // the value as the evaluator reads `$x@attr` (typed), for `=`
	count int
}

fn sfc_shape_err(msg string) cx.Node {
	return mk_err(sfc_err_shape, 'E_STORE_FACETS: ${msg}')
}

// sfc_parse reads SPEC and OPTS (store.md §6.5b): SPEC a `PATH/@attr` string
// the range index's spec form takes; OPTS a map of `ranges:` (an array of two
// or more ascending bounds, all numerals or all strings) and `query:` (a
// [query …] element). Anything else is refused by name.
fn sfc_parse(spec_n cx.Node, opts_n ?cx.Node) !FacetReq {
	spec := (store_arg_str(spec_n) or { return error('SPEC is a `PATH/@attr` string') }).trim_space()
	attr, path := store_range_spec_parse(spec) or { return error(err.msg()) }
	_, elem := store_query_split_attr(spec)
	mut req := FacetReq{
		spec:      spec
		attr:      attr
		elem_path: elem
		path:      path
	}
	opts := opts_n or { return req }
	if !opts.is_map_node() {
		return error('OPTS is a map of ranges: and query:')
	}
	for e in opts.map_node().entries() {
		k := e.key_str()
		match k {
			'ranges' {
				items := sfc_items(e.value) or {
					return error('ranges: is an array of two or more ascending bounds')
				}
				if items.len < 2 {
					return error('ranges: needs two or more bounds — got ${items.len}')
				}
				mut n_str := 0
				for it in items {
					if !it.is_scalar_node() {
						return error('a range bound is a numeral or a string')
					}
					v := it.scalar_node().value
					img := cx.scalar_value_str_public(v)
					if v.is_string() {
						n_str++
					} else if !(v.kind() == .int_kind || v.is_dec() || v.is_big())
						|| !range_is_numeral(img) {
						return error('a range bound is a numeral or a string — got `${img}`')
					}
					req.bounds << v
					req.bound_imgs << img
				}
				if n_str != 0 && n_str != items.len {
					return error('ranges: bounds are all numerals or all strings')
				}
				req.str_bounds = n_str > 0
				for i in 1 .. req.bound_imgs.len {
					c := if req.str_bounds {
						range_txt_cmp(RangeEntry{ val: req.bound_imgs[i - 1] }, RangeEntry{
							val: req.bound_imgs[i]
						})
					} else {
						cx.cx_exact_num_cmp(req.bound_imgs[i - 1], req.bound_imgs[i])
					}
					if c >= 0 {
						return error('ranges: bounds ascend — `${req.bound_imgs[i - 1]}` is not below `${req.bound_imgs[i]}`')
					}
				}
				req.has_ranges = true
			}
			'query' {
				q := ft_query_arg(e.value) or {
					return error('query: is a [query …] element ([\$ft:parse-query …])')
				}
				req.query = q
				req.has_query = true
			}
			else {
				return error('unknown option `${k}` — OPTS takes ranges: and query:')
			}
		}
	}
	return req
}

// sfc_items: an array's members — a literal array node, or the array or
// sequence value a program builds (ft_seq_items' shapes)
fn sfc_items(n cx.Node) ?[]cx.Node {
	if n.is_array_node() {
		return n.array_node().items
	}
	if n.is_element() {
		el := n.element()
		if el.name in ['__cx_arr__', '__cx_seq__', 'array', 'sequence'] {
			return el.items
		}
	}
	return none
}

// store_facets is the verb (store-facets).
fn store_facets(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return sfc_shape_err('[\$store:facets STORE SPEC OPTS?]')
	}
	ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	opts := sfc_opts_arg(args)
	req := sfc_parse(args[1], opts) or { return sfc_shape_err(err.msg()) }
	// store.md §6.5b: a cx-store:// handle counts on the daemon, against the
	// mount's own indexes (the wire's facets op, store_facets_wire.v)
	if store_remote_active(ms) {
		if service_scheme(ms.remote.scheme) {
			return store_remote_facets(ms.remote, args[1], opts)
		}
		return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: facets are not supported by the ${ms.remote.scheme}:// backend (no daemon to count them)')
	}
	return store_facets_local(ms, args[0], req)
}

// sfc_opts_arg: OPTS when given and not the empty map (store.cx passes {})
fn sfc_opts_arg(args []cx.Node) ?cx.Node {
	if args.len < 3 || (args[2].is_map_node() && args[2].map_node().entries().len == 0) {
		return none
	}
	return args[2]
}

// store_facets_local answers on this process's store: from the index where it
// can, else from a scan.
fn store_facets_local(ms &MemStore, handle cx.Node, req FacetReq) cx.Node {
	mut ix := sfc_index(ms, req) or { return sfc_scan(ms, handle, req) }
	ix.refresh(ms) or {
		return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: range index: ${err.msg()}')
	}
	// the index's order is the evaluator's only within one family (§6.5)
	all_num := ix.n_str == 0 && ix.n_other == 0
	all_str := ix.n_num == 0 && ix.n_other == 0
	use_num := if req.has_ranges { !req.str_bounds && all_num } else { all_num }
	use_str := if req.has_ranges { req.str_bounds && all_str } else { all_str && !all_num }
	if !use_num && !use_str {
		return sfc_scan(ms, handle, req)
	}
	mut hits := []int{}
	if req.has_query {
		if ms.ft_ix == unsafe { nil } {
			return sfc_scan(ms, handle, req)
		}
		hp, qerr := sfc_query_positions(ms, mut ix, req.query)
		if is_err_value(qerr) {
			return qerr
		}
		hits = hp.clone()
	}
	arr := if use_str { ix.txt_view() } else { ix.num_view() }
	num := !use_str
	if req.has_query {
		sfc_take_runs(mut ix, arr, num, use_str)
	}
	mut items := []cx.Node{}
	if req.has_ranges {
		mut bnd := []int{len: req.bound_imgs.len}
		for i, img in req.bound_imgs {
			bnd[i] = range_lower_bound(arr, img, num)
		}
		mut cnt := []int{len: bnd.len - 1}
		if !req.has_query {
			for i in 0 .. cnt.len {
				cnt[i] = bnd[i + 1] - bnd[i]
			}
		} else {
			// the matched positions' own entries, each in the range whose
			// [lower bound, next lower bound) holds its index
			for pos in hits {
				if pos + 1 >= ix.pos_off.len {
					continue
				}
				for q in ix.pos_off[pos] .. ix.pos_off[pos + 1] {
					e := ix.pos_ent[q]
					if e < bnd[0] || e >= bnd[bnd.len - 1] {
						continue
					}
					cnt[sfc_run_of(bnd, e)]++
				}
			}
		}
		for i in 0 .. cnt.len {
			items << sfc_range_facet(req, i, cnt[i])
		}
	} else if req.has_query {
		// the matched positions' own entries counted per run; a run's value is
		// its first counted entry in the array (insertion order among equals)
		ng := ix.grp_start.len - 1
		mut cnt := []int{len: ng}
		mut first := []int{len: ng, init: arr.len}
		for pos in hits {
			if pos + 1 >= ix.pos_off.len {
				continue
			}
			for q in ix.pos_off[pos] .. ix.pos_off[pos + 1] {
				e := ix.pos_ent[q]
				g := sfc_run_of(ix.grp_start, e)
				cnt[g]++
				if e < first[g] {
					first[g] = e
				}
			}
		}
		for g in 0 .. ng {
			if cnt[g] > 0 {
				items << sfc_value_facet(sfc_value_of(arr[first[g]].val, use_str), cnt[g])
			}
		}
	} else if ix.facet_ver == ix.ver && ix.facet_str == use_str {
		// the whole index's facets, counted at this version already
		items = ix.facet_items.clone()
	} else {
		mut i := 0
		for i < arr.len {
			mut j := i + 1
			for j < arr.len && sfc_entry_eq(arr[i], arr[j], num) {
				j++
			}
			// the group's value: its first entry in insertion order (a stable
			// order keeps it first in its run)
			items << sfc_value_facet(sfc_value_of(arr[i].val, use_str), j - i)
			i = j
		}
		ix.facet_items = items.clone()
		ix.facet_ver = ix.ver
		ix.facet_str = use_str
	}
	return sfc_answer(req, 'index', items)
}

// sfc_take_runs takes, once per version of the range index, the runs of equal
// values of `arr` (the array a facet counts) and each insertion-order
// position's entries in it (store.md §6.5b with query:)
fn sfc_take_runs(mut ix RangeIndex, arr []RangeEntry, num bool, use_str bool) {
	if ix.grp_ver == ix.ver && ix.grp_str == use_str && ix.grp_start.len > 0 {
		return
	}
	mut gs := []int{}
	mut i := 0
	for i < arr.len {
		gs << i
		mut j := i + 1
		for j < arr.len && sfc_entry_eq(arr[i], arr[j], num) {
			j++
		}
		i = j
	}
	gs << arr.len
	mut maxp := -1
	for e in arr {
		if e.pos > maxp {
			maxp = e.pos
		}
	}
	mut off := []int{len: maxp + 2}
	for e in arr {
		off[e.pos + 1]++
	}
	for p in 1 .. off.len {
		off[p] += off[p - 1]
	}
	mut fill := []int{len: off.len}
	for p in 0 .. off.len {
		fill[p] = off[p]
	}
	mut ent := []int{len: arr.len}
	for k, e in arr {
		ent[fill[e.pos]] = k
		fill[e.pos]++
	}
	ix.grp_start = gs
	ix.pos_off = off
	ix.pos_ent = ent
	ix.grp_ver = ix.ver
	ix.grp_str = use_str
	ix.grp_takes++
}

// sfc_run_of: the run r whose [starts[r], starts[r + 1]) holds entry e
// (starts ascending, starts[0] <= e < starts[last])
fn sfc_run_of(starts []int, e int) int {
	mut lo := 0
	mut hi := starts.len - 1
	for hi - lo > 1 {
		mid := (lo + hi) / 2
		if starts[mid] <= e {
			lo = mid
		} else {
			hi = mid
		}
	}
	return lo
}

fn sfc_entry_eq(a RangeEntry, b RangeEntry, num bool) bool {
	return if num { cx.cx_exact_num_cmp(a.val, b.val) == 0 } else { a.val == b.val }
}

// sfc_index: the ready range index declared for the spec's PATH and @attr
fn sfc_index(ms &MemStore, req FacetReq) ?&RangeIndex {
	if ms.range_ix == unsafe { nil } {
		return none
	}
	for ix in ms.range_ix.ixs {
		if ix.rx_ready && ix.attr == req.attr && store_range_path_eq(ix.path, req.path) {
			return ix
		}
	}
	return none
}

// sfc_value_of rebuilds a value from its index image: a string as text, a
// numeral as the literal it spells (an int, a bigint or a decimal)
fn sfc_value_of(img string, is_str bool) cx.ScalarValue {
	if is_str {
		return cx.sv_of(img)
	}
	doc := cx.parse('[v x=${img}]') or { return cx.sv_of(img) }
	el := doc.root() or { return cx.sv_of(img) }
	if el.attrs.len == 1 {
		return el.attrs[0].value
	}
	return cx.sv_of(img)
}

fn sfc_value_facet(v cx.ScalarValue, n int) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'facet'
		attrs: [cx.Attribute{
			name:  'value'
			value: v
		}, cx.Attribute{
			name:  'count'
			value: cx.sv_of(i64(n))
		}]
	})
}

fn sfc_range_facet(req FacetReq, i int, n int) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'facet'
		attrs: [cx.Attribute{
			name:  'from'
			value: req.bounds[i]
		}, cx.Attribute{
			name:  'to'
			value: req.bounds[i + 1]
		}, cx.Attribute{
			name:  'count'
			value: cx.sv_of(i64(n))
		}]
	})
}

fn sfc_answer(req FacetReq, answered string, items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'facets'
		attrs: [cx.Attribute{
			name:  'spec'
			value: cx.sv_of(req.spec)
		}, cx.Attribute{
			name:  'answered'
			value: cx.sv_of(answered)
		}]
		items: items
	})
}

// sfc_query_positions answers the insertion-order positions of the documents
// the stored full-text index matches for `q` (every match: no limit), from
// the Index's places (ft_match_places: no scores, order or result elements) —
// no document is decoded.
fn sfc_query_positions(ms &MemStore, mut ix RangeIndex, q cx.Node) ([]int, cx.Node) {
	mut fx := unsafe { ms.ft_ix }
	fx.catch_up(ms) or {
		return []int{}, store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ft index: ${err.msg()}')
	}
	idx := ft_index_of(fx.idx) or {
		return []int{}, store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ft index: no Index')
	}
	places, merr := ft_match_places(idx, q)
	if is_err_value(merr) {
		return []int{}, merr
	}
	// each place's position, kept beside the range index for its version and
	// the Index's folds (a put or a delete changes one of them)
	if ix.ft_pos_ver != ix.ver || ix.ft_pos_nf != fx.n_folded || ix.ft_pos_np != fx.pending.len {
		keys := store_root_keys(ms)
		mut pp := []int{len: keys.len, init: -1}
		mut maxdi := -1
		for pos, k in keys {
			if di := fx.place_of(k) {
				pp[pos] = di
				if di > maxdi {
					maxdi = di
				}
			}
		}
		mut qp := []int{len: maxdi + 1, init: -1}
		for pos, di in pp {
			if di >= 0 {
				qp[di] = pos
			}
		}
		ix.ft_pos_of_place = qp
		ix.ft_pos_ver = ix.ver
		ix.ft_pos_nf = fx.n_folded
		ix.ft_pos_np = fx.pending.len
	}
	qp := ix.ft_pos_of_place
	mut out := []int{cap: places.len}
	for p in places {
		if p >= 0 && p < qp.len && qp[p] >= 0 {
			out << qp[p]
		}
	}
	return out, store_null()
}

fn sfc_hit_places(hits cx.Node) map[int]bool {
	mut places := map[int]bool{}
	items := if hits.is_element() { hits.element().items } else { []cx.Node{} }
	for r in items {
		if !r.is_element() {
			continue
		}
		for a in r.element().attrs {
			if a.name == 'doc-index' {
				places[int(cx.scalar_value_str_public(a.value).i64())] = true
			}
		}
	}
	return places
}

// sfc_scan counts by decoding the documents: by value, the partition `=`
// answers (the grouping query's); by range, the count the path query
// PATH[and [>= $_@attr Bi] [< $_@attr Bi+1]] answers for each bucket.
fn sfc_scan(ms &MemStore, handle cx.Node, req FacetReq) cx.Node {
	keys := store_root_keys(ms)
	mut keep := map[string]bool{}
	if req.has_query {
		// the documents the text query matches: the per-call Index over the
		// structured documents (ft.md §3.3), each hit's place its document
		mut docs := []cx.Node{}
		mut dkeys := []string{}
		for h in keys {
			if store_root_is_blob(ms, h) {
				continue
			}
			text := store_doc_text(ms, h) or {
				if fe := store_read_skip(ms) {
					return fe
				}
				continue
			}
			docs << store_decode_doc(text)
			dkeys << h
		}
		built := ft_build_index(docs, code.FtBuildOpts{})
		idx := ft_index_of(built) or { return store_integrity_err(ms, 'E_STORE_FACETS: no Index') }
		hits := ft_search_impl(idx, req.query, FtSearchOpts{
			limit:     -1
			doc_index: true
		})
		if is_err_value(hits) {
			return hits
		}
		for p, _ in sfc_hit_places(hits) {
			if p >= 0 && p < dkeys.len {
				keep[dkeys[p]] = true
			}
		}
	}
	if req.attr.starts_with('/') {
		return sfc_scan_child(ms, keys, keep, req)
	}
	if req.has_ranges {
		mut items := []cx.Node{}
		for i in 0 .. req.bound_imgs.len - 1 {
			q :='${req.elem_path}[and [>= \$_@${req.attr} ${sfc_lit(req, i)}] [< \$_@${req.attr} ${sfc_lit(req,
				i + 1)}]]'
			r := store_query([handle, store_str(q)]) or {
				return store_integrity_err(ms, 'E_STORE_FACETS: the range query answered nothing')
			}
			if is_err_value(r) {
				return r
			}
			mut n := 0
			if r.is_element() {
				for it in r.element().items {
					if req.has_query && !(it.is_element() && sw_attr(it.element(), 'doc') in keep) {
						continue
					}
					n++
				}
			}
			items << sfc_range_facet(req, i, n)
		}
		return sfc_answer(req, 'scan', items)
	}
	mut groups := []FacetGroup{}
	mut by_str := map[string]int{} // a string value's group, by its text
	mut n_num := 0
	mut n_str := 0
	mut n_other := 0
	for h in keys {
		if store_root_is_blob(ms, h) || (req.has_query && h !in keep) {
			continue
		}
		text := store_doc_text(ms, h) or {
			if fe := store_read_skip(ms) {
				return fe
			}
			continue
		}
		doc := store_decode_doc(text)
		for e in store_query_walk(doc, req.path) {
			if !e.is_element() {
				continue
			}
			for a in e.element().attrs {
				if a.name != req.attr {
					continue
				}
				v := a.value
				img := cx.scalar_value_str_public(v)
				fam := range_family(a, img)
				if fam == 1 {
					if gi := by_str[img] {
						groups[gi].count++
						continue
					}
					by_str[img] = groups.len
					groups << FacetGroup{
						val:   v
						img:   img
						fam:   1
						count: 1
					}
					n_str++
					continue
				}
				// the value typed as `$x@attr` reads it (code.mk_attribute_node)
				node := mk_attribute_node(a).element().items[0]
				mut found := -1
				for gi, g in groups {
					if g.fam != 1 && nodes_equal_pub(g.node, node) {
						found = gi
						break
					}
				}
				if found >= 0 {
					groups[found].count++
					continue
				}
				groups << FacetGroup{
					val:   v
					img:   img
					fam:   fam
					node:  node
					count: 1
				}
				if fam == 0 {
					n_num++
				} else {
					n_other++ // another kind: no order to answer in
				}
			}
		}
	}
	// ordered by value within one family (the index's order); a mix keeps the
	// grouping query's order, first seen first
	if n_str == 0 && n_other == 0 {
		groups.sort_with_compare(fn (a &FacetGroup, b &FacetGroup) int {
			return cx.cx_exact_num_cmp(a.img, b.img)
		})
	} else if n_num == 0 && n_other == 0 {
		groups.sort_with_compare(fn (a &FacetGroup, b &FacetGroup) int {
			return if a.img < b.img {
				-1
			} else if a.img > b.img {
				1
			} else {
				0
			}
		})
	}
	mut items := []cx.Node{}
	for g in groups {
		items << sfc_value_facet(g.val, g.count)
	}
	return sfc_answer(req, 'scan', items)
}

// sfc_lit: bound i as a path literal — a numeral as written, a string quoted
fn sfc_lit(req FacetReq, i int) string {
	img := req.bound_imgs[i]
	if !req.str_bounds {
		return img
	}
	return if img.contains('"') { "'${img}'" } else { '"${img}"' }
}

// sfc_scan_child: the scan's facets of a `PATH/NAME` spec (store.md §6.5b,
// cx-platform-store#66) — a value is the own text of each NAME child of the
// elements PATH reaches (range_child_text; a child without one carries no
// value), the values a `PATH/NAME` range index holds. By value: one facet per
// distinct text, in the texts' byte order. By range: string bounds count the
// texts in [Bi, Bi+1) in byte order; numeral bounds count the texts that are
// numerals in [Bi, Bi+1) by value (a text that is not a numeral is in none).
fn sfc_scan_child(ms &MemStore, keys []string, keep map[string]bool, req FacetReq) cx.Node {
	child := req.attr[1..]
	mut texts := []string{}
	for h in keys {
		if store_root_is_blob(ms, h) || (req.has_query && h !in keep) {
			continue
		}
		text := store_doc_text(ms, h) or {
			if fe := store_read_skip(ms) {
				return fe
			}
			continue
		}
		doc := store_decode_doc(text)
		for e in store_query_walk(doc, req.path) {
			if !e.is_element() {
				continue
			}
			for c in e.element().items {
				if !c.is_element() || c.element().name != child {
					continue
				}
				t := range_child_text(c) or { continue }
				texts << t
			}
		}
	}
	mut items := []cx.Node{}
	if req.has_ranges {
		mut cnt := []int{len: req.bound_imgs.len - 1}
		for t in texts {
			if !req.str_bounds && !range_is_numeral(t) {
				continue
			}
			for i in 0 .. cnt.len {
				lo := req.bound_imgs[i]
				hi := req.bound_imgs[i + 1]
				inside := if req.str_bounds {
					t >= lo && t < hi
				} else {
					cx.cx_exact_num_cmp(t, lo) >= 0 && cx.cx_exact_num_cmp(t, hi) < 0
				}
				if inside {
					cnt[i]++
					break
				}
			}
		}
		for i, n in cnt {
			items << sfc_range_facet(req, i, n)
		}
		return sfc_answer(req, 'scan', items)
	}
	mut count := map[string]int{}
	for t in texts {
		count[t]++
	}
	mut vals := count.keys()
	vals.sort()
	for v in vals {
		items << sfc_value_facet(cx.sv_of(v), count[v])
	}
	return sfc_answer(req, 'scan', items)
}
