module store

// cx-platform-store#151 ADDENDUM 6, P13 jrn-ts-and-reserve (1): the journal's
// synthetic ts (`jrn_ts_for`: the Unix epoch plus seq seconds, written
// `YYYY-MM-DDThh:mm:ssZ`) is built on every append. Its spelling is pinned
// here against the spelling before #151 (time.unix + string interpolation)
// for every seq 0 .. 2,000,000 and 100,000 random seqs, and its cost is
// gated: at most 600 instructions a call on the calling thread (-prod; the
// gate of record is a -prod read, so a debug build prints its count only).
import cx
import rand
import time

@[c_extern]
fn C.thread_selfcounts(kind int, buf voidptr, n usize) int

// jts_instr — this thread's instructions retired (0 where there is no counter)
fn jts_instr() u64 {
	$if macos {
		mut c := [2]u64{}
		if C.thread_selfcounts(1, &c[0], usize(16)) != 0 {
			return 0
		}
		return c[0]
	} $else {
		return 0
	}
}

// jts_ref — the spelling of record: jrn_ts_for's body before #151 P13
fn jts_ref(secs i64) string {
	t := time.unix(secs)
	return '${t.year:04}-${t.month:02}-${t.day:02}T${t.hour:02}:${t.minute:02}:${t.second:02}Z'
}

fn jts_opts() cx.Node {
	return cx.mk_element(cx.Element{ name: 'map' })
}

fn test_ts_spelling_is_unchanged_for_every_seq_to_two_million() {
	opts := jts_opts()
	for seq in 0 .. 2_000_001 {
		got := jrn_ts_for(opts, seq)
		want := jts_ref(i64(seq))
		assert got == want, 'seq ${seq}: got ${got}, want ${want}'
	}
}

fn test_ts_spelling_is_unchanged_for_random_seqs() {
	opts := jts_opts()
	rand.seed([u32(151), u32(13)])
	// every int seq a journal can number, the leap days and year ends among them
	mut seqs := [2_147_483_647, 951_782_400, 951_868_799, 86_399, 1_234_567_890]
	for _ in 0 .. 100_000 {
		seqs << rand.int_in_range(0, 2_147_483_647) or { 0 }
	}
	for seq in seqs {
		got := jrn_ts_for(opts, seq)
		want := jts_ref(i64(seq))
		assert got == want, 'seq ${seq}: got ${got}, want ${want}'
	}
}

fn test_ts_costs_at_most_600_instructions_a_call() {
	opts := jts_opts()
	n := 200_000
	base := 1_700_000_000
	mut keep := 0
	// warm the allocator and the code
	for i in 0 .. 1000 {
		keep += jrn_ts_for(opts, base + i).len
	}
	i0 := jts_instr()
	for i in 0 .. n {
		keep += jrn_ts_for(opts, base + i).len
	}
	i1 := jts_instr()
	// the loop's own cost: the same loop with nothing called
	l0 := jts_instr()
	for i in 0 .. n {
		keep += (base + i) & 1
	}
	l1 := jts_instr()
	assert keep > 0
	if i0 == 0 {
		println('JTS no instruction counter on this box')
		return
	}
	per := f64(i64(i1 - i0) - i64(l1 - l0)) / f64(n)
	println('JTS jrn_ts_for ${per:.1f} instructions a call (${n} calls)')
	$if prod {
		assert per <= 600.0, 'jrn_ts_for costs ${per:.1f} instructions a call; the gate is 600 (store#151 ADDENDUM 6 F3 as amended by design-store151d 12-08 18:28: 3491 before; the 150 of ADDENDUM 6 needs ts as a number, moved to P4)'
	}
}

// the digit writer over every instant it can take: 100,000 random seconds to
// 2^40 (past 9999-12-31 the interpolation path), the century and leap edges
fn test_ts_utc_spelling_is_unchanged_to_two_to_the_forty() {
	rand.seed([u32(151), u32(40)])
	mut secs := [i64(0), 59, 86_399, 86_400, 951_782_400, 951_868_799, 4_107_542_399,
		4_107_542_400, 253_402_300_799, 253_402_300_800, -1, -86_401, 1 << 40]
	for _ in 0 .. 100_000 {
		secs << rand.i64_in_range(0, i64(1) << 40) or { 0 }
	}
	for s in secs {
		got := jrn_ts_utc(s)
		want := jts_ref(s)
		assert got == want, 'secs ${s}: got ${got}, want ${want}'
	}
}
