@[has_globals]
module code

import cx
import os
import sync
import sync.stdatomic

// fused_stmt_tmp.v — cx-core-code#309 piece P19 (stmt-scratch-tmp; TPC-H q21 and q20, cx build
// --native): the arrays a statement's kernels make and drop inside it come from the statement's
// own arena, not the collected heap.
//
// q21's timed statement allocated 30.5 MB on the heap with the [?let]-bound maps' groups already
// in the statement scratch (fused_stmt_scratch.v), against ~43 MB of room; q20's 27.2 MB (cell
// pc309-p19c probe, box-2, SF1). What is left is (a) the tables of a map the rule admits that are
// not group arrays — $final's presence table and kept rows (a [?for-map]: 14.8 MB), $supps' and
// $lates' bit tables (fa_dir_bits_of: 2 x 1.1 MB) — and (b) kernel temporaries: fa_tk_range's
// groups and selections ($lates, 3.3 MB), fm_pres_of's keys, and q20's comparison operands of
// [> $x.ps_availqty [* 0.5e0 [$map:get $shipped ($x.ps_partkey, $x.ps_suppkey)]]] (the tuple
// lookup's floats and the product's lane, 12.8 MB a statement), each a chunk's array.
//
// The arena is fresh pages mapped in blocks, carved by a bump under a lock: every array it answers
// is zero-filled, holds no reference the collector must see (ints, floats, bytes, offsets), is
// never grown, and is unmapped when the top-level form ends (ss_stmt_end) — after every kernel of
// the statement has returned. Only a thread doing the statement's own work carves: the thread
// running the top-level forms (g_ss_tid) and the pool workers of a pass it started — g_st_mine,
// a thread's own flag, set by fw_run's workers from the pass's caller (fused_pool.v). Any other
// thread, a statement past st_cap_bytes, or no statement: the heap, as before.
//
//   (a) a table: only for the binding the rule admits (ss_on / ss_for_map_on) — the rule
//       proves no read of the map outlives the let (fused_stmt_scratch.v);
//   (b) a temporary: inside the kernel that makes it — st_tmp at the site.
//
// CX_STMT_SCRATCH_TMP=0 (st_env_off) and g_st_off (a test's): the heap, as before. With
// CX_STMT_SCRATCH=0 it is off too.

// g_st_arrays / g_st_bytes count the arrays the arena answered and their bytes; g_st_blocks the
// blocks mapped; g_st_live the bytes carved since the statement began (0 after its end).
__global g_st_arrays = u64(0)
__global g_st_bytes = u64(0)
__global g_st_blocks = u64(0)
__global g_st_live = u64(0)
__global g_st_off = false

// g_st_mine: this thread does the running statement's work (the forms' thread, or a pool worker
// running a part of a pass that thread started).

@[thread_local]
__global g_st_mine = false

// g_st_cmp: this thread is inside a comparison's operand (fl_cmp_operand) — its vectors are read
// by the comparison and dropped with the chunk.

@[thread_local]
__global g_st_cmp = 0

// the arena: its blocks, the block at hand's next free byte and its end, under g_st_lock
__global g_st_lock = u32(0)
__global g_st_maps = []FaMap{}
__global g_st_at = usize(0)
__global g_st_end = usize(0)

// slice B2 (design-core309k 15:16 ET 12-04, q20 3.6 % slower with the arena on): a fresh mapping
// faults its every page inside the statement, where the heap's run reuses pages the load left
// resident. g_st_used: the bytes carved of each block of g_st_maps (index for index); g_st_free:
// blocks of st_block bytes, resident and zeroed, kept from an earlier statement (or made resident
// ahead of the statement at a big load's return, st_reserve) — st_carve takes them before it maps
// any; g_st_kept counts the blocks a carve took from it. CX_STMT_SCRATCH_KEEP=0 (st_keep_off) /
// g_st_keep_off (a test's): every block is mapped fresh and unmapped at the statement's end, as
// before.
__global g_st_used = []usize{}
__global g_st_cur = -1
__global g_st_free = []FaMap{}
// g_st_free_used: the bytes of each kept block (g_st_free, index for index) its statement carved —
// resident and zeroed; the reserve's blocks count whole (st_reserve touched every page)
__global g_st_free_used = []usize{}
__global g_st_kept = u64(0)
__global g_st_keep_off = false

const st_keep_off = os.getenv('CX_STMT_SCRATCH_KEEP') == '0'

// st_keep_cap — the bytes of blocks kept for the next statement at most
const st_keep_cap = usize(32) << 20

