module code

import cx
import os
import time

// ft_compact_million_test.v — cx-platform-store#63 (text phrase) and #64 (text
// proximity) on cx-home/cx-platform-reference#22's corpus: 1,000,000
// documents (store-compare/corpus.cx, each a function of its number k), the
// phrase "quick brown fox" (every 97th body; 10,309 rows) and harbor within 3
// of lantern (every 89th body that is not a 97th; 11,120 rows), searched the
// way [$ft:search-store] searches a store's Index (limit 1,000,000, the
// default scoring and proximity boost). The search itself — the daemon's work
// on the row, before the reply is framed — reads under PostgreSQL JSONB's
// whole row in #22's table (phrase p50 7.0 / p99 9.2 ms; proximity p50 10.9 /
// p99 12.2 ms, MarkLogic's p99), and answers exactly the documents the corpus
// puts the phrase and the proximity in, nothing else. The Index's own bytes
// stay a fraction of PostgreSQL's whole server (293.5 MB).
//
// FTC_FORM=index builds the Index's plain form instead (the reading before the
// compact form: the red).
//
// The rows and the Index's bytes are asserted on every run. The timing bar
// (p50 / p99 against the row above, the numbers unchanged) is asserted only
// with FTC_TIMED=1: a timed bar is load-sensitive, so it is graded in a quiet
// runner cell (STREAMS measure queue), never inside a test step that shares
// the box with a gate's other steps — there the times are printed, not judged.

const fcm_vocab = ['amber', 'basin', 'cedar', 'delta', 'ember', 'fjord', 'grove', 'heath', 'inlet', 'jetty', 'knoll',
	'ledge', 'marsh', 'nook', 'orchard', 'pier', 'quarry', 'ridge', 'shoal', 'tundra', 'upland', 'valley', 'wharf',
	'yard', 'zenith', 'anvil', 'bell', 'candle', 'drum', 'easel', 'flute', 'gong', 'harp', 'ink', 'jar', 'kettle',
	'loom', 'mallet', 'needle', 'oar', 'paddle', 'quill', 'rope', 'saddle', 'trowel', 'urn', 'vane', 'wick', 'axle',
	'beam', 'cog', 'dial', 'flange', 'gear', 'hinge', 'joint', 'lever', 'nozzle', 'piston', 'rivet', 'spoke',
	'tappet', 'valve', 'winch']
const fcm_statuses = ['open', 'closed', 'held']
const fcm_n = 1000000

fn fcm_words(k i64, from i64, n i64) string {
	mut out := []string{cap: int(n)}
	for i in from .. from + n {
		out << fcm_vocab[int(((k * 2654435761 + i * 40503) % 4294967291) % 64)]
	}
	return out.join(' ')
}

fn fcm_body(k i64) string {
	rest := fcm_words(k, 10, 30)
	if k % 97 == 0 {
		return 'the quick brown fox ${rest}'
	}
	if k % 89 == 0 {
		return 'harbor stone gray lantern ${rest}'
	}
	return rest
}

fn fcm_el(name string, attrs []cx.Attribute, items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  name
		attrs: attrs
		items: items
	})
}

fn fcm_attr(name string, v string) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(v)
	}
}

// corpus.cx's cx-line for document k: [doc id= lat= lon= [status] [title]
// [body] [t s= p= o=]] (lat/lon and the triple are attributes: no text)
fn fcm_doc(k i64) cx.Node {
	id := 'd${k:07}'
	return fcm_el('doc', [fcm_attr('id', id), fcm_attr('lat', '1.000'),
		fcm_attr('lon', '1.000')], [
		fcm_el('status', []cx.Attribute{}, [cx.mk_string(fcm_statuses[int(k % 3)])]),
		fcm_el('title', []cx.Attribute{}, [cx.mk_string(fcm_words(k, 1, 4))]),
		fcm_el('body', []cx.Attribute{}, [cx.mk_string(fcm_body(k))]),
		fcm_el('t', [fcm_attr('s', id), fcm_attr('p', 'cites'),
			fcm_attr('o', 'd${(k * 31 % fcm_n) + 1:07}')], []cx.Node{}),
	])
}

