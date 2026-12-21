module store

import arrow
import code { render_canonical }
import cx
import cxstore
import os
import runtime
import crypto.sha256
import sync.stdatomic

// store_table_cols.v — a table document's columns beside its text (store.md §11.1; owner
// decision 100 (a); cx-core-data#83 row 5; the column object's form is columnar.md §4.8's,
// written and read by arrow.table_doc_columns / arrow.table_doc_read).
//
// At put, a local store that keeps columns (store_tc_keeps) writes, for a document holding a list
// the column form takes, one column file and records its digest. The file is a u64 text length,
// the text, then the column object; the text is there only on the graph model (the pack
// substrate, mem://), where the document's text is not stored as bytes — so the read takes it
// from the file and never rebuilds it from the object graph — and the digest covers both. The
// text the file carries is the outside text (columnar.md §4.8): the document's text with each
// list's span cut down to its opening byte, the length's top bit set; the lists' text is their
// columns, so the read's digest runs over the columns and a few bytes of text, not the whole text
// again. A file whose length's top bit is clear carries the whole text (the form written before
// the outside text) and still reads. A read
// of a document with a recorded digest checks the file against it and answers the document with
// its lists mapped back from their columns and only the text outside them parsed: no canonical
// pass over the text and no parse of the lists' text. A missing file, a digest mismatch or an
// unknown algorithm refuses CXER1120 naming the key. The digests live in `.cxstore-cols/digests`
// under the root (P <key> <digest> / R <key>; a K <key> <digest> line, written before the digest
// in pieces, still reads), the files beside them as `<hex>.cxcol`; no existing file of the store
// changes. The column digest is taken in pieces (store_tc_digest_of): 1 MiB pieces hashed on
// several cores at once, then one digest over the file's length, the piece size and the pieces'
// digests — a P line names it; a K line names one sha2-256 pass over the whole file.

const tc_dir_name = '.cxstore-cols'

const tc_log_name = 'digests'

// store_tc_keeps answers whether this store keeps columns (store.md §11.1 "Where the columns
// live"): a local mem://, pack or flat-document store without encryption at rest.
fn store_tc_keeps(ms &MemStore) bool {
	if ms.enc_key_id != '' || ms.remote != unsafe { nil } {
		return false
	}
	if ms.backend == 'mem' {
		return true
	}
	return (ms.backend == 'cxpack' || ms.backend == 'file') && ms.root != ''
}

// store_tc_holds_text answers whether the column file carries the document's text: the graph
// model, whose documents are objects, not text.
fn store_tc_holds_text(ms &MemStore) bool {
	return store_objgraph_active(ms) && ms.model != 'document'
}

// store_tc_may_hold_cols — whether `v` holds a shaped record list where
// arrow.table_doc_columns' masking walk meets one (a map's non-declaration
// values, an element's items, a sequence's items, depth first). None: the
// columns answer is empty for any text (cx-private#2037 P31X S1), so the check
// needs no rendering of the document. Reads only; allocates nothing.
fn store_tc_may_hold_cols(v cx.Node) bool {
	if _ := v.shaped_record_list() {
		return true
	}
	match v.kind() {
		.map_node {
			for i in 0 .. v.map_len() {
				e := v.map_entry_at(i)
				if e.decl_kind() != '' {
					continue
				}
				if store_tc_may_hold_cols(e.value) {
					return true
				}
			}
		}
		.element {
			for it in v.element().items {
				if store_tc_may_hold_cols(it) {
					return true
				}
			}
		}
		.sequence_node {
			for it in v.sequence_node().items {
				if store_tc_may_hold_cols(it) {
					return true
				}
			}
		}
		else {}
	}
	return false
}

fn store_tc_dir(ms &MemStore) string {
	return os.join_path(ms.root, tc_dir_name)
}

fn store_tc_obj_path(ms &MemStore, digest string) string {
	hex := if i := digest.index(':') { digest[i + 1..] } else { digest }
	return os.join_path(store_tc_dir(ms), '${hex}.cxcol')
}

// store_tc_load replays the digest log once (caller holds the op-lock). A torn last line is
// dropped: that document reads as text.
fn store_tc_load(mut ms MemStore) {
	if ms.tc_loaded {
		return
	}
	ms.tc_loaded = true
	if ms.backend == 'mem' || ms.root == '' {
		return
	}
	data := os.read_file(os.join_path(store_tc_dir(ms), tc_log_name)) or { return }
	for line in data.split('\n') {
		f := line.split(' ')
		if f.len == 3 && (f[0] == 'P' || f[0] == 'K') {
			ms.tc_digest[f[1]] = f[2]
			if f[0] == 'K' {
				ms.tc_whole[f[1]] = true
			} else {
				ms.tc_whole.delete(f[1])
			}
		} else if f.len == 2 && f[0] == 'R' {
			ms.tc_digest.delete(f[1])
			ms.tc_whole.delete(f[1])
		}
	}
}

