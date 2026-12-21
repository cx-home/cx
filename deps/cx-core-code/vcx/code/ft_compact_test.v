module code

import cx

// ft_compact_test.v — ft.md §6a (cx-platform-store#63, #64): the compact
// Index answers every search exactly as the Index answers it over the same
// documents — results, ids, scores, hit counts, order, offset/limit,
// min-score, doc-index, the field error, the places a query matches and the
// statistics — through removals, appends after removals, and its bytes read
// back.

const fct_words = ['database', 'server', 'query', 'index', 'storage', 'engine', 'postgres', 'mysql', 'mongodb',
	'running', 'runs', 'ran', 'customer', 'support', 'invoice', 'state', 'art', 'graph', 'search', 'rank',
	'quick', 'brown', 'fox', 'harbor', 'lantern', "don't", '1,234.56']

fn fct_q(text string) cx.Node {
	doc := cx.parse(text) or { panic('parse ${text}: ${err}') }
	el := doc.root() or { panic('no root: ${text}') }
	return fct_strings(cx.mk_element(el))
}

fn fct_strings(n cx.Node) cx.Node {
	if !n.is_element() {
		return n
	}
	e := n.element()
	mut items := []cx.Node{}
	for it in e.items {
		if it.is_element() {
			items << fct_strings(it)
		} else if t := ft_node_text(it) {
			items << cx.mk_string(t)
		} else {
			items << it
		}
	}
	return cx.mk_element(cx.Element{
		name:  e.name
		attrs: e.attrs
		items: items
	})
}

fn fct_pick(mut x &u32) string {
	unsafe {
		*x = *x * 1103515245 + 12345
	}
	return fct_words[int((*x >> 8) % u32(fct_words.len))]
}

// document i: a title, a body, a tag; some with no id, some a second body
// after the tag (a field that is no run of the document's stream), some with
// stopwords between words (positions skip), some plain text, some empty
fn fct_doc(i int) cx.Node {
	mut x := u32(i) * u32(2654435761) + 777
	mut title := []string{}
	for _ in 0 .. 3 {
		title << fct_pick(mut &x)
	}
	mut body := []string{}
	for k in 0 .. 14 {
		body << fct_pick(mut &x)
		if k % 5 == 1 {
			body << 'of the'
		}
	}
	id := if i % 11 == 3 { '' } else { ' id=d${i}' }
	match i % 23 {
		5 {
			return fct_q('[doc${id} [body "${body.join(' ')}"] [tag "x"] [body "${title.join(' ')}"]]')
		}
		7 {
			return fct_q('[doc${id} "${body.join(' ')}"]')
		}
		9 {
			return fct_q('[doc${id}]')
		}
		else {}
	}
	return fct_q('[doc${id} [title "${title.join(' ')}"] [body "${body.join(' ')}"] [tag "${fct_words[i % fct_words.len]}"]]')
}

const fct_queries = [
	'[query [term "database"]]',
	'[query [term "Databases"]]',
	'[query [term "the"]]',
	'[query [term "nothere"]]',
	'[query [term "running runs"]]',
	"[query [term \"don't\"]]",
	'[query [phrase "quick brown fox"]]',
	'[query [phrase "the quick brown"]]',
	'[query [phrase "customer support"]]',
	'[query [phrase "state of the art"]]',
	'[query [phrase slop=2 "state art"]]',
	'[query [phrase slop=1 "quick fox"]]',
	'[query [phrase "the"]]',
	'[query [phrase "nothere at all"]]',
	'[query [near n=3 [term "harbor"] [term "lantern"]]]',
	'[query [near n=0 [term "harbor"] [term "harbor"]]]',
	'[query [near n=3 ordered=true [term "harbor"] [term "lantern"]]]',
	'[query [near n=5 ordered=true [term "engine"] [phrase "postgres mysql"]]]',
	'[query [near n=4 [phrase "the quick"] [term "fox"]]]',
	'[query [near n=2 [term "query"] [term "index"] [term "rank"]]]',
	'[query [field name="title" [term "graph"]]]',
	'[query [field name="body" [phrase "quick brown"]]]',
	'[query [field name="body" [near n=3 [term "harbor"] [term "lantern"]]]]',
	'[query [field name="tag" [phrase "search"]]]',
	'[query [all [term "database"] [any [term "mysql"] [term "postgres"]] [none [term "mongodb"]]]]',
	'[query [any [term "invoice"] [field name="title" [term "rank"]]]]',
	'[query [all [field name="body" [term "running"]] [none [field name="title" [term "running"]]]]]',
	'[query [none [term "database"]]]',
	'[query [any [term "storage"] [none [term "server"]]]]',
	'[query [all [none [term "art"]] [term "state"]]]',
	'[query [field name="nofield" [term "database"]]]',
	'[query [all [term "query"] [field name="nofield" [term "x"]]]]',
	'[query]',
]

