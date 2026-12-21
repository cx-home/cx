// cx-stdlib/similar — the UNIFORM-matrix verb surface (similar.md §3/§5).
//
// The graded predicate plugs into constructs by being HANDED to them —
// never via a parallel $similar:* namespace (§3.1 "no parallel
// namespace"). The verbs here are core collection verbs served on the
// bare-name dispatch chain:
//
//   [$join left right {"on" … "selection" … "type" …}]   §5.1
//   [$distinct xs {"by" $pred "policy" :…}]              §5.2 (graded arm;
//        the 1-ary exact form stays in invoke_builtin)
//   [$group-by xs {"by" $pred "policy" :…}]              §5.2 clustering
//   [$contains seq x] / [$contains seq x $pred]          membership
//   [$sort xs {"by" … "dir" :…}]                         ranking
//   [$validate v vocab] / [$validate v vocab {"by" $pred}]
//
// plus the module's own constructors ([$similar:predicate …],
// [$similar:similarity-to …]) whose prim names are similar-*.
//
// Because a similarity predicate is DATA (stdlib_similar.v), every verb
// here is env-free; only [$sort {"by" <closure>}] needs the env-aware
// hook (similar_stdlib_builtin_env) to apply a user key function.
module code

import cx

const similar_selection_modes = ['greedy-best', 'top-k', 'all-above', 'optimal']
const similar_cluster_policies = ['transitive-closure', 'complete-linkage', 'singletons']
const similar_join_types = ['inner', 'left', 'right', 'full', 'outer', 'semi', 'anti']

// cx-private#1812 section 1 (RULED: GAPS-1; stdlib README §4.1): every
// options map here has a CLOSED key set — a key a verb does not take is
// refused by name (opts_refuse_unknown, stdlib_opts_keys.v), never ignored.
// The graded verbs' options (similar.md §3.1, §5.1, §5.2) refuse under the
// module's verb-options code CXER4901 (§7); the predicate constructor's
// options (§4.1 table) under its malformed-predicate code CXER4900.
const similar_join_opt_keys = ['on', 'type', 'selection', 'k', 'decide', 'as', 'suffix']
const similar_cluster_opt_keys = ['by', 'policy']
const similar_validate_opt_keys = ['by']
const similar_decide_keys = ['match', 'review']
const similar_predicate_opt_keys = ['score', 'decide', 'normalize', 'weights', 'tolerance',
	'ordered', 'resolutions']
const similar_field_cfg_keys = ['weight', 'score']

// ── options-map access ───────────────────────────────────────────────

fn similar_opt_get(opts cx.Node, key string) ?cx.Node {
	if opts.is_map_node() {
		opts_mp := opts.map_node()
		for e in opts_mp.entries() {
			if cx.scalar_value_str_public(e.key_value) == key {
				return e.value
			}
		}
		return none
	}
	if opts.is_element() {
		opts_el := opts.element()
		if opts_el.name == 'map' {
			for it in opts_el.items {
				if it.is_element() && it.element_head().name == key && it.element().items.len > 0 {
					it_el := it.element()
					return it_el.items[0]
				}
			}
			for a in opts_el.attrs {
				if a.name == key {
					return similar_attr_node(a.value)
				}
			}
		}
	}
	return none
}

fn similar_opt_is_empty_map(opts cx.Node) bool {
	if opts.is_map_node() {
		opts_mp := opts.map_node()
		return opts_mp.len() == 0
	}
	if opts.is_element() {
		opts_el := opts.element()
		return (opts_el.name == 'map') && opts_el.items.len == 0
			&& opts_el.attrs.len == 0
	}
	return false
}

fn similar_opt_is_map(opts cx.Node) bool {
	if opts.is_map_node() {
		return true
	}
	if opts.is_element() {
		opts_el := opts.element()
		return opts_el.name == 'map'
	}
	return false
}

fn similar_opt_atom(opts cx.Node, key string, def string) string {
	n := similar_opt_get(opts, key) or { return def }
	if n.is_scalar_node() {
		return cx.scalar_value_str_public(n.scalar_value())
	}
	return def
}

fn similar_opt_int(opts cx.Node, key string, def int) int {
	n := similar_opt_get(opts, key) or { return def }
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_int() {
			return int(v.int_value())
		}
		if v.is_float() {
			return int(v.float_value())
		}
	}
	return def
}

fn similar_opts_err(verb string, msg string) cx.Node {
	return mk_err('cx-err:CXER4901', 'E_SIMILAR_${verb.to_upper().replace('-', '_')}: ${msg}')
}

// similar_verb_pred resolves an option value that must be a similarity
// predicate ("on" / "by"). An absent option yields the default predicate.
fn similar_verb_pred(n cx.Node) !SimilarPredicate {
	return similar_pred_of(n)!
}

// similar_row_field reads a named field off a row for the EXACT verb
// forms — map key, element attribute, or single-valued child element.
fn similar_row_field(row cx.Node, name string) ?cx.Node {
	if row.is_map_node() {
		row_mp := row.map_node()
		for e in row_mp.entries() {
			if cx.scalar_value_str_public(e.key_value) == name {
				return e.value
			}
		}
		return none
	}
	if row.is_element() {
		row_el := row.element()
		if row_el.name == 'map' {
			keys, vals := similar_map_pairs(row)
			for i, k in keys {
				if k == name {
					return vals[i]
				}
			}
			return none
		}
		for a in row_el.attrs {
			if a.name == name {
				return similar_attr_node(a.value)
			}
		}
		for it in row_el.items {
			if it.is_element() && it.element_head().name == name {
				it_el := it.element()
				if it_el.items.len == 1 && it_el.attrs.len == 0 {
					return it_el.items[0]
				}
				return it
			}
		}
	}
	return none
}

// ── §5.1 join — labeled linkage + routing presets ────────────────────

struct SimilarJoinPair {
	li    int
	ri    int
	score f64
	band  string
}