// store_tc_digest answers the column digest recorded for `hash`, if any.
fn store_tc_digest(mut ms MemStore, hash string) ?string {
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	store_tc_load(mut ms)
	if d := ms.tc_digest[hash] {
		return d
	}
	return none
}

// store_tc_whole answers whether `hash`'s recorded digest is one pass over the whole file (a K
// line, written before the digest in pieces).
fn store_tc_whole(mut ms MemStore, hash string) bool {
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	store_tc_load(mut ms)
	return ms.tc_whole[hash]
}

// tc_piece is the piece the column digest is taken in (store.md §11.1 "The digest in pieces").
const tc_piece = 1048576

// tc_piece_threads caps the threads one digest hashes its pieces on.
const tc_piece_threads = 16

// store_tc_digest_of is the column digest (store.md §11.1 "The digest in pieces"): the file cut
// into 1 MiB pieces (the last holds what is left; an empty file is one empty piece), each piece's
// sha2-256 — on up to tc_piece_threads threads at once, each a run of whole pieces — and the
// sha2-256 of the file's length and the piece size (u64, little-endian) followed by the pieces'
// digests in file order. The threads read the bytes in place (the mapping or the buffer).
fn store_tc_digest_of(b []u8) string {
	n := if b.len == 0 { 1 } else { (b.len + tc_piece - 1) / tc_piece }
	mut h := []u8{cap: 16 + 32 * n}
	for v in [u64(b.len), u64(tc_piece)] {
		for i in 0 .. 8 {
			h << u8(v >> (8 * i))
		}
	}
	mut workers := runtime.nr_cpus()
	if workers > tc_piece_threads {
		workers = tc_piece_threads
	}
	if workers > n {
		workers = n
	}
	if workers <= 1 {
		h << tc_hash_pieces(b, 0, n)
	} else {
		per := (n + workers - 1) / workers
		mut ts := []thread []u8{cap: workers}
		for lo := 0; lo < n; lo += per {
			hi := if lo + per < n { lo + per } else { n }
			ts << spawn tc_hash_pieces(b, lo, hi)
		}
		for d in ts.wait() {
			h << d
		}
	}
	return cx.cx_tag_address(cx.cx_default_hash_algo, sha256.sum256(h).hex())
}

// tc_hash_pieces answers the sha2-256 digests of pieces lo..hi of `b`, in order.
fn tc_hash_pieces(b []u8, lo int, hi int) []u8 {
	mut out := []u8{cap: 32 * (hi - lo)}
	for p in lo .. hi {
		s := p * tc_piece
		e := if s + tc_piece < b.len { s + tc_piece } else { b.len }
		out << sha256.sum256(b[s..e])
	}
	return out
}

// store_tc_digest_whole is a K line's digest: one sha2-256 pass over the whole file.
fn store_tc_digest_whole(b []u8) string {
	return cx.cx_tag_address(cx.cx_default_hash_algo, sha256.sum256(b).hex())
}

fn store_tc_log_append(ms &MemStore, line string) ! {
	dir := store_tc_dir(ms)
	os.mkdir_all(dir)!
	mut f := os.open_file(os.join_path(dir, tc_log_name), 'a', 0o644)!
	defer {
		f.close()
	}
	f.write_string(line + '\n')!
	f.flush()
	if !cxstore.durable_sync(f.fd, .full) {
		return error('column digest log flush failed')
	}
}

// tc_outside_bit marks a column file's text as the outside text (the top bit of its length).
const tc_outside_bit = u64(1) << 63

// store_tc_file builds a column file: the text's length (u64, little-endian; the top bit set when
// the text is the outside text), the text, the column object.
fn store_tc_file(text string, outside bool, obj []u8) []u8 {
	mut b := []u8{cap: 8 + text.len + obj.len}
	n := u64(text.len) | if outside { tc_outside_bit } else { u64(0) }
	for i in 0 .. 8 {
		b << u8(n >> (8 * i))
	}
	b << text.bytes()
	b << obj
	return b
}

