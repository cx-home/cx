module main

import os
import testenv

// native_loop_no_alloc_mark_test.v — cx-private#2052 (mandelbrot's time row,
// 1.99 of Go's on box-p): a [?loop] whose rounds allocate nothing has nothing
// to give back at its [continue]. The native unit took an arena mark at the
// loop's entry (an indirect call: once a pixel in mandelbrot's escape loop)
// and measured the arena for a release every step (four loads, two compares
// and a branch around five floating-point operations). The rows: the escape
// loop's unit (CX_NATIVE_EMIT) holds no mark and no release, and answers as
// the walker does; a loop whose rounds build a string keeps both (its
// release still gives the rounds' strings back).

const nlm_prog = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/strings\' as=str]
[?def inside (\$cr \$ci)
  [?loop [= \$step 0] [= \$zr 0.0e0] [= \$zi 0.0e0]
    [?if [= \$step 50]
      [then [break true]]
      [else [?let [= \$r [+ [- [* \$zr \$zr] [* \$zi \$zi]] \$cr]]
                  [= \$i [+ [* 2.0e0 \$zr \$zi] \$ci]]
              [?if [>= [+ [* \$r \$r] [* \$i \$i]] 4.0e0]
                [then [break false]]
                [else [continue [+ \$step 1] \$r \$i]]]]]]]]
[?def spell (\$n)
  [?loop [= \$k 0] [= \$s ""]
    [?if [= \$k \$n]
      [then [break [\$str:length \$s]]]
      [else [continue [+ \$k 1] [?str "{\$k}"]]]]]]
[?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]]
      [= \$t [\$sum [?for [in \$x [\$range 0 [- \$n 1]]]
                   [yield [\$sum [?for [in \$y [\$range 0 [- \$n 1]]]
                            [yield [?if [\$inside [- [/ [* 2.0e0 \$x] [cast \$n :float]] 1.5e0] [- [/ [* 2.0e0 \$y] [cast \$n :float]] 1.0e0]] [then 1] [else 0]]]]]]]]]
      [= \$w [\$sum [?for [in \$q [\$range 1 20]] [yield [\$spell [* \$n \$q]]]]]]
  [?do [\$env:write-line [?str "{\$t} {\$w}"]] [\$env:exit 0]]]
'

// nlm_units: the C text of every unit the run emitted (CX_NATIVE_EMIT)
fn nlm_units(dir string) []string {
	mut out := []string{}
	for f in os.ls(dir) or { []string{} } {
		if f.ends_with('.c') {
			out << os.read_file(os.join_path(dir, f)) or { '' }
		}
	}
	return out
}

fn test_a_loop_whose_rounds_allocate_nothing_takes_no_mark_and_no_release() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'nlm_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'p.cx')
	os.write_file(prog, nlm_prog) or { panic(err) }
	em := os.join_path(dir, 'em')
	home := os.join_path(dir, 'h')
	os.mkdir_all(home) or { panic(err) }
	w := os.execute("perl -e 'alarm 600; exec @ARGV' env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} 60")
	assert w.exit_code == 0, 'walker: ${w.output}'
	assert w.output.trim_space() == '1424 63', 'walker: ${w.output}'
	// CX_NATIVE=sync builds each unit on the calling thread, before its call goes on, so a short
	// run emits them all
	e :=
		os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(em)} CX_NATIVE_STRICT=1 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} 60")
	assert e.output.split_into_lines()[0] or { '' } == '1424 63', 'native (emitting): ${e.output}'
	r := os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(home)} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} 60")
	assert r.exit_code == 0, 'native: ${r.output}'
	assert r.output.trim_space() == w.output.trim_space(), 'native ${r.output} vs walker ${w.output}'
	units := nlm_units(em)
	// a unit may hold both loops (the top level inlines both defs): each
	// loop is read at its head — the last 'L<k>_head' before the escape
	// bound 4.0 / before the string loop's int spelling — and the lines
	// just above it, where the entry's mark is written
	mut esc := 0
	mut spell := 0
	for u in units {
		if i := u.index('0x4010000000000000ULL') {
			esc++
			assert !nlm_marked(u, i), 'the escape loop allocates nothing yet its unit takes an arena mark at the loop entry'
		}
		if i := u.index('cxn_i64_put(d_') {
			spell++
			assert nlm_marked(u, i), 'a loop whose rounds build a string must keep its mark at the loop entry'
			assert u.contains('ctx->release('), 'a loop whose rounds build a string must keep its release'
		}
	}
	assert esc > 0, 'no unit holds the escape loop (${units.len} emitted in ${em})'
	assert spell > 0, 'no unit holds the string loop (${units.len} emitted in ${em})'
}

// nlm_marked: the loop whose body holds offset POS of unit U takes an arena
// mark at its entry (a 'ctx->mark(ctx->arena, lm' line within the few lines
// above its 'L<k>_head' label)
fn nlm_marked(u string, pos int) bool {
	head := u[..pos].last_index('_head: ;') or { return false }
	start := u[..head].last_index('\n') or { 0 }
	mut above := u[..start].split_into_lines().filter(it.trim_space() != '')
	if above.len > 4 {
		above = above[above.len - 4..]
	}
	return above.any(it.contains('ctx->mark(ctx->arena, lm'))
}