// the two Indexes over the same documents, the same places removed
fn fct_pair(n int, removed fn (int) bool) (cx.Node, cx.Node) {
	mut docs := []cx.Node{}
	for i in 0 .. n {
		docs << fct_doc(i)
	}
	a := ft_build_index(docs, FtBuildOpts{})
	b := ft_build_compact_index(FtBuildOpts{})
	for d in docs {
		ft_index_add(b, d) or { panic('add') }
	}
	for i in 0 .. n {
		if removed(i) {
			assert ft_index_remove(a, i)
			assert ft_index_remove(b, i)
		}
	}
	assert !ft_index_is_compact(a) && ft_index_is_compact(b)
	return a, b
}

// a field's live documents, the fields no live document holds left out (a
// removal leaves a 0 where a read-back Index never counted the field)
fn fct_nz(m map[string]int) map[string]int {
	mut out := map[string]int{}
	for k, v in m {
		if v != 0 {
			out[k] = v
		}
	}
	return out
}

fn fct_ix(n cx.Node) &FtIndex {
	return ft_index_of(n) or { panic('no index') }
}

fn fct_same(a cx.Node, b cx.Node, what string) int {
	ia := fct_ix(a)
	ib := fct_ix(b)
	mut rows := 0
	mut refused := 0
	for qt in fct_queries {
		q := fct_q(qt)
		for scoring in ['tf-idf', 'bm25'] {
			for boost in [0.25, 0.0] {
				for lim in [[-1, 0, 0], [5, 0, 0], [7, 3, 0], [-1, 0, 1]] {
					opts := FtSearchOpts{
						scoring:         scoring
						proximity_boost: boost
						limit:           lim[0]
						offset:          lim[1]
						min_score:       if lim[2] == 1 { 0.05 } else { 0.0 }
						doc_index:       lim[2] == 1
					}
					want := ft_search_impl(ia, q, opts)
					got := ft_search_impl(ib, q, opts)
					assert render_canonical(got) == render_canonical(want), '${what} `${qt}` ${scoring} boost=${boost} lim=${lim}:\n  got  ${render_canonical(got)}\n  want ${render_canonical(want)}'
					if is_err_value(want) {
						refused++
					} else {
						rows += (ft_seq_items(want) or { []cx.Node{} }).len
					}
				}
			}
		}
		pa, ea := ft_match_places(ia, q)
		pb, eb := ft_match_places(ib, q)
		assert pa == pb && render_canonical(ea) == render_canonical(eb), '${what} places `${qt}`'
		sa := ft_index_stats(a, q) or { FtStats{} }
		sb := ft_index_stats(b, q) or { FtStats{} }
		assert sa.live == sb.live && sa.total_len == sb.total_len && sa.df == sb.df, '${what} stats `${qt}`'
	}
	assert refused == 2 * 16, '${what}: only the two unindexed-field queries refuse (${refused})'
	return rows
}

fn test_the_compact_index_answers_every_query_as_the_index() {
	a, b := fct_pair(700, fn (i int) bool {
		return false
	})
	ia := fct_ix(a)
	ib := fct_ix(b)
	assert ia.docs.len == ib.dead.len && ia.live == ib.live && ia.total_len == ib.total_len
	assert ia.df == ib.df && ia.fields == ib.fields && ia.field_docs == ib.field_docs
	rows := fct_same(a, b, 'whole')
	assert rows > 20000, 'the corpus answers the queries (${rows} rows)'
}