// store_tc_record writes the column file and then its digest (caller holds the op-lock).
fn store_tc_record(mut ms MemStore, hash string, file []u8) ! {
	digest := store_tc_digest_of(file)
	store_tc_load(mut ms)
	if ms.backend == 'mem' {
		ms.tc_mem[digest] = file.clone()
		ms.tc_digest[hash] = digest
		return
	}
	dir := store_tc_dir(ms)
	os.mkdir_all(dir)!
	path := store_tc_obj_path(ms, digest)
	if !os.exists(path) {
		tmp := path + '.tmp.${os.getpid()}'
		mut f := os.create(tmp)!
		f.write(file) or {
			f.close()
			os.rm(tmp) or {}
			return err
		}
		f.flush()
		ok := cxstore.durable_sync(f.fd, .full)
		f.close()
		if !ok {
			os.rm(tmp) or {}
			return error('column file flush failed')
		}
		os.mv(tmp, path)!
	}
	store_tc_log_append(ms, 'P ${hash} ${digest}')!
	ms.tc_digest[hash] = digest
	ms.tc_whole.delete(hash)
}

// store_tc_replaced — a live refs-set replaced `key`'s root with another document's (area A3,
// cx-platform-store#111's class): the columns kept for the key are the old document's, so they
// go as a delete's do (an R line, so a reopen drops them too); the next read of the key is its
// text's. Caller holds the op-lock. A replay at the open does not come here: the R line the live
// replacement wrote replays.
fn store_tc_replaced(mut ms MemStore, key string) {
	if !store_tc_keeps(ms) {
		return
	}
	store_tc_load(mut ms)
	if key in ms.tc_digest {
		store_tc_forget(mut ms, key)
	}
}

// store_tc_forget removes a document's columns with it (store.md §11.1 "Deletion"); caller
// holds the op-lock. The file goes when no other document names it.
fn store_tc_forget(mut ms MemStore, hash string) {
	store_tc_load(mut ms)
	digest := ms.tc_digest[hash] or { return }
	ms.tc_digest.delete(hash)
	ms.tc_whole.delete(hash)
	if ms.backend != 'mem' {
		store_tc_log_append(ms, 'R ${hash}') or {}
	}
	for _, d in ms.tc_digest {
		if d == digest {
			return
		}
	}
	if ms.backend == 'mem' {
		ms.tc_mem.delete(digest)
	} else {
		os.rm(store_tc_obj_path(ms, digest)) or {}
	}
}

// store_tc_open reads the column file a digest names, checks it against the digest and splits
// it: (the text it carries — '' when it carries none, whether that text is the outside text, the
// column object, the file's mapping and its length). On a local file the bytes are the file's
// mapped pages (cold_map: no read into a zeroed buffer); the caller unmaps them (store_tc_unmap)
// once it has read the value, which copies what it keeps — the text, each list's columns — so
// the value holds nothing of the file (store.md §11.1 "The read"). A nil mapping is a read copy.
fn store_tc_open(ms &MemStore, hash string, digest string, whole bool) !(string, bool, []u8, voidptr, usize) {
	if !digest.starts_with(cx.cx_default_hash_algo + ':') {
		return error('E_STORE_INTEGRITY_MISMATCH: ${hash}: column digest algorithm not implemented (${digest.all_before(':')})')
	}
	mut mp := unsafe { nil }
	mut ml := usize(0)
	file := if ms.backend == 'mem' {
		ms.tc_mem[digest] or { return error('E_STORE_INTEGRITY_MISMATCH: ${hash}: column file missing') }
	} else {
		path := store_tc_obj_path(ms, digest)
		size := os.file_size(path)
		if !os.is_file(path) || size > u64(max_int) {
			return error('E_STORE_INTEGRITY_MISMATCH: ${hash}: column file missing')
		}
		b, p, l := cold_map(path, int(size)) or {
			return error('E_STORE_INTEGRITY_MISMATCH: ${hash}: column file missing')
		}
		mp, ml = p, l
		b
	}
	got := if whole { store_tc_digest_whole(file) } else { store_tc_digest_of(file) }
	if got != digest {
		store_tc_unmap(mp, ml)
		return error('E_STORE_INTEGRITY_MISMATCH: ${hash}: column file does not match its recorded digest')
	}
	mut n := u64(0)
	if file.len >= 8 {
		for i in 0 .. 8 {
			n |= u64(file[i]) << (8 * i)
		}
	}
	outside := n & tc_outside_bit != 0
	n &= ~tc_outside_bit
	if file.len < 8 || n > u64(file.len - 8) {
		store_tc_unmap(mp, ml)
		return error('E_STORE_INTEGRITY_MISMATCH: ${hash}: column file malformed')
	}
	return file[8..8 + int(n)].bytestr(), outside, file[8 + int(n)..], mp, ml
}

fn store_tc_unmap(mp voidptr, ml usize) {
	if !isnil(mp) {
		cold_unmap(mp, ml)
	}
}

