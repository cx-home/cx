module code

import cx

// ft_postings_test.v — ft.md §6 (cx-platform-store#39): a search evaluates
// only the documents its query's postings admit — a superset of the matching
// ones, in document order — so every query form answers exactly what
// evaluating every document answers (results, scores, hit counts, order,
// offset/limit, the field error), under both scoring modes and with the
// proximity boost on and off; and the documents visited are those holding
// the query's terms, not the corpus.

// ref_ft_search is the search as it read before the postings: every document
// evaluated, then the stable order by score.
fn ref_ft_search(idx &FtIndex, query cx.Node, opts FtSearchOpts) cx.Node {
	clauses, qerr := ft_query_from_element(query)
	if qerr != '' {
		return mk_err('cx-err:CXER1205', 'E_FT_QUERY_SHAPE: ${qerr}')
	}
	if clauses.len == 0 {
		return ft_seq([]cx.Node{})
	}
	p := ft_pipeline_for_search(idx)
	mut fields_avail := map[string]bool{}
	for f in idx.fields {
		fields_avail[f] = true
	}
	mut pos_terms := []string{}
	ft_collect_positive_terms(clauses, p, mut pos_terms)
	mut matches := []FtMatch{}
	for di in 0 .. idx.docs.len {
		matched, hits, ferr := ft_eval_clause_list(idx, di, clauses, p, '', fields_avail)
		if ferr != '' {
			return mk_err('cx-err:CXER1202', 'E_FT_FIELD_NOT_INDEXED: field "${ferr}" not in index')
		}
		if !matched {
			continue
		}
		mut sc := ft_score(idx, di, pos_terms, opts.scoring)
		if opts.proximity_boost > 0 && pos_terms.len >= 2 {
			mut lists := [][]int{}
			mut all_present := true
			for t in pos_terms {
				ps := idx.docs[di].positions[t] or {
					all_present = false
					break
				}
				lists << ps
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
		matches << FtMatch{
			doc_idx: di
			score:   sc
			matches: hits
		}
	}
	for i in 0 .. matches.len {
		for j in 0 .. matches.len - 1 - i {
			if matches[j].score < matches[j + 1].score {
				matches[j], matches[j + 1] = matches[j + 1], matches[j]
			}
		}
	}
	mut out := []cx.Node{}
	mut emitted := 0
	start := if opts.offset < 0 { 0 } else { opts.offset }
	for k in start .. matches.len {
		if opts.limit >= 0 && emitted >= opts.limit {
			break
		}
		m := matches[k]
		out << ft_result_element(idx.docs[m.doc_idx].id, m.score, m.matches)
		emitted++
	}
	return ft_seq(out)
}

const fpt_words = ['database', 'server', 'query', 'index', 'storage', 'engine', 'postgres', 'mysql', 'mongodb',
	'running', 'runs', 'ran', 'customer', 'support', 'invoice', 'state', 'art', 'graph', 'search', 'rank']

// document i: a title, a body and a tag, drawn from the vocabulary by a fixed
// recurrence (stopwords between some words, so positions skip)
fn fpt_doc(i int) cx.Node {
	mut x := u32(i) * u32(2654435761) + 12345
	mut title := []string{}
	for _ in 0 .. 3 {
		x = x * 1103515245 + 12345
		title << fpt_words[int((x >> 8) % u32(fpt_words.len))]
	}
	mut body := []string{}
	for k in 0 .. 12 {
		x = x * 1103515245 + 12345
		body << fpt_words[int((x >> 8) % u32(fpt_words.len))]
		if k % 4 == 1 {
			body << 'of the'
		}
	}
	text := '[doc id=d${i} [title "${title.join(' ')}"] [body "${body.join(' ')}"] [tag "${fpt_words[i % fpt_words.len]}"]]'
	return fpt_q(text)
}

fn fpt_q(text string) cx.Node {
	doc := cx.parse(text) or { panic('parse ${text}: ${err}') }
	el := doc.root() or { panic('no root: ${text}') }
	return fpt_strings(cx.mk_element(el))
}

// fpt_strings: the element with each text item a string value, as code
// builds a [query …] (data text is not a string scalar)
fn fpt_strings(n cx.Node) cx.Node {
	if !n.is_element() {
		return n
	}
	e := n.element()
	mut items := []cx.Node{}
	for it in e.items {
		if it.is_element() {
			items << fpt_strings(it)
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

const fpt_queries = [
	'[query [term "database"]]',
	'[query [term "Databases"]]',
	'[query [term "the"]]',
	'[query [term "nothere"]]',
	'[query [phrase "customer support"]]',
	'[query [phrase "state art"]]',
	'[query [phrase slop=2 "state art"]]',
	'[query [phrase "the"]]',
	'[query [near n=3 [term "query"] [term "index"]]]',
	'[query [near n=5 ordered=true [term "engine"] [phrase "postgres mysql"]]]',
	'[query [field name="title" [term "graph"]]]',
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

fn test_every_query_form_answers_the_full_scan() {
	mut docs := []cx.Node{}
	for i in 0 .. 400 {
		docs << fpt_doc(i)
	}
	idx := ft_index_of(ft_build_index(docs, FtBuildOpts{})) or { panic('index') }
	mut answered := 0
	mut refused := 0
	for qt in fpt_queries {
		q := fpt_q(qt)
		full := ft_search_impl(idx, q, FtSearchOpts{ limit: -1 })
		if is_err_value(full) {
			refused++
		} else {
			answered += (ft_seq_items(full) or { []cx.Node{} }).len
		}
		for scoring in ['tf-idf', 'bm25'] {
			for boost in [0.25, 0.0] {
				for lim in [[-1, 0], [5, 0], [7, 3]] {
					opts := FtSearchOpts{
						scoring:         scoring
						proximity_boost: boost
						limit:           lim[0]
						offset:          lim[1]
					}
					got := render_canonical(ft_search_impl(idx, q, opts))
					want := render_canonical(ref_ft_search(idx, q, opts))
					assert got == want, '`${qt}` ${scoring} boost=${boost} limit=${lim}:\n  got  ${got}\n  want ${want}'
				}
			}
		}
	}
	// the corpus answers the queries (not a comparison of two empty answers):
	// only the two unindexed-field queries refuse
	assert refused == 2, 'refused ${refused}'
	assert answered > 1000, 'rows answered ${answered}'
}

// an empty index answers no field error: the scan visits no document
fn test_an_empty_index_raises_no_field_error() {
	idx := ft_index_of(ft_build_index([]cx.Node{}, FtBuildOpts{})) or { panic('index') }
	q := fpt_q('[query [field name="nofield" [term "x"]]]')
	assert render_canonical(ft_search_impl(idx, q, FtSearchOpts{})) == render_canonical(ref_ft_search(idx,
		q, FtSearchOpts{}))
}

fn fpt_cands(idx &FtIndex, qt string) FtCand {
	clauses, _ := ft_query_from_element(fpt_q(qt))
	return ft_clause_cands(idx, clauses, ft_pipeline_for_search(idx), '')
}

// the documents a query visits are those its postings admit: a term's are
// the documents holding it; a phrase's those holding all its terms; an `any`
// their union; a negation alone is every document
fn test_the_visit_is_the_postings_not_the_corpus() {
	mut docs := []cx.Node{}
	for i in 0 .. 400 {
		docs << fpt_doc(i)
	}
	docs << fpt_q('[doc id=rare [title "zyzzyva"] [body "zyzzyva quux"]]')
	idx := ft_index_of(ft_build_index(docs, FtBuildOpts{})) or { panic('index') }
	c1 := fpt_cands(idx, '[query [term "zyzzyva"]]')
	assert !c1.all && c1.docs == [400], 'a rare term visits its one document: ${c1.docs}'
	c2 := fpt_cands(idx, '[query [phrase "zyzzyva quux"]]')
	assert !c2.all && c2.docs == [400]
	c3 := fpt_cands(idx, '[query [field name="title" [term "zyzzyva"]]]')
	assert !c3.all && c3.docs == [400]
	c4 := fpt_cands(idx, '[query [field name="tag" [term "zyzzyva"]]]')
	assert !c4.all && c4.docs.len == 0, 'not in that field: ${c4.docs}'
	db := idx.postings['databas'] or { []int{} }
	assert db.len > 0 && db.len < 400
	c5 := fpt_cands(idx, '[query [term "database"]]')
	assert !c5.all && c5.docs == db
	c6 := fpt_cands(idx, '[query [any [term "zyzzyva"] [term "database"]]]')
	assert !c6.all && c6.docs.len == db.len + 1
	c7 := fpt_cands(idx, '[query [all [term "zyzzyva"] [term "database"]]]')
	assert !c7.all && c7.docs.len == 0
	c8 := fpt_cands(idx, '[query [none [term "database"]]]')
	assert c8.all, 'a negation alone is unbounded'
	c9 := fpt_cands(idx, '[query [all [none [term "database"]] [term "zyzzyva"]]]')
	assert !c9.all && c9.docs == [400]
	c10 := fpt_cands(idx, '[query [term "the"]]')
	assert !c10.all && c10.docs.len == 0, 'a stopword term matches nothing'
}

// ft.md §6 maintenance: an Index that documents were added to and removed
// from answers every query form as an Index built over its live documents,
// in order — results, ids (an id-less document's live ordinal), scores, hit
// counts, the field error once no live document holds the field — and its
// stats are that Index's.
fn test_added_and_removed_documents_answer_as_a_fresh_index() {
	mut all := []cx.Node{}
	for i in 0 .. 240 {
		all << fpt_doc(i)
	}
	// id-less documents, and one whose `note` field no other document holds
	for i in 0 .. 20 {
		all << fpt_q('[doc [title "${fpt_words[i]} ${fpt_words[(i * 7) % fpt_words.len]}"] [body "state of the art ${fpt_words[(i * 3) % fpt_words.len]}"]]')
	}
	all << fpt_q('[doc id=noted [note "invoice graph"] [body "rank"]]')
	idx_node := ft_build_index(all[..100], FtBuildOpts{})
	mut live := []bool{len: all.len}
	for i in 0 .. 100 {
		live[i] = true
	}
	mut di_of := []int{len: all.len, init: index}
	for i in 100 .. all.len {
		di := ft_index_add(idx_node, all[i]) or { panic('add') }
		di_of[i] = di
		live[i] = true
	}
	queries := fpt_queries.clone()
	mut qs := queries.clone()
	qs << '[query [field name="note" [term "invoice"]]]'
	qs << '[query [phrase slop=2 "state art"]]'
	// phases: after the adds; after removing every 3rd document and the
	// id-less ones' first half; after removing the only `note` holder; then
	// adding some back (they come last)
	for phase in 0 .. 4 {
		if phase == 1 {
			for i in 0 .. all.len {
				if (i % 3 == 0 || (i >= 240 && i < 250)) && live[i] {
					assert ft_index_remove(idx_node, di_of[i])
					live[i] = false
				}
			}
			assert !ft_index_remove(idx_node, di_of[0]), 'a removed document is not removed twice'
		}
		if phase == 2 {
			assert ft_index_remove(idx_node, di_of[all.len - 1])
			live[all.len - 1] = false
		}
		if phase == 3 {
			mut order := []int{}
			for i in 0 .. all.len {
				if live[i] {
					order << i
				}
			}
			for i in [3, 6, 241, all.len - 1] {
				di_of[i] = ft_index_add(idx_node, all[i]) or { panic('re-add') }
				live[i] = true
				order << i
			}
			fresh_docs := order.map(all[it])
			fresh := ft_build_index(fresh_docs, FtBuildOpts{})
			fpt_same(idx_node, fresh, qs, 'phase ${phase}')
			continue
		}
		mut fresh_docs := []cx.Node{}
		for i in 0 .. all.len {
			if live[i] {
				fresh_docs << all[i]
			}
		}
		fresh := ft_build_index(fresh_docs, FtBuildOpts{})
		fpt_same(idx_node, fresh, qs, 'phase ${phase}')
	}
}

fn fpt_same(a cx.Node, b cx.Node, qs []string, what string) {
	ia := ft_index_of(a) or { panic('a') }
	ib := ft_index_of(b) or { panic('b') }
	assert ia.live == ib.docs.len, '${what}: live ${ia.live} vs ${ib.docs.len}'
	assert ia.df == ib.df, '${what}: df'
	assert ia.total_len == ib.total_len, '${what}: total_len'
	assert ia.term_count == ib.term_count, '${what}: term_count'
	assert ia.fields_avail() == ib.fields_avail(), '${what}: fields ${ia.fields_avail()} vs ${ib.fields_avail()}'
	mut rows := 0
	for qt in qs {
		q := fpt_q(qt)
		for scoring in ['tf-idf', 'bm25'] {
			for lim in [[-1, 0], [4, 2]] {
				opts := FtSearchOpts{
					scoring: scoring
					limit:   lim[0]
					offset:  lim[1]
				}
				ra := ft_search_impl(ia, q, opts)
				got := render_canonical(ra)
				want := render_canonical(ft_search_impl(ib, q, opts))
				assert got == want, '${what} `${qt}` ${scoring} ${lim}:\n  got  ${got}\n  want ${want}'
				rows += (ft_seq_items(ra) or { []cx.Node{} }).len
			}
		}
	}
	assert rows > 500, '${what}: rows ${rows}'
}

// ft.md §6: an Index through its bytes answers every search as before —
// with removed documents in place (later positions unchanged), id-less
// documents, fields — and a document added after decoding lands as it would
// have; malformed bytes are refused, never a partial Index.
fn test_an_index_through_its_bytes_answers_as_before() {
	mut all := []cx.Node{}
	for i in 0 .. 150 {
		all << fpt_doc(i)
	}
	for i in 0 .. 10 {
		all << fpt_q('[doc [title "${fpt_words[i]}"] [body "state of the art ${fpt_words[(i * 3) % fpt_words.len]}"]]')
	}
	a := ft_build_index(all, FtBuildOpts{})
	for di in [0, 5, 77, 152] {
		assert ft_index_remove(a, di)
	}
	bytes := ft_index_encode(a) or { panic('encode') }
	b := ft_index_decode(bytes) or { panic('decode: ${err}') }
	mut qs := fpt_queries.clone()
	qs << '[query [phrase slop=2 "state art"]]'
	fpt_same2(a, b, qs, 'decoded')
	ib := ft_index_of(b) or { panic('b') }
	assert ib.docs.len == 160 && ib.live == 156 && ib.dead[77], 'positions kept'
	extra := fpt_q('[doc id=later [title "zyzzyva graph"]]')
	assert ft_index_add(a, extra) or { -1 } == 160
	assert ft_index_add(b, extra) or { -1 } == 160
	fpt_same2(a, b, qs, 'added after decode')
	// stopwords and options travel
	c := ft_build_index(all[..40], FtBuildOpts{
		case_sensitive: true
		stemmer:        'none'
		min_token_len:  3
	})
	cb := ft_index_decode(ft_index_encode(c) or { panic('encode') }) or { panic('decode') }
	fpt_same2(c, cb, qs, 'options')
	for bad in [bytes[..bytes.len - 1], bytes[..10], 'XXXX'.bytes(), []u8{}] {
		if _ := ft_index_decode(bad) {
			assert false, 'malformed bytes (${bad.len}) decoded'
		}
	}
}

fn fpt_same2(a cx.Node, b cx.Node, qs []string, what string) {
	ia := ft_index_of(a) or { panic('a') }
	ib := ft_index_of(b) or { panic('b') }
	assert ia.live == ib.live && ia.df == ib.df && ia.total_len == ib.total_len
		&& ia.term_count == ib.term_count && ia.fields_avail() == ib.fields_avail(), '${what}: stats'
	for qt in qs {
		q := fpt_q(qt)
		for scoring in ['tf-idf', 'bm25'] {
			opts := FtSearchOpts{
				scoring: scoring
				limit:   -1
			}
			got := render_canonical(ft_search_impl(ib, q, opts))
			want := render_canonical(ft_search_impl(ia, q, opts))
			assert got == want, '${what} `${qt}` ${scoring}:\n  got  ${got}\n  want ${want}'
		}
	}
}

// ft.md §6 (cx-platform-store#39's index size): a field whose text is a run of
// its document's stream is kept as that run, a field that is not (a name met
// twice, apart) as its own stream; both decode to the field streams the Index
// built — stopwords elided in place, text between fields, a field the Index
// does not keep — and the bytes hold each kept field's tokens once, not twice.
fn test_an_index_keeps_each_field_once_in_its_bytes() {
	mut all := []cx.Node{}
	for i in 0 .. 150 {
		all << fpt_doc(i)
	}
	all << fpt_q('[doc [title "the art of the state"] "loose text between" [body "of the state and the art"]]')
	all << fpt_q('[doc [title "first half"] [body "middle words here"] [title "second half"]]')
	all << fpt_q('[doc [title ""] [body "only a body"]]')
	for opts in [FtBuildOpts{}, FtBuildOpts{
		fields_auto: false
		fields:      ['body']
	}] {
		a := ft_build_index(all, opts)
		bytes := ft_index_encode(a) or { panic('encode') }
		b := ft_index_decode(bytes) or { panic('decode: ${err}') }
		ia := ft_index_of(a) or { panic('a') }
		ib := ft_index_of(b) or { panic('b') }
		mut stream := 0
		mut fields := 0
		for di, d in ia.docs {
			assert ib.docs[di].slots == d.slots, 'doc ${di} slots'
			assert ib.docs[di].field_slots == d.field_slots, 'doc ${di} fields: ${ib.docs[di].field_slots} vs ${d.field_slots}'
			assert ib.docs[di].field_tokens == d.field_tokens, 'doc ${di} field tokens'
			stream += d.slots.len
			for _, fs in d.field_slots {
				fields += fs.len
			}
		}
		assert fields > stream / 2, 'the corpus has fields (${fields} of ${stream})'
		mut dict := 0
		for t, _ in ia.df {
			dict += t.len + 1
		}
		// every slot at most two bytes, plus the dictionary, the header and a
		// few bytes per document and field: the fields add no stream of their own
		assert bytes.len < 2 * stream + dict + 8 * ia.docs.len + 256, 'bytes ${bytes.len}, stream ${stream}, dict ${dict}'
		mut qs := fpt_queries.clone()
		qs << '[query [field name="title" [term "half"]]]'
		qs << '[query [field name="body" [phrase "state and"]]]'
		fpt_same2(a, b, qs, 'fields once')
	}
}

// ft.md §6: a search runs its query's text through the pipeline once —
// ft_prepare_terms keeps each keyword's terms and each phrase's terms and
// slot offsets on the query node — and evaluating a document reads those
// terms, never the pipeline again (before, every candidate re-ran it per
// term, the stopword table rebuilt each time). Evaluated with a pipeline that
// would read the text otherwise (no stemming, case kept, no stopwords), the
// prepared query matches exactly what the unprepared one matches under the
// index's own pipeline, on every document and every query form.
fn test_a_search_runs_its_query_pipeline_once() {
	mut docs := []cx.Node{}
	for i in 0 .. 120 {
		docs << fpt_doc(i)
	}
	idx := ft_index_of(ft_build_index(docs, FtBuildOpts{})) or { panic('index') }
	p := ft_pipeline_for_search(idx)
	other := FtPipeline{
		language:       p.language
		case_sensitive: true
		stem_lang:      'none'
		stopwords_mode: 'none'
		min_token_len:  p.min_token_len
	}
	fields_avail := idx.fields_avail()
	mut differs := 0
	for qt in fpt_queries {
		clauses, qerr := ft_query_from_element(fpt_q(qt))
		if qerr != '' {
			continue
		}
		mut prepared, _ := ft_query_from_element(fpt_q(qt))
		ft_prepare_terms(mut prepared, p)
		for di in 0 .. idx.docs.len {
			wm, wh, we := ft_eval_clause_list(idx, di, clauses, p, '', fields_avail)
			gm, gh, ge := ft_eval_clause_list(idx, di, prepared, other, '', fields_avail)
			assert gm == wm && gh == wh && ge == we, '`${qt}` doc ${di}: prepared ${gm}/${gh}/${ge} vs ${wm}/${wh}/${we}'
			om, _, _ := ft_eval_clause_list(idx, di, clauses, other, '', fields_avail)
			if om != wm {
				differs++
			}
		}
	}
	assert differs > 0, 'the other pipeline must read some query differently, or this test proves nothing'
}

// distributed_store.md §5.5 Ranked text: a corpus split over three Indexes
// (a store over three groups) — each Index's statistics for the query
// (ft_index_stats) summed, and each Index searched with the sums
// (FtSearchOpts.stats) — answers the one Index's results: the same documents,
// scores and hit counts, in the same order once merged by score (ties by
// document order), under both scoring modes and with the proximity boost on
// and off.
fn test_three_indexes_scored_with_their_summed_statistics_answer_the_one_index() {
	mut docs := []cx.Node{}
	mut parts := [][]cx.Node{len: 3}
	for i in 0 .. 400 {
		d := fpt_doc(i)
		docs << d
		parts[(i * 7 + i / 5) % 3] << d
	}
	whole := ft_build_index(docs, FtBuildOpts{})
	idx := ft_index_of(whole) or { panic('index') }
	pidx := parts.map(ft_build_index(it, FtBuildOpts{}))
	mut compared := 0
	for qt in fpt_queries {
		q := fpt_q(qt)
		for scoring in ['tf-idf', 'bm25'] {
			for boost in [0.25, 0.0] {
				full := ft_search_impl(idx, q, FtSearchOpts{
					scoring:         scoring
					proximity_boost: boost
					limit:           -1
				})
				if is_err_value(full) {
					continue
				}
				mut sum := FtStats{}
				for p in pidx {
					st := ft_index_stats(p, q) or { panic('stats `${qt}`') }
					sum.live += st.live
					sum.total_len += st.total_len
					for t, n in st.df {
						sum.df[t] = (sum.df[t] or { 0 }) + n
					}
				}
				mut merged := []cx.Node{}
				for p in pidx {
					pi := ft_index_of(p) or { panic('index') }
					got := ft_search_impl(pi, q, FtSearchOpts{
						scoring:         scoring
						proximity_boost: boost
						limit:           -1
						stats:           &sum
					})
					merged << ft_seq_items(got) or { panic('`${qt}`: ${render_canonical(got)}') }
				}
				merged.sort_with_compare(fn (a &cx.Node, b &cx.Node) int {
					sa := a.element().attr('score').f64()
					sb := b.element().attr('score').f64()
					if sa != sb {
						return if sa > sb { -1 } else { 1 }
					}
					return a.element().attr('doc-id')[1..].int() - b.element().attr('doc-id')[1..].int()
				})
				want := render_canonical(full)
				assert render_canonical(ft_seq(merged)) == want, '`${qt}` ${scoring} boost=${boost}'
				compared += merged.len
			}
		}
	}
	assert compared > 4000, 'rows compared ${compared}'
	// without the summed statistics a part scores with its own: not the one
	// Index's scores
	q := fpt_q('[query [term "database"]]')
	p0 := ft_index_of(pidx[0]) or { panic('index') }
	own := ft_seq_items(ft_search_impl(p0, q, FtSearchOpts{ limit: 1 })) or { panic('own') }
	one := ft_seq_items(ft_search_impl(idx, q, FtSearchOpts{ limit: -1 })) or { panic('one') }
	id := own[0].element().attr('doc-id')
	same := one.filter(it.element().attr('doc-id') == id)
	assert same.len == 1 && same[0].element().attr('score') != own[0].element().attr('score')
	// doc_index: each result names its document's place in the Index
	for r in ft_seq_items(ft_search_impl(p0, q, FtSearchOpts{ limit: -1, doc_index: true })) or {
		panic('doc-index')
	} {
		di := r.element().attr('doc-index').int()
		assert p0.doc_id_of(di) == r.element().attr('doc-id')
	}
}

// cx-platform-store#44 (store.md §6.5b with query:): a facet over a text query's
// documents needs only which places match — ft_match_places answers them in
// place order, without scores, order or result elements: the doc-index set the
// search with no limit answers, removed documents in neither, the same refusal.
fn test_the_places_a_query_matches_are_the_unlimited_search_s() {
	mut docs := []cx.Node{}
	for i in 0 .. 400 {
		docs << fpt_doc(i)
	}
	idx_node := ft_build_index(docs, FtBuildOpts{})
	for i in 0 .. 400 {
		if i % 5 == 0 {
			assert ft_index_remove(idx_node, i)
		}
	}
	// two removed documents added back: their new places come last
	for i in [0, 5] {
		di := ft_index_add(idx_node, docs[i]) or { panic('re-add') }
		assert di >= 400
	}
	idx := ft_index_of(idx_node) or { panic('index') }
	mut nonempty := 0
	mut qs := fpt_queries.clone()
	qs << ['[query [term "database" "graph"]]', '[query [term "engine"]]', '[query [term "Running"]]']
	for qt in qs {
		q := fpt_q(qt)
		full := ft_search_impl(idx, q, FtSearchOpts{
			limit:     -1
			doc_index: true
		})
		got, qerr := ft_match_places(idx, q)
		if is_err_value(full) {
			assert is_err_value(qerr), '`${qt}`: the search refuses, the places answer ${got}'
			assert err_code_of(qerr) == err_code_of(full), qt
			continue
		}
		assert !is_err_value(qerr), '`${qt}`: ${err_code_of(qerr)}'
		mut want := []int{}
		for r in full.element().items {
			for a in r.element().attrs {
				if a.name == 'doc-index' {
					want << int(cx.scalar_value_str_public(a.value).i64())
				}
			}
		}
		want.sort()
		assert got == want, '`${qt}`: places ${got.len} vs the search ${want.len}'
		for k in 1 .. got.len {
			assert got[k - 1] < got[k], '`${qt}`: place order'
		}
		for p in got {
			assert p >= 400 || p % 5 != 0, '`${qt}`: removed place ${p}'
		}
		if got.len > 0 {
			nonempty++
		}
	}
	assert nonempty >= 10, 'only ${nonempty} queries match anything'
}
