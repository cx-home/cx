module store

import code { mk_err }
import cx

// store_range_index.v — the typed value-range index (store.md §6.5;
// cx-private#800 member 2, the seek layer #798 asked for). A DERIVED,
// REBUILDABLE accelerator for the row-path CXPath scan (store_query_scan):
// for one declared `PATH/@attr` it keeps the attribute's values at the
// elements PATH reaches, ordered, so a final-step range predicate
// `[OP $_@attr LITERAL]` (OP ∈ = < <= > >=) answers its candidate documents
// by binary search instead of decoding every document — O(log n + hits).
//
// It is never authority and never decides a match. It only PRUNES: the
// candidate set it answers is a SUPERSET of the documents the predicate can
// hold for, and every candidate then runs the unchanged scan (walk +
// predicate engine), so indexed ≡ naive by construction — same rows, same
// order (candidates are visited in doc_order). Superset holds because the
// index orders values exactly as the predicate engine compares them
// (predicate_eval.v compare_strings, the same public string image):
//   - two exact-family numerals (int / bigint / decimal spellings) compare
//     mathematically (cx_exact_num_cmp, cx-private#1842) — the `num` array;
//   - anything else compares as text, byte order — `txt_non` holds every
//     value that is not an exact-family numeral (what a numeral literal meets
//     as text, and all a text comparison can match: an ordered one is
//     admitted only over an index with no numeral, and a numeral never
//     text-equals a non-numeral key). Each value is kept once (store.md §6.5,
//     resident cost; cx-platform-store#58).
// An element without the attribute never satisfies a comparison (absence is
// false), so it carries no entry. Secret-wrapped values are structurally
// outside the index: a secret is an element, never an attribute scalar.
//
// Maintenance is a fold over the store's append order (doc_order): a seek
// first indexes the docs appended since the last one, so the update path is
// incremental by construction; anything that is not a pure append (a delete,
// a reorder) is detected by the prefix witness and the index rebuilds from
// the documents — corruption or staleness costs a rebuild, never a result.
// Opt-in per store: the `range-index` open-opt (one or more whitespace-
// separated `PATH/@attr` specs) or a daemon mount's `range-index=`.

struct RangeEntry {
	val string
	pos int // the doc's index in doc_order at build time
}

@[heap]
struct RangeIndex {
mut:
	spec      string
	attr      string
	path      cx.PathNode
	num       []RangeEntry // exact-family numerals, mathematical order
	txt_non   []RangeEntry // non-numerals, byte order
	// the distinct texts of txt_non, shared by every entry holding one (a
	// field of a few values — a status — costs one string a value, not one
	// an element); past range_intern_max distinct texts it stops interning
	interned map[string]string
	// store.md §6.5 resident cost, step 2 (store_range_packed.v): the
	// exact-family numerals packed — scaled i64 keys at pscale + positions —
	// while `packed`; `num` then stays empty (it holds the numerals as
	// strings once a value does not pack). pspells keeps the spellings that
	// are not a key's own rendering; nview is num_view's facet copy.
	pnum        []NumEnt
	pnum_sorted int
	pscale      int
	pspells     []string
	packed      bool = true
	nview       []RangeEntry
	nview_ver   int = -1
	// step 3 (store_range_packed.v): the texts of txt_non packed — a u16 text
	// number and a u32 position, 8 bytes a value — while `tpacked` (at most
	// range_intern_max distinct texts, each held once in ptexts); txt_non then
	// stays empty. tview is txt_view's facet copy.
	ptxt        []TxtEnt
	ptxt_sorted int
	ptexts      []string
	tids        map[string]u16
	tpacked     bool = true
	tview       []RangeEntry
	tview_ver   int = -1
	// how many entries of each comparison family the evaluator sees
	// (range_family): a seek is taken only where pruning cannot change the
	// evaluator's answer (store.md §6.5, cx-platform-store#38)
	n_num     int
	n_str     int
	n_other   int
	// documents in which PATH reaches more than one element: a count read
	// from the index (store.md §6.5c) needs every document's one row at most
	n_multi   int
	built_len int          // doc_order prefix folded in
	first     string       // prefix witness: doc_order[0] at the last fold
	last      string       // prefix witness: doc_order[built_len-1]
	dirty     bool         // an entry was appended out of order since the last sort
	// the store's order_epoch when the folded prefix was last known to hold
	// (store_order_unmoved); the sentinel until the first checked fold
	epoch u64 = max_u64
	// how much of each array is ordered: a fold orders only what it added
	// and merges it in (a seek after N appends costs O(n), not a re-sort)
	num_sorted     int
	txt_non_sorted int
	// false while a background build (an index a config-reload added to an
	// open mount, store.md §6.5 Online) has not installed it: a query scans
	rx_ready bool = true
	// cx-platform-store#117: a live key's root was replaced since the last fold (store_range_
	// replaced) — the folded prefix is void whatever its witness says, and the next refresh
	// rebuilds; rebuilds counts those rebuilds (the tests read it). A background build's
	// ms.root_gen when it began (store_range_build starts over when it moved).
	replaced bool
	rebuilds int
	gen      u64
	// true while refresh folds: a seek that holds no op-lock reads the
	// documents through it, and each read's lock exit must not start
	// store_range_write_follow on the half-built index (it folded the order a
	// second time — cx-platform-store#65)
	folding bool
	// the entries' version: bumped whenever an array's order or contents
	// change (a sort after adds, a rebuild) — the facet cache's key
	ver int
	// store.md §6.5b: the by-value facets of the whole index at version
	// facet_ver (facet_str: over txt_non, else over num) — a facet call
	// with no query and no ranges answers them without a pass
	facet_ver   int = -1
	facet_str   bool
	facet_items []cx.Node
	// store.md §6.5b with query:: each place of the stored full-text index's
	// insertion-order position (-1: none), at this version, the Index's folds
	// and its pending deletes
	ft_pos_of_place []int
	ft_pos_ver      int = -1
	ft_pos_nf       int = -1
	ft_pos_np       int = -1
	// store.md §6.5b with query:: the runs of equal values of the array a
	// facet counts (grp_start: each run's first entry, the array's length
	// last) and each position's entries (pos_ent[pos_off[p] .. pos_off[p + 1]]),
	// taken once per version (grp_ver; over txt_non when grp_str, else num) —
	// a call counts the matched positions' own entries; grp_takes counts the
	// takings
	grp_ver   int = -1
	grp_str   bool
	grp_start []int
	pos_off   []int
	pos_ent   []int
	grp_takes int
}

