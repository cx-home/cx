module code

import cx

// ft_view_keep_422_test.v — https://github.com/cx-home/cx-core-code/issues/422 S7. After S3,
// cx.cx_text_hash_doc answers a cx.parse_view tree: a string value or a body text run whose
// bytes are a span of the source is that span (no terminator after it), and one kept value
// keeps the whole source alive. So no string the text index keeps may be a view of the text
// its document was read from: a kept view pins the source for the Index's life.
//
// The documents here are read with cx.parse_view, so their string values point into sources
// whose address ranges the test knows. Each way a document enters an Index (ft_build_index,
// ft_index_add, ft_index_doc_build + ft_index_add_built, the pre-tokenized build, a removal,
// and the compact Index the store's text index is) is run, then every string the Index holds
// is walked and those whose bytes lie inside a source are counted, by where they are kept.
// The answer must be 0 everywhere, and the Index must answer what one over cx.parse's trees
// answers (the same image, the same ids).

const v422_texts = [
	"[doc id='q0000001' lat=-52.081 [status 'closed'] [title 'paddle gong wharf nook'] [body 'yard orchard fjord spoke dial rope ink zenith pier grove']]",
	'[doc id="q0000002" [status \'held\'] [title \'flute valley marsh delta\'] [body \'nook ember rivet cog quill harp the yard and an orchard\']]',
	"[doc [title 'a document with no id'] [body 'its id is its live ordinal'] [note 'a field the first two do not hold']]",
	"[doc id=q0000004 [body 'first body'] [title 'running runs ran'] [body 'second body, joined to the first']]",
	"[doc id='q0000005' 'text with no field at all: quick brown fox']",
	"[doc id='harbor' [title 'harbor'] 'harbor']",
	"[doc id='q0000007' [title 'Numbers 1,234.56 and lantern'] 'loose text between fields' [body 'harbor near lantern']]",
]

// V422Src: the sources the view trees point into, as address ranges [lo, hi)
struct V422Src {
mut:
	srcs []string
	lo   []u64
	hi   []u64
}

fn (r V422Src) inside(s string) bool {
	if s.len == 0 {
		return false
	}
	a := u64(voidptr(s.str))
	for i in 0 .. r.lo.len {
		if a >= r.lo[i] && a < r.hi[i] {
			return true
		}
	}
	return false
}

// v422_docs: the documents read with cx.parse_view (sources each a heap string of its own,
// kept in `r`), and the same texts read with cx.parse
fn v422_docs(mut r V422Src) ([]cx.Node, []cx.Node) {
	mut views := []cx.Node{}
	mut copies := []cx.Node{}
	for t in v422_texts {
		src := t.clone()
		r.srcs << src
		r.lo << u64(voidptr(src.str))
		r.hi << u64(voidptr(src.str)) + u64(src.len)
		dv := cx.parse_view(src) or { panic('v422: parse_view ${t}: ${err}') }
		views << dv.elements[0]
		dc := cx.parse(t) or { panic('v422: parse ${t}: ${err}') }
		copies << dc.elements[0]
	}
	return views, copies
}

// v422_id_views: how many `id` attributes of the trees are views (the test's precondition: the
// trees do hold views where the Index reads its ids)
fn v422_id_views(docs []cx.Node, r V422Src) int {
	mut n := 0
	for d in docs {
		if !d.is_element() {
			continue
		}
		for a in d.element().attrs {
			if a.name == 'id' && a.value.kind() == .string_kind && r.inside(a.value.string_value()) {
				n++
			}
		}
	}
	return n
}

fn v422_add(mut c map[string]int, site string, s string, r V422Src) {
	if r.inside(s) {
		c[site] = c[site] + 1
	}
}

// v422_kept: every string the Index holds that is a view of a source, counted by where it is kept
fn v422_kept(idx &FtIndex, r V422Src) map[string]int {
	mut c := map[string]int{}
	for d in idx.docs {
		v422_add(mut c, 'docs.id', d.id, r)
		for t in d.tokens {
			v422_add(mut c, 'docs.tokens', t, r)
		}
		for t in d.slots {
			v422_add(mut c, 'docs.slots', t, r)
		}
		for k, _ in d.positions {
			v422_add(mut c, 'docs.positions(key)', k, r)
		}
		for k, ts in d.field_tokens {
			v422_add(mut c, 'docs.field_tokens(key)', k, r)
			for t in ts {
				v422_add(mut c, 'docs.field_tokens', t, r)
			}
		}
		for k, ts in d.field_slots {
			v422_add(mut c, 'docs.field_slots(key)', k, r)
			for t in ts {
				v422_add(mut c, 'docs.field_slots', t, r)
			}
		}
	}
	for k, _ in idx.df {
		v422_add(mut c, 'df(key)', k, r)
	}
	for f in idx.fields {
		v422_add(mut c, 'fields', f, r)
	}
	for k, _ in idx.postings {
		v422_add(mut c, 'postings(key)', k, r)
	}
	for k, _ in idx.fpostings {
		v422_add(mut c, 'fpostings(key)', k, r)
	}
	for k, _ in idx.field_docs {
		v422_add(mut c, 'field_docs(key)', k, r)
	}
	for k, _ in idx.field_set {
		v422_add(mut c, 'field_set(key)', k, r)
	}
	for k, _ in idx.explicit {
		v422_add(mut c, 'explicit(key)', k, r)
	}
	for k, _ in idx.stopwords_set {
		v422_add(mut c, 'stopwords_set(key)', k, r)
	}
	v422_add(mut c, 'language', idx.language, r)
	v422_add(mut c, 'stemmer', idx.stemmer, r)
	v422_add(mut c, 'stopwords_mode', idx.stopwords_mode, r)
	if !isnil(idx.compact) {
		for t in idx.compact.terms {
			v422_add(mut c, 'compact.terms', t, r)
		}
		for k, _ in idx.compact.dict {
			v422_add(mut c, 'compact.dict(key)', k, r)
		}
	}
	return c
}

