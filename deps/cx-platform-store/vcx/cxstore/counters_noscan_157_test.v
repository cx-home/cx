module cxstore

// cx-platform-store#157: a counter is an integer, never a reference, but a counter struct
// allocated as an ordinary (scanned) heap object is read word by word as pointers. A byte
// counter that grows into the collector's heap range (box-p: the heap at ~0x10c000000 =
// 4.5 GB; pack_warm.pread_bytes passes it) then keeps whatever object its value lands in,
// and everything that object reaches, alive: store_journal_live_flat_2037_test read
// +38,772,984 B in 581,674 objects marked from _const_cxstore__pack_warm at one reading
// (-d vgc_rootdiag, box-p 12-08), its +20-24 MB reds. Each counter struct here holds integers
// only; with a value planted inside a dropped 1 MiB block, two full collections must reclaim
// the block. The control plants the same value in a no-scan buffer.

const cn_mask = u64(0x5a5a000000000000)
const cn_block = 1 << 20

// cn_drop allocates the block and answers its address masked, so no frame keeps it
@[noinline]
fn cn_drop() u64 {
	b := []u8{len: cn_block}
	return u64(usize(b.data)) ^ cn_mask
}

// cn_plant writes a count whose value lies 64 bytes inside the masked block into *field
@[noinline]
fn cn_plant(field &u64, m u64) {
	unsafe {
		*field = (m ^ cn_mask) + 64
	}
}

// cn_held: true when the block a planted count names survives two full collections
fn cn_held(field &u64) bool {
	$if vgc ? {
		old := unsafe { *field }
		m := cn_drop()
		cn_plant(field, m)
		gc_collect()
		gc_collect()
		held := vgc_addr_status(voidptr(usize(m ^ cn_mask))) & 1 == 1
		unsafe {
			*field = old
		}
		return held
	}
	return false
}

fn test_counter_structs_are_not_read_as_pointers_157() {
	$if vgc ? {
		// the control: a count in a buffer the collector does not scan
		ctl := unsafe { &u64(vcalloc_noscan(8)) }
		assert !cn_held(ctl), 'control: a dropped block named only by a count in a no-scan buffer was still allocated — this test cannot read a counter'
		mut held := []string{}
		cases := {
			'pack_warm.pread_bytes':      unsafe { &u64(&pack_warm.pread_bytes) }
			'rec_arena_g.bytes':          unsafe { &u64(&rec_arena_g.bytes) }
			'pack_fd_counts_.mapped':     unsafe { &u64(voidptr(&pack_fd_counts_.mapped)) }
			'pack_reads_count.n':         unsafe { &u64(&pack_reads_count.n) }
			'resoff_g.fail':              unsafe { &u64(&resoff_g.fail) }
		}
		for name, f in cases {
			if cn_held(f) {
				held << name
			}
		}
		assert held.len == 0, '${held.len} of ${cases.len} counter structs keep a dropped 1 MiB block alive through a count whose value lies in it (scanned as a pointer): ${held}'
	}
}