@[heap]
struct RangeIndexSet {
mut:
	ixs []&RangeIndex
	// the last scan's accounting (store_query_scan): whether a seek pruned it,
	// and how many documents it decoded — the "seek, not scan" witness.
	last_seek       bool
	last_candidates int
	// the last query-count: whether the indexes answered it (store.md §6.5c)
	last_count_index bool
	// … and whether by bounds (one interval an index, a bitset across them)
	last_count_bounds bool
	// true while store_range_write_follow folds: the reads of the fold release
	// the op-lock too, and must not start a second fold inside this one
	following bool
}

// store_range_spec_parse splits `PATH/@attr` into (attr, PathNode), refusing
// anything the row-path scan itself could not walk, or a spec with
// predicates (an index covers every element PATH reaches).
fn store_range_spec_parse(spec string) !(string, cx.PathNode) {
	mut attr, mut elem := store_query_split_attr(spec.trim_space())
	if attr == '' {
		// store.md §6.5 (cx-platform-store#62): `PATH/NAME` — the own text of
		// each NAME child of the elements PATH reaches; kept as attr `/NAME`
		t := spec.trim_space()
		i := t.last_index('/') or { -1 }
		name := if i >= 0 { t[i + 1..] } else { '' }
		if i < 1 || name == '' || t[i - 1] == `/` || !range_bare_name(name) {
			return error('a range-index spec is PATH/@attr or PATH/NAME — `${spec}` names no final attribute or child step')
		}
		attr = '/' + name
		elem = t[..i]
	}
	path, preds := store_query_plan(elem)!
	if preds.len > 0 {
		return error('a range-index spec carries no predicate — `${spec}`')
	}
	return attr, path
}

const range_intern_max = 65536

// cx-platform-store#65: a tail of at most this many entries is inserted in place
// (a single write's documents), a longer one sorted and merged
const range_insert_max = 64

// cx-platform-store#59, #60: a write's follow leaves its entries on the index's
// unordered tail and the next read orders them (one merge for any number of
// writes); a tail past this many entries in any one array is merged at the
// write, so what a read merges stays bounded
const range_defer_max = 1024

// cx-platform-store#59, #60: the bound grows with the ordered run — a merge moves
// the whole run, so at 1,000,000 entries a fixed 1,024-entry bound paid a 2-18 ms
// merge about once every 1,024 writes; a bound of the run / range_defer_ratio keeps
// a merge's cost a fixed share of the writes that pay for it
const range_defer_ratio = 16

// range_defer_bound — the unordered entries a write's follow leaves for the next
// read over an ordered run of `sorted` entries
fn range_defer_bound(sorted int) int {
	b := sorted / range_defer_ratio
	return if b > range_defer_max { b } else { range_defer_max }
}

// intern answers the one shared copy of the text `v` (store.md §6.5 resident
// cost): equal texts of txt_non share one string while the index holds at
// most range_intern_max distinct ones
fn (mut ix RangeIndex) intern(v string) string {
	if got := ix.interned[v] {
		return got
	}
	// cx-core-code#422 S6: `v` may be a view of the text a put's tree was read from
	// (cx_text_hash_doc answers cx.parse_view's tree): the index keeps its own copy, or one kept
	// value would keep that whole text alive for the index's life. A map VALUE keeps the string as
	// given (the key is cloned by map_set), and txt_non's entries share what this answers. The
	// packed text order and the numerals' spellings need no copy here: V's `<<` of a string
	// variable already appends a clone
	vc := v.clone()
	if ix.interned.len < range_intern_max {
		ix.interned[v] = vc
	}
	return vc
}

// range_bare_name: a bare element name a `PATH/NAME` spec may end in (no
// wildcard, predicate, namespace, attribute or kind test)
fn range_bare_name(n string) bool {
	for c in n {
		if c in [`[`, `]`, `@`, `*`, `:`, `(`, `)`, ` `, `$`] {
			return false
		}
	}
	return true
}

