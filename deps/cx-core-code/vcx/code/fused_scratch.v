@[has_globals]
module code

import cx
import os
import sync.stdatomic

// fused_scratch.v — cx-core-code#309: a grouped pass's worker (fl_scan) owns the vectors of a
// chunk's keys and comparison operands and hands the same ones to its next chunk. They are read
// inside the chunk's loop — the keys into the groups' images, the operands by the comparisons —
// and nothing keeps them after it (a summed or kept column's vector is not one of them: a float
// lane stays with the range for its fold, fl_lane_fold). Each was a fresh array a chunk and a
// vector, 512 KB of i64 at 65,536 rows, from the heap's large spans: taken under one lock by every
// worker, zero-filled, its pages touched for the first time (TPC-H at SF1 on box-p: 102 of q21's
// scan workers' 120 ms, 84 of q07's 118).

// g_fl_scr_reuses counts the vectors a worker handed to a later chunk (fused_scratch_test.v).
// fl_scr_env_off (CX_FUSED_SCRATCH=0) and g_fl_scr_off (a test's): a fresh array a chunk and a
// vector, as before (a measurement reads both).
__global g_fl_scr_reuses = u64(0)
__global g_fl_scr_off = false

const fl_scr_env_off = os.getenv('CX_FUSED_SCRATCH') == '0'

// FlScratch is one worker's vectors: the arrays it made for a chunk, by kind, and how many of each
// the chunk at hand has taken. reset() at a chunk's start hands every one out again.
@[heap]
struct FlScratch {
mut:
	i64s  [][]i64
	ints  [][]int
	bools [][]bool
	ni    int
	nn    int
	nb    int
	// cx-core-code#309: the dictionaries whose entry nodes this worker made, each its nodes —
	// kept across chunks (no reset: a chunk of the same dictionary reads the same nodes)
	dptrs  []voidptr
	dlens  []int
	dnodes [][]cx.Node
	// cx-core-code#309 piece 140 (scr_arena): the mapping the vectors are carved from (nil: none
	// yet, or none to be had — ar_bytes then says it was asked), its bytes and those handed out
	ar       voidptr
	ar_bytes usize
	ar_used  usize
}

// g_fl_scr_arenas counts the mappings scan workers made for their vectors, g_fl_scr_arena_live
// those not yet released — 0 after every pass (fused_scr_arena_test.v). fl_scr_arena_env_off
// (CX_FUSED_SCR_ARENA=0) and g_fl_scr_arena_off (a test's): the vectors are the heap's arrays, as
// before (a measurement reads both).
__global g_fl_scr_arenas = u64(0)
__global g_fl_scr_arena_live = u64(0)
__global g_fl_scr_arena_off = false

const fl_scr_arena_env_off = os.getenv('CX_FUSED_SCR_ARENA') == '0'

// fl_scr_arena_bytes — the address space of one worker's mapping: only the pages its vectors
// write are ever resident (a chunk's seven vectors of 65,536 rows are 3.5 MB)
const fl_scr_arena_bytes = usize(32) << 20

// carve answers `bytes` zero bytes of the worker's own mapping (cx-core-code#309 piece 140), or
// nil — the switch is off, no mapping is to be had, it is used up, or the system is not macOS —
// and the caller takes a heap array. A worker's vectors were heap arrays made at its first chunk:
// 512 KB each, large spans taken under the heap's lock by every worker of the pass at once (q21's
// $ans, 30 sampled cold runs, cell box-p-cea55: 286 of the scan workers' 955 samples waiting on
// that lock, ~260 more in the allocator). The mapping is the worker's alone — its pages are
// faulted beside no other thread's — and fl_scr_release unmaps it when the range is done.
fn (mut s FlScratch) carve(bytes usize) voidptr {
	$if macos {
		if fl_scr_arena_env_off || g_fl_scr_arena_off || bytes == 0 {
			return unsafe { nil }
		}
		if isnil(s.ar) {
			if s.ar_bytes != 0 {
				return unsafe { nil }
			}
			s.ar_bytes = fl_scr_arena_bytes
			base := unsafe { C.mmap(nil, fl_scr_arena_bytes, C.PROT_READ | C.PROT_WRITE, C.MAP_PRIVATE | C.MAP_ANON, -1, 0) }
			if isize(base) == -1 {
				return unsafe { nil }
			}
			s.ar = base
			s.ar_used = 0
			stdatomic.add_u64(&g_fl_scr_arenas, 1)
			stdatomic.add_u64(&g_fl_scr_arena_live, 1)
		}
		page := usize(16384)
		need := (bytes + page - 1) & ~(page - 1)
		if s.ar_used + need > s.ar_bytes {
			return unsafe { nil }
		}
		p := unsafe { voidptr(usize(s.ar) + s.ar_used) }
		s.ar_used += need
		return p
	} $else {
		return unsafe { nil }
	}
}

