// vtest retry: 0
module store

// journal_run_seal_stream_151_test.v — cx-platform-store#151 P9 jrn-seal-stream.
//
// The seal (P5, journal_run_seal.v) built each run object by decoding the log's
// run records and re-encoding their frames, and compressed it with V's deflate
// at its best level. P9 splices the frames' bytes as they are and compresses with
// miniz (a zlib stream). The run object must not change:
//   (1) golden: over records of every shape (names reused and new, the three ts
//       forms, genesis / digest / string prev-hashes, seq gaps, a broken chain, a
//       record cut short by its count, more than jrun_max_frames frames in a
//       row, another algo) the spliced bodies, their first seqs, counts and head
//       hashes are byte-equal to jrn_run_encode over the frames the P5 seal
//       merged after jrn_run_decode;
//   (2) every refused record (cut at every byte) is refused by the splice as
//       jrn_run_decode refuses it;
//   (3) blobs: a spliced body's blob decodes to the body; a blob written by the
//       P5 seal (V's zlib) still decodes; the miniz blob is no larger than V's
//       best by more than 5 %;
//   (4) the seal's cost over 12,000 single appends and 60 pages of 200
//       (file://): its time and its deflate's instructions printed; the bytes
//       its seals allocate <= 2 MB and all store files <= 60 B a record, gated;
//   (4b) the splice alone (frame bytes into run bodies, no compression)
//       <= 3 K instructions a record, -prod (design-store151c NOTE 14:05);
//   (5) a blob put copies no blob: store_put_blob_local of 1 MiB allocates
//       under 64 KiB, and the blob reads back byte-equal.
import code { caps_set_all, is_err_value, render_canonical }
import compress.zlib
import crypto.sha256
import cx
import os

// ── a laned file:// journal (as journal_run_seal_151_test.v opens one) ───────

const jrs_tenant = 'tenant-1'

fn jrs_root(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_jrun_sealstream_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn jrs_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string(jrs_tenant)]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn jrs_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{
		name: 'x'
	}) }
}

// a #75-shaped record: a sync delta of one record
fn jrs_event(i int) cx.Node {
	return (cx.parse('[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [name "Account ${i}"] [owner "user-${i % 17}"] [amount ${(i * 37) % 10000}] [status :open]]]') or {
		panic('parse')
	}).elements[0]
}

fn jrs_append(j cx.Node, i int) {
	kv := [cx.mk_entry('actor', cx.mk_string('service:sync${i % 3}')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string('none'))]
	opts := cx.mk_map([
		cx.mk_entry('clock', cx.mk_string('2026-12-08T13:${(i / 60) % 60:02}:${i % 60:02}.${(i * 7) % 1000:03}Z')),
	])
	r := journal_stdlib_builtin('journal-append', [j, jrs_event(i), cx.mk_map(kv), opts]) or {
		panic('append ${i}')
	}
	assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
}

fn jrs_ms(j cx.Node) &MemStore {
	jj, _, _ := jrn_get_open(j)
	return store_lookup(jj.store_id) or { panic('store') }
}

fn jrs_catalog(j cx.Node) []JrunSealed {
	mut ms := jrs_ms(j)
	return jrun_catalog(mut ms) or { panic(err) }
}

// ── the P5 seal's merge, as it was (the reference) ──────────────────────────

struct JrsRef {
	body      []u8
	first_seq int
	count     int
	head      string
}

fn jss_flush(mut refs []JrsRef, run JrnRun) {
	refs << JrsRef{
		body:      jrn_run_encode(&run) or { panic(err) }
		first_seq: run.first_seq
		count:     run.frames.len
		head:      run.head_hash()
	}
}

// jss_reference — what the P5 seal made of records (body, count) of one stream
fn jss_reference(recs []JrsRec) []JrsRef {
	mut refs := []JrsRef{}
	mut on := false
	mut acc := JrnRun{}
	for rec in recs {
		run := jrn_run_decode(rec.body) or { panic(err) }
		n := if rec.count < run.frames.len { rec.count } else { run.frames.len }
		for i in 0 .. n {
			seq := run.first_seq + i
			prev := run.prev_at(i)
			if on && (acc.first_seq + acc.frames.len != seq || acc.head_hash() != prev
				|| acc.frames.len >= jrun_max_frames || acc.algo != run.algo) {
				jss_flush(mut refs, acc)
				on = false
			}
			if !on {
				on = true
				acc = JrnRun{
					tenant:    run.tenant
					stream:    run.stream
					algo:      run.algo
					first_seq: seq
					prev_hash: prev
				}
			}
			acc.frames << run.frames[i]
		}
	}
	if on {
		jss_flush(mut refs, acc)
	}
	return refs
}