fn similar_join(args []cx.Node) cx.Node {
	// cx-core-code#270: the keep hint eval_call armed for this call (sj_keep_arm), taken once
	kc := g_sj_keep_comp
	g_sj_keep_comp = unsafe { nil }
	if args.len != 3 {
		return similar_opts_err('join', 'expected [\$join left right {…opts}]')
	}
	opts := args[2]
	if !similar_opt_is_map(opts) {
		return similar_opts_err('join', 'third argument must be an options map')
	}
	if e := opts_refuse_unknown_named('[\$join]', 'cx-err:CXER4901', 'E_SIMILAR_JOIN', opts,
		similar_join_opt_keys) {
		return e
	}
	// the join's own `decide:` cuts are {match:, review:} — closed as well,
	// on the exact and the graded path alike.
	if dec0 := similar_opt_get(opts, 'decide') {
		if e := opts_refuse_unknown_named('[\$join] decide', 'cx-err:CXER4901', 'E_SIMILAR_JOIN',
			dec0, similar_decide_keys) {
			return e
		}
	}
	jtype := similar_opt_atom(opts, 'type', 'inner')
	if jtype !in similar_join_types {
		return similar_opts_err('join', 'unknown join type :${jtype} (inner|left|right|full|outer|semi|anti)')
	}
	selection := similar_opt_atom(opts, 'selection', 'greedy-best')
	if selection !in similar_selection_modes {
		return similar_opts_err('join',
			'unknown selection :${selection} (greedy-best|top-k|all-above|optimal)')
	}
	k := similar_opt_int(opts, 'k', 1)
	if selection == 'top-k' && k < 1 {
		return similar_opts_err('join', 'selection :top-k needs k >= 1')
	}
	on := similar_opt_get(opts, 'on') or {
		return similar_opts_err('join',
			'missing "on" — a field name (exact) or a similarity predicate (graded)')
	}
	as_ := similar_opt_atom(opts, 'as', 'labeled')
	if as_ !in ['labeled', 'records'] {
		return similar_opts_err('join', 'unknown as: :${as_} (labeled|records)')
	}
	mut suffix := '_right'
	if sv := similar_opt_get(opts, 'suffix') {
		sm := meta_unwrap(sv)
		if !(sm.is_scalar_node() && sm.scalar_kind() == .string_type) {
			return similar_opts_err('join', 'suffix: must be a string')
		}
		if as_ != 'records' {
			return similar_opts_err('join', 'suffix: names the records of as: :records — give as: :records, or drop suffix:')
		}
		suffix = cx.scalar_value_str_public(sm.scalar_value())
	}
	// the exact form's keys (similar.md §5.1, cx-core-code#164): a field, a list of fields, or
	// {left: K, right: K}; anything else is the graded form's predicate
	lkeys, rkeys, exact := sj_exact_keys(on) or { return similar_opts_err('join', err.msg()) }
	// two shaped record lists joined on one int or string field run the hash kernel of the fused
	// pass (fused_join.v; cx-core-code#161, columnar.md §5.4): the same pairs in the same order,
	// the records read from the columns only for the answer
	// cx-core-code#270: a [?let]-bound :inner or :left join read only by [$count] and [$sum]s of
	// float fields (the hint's sums) is answered from the probe — no match pairs, no column
	if exact && lkeys.len == 1 && lkeys[0] == rkeys[0] && as_ == 'records' && !isnil(kc)
		&& jtype in ['inner', 'left'] {
		if l := sj_sum_probe(args[0], args[1], lkeys[0], jtype == 'left', rkeys, suffix, kc) {
			name := if sj_is_array(args[0]) && sj_is_array(args[1]) {
				arr_marker_name
			} else {
				seq_marker_name
			}
			return cx.mk_shaped_record_list(name, l)
		}
	}
	hashed := if exact && lkeys.len == 1 && lkeys[0] == rkeys[0] {
		sj_exact_hash(args[0], args[1], cx.mk_string(lkeys[0]))
	} else {
		SjHashed{}
	}
	// cx-core-code#164: an :inner, :left, :semi or :anti join answered `as: :records` over the
	// kernel is the two lists' columns gathered at the matches (sj_records_gathered)
	if hashed.ok && as_ == 'records' && jtype in ['inner', 'left', 'semi', 'anti'] {
		if l := sj_records_gathered(hashed, jtype, rkeys, suffix, kc) {
			name := if sj_is_array(args[0]) && sj_is_array(args[1]) {
				arr_marker_name
			} else {
				seq_marker_name
			}
			return cx.mk_shaped_record_list(name, l)
		}
	}
	left := if hashed.ok { []cx.Node{} } else { iterate(args[0]) }
	right := if hashed.ok { []cx.Node{} } else { iterate(args[1]) }
	nl := if hashed.ok { hashed.la.len() } else { left.len }
	nr := if hashed.ok { hashed.lb.len() } else { right.len }
	mut pairs := []SimilarJoinPair{}
	if hashed.ok {
		pairs = hashed.pairs()
	} else if exact {
		// exact equality join on named fields — a pair links when every named field is present on
		// both rows and equal; selection/banding are the GRADED join's knobs (§5.1).
		// Each row's fields are read once (similar_join_pairs.v, cx-core-code#459).
		pairs = sj_exact_pairs(left, right, lkeys, rkeys)
	} else {
		mut p := similar_verb_pred(on) or { return similar_opts_err('join', err.msg()) }
		// banding is an explicit join knob — "decide" overrides the
		// predicate's cuts (a predicate without decide gets the default).
		if dec := similar_opt_get(opts, 'decide') {
			dk, dv := similar_map_pairs(dec)
			p.has_decide = true
			for i, key in dk {
				cut := (similar_scalar_f64(dv[i]) or { continue })
				if key == 'match' {
					p.match_cut = cut
				} else if key == 'review' {
					p.review_cut = cut
				}
			}
		} else if !p.has_decide {
			p.has_decide = true
			p.match_cut = similar_default_match_cut
			p.review_cut = similar_default_review_cut
		}
		// score matrix; below-review-cut pairs are 0 (not linkable).
		mut score := [][]f64{len: left.len, init: []f64{len: right.len}}
		for li, lrow in left {
			for ri, rrow in right {
				scored := similar_score_pair(lrow, rrow, p, '', 0)
				if scored.comparable && scored.score >= p.review_cut {
					score[li][ri] = scored.score
				}
			}
		}
		match selection {
			'all-above' {
				for li in 0 .. left.len {
					for ri in 0 .. right.len {
						if score[li][ri] > 0 {
							pairs << SimilarJoinPair{
								li:    li
								ri:    ri
								score: score[li][ri]
								band:  similar_band(score[li][ri], p)
							}
						}
					}
				}
			}
			'top-k', 'greedy-best' {
				limit := if selection == 'greedy-best' { 1 } else { k }
				for li in 0 .. left.len {
					mut ranked := []SimilarRankedIdx{}
					for ri in 0 .. right.len {
						if score[li][ri] > 0 {
							ranked << SimilarRankedIdx{
								ri:    ri
								score: score[li][ri]
							}
						}
					}
					// stable best-first: higher score wins, ties keep
					// input (column) order — a plain comparator (#1374).
					ranked.sort_with_compare(similar_ranked_idx_cmp)
					n := if ranked.len < limit { ranked.len } else { limit }
					for x in 0 .. n {
						ri := ranked[x].ri
						pairs << SimilarJoinPair{
							li:    li
							ri:    ri
							score: score[li][ri]
							band:  similar_band(score[li][ri], p)
						}
					}
				}
			}
			else {
				// :optimal — globally optimal 1:1 assignment (Hungarian)
				// over the above-cut score matrix (ruling Q3).
				assign := similar_optimal_assignment(score)
				for li, ri in assign {
					if ri >= 0 {
						pairs << SimilarJoinPair{
							li:    li
							ri:    ri
							score: score[li][ri]
							band:  similar_band(score[li][ri], p)
						}
					}
				}
			}
		}
	}
	// label + filter (§5.1: the join TYPE is a filter over one labeled
	// result, not a separate operation).
	mut matched_left := []bool{len: nl}
	mut matched_right := []bool{len: nr}
	mut any_left := []bool{len: nl}
	mut any_right := []bool{len: nr}
	for pr in pairs {
		any_left[pr.li] = true
		any_right[pr.ri] = true
		if pr.band == 'match' {
			matched_left[pr.li] = true
			matched_right[pr.ri] = true
		}
	}
	if jtype in ['semi', 'anti'] {
		mut items := []cx.Node{}
		mut recs := []cx.Node{}
		for li in 0 .. nl {
			if matched_left[li] == (jtype == 'semi') {
				row := sj_row(hashed, left, 0, li)
				recs << row
				items << cx.mk_element(cx.Element{
					name:  if jtype == 'semi' { 'left' } else { 'left-only' }
					items: [row]
				})
			}
		}
		if as_ == 'records' {
			return sort_result_like_two(args[0], args[1], recs)
		}
		return cx.mk_element(cx.Element{
			name:  'join-result'
			attrs: [similar_atom_attr('type', jtype)]
			items: items
		})
	}
	mut recs := []cx.Node{}
	mut items := []cx.Node{}
	for pr in pairs {
		if jtype != 'full' && pr.band != 'match' {
			continue
		}
		if as_ == 'records' {
			recs << sj_merge_record(sj_row(hashed, left, 0, pr.li), sj_row(hashed, right, 1, pr.ri),
				rkeys, suffix)
			continue
		}
		items << cx.mk_element(cx.Element{
			name:  'pair'
			attrs: [
				cx.Attribute{
					name:  'score'
					value: cx.sv_of(pr.score)
				},
				similar_atom_attr('band', pr.band),
			]
			items: [
				cx.mk_element(cx.Element{
					name:  'left'
					items: [sj_row(hashed, left, 0, pr.li)]
				}),
				cx.mk_element(cx.Element{
					name:  'right'
					items: [sj_row(hashed, right, 1, pr.ri)]
				}),
			]
		})
	}
	if jtype in ['left', 'full', 'outer'] {
		for li in 0 .. nl {
			unmatched := if jtype == 'full' { !any_left[li] } else { !matched_left[li] }
			if unmatched && as_ == 'records' {
				recs << sj_row(hashed, left, 0, li)
			} else if unmatched {
				items << cx.mk_element(cx.Element{
					name:  'left-only'
					items: [sj_row(hashed, left, 0, li)]
				})
			}
		}
	}
	if jtype in ['right', 'full', 'outer'] {
		for ri in 0 .. nr {
			unmatched := if jtype == 'full' { !any_right[ri] } else { !matched_right[ri] }
			if unmatched && as_ == 'records' {
				recs << sj_rename_keys(sj_row(hashed, right, 1, ri), rkeys, lkeys)
			} else if unmatched {
				items << cx.mk_element(cx.Element{
					name:  'right-only'
					items: [sj_row(hashed, right, 1, ri)]
				})
			}
		}
	}
	if as_ == 'records' {
		return sort_result_like_two(args[0], args[1], recs)
	}
	return cx.mk_element(cx.Element{
		name:  'join-result'
		attrs: [similar_atom_attr('type', jtype)]
		items: items
	})
}

