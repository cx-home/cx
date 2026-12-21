module cxstore

import os

// cx-platform-store#151 (design-store151a change 3, piece P5): the log's seal
// with run records (v6 logs).
//   (1) a log holding run records the store has not sealed does not rotate (a
//       rotation would take them into a sealing log, whose run records are not
//       read): refused, and the records stay readable;
//   (2) once the store sealed them (runs_sealed), the log rotates: the fresh log
//       is v6, the sealing log is v6, and a kill before the adoption reopens —
//       the sealing log's objects read, its run records are not the store's;
//   (3) a spare log made before the runs were on (v5) is not taken by a v6
//       rotation.

fn als_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_log_run_seal_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn als_open(dir string) &PackObjectBackend {
	mut be := open_pack_object_backend(dir)
	be.set_active_seal(1 << 20)
	be.set_runs_on(true)
	be.set_runs_seal(true)
	be.seed_index() or { panic(err) }
	return be
}

fn als_flush(mut be PackObjectBackend, i int) []u8 {
	key := be.put_object('[o i=${i}]'.bytes()) or { panic(err) }
	be.run_stage([u8(1), u8(i), u8(i + 1), u8(i + 2)]) or { panic(err) }
	be.flush_with_refs_lin('', 'V\tdocs\tinsert\t${i}\n') or { panic(err) }
	return key
}

fn test_a_log_with_unsealed_runs_does_not_rotate_151() {
	dir := als_dir('refuse')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut be := als_open(dir)
	for i in 0 .. 5 {
		als_flush(mut be, i)
	}
	assert be.run_count() == 5
	if _ := be.seal_rotate() {
		assert false, 'a log holding 5 unsealed run records rotated'
	}
	assert !be.sealing_on()
	assert be.run_count() == 5
	for i in 0 .. 5 {
		assert (be.run_blob(i) or { panic(err) }) == [u8(1), u8(i), u8(i + 1), u8(i + 2)]
	}
	be.release()
}

fn test_a_sealed_v6_log_rotates_and_its_sealing_log_reopens_151() {
	dir := als_dir('rot')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut be := als_open(dir)
	mut keys := [][]u8{}
	for i in 0 .. 6 {
		keys << als_flush(mut be, i)
	}
	assert be.run_log_bytes() > 0
	be.runs_sealed()
	assert be.run_count() == 0 && be.run_log_bytes() == 0
	spec := be.seal_rotate() or { panic(err) }
	_ = spec
	assert be.log_magic() == pack_active_magic6, 'the fresh log after the rotation: ${be.log_magic()}'
	sealing := os.join_path(dir, pack_sealing_name)
	m := os.read_bytes(sealing) or { panic(err) }
	assert m[..8].bytestr() == pack_active_magic6
	// a run after the rotation lands in the fresh log
	keys << als_flush(mut be, 6)
	assert be.run_count() == 1
	// a kill before the adoption: reopen over the sealing log
	be.release()
	mut re := als_open(dir)
	objs := re.load_objects() or { panic('reopen over a v6 sealing log: ${err}') }
	assert re.sealing_on(), 'the open did not find the seal to finish'
	for k in keys {
		assert k.hex() in objs, 'object ${k.hex()} lost'
	}
	// the sealing log's run records are not the store's; the active log's are
	assert re.run_count() == 1
	assert (re.run_blob(0) or { panic(err) }) == [u8(1), u8(6), u8(7), u8(8)]
	re.release()
}

fn test_a_v5_spare_is_not_taken_by_a_v6_rotation_151() {
	dir := als_dir('spare')
	defer {
		os.rmdir_all(dir) or {}
	}
	sp := os.join_path(dir, 'x.log')
	pack_active_create_runs(sp, 7, []u8{}, true, false, 0, false) or { panic(err) }
	assert !spare_form_is(sp, true)
	assert spare_form_is(sp, false)
	pack_active_create_runs(sp, 7, []u8{}, true, false, 0, true) or { panic(err) }
	assert spare_form_is(sp, true)
}
