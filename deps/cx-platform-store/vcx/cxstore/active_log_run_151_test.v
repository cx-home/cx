module cxstore

import os

// cx-platform-store#151 (design-store151a change 2, piece P3, red/green (3)):
// the active log's RUN record — key `J`, one run of one journal stream, in a v6
// log (CXPKLOG6). A backend whose runs are on writes v6 logs; a run staged for a
// flush reaches the log in that flush's one append and one CRC, beside the
// flush's objects and lineage record.
//   (1) runs written, reopened: every run body reads back byte-equal, in order;
//   (2) crash-and-replay at EVERY byte of the last flush's append: the run is
//       whole or absent (its own CRC; it is framed after the flush's objects and
//       before its lineage record), every run before it is kept, and a
//       re-append after the reopen lands;
//   (3) a reset (seal) carries the runs into the fresh v6 log, in order;
//   (4) a v5 log written with runs off still opens and reads; the first run
//       staged on it seals its objects and resets it into v6;
//   (5) a backend with runs off never writes a v6 log nor a run record;
//   (6) a flush whose objects fill the log (its publish resets the log) keeps
//       the flush's own run record: published before the reset, carried by it
//       (found by pjrn-p3e on the P10 lane-on suite, live_flat 2037: 'run
//       record 3455 did not read');
//   (7) the group-commit leader's deferred append (cx-private#2037 P24X) takes
//       the flush's runs too — none written under the lock: they read while
//       the append is deferred, a later commit's run_drop keeps them, the
//       settle publishes them in order, and a reopen reads them all.

fn alr_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_log_run_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn alr_body(i int) []u8 {
	mut b := []u8{}
	b << u8(1)
	for k in 0 .. 40 + i * 7 {
		b << u8((i * 31 + k) & 0xff)
	}
	return b
}

fn alr_open(dir string) &PackObjectBackend {
	mut be := open_pack_object_backend(dir)
	be.set_active_seal(1 << 20)
	be.set_runs_on(true)
	be.seed_index() or { panic(err) }
	return be
}

// alr_flush — one commit's flush: an object, a run, a lineage record
fn alr_flush(mut be PackObjectBackend, i int) []u8 {
	key := be.put_object('[o i=${i}]'.bytes()) or { panic(err) }
	idx := be.run_stage(alr_body(i)) or { panic(err) }
	assert idx == 0
	be.flush_with_refs_lin('', 'V\tdocs\tinsert\t${i}\n') or { panic(err) }
	return key
}

fn alr_runs(be &PackObjectBackend) [][]u8 {
	mut out := [][]u8{}
	for i in 0 .. be.run_count() {
		out << be.run_blob(i) or { panic(err) }
	}
	return out
}

fn test_run_records_round_trip_151() {
	dir := alr_dir('rt')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut be := alr_open(dir)
	for i in 0 .. 10 {
		alr_flush(mut be, i)
	}
	assert be.log_magic() == pack_active_magic6, 'a runs-on backend writes a v6 log: ${be.log_magic()}'
	assert alr_runs(be) == [][]u8{len: 10, init: alr_body(index)}
	be.release()
	mut re := alr_open(dir)
	got := alr_runs(re)
	assert got.len == 10, 'reopened: ${got.len} runs'
	for i, b in got {
		assert b == alr_body(i), 'run ${i} after the reopen'
	}
	re.release()
}

fn test_run_record_crash_at_every_byte_151() {
	dir := alr_dir('crash')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut be := alr_open(dir)
	mut keys := [][]u8{}
	for i in 0 .. 4 {
		keys << alr_flush(mut be, i)
	}
	path := os.join_path(dir, pack_active_name)
	before := os.file_size(path)
	keys << alr_flush(mut be, 4)
	be.release()
	full := os.read_bytes(path) or { panic(err) }
	assert u64(full.len) > before
	// the flush's records in order: its object, its run, its lineage record —
	// each with its own CRC. The run is whole or absent; a cut past it (inside
	// the lineage record) keeps it, and the store's directory trims a run past
	// its stream's head at open (journal_run.v, jrn_run_trim)
	mut jend := 0
	mut kinds := []u8{}
	mut at := int(before)
	for at + 8 <= full.len {
		kl := int(pack_active_get_u32(full, at))
		bl := int(pack_active_get_u32(full, at + 4))
		kinds << if kl == 1 { full[at + 8] } else { u8(`o`) }
		if kl == 1 && full[at + 8] == pack_active_run_key {
			jend = at + 8 + kl + bl + 4
		}
		at += 8 + kl + bl + 4
	}
	assert kinds == [u8(`o`), pack_active_run_key, pack_active_compact_key], 'the flush frames object, run, lineage: ${kinds.bytestr()}'
	for cut in int(before) .. full.len + 1 {
		os.write_file_array(path, full[..cut]) or { panic(err) }
		mut re := alr_open(dir)
		runs := alr_runs(re)
		whole := cut == full.len
		want := if cut >= jend { 5 } else { 4 }
		assert runs.len == want, 'cut at ${cut} of ${full.len}: ${runs.len} runs, want ${want}'
		for i, b in runs {
			assert b == alr_body(i), 'cut at ${cut}: run ${i}'
		}
		if whole {
			assert re.has_object(keys[4]), 'the whole flush: its object'
		}
		for k in keys[..4] {
			assert re.has_object(k), 'cut at ${cut}: an earlier object is lost'
		}
		if cut == int(before) + 3 || whole {
			// a re-append after the reopen lands and reads back
			alr_flush(mut re, 9)
			re.release()
			mut re2 := alr_open(dir)
			r2 := alr_runs(re2)
			assert r2.len == want + 1 && r2.last() == alr_body(9), 'cut at ${cut}: the re-append'
			re2.release()
		} else {
			re.release()
		}
	}
}