// fl_scr_release ends scratch `scr` (nil: nothing): its mapping is unmapped and its vectors are
// dropped — the range's last chunk has read them. The scratch may be used again (a new mapping).
fn fl_scr_release(scr voidptr) {
	if isnil(scr) {
		return
	}
	mut s := unsafe { &FlScratch(scr) }
	if isnil(s.ar) {
		return
	}
	s.i64s = [][]i64{}
	s.ints = [][]int{}
	s.bools = [][]bool{}
	s.reset()
	$if macos {
		unsafe { C.munmap(s.ar, s.ar_bytes) }
		stdatomic.sub_u64(&g_fl_scr_arena_live, 1)
	}
	s.ar = unsafe { nil }
	s.ar_bytes = 0
	s.ar_used = 0
}

@[inline]
fn (mut s FlScratch) reset() {
	s.ni = 0
	s.nn = 0
	s.nb = 0
}

// fl_scr_of answers a new scratch for a worker, or nil with the switch off.
fn fl_scr_of() voidptr {
	if fl_scr_env_off || g_fl_scr_off {
		return unsafe { nil }
	}
	return voidptr(&FlScratch{})
}

// fl_scr_reset starts a chunk on scratch `scr` (nil: nothing).
@[inline]
fn fl_scr_reset(scr voidptr) {
	if !isnil(scr) {
		mut s := unsafe { &FlScratch(scr) }
		s.reset()
	}
}

// fl_scr_i64 answers `rows` zeroed i64 cells: the scratch's next array of them when it holds one
// that long (zeroed again here — the fresh array's cells, so a cell no kept row writes reads as it
// did), a fresh array the scratch keeps otherwise; a fresh array for no scratch (nil). The answer
// is a view no reader grows; it lives until the scratch's next reset.
fn fl_scr_i64(scr voidptr, rows int) []i64 {
	if isnil(scr) {
		return []i64{len: rows}
	}
	mut s := unsafe { &FlScratch(scr) }
	k := s.ni
	s.ni++
	if k < s.i64s.len && s.i64s[k].len >= rows {
		mut v := []i64{}
		unsafe {
			v.data = s.i64s[k].data
			v.len = rows
			v.cap = rows
			vmemset(v.data, 0, rows * int(sizeof(i64)))
		}
		g_fl_scr_reuses++
		return v
	}
	mut a := []i64{}
	cp := s.carve(usize(rows) * usize(int(sizeof(i64))))
	if isnil(cp) {
		a = []i64{len: rows}
	} else {
		unsafe {
			a.data = cp
			a.len = rows
			a.cap = rows
		}
	}
	if k < s.i64s.len {
		s.i64s[k] = a
	} else {
		s.i64s << a
	}
	return a
}

// fl_scr_int is fl_scr_i64 for int cells (a text lookup's or a slice's value indexes).
fn fl_scr_int(scr voidptr, rows int) []int {
	if isnil(scr) {
		return []int{len: rows}
	}
	mut s := unsafe { &FlScratch(scr) }
	k := s.nn
	s.nn++
	if k < s.ints.len && s.ints[k].len >= rows {
		mut v := []int{}
		unsafe {
			v.data = s.ints[k].data
			v.len = rows
			v.cap = rows
			vmemset(v.data, 0, rows * int(sizeof(int)))
		}
		g_fl_scr_reuses++
		return v
	}
	mut a := []int{}
	cp := s.carve(usize(rows) * usize(int(sizeof(int))))
	if isnil(cp) {
		a = []int{len: rows}
	} else {
		unsafe {
			a.data = cp
			a.len = rows
			a.cap = rows
		}
	}
	if k < s.ints.len {
		s.ints[k] = a
	} else {
		s.ints << a
	}
	return a
}

