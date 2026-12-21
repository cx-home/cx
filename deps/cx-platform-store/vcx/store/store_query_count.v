module store

import code { is_err_value, mk_err, render_canonical }
import cx

// store_query_count.v — `[$store:query-count S PATH]` (store.md §6.5c;
// cx-platform-store#62/#65): the number of rows `[$store:query S PATH]`
// answers, counted where the documents are — no row is built, framed or sent.
// Where the declared range indexes (§6.5) answer every predicate of the
// path's final step, and PATH reaches at most one element in every indexed
// document, the count is the size of the indexes' candidate set: no document
// is decoded (answered="index"). Anywhere else it is the scan's count of its
// matches (answered="scan"). On a cx-store:// handle the daemon counts:
//
//   request  [query-count path="PATH"]
//   reply    [query-count-reply rows=N answered=index|scan]
//
// Read-class, one request and one reply on the XSP store profile; the gRPC
// edge refuses it by name (CXER5012) until its carrier lands.

// store_query_count_local counts on an open local store: (rows, answered)
fn store_query_count_local(ms &MemStore, path_text string) !(int, string) {
	if ms.backend != 'columnar' {
		if conj, path, all := store_range_conjuncts_of(path_text) {
			if all && conj.len > 0 {
				bn := store_range_count_bounds(ms, path, conj)!
				if bn >= 0 {
					mut set := unsafe { ms.range_ix }
					set.last_count_index = true
					set.last_count_bounds = true
					return bn, 'index'
				}
				cand, have, n := store_range_candidates(ms, path, conj)!
				if have && n == conj.len && store_range_single_rows(ms, path, conj) {
					mut set := unsafe { ms.range_ix }
					set.last_count_index = true
					set.last_count_bounds = false
					return cand.len, 'index'
				}
			}
		}
	}
	if ms.range_ix != unsafe { nil } {
		mut set := unsafe { ms.range_ix }
		set.last_count_index = false
	}
	pairs, qerr, qok := store_query_scan(ms, path_text)
	if !qok {
		return error(render_canonical(qerr))
	}
	return pairs.len, 'scan'
}

// store_range_single_rows: every index a conjunct reads reaches at most one
// element of PATH in every document it folded (n_multi 0), so a document in
// the candidate set is one row
fn store_range_single_rows(ms &MemStore, path cx.PathNode, conj []StoreRangeConjunct) bool {
	for ix in ms.range_ix.ixs {
		if ix.rx_ready && store_range_path_eq(ix.path, path) && conj.any(it.attr == ix.attr) && ix.n_multi > 0 {
			return false
		}
	}
	return true
}

// store_query_count is the builtin: [$store-query-count STORE PATH] -> int
fn store_query_count(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err('cx-err:CXER0108', 'E_ARG: query-count takes a store and a path')
	}
	mut ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	path_text := (store_arg_str(args[1]) or { return none }).trim_space()
	if store_remote_active(ms) {
		return store_remote_query_count(ms.remote, path_text)
	}
	if store_columnar_pending(ms) && !ms.read_only {
		$if cxstore_columnar ? {
			store_columnar_flush(mut ms) or { return store_persist_err(ms, err.msg()) }
		}
	}
	n, _ := store_query_count_local(ms, path_text) or {
		return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: query-count `${path_text}`: ${err.msg()}')
	}
	return store_int(n)
}

// store_remote_query_count sends one query-count to the daemon behind `rb`
fn store_remote_query_count(rb &RemoteBackend, path_text string) cx.Node {
	match rb.scheme {
		'cx-store', 'cx-store+xsp' {
			r, ok := xcl_exchange(rb, 'query-count', '[query-count path="${sw_msg_esc(path_text)}"]')
			if !ok || is_err_value(r) {
				return r
			}
			if !r.is_element() || r.element().name != 'query-count-reply' {
				return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: query-count: the reply is not [query-count-reply]')
			}
			rows := r.element().attr('rows')
			if rows == '' {
				return mk_err(sx_err_wire, 'E_XSP_STORE_WIRE: query-count: [query-count-reply] carries no rows=')
			}
			return store_int(rows.i64())
		}
		else {
			return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: query-count is not supported by the ${rb.scheme}:// backend (no daemon to count)')
		}
	}
}

// sx_query_count_locked serves `query-count` on the XSP store profile
// (request→reply). Caller holds the mount op lock.
fn sx_query_count_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, local cx.Node) {
	path_text := req.attr('path').trim_space()
	if path_text == '' {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body, 'E_XSP_STORE_BODY: query-count needs path='))
		return
	}
	ms, errn, ok := store_get_open(local)
	if !ok {
		sx_error_locked(mut srv, c.id, stream, errn)
		return
	}
	if store_remote_active(ms) {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_unsupported, 'E_XSP_STORE_UNSUPPORTED: query-count on a forwarding mount'))
		return
	}
	n, how := store_query_count_local(ms, path_text) or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_unsupported, 'E_XSP_STORE_UNSUPPORTED: query-count `${path_text}`: ${err.msg()}'))
		return
	}
	sx_reply_locked(mut srv, c.id, stream, '[query-count-reply rows=${n} answered=${how}]')
	// cx-platform-store#61: the rows counted are read entries (a bulk reader releases at its close)
	sx_conn_read_mark(mut c, n)
}

