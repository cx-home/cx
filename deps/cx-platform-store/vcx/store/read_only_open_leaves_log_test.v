module store

// A read-only open never writes: a partial record at the end of the active log
// is, for all a reader can know, a live writer's append in progress. Before the
// fix active_replay took it for a crash's torn tail at EVERY open and renamed a
// shorter copy over the log, so the writer's records were indexed at offsets the
// new file did not have and the next append landed on them.
// Two reads: (1) deterministic — a partial record on disk, a read-only open,
// every file byte for byte as it was, the records before it answered; a writable
// open still cuts. (2) a writer appending large flushes with a second read-only
// handle opening in a loop: every object reads back under its key.
import code { caps_set_all, render_canonical }
import cx
import os
import rand
import sync.stdatomic

fn rol_root(tag string) string {
	return os.join_path(os.temp_dir(), 'cx_rol_${tag}_${os.getpid()}')
}

fn rol_store(root string, read_only bool) &MemStore {
	return &MemStore{
		url:       'file://${root}'
		backend:   'cxpack'
		root:      root
		is_open:   true
		read_only: read_only
	}
}

fn rol_stage(mut ms MemStore, text string) string {
	doc := cx.parse(text) or { panic('parse') }
	c := render_canonical(doc.elements[0])
	h := cx.cx_text_hash(c) or { panic('hash') }
	store_put_canonical(mut ms, h, c) or { panic('put: ' + err.msg()) }
	return h
}

// rol_files — every file of the store: name -> bytes
fn rol_files(root string) map[string][]u8 {
	mut m := map[string][]u8{}
	for e in os.ls(root) or { []string{} } {
		p := os.join_path(root, e)
		if !os.is_dir(p) {
			m[e] = os.read_bytes(p) or { panic(err) }
		}
	}
	return m
}

fn test_a_read_only_open_leaves_a_partial_last_record_alone() {
	caps_set_all()
	root := rol_root('tail')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := rol_store(root, false)
	mut hs := []string{}
	for i in 0 .. 10 {
		hs << rol_stage(mut ms, '[rec [id ${i}] [v "value ${i}"]]')
		store_cxpack_flush(mut ms) or { panic('flush: ' + err.msg()) }
	}
	log := os.join_path(root, '.cxpack-active')
	whole := os.read_bytes(log) or { panic(err) }
	// the head of an append in progress: a 32-byte key, a 4,096-byte body, 100 bytes there
	mut part := whole.clone()
	part << [u8(0), 0, 0, 32, 0, 0, 16, 0]
	part << []u8{len: 92, init: 0x41}
	os.write_file_array(log, part) or { panic(err) }
	before := rol_files(root)
	mut rd := rol_store(root, true)
	store_cxpack_load(mut rd) or { panic('read-only load: ' + err.msg()) }
	assert store_root_keys(rd) == hs, 'a read-only open must answer the records before the partial one'
	after := rol_files(root)
	assert after.len == before.len, 'a read-only open changed the file set: ${before.keys()} -> ${after.keys()}'
	for name, b in before {
		assert after[name] == b, 'a read-only open changed ${name}: ${b.len} -> ${after[name].len} bytes'
	}
	// a writable open after a real crash still cuts it
	mut wr := rol_store(root, false)
	store_cxpack_load(mut wr) or { panic('writable load: ' + err.msg()) }
	assert store_root_keys(wr) == hs
	assert os.file_size(log) < u64(part.len), 'a writable open must still cut a torn tail'
}

struct RolStop {
mut:
	on    i64 = 1
	opens i64
}

fn rol_reader(root string, stop &RolStop) {
	for stdatomic.load_i64(&stop.on) == 1 {
		mut rd := rol_store(root, true)
		// a load may refuse while a seal moves files; only the writer's data is read here
		store_cxpack_load(mut rd) or {}
		stdatomic.add_i64(&stop.opens, 1)
	}
}

// rol_round — one writer on a fresh store: a small first flush (a log a reader
// opens in well under a millisecond), then `flushes` large ones with four
// read-only openers looping. Answers the documents whose flush returned, and how
// many of those do not read back.
fn rol_round(r int, flushes int, stop &RolStop) (int, int, string) {
	root := rol_root('live${r}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := rol_store(root, false)
	ms.pack_seal = 1 << 24 // one log for the whole round
	mut hs := [rol_stage(mut ms, '[rec [id first]]')]
	store_cxpack_flush(mut ms) or { panic(err) }
	stdatomic.store_i64(&stop.on, 1)
	mut ths := []thread{}
	for _ in 0 .. 4 {
		ths << spawn rol_reader(root, stop)
	}
	mut failed := ''
	mut done := hs.len // the documents of the flushes that returned
	for f in 0 .. flushes {
		for k in 0 .. 1500 {
			// about 2 KB each: a flush of 3 MB in several writev calls
			// (held_write_iov, at most 512 spans each); between two of them the
			// log ends inside a record
			hs << rol_stage(mut ms, '[rec [id "${r}-${f}-${k}"] [v "${rand.hex(2000)}"]]')
		}
		store_cxpack_flush(mut ms) or {
			failed = 'round ${r} flush ${f}: ${err.msg()}'
			break
		}
		done = hs.len
	}
	stdatomic.store_i64(&stop.on, 0)
	ths.wait()
	mut re := rol_store(root, false)
	store_cxpack_load(mut re) or {
		return done, done, '${failed} round ${r} reload: ${err.msg()}'
	}
	mut bad := 0
	for h in hs[..done] {
		t := store_doc_text(re, h) or {
			bad++
			continue
		}
		if (cx.cx_text_hash(t) or { '' }) != h {
			bad++
		}
	}
	return done, bad, failed
}

fn test_a_writer_keeps_its_records_while_read_only_opens_run() {
	caps_set_all()
	stop := &RolStop{}
	mut n := 0
	mut bad := 0
	mut rounds := 0
	mut refused := 0 // flushes the writer was refused
	mut why := ''
	for r in 0 .. 4 {
		dn, db, e := rol_round(r, 3, stop)
		n += dn
		bad += db
		if db > 0 {
			rounds++
		}
		if e != '' {
			refused++
			why = e
		}
	}
	println('READ-ONLY-OPENS ${stdatomic.load_i64(&stop.opens)} opens, ${bad} of ${n} documents lost in ${rounds} of 4 rounds, ${refused} rounds with a failed flush or reload (bar 0) ${why}')
	assert stdatomic.load_i64(&stop.opens) > 0
	assert refused == 0, '${refused} of 4 rounds: the writer or the reopen failed: ${why}'
	assert bad == 0, '${bad} of ${n} committed documents do not read back (${rounds} of 4 rounds) ${why}'
}