// sj_exact_keys reads the exact join's `on:` (similar.md §5.1, cx-core-code#164): a field name, a
// list of field names, or {left: K, right: K} with K a field or a list, position by position. The
// bool is false for anything else — the graded form's predicate.
fn sj_exact_keys(on cx.Node) !([]string, []string, bool) {
	m := meta_unwrap(on)
	if m.is_scalar_node() && m.scalar_kind() == .string_type {
		k := cx.scalar_value_str_public(m.scalar_value())
		return [k], [k], true
	}
	if ckey_is_collection(m) {
		ks := sj_key_list(m, 'on:')!
		return ks, ks, true
	}
	if m.is_map_node() {
		l := similar_opt_get(m, 'left') or { return []string{}, []string{}, false }
		r := similar_opt_get(m, 'right') or {
			return error('on: {left:, right:} needs both keys')
		}
		mm := m.map_node()
		if mm.len() != 2 {
			return error('on: {left:, right:} takes only left: and right:')
		}
		lk := sj_key_list(meta_unwrap(l), 'on: left:')!
		rk := sj_key_list(meta_unwrap(r), 'on: right:')!
		if lk.len != rk.len {
			return error('on: left: names ${lk.len} field(s) and right: ${rk.len} — they pair position by position')
		}
		return lk, rk, true
	}
	return []string{}, []string{}, false
}

fn sj_key_list(m cx.Node, what string) ![]string {
	if m.is_scalar_node() && m.scalar_kind() == .string_type {
		return [cx.scalar_value_str_public(m.scalar_value())]
	}
	if !ckey_is_collection(m) {
		return error('${what} must be a field name or a list of field names')
	}
	mut out := []string{}
	for it in iterate(m) {
		im := meta_unwrap(it)
		if !(im.is_scalar_node() && im.scalar_kind() == .string_type) {
			return error('${what} must be a field name or a list of field names, got ${operand_kind_label(im)}')
		}
		out << cx.scalar_value_str_public(im.scalar_value())
	}
	if out.len == 0 {
		return error('${what} names no field')
	}
	return out
}

// sj_merge_record is a pair's record (as: :records): the left record, then the right record's
// fields other than its key fields, a name the left record has taking the suffix.
fn sj_merge_record(lrow cx.Node, rrow cx.Node, rkeys []string, suffix string) cx.Node {
	lents := map_native_entries(meta_unwrap(lrow)) or { return lrow }
	rents := map_native_entries(meta_unwrap(rrow)) or { return lrow }
	mut out := lents.clone()
	for e in rents {
		if e.kind == 'string' && e.image in rkeys {
			continue
		}
		mut name := e.image
		if e.kind == 'string' && lents.any(it.kind == 'string' && it.image == e.image) {
			name = e.image + suffix
		}
		out << MapNativeEntry{
			...e
			image: name
		}
	}
	return map_native_rebuild(out)
}

// sj_rename_keys is a right-only record (as: :records) with its key fields named as the left's.
fn sj_rename_keys(row cx.Node, from []string, to []string) cx.Node {
	ents := map_native_entries(meta_unwrap(row)) or { return row }
	mut out := []MapNativeEntry{cap: ents.len}
	for e in ents {
		i := if e.kind == 'string' { from.index(e.image) } else { -1 }
		out << if i >= 0 {
			MapNativeEntry{
				...e
				image: to[i]
			}
		} else {
			e
		}
	}
	return map_native_rebuild(out)
}

// sort_result_like_two keeps the kind of two tables ([$sort]'s rule over a pair): an array for
// two arrays, else a sequence.
fn sort_result_like_two(a cx.Node, b cx.Node, items []cx.Node) cx.Node {
	if sj_is_array(a) && sj_is_array(b) {
		return arr_native_rebuild(items)
	}
	return fp_mk_seq(items)
}

// sj_is_array reports whether `n` is an array, from its head alone: a shaped record list's or a
// persistent vector's items are never built to ask it (cx-core-code#164: arr_native_items built a
// joined list's records as maps, a 1e6-row csv:rows side ~1 GB, only to read its name).
fn sj_is_array(n cx.Node) bool {
	u := meta_unwrap(n)
	return u.is_array_node() || (u.is_element() && u.element_head().name == arr_marker_name)
}

// ── §5.2 clustering (distinct / group-by) ────────────────────────────

struct SimilarClusters {
	clusters [][]int // member input-indices, first = representative
	cohesion []f64   // mean pairwise score within the cluster
}

