@[has_globals]
module code

import os

// sum_blocks.v — RULING (OPERATOR) SUM-270 = (a), https://github.com/cx-home/cx-core-code/issues/270:
// a float [$sum] adds FIXED ROW BLOCKS COMBINED IN ORDER, in every tier. The summed items in their
// order are cut into blocks of sum_block_rows (65,536 = cx.chunk_rows_max, a gathered chunk); each
// block adds its items left to right from 0.0, and the block sums add left to right from 0.0. A sum
// of at most 65,536 items is the one left fold it always was; a longer one differs from that chain
// only in the last bits, and is the same answer however many workers made its blocks (each block
// can be added where it was gathered, the blocks' sums joined in order on one thread).
pub const sum_block_rows = 65536

// sum_blocks_par_off (CX_SUM_BLOCKS_PAR=0): a float column's blocks are summed on one thread.
const sum_blocks_par_off = os.getenv('CX_SUM_BLOCKS_PAR') == '0'

// g_sum_blocks_par counts the float column sums whose blocks were summed on the workers (tests).
__global g_sum_blocks_par = u64(0)

// FBlockSum folds floats into fixed blocks by their item index (0, 1, 2, ... in the summed order).
struct FBlockSum {
mut:
	total f64
	blk   f64
	cur   int
}

// add adds item `idx`'s float `x` (idx never decreases).
@[inline]
fn (mut s FBlockSum) add(idx int, x f64) {
	b := idx / sum_block_rows
	if b != s.cur {
		s.total += s.blk
		s.blk = 0.0
		s.cur = b
	}
	s.blk += x
}

// sum answers the blocks' sums added in order.
@[inline]
fn (s &FBlockSum) sum() f64 {
	return s.total + s.blk
}

// f64_block_sum answers the blocked sum of `v`.
fn f64_block_sum(v []f64) f64 {
	mut s := FBlockSum{}
	for i, x in v {
		s.add(i, x)
	}
	return s.sum()
}

// FBlockSums is FBlockSum for many groups at once: group g's floats in its own order, each block of
// 65,536 from 0.0 (blk), the finished blocks' sums in order (tot), its items so far (n).
struct FBlockSums {
mut:
	blk []f64
	tot []f64
	n   []int
}

fn new_fblock_sums(groups int) FBlockSums {
	return FBlockSums{
		blk: []f64{len: groups}
		tot: []f64{len: groups}
		n:   []int{len: groups}
	}
}

// add adds group `g`'s next float `x`.
@[direct_array_access; inline]
fn (mut s FBlockSums) add(g int, x f64) {
	c := s.n[g]
	if c != 0 && c % sum_block_rows == 0 {
		s.tot[g] += s.blk[g]
		s.blk[g] = 0.0
	}
	s.blk[g] += x
	s.n[g] = c + 1
}

// sum answers group `g`'s blocks' sums added in order.
@[direct_array_access; inline]
fn (s &FBlockSums) sum(g int) f64 {
	return s.tot[g] + s.blk[g]
}
