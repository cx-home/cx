module code

import cx

// frame_nodes_test.v — cx-core-code#234: an array over Node slots in a C frame
// (frame_nodes; an effectful run's argument slots, crun_abuf_set) carries no
// .managed flag, so a slice of it — a builtin's `args[2..]`, as cxdb's
// sql-exec and sql-query take their parameters — writes no array data header
// before the slots. The slots here sit one Node past a zeroed guard Node; a
// header write lands in the guard's last word (array.v data_header:
// data - offset - sizeof(voidptr)).

fn guarded(n int) []cx.Node {
	mut buf := []cx.Node{len: n + 1}
	unsafe { vmemset(&buf[0], 0, int(sizeof(cx.Node))) }
	return buf
}

fn guard_clear(buf []cx.Node) bool {
	p := unsafe { &u8(&buf[0]) }
	for i in 0 .. int(sizeof(cx.Node)) {
		if unsafe { p[i] } != 0 {
			return false
		}
	}
	return true
}

fn test_frame_nodes_carry_no_managed_flag_and_a_slice_writes_nothing_before_them() {
	buf := guarded(8)
	a := frame_nodes(unsafe { &buf[1] }, 8)
	assert a.len == 8 && a.cap == 8
	assert !a.flags.has(.managed)
	assert a.flags.has(.nogrow) && a.flags.has(.nofree)
	s := a[2..]
	assert s.len == 6
	t := s[1..3] // a slice of a slice: data - offset is the slots' start again
	assert t.len == 2
	assert guard_clear(buf), 'a slice of frame slots wrote before them'
}

fn test_an_effectful_runs_argument_slots_carry_no_managed_flag() {
	buf := guarded(crun_eff_args_max)
	mut r := CRun{}
	crun_abuf_set(mut r, unsafe { &buf[1] })
	assert r.abuf.len == crun_eff_args_max
	assert !r.abuf.flags.has(.managed)
	tail := r.abuf[2..]
	assert tail.len == crun_eff_args_max - 2
	assert guard_clear(buf), "an effectful run's argument slots were written before"
}

