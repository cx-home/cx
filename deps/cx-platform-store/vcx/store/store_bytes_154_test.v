module store

// cx-platform-store#154 — the bytes a small journal record costs on disk, the
// rowab kit's shape (design-store151b rowab.cx: 12,000 `[delta op=:create
// identity=r-N [record [id r-N] [name 'Account x'] [email 'u@example.test']]]`
// in 60 `$journal:append-all` pages of 200, one stream, file://).
//
// (a) a closed store keeps no blocks past its files' ends: the active log's
//     F_PREALLOCATE reservation (pack_active_reserve, cx-platform-store#17)
//     is given back at close. The store judge read 3,840 KB du for 2,140 KB
//     apparent on store main 785ba32d (12-09, 09:30 ET): ~1.7 MB of a 2 MiB
//     reservation past the log's end, kept after close. Bar: du <= apparent
//     + 16 KB (one APFS block of slack a file).
// (b) a census of the apparent bytes a record by part, printed (no bar here:
//     the parts are read, then cut or named as a feature's cost).
import cx
import code { caps_set_all, is_err_value }
import os
import sync.stdatomic
import time

// cx-platform-store#212 S2 (DESIGN-212 rev 2, https://github.com/cx-home/cx-platform-store/issues/212#issuecomment-7860156326;
// RULING dispatcher 00:29 ET 12-19 on BAR-ASK design-store212a 22:35 ET 12-18 = yes): (c) and (d)
// read 106 B a record after the next open for write has drained (the open's job waited for, then
// the close); a never-sealed store's first close seals nothing and is held at <= 153 B a record.

fn by_ev(i int) cx.Node {
	return (cx.parse('[delta op=:create identity="r-${i}" [record [id "r-${i}"] [name \'Account x\'] [email \'u@example.test\']]]') or {
		panic('parse')
	}).elements[0]
}

fn by_attr() cx.Node {
	return cx.mk_map([cx.mk_entry('stream', cx.mk_string('t/x')),
		cx.mk_entry('actor', cx.mk_string('service:t')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string('none'))])
}

// by_disk — (apparent bytes, bytes the blocks hold) of every file under `dir`,
// and one line a file
fn by_disk(dir string) (i64, i64, []string) {
	mut size := i64(0)
	mut owned := i64(0)
	mut lines := []string{}
	mut files := by_files(dir)
	files.sort()
	for p in files {
		mut st := C.stat{}
		if unsafe { C.stat(&char(p.str), &st) } != 0 {
			continue
		}
		s := i64(st.st_size)
		o := i64(st.st_blocks) * 512
		size += s
		owned += o
		lines << '  ${os.file_name(p)}: apparent=${s} du=${o}'
	}
	return size, owned, lines
}

fn by_files(dir string) []string {
	mut out := []string{}
	for e in os.ls(dir) or { []string{} } {
		p := os.join_path(dir, e)
		if os.is_dir(p) {
			out << by_files(p)
		} else {
			out << p
		}
	}
	return out
}

fn by_u32(d []u8, at int) int {
	return int((u32(d[at]) << 24) | (u32(d[at + 1]) << 16) | (u32(d[at + 2]) << 8) | u32(d[at + 3]))
}

// the active log's J records (their frames and payload bytes) and its 32-byte-keyed objects
struct ByLog {
	len i64
mut:
	payload i64
	frames  int
	obj     i64
}

fn by_log(root string) ByLog {
	d := os.read_bytes(os.join_path(root, '.cxpack-active')) or { panic('no active log') }
	mut l := ByLog{
		len: d.len
	}
	mut at := 16
	for at + 8 <= d.len {
		klen := by_u32(d, at)
		blen := by_u32(d, at + 4)
		end := at + 8 + klen + blen
		if end + 4 > d.len {
			break
		}
		if klen == 1 && d[at + 8] == `J` {
			r := jrn_run_decode(d[at + 8 + klen..end]) or { panic('a J record is not a run: ${err.msg()}') }
			for f in r.frames {
				l.payload += f.payload.len
			}
			l.frames += r.frames.len
		} else if klen == 32 {
			l.obj += blen
		}
		at = end + 4
	}
	return l
}

