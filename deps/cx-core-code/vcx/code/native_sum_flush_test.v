module code

import math
import os
import strings

// native_sum_flush_test.v — https://github.com/cx-home/cx-core-code/issues/270 (RULING SUM-270 (a)):
// a float sink's yield adds into a block of 65,536 items, the finished blocks' sums added in order.
// Written in the loop, the block's end (its sum added to the total, the block set back to 0.0) was
// made by cc -O2 into a select on the add chain (two fcsel on arm64, the loop no longer
// vectorized): spectral-norm native 53 -> 64 ms in core-seat44's ten-time of sb-r44 4ddbe0f04. The
// rows: a unit of the prelude and one loop whose add is nsink_f64_add's C, as gen_for writes it,
// compiled as the build compiles a unit (cc -O2, the build's flags), has no fcsel on arm64; and its
// answer over 200,000 items is f64_block_sum's, bit for bit (the blocks' edges kept).

fn nsf_cc() string {
	for c in ['cc', 'clang'] {
		r := os.execute('command -v ${c}')
		if r.exit_code == 0 {
			return r.output.trim_space()
		}
	}
	return ''
}

// nsf_unit is the prelude, a loop summing (1 / (i + 1)) * u[i] for i < n as a float sink does,
// and, when `main` is set, a main printing the sum of 200,000 ones' bits.
fn nsf_unit(with_main bool) string {
	mut s := strings.new_builder(16384)
	native_unit_head(mut s)
	s.writeln('double cxn_t(const double* u, int64_t n) { double accf = 0; double acct = 0; int64_t accn = 0;')
	s.writeln('  for (int64_t i = 0; i < n; i++) { double yv = (1.0 / (double)(i + 1)) * u[i];')
	s.writeln(nsink_f64_add('accf', 'acct', 'accn', 'yv'))
	s.writeln('  } return acct + accf; }')
	if with_main {
		s.writeln('#include <stdio.h>')
		s.writeln('#include <stdlib.h>')
		s.writeln('int main(void) { int64_t n = 200000; double* u = (double*)malloc(8 * n); for (int64_t i = 0; i < n; i++) u[i] = 1.0;')
		s.writeln('  double r = cxn_t(u, n); uint64_t b; memcpy(&b, &r, 8); printf("%016llx\\n", (unsigned long long)b); return 0; }')
	}
	return s.str()
}

