module store

import code { is_err_value, mk_err, render_canonical }
import cx
import time

// store_group_ft.v — ranked text on a store over groups (cx-platform-store#45;
// distributed_store.md §5.5 Ranked text). A `$ft:search-store` score reads
// store-wide statistics, so the scatter is two rounds at one T: the first
// asks each group for its statistics for the query ([ft-stats live=
// total-len= [df t= n=]…]); the handle sums them; the second sends the sums
// with the query, and each group scores its documents held at T with them
// and answers at most `limit` hits ([ft-hit stamp= addr= own= [result …]]).
// The handle merges the hits by score, ties in the store's order (stamp,
// content address), and keeps the first `limit`. A document without its own
// `id` is named by its place in the store's order (d1, d2, …), as one store
// names it: a third round asks each group how many of its documents held at
// T come before each such hit ([ft-rank [n v=]…]), and the sum is its place.

// doc_docs_at answers the documents the group held at `t`, in (stamp,
// address) order, with their keys (§5.5): each read from the group's view,
// or from its journal entry when the view no longer holds it
fn (mut gs GroupServe) doc_docs_at(group string, t GrpHlc) ([]cx.Node, []GrpRecent, cx.Node, bool) {
	mut gj := gs.journals[group] or {
		return []cx.Node{}, []GrpRecent{}, grp_doc_refusal(group, '', 'no group ${group}'), false
	}
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	gj.view_attach() or { return []cx.Node{}, []GrpRecent{}, grp_doc_refusal(group, '', err.msg()), false }
	h := gj.attach() or { return []cx.Node{}, []GrpRecent{}, grp_doc_refusal(group, '', err.msg()), false }
	vms, verr, vok := store_get_open(gj.view)
	if !vok {
		return []cx.Node{}, []GrpRecent{}, verr, false
	}
	live := gj.live_at(h, t)
	mut docs := []cx.Node{cap: live.len}
	for d in live {
		if d.addr in gj.stamps {
			if text := store_doc_text(vms, d.addr) {
				docs << store_decode_doc(text)
				continue
			}
		}
		doc := grp_doc_held_at(h, grp_doc_prefix + d.addr, t) or {
			return []cx.Node{}, []GrpRecent{}, grp_doc_refusal(group, grp_doc_prefix + d.addr,
				'the journal holds no put of the document at its stamp'), false
		}
		docs << doc
	}
	return docs, live, cx.mk_null(), true
}

// grp_key_less orders two documents in the store's order (stamp, content
// address)
fn grp_key_less(a GrpRecent, b GrpRecent) bool {
	return a.stamp.less(b.stamp) || (a.stamp == b.stamp && a.addr < b.addr)
}

