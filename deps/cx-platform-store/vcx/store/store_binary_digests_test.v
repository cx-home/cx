module store

import os
import code { render_canonical }
import cx

// Digests stored as 32 bytes (store.md §10.1; cx-private#784, write
// amplification): a store written by the engine BEFORE the change opens, reads
// back every document, alias and lineage act, and takes new writes in the new
// formats beside its old files; and what the engine writes now is the new
// formats — a version 3 pack, a CXPKLOG3 log (CXPKLOG4 since cx-platform-store#25), CXREFS05 refs images and CXLIN003
// lineage images — which reopen to the same state.
//
// The fixture (vcx/tests/testdata/store_before_binary_digests/) is FROZEN: it
// was written by the engine at cx-platform-store 81ae2b9 (the commit before
// the change) with the rounds bd_round writes below — 22 journal-shaped
// entries: a payload doc, an envelope doc naming its predecessor and its
// payload by address (and a 64-hex-digit run and a 0xFE byte in its text), an
// entry alias and the stream head alias, one flush each; the objects of the
// first 16 sealed into a version 1 pack, the refs checkpointed (CXREFS04) and
// the lineage sealed (CXLIN001) after the first 16 and again after 18, the last
// four left in the CXPKLOG2 log and the text lineage sidecar. The engine can no
// longer write those formats, so it is never regenerated.

const bd_genesis = 'sha2-256:' + '0'.repeat(64)

fn bd_canonical(text string) (string, string) {
	doc := cx.parse(text) or { panic('parse ${text}') }
	c := render_canonical(doc.elements[0])
	h := cx.cx_text_hash(c) or { panic('hash') }
	return h, c
}

fn bd_payload(i int) string {
	return '[like w="1" i="${i}" body="reaction-payload-${i}"]'
}

fn bd_envelope(i int, prev string, ph string) string {
	return '[entry [seq ${i}] [stream "s1"] [prev-hash "${prev}"] [payload "${ph}"] [note "run 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef þ"]]'
}

// bd_round writes entries from .. to-1 exactly as the fixture's generator did.
fn bd_round(mut ms MemStore, from int, to int, prev_in string) string {
	mut prev := prev_in
	for i in from .. to {
		ph, pc := bd_canonical(bd_payload(i))
		store_put_canonical(mut ms, ph, pc) or { panic('put: ${err.msg()}') }
		eh, ec := bd_canonical(bd_envelope(i, prev, ph))
		store_put_canonical(mut ms, eh, ec) or { panic('put: ${err.msg()}') }
		store_alias_set_local(mut ms, 'cx-journal/entry/t/s/s1/${i}', eh)
		store_alias_set_local(mut ms, 'cx-journal/head/t/s/s1', eh)
		prev = eh
		store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	}
	return prev
}

fn bd_open(root string) &MemStore {
	mut ms := &MemStore{
		url:     'file://${root}'
		backend: 'cxpack'
		root:    root
		is_open: true
	}
	store_cxpack_load(mut ms) or { panic('open ${root}: ${err.msg()}') }
	store_feed_open(mut ms)
	return ms
}

// bd_check asserts the store holds entries 0 .. n-1: every payload and
// envelope reads back as its canonical text, each entry alias names its
// envelope, the head names the last, and the lineage carries each alias
// advance with its address.
fn bd_check(ms &MemStore, n int) {
	mut prev := bd_genesis
	mut want := map[string]string{}
	for i in 0 .. n {
		ph, pc := bd_canonical(bd_payload(i))
		eh, ec := bd_canonical(bd_envelope(i, prev, ph))
		assert (store_doc_text(ms, ph) or { panic('payload ${i}: ${err.msg()}') }) == pc
		assert (store_doc_text(ms, eh) or { panic('envelope ${i}: ${err.msg()}') }) == ec
		assert (store_alias(ms, 'cx-journal/entry/t/s/s1/${i}') or { '' }) == eh, 'entry alias ${i}'
		want['cx-journal/entry/t/s/s1/${i}'] = eh
		prev = eh
	}
	assert (store_alias(ms, 'cx-journal/head/t/s/s1') or { '' }) == prev, 'the head alias'
	mut seen := 0
	for a in store_adv_all(ms) {
		if a.plane == 'aliases' && a.kind == 'advance' && a.name in want {
			assert a.hash == want[a.name], 'the lineage act of ${a.name} names its address'
			seen++
		}
	}
	assert seen == n, 'the lineage holds every entry alias advance (${seen} of ${n})'
}

