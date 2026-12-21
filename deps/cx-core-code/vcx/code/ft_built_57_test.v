module code

import cx

// ft_built_57_test.v — cx-home/cx-platform-store#57: a store with the text
// index folds each document of a put-docs batch with ft_index_add, one after
// another on the thread that serves the batch — 2,925 of that thread's 13,441
// samples through the 1,000,000-document load (box-p-swg3w), most of it the
// tokenizing (segment, case fold, stem), which reads the document and the
// Index's pipeline and nothing an append changes. ft_index_doc_build is that
// tokenizing alone (an FtBuilt, nothing written to the Index, callable from
// several threads at once); ft_index_add_built appends one. Built first and
// appended in order, the documents make the Index ft_index_add makes, byte for
// byte: the compact Index's hot segment and manifest, the plain Index's image.

const b57_texts = [
	"[doc id=d0000001 lat=-52.081 lon=-75.271 [status closed] [title 'paddle gong wharf nook'] [body 'yard orchard fjord spoke dial rope ink zenith pier grove'] [t s=d0000001 p=cites o=d0000032]]",
	"[doc id=d0000002 [status held] [title 'flute valley marsh delta'] [body 'nook ember rivet cog quill harp the yard and an orchard']]",
	"[doc [title 'a document with no id'] [body 'its id is its live ordinal'] [note 'a field the first two do not hold']]",
	"[doc id=d0000004 [body 'first body'] [title 'running runs ran'] [body 'second body, joined to the first']]",
	"[doc id=d0000005 'text with no field at all: quick brown fox']",
	"[doc [extra 'another new field, and no id again'] [status open]]",
	"[doc id=d0000007 [title 'Numbers 1,234.56 and don\\'t'] 'loose text between fields' [body 'harbor near lantern']]",
]

fn b57_docs() []cx.Node {
	mut out := []cx.Node{}
	for t in b57_texts {
		d := cx.parse(t) or { panic('b57: parse ${t}') }
		out << d.elements[0]
	}
	return out
}