fn similar_cluster(items []cx.Node, p SimilarPredicate, policy string) SimilarClusters {
	n := items.len
	// pairwise score matrix (upper triangle).
	mut score := [][]f64{len: n, init: []f64{len: n}}
	for i in 0 .. n {
		score[i][i] = 1.0
		for j in i + 1 .. n {
			s := if policy == 'singletons' {
				if nodes_equal(items[i], items[j]) { 1.0 } else { 0.0 }
			} else {
				scored := similar_score_pair(items[i], items[j], p, '', 0)
				if scored.comparable {
					scored.score
				} else {
					0.0
				}
			}
			score[i][j] = s
			score[j][i] = s
		}
	}
	cut := if policy == 'singletons' { 1.0 } else { p.match_cut }
	mut assign := []int{len: n, init: -1}
	mut clusters := [][]int{}
	match policy {
		'complete-linkage' {
			// agglomerative: repeatedly merge the two clusters whose
			// COMPLETE linkage (min pairwise score) is highest and above
			// the cut; ties break on the smaller first-member index —
			// deterministic for a fixed input sequence.
			for i in 0 .. n {
				clusters << [i]
			}
			for {
				mut best_a := -1
				mut best_b := -1
				mut best_link := -1.0
				for a in 0 .. clusters.len {
					for b in a + 1 .. clusters.len {
						mut link := 2.0
						for i in clusters[a] {
							for j in clusters[b] {
								if score[i][j] < link {
									link = score[i][j]
								}
							}
						}
						if link >= cut && link > best_link {
							best_link = link
							best_a = a
							best_b = b
						}
					}
				}
				if best_a < 0 {
					break
				}
				merged := clusters[best_b]
				clusters[best_a] << merged
				clusters.delete(best_b)
			}
			for mut c in clusters {
				c.sort()
			}
		}
		'singletons' {
			// only exact duplicates collapse.
			for i in 0 .. n {
				if assign[i] >= 0 {
					continue
				}
				mut c := [i]
				assign[i] = clusters.len
				for j in i + 1 .. n {
					if assign[j] < 0 && score[i][j] >= 1.0 {
						assign[j] = clusters.len
						c << j
					}
				}
				clusters << c
			}
		}
		else {
			// :transitive-closure (default) — connected components over
			// match-band pairs; order-independent by construction.
			mut parent := []int{len: n, init: index}
			for i in 0 .. n {
				for j in i + 1 .. n {
					if score[i][j] >= cut {
						mut ri := i
						for parent[ri] != ri {
							ri = parent[ri]
						}
						mut rj := j
						for parent[rj] != rj {
							rj = parent[rj]
						}
						if ri != rj {
							if ri < rj {
								parent[rj] = ri
							} else {
								parent[ri] = rj
							}
						}
					}
				}
			}
			mut root_cluster := map[int]int{}
			for i in 0 .. n {
				mut r := i
				for parent[r] != r {
					r = parent[r]
				}
				if r !in root_cluster {
					root_cluster[r] = clusters.len
					clusters << []int{}
				}
				clusters[root_cluster[r]] << i
			}
		}
	}

	// order clusters by first (lowest) member index; compute cohesion.
	clusters.sort_with_compare(fn (a &[]int, b &[]int) int {
		return (*a)[0] - (*b)[0]
	})
	mut cohesion := []f64{}
	for c in clusters {
		if c.len < 2 {
			cohesion << 1.0
			continue
		}
		mut sum := 0.0
		mut cnt := 0
		for x in 0 .. c.len {
			for y in x + 1 .. c.len {
				sum += score[c[x]][c[y]]
				cnt++
			}
		}
		cohesion << sum / f64(cnt)
	}
	return SimilarClusters{
		clusters: clusters
		cohesion: cohesion
	}
}

fn similar_cluster_args(verb string, args []cx.Node) !(cx.Node, SimilarPredicate, string) {
	if args.len != 2 {
		return error('expected [\$${verb} xs {"by" \$pred "policy" :…}]')
	}
	opts := args[1]
	if !similar_opt_is_map(opts) {
		return error('second argument must be an options map')
	}
	if uk := opts_unknown_key(opts, similar_cluster_opt_keys) {
		return error(opts_unknown_msg('[\$${verb}]', uk, similar_cluster_opt_keys))
	}
	by := similar_opt_get(opts, 'by') or { return error('missing "by" similarity predicate') }
	mut p := similar_verb_pred(by)!
	if !p.has_decide {
		p.has_decide = true
		p.match_cut = similar_default_match_cut
		p.review_cut = similar_default_review_cut
	}
	policy := similar_opt_atom(opts, 'policy', 'transitive-closure')
	if policy !in similar_cluster_policies {
		return error('unknown policy :${policy} (transitive-closure|complete-linkage|singletons)')
	}
	return args[0], p, policy
}

// similar_distinct_graded — clustering, then one representative per
// cluster (the first member in input order).
fn similar_distinct_graded(args []cx.Node) cx.Node {
	xs, p, policy := similar_cluster_args('distinct', args) or {
		return similar_opts_err('distinct', err.msg())
	}
	items := iterate(xs)
	cl := similar_cluster(items, p, policy)
	mut out := []cx.Node{}
	for c in cl.clusters {
		out << items[c[0]]
	}
	return cx.mk_element(cx.Element{
		name:  seq_marker_name
		items: out
	})
}

// similar_group_by_graded — the clusters themselves, each with its
// cohesion (mean pairwise score).
fn similar_group_by_graded(args []cx.Node) cx.Node {
	xs, p, policy := similar_cluster_args('group-by', args) or {
		return similar_opts_err('group-by', err.msg())
	}
	items := iterate(xs)
	cl := similar_cluster(items, p, policy)
	mut out := []cx.Node{}
	for ci, c in cl.clusters {
		mut members := []cx.Node{}
		for i in c {
			members << items[i]
		}
		out << cx.mk_element(cx.Element{
			name:  'cluster'
			attrs: [
				cx.Attribute{
					name:  'cohesion'
					value: cx.sv_of(cl.cohesion[ci])
				},
			]
			items: members
		})
	}
	return cx.mk_element(cx.Element{
		name:  seq_marker_name
		items: out
	})
}

// ── membership ───────────────────────────────────────────────────────

// similar_contains handles the SEQUENCE membership forms of `contains`
// (the string/string form stays in invoke_builtin):
//   [$contains seq x]        → bool (structural equality)
//   [$contains seq x $pred]  → best-match [similar … [best <member>]]
fn similar_contains(args []cx.Node) ?cx.Node {
	if args.len != 2 && args.len != 3 {
		return none
	}
	items := if args[0].is_element() || args[0].is_sequence_node() || args[0].is_array_node() {
		iterate(args[0])
	} else {
		return none
	}
	if args.len == 2 {
		mut found := false
		for it in items {
			if nodes_equal(it, args[1]) {
				found = true
				break
			}
		}
		return cx.mk_bool(found)
	}
	mut p := similar_verb_pred(args[2]) or {
		return mk_err('cx-err:CXER4901', 'E_SIMILAR_CONTAINS: ${err.msg()}')
	}
	if !p.has_decide {
		p.has_decide = true
		p.match_cut = similar_default_match_cut
		p.review_cut = similar_default_review_cut
	}
	mut best := -1
	mut best_score := -1.0
	for i, it in items {
		scored := similar_score_pair(it, args[1], p, '', 0)
		if scored.comparable && scored.score > best_score {
			best_score = scored.score
			best = i
		}
	}
	if best < 0 {
		return similar_report(0.0, p, none)
	}
	rep := similar_report(best_score, p, none)
	if rep.is_element() {
		mut e := *rep.element()
		e.items << cx.mk_element(cx.Element{
			name:  'best'
			items: [items[best]]
		})
		return cx.mk_element(e)
	}
	return rep
}

// ── ranking (sort) ───────────────────────────────────────────────────

