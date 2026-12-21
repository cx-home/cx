module cxstore

import os
import crypto.sha256

// log_index_hash_212_test.v — https://github.com/cx-home/cx-platform-store/issues/212 P2
// (DESIGN-212 rule 4; switch CX_STORE_212_P2, on unless =0): the active log's index keeps a
// key's 64-bit hash, not its bytes, and confirms a match against the key in the log record.
//   (1) two keys with one 64-bit hash (forced) are both stored and both read back — from the
//       log, after a reopen and from the sealed segment; a third key of that hash is not held;
//   (2) a reopened log builds the same index;
//   (3) a 16,384-object index is 0.5 MB or less (red with the switch off: ~1.1 MB);
//   (4) a put that finds its object already in the log reads one key from it, a new object's
//       put none.

fn lih_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_lih212_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn lih_open(d string) &PackObjectBackend {
	mut be := open_pack_object_backend(d)
	be.set_active_seal(64 << 20)
	be.seed_index() or { panic(err) }
	return be
}

fn lih_blob(i int, n int) []u8 {
	mut b := []u8{len: n, init: u8((index * 7 + i * 131 + 3) & 0xff)}
	// distinct for every i
	for j in 0 .. 4 {
		b[j] = u8(i >> (8 * j))
	}
	return b
}

fn test_two_keys_of_one_hash_are_both_held_212() {
	d := lih_dir('coll')
	li_hash_force_set(u64(0x5eed_0212))
	defer {
		li_hash_force_set(0)
		os.rmdir_all(d) or {}
	}
	mut be := lih_open(d)
	mut keys := [][]u8{}
	mut want := [][]u8{}
	for i in 0 .. 6 {
		b := lih_blob(i, 40 + i * 17)
		keys << be.put_object(b) or { panic(err) }
		want << b
	}
	be.flush_with_refs('') or { panic(err) }
	assert be.active.len() == 6, 'the objects are not in the active log (${be.active.len()})'
	other := sha256.sum('not stored'.bytes())
	if li_hash_on() {
		assert be.active.mode == li_mode_hash
		// every key has the one hash: each lookup is decided by the key in the record
		for i in 0 .. 6 {
			assert be.active.li_hash(i) == u64(0x5eed_0212)
		}
	}
	mut held := []u8{}
	for i in 0 .. 6 {
		got := be.get_object(keys[i]) or { panic('object ${i} is not read back') }
		assert got == want[i], 'object ${i} reads another object of its hash'
		got2 := be.get_object_load(keys[i], mut held) or {
			panic('object ${i} (held) is not read back')
		}
		assert got2 == want[i], 'object ${i} (held) reads another object of its hash'
		assert be.active_has(keys[i])
	}
	assert !be.active_has(other), 'a key of the same hash that no record holds is answered held'
	if _ := be.get_object(other) {
		assert false, 'a key no record holds reads an object'
	}
	ak := be.active.li_keys(be.active_src()) or { panic(err) }
	assert ak == keys, 'the keys read from the log differ from the keys put'
	be.release()
	// a reopen replays the log into the same index
	mut be2 := lih_open(d)
	assert be2.active.len() == 6
	for i in 0 .. 6 {
		got := be2.get_object(keys[i]) or { panic('object ${i} is not read back after a reopen') }
		assert got == want[i], 'object ${i} reads another object after a reopen'
	}
	assert !be2.active_has(other)
	// the seal writes each under its own key
	be2.active_seal_now() or { panic(err) }
	assert be2.active.len() == 0
	for i in 0 .. 6 {
		got := be2.get_object(keys[i]) or { panic('object ${i} is not read back after the seal') }
		assert got == want[i], 'object ${i} reads another object after the seal'
	}
	be2.release()
}

fn test_a_reopened_log_builds_the_same_index_212() {
	d := lih_dir('reopen')
	defer {
		os.rmdir_all(d) or {}
	}
	mut be := lih_open(d)
	n := 3000
	for i in 0 .. n {
		be.put_object(lih_blob(i, 30 + i % 90)) or { panic(err) }
		if i % 500 == 499 {
			be.flush_with_refs('') or { panic(err) }
		}
	}
	be.flush_with_refs('') or { panic(err) }
	assert be.active.len() == n
	k1 := be.active.li_keys(be.active_src()) or { panic(err) }
	mut l1 := []ActiveLoc{}
	for i in 0 .. n {
		l1 << be.active.loc(i)
	}
	mode := be.active.mode
	slots := be.active.slots.clone()
	be.release()
	mut be2 := lih_open(d)
	assert be2.active.len() == n
	assert be2.active.mode == mode
	k2 := be2.active.li_keys(be2.active_src()) or { panic(err) }
	assert k2 == k1, 'the reopened index holds other keys'
	for i in 0 .. n {
		l := be2.active.loc(i)
		assert l.off == l1[i].off && l.len == l1[i].len, 'object ${i} is at another place after a reopen'
	}
	assert be2.active.slots == slots, 'the reopened index slots its objects otherwise'
	for i in 0 .. n {
		assert be2.active_has(k1[i])
	}
	be2.release()
}

@[noinline]
fn lih_live() i64 {
	gc_collect()
	gc_collect()
	return i64(gc_heap_usage().total_bytes)
}

@[noinline]
fn lih_fill(n int) &LogIndex {
	mut x := &LogIndex{}
	for i in 0 .. n {
		k := sha256.sum('object ${i}'.bytes())
		assert x.add_in(k, ActiveLoc{ off: i64(i) * 120 + 50, len: 70 }, LiSrc{})
	}
	return x
}