// jss_splice — the run objects the seal splices from records, as (body,
// first seq, count, head): each blob inflated by the P5 seal's reader
fn jss_splice(recs []JrsRec) []JrsRef {
	mut a := jrun_splice_new()
	defer {
		a.free()
	}
	mut fin := []JrunSpliceOut{}
	for rec in recs {
		// each record from a buffer the next one overwrites, as the log reader does
		mut scratch := rec.body.clone()
		jrun_splice_record(mut a, mut fin, scratch, rec.count) or { panic(err) }
		for k in 0 .. scratch.len {
			scratch[k] = 0xa5
		}
	}
	if a.on {
		fin << a.finish() or { panic(err) }
	}
	mut out := []JrsRef{}
	for f in fin {
		assert f.blob.starts_with(jrun_blob_magic), 'a spliced blob without the run magic'
		out << JrsRef{
			body:      jrun_blob_decode(f.blob) or { panic(err) }
			first_seq: f.first_seq
			count:     f.count
			head:      f.head
		}
	}
	return out
}

// ── records of every shape ──────────────────────────────────────────────────

struct JrsRec {
	body  []u8
	count int
}

fn jss_digest(algo string, k int) string {
	mut raw := sha256.sum256('frame-${k}'.bytes())
	if algo == 'sha2-512' {
		raw << sha256.sum256('frame-${k}-b'.bytes())
	}
	return jrn_run_tag(algo, raw)
}

fn jss_ts(k int) string {
	return match k % 5 {
		0 { '2026-12-08T13:${(k / 60) % 60:02}:${k % 60:02}Z' }
		1, 2 { '2026-12-08T13:${(k / 60) % 60:02}:${k % 60:02}.${(k * 7) % 1000:03}Z' }
		3 { '2026-12-08 13:00 local ${k}' }
		else { '1969-12-31T23:59:${k % 60:02}Z' }
	}
}

// JssGen — consecutive records of one stream; each record's frames chain on
// the frame before unless a case breaks it
struct JssGen {
mut:
	algo string = 'sha2-256'
	seq  int    = 1
	prev string = jrn_genesis_prev
	k    int
}

fn (mut g JssGen) rec(nframes int, count int) JrsRec {
	mut e := jrn_run_enc_start(jrs_tenant, 'sync/x', g.algo, g.seq, g.prev, 256) or { panic(err) }
	for _ in 0 .. nframes {
		g.k++
		actor := 'service:sync${g.k % 3}'
		authority := if g.k % 11 == 0 { 'binding:other-${g.k % 4}' } else { 'binding:t' }
		payload := if g.k % 13 == 0 {
			''
		} else {
			'[delta op=:create identity="acct-${g.k}" [record [amount ${(g.k * 37) % 10000}]]]'
		}
		h := jss_digest(g.algo, g.k)
		e.add(actor, authority, jss_ts(g.k), payload, h) or { panic(err) }
		g.prev = h
	}
	// a record cut short by its count: the chain the next record takes is the
	// frame at the count's (the frames past it are not the stream's)
	used := if count < nframes { count } else { nframes }
	g.seq += used
	if used < nframes {
		g.prev = jss_digest(g.algo, g.k - nframes + used)
	}
	return JrsRec{
		body:  e.buf
		count: count
	}
}