// the reserve (design-core309l 15:31 ET 12-04): the return of a load that leaves a table of
// st_reserve_rows rows or more maps st_reserve_bytes of blocks and touches every page, ONCE a
// process (g_st_reserved), so the first statement after the load carves resident pages; a process
// that loads no such table maps nothing. g_st_reserve_blocks counts the blocks it mapped.
const st_reserve_rows = 1000000
const st_reserve_bytes = usize(24) << 20

__global g_st_reserved = false
__global g_st_reserve_blocks = u64(0)

const st_env_off = os.getenv('CX_STMT_SCRATCH_TMP') == '0'

// st_block — the bytes of one mapping (a bigger array takes a block of its own size)
const st_block = usize(8) << 20

// st_cap_bytes — a statement carving more takes the heap for the rest
const st_cap_bytes = u64(1) << 30

// st_on answers whether this thread may carve now.
@[inline]
fn st_on() bool {
	return g_st_mine && !st_env_off && !g_st_off && !ss_env_off && !g_ss_off && g_ss_tid != 0
		&& stdatomic.load_u64(&g_st_live) < st_cap_bytes
}

@[inline]
fn st_lock() {
	mut free := u32(0)
	for !C.atomic_compare_exchange_strong_u32(&g_st_lock, &free, 1) {
		free = 0
	}
}

@[inline]
fn st_unlock() {
	C.atomic_store_u32(&g_st_lock, 0)
}

// st_carve answers `bytes` zero bytes of the arena (8-byte aligned), or nil (not macOS, or no
// mapping to be had).
fn st_carve(bytes usize) voidptr {
	$if macos {
		if bytes == 0 {
			return unsafe { nil }
		}
		need := (bytes + 63) & ~usize(63)
		st_lock()
		if g_st_at + need > g_st_end {
			if need <= st_block && g_st_free.len > 0 && !st_keep_off && !g_st_keep_off {
				// a kept block: resident and zeroed
				st_leave_block()
				m := g_st_free.pop()
				// the slot it left (https://github.com/cx-home/cx-core-code/issues/441)
				unsafe { C.memset(&u8(g_st_free.data) + usize(g_st_free.len) * sizeof(FaMap), 0, sizeof(FaMap)) }
				if g_st_free_used.len > 0 {
					g_st_free_used.delete_last()
				}
				g_st_cur = g_st_maps.len
				g_st_maps = fa_maps_add(g_st_maps, m)
				g_st_used << usize(0)
				g_st_kept++
				g_st_at = usize(m.base)
				g_st_end = usize(m.base) + m.bytes
			} else {
				page := usize(16384)
				size := if need > st_block { (need + page - 1) & ~(page - 1) } else { st_block }
				base := unsafe {
					C.mmap(nil, size, C.PROT_READ | C.PROT_WRITE, C.MAP_PRIVATE | C.MAP_ANON, -1, 0)
				}
				if isize(base) == -1 {
					st_unlock()
					return unsafe { nil }
				}
				g_st_blocks++
				if need > st_block {
					// a block of its own: the block at hand keeps its room
					g_st_maps = fa_maps_add(g_st_maps, FaMap{base, size})
					g_st_used << size
					st_unlock()
					stdatomic.add_u64(&g_st_live, int(need))
					stdatomic.add_u64(&g_st_bytes, int(need))
					stdatomic.add_u64(&g_st_arrays, 1)
					return base
				}
				st_leave_block()
				g_st_cur = g_st_maps.len
				g_st_maps = fa_maps_add(g_st_maps, FaMap{base, size})
				g_st_used << usize(0)
				g_st_at = usize(base)
				g_st_end = usize(base) + size
			}
		}
		p := voidptr(g_st_at)
		g_st_at += need
		st_unlock()
		stdatomic.add_u64(&g_st_live, int(need))
		stdatomic.add_u64(&g_st_bytes, int(need))
		stdatomic.add_u64(&g_st_arrays, 1)
		return p
	} $else {
		return unsafe { nil }
	}
}

// st_leave_block records the bytes carved of the block at hand (under g_st_lock).
@[inline]
fn st_leave_block() {
	if g_st_cur >= 0 {
		g_st_used[g_st_cur] = g_st_at - usize(g_st_maps[g_st_cur].base)
	}
}

// st_view answers n slots of T at p.
@[inline]
fn st_view[T](p voidptr, n int) []T {
	mut a := []T{}
	unsafe {
		a.data = p
		a.len = n
		a.cap = n
	}
	return a
}