struct SimilarSortKey {
mut:
	idx    int
	num    f64
	str    string
	is_num bool
	// a duration key orders by its nanosecond count among durations (DEQ-1)
	is_dur bool
	dur    i64
	// GAPS-1 (cx-private#1809 §25): an array or sequence key orders
	// lexicographically (sort_value_cmp, value_order.v), after every scalar.
	is_coll bool
	node    cx.Node
	absent bool
	// desc rides on the key so the comparator can be a PLAIN function (#1374):
	// a V closure is an mprotect'd code trampoline (vlib/builtin/closure), which
	// wasm32 cannot execute — `[$sort (3, 1, 2)]` in the playground died with
	// `table index is out of bounds`. Every key of one sort carries the same
	// direction; similar_sort_keys sets it.
	desc bool
}

// SimilarRankedIdx is a right-side column index with its score, so the top-k /
// greedy-best ranking can sort with a plain comparator instead of a closure
// over the score matrix (#1374).
struct SimilarRankedIdx {
	ri    int
	score f64
}

// similar_ranked_idx_cmp: higher score first; ties keep input (column) order.
fn similar_ranked_idx_cmp(a &SimilarRankedIdx, b &SimilarRankedIdx) int {
	if a.score > b.score {
		return -1
	}
	if a.score < b.score {
		return 1
	}
	return a.ri - b.ri
}

// similar_sort_key_cmp is the [$sort] ordering as a PLAIN function (#1374):
// absent keys last regardless of direction, numbers before/among strings by
// the numeric-then-string rule, the direction read off the key, ties by input
// index (stable).
fn similar_sort_key_cmp(a &SimilarSortKey, b &SimilarSortKey) int {
	// absent keys sort LAST regardless of direction (stable).
	if a.absent != b.absent {
		return if a.absent { 1 } else { -1 }
	}
	mut c := 0
	if !a.absent {
		if a.is_coll || b.is_coll {
			if a.is_coll && b.is_coll {
				c = sort_value_cmp(a.node, b.node)
			} else {
				c = if a.is_coll { 1 } else { -1 }
			}
		} else if a.is_num && b.is_num {
			// GAPS-1 (cx-private#1815 §1, letter-032): two numbers order by
			// EXACT value (sort_num_value_cmp: int64 against int64, digit
			// images for the exact family, a float's exact binary image
			// against an exact number) — the f64 view left
			// (1000000000000000000, 999999999999999999) in input order.
			mut exact := false
			if an := sort_num_of(a.node) {
				if bn := sort_num_of(b.node) {
					c = sort_num_value_cmp(an, bn)
					exact = true
				}
			}
			if !exact {
				if a.num < b.num {
					c = -1
				} else if a.num > b.num {
					c = 1
				}
			}
		} else if a.is_dur && b.is_dur {
			if a.dur < b.dur {
				c = -1
			} else if a.dur > b.dur {
				c = 1
			}
		} else {
			ka := if a.is_num { a.num.str() } else { a.str }
			kb := if b.is_num { b.num.str() } else { b.str }
			c = ka.compare(kb)
		}
		if a.desc {
			c = -c
		}
	}
	if c != 0 {
		return c
	}
	return a.idx - b.idx // stable — ties keep input order
}

fn similar_sort_key_of(n cx.Node, idx int) SimilarSortKey {
	if is_absence_node(n) {
		return SimilarSortKey{
			idx:    idx
			absent: true
		}
	}
	if oc := order_collection_items(n) {
		if oc.is_arr || oc.items.len > 1 {
			return SimilarSortKey{
				idx:     idx
				is_coll: true
				node:    n
			}
		}
	}
	if num := similar_scalar_f64(n) {
		if n.is_scalar_node()
			&& n.scalar_kind() in [cx.ScalarType.int_type, cx.ScalarType.float_type, cx.ScalarType.decimal_type, cx.ScalarType.bigint_type] {
			return SimilarSortKey{
				idx:    idx
				num:    num
				is_num: true
				node:   n
			}
		}
	}
	// DEQ-1 (cx-core-code#46): a duration key orders by value among durations.
	if ns := atomize_duration_ns(n) {
		return SimilarSortKey{
			idx:    idx
			str:    similar_node_string(n)
			is_dur: true
			dur:    ns
		}
	}
	return SimilarSortKey{
		idx: idx
		str: similar_node_string(n)
	}
}

fn similar_sort_keys(keys []SimilarSortKey, desc bool) []int {
	mut order := keys.clone()
	for i in 0 .. order.len {
		order[i].desc = desc
	}
	order.sort_with_compare(similar_sort_key_cmp)
	mut out := []int{cap: order.len}
	for k in order {
		out << k.idx
	}
	return out
}

// sort_opt_keys: the [$sort] options map's closed key set (similar.md §3.1,
// array.md `sort`; cx-private#1812 gap-172).
const sort_opt_keys = ['by', 'order', 'dir', 'compare']

// sort_opts_not_map_err: [$sort xs desc] — the second argument is not an
// options map (cx-private#1812 gap-173). A core builtin's bad argument is
// cx-err:CXER0100 (code.md §2 reserved range), and the refusal names the
// options [$sort] takes so the writer sees the form to write.
fn sort_opts_not_map_err(opts cx.Node) cx.Node {
	return mk_err('cx-err:CXER0100',
		'[\$sort] the second argument must be an options map, got ${operand_kind_label(opts)} — write [\$sort XS {by: KEY, order: :desc}] or [\$sort XS {compare: FN}] (options by:, compare:, order:, dir:)')
}