fn b57_same(a []u8, b []u8) bool {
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

// every document built before the first is appended: the build reads nothing
// an append writes (the fields an :auto Index discovers are registered by the
// append, in document order)
fn test_built_then_appended_is_the_compact_index_add_makes() {
	docs := b57_docs()
	a := ft_build_compact_index(FtBuildOpts{})
	b := ft_build_compact_index(FtBuildOpts{})
	mut built := []FtBuilt{}
	for d in docs {
		built << ft_index_doc_build(b, d) or { panic('b57: no build') }
	}
	_, hot0 := ft_compact_segments(b)
	assert hot0 == 0, 'a build appends nothing'
	for i, d in docs {
		pa := ft_index_add(a, d) or { panic('b57: add refused') }
		pb := ft_index_add_built(b, built[i]) or { panic('b57: add-built refused') }
		assert pa == pb, 'document ${i}: place ${pb}, ft_index_add answers ${pa}'
	}
	ha := ft_compact_hot_segment(a) or { panic('b57: no segment') }
	hb := ft_compact_hot_segment(b) or { panic('b57: no segment') }
	assert b57_same(ha, hb), 'the hot segment differs: ${hb.len} bytes, ft_index_add writes ${ha.len}'
	ma := ft_compact_manifest(a) or { panic('b57: no manifest') }
	mb := ft_compact_manifest(b) or { panic('b57: no manifest') }
	assert b57_same(ma, mb), 'the manifest differs'
	na, la := ft_index_counts(a)
	nb, lb := ft_index_counts(b)
	assert na == nb && la == lb && nb == docs.len
}

// the plain Index (documents kept as token streams; an id-less document's id
// is its live ordinal at the append, not at the build)
fn test_built_then_appended_is_the_plain_index_add_makes() {
	docs := b57_docs()
	a := ft_build_index([]cx.Node{}, FtBuildOpts{})
	b := ft_build_index([]cx.Node{}, FtBuildOpts{})
	mut built := []FtBuilt{}
	for d in docs {
		built << ft_index_doc_build(b, d) or { panic('b57: no build') }
	}
	for i, d in docs {
		pa := ft_index_add(a, d) or { panic('b57: add refused') }
		pb := ft_index_add_built(b, built[i]) or { panic('b57: add-built refused') }
		assert pa == pb
	}
	ea := ft_index_encode(a) or { panic('b57: no image') }
	eb := ft_index_encode(b) or { panic('b57: no image') }
	assert b57_same(ea, eb), 'the Index image differs: ${eb.len} bytes, ft_index_add writes ${ea.len}'
	ia := ft_index_of(a) or { panic('b57') }
	ib := ft_index_of(b) or { panic('b57') }
	for di in 0 .. docs.len {
		assert ia.doc_id_of(di) == ib.doc_id_of(di)
	}
}

// an Index with declared fields keeps only those, as ft_index_add does
fn test_built_keeps_the_declared_fields_only() {
	docs := b57_docs()
	o := FtBuildOpts{
		fields:      ['title']
		fields_auto: false
	}
	a := ft_build_compact_index(o)
	b := ft_build_compact_index(o)
	for d in docs {
		ft_index_add(a, d) or { panic('b57: add refused') }
		bd := ft_index_doc_build(b, d) or { panic('b57: no build') }
		ft_index_add_built(b, bd) or { panic('b57: add-built refused') }
	}
	ha := ft_compact_hot_segment(a) or { panic('b57: no segment') }
	hb := ft_compact_hot_segment(b) or { panic('b57: no segment') }
	assert b57_same(ha, hb)
	ma := ft_compact_manifest(a) or { panic('b57: no manifest') }
	mb := ft_compact_manifest(b) or { panic('b57: no manifest') }
	assert b57_same(ma, mb)
}

fn b57_build_range(idx cx.Node, docs []cx.Node, lo int, hi int) []FtBuilt {
	mut out := []FtBuilt{cap: hi - lo}
	for i in lo .. hi {
		out << ft_index_doc_build(idx, docs[i]) or { panic('b57: no build') }
	}
	return out
}

// built on four threads at once, 2,000 documents, then appended in order:
// the same Index
fn test_built_on_workers_is_the_same_index() {
	base := b57_docs()
	mut docs := []cx.Node{}
	for i in 0 .. 2000 {
		docs << base[i % base.len]
	}
	a := ft_build_compact_index(FtBuildOpts{})
	b := ft_build_compact_index(FtBuildOpts{})
	for d in docs {
		ft_index_add(a, d) or { panic('b57: add refused') }
	}
	mut ths := []thread []FtBuilt{}
	for w in 0 .. 4 {
		ths << spawn b57_build_range(b, docs, w * 500, (w + 1) * 500)
	}
	for th in ths {
		for bd in th.wait() {
			ft_index_add_built(b, bd) or { panic('b57: add-built refused') }
		}
	}
	ha := ft_compact_hot_segment(a) or { panic('b57: no segment') }
	hb := ft_compact_hot_segment(b) or { panic('b57: no segment') }
	assert b57_same(ha, hb)
	ma := ft_compact_manifest(a) or { panic('b57: no manifest') }
	mb := ft_compact_manifest(b) or { panic('b57: no manifest') }
	assert b57_same(ma, mb)
}

// a value that is no Index builds nothing and takes nothing
fn test_built_needs_an_index() {
	d := b57_docs()[0]
	if _ := ft_index_doc_build(cx.mk_null(), d) {
		assert false, 'a build against no Index'
	}
	b := ft_build_compact_index(FtBuildOpts{})
	bd := ft_index_doc_build(b, d) or { panic('b57: no build') }
	if _ := ft_index_add_built(cx.mk_null(), bd) {
		assert false, 'an append to no Index'
	}
}