// st_tmp answers n zeroed slots of T: the arena's when this thread may carve (st_on), else a heap
// array. The caller never grows it, and nothing reads it after the statement ends.
fn st_tmp[T](n int) []T {
	if n > 0 && st_on() {
		p := st_carve(usize(n) * usize(sizeof(T)))
		if !isnil(p) {
			return st_view[T](p, n)
		}
	}
	return []T{len: n}
}

// st_tmp_un is st_tmp for an array whose every slot the caller writes before reading it: the
// heap's is fa_unfilled's.
fn st_tmp_un[T](n int) []T {
	if n > 0 && st_on() {
		p := st_carve(usize(n) * usize(sizeof(T)))
		if !isnil(p) {
			return st_view[T](p, n)
		}
	}
	return fa_unfilled[T](n)
}

// st_scratch is fa_scratch for a pass's temporary: an array under fa_scratch's least (which takes
// the heap there) comes from the arena when this thread may carve; a bigger one is fa_scratch's.
fn st_scratch[T](mut sc FaScratch, n int) []T {
	least := if g_fa_scratch_min > 0 { g_fa_scratch_min } else { fa_scratch_min }
	if n > 0 && usize(n) * usize(sizeof(T)) < usize(least) && st_on() {
		p := st_carve(usize(n) * usize(sizeof(T)))
		if !isnil(p) {
			return st_view[T](p, n)
		}
	}
	return fa_scratch[T](mut sc, n)
}

// st_cmp_f64 answers a comparison operand's lane of n zeroed floats: the arena's inside
// fl_cmp_operand (g_st_cmp) when this thread may carve, else nil-length (the caller's own array).
@[inline]
fn st_cmp_on() bool {
	return g_st_cmp > 0 && st_on()
}

// st_release ends the statement's arena: the top-level form ended (ss_stmt_end), so every kernel
// that carved has returned. A block of st_block bytes is zeroed where it was carved and kept for
// the next statement (g_st_free, up to st_keep_cap) unless CX_STMT_SCRATCH_KEEP=0; any other is
// unmapped.
fn st_release() {
	st_lock()
	st_leave_block()
	maps := g_st_maps
	used := g_st_used
	g_st_maps = []FaMap{}
	g_st_used = []usize{}
	g_st_cur = -1
	g_st_at = 0
	g_st_end = 0
	st_unlock()
	$if macos {
		keep := !st_keep_off && !g_st_keep_off
		for i, m in maps {
			if keep && m.bytes == st_block && usize(g_st_free.len + 1) * st_block <= st_keep_cap {
				if used[i] > 0 {
					unsafe { C.memset(m.base, 0, used[i]) }
				}
				g_st_free = fa_maps_add(g_st_free, m)
				g_st_free_used << used[i]
				continue
			}
			unsafe { C.munmap(m.base, m.bytes) }
		}
	}
	// unmapped, or g_st_free's now: no pair stays in the statement's table
	// (https://github.com/cx-home/cx-core-code/issues/441)
	fa_maps_wipe(maps)
	stdatomic.store_u64(&g_st_live, 0)
}

// st_drop_kept unmaps the kept blocks (a test's).
fn st_drop_kept() {
	$if macos {
		for m in g_st_free {
			unsafe { C.munmap(m.base, m.bytes) }
		}
	}
	fa_maps_wipe(g_st_free)
	g_st_free = []FaMap{}
	g_st_free_used = []usize{}
}

// st_keep_on answers whether B2 runs: the arena on and CX_STMT_SCRATCH_KEEP not 0.
@[inline]
fn st_keep_on() bool {
	return !st_env_off && !g_st_off && !ss_env_off && !g_ss_off && !st_keep_off && !g_st_keep_off
}

// st_load_rows: a load answered a table of `rows` rows (columnar_for.v, fused or walked). The
// first one of st_reserve_rows or more in the process makes the reserve resident.
fn st_load_rows(rows int) {
	if rows < st_reserve_rows || g_st_reserved || !st_keep_on() {
		return
	}
	g_st_reserved = true
	st_reserve(st_reserve_bytes)
}

// st_reserve maps blocks of st_block bytes into g_st_free until it holds `bytes`, writing one
// byte of every page so each is resident (and zero) before a statement carves it.
fn st_reserve(bytes usize) {
	$if macos {
		page := usize(16384)
		st_lock()
		for usize(g_st_free.len) * st_block < bytes {
			base := unsafe {
				C.mmap(nil, st_block, C.PROT_READ | C.PROT_WRITE, C.MAP_PRIVATE | C.MAP_ANON, -1, 0)
			}
			if isize(base) == -1 {
				break
			}
			mut o := usize(0)
			for o < st_block {
				unsafe { C.memset(voidptr(usize(base) + o), 0, 1) }
				o += page
			}
			g_st_free = fa_maps_add(g_st_free, FaMap{base, st_block})
			g_st_free_used << st_block
			g_st_reserve_blocks++
		}
		st_unlock()
	}
}