// range_child_text answers the value a `PATH/NAME` index keeps for the NAME
// child `v`: its one item's text when `v` carries no ascription and holds
// exactly one item, a text or an untyped string scalar (store.md §6.5,
// cx-platform-store#62); none for any other child (no item, two items, an
// element, a number, a typed value), which the index counts as a value of
// another family, so no seek is taken over it.
fn range_child_text(v cx.Node) ?string {
	el := v.element()
	if el.meta != unsafe { nil } || el.items.len != 1 {
		return none
	}
	it := el.items[0]
	if it.is_text_node() {
		return it.text_node().value
	}
	if it.is_scalar_node() {
		sn := it.scalar_node()
		if sn.data_type == .string_type && !sn.value.dec && !sn.value.big && sn.value.vkind == .string_kind {
			return cx.scalar_value_str_public(sn.value)
		}
	}
	return none
}

// store_range_declare adds the specs of a `range-index` declaration
// (whitespace-separated) to the store; a spec already declared is kept once.
fn store_range_declare(mut ms MemStore, decl string) ! {
	if ms.range_ix == unsafe { nil } {
		ms.range_ix = &RangeIndexSet{}
	}
	for spec in decl.fields() {
		attr, path := store_range_spec_parse(spec)!
		mut dup := false
		for ix in ms.range_ix.ixs {
			if ix.spec == spec {
				dup = true
			}
		}
		if !dup {
			ms.range_ix.ixs << &RangeIndex{
				spec: spec
				attr: attr
				path: path
			}
		}
	}
}

fn store_range_path_eq(a cx.PathNode, b cx.PathNode) bool {
	if a.form != b.form || a.steps.len != b.steps.len {
		return false
	}
	for i in 0 .. a.steps.len {
		if a.steps[i].axis != b.steps[i].axis
			|| a.steps[i].node_test.trim_space() != b.steps[i].node_test.trim_space() {
			return false
		}
	}
	return true
}

fn range_num_cmp(a RangeEntry, b RangeEntry) int {
	return cx.cx_exact_num_cmp(a.val, b.val)
}

fn range_txt_cmp(a RangeEntry, b RangeEntry) int {
	return if a.val < b.val {
		-1
	} else if a.val > b.val {
		1
	} else {
		0
	}
}

// range_is_numeral mirrors predicate_eval.v is_exact_numeral: a signed digit
// run with at most one `.` between digits.
fn range_is_numeral(s string) bool {
	mut body := s
	if body.starts_with('-') || body.starts_with('+') {
		body = body[1..]
	}
	if body.len == 0 {
		return false
	}
	mut dot := -1
	for i, c in body {
		if c == `.` {
			if dot >= 0 {
				return false
			}
			dot = i
			continue
		}
		if c < `0` || c > `9` {
			return false
		}
	}
	return dot != 0 && dot != body.len - 1
}

// range_family is the comparison family the in-memory evaluator reads an
// attribute value in (its scalar type, as the evaluator types an attribute
// — the inline kind, the ascribed type name over it): 0 an exact-family
// numeral (int, decimal, bigint — compared mathematically, the index's
// numeral order), 1 a string (code-point order, the index's byte order),
// 2 anything else (float, bool, null, date, duration, atom, …: an order or
// an equality the index's text order does not see).
fn range_family(a cx.Attribute, v string) int {
	mut t := match a.value.kind() {
		.bool_kind { cx.ScalarType.bool_type }
		.int_kind { cx.ScalarType.int_type }
		.float_kind { cx.ScalarType.float_type }
		.null_kind { cx.ScalarType.null_type }
		.string_kind { cx.ScalarType.string_type }
	}
	if tname := a.data_type() {
		if st := cx.scalar_type_from_name(tname) {
			t = st
		}
	}
	if t in [.int_type, .decimal_type, .bigint_type] {
		return if range_is_numeral(v) { 0 } else { 2 }
	}
	if t == .string_type && !a.value.is_dec() && !a.value.is_big() {
		return 1
	}
	return 2
}

// range_seek_admits says whether a seek may answer `[OP $_@attr LITERAL]`
// over this index's values with the evaluator's type-strict comparisons
// (store.md §6.5): `=` unless a value is of a family whose equality the text
// order does not see; an ordered comparison only when every value is of the
// literal's own family (a numeral literal: all numerals; a quoted literal:
// all strings) — otherwise a pruned document could hide the evaluator's
// unordered-comparison error.
fn (ix &RangeIndex) seek_admits(op string, literal string) bool {
	if ix.n_other > 0 {
		return false
	}
	if op == '=' {
		return true
	}
	if range_is_quoted(literal) {
		return ix.n_num == 0
	}
	if range_is_numeral(literal) {
		return ix.n_str == 0
	}
	return false
}

fn range_is_quoted(s string) bool {
	return s.len >= 2 && ((s[0] == `"` && s[s.len - 1] == `"`) || (s[0] == `'` && s[s.len - 1] == `'`))
}

// range_strip_quotes mirrors predicate_eval.v strip_quotes (the RHS literal).
fn range_strip_quotes(s string) string {
	if s.len >= 2 {
		f := s[0]
		l := s[s.len - 1]
		if (f == `"` && l == `"`) || (f == `'` && l == `'`) {
			return s[1..s.len - 1]
		}
	}
	return s
}

