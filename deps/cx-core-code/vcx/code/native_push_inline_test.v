module code

import os
import strings

// native_push_inline_test.v — cx-private#2052 (n-body's time row): a yield
// loop's push is a store in the loop, not a call. Every generated unit opens
// with native_unit_head's prelude, and cxn_push held its growth (an arena
// allocation and a memcpy) in its own body: in a large unit cc -O2 kept the
// whole function out of line, so every yielded element paid a call. A built
// n-body OUT (core main 554e0270, box-2 arm64) spent 77 of 766 samples in
// cxn_push itself, one call per body per step (5 x 50,000,000), against Go's
// in-place stores (n-body 50M graded 1.148 of Go's time on box-p, bar 1.02).
// The rows: a unit of the prelude and one function with 200 push sites,
// compiled as the build compiles a unit (cc -O2, the build's flags), defines
// no out-of-line cxn_push; and a push past the capacity still grows the array
// and keeps every element (the grow path, now out of line, answers as before).

const npi_sites = 200

fn npi_unit(body string) string {
	mut s := strings.new_builder(8192)
	native_unit_head(mut s)
	s.writeln(body)
	return s.str()
}

fn npi_cc() string {
	for c in ['cc', 'clang'] {
		r := os.execute('command -v ${c}')
		if r.exit_code == 0 {
			return r.output.trim_space()
		}
	}
	return ''
}

fn test_a_unit_with_many_push_sites_calls_no_out_of_line_push() {
	cc := npi_cc()
	assert cc != '', 'no C compiler on PATH'
	dir := os.join_path(os.temp_dir(), 'npi_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := strings.new_builder(16384)
	b.writeln('int cxn_t(const cxn_ctx* c, cxa* a, int64_t* cap, int64_t n) { for (int64_t i = 0; i < n; i++) {')
	for k in 1 .. npi_sites + 1 {
		b.writeln('  if (cxn_push(c, a, cap, (uint64_t)(i * ${k} + ${k}))) return 1;')
	}
	b.writeln('  } return 0; }')
	src := os.join_path(dir, 'u.c')
	obj := os.join_path(dir, 'u.o')
	os.write_file(src, npi_unit(b.str())) or { panic(err) }
	r := os.execute('${os.quoted_path(cc)} -O2 -c -ffp-contract=off -fno-fast-math -w -o ${os.quoted_path(obj)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, 'the unit does not compile: ${r.output.limit(400)}'
	nm := os.execute('nm ${os.quoted_path(obj)}')
	assert nm.exit_code == 0, nm.output
	out_of_line := nm.output.split_into_lines().filter(it.ends_with(' _cxn_push') || it.ends_with(' cxn_push'))
	assert out_of_line.len == 0, 'a unit with ${npi_sites} push sites compiled at -O2 keeps cxn_push out of line (${out_of_line}): every yielded element pays a call — the prelude must make the push a store with its growth out of line'
}

fn test_a_push_past_the_capacity_grows_and_keeps_every_element() {
	cc := npi_cc()
	assert cc != '', 'no C compiler on PATH'
	dir := os.join_path(os.temp_dir(), 'npi_run_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	// an arena of one chunk (cxn_bump's two fields) the prelude's cxn_alloc
	// bumps; ctx->alloc is never reached at this size
	main := '#include <stdio.h>
static uint8_t npi_mem[1 << 20];
int main(void) {
  cxn_bump bump = { npi_mem, sizeof npi_mem };
  cxn_ctx ctx; memset(&ctx, 0, sizeof ctx); ctx.arena = &bump;
  cxa* a = cxn_arr(&ctx, 0); int64_t cap = 0;
  for (int64_t i = 0; i < 1000; i++) if (cxn_push(&ctx, a, &cap, (uint64_t)(i * 3))) return 2;
  for (int64_t i = 0; i < 1000; i++) if (a->d[i] != (uint64_t)(i * 3)) return 3;
  printf("%lld %lld\\n", (long long)a->n, (long long)cap);
  return 0;
}'
	src := os.join_path(dir, 'p.c')
	exe := os.join_path(dir, 'p')
	os.write_file(src, npi_unit(main)) or { panic(err) }
	r := os.execute('${os.quoted_path(cc)} -O2 -ffp-contract=off -fno-fast-math -w -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, 'the program does not compile: ${r.output.limit(400)}'
	run := os.execute(os.quoted_path(exe))
	assert run.exit_code == 0, 'push past the capacity: exit ${run.exit_code} ${run.output}'
	assert run.output.trim_space() == '1000 1024', 'push past the capacity: ${run.output}'
}