// g_st_fm: the [?for-map] pass running on this thread is the admitted binding's (fused_map.v);
// g_st_rows_tab: its kept rows are being joined (fs_kept_rows_cmp, the caller's thread)

@[thread_local]
__global g_st_fm = false

@[thread_local]
__global g_st_rows_tab = false

// st_for_map_on answers whether `f` is the comprehension of the binding the rule admitted, on the
// thread running the top-level forms.
fn st_for_map_on(f cx.ProgramForComp) bool {
	return !isnil(g_ss_comp) && voidptr(f.clauses.data) == g_ss_comp && !st_env_off && !g_st_off
		&& g_ss_tid != 0 && sync.thread_id() == g_ss_tid
}

// st_tab answers n zeroed slots of T for a table of the admitted binding's map: the arena's when
// this thread may carve, else a heap array.
fn st_tab[T](n int) []T {
	return st_tmp[T](n)
}

// st_tab_un is st_tab for an array whose every slot the caller writes first.
fn st_tab_un[T](n int) []T {
	return st_tmp_un[T](n)
}

// cx-core-code#309 piece P23 (q03-scratch, slice G; TPC-H q03 and q15, cx build --native): two
// statements still allocated about 15 and 19 MB on the heap with slice B on (q03's $ans pass,
// q15's $rev binding; SF1, box-2 probe of pc309-p23a), so the pacer started a collection inside
// them in 13 and 15 of 15 runs. Their big arrays are
//   - the lazy key slots of a record map the rule admits (FmRec.st: q03's $open, placed by the
//     first [$map:get $open $key] after the grouping — 6.9 MB): a table of the admitted
//     binding's map, the arena's under (a);
//   - a grouping pass's per-chunk and per-row scratch (fa_scan's key codes, rows' groups and
//     cells; fa_wave_groups' ring and each worker's codes / slots / lanes: q15 6.7 MB): (b), dead
//     when the pass returns.
// CX_STMT_SCRATCH_PASS=0 (sg_env_off) and g_sg_off (a test's): those arrays are the heap's, as
// before; with CX_STMT_SCRATCH_TMP=0 or CX_STMT_SCRATCH=0 too.
__global g_sg_arrays = u64(0)
__global g_sg_off = false

const sg_env_off = os.getenv('CX_STMT_SCRATCH_PASS') == '0'

// sg_on answers whether this thread may carve a slice G array now.
@[inline]
fn sg_on() bool {
	return !sg_env_off && !g_sg_off && st_on()
}

// sg_un_ask is fa_unfilled_ask for a slice G array (every slot written before it is read): the
// arena's when sg_on (no residency ask: fresh pages), else fa_unfilled_ask's.
fn sg_un_ask[T](n int) ([]T, bool) {
	if n > 0 && sg_on() {
		p := st_carve(usize(n) * usize(sizeof(T)))
		if !isnil(p) {
			stdatomic.add_u64(&g_sg_arrays, 1)
			return st_view[T](p, n), false
		}
	}
	return fa_unfilled_ask[T](n)
}

// sg_tmp is sg_un for an array the caller reads before it writes every slot: zero slots (the
// arena's pages are fresh), else a heap array.
fn sg_tmp[T](n int) []T {
	if n > 0 && sg_on() {
		p := st_carve(usize(n) * usize(sizeof(T)))
		if !isnil(p) {
			stdatomic.add_u64(&g_sg_arrays, 1)
			return st_view[T](p, n)
		}
	}
	return []T{len: n}
}

// g_sg_calc: this thread reads a computed binding's vectors over a gathered list
// (fl_calc_range) — each lane is copied into the binding's column (cx.column_of_floats), so it
// dies with the chunk.

@[thread_local]
__global g_sg_calc = 0

// sg_calc_on answers whether a lane made now is a computed binding's (g_sg_calc) and this thread
// may carve.
@[inline]
fn sg_calc_on() bool {
	return g_sg_calc > 0 && sg_on()
}

// sg_un is sg_un_ask's array.
fn sg_un[T](n int) []T {
	a, _ := sg_un_ask[T](n)
	return a
}