// fold indexes `tail`, the doc_order keys from position `base` on (the
// append tail, or the whole order from 0). `order`: the entries are ordered
// before it returns (a read's fold); a write's follow passes false and leaves
// them on the unordered tail for the next read, unless the tail has grown past
// range_defer_bound of the ordered run (cx-platform-store#59, #60: ordering at each write moved the
// whole run after each entry, a cost that grew with the store).
fn (mut ix RangeIndex) fold(ms &MemStore, tail []string, base int, order bool) ! {
	for i, h in tail {
		if store_root_is_blob(ms, h) {
			continue // F1': opaque documents carry no queryable structure
		}
		ix.add_doc_node(base + i, store_follow_doc(ms, h)!)
	}
	if order || ix.unordered() > range_defer_bound(ix.ordered_run()) {
		ix.sort_entries()
	}
	ix.built_len = base + tail.len
	if base == 0 {
		ix.first = if tail.len > 0 { tail[0] } else { '' }
	}
	if tail.len > 0 {
		ix.last = tail[tail.len - 1]
	} else if base == 0 {
		ix.last = ''
	}
}

// add_doc adds the entries of the document `text` at position `pos`
fn (mut ix RangeIndex) add_doc(pos int, text string) {
	ix.add_doc_node(pos, store_decode_doc(text))
}

// add_doc_node adds the entries of the decoded document `doc` at position `pos`
fn (mut ix RangeIndex) add_doc_node(pos int, doc cx.Node) {
	reached := store_query_walk(doc, ix.path)
	if reached.filter(it.is_element()).len > 1 {
		ix.n_multi++
	}
	for e in reached {
		if !e.is_element() {
			continue
		}
		if ix.attr.starts_with('/') {
			child := ix.attr[1..]
			for c in e.element().items {
				if !c.is_element() || c.element().name != child {
					continue
				}
				v := range_child_text(c) or {
					ix.n_other++
					continue
				}
				if range_is_numeral(v) {
					// a numeral text: the evaluator's comparison of a text with a
					// number is not the index's order — no seek over it
					ix.n_other++
					continue
				}
				ix.n_str++
				ix.txt_add(v, pos)
				ix.dirty = true
			}
			continue
		}
		for a in e.element().attrs {
			if a.name != ix.attr {
				continue
			}
			v := cx.scalar_value_str_public(a.value)
			fam := range_family(a, v)
			match fam {
				0 { ix.n_num++ }
				1 { ix.n_str++ }
				else { ix.n_other++ }
			}
			// store.md §6.5 resident cost (cx-platform-store#58): each value is
			// kept ONCE — an exact-family numeral in `num`, any other value in
			// `txt_non` (its text interned) — never also in a third all-values copy
			if fam == 0 {
				if ix.packed && !ix.pack_add(v, pos) {
					ix.unpack()
				}
				if !ix.packed {
					// cx-core-code#422 S6: the index keeps its own copy (intern; a struct field keeps a view as given)
					ix.num << RangeEntry{
						val: v.clone()
						pos: pos
					}
				}
			} else {
				ix.txt_add(v, pos)
			}
			ix.dirty = true
		}
	}
}

// unordered — the longest unordered tail of the index's arrays (entries a
// fold appended that no sort has merged yet)
fn (ix &RangeIndex) unordered() int {
	mut m := ix.pnum.len - ix.pnum_sorted
	for t in [ix.ptxt.len - ix.ptxt_sorted, ix.num.len - ix.num_sorted, ix.txt_non.len - ix.txt_non_sorted] {
		if t > m {
			m = t
		}
	}
	return m
}

// ordered_run — the longest ordered prefix of the index's arrays
fn (ix &RangeIndex) ordered_run() int {
	mut m := ix.pnum_sorted
	for s in [ix.ptxt_sorted, ix.num_sorted, ix.txt_non_sorted] {
		if s > m {
			m = s
		}
	}
	return m
}

// sort_entries orders the entries the adds left unordered: each array's
// unordered tail is sorted and merged into its ordered prefix
fn (mut ix RangeIndex) sort_entries() {
	if !ix.dirty {
		return
	}
	ncmp := fn (a &RangeEntry, b &RangeEntry) int {
		return range_num_cmp(*a, *b)
	}
	tcmp := fn (a &RangeEntry, b &RangeEntry) int {
		return range_txt_cmp(*a, *b)
	}
	ix.pnum = range_merge_tail_num(ix.pnum, ix.pnum_sorted)
	ix.pnum_sorted = ix.pnum.len
	if ix.tpacked {
		ix.ptxt = ix.txt_merge_tail(ix.ptxt, ix.ptxt_sorted)
		ix.ptxt_sorted = ix.ptxt.len
	}
	ix.num = range_merge_tail(ix.num, ix.num_sorted, ncmp)
	ix.txt_non = range_merge_tail(ix.txt_non, ix.txt_non_sorted, tcmp)
	ix.num_sorted = ix.num.len
	ix.txt_non_sorted = ix.txt_non.len
	ix.dirty = false
	ix.ver++
}