// store_range_count_bounds counts from the indexes by BOUNDS (cx-platform-
// store#65's live read: the map candidate sets of four one-sided seeks over
// ~half the store each were the whole cost of the geo count): the conjuncts
// on one index fold into one interval of its ordered array — two binary
// searches — and the intervals of several indexes meet in a bitset over the
// documents, counted by population. Taken only where the interval is the
// seeks' answer exactly: every conjunct of the index is `=` `<` `<=` `>` `>=`
// with a numeral literal over an index of numerals only, or with a quoted
// literal over strings only; every conjunct answered by one index; PATH
// reaching one element a document. Otherwise -1 (the candidate sets count).
fn store_range_count_bounds(ms &MemStore, path cx.PathNode, conj []StoreRangeConjunct) !int {
	if ms.range_ix == unsafe { nil } || conj.len == 0 {
		return -1
	}
	mut set := unsafe { ms.range_ix }
	mut used := []bool{len: conj.len}
	mut bits := []u64{}
	mut first := true
	for i in 0 .. set.ixs.len {
		mut ix := set.ixs[i]
		if !ix.rx_ready || !store_range_path_eq(ix.path, path) {
			continue
		}
		mut mine := []int{}
		for ci, c in conj {
			if !used[ci] && c.attr == ix.attr {
				mine << ci
			}
		}
		if mine.len == 0 {
			continue
		}
		ix.refresh(ms)!
		if ix.n_other > 0 || ix.n_multi > 0 || ix.dirty {
			return -1
		}
		// one family for every conjunct of this index
		quoted := range_is_quoted(conj[mine[0]].lit)
		for ci in mine {
			c := conj[ci]
			if c.op !in ['=', '<', '<=', '>', '>='] || range_is_quoted(c.lit) != quoted {
				return -1
			}
			if !quoted && !range_is_numeral(c.lit) {
				return -1
			}
		}
		if (quoted && ix.n_num > 0) || (!quoted && ix.n_str > 0) {
			return -1
		}
		packed := !quoted && ix.packed
		tpk := quoted && ix.tpacked
		arr := if quoted { ix.txt_non } else { ix.num }
		alen := if packed { ix.pnum.len } else if tpk { ix.ptxt.len } else { arr.len }
		mut lo := 0
		mut hi := alen
		for ci in mine {
			c := conj[ci]
			key := range_strip_quotes(c.lit)
			lb := if packed { ix.pack_lower_bound(key) } else if tpk { ix.txt_lower_bound(key) } else { range_lower_bound(arr, key, !quoted) }
			ub := if packed { ix.pack_upper_bound(key) } else if tpk { ix.txt_upper_bound(key) } else { range_upper_bound(arr, key, !quoted) }
			match c.op {
				'=' {
					lo = int_max(lo, lb)
					hi = int_min(hi, ub)
				}
				'>=' {
					lo = int_max(lo, lb)
				}
				'>' {
					lo = int_max(lo, ub)
				}
				'<' {
					hi = int_min(hi, lb)
				}
				else {
					hi = int_min(hi, ub)
				}
			}
			used[ci] = true
		}
		words := (ix.built_len + 63) / 64
		mut b := []u64{len: words}
		for k := lo; k < hi; k++ {
			p := if packed { int(ix.pnum[k].pos) } else if tpk { int(ix.ptxt[k].pos) } else { arr[k].pos }
			if p >= 0 && p < ix.built_len {
				b[p >> 6] |= u64(1) << u64(p & 63)
			}
		}
		if first {
			bits = unsafe { b }
			first = false
		} else {
			n := int_min(bits.len, b.len)
			for w in 0 .. bits.len {
				bits[w] = if w < n { bits[w] & b[w] } else { 0 }
			}
		}
	}
	if first || used.any(!it) {
		return -1
	}
	mut total := 0
	for w in bits {
		total += bits_ones64(w)
	}
	return total
}

fn bits_ones64(x u64) int {
	mut v := x
	v = v - ((v >> 1) & 0x5555555555555555)
	v = (v & 0x3333333333333333) + ((v >> 2) & 0x3333333333333333)
	v = (v + (v >> 4)) & 0x0f0f0f0f0f0f0f0f
	return int((v * 0x0101010101010101) >> 56)
}

fn int_max(a int, b int) int {
	return if a > b { a } else { b }
}

fn int_min(a int, b int) int {
	return if a < b { a } else { b }
}