fn test_run_records_survive_the_reset_151() {
	dir := alr_dir('reset')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut be := alr_open(dir)
	mut keys := [][]u8{}
	for i in 0 .. 6 {
		keys << alr_flush(mut be, i)
	}
	be.active_seal_now() or { panic(err) }
	assert be.log_magic() == pack_active_magic6, 'the reset log is v6: ${be.log_magic()}'
	assert alr_runs(be) == [][]u8{len: 6, init: alr_body(index)}, 'the runs moved with the reset'
	alr_flush(mut be, 6)
	be.release()
	mut re := alr_open(dir)
	got := alr_runs(re)
	assert got == [][]u8{len: 7, init: alr_body(index)}, 'reopened after the reset: ${got.len} runs'
	for k in keys {
		assert re.has_object(k), 'a sealed object reads'
	}
	re.release()
}

fn test_v5_log_takes_runs_after_its_upgrade_151() {
	dir := alr_dir('v5')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut old := open_pack_object_backend(dir)
	old.set_active_seal(1 << 20)
	old.seed_index() or { panic(err) }
	mut keys := [][]u8{}
	for i in 0 .. 3 {
		keys << old.put_object('[v5 i=${i}]'.bytes()) or { panic(err) }
		old.flush_with_refs_lin('', 'V\tdocs\tinsert\t${i}\n') or { panic(err) }
	}
	assert old.log_magic() == pack_active_magic5, '(5) runs off: a v5 log (${old.log_magic()})'
	assert old.run_count() == 0
	if _ := old.run_stage(alr_body(0)) {
		assert false, '(5) a runs-off backend staged a run'
	}
	old.release()
	mut be := alr_open(dir)
	assert be.log_magic() == pack_active_magic5, 'reopened, the v5 log stands until a run'
	for k in keys {
		assert be.has_object(k)
	}
	alr_flush(mut be, 0)
	assert be.log_magic() == pack_active_magic6, 'the first run brings the log to v6'
	be.release()
	mut re := alr_open(dir)
	assert alr_runs(re) == [alr_body(0)]
	for k in keys {
		assert re.has_object(k), 'an object of the v5 log reads after the upgrade'
	}
	re.release()
}

fn alr_flush_bare(mut be PackObjectBackend, i int) {
	be.put_object('[b i=${i}]'.bytes()) or { panic(err) }
	be.run_stage(alr_body(i)) or { panic(err) }
	be.flush_with_refs_lin('', '') or { panic(err) }
}

// (6)
fn test_a_flush_that_fills_the_log_keeps_its_run_151() {
	dir := alr_dir('fill')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut be := alr_open(dir)
	be.set_active_seal(2) // the second object fills the log: its publish resets it
	for i in 0 .. 5 {
		alr_flush_bare(mut be, i)
		got := alr_runs(be)
		assert got == [][]u8{len: i + 1, init: alr_body(index)}, 'after flush ${i}: ${got.len} runs read back as written'
	}
	be.release()
	mut re := alr_open(dir)
	got := alr_runs(re)
	assert got == [][]u8{len: 5, init: alr_body(index)}, 'reopened: ${got.len} runs'
	re.release()
}

// (7)
fn test_a_deferred_append_carries_its_runs_151() {
	dir := alr_dir('lio')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut be := alr_open(dir)
	// the log exists before the deferred appends: a flush that creates the log
	// writes it at once (append_place takes a place only in a live log)
	alr_flush_bare(mut be, 0)
	assert be.run_count() == 1
	be.set_defer_sync(true)
	be.set_leadio(true)
	for i in 1 .. 5 {
		alr_flush_bare(mut be, i)
		mut io := be.leadio_pending()
		assert io != unsafe { nil }, 'flush ${i}: its append (objects + run) was not deferred'
		// the deferred run is the log's: a seal or a rotation counts it
		assert be.run_count() == i + 1, 'flush ${i}: ${be.run_count()} runs counted with one deferred'
		// deferred: the run reads at its log index from its staged bytes
		assert be.run_blob(i) or { panic('flush ${i}: the deferred run did not read: ${err}') } == alr_body(i)
		// a commit that will not land drops its own staged runs, not these
		be.run_drop()
		assert be.run_blob(i) or { panic('flush ${i}: run_drop took the deferred run') } == alr_body(i)
		assert leadio_write(mut io), 'flush ${i}: the leader write failed'
	}
	be.leadio_settle() or { panic(err) }
	assert be.run_count() == 5
	assert alr_runs(be) == [][]u8{len: 5, init: alr_body(index)}
	be.release()
	mut re := alr_open(dir)
	got := alr_runs(re)
	assert got == [][]u8{len: 5, init: alr_body(index)}, 'reopened: ${got.len} runs'
	re.release()
}