// store_tc_parse is the parse a column read runs (arrow.TableDocParse): the stored text's one
// value, each sequence read back as the list value it was put as (an element named for the
// sequence marker), so a list mapped from its columns stands where its text's list stood.
fn store_tc_parse(s string) !cx.Node {
	doc := cx.parse(s)!
	if doc.elements.len != 1 {
		return error('a stored document is one value (got ${doc.elements.len})')
	}
	return store_tc_lists(doc.elements[0])
}

fn store_tc_lists(n cx.Node) cx.Node {
	match n.kind() {
		.map_node {
			mut es := []cx.MapEntry{cap: n.map_len()}
			for i in 0 .. n.map_len() {
				e := n.map_entry_at(i)
				es << cx.MapEntry{
					...e
					value: store_tc_lists(e.value)
				}
			}
			return cx.mk_map(es)
		}
		.sequence_node {
			return cx.mk_element(cx.Element{
				name:  '__cx_seq__'
				items: n.sequence_node().items.map(store_tc_lists(it))
			})
		}
		else {
			return n
		}
	}
}

fn store_tc_render(n cx.Node) string {
	return render_canonical(n)
}

// store_tc_get answers a column-bearing document's value (get-doc's read, store.md §11.1).
fn store_tc_get(mut ms MemStore, hash string, digest string) !cx.Node {
	held, outside, obj, mp, ml := store_tc_open(ms, hash, digest, store_tc_whole(mut ms, hash))!
	defer {
		store_tc_unmap(mp, ml)
	}
	if outside {
		return arrow.table_doc_read_outside(held, obj, store_tc_parse) or {
			return error('E_STORE_INTEGRITY_MISMATCH: ${hash}: ${err.msg()}')
		}
	}
	text := if store_tc_holds_text(ms) {
		held
	} else {
		store_doc_text(ms, hash) or { return error('E_STORE_INTEGRITY_MISMATCH: ${hash}: ${err.msg()}') }
	}
	return arrow.table_doc_read(text, obj, store_tc_parse) or {
		return error('E_STORE_INTEGRITY_MISMATCH: ${hash}: ${err.msg()}')
	}
}

// store_tc_put is put-doc's local insert for a store that keeps columns: the ordinary insert,
// then, when it is new and `v` holds a list the column form takes, its column file. Answers
// whether the document was newly inserted.
fn store_tc_put(mut ms MemStore, hash string, canonical string, v cx.Node, parsed bool, pre cx.Document) !bool {
	if !store_put_canonical_doc(mut ms, hash, canonical, parsed, pre)! {
		return false
	}
	if !store_tc_keeps(ms) {
		return true
	}
	return store_tc_put_cols(mut ms, hash, canonical, v)
}

// store_tc_put_cols — store_tc_put's columns, for a document the store keeps
// (store_tc_keeps) and has just put
fn store_tc_put_cols(mut ms MemStore, hash string, canonical string, v cx.Node) !bool {
	// on the graph model the file carries its own text (the put's text may be the node lane's
	// strict bytes, not the rendering the spans are taken in)
	held := store_tc_holds_text(ms)
	if ms.ap_take == 3 {
		stdatomic.add_u64(&g_ap_ul_tc, 1)
	}
	if !store_tc_may_hold_cols(v) {
		// P31X S1: no list the column form takes — no render for the check
		return true
	}
	text := if held { render_canonical(v) } else { canonical }
	obj := arrow.table_doc_columns(v, text, store_tc_render, store_tc_parse)
	if obj.len == 0 {
		return true
	}
	file := if held {
		store_tc_file(arrow.table_doc_outside(text, obj) or { return true }, true, obj)
	} else {
		store_tc_file('', false, obj)
	}
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	store_tc_record(mut ms, hash, file)!
	return true
}

// store_tc_verify checks every column-bearing document of the store twice (store.md §11.1
// "verify"): its text against its key, and its column file against its recorded digest with
// the value read through it hashing to the key. Answers the first failure's message.
fn store_tc_verify(mut ms MemStore) ?string {
	store_lock_enter(mut ms)
	store_tc_load(mut ms)
	keys := ms.tc_digest.keys()
	store_lock_exit(mut ms)
	for h in keys {
		digest := store_tc_digest(mut ms, h) or { continue }
		text := store_doc_text(ms, h) or { return 'E_STORE_INTEGRITY_MISMATCH: ${h}: ${err.msg()}' }
		rh := cx.cx_text_hash(text) or { '' }
		if rh != h {
			return 'E_STORE_INTEGRITY_MISMATCH: stored ${h} rehashes to ${rh}'
		}
		v := store_tc_get(mut ms, h, digest) or { return err.msg() }
		vh := cx.cx_text_hash(render_canonical(v)) or { '' }
		if vh != h {
			return 'E_STORE_INTEGRITY_MISMATCH: ${h}: the value its columns answer hashes to ${vh}'
		}
	}
	return none
}
