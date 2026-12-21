@[has_globals]
module code

import cx
import os

// fused_two_one.v — cx-core-code#309 piece 106 (two_one): run_two's fill of a grouping of ONE
// distinct count (TPC-H q21's $supps and $lates). fa_two_fill walks a list of counts a row, reads
// each cell through a width switch and keeps a group's values in a growable array; fa_two_fill1
// reads the key and the counted column at their widths in typed loops and holds a group's first
// fa_two_small distinct values in a fixed array — past that every value is kept and sorted once,
// as fa_two_fill does. Same groups, same places, same counts.

// g_fa_two_one counts the fills fa_two_fill1 made (fused_two_one_test.v). fa_two_one_env_off
// (CX_FUSED_TWO_ONE=0) and g_fa_two_one_off (a test's): fa_two_fill, as before (cx-core-code#309;
// a measurement reads both).
__global g_fa_two_one = u64(0)
__global g_fa_two_one_off = false

const fa_two_one_env_off = os.getenv('CX_FUSED_TWO_ONE') == '0'

// FaTwo1 is the open group's distinct values of one counted column: the first fa_two_small apart
// in `small`, then (isbig) every value in `big`, counted after a sort.
struct FaTwo1 {
mut:
	small [fa_two_small]i64
	nb    int
	big   []i64
	isbig bool
}

// open starts a group with no values.
@[inline]
fn (mut d FaTwo1) open() {
	d.nb = 0
	d.isbig = false
}

// put takes value v into the open group.
@[direct_array_access; inline]
fn (mut d FaTwo1) put(v i64) {
	if d.isbig {
		d.big << v
		return
	}
	for y in 0 .. d.nb {
		if d.small[y] == v {
			return
		}
	}
	if d.nb == fa_two_small {
		d.isbig = true
		d.big.clear()
		for y in 0 .. d.nb {
			d.big << d.small[y]
		}
		d.big << v
		return
	}
	d.small[d.nb] = v
	d.nb++
}

// add takes rows [i, j) of the values `vp` (width `vw`) into the open group.
@[direct_array_access]
fn (mut d FaTwo1) add(vp voidptr, vw int, i int, j int) {
	unsafe {
		match vw {
			1 {
				p := &i8(vp)
				for x in i .. j {
					d.put(i64(p[x]))
				}
			}
			2 {
				p := &i16(vp)
				for x in i .. j {
					d.put(i64(p[x]))
				}
			}
			4 {
				p := &i32(vp)
				for x in i .. j {
					d.put(i64(p[x]))
				}
			}
			else {
				p := &i64(vp)
				for x in i .. j {
					d.put(p[x])
				}
			}
		}
	}
}

// count answers the open group's distinct values.
@[direct_array_access]
fn (mut d FaTwo1) count() int {
	if !d.isbig {
		return d.nb
	}
	d.big.sort()
	mut k := 1
	for x in 1 .. d.big.len {
		if d.big[x] != d.big[x - 1] {
			k++
		}
	}
	return k
}

// fa_two_fill1 is fa_two_fill of one distinct count, of field df, its cells at pa.
@[direct_array_access]
fn fa_two_fill1(l &cx.ShapedRecordList, f int, c_lo int, c_hi int, g0 int, g1 int, pkv voidptr, pf &int, pc &int, df int, pa &i64) bool {
	pk := unsafe { &i64(pkv) }
	nch := l.chunks.len
	mut d := FaTwo1{
		big: []i64{cap: 64}
	}
	mut prev, mut have := fa_two_prev(l, f, c_lo)
	mut gi := g0 - 1
	mut open := false
	mut cnt := 0
	mut chi := c_lo
	for chi < nch {
		tail := chi >= c_hi
		if tail && !open {
			break
		}
		ch := l.chunks[chi]
		rows := ch.rows
		if rows == 0 {
			chi++
			continue
		}
		c := ch.col(f)
		kp := c.values_ptr()
		kw := c.width()
		dc := ch.col(df)
		vp := dc.values_ptr()
		vw := dc.width()
		row := l.starts[chi]
		mut i := 0
		for i < rows {
			v := fa_int_cell(kp, kw, i)
			if !have || v != prev {
				if open {
					unsafe {
						pc[gi] = cnt
						pa[gi] = i64(d.count())
					}
					open = false
				}
				if tail {
					break
				}
				gi++
				if gi >= g1 {
					return false
				}
				open = true
				cnt = 0
				unsafe {
					if !isnil(pk) {
						pk[gi] = v
					}
					pf[gi] = row + i
				}
				d.open()
				prev = v
				have = true
			}
			j := fa_two_run_end(kp, kw, i, rows, v)
			cnt += j - i
			d.add(vp, vw, i, j)
			i = j
		}
		if tail && !open {
			break
		}
		chi++
	}
	if open {
		unsafe {
			pc[gi] = cnt
			pa[gi] = i64(d.count())
		}
	}
	return gi + 1 == g1
}