fn by_ms(j cx.Node) &MemStore {
	jj, _, _ := jrn_get_open(j)
	return store_lookup(jj.store_id) or { panic('store') }
}

// by_drain_wait — the test hook of the ruled form: the seal job the open for write began
// (store_jrun_open_drain), waited for to its end by the store's own wait (jrun_seal_bg_wait; no
// sleep of the test's). Answers whether the open had begun one.
fn by_drain_wait(j cx.Node) bool {
	ms := by_ms(j)
	if jrun_bg_get(ms) == unsafe { nil } {
		return false
	}
	jrun_seal_bg_wait(ms)
	return true
}

fn by_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'), cx.mk_string('acme')]) or {
		panic('open')
	}
}

fn by_write(root string, n_pages int) string {
	url := 'file://${root}'
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open')
	}
	for p in 0 .. n_pages {
		mut evs := []cx.Node{}
		for k in 0 .. 200 {
			evs << by_ev(p * 200 + k)
		}
		r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), by_attr()]) or {
			panic('append-all')
		}
		assert !is_err_value(r), 'page ${p}'
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	return root
}

// (a) ───────────────────────────────────────────────────────────────────────

fn test_a_closed_store_keeps_no_blocks_past_its_files_ends_154() {
	$if !macos {
		return // the reservation is macOS's F_PREALLOCATE (a no-op elsewhere)
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_bytes_154_a_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	by_write(root, 60)
	size, owned, lines := by_disk(root)
	println('BYTES-154 (a) 12000 records closed: apparent=${size} B (${size / 12000} B a record) du=${owned} B (${owned / 12000} B a record)')
	for l in lines {
		println(l)
	}
	assert owned <= size + 16 * 1024, 'a closed 12,000-record store holds ${owned} B of blocks for ${size} B of files: the active log kept its reservation past its end after close'
	assert owned / 12000 <= 180, 'du ${owned / 12000} B a record (target <= 180)'
}

// (b) ───────────────────────────────────────────────────────────────────────

// The census of the closed store's apparent bytes by part. The active log is
// a CXPKLOG6 log: a 16 B header, then records `klen:u32 blen:u32 key blob
// crc:u32`. `J` records are journal runs (journal_run.v: a header, then a
// frame a record: names, ts, payload length, the payload document's canonical
// text, the chain hash's 32 raw bytes); `L` / `C` records are a commit's refs
// lines (the aliases: the stream head) and its lineage acts; 32-byte keyed
// records are content-addressed objects.
fn test_b_census_of_a_records_bytes_by_part_154() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_bytes_154_b_${os.getpid()}')
	os.rmdir_all(root) or {}
	// the census reads the log's raw form: no run seal (P19b's close seal
	// would leave the log empty; (c) reads the sealed form)
	g_jrun_seal_bytes = 1 << 30
	defer {
		g_jrun_seal_bytes = 0
		os.rmdir_all(root) or {}
	}
	n := 12000
	by_write(root, n / 200)
	size, _, lines := by_disk(root)
	log := os.join_path(root, '.cxpack-active')
	d := os.read_bytes(log) or { panic('no active log at ${log}: ${lines}') }
	mut frame_rec := i64(0) // record framing: klen, blen, key, crc
	mut run_payload := i64(0)
	mut run_hash := i64(0)
	mut run_hdr := i64(0)
	mut run_other := i64(0) // names, ts, payload length (frame overhead)
	mut frames := 0
	mut runs := 0
	mut lin_bytes := i64(0)
	mut lin_refs := i64(0)
	mut lin_recs := 0
	mut obj_bytes := i64(0)
	mut objs := 0
	mut other := i64(0)
	mut at := 16
	for at + 8 <= d.len {
		klen := by_u32(d, at)
		blen := by_u32(d, at + 4)
		end := at + 8 + klen + blen
		if end + 4 > d.len {
			break
		}
		blob := d[at + 8 + klen..end]
		frame_rec += 12 + klen
		if klen == 1 && d[at + 8] == `J` {
			r := jrn_run_decode(blob) or { panic('a J record is not a run: ${err.msg()}') }
			mut hdr := r
			hdr.frames = []
			h := jrn_run_encode(&hdr) or { panic(err) }
			runs++
			run_hdr += h.len
			mut pl := i64(0)
			for f in r.frames {
				pl += f.payload.len
			}
			frames += r.frames.len
			run_payload += pl
			run_hash += 32 * r.frames.len
			run_other += blob.len - h.len - pl - 32 * r.frames.len
		} else if klen == 1 && (d[at + 8] == `L` || d[at + 8] == `C`) {
			lin_recs++
			lin_bytes += blen
			if d[at + 8] == `L` && blen >= 4 {
				lin_refs += by_u32(blob, 0)
			}
		} else if klen == 32 {
			objs++
			obj_bytes += blen
		} else {
			other += blen
		}
		at = end + 4
	}
	logn := i64(d.len)
	println('BYTES-154 (b) census: ${n} records, store apparent=${size} B = ${f64(size) / n:.1f} B a record; active log ${logn} B')
	println('  run frames: ${frames} in ${runs} J records')
	println('  entry payload (the event document, canonical text): ${run_payload} B = ${f64(run_payload) / n:.1f} B a record')
	println('  chain hash (32 raw bytes a frame): ${run_hash} B = ${f64(run_hash) / n:.1f} B a record')
	println('  frame fields (actor/authority name index, ts, payload length): ${run_other} B = ${f64(run_other) / n:.1f} B a record')
	println('  run headers (tenant, stream, algo, first seq, prev hash): ${run_hdr} B = ${f64(run_hdr) / n:.1f} B a record')
	println('  aliases + lineage (L/C records, packed): ${lin_bytes} B in ${lin_recs} records = ${f64(lin_bytes) / n:.1f} B a record (refs lines ${lin_refs} B of it)')
	println('  objects (32-byte-keyed records): ${obj_bytes} B in ${objs} = ${f64(obj_bytes) / n:.1f} B a record')
	println('  log framing (klen, blen, key, crc a record) + header: ${frame_rec + 4 * (runs + lin_recs + objs) + 16} B = ${f64(frame_rec + 4 * (runs + lin_recs + objs) + 16) / n:.1f} B a record')
	println('  other log records: ${other} B; files beside the log: ${size - logn} B = ${f64(size - logn) / n:.1f} B a record')
	for l in lines {
		println(l)
	}
	assert frames == n, '${frames} run frames for ${n} appends'
}