// similar_sort_data handles the env-free `sort` forms: no options,
// "by" a field name, or "by" a [similarity-to …] key spec (ranking by
// nearness to a reference — §3.1 sort row; footnote 4 pins that sort
// WITHOUT a reference is meaningless). Closure "by" is handled by the
// env-aware hook.
fn similar_sort_data(args []cx.Node) ?cx.Node {
	if args.len != 1 && args.len != 2 {
		return none
	}
	items := iterate(args[0])
	if args.len == 1 {
		mut keys := []SimilarSortKey{cap: items.len}
		for i, it in items {
			keys << similar_sort_key_of(it, i)
		}
		order := similar_sort_keys(keys, false)
		return sort_result_like(args[0], order.map(items[it]))
	}
	opts := args[1]
	// cx-private#1812 section 2 (gap-173): [$sort] is a CORE collection verb
	// (similar.md §3.1 naming note) — a non-map second argument is refused
	// under the core bad-argument code naming [$sort] and its options, never
	// under the similar module's CXER4901.
	if !similar_opt_is_map(opts) {
		return sort_opts_not_map_err(opts)
	}
	// section 1 (gap-172): the options key set is closed — by:, order:
	// (cx-private#1809 §8), dir: (order:'s older spelling).
	if e := opts_refuse_unknown('[\$sort]', 'cx-err:CXER0100', opts, sort_opt_keys) {
		return e
	}
	if cmpf := similar_opt_get(opts, 'compare') {
		// a compare: function is the env-aware hook's (similar_sort_env);
		// one that is not a function, or sits beside by:, is refused here
		if cmpf.is_element() && cmpf.element_head().name == closure_sentinel_name {
			if _ := similar_opt_get(opts, 'by') {
				return sort_compare_opt_err(opts)
			}
			return none
		}
		return sort_compare_opt_err(opts)
	}
	by := similar_opt_get(opts, 'by') or {
		desc0 := sort_order_desc(opts, false) or { return sort_order_err(opts) }
		mut keys := []SimilarSortKey{cap: items.len}
		for i, it in items {
			keys << similar_sort_key_of(it, i)
		}
		order := similar_sort_keys(keys, desc0)
		return sort_result_like(args[0], order.map(items[it]))
	}
	if by.is_element() && by.element_head().name == 'similarity-to' {
		reference := similar_child(*by.element(), 'reference') or {
			return mk_err('cx-err:CXER4901',
				'E_SIMILAR_SORT: [similarity-to …] key spec is missing its [reference …]')
		}
		if reference.items.len != 1 {
			return mk_err('cx-err:CXER4901',
				'E_SIMILAR_SORT: [similarity-to …] reference must hold exactly one value')
		}
		mut pred_node := cx.mk_element(cx.Element{
			name: ''
		})
		if pe := similar_child(*by.element(), 'predicate') {
			if pe.items.len == 1 {
				pred_node = pe.items[0]
			}
		}
		p := similar_verb_pred(pred_node) or {
			return mk_err('cx-err:CXER4901', 'E_SIMILAR_SORT: ${err.msg()}')
		}
		// nearest first: similarity ranking defaults to DESCENDING.
		desc := sort_order_desc(opts, true) or { return sort_order_err(opts) }
		mut keys := []SimilarSortKey{cap: items.len}
		for i, it in items {
			scored := similar_score_pair(it, reference.items[0], p, '', 0)
			keys << SimilarSortKey{
				idx:    i
				num:    if scored.comparable { scored.score } else { -1.0 }
				is_num: true
			}
		}
		order := similar_sort_keys(keys, desc)
		return sort_result_like(args[0], order.map(items[it]))
	}
	if by.is_scalar_node() && by.scalar_kind() == cx.ScalarType.string_type {
		field := cx.scalar_value_str_public(by.scalar_value())
		desc := sort_order_desc(opts, false) or { return sort_order_err(opts) }
		mut keys := []SimilarSortKey{cap: items.len}
		for i, it in items {
			fv := similar_row_field(it, field) or {
				keys << SimilarSortKey{
					idx:    i
					absent: true
				}
				continue
			}
			keys << similar_sort_key_of(fv, i)
		}
		order := similar_sort_keys(keys, desc)
		return sort_result_like(args[0], order.map(items[it]))
	}
	// a closure "by" is served by the env-aware hook; anything else is
	// an options error.
	if by.is_element() && by.element_head().name == closure_sentinel_name {
		return none
	}
	return mk_err('cx-err:CXER4901',
		'E_SIMILAR_SORT: "by" must be a field name, a [similarity-to …] key spec, or a function')
}

// sort_compare_opt_err: a compare: that is not a function, or beside by:
// (cx-core-code#196) — the core bad-argument code, naming the form.
fn sort_compare_opt_err(opts cx.Node) cx.Node {
	if _ := similar_opt_get(opts, 'by') {
		return mk_err('cx-err:CXER0100',
			'[\$sort] takes one of by: (a key) and compare: (a two-argument function), not both')
	}
	return mk_err('cx-err:CXER0100',
		'[\$sort] compare: must be a two-argument function answering a number — negative when its first argument sorts first, 0 when they tie, positive otherwise')
}

// SortCmpFail carries a compare: function's err (or a non-number answer)
// out of the merge (cx-core-code#196).
struct SortCmpFail {
	Error
	node cx.Node
}

fn (e SortCmpFail) msg() string {
	return 'sort compare failed'
}

fn sort_cmp_err_node(e IError) cx.Node {
	if e is SortCmpFail {
		return e.node
	}
	return mk_err('cx-err:CXER0100', e.msg())
}

// sort_by_compare orders the items by a user comparison (cx-core-code#196;
// Python's functools.cmp_to_key): fn(a, b) answers a number, negative when a
// sorts first, zero for a tie. A stable merge sort: ties keep input order;
// order: :desc reverses the comparison. The function's err is the answer;
// an answer that is not a number refuses CXER0100.
fn sort_by_compare(items []cx.Node, cmpf cx.Node, desc bool, mut env MatchEnv) ![]int {
	n := items.len
	mut idx := []int{len: n, init: index}
	mut tmp := []int{len: n}
	mut width := 1
	for width < n {
		mut lo := 0
		for lo < n {
			mid := if lo + width < n { lo + width } else { n }
			hi := if lo + 2 * width < n { lo + 2 * width } else { n }
			mut i := lo
			mut j := mid
			mut k := lo
			for i < mid && j < hi {
				r := apply_fn_value(cmpf, [items[idx[j]], items[idx[i]]], mut env)!
				if is_err_value(r) {
					return SortCmpFail{
						node: r
					}
				}
				f := similar_scalar_f64(r) or {
					return SortCmpFail{
						node: mk_err('cx-err:CXER0100', '[\$sort] compare: answered ${operand_kind_label(r)} — it must answer a number: negative when its first argument sorts first, 0 when they tie, positive otherwise')
					}
				}
				if !r.is_scalar_node() || r.scalar_kind() == cx.ScalarType.string_type {
					return SortCmpFail{
						node: mk_err('cx-err:CXER0100', '[\$sort] compare: answered ${operand_kind_label(r)} — it must answer a number: negative when its first argument sorts first, 0 when they tie, positive otherwise')
					}
				}
				// take the right-hand item first only when it sorts strictly
				// before the left (stable)
				before := if desc { f > 0 } else { f < 0 }
				if before {
					tmp[k] = idx[j]
					j++
				} else {
					tmp[k] = idx[i]
					i++
				}
				k++
			}
			for i < mid {
				tmp[k] = idx[i]
				i++
				k++
			}
			for j < hi {
				tmp[k] = idx[j]
				j++
				k++
			}
			lo += 2 * width
		}
		for q in 0 .. n {
			idx[q] = tmp[q]
		}
		width *= 2
	}
	return idx
}

// similar_sort_env applies a user key FUNCTION per item (the closure
// "by" form) — the one similarity verb that needs the environment.
fn similar_sort_env(args []cx.Node, mut env MatchEnv) ?cx.Node {
	if args.len != 2 {
		return none
	}
	opts := args[1]
	if !similar_opt_is_map(opts) {
		return none
	}
	// an unknown key is refused by similar_sort_data (the data path answers
	// it whatever `by:` holds); the closure path never runs with one.
	if _ := opts_unknown_key(opts, sort_opt_keys) {
		return none
	}
	if cmpf := similar_opt_get(opts, 'compare') {
		if _ := similar_opt_get(opts, 'by') {
			return none
		}
		if !(cmpf.is_element() && cmpf.element_head().name == closure_sentinel_name) {
			return none
		}
		items := iterate(args[0])
		desc := sort_order_desc(opts, false) or { return sort_order_err(opts) }
		order := sort_by_compare(items, cmpf, desc, mut env) or { return sort_cmp_err_node(err) }
		return sort_result_like(args[0], order.map(items[it]))
	}
	by := similar_opt_get(opts, 'by') or { return none }
	if !(by.is_element() && by.element_head().name == closure_sentinel_name) {
		return none
	}
	items := iterate(args[0])
	desc := sort_order_desc(opts, false) or { return sort_order_err(opts) }
	mut keys := []SimilarSortKey{cap: items.len}
	for i, it in items {
		kv := apply_fn_value(by, [it], mut env) or {
			return mk_err('cx-err:CXER4901', 'E_SIMILAR_SORT: key function failed on item ${i}')
		}
		if kv.is_element() && kv.element_head().name == 'err' {
			return kv
		}
		// a [similar …] report as key ranks by its score.
		if kv.is_element() && kv.element_head().name == similar_report_name {
			keys << SimilarSortKey{
				idx:    i
				num:    similar_report_score(kv)
				is_num: true
			}
			continue
		}
		keys << similar_sort_key_of(kv, i)
	}
	order := similar_sort_keys(keys, desc)
	return sort_result_like(args[0], order.map(items[it]))
}