// compare.cx's nth-sorted: the median and the 99th
fn fcm_q(xs []f64, q f64) f64 {
	mut s := xs.clone()
	s.sort()
	return s[int(q * f64(s.len - 1))]
}

fn fcm_ids(r cx.Node) []string {
	mut out := []string{}
	for it in ft_seq_items(r) or { []cx.Node{} } {
		for a in it.element().attrs {
			if a.name == 'doc-id' {
				out << cx.scalar_value_str_public(a.value)
			}
		}
	}
	out.sort()
	return out
}

fn test_phrase_and_proximity_over_a_million_documents_read_under_the_postgresql_row() {
	plain := os.getenv('FTC_FORM') == 'index'
	timed := os.getenv('FTC_TIMED') == '1'
	sw := time.new_stopwatch()
	node := if plain {
		ft_build_index([]cx.Node{}, FtBuildOpts{})
	} else {
		ft_build_compact_index(FtBuildOpts{})
	}
	for k in 1 .. fcm_n + 1 {
		ft_index_add(node, fcm_doc(k)) or { panic('add ${k}') }
	}
	idx := ft_index_of(node) or { panic('index') }
	eprintln('built ${fcm_n} documents in ${sw.elapsed().milliseconds()} ms (${if plain {
		'plain'
	} else {
		'compact'
	}})')
	if !plain {
		mut post := 0
		for p in idx.compact.post {
			post += p.len
		}
		bytes := idx.compact.heap.len + post + idx.compact.at.len * 8 + idx.dead.len * 9
		eprintln('compact: records ${idx.compact.heap.len} B, postings ${post} B, places ${idx.compact.at.len}, ${bytes / 1048576} MB in all')
		assert bytes < 256 * 1048576, 'the Index is ${bytes} bytes'
	}
	phrase := fcm_el('query', []cx.Attribute{}, [
		fcm_el('phrase', []cx.Attribute{}, [cx.mk_string('quick brown fox')]),
	])
	near := fcm_el('query', []cx.Attribute{}, [
		fcm_el('near', [cx.Attribute{
			name:  'n'
			value: cx.sv_of(i64(3))
		}], [fcm_el('term', []cx.Attribute{}, [cx.mk_string('harbor')]),
			fcm_el('term', []cx.Attribute{}, [cx.mk_string('lantern')])]),
	])
	mut want_p := []string{}
	mut want_n := []string{}
	for k in 1 .. fcm_n + 1 {
		if k % 97 == 0 {
			want_p << 'd${k:07}'
		} else if k % 89 == 0 {
			want_n << 'd${k:07}'
		}
	}
	want_p.sort()
	want_n.sort()
	for row in [['phrase', '7.0', '9.2'], ['near', '10.9', '12.2']] {
		q := if row[0] == 'phrase' { phrase } else { near }
		mut ms := []f64{}
		mut last := cx.mk_null()
		for _ in 0 .. 20 {
			t := time.new_stopwatch()
			if plain {
				last = ft_search_impl(idx, q, FtSearchOpts{
					limit: fcm_n
				})
			} else {
				// the daemon's work on a packed ft-search: the rows, no elements
				rows, _ := ft_search_rows(node, q, FtSearchOpts{
					limit: fcm_n
				}) or { panic('rows') }
				assert rows.len > 0
			}
			ms << f64(t.elapsed().microseconds()) / 1000.0
		}
		if !plain {
			last = ft_search_impl(idx, q, FtSearchOpts{
				limit: fcm_n
			})
		}
		ids := fcm_ids(last)
		p50 := fcm_q(ms, 0.5)
		p99 := fcm_q(ms, 0.99)
		eprintln('${row[0]}: ${ids.len} rows, p50 ${p50:.2} ms, p99 ${p99:.2} ms (bar ${row[1]} / ${row[2]}, ${if timed {
			'judged'
		} else {
			'printed only: FTC_TIMED=1 judges it'
		}})')
		assert ids == if row[0] == 'phrase' { want_p } else { want_n }, '${row[0]}: ${ids.len} rows'
		if timed {
			assert p50 <= row[1].f64() && p99 <= row[2].f64(), '${row[0]}: p50 ${p50} p99 ${p99}'
		}
	}
}