fn jss_cases() map[string][]JrsRec {
	mut cases := map[string][]JrsRec{}
	// one frame a record, 12 records chained (single appends)
	mut g := JssGen{}
	mut recs := []JrsRec{}
	for _ in 0 .. 12 {
		recs << g.rec(1, 1)
	}
	cases['single'] = recs
	// pages of 200 chained, crossing jrun_max_frames twice (9,000 frames)
	g = JssGen{}
	recs = []JrsRec{}
	for _ in 0 .. 45 {
		recs << g.rec(200, 200)
	}
	cases['pages-over-max'] = recs
	// one record larger than jrun_max_frames
	g = JssGen{}
	cases['one-big'] = [g.rec(jrun_max_frames + 7, jrun_max_frames + 7)]
	// a seq gap, then a broken chain (a string prev-hash), then a digest prev
	// that is not the head
	g = JssGen{}
	recs = [g.rec(3, 3), g.rec(4, 4)]
	g.seq += 5
	recs << g.rec(2, 2)
	g.prev = 'anchor:snapshot-7'
	recs << g.rec(3, 3)
	g.prev = jss_digest(g.algo, 999_999)
	recs << g.rec(2, 2)
	recs << g.rec(2, 2)
	cases['gaps-and-breaks'] = recs
	// counts short of the frames
	g = JssGen{}
	recs = [g.rec(5, 3), g.rec(4, 4), g.rec(6, 1), g.rec(2, 9)]
	cases['short-counts'] = recs
	// another algo mid-stream, and sha2-512 frames
	g = JssGen{}
	recs = [g.rec(3, 3)]
	g.algo = 'sha2-512'
	g.prev = jss_digest('sha2-512', 1_000_000)
	recs << g.rec(3, 3)
	recs << g.rec(2, 2)
	cases['algo-change'] = recs
	// a non-genesis first prev-hash
	g = JssGen{
		seq:  41
		prev: jss_digest('sha2-256', 777)
	}
	cases['mid-stream-start'] = [g.rec(3, 3), g.rec(3, 3)]
	return cases
}

// ── (1) golden ──────────────────────────────────────────────────────────────

fn test_spliced_run_objects_are_byte_equal_to_the_p5_seals_151() {
	mut frames := 0
	mut objects := 0
	for name, recs in jss_cases() {
		want := jss_reference(recs)
		got := jss_splice(recs)
		assert got.len == want.len, '${name}: ${got.len} run objects, the P5 seal made ${want.len}'
		for i, w in want {
			g := got[i]
			assert g.first_seq == w.first_seq, '${name} object ${i}: first seq ${g.first_seq}, want ${w.first_seq}'
			assert g.count == w.count, '${name} object ${i}: ${g.count} frames, want ${w.count}'
			assert g.head == w.head, '${name} object ${i}: head ${g.head}, want ${w.head}'
			assert g.body == w.body, '${name} object ${i}: body of ${g.body.len} B differs from the P5 seal\'s ${w.body.len} B'
			frames += g.count
			objects++
		}
	}
	eprintln('seal-stream 151 P9 golden: ${objects} run objects, ${frames} frames byte-equal to the P5 seal')
}

// ── (2) a record not read whole is refused ──────────────────────────────────

fn test_a_cut_record_is_refused_as_the_decoder_refuses_it_151() {
	mut g := JssGen{}
	rec := g.rec(4, 4)
	mut cuts := 0
	for cut in 0 .. rec.body.len {
		short := rec.body[..cut]
		dec_ok := if _ := jrn_run_decode(short) { true } else { false }
		mut a := jrun_splice_new()
		mut fin := []JrunSpliceOut{}
		spl_ok := if _ := jrun_splice_record(mut a, mut fin, short, 4) { true } else { false }
		assert spl_ok == dec_ok, 'cut ${cut} of ${rec.body.len}: the splice ${if spl_ok { 'took' } else { 'refused' }} it, the decoder ${if dec_ok { 'reads' } else { 'refuses' }} it'
		cuts++
	}
	// a frame cut inside is refused (the cut ends inside the last digest)
	mut a := jrun_splice_new()
	mut fin := []JrunSpliceOut{}
	if _ := jrun_splice_record(mut a, mut fin, rec.body[..rec.body.len - 1], 4) {
		assert false, 'a record cut inside its last digest was spliced'
	}
	// a name index past the record's names is refused
	mut bad := jrn_run_enc_start(jrs_tenant, 's', 'sha2-256', 1, jrn_genesis_prev, 64) or {
		panic(err)
	}
	bad.buf << u8(3) // name index 3 with no name before it
	if _ := jrun_splice_record(mut a, mut fin, bad.buf, 1) {
		assert false, 'a name index past the names was spliced'
	}
	eprintln('seal-stream 151 P9 refusals: ${cuts} cuts')
}