// (c) ───────────────────────────────────────────────────────────────────────
// P19b (store judge 12-09, bar RULING 08:12 12-08 (4)): a background run seal
// (P12) installs its prefix while later appends keep the log holding, and the
// sealed runs' raw J records stayed in the log beside their run objects until
// the 8 MiB bound — every sealed record kept twice (forced-seal read 12-09:
// the closed store is 43.8 B a record once sealed, 178 B before). Bars on a
// closed 12,000-record store: the log's objects <= 9 B a record, the log <=
// its run payload + 48 B a frame it holds, the store <= 2x sqlite's 53 B a
// record (106 B). Since cx-platform-store#212 (RULING 00:29 ET 12-19) the 106 B,
// 9 B and 48 B bars are read after the next open for write has drained, and the
// first close of the never-sealed store is held at <= 153 B a record with no
// close seal (by_c_reopen_form below).
fn test_c_a_closed_store_keeps_no_sealed_run_twice_154() {
	by_c_reopen_form()
}

// (d) ───────────────────────────────────────────────────────────────────────
// P19c (design-store151n BAR READ 12-10, section 3): a store whose process exits
// without journal:close. The row program never closes: its log keeps every
// sealed run's records beside the run objects, and a later open for write +
// close kept them (a replayed log counted no dead runs) and kept the log's
// reservation (the reopened handle never appended): 178.4 B a record, du
// 3,840 KB for 2,141 KB. Bar: after the child exits, reopen for write and
// close: <= 106 B a record apparent, du <= apparent + 64 KiB, log <= payload +
// 48 B a frame.

// testsuite_begin — the child of (d): writes the row's 12,000 records under
// CX_BYTES154_CHILD and exits without a close
fn testsuite_begin() {
	root := os.getenv('CX_BYTES154_CHILD')
	if root == '' {
		return
	}
	caps_set_all()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'), cx.mk_string('acme')]) or {
		panic('open')
	}
	for p in 0 .. 60 {
		mut evs := []cx.Node{}
		for k in 0 .. 200 {
			evs << by_ev(p * 200 + k)
		}
		r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), by_attr()]) or {
			panic('append-all')
		}
		assert !is_err_value(r), 'page ${p}'
	}
	exit(0)
}