// range_merge_tail — `arr` ordered by `cmp`, its first `k` entries ordered
// already: the rest sorted, then the two runs merged (stable: an earlier run's
// entry first on a tie, as one sort of the whole keeps it)
fn range_merge_tail(arr []RangeEntry, k int, cmp fn (&RangeEntry, &RangeEntry) int) []RangeEntry {
	if k >= arr.len {
		return arr
	}
	// the tail copied entry by entry, never through a slice: V marks a sliced buffer
	// shared, and trim/insert on it then copy the whole index (cx-platform-store#65)
	mut tail := []RangeEntry{cap: arr.len - k}
	for i in k .. arr.len {
		tail << arr[i]
	}
	tail.sort_with_compare(cmp)
	if k == 0 {
		return tail
	}
	if tail.len <= range_insert_max {
		// cx-platform-store#65: a single write's few entries go in at their places
		// (the ordered run moved in place) — a merge copied the whole index for
		// each write once range indexes followed every write
		mut out := unsafe { arr }
		out.trim(k)
		for t in tail {
			mut lo := 0
			mut hi := out.len
			for lo < hi {
				mid := (lo + hi) / 2
				om := out[mid]
				if cmp(&t, &om) < 0 {
					hi = mid
				} else {
					lo = mid + 1
				}
			}
			out.insert(lo, t)
		}
		return out
	}
	mut out := []RangeEntry{cap: arr.len}
	mut i := 0
	mut j := 0
	for i < k && j < tail.len {
		tj := tail[j]
		ai := arr[i]
		if cmp(&tj, &ai) < 0 {
			out << tail[j]
			j++
		} else {
			out << arr[i]
			i++
		}
	}
	for i < k {
		out << arr[i]
		i++
	}
	for j < tail.len {
		out << tail[j]
		j++
	}
	return out
}

// refresh brings the index up to the store's current doc_order: the append
// tail is folded in; a prefix that no longer matches (a delete, a reorder)
// rebuilds from the documents.
fn (mut ix RangeIndex) refresh(ms &MemStore) ! {
	ix.refresh_to(ms, true)!
}

// refresh_to — refresh; `order` false (a write's follow, store_range_follow)
// folds the appended documents without ordering them (fold)
fn (mut ix RangeIndex) refresh_to(ms &MemStore, order bool) ! {
	ix.folding = true
	defer {
		ix.folding = false
	}
	// cx-platform-store#15: the live order, both tiers; the prefix witness
	// reads two keys by position (cx-platform-store#43), so an intact index
	// costs no pass over the order
	n := store_root_count(ms)
	intact := !ix.replaced && ix.built_len <= n && (ix.built_len == 0
		|| store_order_unmoved(ms, ix.epoch)
		|| store_order_prefix_is(ms, ix.built_len, ix.first, ix.last))
	if !intact {
		ix.replaced = false
		ix.rebuilds++
		ix.num = []RangeEntry{}
		ix.pnum = []NumEnt{}
		ix.pnum_sorted = 0
		ix.pscale = 0
		ix.pspells = []string{}
		ix.packed = true
		ix.nview = []RangeEntry{}
		ix.nview_ver = -1
		ix.txt_non = []RangeEntry{}
		ix.interned = map[string]string{}
		ix.ptxt = []TxtEnt{}
		ix.ptxt_sorted = 0
		ix.ptexts = []string{}
		ix.tids = map[string]u16{}
		ix.tpacked = true
		ix.tview = []RangeEntry{}
		ix.tview_ver = -1
		ix.num_sorted = 0
		ix.txt_non_sorted = 0
		ix.n_num = 0
		ix.n_str = 0
		ix.n_other = 0
		ix.n_multi = 0
		ix.built_len = 0
		ix.ver++
		ix.fold(ms, store_root_keys(ms), 0, true)!
		ix.epoch = ms.order_epoch
		return
	}
	ix.epoch = ms.order_epoch
	if ix.built_len < n {
		ix.fold(ms, store_root_tail(ms, ix.built_len, n), ix.built_len, order)!
	} else if order {
		// a read after writes that only folded: their tail ordered once here
		ix.sort_entries()
	}
}