fn v422_total(c map[string]int) int {
	mut n := 0
	for _, v in c {
		n += v
	}
	return n
}

fn v422_same(a []u8, b []u8) bool {
	if a.len != b.len {
		return false
	}
	for i in 0 .. a.len {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// v422_index_ways: each way a document enters an Index, over `docs`
fn v422_index_ways(docs []cx.Node) map[string]cx.Node {
	mut out := map[string]cx.Node{}
	out['build'] = ft_build_index(docs, FtBuildOpts{})
	out['build-fields'] = ft_build_index(docs, FtBuildOpts{
		fields:      ['title', 'body']
		fields_auto: false
	})
	mut toks := [][]string{}
	for d in docs {
		dt, _ := ft_doc_field_texts(d)
		toks << ft_segment(dt)
	}
	out['build-pretokenized'] = ft_build_index(docs, FtBuildOpts{
		pre_tokenized: true
		doc_tokens:    toks
	})
	add := ft_build_index([]cx.Node{}, FtBuildOpts{})
	for d in docs {
		ft_index_add(add, d) or { panic('v422: add refused') }
	}
	out['add'] = add
	built := ft_build_index([]cx.Node{}, FtBuildOpts{})
	mut bs := []FtBuilt{}
	for d in docs {
		bs << ft_index_doc_build(built, d) or { panic('v422: no build') }
	}
	for b in bs {
		ft_index_add_built(built, b) or { panic('v422: add-built refused') }
	}
	out['add-built'] = built
	rm := ft_build_index(docs, FtBuildOpts{})
	ft_index_remove(rm, 0)
	ft_index_remove(rm, 3)
	out['add-then-remove'] = rm
	cadd := ft_build_compact_index(FtBuildOpts{})
	for d in docs {
		ft_index_add(cadd, d) or { panic('v422: compact add refused') }
	}
	out['compact-add'] = cadd
	cbuilt := ft_build_compact_index(FtBuildOpts{})
	mut cbs := []FtBuilt{}
	for d in docs {
		cbs << ft_index_doc_build(cbuilt, d) or { panic('v422: no compact build') }
	}
	for b in cbs {
		ft_index_add_built(cbuilt, b) or { panic('v422: compact add-built refused') }
	}
	out['compact-add-built'] = cbuilt
	return out
}

// no string any Index keeps is a view of its document's source
fn test_the_text_index_keeps_no_view_of_a_parse_view_source() {
	mut r := V422Src{}
	views, _ := v422_docs(mut r)
	nv := v422_id_views(views, r)
	eprintln('T422S7 precondition: ${nv} of the trees\' id attributes are views of their sources')
	assert nv > 0, 'the parse_view trees hold no view at their ids: the test reads nothing'
	ways := v422_index_ways(views)
	mut total := 0
	mut lines := []string{}
	for way, node in ways {
		idx := ft_index_of(node) or { panic('v422: no index for ${way}') }
		c := v422_kept(idx, r)
		n := v422_total(c)
		total += n
		mut sites := []string{}
		for site, k in c {
			sites << '${site}=${k}'
		}
		line := 'T422S7 ${way}: ${n} kept strings inside a source ${sites}'
		eprintln(line)
		lines << line
	}
	eprintln('T422S7 total ${total}')
	assert total == 0, 'the Index keeps ${total} view strings of its documents\' sources:\n${lines.join('\n')}'
}

// the Index over the view trees answers what the one over cx.parse's trees answers
fn test_the_view_trees_index_as_the_parse_trees() {
	mut r := V422Src{}
	views, copies := v422_docs(mut r)
	wv := v422_index_ways(views)
	wc := v422_index_ways(copies)
	for way, nv in wv {
		nc := wc[way] or { panic('v422: ${way}') }
		iv := ft_index_of(nv) or { panic('v422') }
		ic := ft_index_of(nc) or { panic('v422') }
		pv, lv := ft_index_counts(nv)
		pc, lc := ft_index_counts(nc)
		assert pv == pc && lv == lc, '${way}: counts'
		for di in 0 .. pv {
			if iv.dead[di] {
				continue
			}
			assert iv.doc_id_of(di) == ic.doc_id_of(di), '${way}: place ${di}'
		}
		if way.starts_with('compact') {
			hv := ft_compact_hot_segment(nv) or { panic('v422: no segment') }
			hc := ft_compact_hot_segment(nc) or { panic('v422: no segment') }
			assert v422_same(hv, hc), '${way}: the hot segment differs'
			mv := ft_compact_manifest(nv) or { panic('v422: no manifest') }
			mc := ft_compact_manifest(nc) or { panic('v422: no manifest') }
			assert v422_same(mv, mc), '${way}: the manifest differs'
		} else if way != 'build-pretokenized' {
			ev := ft_index_encode(nv) or { panic('v422: no image') }
			ec := ft_index_encode(nc) or { panic('v422: no image') }
			assert v422_same(ev, ec), '${way}: the Index image differs'
		}
	}
}