fn test_d_a_store_dropped_without_a_close_reopened_and_closed_154() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_bytes_154_d_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	n := 12000
	os.setenv('CX_BYTES154_CHILD', root, true)
	res := os.execute('"${os.executable()}"')
	os.unsetenv('CX_BYTES154_CHILD')
	assert res.exit_code == 0, 'the child: ${res.output}'
	size0, owned0, _ := by_disk(root)
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'), cx.mk_string('acme')]) or {
		panic('reopen')
	}
	// the ruled form: the open's drain job is waited for before the close
	drained := by_drain_wait(j)
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	println('BYTES-154 (d) the reopen began a drain job: ${drained}')
	size, owned, lines := by_disk(root)
	d := os.read_bytes(os.join_path(root, '.cxpack-active')) or { panic('no active log') }
	mut payload := i64(0)
	mut frames := 0
	mut at := 16
	for at + 8 <= d.len {
		klen := by_u32(d, at)
		blen := by_u32(d, at + 4)
		end := at + 8 + klen + blen
		if end + 4 > d.len {
			break
		}
		if klen == 1 && d[at + 8] == `J` {
			r := jrn_run_decode(d[at + 8 + klen..end]) or { panic('a J record is not a run: ${err.msg()}') }
			for f in r.frames {
				payload += f.payload.len
			}
			frames += r.frames.len
		}
		at = end + 4
	}
	println('BYTES-154 (d) exit without close, ${n} records: after the exit apparent=${size0} du=${owned0}; reopened + closed apparent=${size} B (${f64(size) / n:.1f} B a record) du=${owned}; log ${d.len} B holds ${frames} frames, payload ${payload} B; close seals ${g_jrun_close_seals}')
	for l in lines {
		println(l)
	}
	assert size <= 106 * i64(n), 'the reopened + closed store is ${size} B for ${n} records (bar 106 B a record)'
	assert owned <= size + 64 * 1024, 'du ${owned} B for ${size} B apparent (bar apparent + 64 KiB)'
	assert i64(d.len) <= payload + 48 * i64(frames) + 4096, 'the log is ${d.len} B for ${frames} frames of ${payload} B payload (bar payload + 48 B a frame)'
}

// (c), the ruled form (RULING 00:29 ET 12-19) ───────────────────────────────────
// A never-sealed 12,000-record store's first close seals nothing (cx-platform-store#212 P1: no
// seal under the log's 8 MiB rotation size) and keeps its raw runs: 0 close seals, the log <= its
// payload + 48 B a frame, the store <= 153 B a record. Its next open for write begins a job on
// those runs (cx-platform-store#197 P5's open drain); the job waited for, the close adopts it and
// seals the rest: <= 106 B a record (DESIGN-212 expects about 47), the log's objects <= 9 B a
// record.
fn by_c_reopen_form() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_bytes_154_cr_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	n := 12000
	cs0 := g_jrun_close_seals
	by_write(root, n / 200)
	cs := g_jrun_close_seals - cs0
	size, _, lines := by_disk(root)
	l := by_log(root)
	println('BYTES-154 (c) first close of ${n} records: close seals ${cs}; store apparent=${size} B (${f64(size) / n:.1f} B a record); log ${l.len} B holds ${l.frames} frames, payload ${l.payload} B, objects ${l.obj} B')
	for x in lines {
		println(x)
	}
	j := by_open(root)
	drained := by_drain_wait(j)
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	size2, _, lines2 := by_disk(root)
	l2 := by_log(root)
	println('BYTES-154 (c) reopened for write, its drain job waited for (${drained}), closed: store apparent=${size2} B (${f64(size2) / n:.1f} B a record); log ${l2.len} B holds ${l2.frames} frames, payload ${l2.payload} B, objects ${l2.obj} B = ${f64(l2.obj) / n:.1f} B a record')
	for x in lines2 {
		println(x)
	}
	assert cs == 0, 'the first close of a never-sealed ${n}-record store sealed ${cs} times (bar 0: it closes raw)'
	assert l.len <= l.payload + 48 * i64(l.frames) + 4096, 'at the first close the log is ${l.len} B for ${l.frames} frames of ${l.payload} B payload (bar payload + 48 B a frame)'
	assert size <= 153 * i64(n), 'the first close leaves ${size} B for ${n} records (bar 153 B a record)'
	assert drained, 'the open for write began no seal job on a log of ${l.len} B of raw runs (store_jrun_open_drain)'
	assert size2 <= 106 * i64(n), 'after the drained reopen the closed store is ${size2} B for ${n} records (bar 106 B a record)'
	assert l2.obj <= 9 * i64(n), 'after the drained reopen the log holds ${l2.obj} B of objects for ${n} records (bar 9 B a record)'
	assert l2.len <= l2.payload + 48 * i64(l2.frames) + 4096, 'after the drained reopen the log is ${l2.len} B for ${l2.frames} frames of ${l2.payload} B payload (bar payload + 48 B a frame)'
}