// ── (3) blobs ───────────────────────────────────────────────────────────────

fn test_run_blobs_read_old_and_new_151() {
	mut gz := 0
	mut gv := 0
	for name, recs in jss_cases() {
		for f in jss_splice(recs) {
			blob := jrun_blob_encode(f.body)
			back := jrun_blob_decode(blob) or { panic('${name}: ${err}') }
			assert back == f.body, '${name}: the blob does not decode to its body'
			// a blob as the P5 seal wrote it (V's zlib at its best level)
			z := zlib.compress(f.body) or { panic(err) }
			mut old := jrun_blob_magic.bytes()
			if z.len < f.body.len {
				old << jrun_form_zlib
				old << z
			} else {
				old << jrun_form_raw
				old << f.body
			}
			oback := jrun_blob_decode(old.bytestr()) or { panic('${name} old: ${err}') }
			assert oback == f.body, '${name}: a P5 blob does not decode to its body'
			gz += blob.len
			gv += old.len
		}
	}
	eprintln('seal-stream 151 P9 blobs: miniz ${gz} B, V best ${gv} B (${f64(gz) * 100 / f64(gv):.1f} %)')
	assert f64(gz) <= f64(gv) * 1.05, 'miniz blobs ${gz} B over V best ${gv} B + 5 %'
}

// ── (4) the seal's cost ──────────────────────────────────────────────────────

fn jss_all(j cx.Node, from int, n int) {
	at := [cx.mk_entry('actor', cx.mk_string('service:all')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string('none'))]
	mut evs := []cx.Node{}
	for i in from .. from + n {
		evs << jrs_event(i)
	}
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), cx.mk_map(at)]) or {
		panic('append-all ${from}')
	}
	assert !is_err_value(r), 'append-all ${from}: ${render_canonical(r)}'
}

fn jss_files(dir string) i64 {
	mut total := i64(0)
	for e in os.ls(dir) or { []string{} } {
		p := os.join_path(dir, e)
		total += if os.is_dir(p) { jss_files(p) } else { i64(os.file_size(p)) }
	}
	return total
}

struct JssCost {
	us        f64 // the seals' time a record
	instr     f64 // their instructions a record (0: not read on this box)
	alloc     u64 // the bytes they allocated in all
	per_bytes f64 // all store files a record after the seal, closed
}