// ── validate against a controlled vocabulary ─────────────────────────

// [$validate v vocab] → [ok v] | [invalid [violation …]]
// [$validate v vocab {"by" $pred}] → [similar … [nearest <allowed>]]
fn similar_validate(args []cx.Node) ?cx.Node {
	if args.len != 2 && args.len != 3 {
		return none
	}
	vocab := iterate(args[1])
	if args.len == 2 {
		for m in vocab {
			if nodes_equal(m, args[0]) {
				return cx.mk_element(cx.Element{
					name:  'ok'
					items: [args[0]]
				})
			}
		}
		return cx.mk_element(cx.Element{
			name:  'invalid'
			items: [
				cx.mk_element(cx.Element{
					name:  'violation'
					attrs: [
						cx.Attribute{
							name:  'code'
							value: cx.sv_of('not-in-vocabulary')
						},
						cx.Attribute{
							name:  'got'
							value: cx.sv_of(similar_node_string(args[0]))
						},
						cx.Attribute{
							name:  'message'
							value: cx.sv_of('value is not one of the ${vocab.len} allowed values')
						},
					]
				}),
			]
		})
	}
	opts := args[2]
	if !similar_opt_is_map(opts) {
		return mk_err('cx-err:CXER4901',
			'E_SIMILAR_VALIDATE: third argument must be an options map')
	}
	if e := opts_refuse_unknown_named('[\$validate]', 'cx-err:CXER4901', 'E_SIMILAR_VALIDATE',
		opts, similar_validate_opt_keys) {
		return e
	}
	by := similar_opt_get(opts, 'by') or {
		return mk_err('cx-err:CXER4901', 'E_SIMILAR_VALIDATE: missing "by" similarity predicate')
	}
	mut p := similar_verb_pred(by) or {
		return mk_err('cx-err:CXER4901', 'E_SIMILAR_VALIDATE: ${err.msg()}')
	}
	if !p.has_decide {
		p.has_decide = true
		p.match_cut = similar_default_match_cut
		p.review_cut = similar_default_review_cut
	}
	mut best := -1
	mut best_score := -1.0
	for i, m in vocab {
		scored := similar_score_pair(args[0], m, p, '', 0)
		if scored.comparable && scored.score > best_score {
			best_score = scored.score
			best = i
		}
	}
	if best < 0 {
		return similar_report(0.0, p, none)
	}
	rep := similar_report(best_score, p, none)
	if rep.is_element() {
		mut e := *rep.element()
		e.items << cx.mk_element(cx.Element{
			name:  'nearest'
			items: [vocab[best]]
		})
		return cx.mk_element(e)
	}
	return rep
}

// ── constructors (the module's own surface) ──────────────────────────

// similar_predicate_ctor builds the canonical [similar-predicate …]
// element from an options map, then VALIDATES it through the same
// parser every consumer uses — an unbuildable predicate is a
// CXER4900 err value at construction time, not at first use.
fn similar_predicate_ctor(opts cx.Node) cx.Node {
	if !similar_opt_is_map(opts) && !is_absence_node(opts) {
		return mk_err('cx-err:CXER4900', 'E_SIMILAR_PREDICATE: expected an options map')
	}
	if e := opts_refuse_unknown_named('[\$similar:predicate]', 'cx-err:CXER4900', 'E_SIMILAR_PREDICATE',
		opts, similar_predicate_opt_keys) {
		return e
	}
	mut attrs := []cx.Attribute{}
	mut children := []cx.Node{}
	if sc := similar_opt_get(opts, 'score') {
		attrs << similar_atom_attr('score', similar_node_string(sc))
	}
	if tol := similar_opt_get(opts, 'tolerance') {
		if tol.is_scalar_node() && tol.scalar_kind() == cx.ScalarType.duration_type {
			s := cx.scalar_value_str_public(tol.scalar_value())
			ns := duration_to_ns(s) or {
				return mk_err('cx-err:CXER4900',
					'E_SIMILAR_PREDICATE: unreadable duration tolerance "${s}"')
			}
			attrs << cx.Attribute{
				name:  'tolerance-ns'
				value: cx.sv_of(ns)
			}
		} else if num := similar_scalar_f64(tol) {
			attrs << cx.Attribute{
				name:  'tolerance'
				value: cx.sv_of(num)
			}
		} else {
			return mk_err('cx-err:CXER4900',
				'E_SIMILAR_PREDICATE: tolerance must be a number or duration')
		}
	}
	if ord := similar_opt_get(opts, 'ordered') {
		attrs << cx.Attribute{
			name:  'ordered'
			value: cx.sv_of(similar_node_string(ord) == 'true')
		}
	}
	if dec := similar_opt_get(opts, 'decide') {
		keys, vals := similar_map_pairs(dec)
		mut dattrs := []cx.Attribute{}
		for i, key in keys {
			if key !in ['match', 'review'] {
				return mk_err('cx-err:CXER4900',
					'E_SIMILAR_PREDICATE: decide cuts are {match: …, review: …}, got "${key}"')
			}
			num := similar_scalar_f64(vals[i]) or {
				return mk_err('cx-err:CXER4900',
					'E_SIMILAR_PREDICATE: decide cut "${key}" must be a number')
			}
			dattrs << cx.Attribute{
				name:  key
				value: cx.sv_of(num)
			}
		}
		children << cx.mk_element(cx.Element{
			name:  'decide'
			attrs: dattrs
		})
	}
	if nrm := similar_opt_get(opts, 'normalize') {
		keys, vals := similar_map_pairs(nrm)
		mut nattrs := []cx.Attribute{}
		for i, key in keys {
			if key !in ['fold-case', 'trim', 'stem', 'stopwords'] {
				return mk_err('cx-err:CXER4900',
					'E_SIMILAR_PREDICATE: unknown normalizer "${key}" (fold-case|trim|stem|stopwords)')
			}
			nattrs << cx.Attribute{
				name:  key
				value: cx.sv_of(similar_node_string(vals[i]) == 'true')
			}
		}
		children << cx.mk_element(cx.Element{
			name:  'normalize'
			attrs: nattrs
		})
	}
	if wts := similar_opt_get(opts, 'weights') {
		keys, vals := similar_map_pairs(wts)
		mut fields := []cx.Node{}
		for i, key in keys {
			mut fattrs := []cx.Attribute{}
			fattrs << cx.Attribute{
				name:  'name'
				value: cx.sv_of(key)
			}
			if num := similar_scalar_f64(vals[i]) {
				fattrs << cx.Attribute{
					name:  'weight'
					value: cx.sv_of(num)
				}
			} else if similar_opt_is_map(vals[i]) {
				if e := opts_refuse_unknown_named('[\$similar:predicate] weights field "${key}"',
					'cx-err:CXER4900', 'E_SIMILAR_PREDICATE', vals[i], similar_field_cfg_keys) {
					return e
				}
				if w := similar_opt_get(vals[i], 'weight') {
					wn := similar_scalar_f64(w) or {
						return mk_err('cx-err:CXER4900',
							'E_SIMILAR_PREDICATE: field "${key}" weight must be a number')
					}
					fattrs << cx.Attribute{
						name:  'weight'
						value: cx.sv_of(wn)
					}
				}
				if fsc := similar_opt_get(vals[i], 'score') {
					fattrs << similar_atom_attr('score', similar_node_string(fsc))
				}
			} else {
				return mk_err('cx-err:CXER4900',
					'E_SIMILAR_PREDICATE: field "${key}" config must be a weight or a {weight, score} map')
			}
			fields << cx.mk_element(cx.Element{
				name:  'field'
				attrs: fattrs
			})
		}
		children << cx.mk_element(cx.Element{
			name:  'weights'
			items: fields
		})
	}
	if res := similar_opt_get(opts, 'resolutions') {
		mut rs := []cx.Node{}
		for it in iterate(res) {
			if it.is_element() && it.element_head().name == 'resolution' {
				rs << it
			} else {
				return mk_err('cx-err:CXER4900',
					'E_SIMILAR_PREDICATE: resolutions must be [resolution verdict=… [left …] [right …]] elements')
			}
		}
		children << cx.mk_element(cx.Element{
			name:  'resolutions'
			items: rs
		})
	}
	pred := cx.Element{
		name:  similar_pred_element_name
		attrs: attrs
		items: children
	}
	similar_pred_of(cx.mk_element(pred)) or { return mk_err('cx-err:CXER4900', err.msg()) }
	return cx.mk_element(pred)
}