// doc_ft_items answers a doc-query carrying [ft-query::bytes …] at `t`: the
// group's statistics for the query (no [ft-stats::bytes …]), its hits scored
// with the statistics sent ([ft-stats::bytes …]), or its documents' count
// before each key sent ([ft-rank::bytes …])
fn (mut gs GroupServe) doc_ft_items(group string, t GrpHlc, req cx.Element) ([]string, cx.Node, bool) {
	query := sxj_decode_value(req, 'ft-query') or {
		return []string{}, mk_err(sx_err_body, 'E_XSP_STORE_BODY: doc-query ft-query does not decode'), false
	}
	docs, keys, e, ok := gs.doc_docs_at(group, t)
	if !ok {
		return []string{}, e, false
	}
	if rk := sxj_decode_value(req, 'ft-rank') {
		mut out := []string{}
		for it in rk.element().items {
			if !it.is_element() {
				continue
			}
			k := GrpRecent{it.element().attr('addr'), grp_hlc_parse(it.element().attr('stamp')) or {
				GrpHlc{}
			}}
			// the documents before the key: keys is in the store's order
			mut lo := 0
			mut hi := keys.len
			for lo < hi {
				mid := (lo + hi) / 2
				if grp_key_less(keys[mid], k) {
					lo = mid + 1
				} else {
					hi = mid
				}
			}
			out << '[ft-rank n=${lo}]'
		}
		return out, cx.mk_null(), true
	}
	idx := code.ft_build_index(docs, code.FtBuildOpts{})
	sn := sxj_decode_value(req, 'ft-stats') or {
		st := code.ft_index_stats(idx, query) or { return []string{}, code.ft_query_shape_err(query), false }
		return [grp_ft_stats_text(st)], cx.mk_null(), true
	}
	st := grp_ft_stats_of(sn)
	fx := code.ft_index_of(idx) or { return []string{}, code.ft_query_shape_err(query), false }
	// search-with-opts's options read against the group's Index (§3.2), the
	// handle's offset applied after the merge
	mut so := code.FtSearchOpts{}
	if on := sxj_decode_value(req, 'ft-opts') {
		o, oe, ook := code.ft_search_opts_of(fx, on, '[\$ft:search-store-with-opts]')
		if !ook {
			return []string{}, oe, false
		}
		so = o
	}
	so.offset = 0
	so.limit = if req.has_attr('limit') { req.attr('limit').int() } else { -1 }
	so.stats = &st
	so.doc_index = true
	r := code.ft_search_impl(fx, query, so)
	if is_err_value(r) {
		return []string{}, r, false
	}
	mut out := []string{}
	if r.is_element() {
		for it in r.element().items {
			if !it.is_element() {
				continue
			}
			el := it.element()
			di := el.attr('doc-index').int()
			if di < 0 || di >= keys.len {
				return []string{}, grp_doc_refusal(group, '', 'a hit names no document'), false
			}
			res := cx.mk_element(cx.Element{
				name:  el.name
				attrs: el.attrs.filter(it.name != 'doc-index')
				items: el.items
			})
			own := docs[di].is_element() && docs[di].element().attrs.any(it.name == 'id')
			out << '[ft-hit stamp="${keys[di].stamp.str()}" addr="${keys[di].addr}" own=${own} ${render_canonical(res)}]'
		}
	}
	return out, cx.mk_null(), true
}

fn grp_ft_stats_text(st code.FtStats) string {
	mut parts := []string{}
	mut terms := st.df.keys()
	terms.sort()
	for t in terms {
		parts << '[df t="${sw_msg_esc(t)}" n=${st.df[t]}]'
	}
	return '[ft-stats live=${st.live} total-len=${st.total_len} ${parts.join(' ')}]'
}

fn grp_ft_stats_of(n cx.Node) code.FtStats {
	mut st := code.FtStats{}
	if !n.is_element() {
		return st
	}
	el := n.element()
	st.live = el.attr('live').int()
	st.total_len = el.attr('total-len').int()
	for it in el.items {
		if it.is_element() && it.element().name == 'df' {
			st.df[it.element().attr('t')] = it.element().attr('n').int()
		}
	}
	return st
}

// grp_ft_sum sums the groups' statistics (round one)
fn grp_ft_sum(answers []GrpAnswer) (code.FtStats, cx.Node, bool) {
	mut sum := code.FtStats{}
	for a in answers {
		if !a.ok {
			return sum, grp_name_refusal(a.group, a.err), false
		}
		for x in a.extra {
			st := grp_ft_stats_of(x)
			sum.live += st.live
			sum.total_len += st.total_len
			for t, n in st.df {
				sum.df[t] = (sum.df[t] or { 0 }) + n
			}
		}
	}
	return sum, cx.mk_null(), true
}

struct GrpFtHit {
	key   GrpRecent
	own   bool
	score f64
	res   cx.Element
}