fn test_removed_places_leave_every_search_and_the_statistics() {
	a, b := fct_pair(700, fn (i int) bool {
		return i % 7 == 2 || i % 13 == 0
	})
	ia := fct_ix(a)
	ib := fct_ix(b)
	assert ia.live == ib.live && ia.total_len == ib.total_len && ia.df == ib.df
	assert ia.field_docs == ib.field_docs
	fct_same(a, b, 'removed')
	// appends after the removals keep both in step (an id-less document's id
	// is its live ordinal)
	for i in 700 .. 760 {
		d := fct_doc(i)
		na := ft_index_add(a, d) or { panic('a') }
		nb := ft_index_add(b, d) or { panic('b') }
		assert na == nb
	}
	fct_same(a, b, 'appended')
}

fn test_the_compact_bytes_read_back_to_the_same_answers() {
	_, b := fct_pair(500, fn (i int) bool {
		return i % 9 == 4
	})
	ib := fct_ix(b)
	bytes := ft_index_encode(b) or { panic('encode') }
	assert bytes[..5].bytestr() == 'CXFT3'
	c := ft_index_decode(bytes) or { panic('decode: ${err}') }
	assert ft_index_is_compact(c)
	ic := ft_index_of(c) or { panic('c') }
	assert ic.live == ib.live && ic.total_len == ib.total_len && ic.df == ib.df
	assert ic.fields == ib.fields, 'fields ${ic.fields} vs ${ib.fields}'
	assert fct_nz(ic.field_docs) == fct_nz(ib.field_docs), 'field docs ${ic.field_docs} vs ${ib.field_docs}'
	assert ic.dead == ib.dead
	fct_same(b, c, 'decoded')
	// and it encodes to the same bytes
	again := ft_index_encode(c) or { panic('encode') }
	assert again == bytes
}

// the compact form holds a document's tokens as term numbers: its bytes are
// a fraction of the Index's encoding of the same documents, which keeps
// every slot's term number too (no per-document map or string)
fn test_the_compact_form_is_bytes_not_maps() {
	a, b := fct_pair(2000, fn (i int) bool {
		return false
	})
	ia := fct_ix(a)
	ib := fct_ix(b)
	c := ib.compact
	mut post := 0
	for p in c.post {
		post += p.len
	}
	enc := ft_index_encode(a) or { panic('encode') }
	// records + positional postings within three times the plain encoding
	// (which keeps the slot streams once, no postings)
	assert c.heap.len + post < 3 * enc.len, 'heap ${c.heap.len} + postings ${post} vs encoding ${enc.len}'
	assert ia.docs.len == 2000 && ib.docs.len == 0
}