// (e) ───────────────────────────────────────────────────────────────────────
// cx-platform-store#212 S2: the reopened never-sealed store's appending and closing thread seals
// nothing while the open's drain job runs, and a close that comes before the job is done lets it
// go (P5's close does not wait) and adds no close seal. The job's worker is held at its start
// (g_jrun_bg_hold, #186's seam) through ten pages and the close; a watchdog lets it go after 30 s
// so a form that waits for the job reads red, not a hang.
@[heap]
struct ByDog {
mut:
	stop  u64
	fired u64
}

fn by_watchdog(mut d ByDog) {
	t0 := time.now()
	for stdatomic.load_u64(&d.stop) == 0 {
		if time.since(t0) > 30 * time.second {
			stdatomic.store_u64(&d.fired, 1)
			stdatomic.store_u64(&g_jrun_bg_hold, 0)
			return
		}
		time.sleep(1 * time.millisecond)
	}
}

fn test_e_a_reopened_store_seals_nothing_on_its_thread_while_its_drain_runs_212() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_bytes_154_e_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		stdatomic.store_u64(&g_jrun_bg_hold, 0)
		os.rmdir_all(root) or {}
	}
	n := 12000
	by_write(root, n / 200)
	s0 := g_jrun_seals
	c0 := g_jrun_close_seals
	stdatomic.store_u64(&g_jrun_bg_hold, 1)
	mut dog := &ByDog{}
	t := spawn by_watchdog(mut dog)
	j := by_open(root)
	job := jrun_bg_get(by_ms(j))
	began := job != unsafe { nil }
	for p in 0 .. 10 {
		mut evs := []cx.Node{}
		for k in 0 .. 200 {
			evs << by_ev(n + p * 200 + k)
		}
		r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), by_attr()]) or {
			panic('append-all after the reopen')
		}
		assert !is_err_value(r), 'page ${p} after the reopen'
	}
	appends_seals := g_jrun_seals - s0
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	done_at_close := began && stdatomic.load_u64(&job.done) != 0
	seals := g_jrun_seals - s0
	close_seals := g_jrun_close_seals - c0
	stdatomic.store_u64(&dog.stop, 1)
	t.wait()
	fired := stdatomic.load_u64(&dog.fired) != 0
	// the let-go job runs to its end before the store's files go
	stdatomic.store_u64(&g_jrun_bg_hold, 0)
	if began {
		for stdatomic.load_u64(&job.done) == 0 {
			time.sleep(100 * time.microsecond)
		}
	}
	println('BYTES-154 (e) reopened ${n}-record store, 10 pages while its drain job is held: job begun ${began}, seals on the appending thread ${appends_seals}, after the close ${seals}, close seals ${close_seals}, job done at the close ${done_at_close}, the close waited for the job (watchdog) ${fired}')
	assert began, 'the open for write began no drain job on a never-sealed ${n}-record log'
	assert appends_seals == 0, 'the appending thread sealed ${appends_seals} times while the drain job ran'
	assert !fired, 'the close waited for the running drain job (the watchdog let it go after 30 s)'
	assert !done_at_close, 'the drain job was done at the close (the close was to come before it)'
	assert seals == 0, 'the reopened store sealed ${seals} times on its thread, the close included'
	assert close_seals == 0, 'the close that let the running job go sealed ${close_seals} times'
}
