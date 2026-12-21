module store

import code { render_canonical }
import cx
import cxstore
import os

// cx-platform-store#110: what one commit on the s3 substrate costs must not
// depend on how many entries the store already holds. A journal append stores
// two docs (the entry, the head) and sets two aliases (entry/<seq>, head);
// this test drives that shape through store_s3_flush over a transport that
// counts every request, and reads single commits at 100 and at 1,000 entries
// (S110_COMMITS=10000 adds the 10,000th).
//
// This file asserts the REQUESTS on objects/ (the object and alias-name
// staging). The bytes of the refs manifest are printed beside them and
// asserted by the manifest's own test.

@[heap]
struct CountTransport {
mut:
	blobs     map[string][]u8
	obj_head  int
	obj_get   int
	obj_put   int
	obj_bytes i64
	ref_put   int
	ref_bytes i64
}

fn (t &CountTransport) fetch(method string, key string) (int, []u8, bool) {
	mut mt := unsafe { &CountTransport(t) }
	is_obj := key.starts_with('objects/')
	match method {
		'HEAD' {
			if is_obj {
				mt.obj_head++
			}
			return if key in t.blobs { 200 } else { 404 }, []u8{}, true
		}
		'GET' {
			if is_obj {
				mt.obj_get++
			}
			if v := t.blobs[key] {
				return 200, v, true
			}
			return 404, []u8{}, true
		}
		else {
			return 400, []u8{}, true
		}
	}
}

fn (mut t CountTransport) store(key string, body []u8) (int, bool) {
	if key.starts_with('objects/') {
		t.obj_put++
		t.obj_bytes += body.len
	} else {
		t.ref_put++
		t.ref_bytes += body.len
	}
	// the refs manifest is kept by length only: this test never reopens,
	// and a copy of the whole snapshot per commit would be the test's cost
	t.blobs[key] = if key.starts_with('objects/') { body.clone() } else { []u8{} }
	return 200, true
}

fn (mut t CountTransport) remove(key string) (int, bool) {
	t.blobs.delete(key)
	return 204, true
}

fn (t &CountTransport) keys() []string {
	return t.blobs.keys()
}

fn (t &CountTransport) list() ([]string, int, bool) {
	return t.keys(), 200, true
}

fn (mut t CountTransport) reset() {
	t.obj_head = 0
	t.obj_get = 0
	t.obj_put = 0
	t.obj_bytes = 0
	t.ref_put = 0
	t.ref_bytes = 0
}

struct CommitCost {
	n         int
	obj_head  int
	obj_put   int
	obj_bytes i64
	ref_put   int
	ref_bytes i64
}

fn s110_doc(mut ms MemStore, text string) string {
	pdoc := cx.parse(text) or { panic('parse: ${err.msg()}') }
	c := render_canonical(pdoc.elements[0])
	cdoc := cx.parse(c) or { panic('reparse: ${err.msg()}') }
	h := cx.cx_text_hash(c) or { panic('hash: ${err.msg()}') }
	root := cxstore.store_document(mut ms.obj_sink, cdoc, cxstore.default_fanout)
	if h !in ms.obj_roots {
		ms.obj_roots[h] = root
		ms.doc_order << h
	}
	return h
}

// s110_append is one journal append's writes: the entry doc under its
// entry/<seq> alias, the head doc under the head alias, one flush.
fn s110_append(mut ms MemStore, seq int, payload string) {
	eh := s110_doc(mut ms, '[entry [seq ${seq}] [tenant "t"] [payload "${payload}-${seq}"]]')
	store_alias_set_local(mut ms, 'entry/t/${seq}', eh)
	hh := s110_doc(mut ms, '[head [seq ${seq}] [hash "${eh}"]]')
	store_alias_set_local(mut ms, 'head/t', hh)
	store_s3_flush(mut ms) or { panic('flush ${seq}: ${err.msg()}') }
}

fn test_s3_commit_object_requests_do_not_grow_with_the_store() {
	mut tr := &CountTransport{}
	mut ms := &MemStore{
		url:         's3://bucket/prefix'
		backend:     's3'
		is_open:     true
		obj_backend: cxstore.ObjectBackend(&S3ObjectBackend{
			transport: S3Transport(tr)
		})
	}
	payload := 'x'.repeat(1000)
	mut points := [100, 1000]
	if os.getenv('S110_COMMITS') == '10000' {
		points << 10000
	}
	mut costs := []CommitCost{}
	mut seq := 0
	for p in points {
		for seq < p - 1 {
			seq++
			s110_append(mut ms, seq, payload)
		}
		tr.reset()
		seq++
		s110_append(mut ms, seq, payload)
		c := CommitCost{
			n:         seq
			obj_head:  tr.obj_head
			obj_put:   tr.obj_put
			obj_bytes: tr.obj_bytes
			ref_put:   tr.ref_put
			ref_bytes: tr.ref_bytes
		}
		costs << c
		println('[s110] commit ${c.n}: objects HEAD ${c.obj_head} PUT ${c.obj_put} (${c.obj_bytes} B) | refs PUT ${c.ref_put} (${c.ref_bytes} B)')
		first := costs[0]
		assert c.obj_put == first.obj_put, 'commit ${c.n} PUT ${c.obj_put} objects, commit ${first.n} PUT ${first.obj_put}: one append adds the same objects wherever it lands'
		assert c.obj_head == first.obj_head, 'commit ${c.n} sent ${c.obj_head} HEADs on objects/, commit ${first.n} sent ${first.obj_head}: a commit must ask only about the objects it adds (cx-platform-store#110)'
		assert c.obj_head <= 2 * c.obj_put + 4, 'commit ${c.n} sent ${c.obj_head} HEADs for ${c.obj_put} new objects'
	}
}
