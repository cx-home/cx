module cxstore

import os

// cx-private#2037 P22X W1 (design-private2037v 04:24: CX_2037_LEANAPP costs the W1 row
// ~4 MB of max RSS, held outside the collector). The active log's record arena was freed
// only when the log let ALL its records go (a seal, a reset, the release); a checkpoint's
// adoption drops the records the manifest now holds (refs_persisted_upto,
// lin_persisted_upto) and the arena kept their bytes. W1's log (1 writer, 1 KB values)
// never seals in 3,200 appends, so the arena held every record of the run — where the
// collector, without the switch, frees each record a checkpoint drops. With the switch on
// the arena holds at most twice the records the log still keeps, plus one chunk.

fn prd_obj(i int) []u8 {
	return '[o put=${i} v="${'x'.repeat(200)}"]'.bytes()
}

fn prd_hex(i int) string {
	return '0'.repeat(58) + '${100000 + i}'
}

fn test_a_checkpoint_s_drop_frees_the_record_arena_2037() {
	rec_arena_set(1)
	defer {
		rec_arena_set(0)
	}
	dir := os.join_path(os.vtmp_dir(), 'cx_prd2037_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := open_pack_object_backend(dir)
	b.set_active_seal(1 << 20)
	b.active_text_refs = false
	b.defer_sync = true
	b0 := rec_arena_bytes()
	k := 4000
	mut worst := u64(0)
	mut worst_live := u64(0)
	for i in 0 .. k {
		b.put_object(prd_obj(i)) or { panic(err) }
		h := prd_hex(i)
		b.flush_with_refs_lin('D\t${h}\t${h}\nN\t${h}\t${h}\n', 'P\t${i}\tw1\t${h}\t${h}\n') or {
			panic(err)
		}
		if i % 100 == 99 {
			// a checkpoint adopts: the manifest holds every record but the last ten
			total := b.active_refs_base + b.active_refs.len
			b.refs_persisted_upto(total - 10)
			b.lin_persisted_upto(b.active_lin_base + b.active_lin.len - 10)
			mut live := u64(0)
			for r in b.active_refs {
				live += u64(r.len + 1)
			}
			for r in b.active_lin {
				live += u64(r.len + 1)
			}
			held := rec_arena_bytes() - b0
			if held > worst {
				worst = held
				worst_live = live
			}
		}
	}
	assert b.active_refs.len == 10 && b.active_lin.len == 10
	// the kept records read back as written
	assert b.active_refs.last() == 'D\t${prd_hex(k - 1)}\t${prd_hex(k - 1)}\nN\t${prd_hex(k - 1)}\t${prd_hex(k - 1)}\n'
	assert b.active_lin.last() == 'P\t${k - 1}\tw1\t${prd_hex(k - 1)}\t${prd_hex(k - 1)}\n'
	println('pack_recarena_drop_2037 leanapp=${rec_arena_on()} arena held max ${worst} B with ${worst_live} B of records kept (${k} flushes, a checkpoint every 100)')
	b.release()
	assert rec_arena_bytes() == b0
	assert worst <= 2 * worst_live + u64(rec_arena_chunk), 'the record arena held ${worst} B for ${worst_live} B of kept records (bar: twice them + one ${rec_arena_chunk} B chunk)'
}
