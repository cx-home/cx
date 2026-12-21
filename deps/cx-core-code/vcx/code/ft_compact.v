module code

import cx
import math

// ft_compact.v — ft.md §6a, the compact Index (cx-platform-store#63, #64): the
// same Index — the same answers to every search, the same statistics, the same
// maintenance — held as term numbers in byte buffers instead of one record of
// strings and maps per document. A store keeps its stored full-text index in
// this form (store.md §6.9), so the daemon's text index is in proportion to the
// tokens it holds, not to a map per document.
//
//   the dictionary   term -> its number (1-based; 0 is an elided slot, ft.md §2)
//   the postings     per term number, the ascending places of the documents
//                    holding it in their default stream, as varint deltas
//                    (removed places stay in them; a search skips them)
//   the records      per place, one run of varints in `heap`: its own id (or
//                    none), its slot stream as term numbers, and each field as
//                    the run of the slot stream it equals (start + 1, length)
//                    or, when it is no such run, its own slot stream
//
// A search reads the postings for its candidates (ft.md §6) and each admitted
// document's slot stream from its record; positions are slot indexes, so a
// phrase is adjacency and a proximity a window over the one stream.

@[heap]
struct FtCompact {
mut:
	dict  map[string]int
	terms []string // number -> term (terms[0] = '')
	post  [][]u8   // number -> the postings' varint deltas
	plast []int    // number -> the last place in its postings (-1 none)
	heap  []u8     // the records of the hot places (ncold and after)
	at    []int    // place -> its record's offset in its records (a segment's, or heap)
	// ft.md §6a Segments: the places before `ncold` live in sealed segments —
	// their records and their postings as one immutable byte image each, which
	// a store keeps in a file and maps (read in place, never copied to the heap)
	segs  []FtCSeg
	ncold int
}

// FtCSeg is one sealed segment read in place: places first .. first+n-1,
// their records, and per term (ascending numbers) its postings block.
struct FtCSeg {
mut:
	first   int
	n       int
	rec     []u8
	dir_num []int
	dir_off []int
	dir_len []int
	data    []u8
}

// ft_build_compact_index answers an empty compact Index with `opts`' pipeline
// (ft.md §6a); documents join it by ft_index_add.
pub fn ft_build_compact_index(opts FtBuildOpts) cx.Node {
	mut idx := &FtIndex{
		df:             map[string]int{}
		language:       opts.language
		case_sensitive: opts.case_sensitive
		stemmer:        opts.stemmer
		stopwords_mode: opts.stopwords_mode
		stopwords_set:  opts.stopwords_set.clone()
		min_token_len:  opts.min_token_len
		fields:         opts.fields.clone()
		fields_auto:    opts.fields_auto
		compact:        &FtCompact{
			terms: ['']
			post:  [[]u8{}]
			plast: [-1]
		}
	}
	for fname in opts.fields {
		idx.field_set[fname] = true
		idx.explicit[fname] = true
	}
	return ft_index_element(ft_register(idx))
}

// ft_index_is_compact answers whether an Index is held in the compact form.
pub fn ft_index_is_compact(idx_node cx.Node) bool {
	idx := ft_index_of(idx_node) or { return false }
	return !isnil(idx.compact)
}

fn ftc_uv(mut e []u8, v u64) {
	mut x := v
	for x >= 0x80 {
		e << u8(x & 0x7f) | 0x80
		x >>= 7
	}
	e << u8(x)
}

// FtcRd reads varints from a position in a byte buffer
struct FtcRd {
mut:
	at int
}

@[direct_array_access; inline]
fn (mut r FtcRd) next(b []u8) int {
	mut v := u64(0)
	mut sh := u32(0)
	for {
		c := b[r.at]
		r.at++
		v |= u64(c & 0x7f) << sh
		if c & 0x80 == 0 {
			return int(v)
		}
		sh += 7
	}
	return int(v)
}

fn (mut c FtCompact) num(t string) int {
	if n := c.dict[t] {
		return n
	}
	n := c.terms.len
	c.dict[t] = n
	c.terms << t
	c.post << []u8{}
	c.plast << -1
	return n
}

// ftc_find answers the number of `t`, -1 when no document ever held it.
fn (c &FtCompact) find(t string) int {
	p := unsafe { &int(c.dict.value_ptr(t)) }
	return if isnil(p) { -1 } else { *p }
}

// FtCDoc is one place's record read back: its slot stream as term numbers and
// each field's stream (a run of it, or its own run of `ex`).
struct FtCDoc {
mut:
	src    []u8 // the records it was read from (its id's bytes are there)
	own_id bool
	id_at  int
	id_len int
	slots  []int
	fno    []int  // field numbers (1-based into idx.fields)
	fstart []int  // the run's start in slots, or in ex when fown
	flen   []int
	fown   []bool
	ex     []int
	length int // the document's tokens (its non-elided slots)
}

fn (mut r FtCDoc) reset() {
	r.slots.clear()
	r.fno.clear()
	r.fstart.clear()
	r.flen.clear()
	r.fown.clear()
	r.ex.clear()
	r.length = 0
	r.own_id = false
}

@[direct_array_access]
fn (c &FtCompact) read(place int, mut r FtCDoc) {
	r.reset()
	mut rd := FtcRd{
		at: c.at[place]
	}
	h := c.records_of(place)
	r.src = h
	_ = rd.next(h) // the length, counted again below
	idl := rd.next(h)
	if idl > 0 {
		r.own_id = true
		r.id_at = rd.at
		r.id_len = idl - 1
		rd.at += idl - 1
	}
	n := rd.next(h)
	for _ in 0 .. n {
		v := rd.next(h)
		r.slots << v
		if v != 0 {
			r.length++
		}
	}
	nf := rd.next(h)
	for _ in 0 .. nf {
		r.fno << rd.next(h)
		run := rd.next(h)
		ln := rd.next(h)
		if run > 0 {
			r.fstart << run - 1
			r.flen << ln
			r.fown << false
		} else {
			r.fstart << r.ex.len
			r.flen << ln
			r.fown << true
			for _ in 0 .. ln {
				r.ex << rd.next(h)
			}
		}
	}
}

// records_of answers the records image holding place `di`: its segment's, or
// the hot heap
fn (c &FtCompact) records_of(di int) []u8 {
	if di >= c.ncold {
		return c.heap
	}
	return c.segs[c.seg_of(di)].rec
}