fn test_a_float_sinks_block_end_is_no_select_on_its_add_chain() {
	cc := nsf_cc()
	assert cc != '', 'no C compiler on PATH'
	if os.uname().machine != 'arm64' {
		return
	}
	dir := os.join_path(os.temp_dir(), 'nsf_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.join_path(dir, 'u.c')
	asm_ := os.join_path(dir, 'u.s')
	os.write_file(src, nsf_unit(false)) or { panic(err) }
	r := os.execute('${os.quoted_path(cc)} -O2 -S -ffp-contract=off -fno-fast-math -w -o ${os.quoted_path(asm_)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, 'the unit does not compile: ${r.output.limit(400)}'
	text := os.read_file(asm_) or { panic(err) }
	mut body := []string{}
	mut inside := false
	for l in text.split_into_lines() {
		// a label line may carry the assembler's comment after it ('_cxn_t:  ; @cxn_t', Apple clang 21)
		t := l.trim_space()
		if t.starts_with('_cxn_t:') || t.starts_with('cxn_t:') {
			inside = true
			continue
		}
		if inside {
			if t.starts_with('.cfi_endproc') {
				break
			}
			body << t
		}
	}
	assert body.len > 0, 'no cxn_t in the assembly'
	sel := body.filter(it.starts_with('fcsel'))
	assert sel.len == 0, "a float sink's block end compiled at -O2 is a select on the add chain (${sel}): every yield waits on it — the flush must be a call of its own (cxn_blk_flush)"
}

fn test_a_float_sinks_sum_keeps_the_blocks_edges() {
	cc := nsf_cc()
	assert cc != '', 'no C compiler on PATH'
	dir := os.join_path(os.temp_dir(), 'nsf_run_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.join_path(dir, 'u.c')
	exe := os.join_path(dir, 'u')
	os.write_file(src, nsf_unit(true)) or { panic(err) }
	r := os.execute('${os.quoted_path(cc)} -O2 -ffp-contract=off -fno-fast-math -w -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, 'the unit does not compile: ${r.output.limit(400)}'
	run := os.execute(os.quoted_path(exe))
	assert run.exit_code == 0, run.output
	mut v := []f64{len: 200000}
	for i in 0 .. v.len {
		v[i] = (1.0 / f64(i + 1)) * 1.0
	}
	want := f64_block_sum(v)
	got := run.output.trim_space()
	assert got == '${math.f64_bits(want):016x}', 'the sink answered ${got}, the blocked sum is ${math.f64_bits(want):016x}'
}

// the round's arena measure (for_drop_mark) is blanked only when the round's C makes no call
// native_c_alloc_free does not know: a float sink's block end, cxn_blk_flush, allocates nothing.
// Unknown to it, spectral-norm's rows kept the measure (four loads, two compares, the mark's
// indirect call) at each of their 1,000 x 1,000 x 40 yields: native 31 -> 52 ms on box-p
// (box-p-pc270sf, sum-blocks-r4 9b6936cb9; its unit 116 indirect calls against main's 94).
fn test_a_float_sinks_add_is_alloc_free() {
	c := nsink_f64_add('t4', 't7', 't6', 't33')
	assert c.contains('cxn_blk_flush('), c
	assert native_c_alloc_free(c, 0, []), "a float sink's add reads as an allocating call to native_c_alloc_free: ${c}"
}

// sum-blocks-r6: the block's end off the per-yield path. box-p-pc270sg read r5's test before each add
// (an alloc-free cold call) at spectral-norm native 36 ms against main's 31: every per-yield form of
// the test costs (a C copy of the row loop: 34.9 / 36.8 / 37.1 / 37.4 / 38.4 ms min). A summing
// round over one generator that yields at most once a step is written strip-mined (nsink_strip_head):
// an outer loop over the blocks, an inner loop to the block's edge whose add is the bare one
// (nsink_f64_add_bare), the flush between (nsink_strip_tail). The rows: the inner loop's C carries no
// block test, the flush is alloc-free, and the answers over 200,000 items — every item, and every
// third item (a filter: fewer yields than steps) — are f64_block_sum's bit for bit.
fn nsf_strip_unit() string {
	mut s := strings.new_builder(16384)
	native_unit_head(mut s)
	s.writeln('#include <stdio.h>')
	s.writeln('#include <stdlib.h>')
	s.writeln('double cxn_s(const double* u, int64_t n, int64_t k) { double accf = 0; double acct = 0; int64_t accn = 0; int64_t i; int64_t lim;')
	s.writeln(nsink_strip_head('i', 'n', 'lim', 'accn'))
	s.writeln('  if (i % k == 0) { double yv = (1.0 / (double)(i + 1)) * u[i];')
	s.writeln(nsink_f64_add_bare('accf', 'accn', 'yv'))
	s.writeln('  }  }')
	s.writeln(nsink_strip_tail('i', 'n', 'accf', 'acct', 'accn'))
	s.writeln('  return acct + accf; }')
	s.writeln('int main(int argc, char** argv) { int64_t n = 200000; int64_t k = argc > 1 ? atoll(argv[1]) : 1; double* u = (double*)malloc(8 * n); for (int64_t i = 0; i < n; i++) u[i] = 1.0;')
	s.writeln('  double r = cxn_s(u, n, k); uint64_t b; memcpy(&b, &r, 8); printf("%016llx\\n", (unsigned long long)b); return 0; }')
	return s.str()
}

fn test_a_strip_mined_float_sinks_inner_loop_has_no_block_test() {
	head := nsink_strip_head('i', 'n', 'lim', 'accn')
	add := nsink_f64_add_bare('accf', 'accn', 'yv')
	tail := nsink_strip_tail('i', 'n', 'accf', 'acct', 'accn')
	// the inner loop is the head's last line, the body, the add
	inner := head.all_after_last('\n') + add
	assert !inner.contains('${sum_block_rows - 1}') && !inner.contains('cxn_blk_flush'), "the strip-mined sink's inner loop tests the block's edge at each yield: ${inner}"
	assert head.contains('${sum_block_rows - 1}') && tail.contains('cxn_blk_flush('), 'the block edge is read between the inner loops: ${head} … ${tail}'
	assert native_c_alloc_free(head + '\n' + add + '\n' + tail, 0, []), "the strip-mined sink's C reads as an allocating call: ${head} ${tail}"
}

fn test_a_strip_mined_float_sinks_sum_keeps_the_blocks_edges() {
	cc := nsf_cc()
	assert cc != '', 'no C compiler on PATH'
	dir := os.join_path(os.temp_dir(), 'nsf_strip_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := os.join_path(dir, 'u.c')
	exe := os.join_path(dir, 'u')
	os.write_file(src, nsf_strip_unit()) or { panic(err) }
	r := os.execute('${os.quoted_path(cc)} -O2 -ffp-contract=off -fno-fast-math -w -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, 'the unit does not compile: ${r.output.limit(400)}'
	for k in [1, 3] {
		run := os.execute('${os.quoted_path(exe)} ${k}')
		assert run.exit_code == 0, run.output
		mut v := []f64{}
		for i in 0 .. 200000 {
			if i % k == 0 {
				v << (1.0 / f64(i + 1)) * 1.0
			}
		}
		want := f64_block_sum(v)
		got := run.output.trim_space()
		assert got == '${math.f64_bits(want):016x}', 'every ${k}: the strip-mined sink answered ${got}, the blocked sum is ${math.f64_bits(want):016x}'
	}
}