// store_placed_ft answers [$ft:search-store] and [$ft:search-store-with-opts]
// on a store over groups (§5.5 Ranked text): the two rounds at one T (each
// group answering at most offset + limit hits), the merge by score with ties
// in the store's order, the offset and the limit (a negative limit keeps
// every hit), and the third round naming the hits without an `id` by their
// place in the store's order
fn store_placed_ft(mut ms MemStore, query cx.Node, f FtStoreSearch) cx.Node {
	sw := time.new_stopwatch()
	mut rounds := [][]GrpAnswer{}
	defer {
		if rounds.len > 0 {
			grp_times_log('ft', render_canonical(query), sw.elapsed().microseconds(), rounds)
		}
	}
	mut limit := f.limit
	mut offset := 0
	mut q := ' [ft-query::bytes 0x${sxj_image(query)}]'
	if f.has_opts {
		// the options read as one store reads them (an unknown key refused
		// before any group is asked)
		empty := code.ft_index_of(code.ft_build_index([]cx.Node{}, code.FtBuildOpts{})) or {
			return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: no index')
		}
		o, oe, ook := code.ft_search_opts_of(empty, f.opts, '[\$ft:search-store-with-opts]')
		if !ook {
			return oe
		}
		limit = o.limit
		offset = if o.offset > 0 { o.offset } else { 0 }
		q += ' [ft-opts::bytes 0x${sxj_image(f.opts)}]'
	}
	t := store_placed_t(mut ms)
	ms.placed_seen = t
	a1, e1, ok1 := store_placed_scatter_at(mut ms, t, '', q)
	if !ok1 {
		return e1
	}
	rounds << a1
	sum, e2, ok2 := grp_ft_sum(a1)
	if !ok2 {
		return e2
	}
	stn := cx.parse(grp_ft_stats_text(sum)) or { return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: the statistics do not render') }
	lim := if limit >= 0 { ' limit=${offset + limit}' } else { '' }
	a2, e3, ok3 := store_placed_scatter_at(mut ms, t, '', '${lim}${q} [ft-stats::bytes 0x${sxj_image(stn.elements[0])}]')
	if !ok3 {
		return e3
	}
	rounds << a2
	mut hits := []GrpFtHit{}
	for a in a2 {
		if !a.ok {
			return grp_name_refusal(a.group, a.err)
		}
		for x in a.extra {
			el := x.element()
			r := el.items.filter(it.is_element())
			if r.len != 1 {
				return grp_name_refusal(a.group, mk_err(sx_err_group, 'E_XSP_STORE_GROUP: a hit carries no result'))
			}
			res := *r[0].element()
			hits << GrpFtHit{
				key:   GrpRecent{el.attr('addr'), grp_hlc_parse(el.attr('stamp')) or { GrpHlc{} }}
				own:   el.attr('own') == 'true'
				score: res.attr('score').f64()
				res:   res
			}
		}
	}
	hits.sort_with_compare(fn (a &GrpFtHit, b &GrpFtHit) int {
		if a.score != b.score {
			return if a.score > b.score { -1 } else { 1 }
		}
		if grp_key_less(a.key, b.key) {
			return -1
		}
		return if grp_key_less(b.key, a.key) { 1 } else { 0 }
	})
	from := if offset < hits.len { offset } else { hits.len }
	n := if limit >= 0 && from + limit < hits.len { from + limit } else { hits.len }
	kept := hits[from..n]
	// the third round: the place in the store's order of each hit without an id
	mut named := map[int]string{}
	mut ks := []string{}
	mut at := []int{}
	for i, h in kept {
		if !h.own {
			ks << '[k stamp="${h.key.stamp.str()}" addr="${h.key.addr}"]'
			at << i
		}
	}
	if ks.len > 0 {
		kn := cx.parse('[keys ${ks.join(' ')}]') or { return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: the keys do not render') }
		a3, e4, ok4 := store_placed_scatter_at(mut ms, t, '', '${q} [ft-rank::bytes 0x${sxj_image(kn.elements[0])}]')
		if !ok4 {
			return e4
		}
		rounds << a3
		mut place := []int{len: ks.len}
		for a in a3 {
			if !a.ok {
				return grp_name_refusal(a.group, a.err)
			}
			if a.extra.len != ks.len {
				return grp_name_refusal(a.group, mk_err(sx_err_group, 'E_XSP_STORE_GROUP: the ranks do not answer the keys'))
			}
			for i, x in a.extra {
				place[i] += x.element().attr('n').int()
			}
		}
		for i, hi in at {
			named[hi] = 'd${place[i] + 1}'
		}
	}
	mut out := []cx.Node{cap: kept.len}
	for i, h in kept {
		mut res := h.res
		if id := named[i] {
			res = cx.Element{
				name:  res.name
				attrs: res.attrs.map(if it.name == 'doc-id' {
					cx.Attribute{
						name:  'doc-id'
						value: cx.sv_of(id)
					}
				} else {
					it
				})
				items: res.items
			}
		}
		out << cx.mk_element(res)
	}
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: out
	})
}