fn bd_magic(path string) string {
	d := os.read_bytes(path) or { return '' }
	return if d.len >= 8 { d[..8].bytestr() } else { '' }
}

fn bd_files(root string, prefix string) []string {
	mut out := (os.ls(root) or { []string{} }).filter(it.starts_with(prefix))
	out.sort()
	return out
}

fn test_a_store_written_before_binary_digests_opens_and_takes_new_writes() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	fixture := os.join_path(os.dir(@FILE), '..', 'tests', 'testdata', 'store_before_binary_digests')
	root := os.join_path(os.temp_dir(), 'cx_store_bd_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	for f in os.ls(fixture) or { panic('fixture ${fixture}: ${err.msg()}') } {
		os.cp(os.join_path(fixture, f), os.join_path(root, f)) or { panic(err) }
	}
	// the old formats, as frozen
	assert bd_magic(os.join_path(root, '.cxpack-active')) == 'CXPKLOG2'
	assert bd_magic(os.join_path(root, '.cxpack-refs-00000002')) == 'CXREFS04'
	assert bd_magic(os.join_path(root, '.cxstore-lineage-00000001')) == 'CXLIN001'
	old_pack := os.read_bytes(os.join_path(root, 'store-0000.cxpack')) or { panic(err) }
	assert old_pack[8] == 1 && old_pack[9] == 0, 'a version 1 pack'

	mut ms := bd_open(root)
	bd_check(ms, 22)

	// new writes beside the old files: the v2 log takes text refs records
	mut prev := store_alias(ms, 'cx-journal/head/t/s/s1') or { panic('head') }
	prev = bd_round(mut ms, 22, 26, prev)
	assert bd_magic(os.join_path(root, '.cxpack-active')) == 'CXPKLOG2', 'appends keep the old log'
	mut r1 := bd_open(root)
	bd_check(r1, 26)

	// a seal and a checkpoint write the new formats
	ms.obj_pack.active_seal_now() or { panic('seal: ${err.msg()}') }
	store_cxpack_checkpoint(mut ms) or { panic('checkpoint: ${err.msg()}') }
	prev = bd_round(mut ms, 26, 30, prev)
	assert bd_magic(os.join_path(root, '.cxpack-active')) == 'CXPKLOG5', 'a reset writes a v5 log (cx-platform-store#25; v5 since #151 LOG-151 (3))'
	refs := bd_files(root, '.cxpack-refs-')
	// CXREFS06 / CXLIN005 while CX_2037_KIDX is on (cx-private#2037 P9X): the
	// keyed indexes of the same images
	assert bd_magic(os.join_path(root, refs.last())) == if kidx_on() { 'CXREFS06' } else { 'CXREFS05' }, 'a checkpoint writes CXREFS05 / CXREFS06'
	lins := bd_files(root, '.cxstore-lineage-')
	assert bd_magic(os.join_path(root, lins.last())) == if kidx_on() { 'CXLIN005' } else { 'CXLIN004' }, 'a seal writes CXLIN004 (CXLIN003, which is CXLIN002 with plane positions (cx-platform-store#27), with a stream-key filter (cx-platform-store#17))'
	mut v3 := 0
	for p in bd_files(root, 'store-') {
		d := os.read_bytes(os.join_path(root, p)) or { panic(err) }
		if d[8] == 3 && d[9] == 0 {
			v3++
		}
	}
	assert v3 > 0, 'a seal writes a version 3 pack'
	// the v3 log's refs records are packed: no address text in them (its
	// object records hold the documents' canonical bytes, as in v2)
	log := os.read_bytes(os.join_path(root, '.cxpack-active')) or { panic(err) }
	mut at := 16
	mut nrefs := 0
	for at + 8 <= log.len {
		kl := int(u32(log[at]) << 24 | u32(log[at + 1]) << 16 | u32(log[at + 2]) << 8 | u32(log[at + 3]))
		bl := int(u32(log[at + 4]) << 24 | u32(log[at + 5]) << 16 | u32(log[at + 6]) << 8 | u32(log[at + 7]))
		if kl == 0 {
			body := log[at + 8..at + 8 + bl].bytestr()
			assert !body.contains('sha2-256:'), 'a refs record stores every address as 32 bytes'
			nrefs++
		}
		at += 8 + kl + bl + 4
	}
	assert nrefs > 0
	mut r2 := bd_open(root)
	bd_check(r2, 30)

	// a full compaction rewrites everything in the new formats
	store_cxpack_compact(mut ms) or { panic('compact: ${err.msg()}') }
	for p in bd_files(root, 'store-') {
		d := os.read_bytes(os.join_path(root, p)) or { panic(err) }
		assert d[8] == 3, '${p} is a version 3 pack after compaction'
	}
	mut r3 := bd_open(root)
	bd_check(r3, 30)
}