// ft.md §6a Segments: an Index sealed into segments as it grows (each image
// held apart from the heap, as a store maps its file), with removals and
// appends across the seals, answers as the Index; its manifest over the same
// images reads back to the same answers, and so does the bytes form
fn test_sealed_segments_answer_as_the_index() {
	mut docs := []cx.Node{}
	for i in 0 .. 650 {
		docs << fct_doc(i)
	}
	a := ft_build_index([]cx.Node{}, FtBuildOpts{})
	b := ft_build_compact_index(FtBuildOpts{})
	mut imgs := [][]u8{}
	for i, d in docs {
		ft_index_add(a, d) or { panic('a') }
		ft_index_add(b, d) or { panic('b') }
		if i % 7 == 3 && i > 40 {
			assert ft_index_remove(a, i - 37) == ft_index_remove(b, i - 37)
		}
		if i % 97 == 96 {
			img := ft_compact_hot_segment(b) or { panic('seal') }
			held := img.clone()
			ft_compact_attach(b, held) or { panic('attach: ${err}') }
			imgs << held
		}
	}
	ns, hot := ft_compact_segments(b)
	assert ns == 6 && hot == 650 - 6 * 97, '${ns} segments, ${hot} hot'
	assert fct_ix(b).compact.heap.len < fct_ix(a).docs.len * 200
	fct_same(a, b, 'sealed')
	// the six merged into one, then answered alike
	b2 := ft_compact_open(ft_compact_manifest(b) or { panic('m') }, imgs) or { panic('reopen') }
	merged := ft_compact_merged_segment(b2) or { panic('merge') }
	ft_compact_replace_segments(b2, merged.clone()) or { panic('replace: ${err}') }
	n2, _ := ft_compact_segments(b2)
	assert n2 == 1
	fct_same(a, b2, 'merged')
	// a removal of a sealed place, after the seal
	assert ft_index_remove(a, 5) && ft_index_remove(b, 5)
	fct_same(a, b, 'sealed, a sealed place removed')
	man := ft_compact_manifest(b) or { panic('manifest') }
	c := ft_compact_open(man, imgs) or { panic('open: ${err}') }
	fct_same(a, c, 'manifest')
	ic := fct_ix(c)
	ib := fct_ix(b)
	assert ic.live == ib.live && ic.total_len == ib.total_len && ic.df == ib.df && ic.dead == ib.dead
	assert ic.field_docs == ib.field_docs && ic.fields == ib.fields
	// it grows on: appends and a seal after the reopen
	for i in 650 .. 700 {
		d := fct_doc(i)
		ft_index_add(a, d) or { panic('a') }
		ft_index_add(c, d) or { panic('c') }
	}
	img := ft_compact_hot_segment(c) or { panic('seal') }
	ft_compact_attach(c, img.clone()) or { panic('attach') }
	fct_same(a, c, 'reopened, grown, sealed')
	bytes := ft_index_encode(c) or { panic('encode') }
	e := ft_index_decode(bytes) or { panic('decode') }
	fct_same(a, e, 'bytes of a sealed Index')
	// an image that is not the hot places is refused
	assert ft_compact_hot_segment(c) == none
	ft_compact_attach(c, img) or { return }
	assert false, 'attached a segment twice'
}

// FctSink keeps what ft_compact_merged_segment_to writes, and each write's
// size, and whether a write was a view of a segment (not built for the sink)
struct FctSink {
mut:
	got   []u8
	sizes []int
	views int
	segs  [][]u8
}

fn (mut s FctSink) write(buf []u8) !int {
	s.got << buf
	mut view := false
	for img in s.segs {
		if buf.len > 0 && img.len > 0 && usize(buf.data) >= usize(img.data)
			&& usize(buf.data) + usize(buf.len) <= usize(img.data) + usize(img.len) {
			view = true
		}
	}
	if view {
		s.views++
	} else {
		s.sizes << buf.len
	}
	return buf.len
}

// ft.md §6a Segments: the merge streams — the image written to a sink is
// ft_compact_merged_segment's byte for byte, and nothing the sink receives
// was built larger than the 64 KB buffer: every large piece is a view of a
// segment's own bytes (the records, the postings blocks)
fn test_the_merged_segment_streams_to_a_sink_without_an_image() {
	b := ft_build_compact_index(FtBuildOpts{})
	mut imgs := [][]u8{}
	for i in 0 .. 3000 {
		ft_index_add(b, fct_doc(i)) or { panic('b') }
		if i % 11 == 5 && i > 60 {
			assert ft_index_remove(b, i - 53)
		}
		if i % 401 == 400 {
			img := ft_compact_hot_segment(b) or { panic('seal') }
			held := img.clone()
			ft_compact_attach(b, held) or { panic('attach: ${err}') }
			imgs << held
		}
	}
	ns, _ := ft_compact_segments(b)
	assert ns == 7
	want := ft_compact_merged_segment(b) or { panic('merge') }
	mut s := FctSink{
		segs: imgs
	}
	assert ft_compact_merged_segment_to(b, mut s) or { panic('to: ${err}') }
	assert s.got.len == want.len, 'streamed ${s.got.len} bytes, the image ${want.len}'
	assert s.got == want
	assert s.views > 0
	for n in s.sizes {
		assert n <= 65536, 'a ${n}-byte piece was built for the sink'
	}
	assert want.len > 3 * 65536, 'the image (${want.len} bytes) is past the buffer'
	// one segment: nothing to merge, nothing written
	one := ft_build_compact_index(FtBuildOpts{})
	ft_index_add(one, fct_doc(1)) or { panic('one') }
	mut s1 := FctSink{}
	assert !(ft_compact_merged_segment_to(one, mut s1) or { panic('one: ${err}') })
	assert s1.got.len == 0
}