// similar_similarity_to builds the [similarity-to …] key spec consumed
// by [$sort {"by" …}] (§3.1 sort row).
fn similar_similarity_to(args []cx.Node) cx.Node {
	if args.len != 1 && args.len != 2 {
		return similar_opts_err('similarity-to',
			'expected [\$similar:similarity-to x] or [\$similar:similarity-to x \$pred]')
	}
	mut items := []cx.Node{}
	items << cx.mk_element(cx.Element{
		name:  'reference'
		items: [args[0]]
	})
	// an absent / empty-map / absence predicate means the default one
	// (the bundle def's optional-param default is `{}`).
	if args.len == 2 && !is_absence_node(args[1]) && !similar_opt_is_empty_map(args[1]) {
		// validate eagerly — a bad predicate fails at construction.
		similar_pred_of(args[1]) or { return mk_err('cx-err:CXER4900', err.msg()) }
		items << cx.mk_element(cx.Element{
			name:  'predicate'
			items: [args[1]]
		})
	}
	return cx.mk_element(cx.Element{
		name:  'similarity-to'
		items: items
	})
}

// ── dispatch ─────────────────────────────────────────────────────────

fn similar_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'similar-predicate' {
			if args.len == 0 {
				return similar_predicate_ctor(cx.mk_empty_map())
			}
			if args.len != 1 {
				return similar_opts_err('predicate', 'expected [\$similar:predicate {…opts}]')
			}
			return similar_predicate_ctor(args[0])
		}
		'similar-similarity-to' {
			return similar_similarity_to(args)
		}
		'similar-band-of' {
			// band as a true atom (:match / :review / :no-match); a
			// band-less report (no decide policy) → absence.
			if args.len != 1 {
				return similar_opts_err('band-of', 'expected [\$similar:band-of report]')
			}
			r := args[0]
			if r.is_element() && r.element_head().name == similar_report_name {
				band := similar_report_band(*r.element())
				if band == '' {
					return similar_absence()
				}
				return cx.mk_scalar(.atom_type, cx.sv_string(band))
			}
			return similar_opts_err('band-of', 'expected a [similar …] report')
		}
		'similar-score' {
			// direct scorer access — raw score, no banding (§4.2).
			if args.len != 3 {
				return similar_opts_err('score', 'expected [\$similar:score :scorer a b]')
			}
			scorer := similar_node_string(args[0])
			if scorer !in similar_scorer_names {
				return mk_err('cx-err:CXER4900', 'E_SIMILAR_PREDICATE: unknown scorer :${scorer}')
			}
			mut p := similar_pred_default()
			p.has_decide = false
			p.scorer = scorer
			scored := similar_score_pair(args[1], args[2], p, '', 0)
			if !scored.comparable {
				return similar_absence()
			}
			return ft_float(scored.score)
		}
		'join' {
			return similar_join(args)
		}
		'distinct' {
			// 2-ary graded form only — the exact 1-ary form is the core
			// builtin and never reaches this chain.
			if args.len == 2 && similar_opt_is_map(args[1]) {
				return similar_distinct_graded(args)
			}
			return none
		}
		'group-by' {
			if args.len == 2 && similar_opt_is_map(args[1]) {
				return similar_group_by_graded(args)
			}
			return none
		}
		'contains' {
			return similar_contains(args)
		}
		'sort' {
			return similar_sort_data(args)
		}
		'validate' {
			return similar_validate(args)
		}
		else {
			return none
		}
	}
}

fn similar_stdlib_builtin_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	if name == 'sort' {
		return similar_sort_env(args, mut env)
	}
	return none
}

// sort_order_desc reads the sort direction of a `[$sort]` / `array:sort`
// options map (GAPS-1, cx-private#1809 §8): `order:` — the documented key —
// or its older spelling `dir:`, each `:asc` or `:desc` (an atom, or the same
// word as a string). Neither present → `def`. none for any other value, or
// for `order:` and `dir:` that disagree — the caller refuses CXER4901 rather
// than sorting ascending silently.
fn sort_order_desc(opts cx.Node, def bool) ?bool {
	mut seen := false
	mut desc := def
	for key in ['order', 'dir'] {
		v := similar_opt_get(opts, key) or { continue }
		if !v.is_scalar_node() {
			return none
		}
		word := cx.scalar_value_str_public(v.scalar_value())
		if word != 'desc' && word != 'asc' {
			return none
		}
		d := word == 'desc'
		if seen && d != desc {
			return none
		}
		seen = true
		desc = d
	}
	return desc
}

fn sort_order_err(opts cx.Node) cx.Node {
	mut got := ''
	for key in ['order', 'dir'] {
		if v := similar_opt_get(opts, key) {
			got += ' ${key}: ${render_node(v)}'
		}
	}
	// cx-private#1812 gap-173 with #1809 §8 (REFUTE-1 on the union): a bad
	// order: is [$sort]'s OWN argument fault — the core code, never the
	// similar module's CXER4901.
	return mk_err('cx-err:CXER0100',
		'[\$sort] order: must be :asc or :desc (got${got}); dir: is its older spelling and must agree')
}

// sort_result_like boxes a sort's answer in the kind it was given (GAPS-1,
// cx-private#1809 §15): an array in, an array out; anything else (a sequence,
// an iterator, a node-set, a single value) answers a sequence as before.
fn sort_result_like(src cx.Node, items []cx.Node) cx.Node {
	if _ := arr_native_items(src) {
		return arr_native_rebuild(items)
	}
	return cx.mk_element(cx.Element{
		name:  seq_marker_name
		items: items
	})
}