fn test_an_index_of_16384_objects_is_half_a_megabyte_212() {
	$if !vgc ? {
		return
	}
	n := 16_384
	b0 := lih_live()
	x := lih_fill(n)
	held := lih_live() - b0
	println('index 212 P2: ${n} objects hold ${held} B (${f64(held) / f64(n):.1f} B an object), ${x.slots.len * 4} of it the table; hash mode ${x.mode == li_mode_hash}')
	assert x.len() == n
	assert held <= 512 * 1024, 'a ${n}-object index holds ${held} B (bar 524,288)'
}

fn test_a_put_of_a_held_object_reads_one_key_212() {
	d := lih_dir('put')
	defer {
		os.rmdir_all(d) or {}
	}
	mut be := lih_open(d)
	mut keys := [][]u8{}
	for i in 0 .. 200 {
		keys << be.put_object(lih_blob(i, 64)) or { panic(err) }
	}
	be.flush_with_refs('') or { panic(err) }
	r0 := li_key_reads()
	for i in 200 .. 400 {
		be.put_object(lih_blob(i, 64)) or { panic(err) }
	}
	be.flush_with_refs('') or { panic(err) }
	r1 := li_key_reads()
	assert r1 - r0 == 0, 'puts of 200 new objects read ${r1 - r0} keys from the log'
	for i in 0 .. 50 {
		a := li_key_reads()
		k := be.put_object(lih_blob(i, 64)) or { panic(err) }
		assert k == keys[i]
		be.flush_with_refs('') or { panic(err) }
		got := li_key_reads() - a
		assert got <= 1, 'a put of object ${i}, held already, read ${got} keys from the log'
	}
	assert be.active.len() == 400
	be.release()
}

fn test_wide_places_and_long_keys_read_back_212() {
	if !li_hash_on() {
		return
	}
	mut x := LogIndex{}
	lens := [1, 32, 34, 254, 255, 256, 70_000]
	mut want := []ActiveLoc{}
	mut klens := []int{}
	for r in 0 .. 3000 {
		kl := lens[r % lens.len]
		mut k := []u8{len: kl, init: u8(index * 13 + r)}
		for j in 0 .. 4 {
			if j < kl {
				k[j] = u8(r >> (8 * j))
			}
		}
		if kl == 1 && r > 255 {
			continue
		}
		l := match r % 5 {
			0 {
				ActiveLoc{
					off: (i64(1) << 40) + r
					len: 7
				}
			}
			1 {
				ActiveLoc{
					off: i64(r) * 100
					len: 0xffffff
				}
			}
			2 {
				ActiveLoc{
					off: (i64(1) << 40) - 1
					len: 0xfffffe
				}
			}
			else {
				ActiveLoc{
					off: i64(r) * 100
					len: r
				}
			}
		}

		assert x.add_in(k, l, LiSrc{})
		want << l
		klens << kl
	}
	assert x.mode == li_mode_hash
	for i, l in want {
		got := x.loc(i)
		assert got.off == l.off && got.len == l.len, 'entry ${i}: ${got} for ${l}'
		assert x.li_klen(i) == klens[i], 'entry ${i}: key length ${x.li_klen(i)} for ${klens[i]}'
	}
}

// DESIGN-212 rule 1, held at the read of 25833747 (design-store216d, 07:15 ET 12-17): a
// candidate whose key cannot be read is not a different key — a held object is not answered
// absent, no second entry is made under it, and the whole-log key list answers an error.
fn test_an_unreadable_key_is_neither_absent_nor_doubled_212() {
	if !li_hash_on() {
		return
	}
	d := lih_dir('unread')
	defer {
		li_fail_reads_set(false)
		os.rmdir_all(d) or {}
	}
	mut be := lih_open(d)
	mut keys := [][]u8{}
	mut blobs := [][]u8{}
	for i in 0 .. 20 {
		b := lih_blob(i, 50 + i)
		keys << be.put_object(b) or { panic(err) }
		blobs << b
	}
	be.flush_with_refs('') or { panic(err) }
	assert be.active.len() == 20
	u0 := li_key_unread()
	li_fail_reads_set(true)
	for i in 0 .. 20 {
		assert be.active_has(keys[i]), 'object ${i} is answered absent when its key cannot be read'
		be.put_object(blobs[i]) or { panic(err) }
	}
	assert be.pending.len == 0, 'a held object whose key cannot be read was staged again (${be.pending.len})'
	be.flush_with_refs('') or { panic(err) }
	assert be.active.len() == 20, 'a second entry was made (${be.active.len()})'
	assert !be.active.add_in(keys[3], ActiveLoc{ off: 1, len: 1 }, be.active_src())
	assert be.active.len() == 20
	assert li_key_unread() > u0
	if _ := be.durable_keys() {
		assert false, "the key list answered with the log's keys unreadable"
	}
	assert be.object_count() == 20
	li_fail_reads_set(false)
	dk := be.durable_keys() or { panic(err) }
	assert dk.len == 20
	for i in 0 .. 20 {
		got := be.get_object(keys[i]) or { panic('object ${i} is not read back') }
		assert got == blobs[i]
	}
	be.active_seal_now() or { panic(err) }
	assert be.object_count() == 20, 'the seal wrote an object twice or lost one'
	be.release()
}
