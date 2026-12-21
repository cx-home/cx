module store

// cx-private#2037 P7X-FIX: P7X (CX_2037_ONETAKE / CX_2037_ULMEMO) registers
// some readers of the store's cold stack WITHOUT the op-lock — the first
// touch's peek, the speculation's refs reads (cold_pre_refs) and its lineage
// reads (jrn_spec_head_free) — where cold_free_read_enter was written for a
// reader that registers under the lock. A stack's adopt closes the levels the
// new stack drops and only then puts the new stack in the store's field: a
// reader that came in after a level's close had finished (no reader to wait
// for then) and before the swap took the old stack from the field and read
// the closed level. W2, 64 writers on the 10 M base, CX_2037_C1=0: SIGSEGV at
// ~15 s, 3 of 3 (pp2037-p1xb's bisect, box-2 STREAMS/state/measure/p1xb-d2/
// bis.out); clean with both switches off. Here readers come in as P7X's do
// (cold_pre_refs, no lock) while stacks are adopted one after another; a
// reader that finds a closed level in the stack it registered for is counted
// (and reads nothing — the read would be the crash).
import os
import sync.stdatomic
import time

const crt_levels = 4
const crt_rounds_max = 4000
const crt_readers = 6

fn crt_level_file(dir string, name string, n int) (string, string) {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	for i in 0 .. n {
		docs << ColdDoc{
			key:  'ref/${i:08}'
			root: []u8{len: 32, init: u8(i)}
		}
		als << ColdAlias{
			name:  'a/${i:08}'
			value: 'ref/${i:08}'
		}
	}
	mut img := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{},
		docs.len, als.len)
	path := os.join_path(dir, name)
	os.write_file_array(path, img) or { panic(err) }
	sum := '${u32(cold_u32(img, img.len - 4)):08x}'
	unsafe { img.free() }
	return path, sum
}

struct CrtShared {
mut:
	stop  u64
	reads u64
	torn  u64
}

// crt_reader — P7X's off-lock reader: cold_pre_refs registers and takes the
// store's stack with no lock held; every level of that stack must stay open
// until the reader leaves.
fn crt_reader(ms &MemStore, mut sh CrtShared) {
	mut i := 0
	for stdatomic.load_u64(&sh.stop) == 0 {
		mut p := ColdPre{}
		if cold_pre_refs(ms, mut p) {
			mut closed := false
			for l in p.st.levels {
				if l.im == unsafe { nil } || l.im.okp == unsafe { nil } {
					closed = true
					break
				}
			}
			if closed {
				stdatomic.add_u64(&sh.torn, 1)
			} else {
				p.alias('a/${(i % 500):08}')
				stdatomic.add_u64(&sh.reads, 1)
			}
			cold_free_read_exit()
		}
		i++
		if i % 8 == 0 {
			time.sleep(1 * time.microsecond)
		}
	}
}

fn test_a_reader_off_the_lock_never_finds_a_closed_level_in_the_stack_it_took_2037() {
	dir := os.join_path(os.temp_dir(), 'cx_cold_retire_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut paths := []string{}
	mut sums := []string{}
	for k in 0 .. crt_levels {
		p, s := crt_level_file(dir, 'crt-${k}', 500)
		paths << p
		sums << s
	}
	mut ms := &MemStore{}
	mut names := []string{}
	for k in 0 .. crt_levels {
		names << 'crt-${k}'
	}
	mut sh := &CrtShared{}
	mut lv := []&ColdRefs{}
	for k in 0 .. crt_levels {
		lv << cold_refs_open(paths[k], sums[k]) or { panic(err) }
	}
	store_refs_adopt_cold(mut ms, cold_stack_of(lv, names, sums))
	mut ths := []thread{}
	for _ in 0 .. crt_readers {
		ths << spawn crt_reader(ms, mut sh)
	}
	// stacks adopted one after another, each dropping every level of the one
	// before (as a merge drops its inputs): the adopt runs under the op-lock,
	// which these readers do not take
	t0 := time.now()
	mut rounds := 0
	for rounds < crt_rounds_max && time.since(t0) < 4 * time.second {
		mut nl := []&ColdRefs{}
		for k in 0 .. crt_levels {
			nl << cold_refs_open(paths[k], sums[k]) or { panic(err) }
		}
		store_refs_adopt_cold(mut ms, cold_stack_of(nl, names, sums))
		rounds++
	}
	stdatomic.store_u64(&sh.stop, 1)
	for t in ths {
		t.wait()
	}
	reads := stdatomic.load_u64(&sh.reads)
	torn := stdatomic.load_u64(&sh.torn)
	println('P7X-FIX retire: ${rounds} adopts, ${reads} off-lock reads, ${torn} found a closed level')
	assert reads > 0, 'no reader read off the lock'
	assert torn == 0, '${torn} readers registered off the lock found a closed level in the stack they took (${rounds} adopts)'
	assert stdatomic.load_u64(&g_cold_free_readers) == 0 && stdatomic.load_u64(&g_cold_closing) == 0
}