fn jss_seal_cost(shape string) JssCost {
	root := jrs_root('stream_${shape}')
	defer {
		g_jrn_run_lane = false
		g_jrn_run_exp = 0
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	caps_set_all()
	j := jrs_open(url)
	g_jrn_run_exp = 1
	n := 12000
	g_jrun_seals = 0
	g_jrun_seal_ns = 0
	g_jrun_seal_instr = 0
	g_jrun_seal_alloc = 0
	if shape == 'single' {
		for i in 1 .. n + 1 {
			jrs_append(j, i)
		}
	} else {
		for p in 0 .. n / 200 {
			jss_all(j, 1 + p * 200, 200)
		}
	}
	mut ms := jrs_ms(j)
	store_cxpack_seal_log(mut ms) or { panic(err) }
	store_seal_join(mut ms) or { panic(err) }
	mut sealed := 0
	for c in jrs_catalog(j) {
		sealed += c.count
	}
	assert sealed == n, '${shape}: ${sealed} of ${n} records sealed'
	c := JssCost{
		us:    f64(g_jrun_seal_ns) / 1000.0 / f64(n)
		instr: f64(g_jrun_seal_instr) / f64(n)
		alloc: g_jrun_seal_alloc
	}
	seals := g_jrun_seals
	jrs_close(j)
	per := f64(jss_files(os.join_path(root, 's'))) / f64(n)
	ms_all := c.us * f64(n) / 1000.0
	eprintln('seal-stream 151 P9 cost ${shape}: ${seals} seals, ${ms_all:.1f} ms = ${c.us:.3f} us a record, ${c.instr:.0f} instr a record, ${c.alloc} B allocated, all files ${per:.1f} B a record')
	return JssCost{
		...c
		per_bytes: per
	}
}

fn test_the_seals_cost_151() {
	for shape in ['single', 'pages'] {
		c := jss_seal_cost(shape)
		// design-store151c NOTE 13:37 + 14:05: <= 2 MB allocated a seal of 12k (P5
		// 24.5 MB), census ALL files <= 60 B a record (P5 56.7); the seal's
		// instructions (its deflate's, at level 2) are printed, not gated — the
		// splice's own are, in (4b)
		assert c.alloc <= jss_gate_alloc, '${shape}: the seals allocated ${c.alloc} B for 12,000 records (gate ${jss_gate_alloc})'
		assert c.per_bytes <= jss_gate_census, '${shape}: all store files ${c.per_bytes:.1f} B a record (gate ${jss_gate_census})'
	}
}

const jss_gate_splice = 3000.0
const jss_gate_alloc = u64(2 * 1024 * 1024)
const jss_gate_census = 60.0

// ── (4b) the splice alone ───────────────────────────────────────────────────

// jss_recs — n #75-shaped frames in records of `per`, chained from genesis
fn jss_recs(n int, per int) [][]u8 {
	mut out := [][]u8{}
	mut prev := jrn_genesis_prev
	mut k := 0
	for seq := 1; seq <= n; seq += per {
		mut e := jrn_run_enc_start(jrs_tenant, 'sync/x', 'sha2-256', seq, prev, 256) or {
			panic(err)
		}
		for _ in 0 .. per {
			k++
			h := jss_digest('sha2-256', k)
			e.add('service:sync${k % 3}', 'binding:t', jss_ts(k * 5 + 1), '[delta op=:create identity="acct-${k}" [record [id "acct-${k}"] [name "Account ${k}"] [owner "user-${k % 17}"] [amount ${(k * 37) % 10000}] [status :open]]]',
				h) or { panic(err) }
			prev = h
		}
		out << e.buf
	}
	return out
}

fn test_the_splice_alone_151() {
	for per in [1, 200] {
		recs := jss_recs(12000, per)
		mut best := u64(0)
		mut bytes := 0
		for rep in 0 .. 3 {
			mut a := jrun_splice_raw()
			mut fin := []JrunSpliceOut{}
			i0 := jrun_instructions()
			for r in recs {
				jrun_splice_record(mut a, mut fin, r, per) or { panic(err) }
				for f in fin {
					bytes += f.blob.len
				}
				fin.clear()
			}
			if a.on {
				bytes += (a.finish() or { panic(err) }).blob.len
			}
			ins := jrun_instructions() - i0
			if rep == 0 || ins < best {
				best = ins
			}
		}
		per_rec := f64(best) / 12000.0
		eprintln('seal-stream 151 P9 splice alone, records of ${per}: ${per_rec:.0f} instr a record (best of 3; ${bytes / 3} B of run bodies)')
		if best > 0 {
			$if prod {
				assert per_rec <= jss_gate_splice, 'the splice ${per_rec:.0f} instr a record, records of ${per} (gate ${jss_gate_splice})'
			}
		}
	}
}

// ── (5) a blob put copies no blob ───────────────────────────────────────────

fn test_a_blob_put_copies_no_blob_151() {
	root := jrs_root('blobput')
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	j := jrs_open('file://${root}/s')
	mut ms := jrs_ms(j)
	mut b := []u8{len: 1 << 20}
	for i in 0 .. b.len {
		b[i] = u8((i * 2654435761) >> 13)
	}
	raw := b.bytestr()
	a0 := gc_thread_allocated()
	key := store_put_blob_local(mut ms, raw) or { panic(err) }
	took := gc_thread_allocated() - a0
	back := store_get_blob_local(ms, key) or { panic(err) }
	assert back == raw, 'the blob does not read back'
	again := store_put_blob_local(mut ms, raw) or { panic(err) }
	assert again == key
	eprintln('seal-stream 151 P9 blob put: 1 MiB blob, ${took} B allocated')
	assert took <= u64(64 * 1024), 'a 1 MiB blob put allocated ${took} B (a copy of the blob is 1,048,576)'
	jrs_close(j)
}