// range_lower_bound: the first index whose entry is not < key under cmp.
fn range_lower_bound(arr []RangeEntry, key string, num bool) int {
	mut lo := 0
	mut hi := arr.len
	for lo < hi {
		mid := (lo + hi) / 2
		c := if num { cx.cx_exact_num_cmp(arr[mid].val, key) } else { range_txt_cmp(arr[mid],
				RangeEntry{ val: key }) }
		if c < 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// range_upper_bound: the first index whose entry is > key under cmp.
fn range_upper_bound(arr []RangeEntry, key string, num bool) int {
	mut lo := 0
	mut hi := arr.len
	for lo < hi {
		mid := (lo + hi) / 2
		c := if num { cx.cx_exact_num_cmp(arr[mid].val, key) } else { range_txt_cmp(arr[mid],
				RangeEntry{ val: key }) }
		if c <= 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// range_seek adds to `out` the positions of every entry `v` with `v OP key`.
fn range_seek(arr []RangeEntry, key string, op string, num bool, mut out map[int]bool) {
	lo := range_lower_bound(arr, key, num)
	hi := range_upper_bound(arr, key, num)
	mut a := 0
	mut b := 0
	match op {
		'=' {
			a, b = lo, hi
		}
		'<' {
			a, b = 0, lo
		}
		'<=' {
			a, b = 0, hi
		}
		'>' {
			a, b = hi, arr.len
		}
		'>=' {
			a, b = lo, arr.len
		}
		else {
			return
		}
	}
	for i in a .. b {
		out[arr[i].pos] = true
	}
}

// candidates answers the doc positions a `[OP $_@attr LITERAL]` predicate can
// hold for, each value compared the way compare_strings compares it.
fn (ix &RangeIndex) candidates(op string, literal string) map[int]bool {
	mut out := map[int]bool{}
	key := range_strip_quotes(literal)
	if range_is_numeral(key) && !(op != '=' && range_is_quoted(literal)) {
		if ix.packed {
			ix.pack_seek(key, op, mut out)
		} else {
			range_seek(ix.num, key, op, true, mut out)
		}
		ix.txt_seek(key, op, mut out)
	} else {
		// a text comparison: an ordered one is admitted only over an index
		// with no exact-family numeral (seek_admits), and a numeral never
		// text-equals a non-numeral key, so `txt_non` holds every candidate
		ix.txt_seek(key, op, mut out)
	}
	return out
}

// range_conjuncts lists the attr-compare conjuncts of a predicate list (the
// list is ANDed; an `and` bool_expr contributes each child) — the shapes a
// seek may answer. Anything else contributes nothing, so it can only widen.
fn range_conjuncts(preds []cx.PathPredicate) []&cx.PredicateExpr {
	mut out := []&cx.PredicateExpr{}
	for p in preds {
		if e := p.expr {
			range_collect_and(e, mut out)
		}
	}
	return out
}

fn range_collect_and(e &cx.PredicateExpr, mut out []&cx.PredicateExpr) {
	if e.kind == .attr_compare {
		out << e
		return
	}
	if e.kind == .bool_expr {
		if op := e.op {
			if op == 'and' {
				for ch in e.children {
					range_collect_and(ch, mut out)
				}
			}
		}
	}
}

// store_range_plan_text plans a query's text for a seek: only a plain name
// path with final-step predicates (store_query_plan's shape) can be answered
// by an index; any other path is the scan (positions unused, false).
fn store_range_plan_text(ms &MemStore, path_text string) !([]int, bool) {
	if ms.range_ix == unsafe { nil } || ms.range_ix.ixs.len == 0 {
		return []int{}, false
	}
	conj, path, _ := store_range_conjuncts_of(path_text) or { return []int{}, false }
	return store_range_plan(ms, path, conj)!
}

// store_range_conjuncts_of reads a query's text: its element path and the
// final step's range conjuncts — `[OP $_@attr LIT]` (the attribute form) and
// `[OP $_/NAME LIT]` / `[OP LIT $_/NAME]` (a child's own text, attr `/NAME`;
// cx-platform-store#62), alone, as one of several predicates or inside an
// `[and …]`. `all` says every final-step predicate is one such conjunct (a
// count read from the index needs nothing else to hold).
fn store_range_conjuncts_of(path_text string) ?([]StoreRangeConjunct, cx.PathNode, bool) {
	attr_tail, elem_path := store_query_split_attr(path_text)
	if attr_tail != '' {
		return none
	}
	path, preds := store_query_plan(elem_path) or { return none }
	if preds.len == 0 {
		return none
	}
	mut out := []StoreRangeConjunct{}
	mut all := true
	q := store_path_compile(path_text) or { return none }
	if q.body is cx.ProgramPathExpr {
		pe := q.body as cx.ProgramPathExpr
		if pe.steps.len == 0 {
			return none
		}
		last := pe.steps[pe.steps.len - 1]
		for pp in last.predicates {
			if pp.kind != .expr {
				all = false
				continue
			}
			body := pp.body or {
				all = false
				continue
			}
			if !range_collect_program(body, mut out) {
				all = false
			}
		}
	} else {
		return none
	}
	// the predicate templates' attribute compares (`[@attr OP v]` spellings
	// the program form above may not read) seek as before
	for c in range_conjuncts(preds) {
		name := c.name or { continue }
		op := c.op or { continue }
		lit := c.value or { continue }
		out << StoreRangeConjunct{
			op:   op
			attr: name
			lit:  lit
		}
	}
	return out, path, all
}

// range_collect_program adds the range conjuncts of `n` (an `[and …]`
// contributes each member); false when `n` holds anything else
fn range_collect_program(n cx.ProgramNode, mut out []StoreRangeConjunct) bool {
	if op, args := store_rw_op_form(n) {
		if op == 'and' && args.len > 0 {
			mut ok := true
			for a in args {
				if !range_collect_program(a, mut out) {
					ok = false
				}
			}
			return ok
		}
	}
	if c := store_rw_range_conjunct(n, '_') {
		out << c
		return true
	}
	if c := range_child_conjunct(n) {
		out << c
		return true
	}
	return false
}

// range_child_conjunct reads `[= $_/NAME LIT]` / `[= LIT $_/NAME]` (one bare
// child name step) as the conjunct of the `PATH/NAME` index, attr `/NAME`
fn range_child_conjunct(n cx.ProgramNode) ?StoreRangeConjunct {
	op, args := store_rw_op_form(n) or { return none }
	// only `=`: an ordered comparison of a child (an element) with a string
	// raises in the evaluator (no order between a sequence and a string), and
	// a pruned document could hide that error
	if op != '=' || args.len != 2 {
		return none
	}
	if name := range_child_of(args[0]) {
		return StoreRangeConjunct{
			op:   op
			attr: '/' + name
			lit:  store_rw_literal_of(args[1])?
		}
	}
	if name := range_child_of(args[1]) {
		return StoreRangeConjunct{
			op:   store_rw_mirror[op] or { return none }
			attr: '/' + name
			lit:  store_rw_literal_of(args[0])?
		}
	}
	return none
}

fn range_child_of(n cx.ProgramNode) ?string {
	if n is cx.ProgramBinding {
		if n.name.trim_left('$') == '_' && n.path().len == 1 && n.type_test() == '' && !n.is_rest() {
			st := n.path()[0]
			if st.kind == .child && st.computed_name == '' && st.name_kind == '' && st.kind_test == .none
				&& st.predicates.len == 0 && st.name != '' && range_bare_name(st.name) {
				return st.name
			}
		}
	}
	return none
}

// store_range_plan answers the doc_order positions a scan must visit for
// (path, conjuncts) — (positions, true), or (_, false) when no declared index
// answers a conjunct (the full scan runs). Positions ascend, so the scan
// keeps doc_order.
fn store_range_plan(ms &MemStore, path cx.PathNode, conj []StoreRangeConjunct) !([]int, bool) {
	cand, have, _ := store_range_candidates(ms, path, conj)!
	if !have {
		return []int{}, false
	}
	mut ps := cand.keys()
	ps.sort()
	return ps, true
}

// store_range_candidates intersects the candidates of every conjunct a
// declared, ready index on `path` admits; `n` counts the conjuncts answered
// (a count read from the index needs every one of them answered).
fn store_range_candidates(ms &MemStore, path cx.PathNode, conj []StoreRangeConjunct) !(map[int]bool, bool, int) {
	if ms.range_ix == unsafe { nil } || ms.range_ix.ixs.len == 0 || conj.len == 0 {
		return map[int]bool{}, false, 0
	}
	mut set := unsafe { ms.range_ix }
	mut have := false
	mut best := map[int]bool{}
	mut answered := []bool{len: conj.len}
	for i in 0 .. set.ixs.len {
		mut ix := set.ixs[i]
		if !ix.rx_ready || !store_range_path_eq(ix.path, path) {
			continue
		}
		for ci, c in conj {
			if answered[ci] || c.attr != ix.attr || c.op !in ['=', '<', '<=', '>', '>='] {
				continue
			}
			ix.refresh(ms)!
			if !ix.seek_admits(c.op, c.lit) {
				continue
			}
			cand := ix.candidates(c.op, c.lit)
			answered[ci] = true
			if have {
				// two indexed conjuncts: the intersection (both must hold)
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
	return best, have, answered.filter(it).len
}

// store_range_apply declares `decl` on the store an open just answered —
// the open-opt and the daemon mount share it. A malformed spec refuses the
// open by name (CXER0108), never a silently dropped index.
fn store_range_apply(handle cx.Node, decl string) ?cx.Node {
	mut ms := store_for_guard(handle) or { return none }
	store_range_declare(mut ms, decl) or {
		return mk_err('cx-err:CXER0108', 'E_ARG: range-index: ${err.msg()}')
	}
	return none
}

// the documents a background build reads per hold of the store's lock: the
// rest of its work (decoding them, collecting and ordering their values)
// runs with the lock free, so writers wait at most one batch's reads
const range_bg_batch = 256

// store_range_declare_bg declares `decl`'s specs on the live store `ms` (a
// config-reload adding range indexes to an open mount, store.md §6.5 Online)
// and builds them off the query path: until a build installs its index, a
// query on its path scans. It answers the specs it added.
fn store_range_declare_bg(mut ms MemStore, decl string) ![]string {
	store_lock_enter(mut ms)
	if ms.range_ix == unsafe { nil } {
		ms.range_ix = &RangeIndexSet{}
	}
	mut added := []string{}
	for spec in decl.fields() {
		attr, path := store_range_spec_parse(spec) or {
			store_lock_exit(mut ms)
			return err
		}
		if ms.range_ix.ixs.any(it.spec == spec) {
			continue
		}
		ms.range_ix.ixs << &RangeIndex{
			spec:     spec
			attr:     attr
			path:     path
			rx_ready: false
		}
		added << spec
	}
	store_lock_exit(mut ms)
	for spec in added {
		spawn store_range_build(mut ms, spec)
	}
	return added
}

// store_range_build builds the declared index `spec` of `ms` in a private
// RangeIndex: under the lock it reads the next documents of the live order
// (a batch), with the lock free it folds them; a changed prefix (a delete, a
// reorder) starts it over. Caught up, it orders its entries with the lock
// free, and installs itself under the lock in place of the declared one when
// no document came meanwhile (else it folds those first). The lock is held
// for one batch's reads at a time, and for the swap.
fn store_range_build(mut ms MemStore, spec string) {
	attr, path := store_range_spec_parse(spec) or { return }
	mut b := &RangeIndex{
		spec: spec
		attr: attr
		path: path
	}
	for {
		store_lock_enter(mut ms)
		if ms.range_ix == unsafe { nil } || !ms.range_ix.ixs.any(it.spec == spec) {
			store_lock_exit(mut ms)
			return
		}
		keys := store_root_keys(ms)
		n := keys.len
		// a replaced root (cx-platform-store#117) voids what the build read before it, as a
		// changed prefix does: it starts over
		if b.built_len > n || (b.built_len > 0 && (keys[0] != b.first
			|| keys[b.built_len - 1] != b.last || b.gen != ms.root_gen)) {
			b = &RangeIndex{
				spec: spec
				attr: attr
				path: path
			}
		}
		if b.built_len == 0 {
			b.gen = ms.root_gen
		}
		if b.built_len == n && !b.dirty {
			mut set := unsafe { ms.range_ix }
			for i in 0 .. set.ixs.len {
				if set.ixs[i].spec == spec {
					set.ixs[i] = b
				}
			}
			store_lock_exit(mut ms)
			return
		}
		end := if b.built_len + range_bg_batch < n { b.built_len + range_bg_batch } else { n }
		mut poss := []int{cap: end - b.built_len}
		mut texts := []string{cap: end - b.built_len}
		mut failed := false
		for pos in b.built_len .. end {
			h := keys[pos]
			if store_root_is_blob(ms, h) {
				continue
			}
			texts << store_doc_text(ms, h) or {
				failed = true
				break
			}
			poss << pos
		}
		if failed {
			// a document unreadable now: the first seek builds the index
			// itself and answers the integrity error
			mut set := unsafe { ms.range_ix }
			for mut ix in set.ixs {
				if ix.spec == spec {
					ix.rx_ready = true
				}
			}
			store_lock_exit(mut ms)
			return
		}
		first := if n > 0 { keys[0] } else { '' }
		last := if end > 0 { keys[end - 1] } else { '' }
		store_lock_exit(mut ms)
		for i, pos in poss {
			b.add_doc(pos, texts[i])
		}
		b.built_len = end
		b.first = first
		b.last = last
		if end == n {
			b.sort_entries()
		}
	}
}

// store_range_replaced — store_root_replaced (cx-platform-store#117): the document at `key`
// changed in place, which a declared index cannot see (its witness is the order's keys). Each
// index's folded prefix is void: the next seek's refresh rebuilds it from the documents, once
// for any number of replacements before it (as after a delete); the write folds nothing. A
// background build in flight starts over at its next batch (RangeIndex.gen). The range
// indexes keep no stored form.
fn store_range_replaced(mut ms MemStore, key string) {
	if ms.range_ix == unsafe { nil } {
		return
	}
	mut set := unsafe { ms.range_ix }
	for i in 0 .. set.ixs.len {
		mut ix := set.ixs[i]
		if ix.built_len > 0 {
			ix.replaced = true
		}
	}
}

// store_range_follow folds the documents appended since each ready declared
// range index's last fold (store.md §6.5 "Maintained with the write";
// cx-platform-store#62, #65). A docs-put runs it inside the verb, as the stored
// text index follows the batch (§6.9): an index folded only at a seek made the
// first path or geo query after a bulk load fold every document loaded since,
// one query holding the store for the whole fold (10-20 s at 1,000,000
// documents — the path and geo rows' rate and p99). An index a background
// build has not installed (rx_ready false) is left to that build; a fold's
// error is the next query's to report, as a seek's refresh reports it.
fn store_range_follow(mut ms MemStore) {
	if ms.range_ix == unsafe { nil } {
		return
	}
	mut set := unsafe { ms.range_ix }
	for i in 0 .. set.ixs.len {
		mut ix := set.ixs[i]
		if !ix.rx_ready {
			continue
		}
		ix.refresh_to(ms, false) or {}
	}
}

// store_range_write_follow keeps each ready declared range index at the
// store's order as every write ends (store.md §6.5 "Maintained with the
// write"; cx-platform-store#65). It runs as the store's op-lock is released by
// its outermost holder (store_lock_exit), beside the stored text index's
// follow (§6.9), so a single put — put-doc, put-doc-text, set-alias, and over
// the wire objects-put, refs-set, aliases-set — folds its own document inside
// its write: the range indexes followed only a docs-put, and the first geo or
// path query after reference#22's 20,000 single-put writes folded all of them
// (one ~330 ms query a run, the geo row's rate). Only an append is folded here,
// its cost the new documents': an order that is not the folded prefix plus a
// tail (a delete, a reorder) is left to the next seek's refresh, which rebuilds
// once for any number of such writes — a rebuild per delete would cost the
// whole order a write.
fn store_range_write_follow(mut ms MemStore) {
	mut set := unsafe { ms.range_ix }
	if set.following || set.ixs.len == 0 {
		return
	}
	n := store_root_count(ms)
	if set.ixs.all(!it.rx_ready || it.folding || it.replaced || it.built_len >= n) {
		return
	}
	set.following = true
	defer {
		set.following = false
	}
	for i in 0 .. set.ixs.len {
		mut ix := set.ixs[i]
		// a void prefix (a replaced root) is the next seek's refresh to rebuild, never a write's
		if !ix.rx_ready || ix.folding || ix.replaced || ix.built_len >= n {
			continue
		}
		if ix.built_len > 0 && !store_order_unmoved(ms, ix.epoch)
			&& !store_order_prefix_is(ms, ix.built_len, ix.first, ix.last) {
			continue
		}
		ix.epoch = ms.order_epoch
		// a fold's error is the next query's to report (its refresh folds again); the write stands
		ix.folding = true
		ix.fold(ms, store_root_tail(ms, ix.built_len, n), ix.built_len, false) or {}
		ix.folding = false
	}
}