// fl_scr_bool is fl_scr_i64 for bool cells (a lookup's missing marks).
fn fl_scr_bool(scr voidptr, rows int) []bool {
	if isnil(scr) {
		return []bool{len: rows}
	}
	mut s := unsafe { &FlScratch(scr) }
	k := s.nb
	s.nb++
	if k < s.bools.len && s.bools[k].len >= rows {
		mut v := []bool{}
		unsafe {
			v.data = s.bools[k].data
			v.len = rows
			v.cap = rows
			vmemset(v.data, 0, rows)
		}
		g_fl_scr_reuses++
		return v
	}
	mut a := []bool{}
	cp := s.carve(usize(rows) * usize(1))
	if isnil(cp) {
		a = []bool{len: rows}
	} else {
		unsafe {
			a.data = cp
			a.len = rows
			a.cap = rows
		}
	}
	if k < s.bools.len {
		s.bools[k] = a
	} else {
		s.bools << a
	}
	return a
}

// fl_scr_int_field answers a plain int field's column widened into the scratch's cells — fl_vec's
// vector for it, cell for cell — or none for any other expression or column (fl_vec answers it).
@[direct_array_access]
fn fl_scr_int_field(ch &cx.Chunk, e FlExpr, scr voidptr) ?FlVec {
	if isnil(scr) || !e.is_field() || ch.rows == 0 {
		return none
	}
	c := ch.col(e.field)
	w := c.width()
	p := c.values_ptr()
	if !c.all_valid() || c.kind() != .integer || c.scalar_type() != .int_type
		|| w !in [1, 2, 4, 8] || isnil(p) {
		return none
	}
	rows := ch.rows
	v := fl_scr_i64(scr, rows)
	pv := unsafe { &i64(v.data) }
	unsafe {
		if w == 8 {
			vmemcpy(pv, p, rows * int(sizeof(i64)))
		} else if w == 1 {
			for i in 0 .. rows {
				pv[i] = i64((&i8(p))[i])
			}
		} else if w == 2 {
			for i in 0 .. rows {
				pv[i] = i64((&i16(p))[i])
			}
		} else {
			for i in 0 .. rows {
				pv[i] = i64((&i32(p))[i])
			}
		}
	}
	return FlVec{
		vk:   .int_
		ints: v
	}
}

// g_fl_dict_nodes_reused counts the chunks whose dictionary entry nodes a worker had made for an
// earlier chunk of the same dictionary (fused_dict_nodes_test.v). fl_dict_nodes_off
// (CX_FUSED_DICT_NODES=0) and g_fl_dict_nodes_off (a test's): fl_vec's array of every entry's
// node a chunk, as before (cx-core-code#309; a measurement reads both).
__global g_fl_dict_nodes_reused = u64(0)
__global g_fl_dict_nodes_off = false

const fl_dict_nodes_off = os.getenv('CX_FUSED_DICT_NODES') == '0'

// fl_scr_dict_max — the dictionaries a worker keeps the nodes of (a pass reads a few text columns)
const fl_scr_dict_max = 8

// fl_scr_text_field answers a plain text field's dictionary column as fl_vec's text vector — the
// column and every dictionary entry's node — with the nodes the worker's own (`scr`): made for the
// first chunk of a dictionary and read again by every later chunk of it (a loaded list's chunks
// share their dictionaries), not an array of them a chunk from the heap under its one lock
// (cx-core-code#309: q07's and q21's fl_scan workers, W/sym29). none for no scratch, the switch
// off, another expression or column (fl_vec answers it).
fn fl_scr_text_field(ch &cx.Chunk, e FlExpr, scr voidptr) ?FlVec {
	if isnil(scr) || fl_dict_nodes_off || g_fl_dict_nodes_off || !e.is_field() || e.lit_flt {
		return none
	}
	c := ch.col(e.field)
	if !c.all_valid() || c.kind() != .dict || c.scalar_type() != .string_type {
		return none
	}
	d := c.dictionary() or { return none }
	n := d.len()
	key := voidptr(d)
	mut s := unsafe { &FlScratch(scr) }
	for k in 0 .. s.dptrs.len {
		if s.dptrs[k] == key && s.dlens[k] == n {
			stdatomic.add_u64(&g_fl_dict_nodes_reused, 1)
			return FlVec{
				vk:    .text
				col:   c
				dnode: s.dnodes[k]
			}
		}
	}
	mut dn := []cx.Node{cap: n}
	for x in 0 .. n {
		dn << d.cell(x)
	}
	if s.dptrs.len < fl_scr_dict_max {
		s.dptrs << key
		s.dlens << n
		s.dnodes << dn
	}
	return FlVec{
		vk:    .text
		col:   c
		dnode: dn
	}
}