fn (c &FtCompact) seg_of(di int) int {
	mut lo := 0
	mut hi := c.segs.len - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if c.segs[mid].first <= di {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return lo
}

// rec_bytes answers place `di`'s record bytes
fn (c &FtCompact) rec_bytes(di int) []u8 {
	h := c.records_of(di)
	last := if di >= c.ncold { c.at.len } else { c.segs[c.seg_of(di)].first + c.segs[c.seg_of(di)].n }
	end := if di + 1 < last { c.at[di + 1] } else { h.len }
	return h[c.at[di]..end]
}

// stream answers a field's slot stream ('' = the default stream); empty when
// the document holds no such field.
fn (r &FtCDoc) stream(fno int) []int {
	if fno == 0 {
		return r.slots
	}
	for i, f in r.fno {
		if f == fno {
			if r.fown[i] {
				return r.ex[r.fstart[i]..r.fstart[i] + r.flen[i]]
			}
			return r.slots[r.fstart[i]..r.fstart[i] + r.flen[i]]
		}
	}
	return []int{}
}

fn (c &FtCompact) id_text(r &FtCDoc) string {
	return r.src[r.id_at..r.id_at + r.id_len].bytestr()
}

// post_add appends place `di` to the postings of each term of its slot
// stream: the place (a delta), the term's count, then its slot positions (the
// first absolute, the rest deltas). Answers the distinct terms, in
// first-occurrence order.
fn (mut c FtCompact) post_add(di int, nums []int) []int {
	// one pass numbers each distinct term in first-occurrence order, parking
	// its order (-2 - k) in plast while the place is added (no place before
	// `di` reads it), a second counts its slots, a third lays the slots out
	// grouped by term: four flat arrays, where a map of a list per term was a
	// third of a compact append's allocation (cx-platform-store#60)
	mut order := []int{cap: nums.len}
	mut last := []int{cap: nums.len}
	for n in nums {
		if n == 0 {
			continue
		}
		p := c.plast[n]
		if p <= -2 {
			continue
		}
		last << p
		c.plast[n] = -2 - order.len
		order << n
	}
	mut at := []int{len: order.len + 1}
	for n in nums {
		if n != 0 {
			at[-2 - c.plast[n] + 1]++
		}
	}
	for k in 0 .. order.len {
		at[k + 1] += at[k]
	}
	mut ps := []int{len: at[order.len]}
	mut fill := at.clone()
	for i, n in nums {
		if n != 0 {
			k := -2 - c.plast[n]
			ps[fill[k]] = i
			fill[k]++
		}
	}
	for k, n in order {
		l := last[k]
		ftc_uv(mut c.post[n], u64(if l < 0 { di } else { di - l }))
		ftc_uv(mut c.post[n], u64(at[k + 1] - at[k]))
		mut prev := 0
		for j in at[k] .. at[k + 1] {
			p := ps[j]
			ftc_uv(mut c.post[n], u64(if j == at[k] { p } else { p - prev }))
			prev = p
		}
		c.plast[n] = di
	}
	return order
}

// ftc_append adds a built document at the end (doc_append's statistics, the
// compact record and postings).
fn (mut idx FtIndex) ftc_append(fdoc FtDoc) {
	mut c := idx.compact
	di := c.at.len
	c.at << c.heap.len
	mut nums := []int{cap: fdoc.slots.len}
	mut length := 0
	for t in fdoc.slots {
		n := if t.len == 0 { 0 } else { c.num(t) }
		nums << n
		if n != 0 {
			length++
		}
	}
	ftc_uv(mut c.heap, u64(length))
	if fdoc.own_id {
		ftc_uv(mut c.heap, u64(fdoc.id.len + 1))
		c.heap << fdoc.id.bytes()
	} else {
		ftc_uv(mut c.heap, 0)
	}
	ftc_uv(mut c.heap, u64(nums.len))
	for n in nums {
		ftc_uv(mut c.heap, u64(n))
	}
	for t in c.post_add(di, nums) {
		idx.df[c.terms[t]]++
	}
	// the fields in the document's order (fdoc.field_slots is filled in it)
	ftc_uv(mut c.heap, u64(fdoc.field_slots.len))
	mut from := 0
	for fname, fslots in fdoc.field_slots {
		idx.doc_field_note(fname)
		idx.field_docs[fname]++
		ftc_uv(mut c.heap, u64(ftc_field_no(idx.fields, fname)))
		start := ft_slots_run(fdoc.slots, fslots, from)
		if start >= 0 {
			ftc_uv(mut c.heap, u64(start + 1))
			ftc_uv(mut c.heap, u64(fslots.len))
			from = start + fslots.len
			continue
		}
		ftc_uv(mut c.heap, 0)
		ftc_uv(mut c.heap, u64(fslots.len))
		for t in fslots {
			ftc_uv(mut c.heap, u64(if t.len == 0 { 0 } else { c.num(t) }))
		}
	}
	idx.total_len += length
	idx.ftc_place_live()
}

// ftc_field_no answers a field's number (its place in the Index's field list
// + 1), 0 for none — a scan of the few fields, no map built an append
fn ftc_field_no(fields []string, fname string) int {
	for i, f in fields {
		if f == fname {
			return i + 1
		}
	}
	return 0
}

// ftc_place_live appends a live place's dead flag and Fenwick node (doc_append).
fn (mut idx FtIndex) ftc_place_live() {
	di := idx.dead.len
	idx.dead << false
	idx.dead_bit << 0
	i := di + 1
	lb := i & -i
	mut cnt := 0
	mut j := i - 1
	for j > i - lb {
		cnt += idx.dead_bit[j - 1]
		j -= j & -j
	}
	idx.dead_bit[di] = cnt
	idx.live++
	idx.term_count = idx.df.len
}

// ftc_remove removes place `di` (ft_index_remove): it leaves the statistics
// and every search; its record and postings stay, dead.
fn (mut idx FtIndex) ftc_remove(di int) bool {
	if di < 0 || di >= idx.dead.len || idx.dead[di] {
		return false
	}
	idx.dead[di] = true
	mut i := di + 1
	for i <= idx.dead_bit.len {
		idx.dead_bit[i - 1]++
		i += i & -i
	}
	idx.live--
	c := idx.compact
	mut r := FtCDoc{}
	c.read(di, mut r)
	mut seen := map[int]bool{}
	for n in r.slots {
		if n == 0 || n in seen {
			continue
		}
		seen[n] = true
		t := c.terms[n]
		k := idx.df[t] - 1
		if k <= 0 {
			idx.df.delete(t)
		} else {
			idx.df[t] = k
		}
	}
	for f in r.fno {
		if f > 0 && f <= idx.fields.len {
			idx.field_docs[idx.fields[f - 1]]--
		}
	}
	idx.total_len -= r.length
	idx.term_count = idx.df.len
	return true
}

fn (idx &FtIndex) ftc_doc_id(di int, r &FtCDoc) string {
	if r.own_id {
		return idx.compact.id_text(r)
	}
	return 'd${di - idx.dead_before(di) + 1}'
}

// ftc_doc_id_of answers place `di`'s id (doc_id_of).
fn (idx &FtIndex) ftc_doc_id_of(di int) string {
	mut r := FtCDoc{}
	idx.compact.read(di, mut r)
	return idx.ftc_doc_id(di, r)
}

// ftc_size answers ft-index-stats' size-bytes: the bytes of the live
// documents' tokens.
fn (idx &FtIndex) ftc_size() int {
	c := idx.compact
	mut r := FtCDoc{}
	mut size := 0
	for di in 0 .. c.at.len {
		if idx.dead[di] {
			continue
		}
		c.read(di, mut r)
		for n in r.slots {
			if n != 0 {
				size += c.terms[n].len
			}
		}
	}
	return size
}

// ── search over the compact form ──────────────────────────────────────

// FtCNode is a query node with its terms read as term numbers once a search
// (-1: a term no document holds).
struct FtCNode {
mut:
	kind     FtQueryKind
	nums     []int
	offs     []int
	field    int // 0 the default stream; -1 a field no document holds
	fname    string
	slop     int
	near_n   int
	ordered  bool
	children []FtCNode
}

fn (idx &FtIndex) ftc_resolve(nodes []FtQueryNode, p FtPipeline) []FtCNode {
	c := idx.compact
	mut out := []FtCNode{cap: nodes.len}
	for node in nodes {
		mut n := FtCNode{
			kind:    node.kind
			slop:    node.slop
			near_n:  node.near_n
			ordered: node.ordered
			fname:   node.field
		}
		match node.kind {
			.keyword {
				for t in ft_keyword_terms(node, p) {
					n.nums << c.find(t)
				}
			}
			.phrase {
				terms, offs := ft_phrase_terms(node, p)
				for t in terms {
					n.nums << c.find(t)
				}
				n.offs = offs.clone()
			}
			.field {
				n.field = -1
				for i, f in idx.fields {
					if f == node.field {
						n.field = i + 1
						break
					}
				}
			}
			else {}
		}
		if node.children.len > 0 {
			n.children = idx.ftc_resolve(node.children, p)
		}
		out << n
	}
	return out
}

// the documents holding term number `n` in their default stream (ft.md §6:
// a superset of those holding it in any field)
fn (c &FtCompact) docs_of(n int, mut cache map[int][]int) []int {
	if n <= 0 {
		return []int{}
	}
	if d := cache[n] {
		return d
	}
	mut out := []int{}
	for sg in c.segs {
		// the term's block in the segment (its numbers ascend)
		mut lo := 0
		mut hi := sg.dir_num.len - 1
		for lo <= hi {
			mid := (lo + hi) / 2
			if sg.dir_num[mid] == n {
				ftc_postings_into(sg.data[sg.dir_off[mid]..sg.dir_off[mid] + sg.dir_len[mid]], mut out)
				break
			} else if sg.dir_num[mid] < n {
				lo = mid + 1
			} else {
				hi = mid - 1
			}
		}
	}
	if n < c.post.len {
		ftc_postings_into(c.post[n], mut out)
	}
	cache[n] = out
	return out
}

// ftc_postings_into appends a postings block's places (its first absolute,
// the rest deltas)
fn ftc_postings_into(b []u8, mut out []int) {
	mut rd := FtcRd{}
	mut di := 0
	mut first := true
	for rd.at < b.len {
		v := rd.next(b)
		di = if first { v } else { di + v }
		first = false
		out << di
		cnt := rd.next(b)
		for _ in 0 .. cnt {
			rd.next(b)
		}
	}
}

// ftc_node_cands mirrors ft_node_cands over the compact postings.
fn (c &FtCompact) ftc_node_cands(node FtCNode, mut cache map[int][]int) FtCand {
	match node.kind {
		.keyword {
			mut cd := FtCand{}
			for n in node.nums {
				cd = ft_cand_or(cd, FtCand{ docs: c.docs_of(n, mut cache) })
			}
			return cd
		}
		.phrase {
			if node.nums.len == 0 {
				return FtCand{}
			}
			mut cd := FtCand{
				all: true
			}
			for n in node.nums {
				cd = ft_cand_and(cd, FtCand{ docs: c.docs_of(n, mut cache) })
			}
			return cd
		}
		.near {
			mut cd := FtCand{
				all: true
			}
			for op in node.children {
				cd = ft_cand_and(cd, c.ftc_node_cands(op, mut cache))
			}
			return cd
		}
		.field {
			return c.ftc_node_cands(node.children[0], mut cache)
		}
		.group {
			return c.ftc_clause_cands(node.children, mut cache)
		}
		else {
			return FtCand{
				all: true
			}
		}
	}
}

fn (c &FtCompact) ftc_clause_cands(clauses []FtCNode, mut cache map[int][]int) FtCand {
	mut cd := FtCand{}
	mut have := false
	mut pending_or := false
	for node in clauses {
		if node.kind == .and_op {
			pending_or = false
			continue
		}
		if node.kind == .or_op {
			pending_or = true
			continue
		}
		nc := c.ftc_node_cands(node, mut cache)
		if !have {
			cd = nc
			have = true
		} else if pending_or {
			cd = ft_cand_or(cd, nc)
		} else {
			cd = ft_cand_and(cd, nc)
		}
		pending_or = false
	}
	return cd
}

// ftc_phrase_hits is ft_phrase_hits_slots over term numbers.
@[direct_array_access]
fn ftc_phrase_hits(slots []int, nums []int, offs []int, slop int) int {
	if nums.len == 0 || slots.len == 0 {
		return 0
	}
	mut hits := 0
	for d0 in 0 .. slots.len {
		if slots[d0] != nums[0] {
			continue
		}
		mut prev := d0
		mut ok := true
		for j in 1 .. nums.len {
			want := d0 + offs[j] - offs[0]
			mut found := -1
			mut d := if want - slop > prev + 1 { want - slop } else { prev + 1 }
			for d <= want + slop && d < slots.len {
				if slots[d] == nums[j] {
					found = d
					break
				}
				d++
			}
			if found < 0 {
				ok = false
				break
			}
			prev = found
		}
		if ok {
			hits++
		}
	}
	return hits
}

// ftc_near_positions is ft_near_positions over term numbers.
fn ftc_near_positions(slots []int, op FtCNode) [][]int {
	mut out := [][]int{}
	match op.kind {
		.keyword {
			mut positions := []int{}
			for n in op.nums {
				for i, s in slots {
					if s == n {
						positions << i
					}
				}
			}
			positions.sort()
			out << positions
		}
		.phrase {
			mut anchors := []int{}
			for s in 0 .. slots.len {
				mut ok := op.nums.len > 0
				for j, n in op.nums {
					want := s + op.offs[j]
					if want >= slots.len || slots[want] != n {
						ok = false
						break
					}
				}
				if ok {
					anchors << s
				}
			}
			out << anchors
		}
		else {}
	}
	return out
}

fn ftc_near_matches(slots []int, ops []FtCNode, n int, ordered bool) bool {
	mut lists := [][]int{}
	for op in ops {
		ls := ftc_near_positions(slots, op)
		if ls.len == 0 || ls[0].len == 0 {
			return false
		}
		lists << ls[0]
	}
	if ordered {
		return ft_near_ordered_span(lists) <= n
	}
	return ft_min_span(lists) <= n
}

// ftc_eval_node mirrors ft_eval_node: (matched, hits, the unindexed field).
fn ftc_eval_node(r &FtCDoc, node FtCNode, field int, fields_avail map[string]bool) (bool, int, string) {
	match node.kind {
		.keyword {
			if node.nums.len == 0 {
				return false, 0, ''
			}
			toks := r.stream(field)
			mut hits := 0
			for n in node.nums {
				if n <= 0 {
					continue
				}
				for s in toks {
					if s == n {
						hits++
					}
				}
			}
			return hits > 0, hits, ''
		}
		.phrase {
			if node.nums.len == 0 {
				return false, 0, ''
			}
			hits := ftc_phrase_hits(r.stream(field), node.nums, node.offs, node.slop)
			return hits > 0, hits, ''
		}
		.near {
			m := ftc_near_matches(r.stream(field), node.children, node.near_n, node.ordered)
			return m, if m { 1 } else { 0 }, ''
		}
		.field {
			if node.fname !in fields_avail {
				return false, 0, node.fname
			}
			return ftc_eval_node(r, node.children[0], node.field, fields_avail)
		}
		.negation {
			m, _, ferr := ftc_eval_node(r, node.children[0], field, fields_avail)
			if ferr != '' {
				return false, 0, ferr
			}
			return !m, 0, ''
		}
		.group {
			return ftc_eval_clause_list(r, node.children, field, fields_avail)
		}
		else {
			return false, 0, ''
		}
	}
}

fn ftc_eval_clause_list(r &FtCDoc, clauses []FtCNode, field int, fields_avail map[string]bool) (bool, int, string) {
	if clauses.len == 0 {
		return false, 0, ''
	}
	mut result := true
	mut have_result := false
	mut pending_or := false
	mut total_hits := 0
	for node in clauses {
		if node.kind == .and_op {
			pending_or = false
			continue
		}
		if node.kind == .or_op {
			pending_or = true
			continue
		}
		m, hits, ferr := ftc_eval_node(r, node, field, fields_avail)
		if ferr != '' {
			return false, 0, ferr
		}
		total_hits += hits
		if !have_result {
			result = m
			have_result = true
		} else if pending_or {
			result = result || m
		} else {
			result = result && m
		}
		pending_or = false
	}
	return result, total_hits, ''
}

// FtCScore is one scoring term read once a search: its number and the
// document frequency the score reads (ft_score_on).
struct FtCScore {
	num int
	df  int
}

// ftc_score is ft_score_on over a record: the same terms in the same order,
// the same arithmetic.
@[direct_array_access]
fn ftc_score(r &FtCDoc, sts []FtCScore, mode string, live int, total_len int) f64 {
	if r.length == 0 {
		return 0.0
	}
	n := f64(live)
	mut score := 0.0
	k1 := 1.2
	b := 0.75
	avg_dl := if live > 0 { f64(total_len) / n } else { 1.0 }
	for st in sts {
		df := st.df
		if df == 0 {
			continue
		}
		mut tf_count := 0
		if st.num > 0 {
			for s in r.slots {
				if s == st.num {
					tf_count++
				}
			}
		}
		if tf_count == 0 {
			continue
		}
		if mode == 'bm25' {
			idf := math.log((n - f64(df) + 0.5) / (f64(df) + 0.5) + 1.0)
			tf := f64(tf_count)
			denom := tf + k1 * (1.0 - b + b * f64(r.length) / avg_dl)
			score += idf * (tf * (k1 + 1.0)) / denom
		} else {
			tf := f64(tf_count) / f64(r.length)
			idf := math.log(n / f64(df))
			eff_idf := if idf <= 0.0 { 1e-9 } else { idf }
			score += tf * eff_idf
		}
	}
	return score
}

// ftc_matched mirrors ft_matched over the compact form; the records of the
// matching places come back too, read once.
fn (idx &FtIndex) ftc_matched(query cx.Node, count_hits bool) ([]int, []int, []string, []FtCNode, cx.Node) {
	mut clauses, qerr := ft_query_from_element(query)
	if qerr != '' {
		return []int{}, []int{}, []string{}, []FtCNode{}, mk_err('cx-err:CXER1205', 'E_FT_QUERY_SHAPE: ${qerr}')
	}
	if clauses.len == 0 {
		return []int{}, []int{}, []string{}, []FtCNode{}, cx.mk_null()
	}
	p := ft_pipeline_for_search(idx)
	ft_prepare_terms(mut clauses, p)
	fields_avail := idx.fields_avail()
	mut pos_terms := []string{}
	ft_collect_positive_terms(clauses, p, mut pos_terms)
	if idx.live > 0 {
		ferr0 := ft_unindexed_field(clauses, fields_avail)
		if ferr0 != '' {
			return []int{}, []int{}, []string{}, []FtCNode{}, mk_err('cx-err:CXER1202', 'E_FT_FIELD_NOT_INDEXED: field "${ferr0}" not in index')
		}
	}
	c := idx.compact
	cn := idx.ftc_resolve(clauses, p)
	mut cache := map[int][]int{}
	cand := c.ftc_clause_cands(cn, mut cache)
	if !count_hits && clauses.len == 1 && clauses[0].kind == .keyword && !cand.all {
		mut lone := []int{cap: cand.docs.len}
		for di in cand.docs {
			if !idx.dead[di] {
				lone << di
			}
		}
		return lone, []int{}, pos_terms, cn, cx.mk_null()
	}
	visit := if cand.all { []int{len: c.at.len, init: index} } else { cand.docs }
	mut places := []int{}
	mut hit_counts := []int{}
	mut r := FtCDoc{}
	for di in visit {
		if idx.dead[di] {
			continue
		}
		c.read(di, mut r)
		matched, hits, ferr := ftc_eval_clause_list(r, cn, 0, fields_avail)
		if ferr != '' {
			return []int{}, []int{}, []string{}, []FtCNode{}, mk_err('cx-err:CXER1202', 'E_FT_FIELD_NOT_INDEXED: field "${ferr}" not in index')
		}
		if matched {
			places << di
			hit_counts << hits
		}
	}
	return places, hit_counts, pos_terms, cn, cx.mk_null()
}

// FtCMatch is a matching place with its score and hit count, and where its
// own id sits in the records (the result is built without reading it again).
struct FtCMatch {
	di     int
	score  f64
	hits   int
	own_id bool
	id_at  int
	id_len int
}

// id_bytes answers a match's own id where it sits in its place's records
fn (c &FtCompact) id_bytes(m &FtCMatch) []u8 {
	return c.records_of(m.di)[m.id_at..m.id_at + m.id_len]
}

// ftc_search_impl is ft_search_impl over the compact form: the same results,
// scores, hit counts, order and cut. Each candidate's record is read once —
// evaluated, scored and its id kept in the one pass.
fn (idx &FtIndex) ftc_search_impl(query cx.Node, opts FtSearchOpts) cx.Node {
	rows, err := idx.ftc_search_rows(query, opts)
	if is_err_value(err) {
		return err
	}
	mut out := []cx.Node{cap: rows.len}
	for row in rows {
		out << ft_result_node(row.id, row.score, row.matches, if opts.doc_index {
			row.place
		} else {
			-1
		})
	}
	return ft_seq(out)
}

// FtRow is one result row of a search: what its result element names
pub struct FtRow {
pub:
	id      string
	score   f64
	matches int
	place   int // the document's place (doc-index=)
}

// ft_search_rows answers a search's result rows without building their
// elements (a reader that carries them in its own form — the store wire's
// packed rows); none for an Index that is not the compact form.
pub fn ft_search_rows(idx_node cx.Node, query cx.Node, opts FtSearchOpts) ?([]FtRow, cx.Node) {
	idx := ft_index_of(idx_node) or { return none }
	if isnil(idx.compact) {
		return none
	}
	rows, err := idx.ftc_search_rows(query, opts)
	return rows, err
}

// ftc_search_cut is a search's matches in order and the cut (offset, count)
fn (idx &FtIndex) ftc_search_cut(query cx.Node, opts FtSearchOpts) ([]FtCMatch, int, int, cx.Node) {
	mut clauses, qerr := ft_query_from_element(query)
	if qerr != '' {
		return []FtCMatch{}, 0, 0, mk_err('cx-err:CXER1205', 'E_FT_QUERY_SHAPE: ${qerr}')
	}
	if clauses.len == 0 {
		return []FtCMatch{}, 0, 0, cx.mk_null()
	}
	p := ft_pipeline_for_search(idx)
	ft_prepare_terms(mut clauses, p)
	fields_avail := idx.fields_avail()
	mut pos_terms := []string{}
	ft_collect_positive_terms(clauses, p, mut pos_terms)
	if idx.live > 0 {
		ferr0 := ft_unindexed_field(clauses, fields_avail)
		if ferr0 != '' {
			return []FtCMatch{}, 0, 0, mk_err('cx-err:CXER1202', 'E_FT_FIELD_NOT_INDEXED: field "${ferr0}" not in index')
		}
	}
	c := idx.compact
	cn := idx.ftc_resolve(clauses, p)
	mut cache := map[int][]int{}
	cand := c.ftc_clause_cands(cn, mut cache)
	live := if isnil(opts.stats) { idx.live } else { opts.stats.live }
	total_len := if isnil(opts.stats) { idx.total_len } else { opts.stats.total_len }
	mut sts := []FtCScore{cap: pos_terms.len}
	for t in pos_terms {
		dfp := if isnil(opts.stats) {
			unsafe { &int(idx.df.value_ptr(t)) }
		} else {
			unsafe { &int(opts.stats.df.value_ptr(t)) }
		}
		sts << FtCScore{
			num: c.find(t)
			df:  if isnil(dfp) { 0 } else { *dfp }
		}
	}
	boost := opts.proximity_boost > 0 && pos_terms.len >= 2
	mut lists := [][]int{len: pos_terms.len}
	nvisit := if cand.all { c.at.len } else { cand.docs.len }
	mut matches := []FtCMatch{cap: nvisit}
	if !ftc_has_field(cn) {
		// the positional path: positions from the postings, the length and
		// the id from the record's header
		mut qn := []int{}
		ftc_collect_nums(cn, mut qn)
		for st in sts {
			if st.num > 0 && st.num !in qn {
				qn << st.num
			}
		}
		mut curs := []FtcCur{cap: qn.len}
		for n in qn {
			curs << c.cursor(n)
		}
		mut v := FtcPView{
			qn:   qn
			qpos: [][]int{len: qn.len}
		}
		mut blists := [][]int{len: sts.len}
		for vi in 0 .. nvisit {
			di := if cand.all { vi } else { cand.docs[vi] }
			if idx.dead[di] {
				continue
			}
			for qi in 0 .. qn.len {
				curs[qi].seek(di, mut v.qpos[qi])
			}
			matched, hits := ftp_eval_clause_list(v, cn)
			if !matched {
				continue
			}
			length, own, id_at, id_len, _ := c.head(di)
			mut sc := ftp_score(v, length, sts, opts.scoring, live, total_len)
			if boost {
				mut all_present := true
				for ti, st in sts {
					blists[ti] = v.pos(st.num)
					if blists[ti].len == 0 {
						all_present = false
						break
					}
				}
				if all_present {
					span := ft_min_span(blists)
					if span > 0 && span < (1 << 29) {
						sc *= 1.0 + opts.proximity_boost / f64(span)
					} else if span == 0 {
						sc *= 1.0 + opts.proximity_boost
					}
				}
			}
			if sc < opts.min_score {
				continue
			}
			matches << FtCMatch{
				di:     di
				score:  sc
				hits:   hits
				own_id: own
				id_at:  id_at
				id_len: id_len
			}
		}
	}
	mut r := FtCDoc{}
	nrec := if ftc_has_field(cn) { nvisit } else { 0 }
	for vi in 0 .. nrec {
		di := if cand.all { vi } else { cand.docs[vi] }
		if idx.dead[di] {
			continue
		}
		c.read(di, mut r)
		matched, hits, ferr := ftc_eval_clause_list(r, cn, 0, fields_avail)
		if ferr != '' {
			return []FtCMatch{}, 0, 0, mk_err('cx-err:CXER1202', 'E_FT_FIELD_NOT_INDEXED: field "${ferr}" not in index')
		}
		if !matched {
			continue
		}
		mut sc := ftc_score(r, sts, opts.scoring, live, total_len)
		if boost {
			mut all_present := true
			for ti, st in sts {
				lists[ti].clear()
				if st.num > 0 {
					for i, sl in r.slots {
						if sl == st.num {
							lists[ti] << i
						}
					}
				}
				if lists[ti].len == 0 {
					all_present = false
					break
				}
			}
			if all_present {
				span := ft_min_span(lists)
				if span > 0 && span < (1 << 29) {
					sc *= 1.0 + opts.proximity_boost / f64(span)
				} else if span == 0 {
					sc *= 1.0 + opts.proximity_boost
				}
			}
		}
		if sc < opts.min_score {
			continue
		}
		matches << FtCMatch{
			di:     di
			score:  sc
			hits:   hits
			own_id: r.own_id
			id_at:  r.id_at
			id_len: r.id_len
		}
	}
	matches.sort_with_compare(fn (a &FtCMatch, b &FtCMatch) int {
		if a.score > b.score {
			return -1
		}
		if a.score < b.score {
			return 1
		}
		return a.di - b.di
	})
	start := if opts.offset < 0 { 0 } else { opts.offset }
	mut n := matches.len - start
	if n < 0 {
		n = 0
	}
	if opts.limit >= 0 && n > opts.limit {
		n = opts.limit
	}
	return matches, start, n, cx.mk_null()
}

fn (idx &FtIndex) ftc_search_rows(query cx.Node, opts FtSearchOpts) ([]FtRow, cx.Node) {
	matches, start, n, err := idx.ftc_search_cut(query, opts)
	if is_err_value(err) {
		return []FtRow{}, err
	}
	mut out := []FtRow{cap: n}
	for k in start .. start + n {
		m := matches[k]
		out << FtRow{
			id:      if m.own_id { idx.compact.id_bytes(m).bytestr() } else { 'd${m.di - idx.dead_before(m.di) + 1}' }
			score:   m.score
			matches: m.hits
			place:   m.di
		}
	}
	return out, cx.mk_null()
}

// ── the compact form as bytes (ft.md §6a) ─────────────────────────────

const ftc_codec_magic = 'CXFT3'

// ftc_encode: the header ft_index_encode writes (options, fields), then the
// dictionary, then each place — 1 for a removed one, else 0 and its record.
// The postings are derived on decode.
fn (idx &FtIndex) ftc_encode() []u8 {
	c := idx.compact
	mut h := FtEnc{}
	h.buf << ftc_codec_magic.bytes()
	h.text(idx.language)
	h.uv(if idx.case_sensitive { u64(1) } else { u64(0) })
	h.text(idx.stemmer)
	h.text(idx.stopwords_mode)
	h.uv(u64(idx.stopwords_set.len))
	for w, _ in idx.stopwords_set {
		h.text(w)
	}
	h.uv(u64(idx.min_token_len))
	h.uv(if idx.fields_auto { u64(1) } else { u64(0) })
	h.uv(u64(idx.fields.len))
	for f in idx.fields {
		h.text(f)
		h.uv(if f in idx.explicit { u64(1) } else { u64(0) })
	}
	h.uv(u64(c.terms.len - 1))
	for t in c.terms[1..] {
		h.text(t)
	}
	h.uv(u64(c.at.len))
	for di in 0 .. c.at.len {
		if idx.dead[di] {
			h.uv(1)
			continue
		}
		rb := c.rec_bytes(di)
		h.uv(0)
		h.uv(u64(rb.len))
		h.buf << rb
	}
	return h.buf
}

fn ftc_decode(bytes []u8) !cx.Node {
	mut d := FtDec{
		buf: bytes
		at:  ftc_codec_magic.len
	}
	mut o := FtBuildOpts{}
	o.language = d.text()!
	o.case_sensitive = d.uv()! == 1
	o.stemmer = d.text()!
	o.stopwords_mode = d.text()!
	nsw := d.int()!
	for _ in 0 .. nsw {
		o.stopwords_set[d.text()!] = true
	}
	o.min_token_len = d.int()!
	o.fields_auto = d.uv()! == 1
	nf := d.int()!
	mut fields := []string{}
	mut explicit := []string{}
	for _ in 0 .. nf {
		f := d.text()!
		fields << f
		if d.uv()! == 1 {
			explicit << f
		}
	}
	o.fields = explicit
	node := ft_build_compact_index(o)
	mut idx := ft_index_of(node) or { return error('ft index bytes: no index') }
	for f in fields {
		if f !in idx.field_set {
			idx.field_set[f] = true
			idx.fields << f
		}
	}
	// the explicit fields first in the options, the discovered order kept:
	// the stored field list is the order to keep
	idx.fields = fields.clone()
	mut c := idx.compact
	nt := d.int()!
	for _ in 0 .. nt {
		c.num(d.text()!)
	}
	np := d.int()!
	mut dead := []int{}
	mut r := FtCDoc{}
	for di in 0 .. np {
		flag := d.uv()!
		c.at << c.heap.len
		if flag == 1 {
			// a removed place: an empty record (the record header's four zero varints)
			c.heap << [u8(0), 0, 0, 0] // length, no id, no slots, no fields
			idx.ftc_place_live()
			dead << di
			continue
		}
		ln := d.int()!
		if ln > bytes.len - d.at {
			return error('ft index bytes: a record past the end')
		}
		c.heap << bytes[d.at..d.at + ln]
		d.at += ln
		c.read(di, mut r)
		for n in r.slots {
			if n >= c.terms.len {
				return error('ft index bytes: term ${n} past the dictionary')
			}
		}
		for t in c.post_add(di, r.slots) {
			idx.df[c.terms[t]]++
		}
		for f in r.fno {
			if f < 1 || f > idx.fields.len {
				return error('ft index bytes: field ${f} past the field list')
			}
			idx.field_docs[idx.fields[f - 1]]++
		}
		idx.total_len += r.length
		idx.ftc_place_live()
	}
	if d.at != bytes.len {
		return error('ft index bytes: ${bytes.len - d.at} trailing bytes')
	}
	// a removed place: live, then removed (its empty record leaves nothing)
	for di in dead {
		idx.ftc_remove(di)
	}
	idx.term_count = idx.df.len
	return node
}

// ── the result rows, for a reader that carries them in its own form ────

// ft_result_node is one result element exactly as a search builds it
// (`[result doc-id= score= matches=]`, and `doc-index=` when `doc_index` >= 0).
pub fn ft_result_node(doc_id string, score f64, matches int, doc_index int) cx.Node {
	r := ft_result_element(doc_id, score, matches)
	if doc_index < 0 {
		return r
	}
	mut el := *r.element()
	el.attrs << cx.Attribute{
		name:  'doc-index'
		value: cx.sv_of(i64(doc_index))
	}
	return cx.mk_element(el)
}

// ft_result_seq is the result sequence a search answers over `items`.
pub fn ft_result_seq(items []cx.Node) cx.Node {
	return ft_seq(items)
}

// ── segments (ft.md §6a Segments) ─────────────────────────────────────

const ftc_seg_magic = 'CXFS1'

// ft_compact_hot_segment answers the hot places (those after the last sealed
// segment) as one segment image: the first place and the count, each place's
// record offset, the records, then per term (ascending numbers) its postings
// block over those places. none when there is no hot place or no compact Index.
pub fn ft_compact_hot_segment(idx_node cx.Node) ?[]u8 {
	idx := ft_index_of(idx_node) or { return none }
	if isnil(idx.compact) {
		return none
	}
	c := idx.compact
	n := c.at.len - c.ncold
	if n <= 0 {
		return none
	}
	mut e := []u8{cap: c.heap.len + 64}
	e << ftc_seg_magic.bytes()
	ftc_uv(mut e, u64(c.ncold))
	ftc_uv(mut e, u64(n))
	for di in c.ncold .. c.at.len {
		ftc_uv(mut e, u64(c.at[di]))
	}
	ftc_uv(mut e, u64(c.heap.len))
	e << c.heap
	mut nums := []int{}
	for t in 1 .. c.post.len {
		if c.post[t].len > 0 {
			nums << t
		}
	}
	ftc_uv(mut e, u64(nums.len))
	for t in nums {
		ftc_uv(mut e, u64(t))
		ftc_uv(mut e, u64(c.post[t].len))
	}
	for t in nums {
		e << c.post[t]
	}
	return e
}

// ftc_seg_read reads a segment image's header in place: the segment (its
// slices are views of `img`) and the places' record offsets
fn ftc_seg_read(img []u8) !(FtCSeg, []int) {
	if img.len < ftc_seg_magic.len || img[..ftc_seg_magic.len].bytestr() != ftc_seg_magic {
		return error('ft segment: not a segment image')
	}
	mut d := FtDec{
		buf: img
		at:  ftc_seg_magic.len
	}
	first := d.int()!
	n := d.int()!
	if n < 0 || n > img.len {
		return error('ft segment: bad count')
	}
	mut offs := []int{cap: n}
	for _ in 0 .. n {
		offs << d.int()!
	}
	rl := d.int()!
	if rl < 0 || rl > img.len - d.at {
		return error('ft segment: records past the end')
	}
	rec := img[d.at..d.at + rl]
	d.at += rl
	nt := d.int()!
	mut sg := FtCSeg{
		first: first
		n:     n
		rec:   rec
	}
	mut off := 0
	for _ in 0 .. nt {
		sg.dir_num << d.int()!
		ln := d.int()!
		sg.dir_off << off
		sg.dir_len << ln
		off += ln
	}
	if off != img.len - d.at {
		return error('ft segment: postings do not fill it')
	}
	sg.data = img[d.at..]
	for o in offs {
		if o < 0 || o >= rec.len + 1 {
			return error('ft segment: a record offset past the records')
		}
	}
	return sg, offs
}

// ft_compact_attach takes `img` — the image ft_compact_hot_segment answered,
// now held where it stays (a store maps its file) — as the sealed segment of
// the hot places: the heap's records and postings for them are dropped and
// every read of those places reads `img` in place.
pub fn ft_compact_attach(idx_node cx.Node, img []u8) ! {
	mut idx := ft_index_of(idx_node) or { return error('ft segment: no Index') }
	if isnil(idx.compact) {
		return error('ft segment: not a compact Index')
	}
	mut c := idx.compact
	sg, offs := ftc_seg_read(img)!
	if sg.first != c.ncold || sg.n != c.at.len - c.ncold || sg.rec.len != c.heap.len {
		return error('ft segment: not the hot places')
	}
	for i, o in offs {
		if c.at[sg.first + i] != o {
			return error('ft segment: record offsets differ')
		}
	}
	c.segs << sg
	c.ncold += sg.n
	c.heap = []u8{}
	for t in 0 .. c.post.len {
		c.post[t] = []u8{}
		c.plast[t] = -1
	}
}

// ft_compact_segments answers how many sealed segments and how many hot places
pub fn ft_compact_segments(idx_node cx.Node) (int, int) {
	idx := ft_index_of(idx_node) or { return 0, 0 }
	if isnil(idx.compact) {
		return 0, 0
	}
	return idx.compact.segs.len, idx.compact.at.len - idx.compact.ncold
}

const ftc_manifest_magic = 'CXFT4'

// ft_compact_manifest is the Index without its sealed segments' contents: the
// options and fields (as ft_index_encode), the dictionary, the places and the
// segments' place ranges, the removed places, the statistics (live, total
// length, each term's document frequency, each field's documents) and the hot
// places' records. With the segment images it reads back (ft_compact_open).
pub fn ft_compact_manifest(idx_node cx.Node) ?[]u8 {
	idx := ft_index_of(idx_node) or { return none }
	if isnil(idx.compact) {
		return none
	}
	c := idx.compact
	mut h := FtEnc{}
	h.buf << ftc_manifest_magic.bytes()
	h.text(idx.language)
	h.uv(if idx.case_sensitive { u64(1) } else { u64(0) })
	h.text(idx.stemmer)
	h.text(idx.stopwords_mode)
	h.uv(u64(idx.stopwords_set.len))
	for w, _ in idx.stopwords_set {
		h.text(w)
	}
	h.uv(u64(idx.min_token_len))
	h.uv(if idx.fields_auto { u64(1) } else { u64(0) })
	h.uv(u64(idx.fields.len))
	for f in idx.fields {
		h.text(f)
		h.uv(if f in idx.explicit { u64(1) } else { u64(0) })
		h.uv(u64(idx.field_docs[f] or { 0 }))
	}
	h.uv(u64(c.terms.len - 1))
	for t in c.terms[1..] {
		h.text(t)
		h.uv(u64(idx.df[t] or { 0 }))
	}
	h.uv(u64(c.at.len))
	h.uv(u64(idx.live))
	h.uv(u64(idx.total_len))
	h.uv(u64(c.segs.len))
	for sg in c.segs {
		h.uv(u64(sg.first))
		h.uv(u64(sg.n))
	}
	mut dead := []int{}
	for di, dd in idx.dead {
		if dd {
			dead << di
		}
	}
	h.uv(u64(dead.len))
	mut prev := 0
	for di in dead {
		h.uv(u64(di - prev))
		prev = di
	}
	for di in c.ncold .. c.at.len {
		rb := c.rec_bytes(di)
		h.uv(u64(rb.len))
		h.buf << rb
	}
	return h.buf
}

// ft_compact_open reads a manifest back over its segment images (held where
// they stay — mapped), in order: the Index as it was.
pub fn ft_compact_open(man []u8, imgs [][]u8) !cx.Node {
	if man.len < ftc_manifest_magic.len || man[..ftc_manifest_magic.len].bytestr() != ftc_manifest_magic {
		return error('ft manifest: not a manifest')
	}
	mut d := FtDec{
		buf: man
		at:  ftc_manifest_magic.len
	}
	mut o := FtBuildOpts{}
	o.language = d.text()!
	o.case_sensitive = d.uv()! == 1
	o.stemmer = d.text()!
	o.stopwords_mode = d.text()!
	nsw := d.int()!
	for _ in 0 .. nsw {
		o.stopwords_set[d.text()!] = true
	}
	o.min_token_len = d.int()!
	o.fields_auto = d.uv()! == 1
	nf := d.int()!
	mut fields := []string{}
	mut explicit := []string{}
	mut fdocs := []int{}
	for _ in 0 .. nf {
		f := d.text()!
		fields << f
		if d.uv()! == 1 {
			explicit << f
		}
		fdocs << d.int()!
	}
	o.fields = explicit
	node := ft_build_compact_index(o)
	mut idx := ft_index_of(node) or { return error('ft manifest: no index') }
	for f in fields {
		idx.field_set[f] = true
	}
	idx.fields = fields.clone()
	mut c := idx.compact
	nt := d.int()!
	mut dfs := []int{cap: nt}
	for _ in 0 .. nt {
		c.num(d.text()!)
		dfs << d.int()!
	}
	np := d.int()!
	live := d.int()!
	total_len := d.int()!
	ns := d.int()!
	if ns != imgs.len {
		return error('ft manifest: ${ns} segments, ${imgs.len} images')
	}
	for k in 0 .. ns {
		first := d.int()!
		n := d.int()!
		sg, offs := ftc_seg_read(imgs[k])!
		if sg.first != first || sg.n != n || first != c.at.len {
			return error('ft manifest: segment ${k} is not places ${first}+${n}')
		}
		c.at << offs
		c.segs << sg
		c.ncold += n
		for _ in 0 .. n {
			idx.ftc_place_live()
		}
	}
	ndead := d.int()!
	mut dead := []int{cap: ndead}
	mut prev := 0
	for _ in 0 .. ndead {
		prev += d.int()!
		dead << prev
	}
	// the hot places' records, their postings derived
	for di in c.ncold .. np {
		ln := d.int()!
		if ln < 0 || ln > man.len - d.at {
			return error('ft manifest: a record past the end')
		}
		c.at << c.heap.len
		c.heap << man[d.at..d.at + ln]
		d.at += ln
		mut r := FtCDoc{}
		c.read(di, mut r)
		for n in r.slots {
			if n >= c.terms.len {
				return error('ft manifest: term ${n} past the dictionary')
			}
		}
		c.post_add(di, r.slots)
		idx.ftc_place_live()
	}
	if d.at != man.len {
		return error('ft manifest: ${man.len - d.at} trailing bytes')
	}
	for di in dead {
		if di < 0 || di >= idx.dead.len || idx.dead[di] {
			return error('ft manifest: bad removed place ${di}')
		}
		idx.dead[di] = true
		mut i := di + 1
		for i <= idx.dead_bit.len {
			idx.dead_bit[i - 1]++
			i += i & -i
		}
	}
	// the statistics as written
	idx.live = live
	idx.total_len = total_len
	idx.df = map[string]int{}
	for t in 1 .. c.terms.len {
		if dfs[t - 1] > 0 {
			idx.df[c.terms[t]] = dfs[t - 1]
		}
	}
	for i, f in fields {
		idx.field_docs[f] = fdocs[i]
	}
	idx.term_count = idx.df.len
	return node
}

// ft_compact_merged_segment answers every sealed segment as one image (their
// records one after another, each term's postings one block over them all),
// to replace them by ft_compact_replace_segments; none with fewer than two.
pub fn ft_compact_merged_segment(idx_node cx.Node) ?[]u8 {
	idx := ft_index_of(idx_node) or { return none }
	if isnil(idx.compact) || idx.compact.segs.len < 2 {
		return none
	}
	c := idx.compact
	mut e := []u8{}
	e << ftc_seg_magic.bytes()
	ftc_uv(mut e, 0)
	ftc_uv(mut e, u64(c.ncold))
	mut base := 0
	mut rl := 0
	for sg in c.segs {
		for di in sg.first .. sg.first + sg.n {
			ftc_uv(mut e, u64(c.at[di] + base))
		}
		base += sg.rec.len
		rl += sg.rec.len
	}
	ftc_uv(mut e, u64(rl))
	for sg in c.segs {
		e << sg.rec
	}
	// each term's places over all segments, one delta block
	mut blocks := map[int][]u8{}
	mut lastp := map[int]int{}
	for sg in c.segs {
		for k, t in sg.dir_num {
			src := sg.data[sg.dir_off[k]..sg.dir_off[k] + sg.dir_len[k]]
			mut b := blocks[t] or { []u8{} }
			mut last := lastp[t] or { -1 }
			mut rd := FtcRd{}
			mut di := 0
			mut first := true
			for rd.at < src.len {
				v := rd.next(src)
				di = if first { v } else { di + v }
				first = false
				ftc_uv(mut b, u64(if last < 0 { di } else { di - last }))
				last = di
				from := rd.at
				cnt := rd.next(src)
				for _ in 0 .. cnt {
					rd.next(src)
				}
				b << src[from..rd.at]
			}
			blocks[t] = b
			lastp[t] = last
		}
	}
	mut nums := blocks.keys()
	nums.sort()
	ftc_uv(mut e, u64(nums.len))
	for t in nums {
		ftc_uv(mut e, u64(t))
		ftc_uv(mut e, u64(blocks[t].len))
	}
	for t in nums {
		e << blocks[t]
	}
	return e
}

// FtSink takes a streamed segment image in pieces (an os.File is one)
pub interface FtSink {
mut:
	write(buf []u8) !int
}

const ftc_out_chunk = 65536

// FtcOut gathers the small pieces of a streamed image (varints) into one
// bounded buffer; a large piece already held elsewhere (a segment's records,
// a postings block — views of mapped segments) goes to the sink as it is
struct FtcOut {
mut:
	buf []u8
}

fn (mut w FtcOut) flush(mut out FtSink) ! {
	if w.buf.len > 0 {
		out.write(w.buf)!
		w.buf.clear()
	}
}

fn (mut w FtcOut) spill(mut out FtSink) ! {
	if w.buf.len >= ftc_out_chunk - 16 {
		w.flush(mut out)!
	}
}

fn (mut w FtcOut) put(mut out FtSink, b []u8) ! {
	if b.len == 0 {
		return
	}
	if w.buf.len + b.len <= ftc_out_chunk {
		w.buf << b
		return
	}
	w.flush(mut out)!
	out.write(b)!
}

fn ftc_uv_len(v u64) int {
	mut x := v
	mut n := 1
	for x >= 0x80 {
		x >>= 7
		n++
	}
	return n
}

// ftc_merge_blocks walks every term's blocks over the segments in term order
// (each segment's directory is ascending) — one term's places across all
// segments as one delta block, ft_compact_merged_segment's form. Only a
// segment's first entry changes (its place becomes a delta from the term's
// last place in the earlier segments); the rest of the block is its bytes as
// they are. With `write` false it answers each term and its merged length;
// with `write` true it writes the blocks to `out`.
fn ftc_merge_blocks(segs []FtCSeg, mut w FtcOut, mut out FtSink, write bool) !([]int, []int) {
	mut ks := []int{len: segs.len}
	mut nums := []int{}
	mut lens := []int{}
	for {
		mut t := -1
		for s, sg in segs {
			if ks[s] < sg.dir_num.len && (t < 0 || sg.dir_num[ks[s]] < t) {
				t = sg.dir_num[ks[s]]
			}
		}
		if t < 0 {
			break
		}
		mut last := -1
		mut ln := 0
		for s, sg in segs {
			k := ks[s]
			if k >= sg.dir_num.len || sg.dir_num[k] != t {
				continue
			}
			ks[s]++
			src := sg.data[sg.dir_off[k]..sg.dir_off[k] + sg.dir_len[k]]
			if src.len == 0 {
				continue
			}
			mut rd := FtcRd{}
			mut di := rd.next(src)
			lead := u64(if last < 0 { di } else { di - last })
			rest := src[rd.at..]
			ln += ftc_uv_len(lead) + rest.len
			if write {
				ftc_uv(mut w.buf, lead)
				w.put(mut out, rest)!
				w.spill(mut out)!
			}
			// the block's last place: the next segment's first delta is from it
			for {
				cnt := rd.next(src)
				for _ in 0 .. cnt {
					rd.next(src)
				}
				if rd.at >= src.len {
					break
				}
				di += rd.next(src)
			}
			last = di
		}
		if !write {
			nums << t
			lens << ln
		}
	}
	return nums, lens
}

// ft_compact_merged_segment_to writes ft_compact_merged_segment's image —
// byte for byte — to `out` without building it (ft.md §6a Segments): the
// header and the places' offsets through a 64 KB buffer, each segment's
// records and each term's blocks from the segments where they are held. A
// store merging a million documents' segments keeps no image of them on the
// heap (the in-heap image was one 256 MB array, live past the merge).
// Answers false (nothing written) when there are fewer than two segments.
pub fn ft_compact_merged_segment_to(idx_node cx.Node, mut out FtSink) !bool {
	idx := ft_index_of(idx_node) or { return false }
	if isnil(idx.compact) || idx.compact.segs.len < 2 {
		return false
	}
	c := idx.compact
	mut w := FtcOut{
		buf: []u8{cap: ftc_out_chunk}
	}
	w.buf << ftc_seg_magic.bytes()
	ftc_uv(mut w.buf, 0)
	ftc_uv(mut w.buf, u64(c.ncold))
	mut base := 0
	for sg in c.segs {
		for di in sg.first .. sg.first + sg.n {
			ftc_uv(mut w.buf, u64(c.at[di] + base))
			w.spill(mut out)!
		}
		base += sg.rec.len
	}
	ftc_uv(mut w.buf, u64(base))
	for sg in c.segs {
		w.put(mut out, sg.rec)!
	}
	nums, lens := ftc_merge_blocks(c.segs, mut w, mut out, false)!
	ftc_uv(mut w.buf, u64(nums.len))
	for i, t in nums {
		ftc_uv(mut w.buf, u64(t))
		ftc_uv(mut w.buf, u64(lens[i]))
		w.spill(mut out)!
	}
	ftc_merge_blocks(c.segs, mut w, mut out, true)!
	w.flush(mut out)!
	return true
}

// ft_compact_replace_segments takes `img` (ft_compact_merged_segment's image,
// held where it stays) in place of every sealed segment.
pub fn ft_compact_replace_segments(idx_node cx.Node, img []u8) ! {
	mut idx := ft_index_of(idx_node) or { return error('ft segment: no Index') }
	if isnil(idx.compact) {
		return error('ft segment: not a compact Index')
	}
	mut c := idx.compact
	sg, offs := ftc_seg_read(img)!
	if sg.first != 0 || sg.n != c.ncold {
		return error('ft segment: not the sealed places')
	}
	for i, o in offs {
		c.at[i] = o
	}
	c.segs = [sg]
}

// ── the positional path: a search with no [field] reads positions from the
// postings and never decodes a record's slot stream ───────────────────

// FtcCur walks one term's postings in place order — its block in each
// segment, then the hot list — one entry (place, count, positions) at a time
struct FtcCur {
mut:
	blocks [][]u8
	bi     int
	rd     FtcRd
	doc    int = -1
	first  bool = true
	cnt    int
	pos_at int
	done   bool
}

fn (c &FtCompact) cursor(n int) FtcCur {
	mut k := FtcCur{}
	if n <= 0 {
		k.done = true
		return k
	}
	for sg in c.segs {
		mut lo := 0
		mut hi := sg.dir_num.len - 1
		for lo <= hi {
			mid := (lo + hi) / 2
			if sg.dir_num[mid] == n {
				k.blocks << sg.data[sg.dir_off[mid]..sg.dir_off[mid] + sg.dir_len[mid]]
				break
			} else if sg.dir_num[mid] < n {
				lo = mid + 1
			} else {
				hi = mid - 1
			}
		}
	}
	if n < c.post.len && c.post[n].len > 0 {
		k.blocks << c.post[n]
	}
	return k
}

fn (mut k FtcCur) next_entry() bool {
	for {
		if k.bi >= k.blocks.len {
			k.done = true
			return false
		}
		b := k.blocks[k.bi]
		if k.rd.at >= b.len {
			k.bi++
			k.rd = FtcRd{}
			k.first = true
			continue
		}
		v := k.rd.next(b)
		k.doc = if k.first { v } else { k.doc + v }
		k.first = false
		k.cnt = k.rd.next(b)
		k.pos_at = k.rd.at
		for _ in 0 .. k.cnt {
			k.rd.next(b)
		}
		return true
	}
	return false
}

// seek moves to place `di` and fills `out` with the term's positions there
// (empty when the place does not hold it)
fn (mut k FtcCur) seek(di int, mut out []int) {
	out.clear()
	for !k.done && k.doc < di {
		k.next_entry()
	}
	if k.done || k.doc != di {
		return
	}
	b := k.blocks[k.bi]
	mut rd := FtcRd{
		at: k.pos_at
	}
	mut p := 0
	for i in 0 .. k.cnt {
		v := rd.next(b)
		p = if i == 0 { v } else { p + v }
		out << p
	}
}

// head reads a place's record header only: its length and where its own id
// sits
fn (c &FtCompact) head(di int) (int, bool, int, int, []u8) {
	h := c.records_of(di)
	mut rd := FtcRd{
		at: c.at[di]
	}
	length := rd.next(h)
	idl := rd.next(h)
	if idl > 0 {
		return length, true, rd.at, idl - 1, h
	}
	return length, false, 0, 0, h
}

fn ftc_has_field(nodes []FtCNode) bool {
	for n in nodes {
		if n.kind == .field || ftc_has_field(n.children) {
			return true
		}
	}
	return false
}

fn ftc_collect_nums(nodes []FtCNode, mut out []int) {
	for n in nodes {
		for x in n.nums {
			if x > 0 && x !in out {
				out << x
			}
		}
		ftc_collect_nums(n.children, mut out)
	}
}

// FtcPView is one place seen through its query terms' positions
struct FtcPView {
mut:
	qn   []int
	qpos [][]int
}

fn (v &FtcPView) pos(n int) []int {
	for i, x in v.qn {
		if x == n {
			return v.qpos[i]
		}
	}
	return []int{}
}

fn ftc_first_in(ps []int, lo int, hi int) int {
	// the smallest position in [lo, hi], -1 when none (ps ascends)
	mut a := 0
	mut b := ps.len
	for a < b {
		m := (a + b) / 2
		if ps[m] < lo {
			a = m + 1
		} else {
			b = m
		}
	}
	if a < ps.len && ps[a] <= hi {
		return ps[a]
	}
	return -1
}

fn ftc_has(ps []int, p int) bool {
	return ftc_first_in(ps, p, p) >= 0
}

// ftp_eval_node mirrors ftc_eval_node over positions (no [field] node)
fn ftp_eval_node(v &FtcPView, node FtCNode) (bool, int) {
	match node.kind {
		.keyword {
			if node.nums.len == 0 {
				return false, 0
			}
			mut hits := 0
			for n in node.nums {
				if n > 0 {
					hits += v.pos(n).len
				}
			}
			return hits > 0, hits
		}
		.phrase {
			if node.nums.len == 0 {
				return false, 0
			}
			mut hits := 0
			for d0 in v.pos(node.nums[0]) {
				mut prev := d0
				mut ok := true
				for j in 1 .. node.nums.len {
					want := d0 + node.offs[j] - node.offs[0]
					lo := if want - node.slop > prev + 1 { want - node.slop } else { prev + 1 }
					found := ftc_first_in(v.pos(node.nums[j]), lo, want + node.slop)
					if found < 0 {
						ok = false
						break
					}
					prev = found
				}
				if ok {
					hits++
				}
			}
			return hits > 0, hits
		}
		.near {
			mut lists := [][]int{}
			for op in node.children {
				mut ls := []int{}
				if op.kind == .keyword {
					for n in op.nums {
						ls << v.pos(n)
					}
					ls.sort()
				} else if op.kind == .phrase && op.nums.len > 0 {
					for p in v.pos(op.nums[0]) {
						s := p - op.offs[0]
						if s < 0 {
							continue
						}
						mut ok := true
						for j in 1 .. op.nums.len {
							if !ftc_has(v.pos(op.nums[j]), s + op.offs[j]) {
								ok = false
								break
							}
						}
						if ok {
							ls << s
						}
					}
				}
				if ls.len == 0 {
					return false, 0
				}
				lists << ls
			}
			m := if node.ordered {
				ft_near_ordered_span(lists) <= node.near_n
			} else {
				ft_min_span(lists) <= node.near_n
			}
			return m, if m { 1 } else { 0 }
		}
		.negation {
			m, _ := ftp_eval_node(v, node.children[0])
			return !m, 0
		}
		.group {
			return ftp_eval_clause_list(v, node.children)
		}
		else {
			return false, 0
		}
	}
}

fn ftp_eval_clause_list(v &FtcPView, clauses []FtCNode) (bool, int) {
	if clauses.len == 0 {
		return false, 0
	}
	mut result := true
	mut have_result := false
	mut pending_or := false
	mut total_hits := 0
	for node in clauses {
		if node.kind == .and_op {
			pending_or = false
			continue
		}
		if node.kind == .or_op {
			pending_or = true
			continue
		}
		m, hits := ftp_eval_node(v, node)
		total_hits += hits
		if !have_result {
			result = m
			have_result = true
		} else if pending_or {
			result = result || m
		} else {
			result = result && m
		}
		pending_or = false
	}
	return result, total_hits
}

// ftp_score is ftc_score with each term's count read from its positions
fn ftp_score(v &FtcPView, length int, sts []FtCScore, mode string, live int, total_len int) f64 {
	if length == 0 {
		return 0.0
	}
	n := f64(live)
	mut score := 0.0
	k1 := 1.2
	b := 0.75
	avg_dl := if live > 0 { f64(total_len) / n } else { 1.0 }
	for st in sts {
		df := st.df
		if df == 0 {
			continue
		}
		tf_count := if st.num > 0 { v.pos(st.num).len } else { 0 }
		if tf_count == 0 {
			continue
		}
		if mode == 'bm25' {
			idf := math.log((n - f64(df) + 0.5) / (f64(df) + 0.5) + 1.0)
			tf := f64(tf_count)
			denom := tf + k1 * (1.0 - b + b * f64(length) / avg_dl)
			score += idf * (tf * (k1 + 1.0)) / denom
		} else {
			tf := f64(tf_count) / f64(length)
			idf := math.log(n / f64(df))
			eff_idf := if idf <= 0.0 { 1e-9 } else { idf }
			score += tf * eff_idf
		}
	}
	return score
}

// ft_search_packed answers a search's rows packed as the store wire's ft-search
// form=packed reply carries them (cx-platform-store xsp_store_profile.md: the
// count, then per row a flags byte 0, the doc-id's length and bytes, the
// score's 8 bytes little-endian, matches) — written from the Index's own
// bytes, no row or id string built; (rows, bytes). none for an Index that is
// not the compact form.
pub fn ft_search_packed(idx_node cx.Node, query cx.Node, opts FtSearchOpts) ?(int, []u8, cx.Node) {
	idx := ft_index_of(idx_node) or { return none }
	if isnil(idx.compact) {
		return none
	}
	matches, start, n, err := idx.ftc_search_cut(query, opts)
	if is_err_value(err) {
		return 0, []u8{}, err
	}
	mut b := []u8{cap: 24 * n + 8}
	ftc_uv(mut b, u64(n))
	for k in start .. start + n {
		m := matches[k]
		b << u8(0)
		if m.own_id {
			ftc_uv(mut b, u64(m.id_len))
			b << idx.compact.id_bytes(m)
		} else {
			id := 'd${m.di - idx.dead_before(m.di) + 1}'
			ftc_uv(mut b, u64(id.len))
			b << id.bytes()
		}
		bits := math.f64_bits(m.score)
		for q in 0 .. 8 {
			b << u8(bits >> (8 * q))
		}
		ftc_uv(mut b, u64(m.hits))
	}
	return n, b, cx.mk_null()
}