// the refs image and the lineage image keep the TEXT order and answer the
// exact text: a lookup of an address, of a near miss and of a non-address key
// in a CXREFS05 image.
fn test_a_cxrefs05_image_answers_addresses_as_text() {
	a := 'sha2-256:' + '1'.repeat(64)
	b := 'sha2-256:' + 'a'.repeat(64)
	docs := [
		ColdDoc{
			key:  b
			root: []u8{len: 32, init: 7}
		},
		ColdDoc{
			key:  'ref/main'
			root: []u8{len: 32, init: 8}
		},
		ColdDoc{
			key:  a
			root: []u8{len: 32, init: 9}
		},
	]
	als := [ColdAlias{
		name:  'cx-journal/head/t/s/s1'
		value: a
	}, ColdAlias{
		name:  'note'
		value: 'plain text'
	}]
	img := cold_refs_encode(docs, als, [[b, 'tombstone']])
	assert img[..8].bytestr() == if kidx_on() { 'CXREFS06' } else { 'CXREFS05' }
	mut c := cold_refs_mem(img, 'mem') or { panic(err) }
	// every address stored as 32 bytes — in a keyed image (CXREFS06,
	// cx-private#2037 P9X) up to its index runs' section, whose run
	// prefixes are key text
	end := if c.v6 { c.dpo } else { img.len }
	assert !img[..end].bytestr().contains('sha2-256:'), 'every address stored as 32 bytes'
	defer {
		c.close()
	}
	for d in docs {
		rec := c.doc_find(d.key)
		assert rec >= 0, d.key
		assert c.doc_key_at(rec) == d.key
		assert c.doc_root_at(rec) == d.root
	}
	assert c.doc_find('sha2-256:' + '1'.repeat(63) + '2') == -1
	assert c.doc_find('sha2-256:' + '1'.repeat(63)) == -1
	assert c.doc_find('sha2-256:') == -1
	// the sorted index is in text order
	mut keys := []string{}
	for i in 0 .. c.ndocs {
		keys << c.doc_key_at(c.doc_sorted_rec(i))
	}
	mut sorted := keys.clone()
	sorted.sort()
	assert keys == sorted
	assert c.alias_value_at(c.alias_find('cx-journal/head/t/s/s1')) == a
	assert c.alias_value_at(c.alias_find('note')) == 'plain text'
	assert (c.erased() or { panic(err) }) == [[b, 'tombstone']]
}