// (8) a full log holding run records is marked due, not sealed in-line: its
// runs seal into run objects first (store/journal_run_seal.v), then the log
// rotates on the store's background path at the level its commits asked. An
// in-line seal (the publish's own) resets the log at `full` and writes its
// segment at `full` whatever the commits asked (BGFL-1: a laned all-`none` row
// made 2 F_FULLFSYNC), and carries the unsealed runs into every fresh log, so a
// laned log never sheds them (classic commits hold lineage records, which
// already make a full log due instead).
fn test_a_full_log_holding_runs_is_due_not_sealed_in_line_151() {
	dir := alr_dir('due')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut be := alr_open(dir)
	be.set_active_seal(2)
	for i in 0 .. 3 {
		alr_flush_bare(mut be, i)
	}
	assert be.seal_is_due(), 'a full log holding run records is marked due'
	assert be.active_count() == 3, '${be.active_count()} objects in the log: an in-line seal moved them to a segment'
	assert alr_runs(be) == [][]u8{len: 3, init: alr_body(index)}
	be.release()
	mut re := alr_open(dir)
	assert alr_runs(re) == [][]u8{len: 3, init: alr_body(index)}, 'reopened'
	re.release()
}

// (9) a store whose runs are on creates its first log in the v6 form, so its
// first run is staged into it as is: no in-line seal to upgrade a v5 log (a
// segment and a log reset, each flushed `full` whatever the commits asked —
// the BGFL-1 laned twin's all-`none` row read exactly those 2 F_FULLFSYNC,
// once a store, at its first laned append)
fn test_a_log_created_with_runs_on_is_v6_from_the_start_151() {
	dir := alr_dir('v6new')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut be := alr_open(dir) // runs on before the first flush
	be.put_object('[first]'.bytes()) or { panic(err) }
	be.flush_with_refs_lin('', '') or { panic(err) }
	assert be.log_magic() == pack_active_magic6, 'the first log of a store with runs on: ${be.log_magic()}'
	alr_flush_bare(mut be, 0)
	assert be.active_count() == 2, '${be.active_count()} objects in the log after the first run: an in-line seal moved them to a segment'
	assert alr_runs(be) == [alr_body(0)]
	be.release()
}

// (P6 gate 6, https://github.com/cx-home/cx-platform-store/issues/151) a bulk
// flush — a journal run seal's commit stages every run and list blob of the
// streams it seals — keeps nothing of its size after it: the stage's block
// (the collector scans a block whole, so a cleared array's old slots kept
// every staged payload reachable), the dedup set, the packed acts buffer
fn test_bulk_flush_keeps_no_bulk_state_151() {
	d := alr_dir('bulk')
	defer {
		os.rmdir_all(d) or {}
	}
	mut be := alr_open(d)
	mut lin := []string{}
	for i in 0 .. 3000 {
		be.put_object('[o bulk=${i} pad="${'x'.repeat(64)}"]'.bytes()) or { panic(err) }
		lin << 'V\tdocs\tinsert\tbulk-${i}-${'y'.repeat(24)}'
	}
	be.flush_with_refs_lin('', lin.join('\n') + '\n') or { panic(err) }
	assert be.pending.len == 0
	assert be.pending.cap <= pack_pending_scan * 64, 'a 3,000-object flush left its stage block (cap ${be.pending.cap})'
	assert be.pending_ix.len == 0
	assert be.lin_pack.cap <= pack_active_keep_buf, 'a bulk flush left its packed acts buffer (${be.lin_pack.cap} B)'
	assert be.refs_pack.cap <= pack_active_keep_buf
	// a small flush keeps its block, its old slots zeroed (no payload held)
	for i in 0 .. 20 {
		be.put_object('[o small=${i}]'.bytes()) or { panic(err) }
	}
	be.flush_with_refs_lin('', 'V\tdocs\tinsert\tsmall\n') or { panic(err) }
	assert be.pending.len == 0
	words := be.pending.cap * int(sizeof(KeyedPayload)) / 8
	mut live := 0
	for w in 0 .. words {
		if unsafe { (&u64(be.pending.data))[w] } != 0 {
			live++
		}
	}
	assert live == 0, 'a flushed stage block still names ${live} words of staged objects'
	be.release()
}
