module main

import os
import testenv

// native_loop_counted_no_poll_test.v — https://github.com/cx-home/cx-private/issues/2052
// (mandelbrot's time row: 1.047 of Go's on a quiet box-p, bar 1.02). A [?loop]'s head polls the
// run's signal word once a round — a load and a branch — so a long loop can be stopped.
// mandelbrot's escape loop runs 50 rounds at the most, five floating-point operations each, once
// a pixel: on Apple M5 the loop alone reads 5.95 s with the poll and 5.66 s without it at 16000
// (Go's shape 5.85); a poll every 16th or 64th round on a down-counter reads the same 5.95
// (box-p nfr3 / nft1). A loop bounded by its own counter — an int name that starts at a literal,
// to which every [continue] adds one literal step, each [continue] reached only while the name
// has not come to a literal bound a whole number of steps away (4,096 rounds at the most) —
// ends by itself: it makes no poll; the loops around it poll as before. Any other loop keeps
// its poll: a bound that is not a literal, a step that is not, a [continue] the bound's test
// does not guard.
//
// The rows read the units a run emits (CX_NATIVE_EMIT): the line after each loop's head label.
// The answers are the walker's, with the counted loops on and off (CX_NATIVE_COUNTED_LOOP=0).

const nlc_prog = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/strings\' as=str]
[?def inside (\$cr \$ci)
  [?loop [= \$step 0] [= \$zr 0.0e0] [= \$zi 0.0e0]
    [?let [= \$tr [* \$zr \$zr]] [= \$ti [* \$zi \$zi]]
      [?if [> [+ \$tr \$ti] 4.0e0]
        [then [break false]]
        [else [?if [= \$step 50]
                [then [break true]]
                [else [continue [+ \$step 1] [+ [- \$tr \$ti] \$cr] [+ [* 2.0e0 \$zr \$zi] \$ci]]]]]]]]]
[?def upto (\$n \$x)
  [?loop [= \$k 0] [= \$a 0.5e0]
    [?if [= \$k \$n]
      [then [break \$a]]
      [else [continue [+ \$k 1] [+ [* \$a 0.25e0] \$x]]]]]]
[?def below (\$x)
  [?loop [= \$k 3] [= \$a 0.125e0]
    [?if [< \$k 40]
      [then [continue [+ \$k 2] [+ [* \$a 0.0625e0] \$x]]]
      [else [break \$a]]]]]
[?def loose (\$x)
  [?loop [= \$k 0] [= \$a 0.75e0]
    [?if [> \$a 1.0e9]
      [then [break \$a]]
      [else [?if [= \$k 7]
              [then [continue [+ \$k 1] [* \$a 3.0e0]]]
              [else [continue [+ \$k 1] [+ [* \$a 1.5e0] \$x]]]]]]]]
[?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]]
      [= \$t [\$sum [?for [in \$x [\$range 0 [- \$n 1]]]
                   [yield [\$sum [?for [in \$y [\$range 0 [- \$n 1]]]
                            [yield [?if [\$inside [- [/ [* 2.0e0 \$x] [cast \$n :float]] 1.5e0] [- [/ [* 2.0e0 \$y] [cast \$n :float]] 1.0e0]] [then 1] [else 0]]]]]]]]]
      [= \$u [\$sum [?for [in \$q [\$range 1 40]] [yield [\$upto \$q [cast \$q :float]]]]]]
      [= \$b [\$sum [?for [in \$q [\$range 1 40]] [yield [\$below [cast \$q :float]]]]]]
      [= \$l [\$sum [?for [in \$q [\$range 1 40]] [yield [\$loose [cast \$q :float]]]]]]
  [?do [\$env:write-line [?str "{\$t} {\$u} {\$b} {\$l}"]] [\$env:exit 0]]]
'

// nlc_units: the C text of every unit the run emitted (CX_NATIVE_EMIT)
fn nlc_units(dir string) []string {
	mut out := []string{}
	for f in os.ls(dir) or { []string{} } {
		if f.ends_with('.c') {
			out << os.read_file(os.join_path(dir, f)) or { '' }
		}
	}
	return out
}

// nlc_after_head: the first line with text after the head label of the loop whose body holds
// offset POS of unit U
fn nlc_after_head(u string, pos int) string {
	head := u[..pos].last_index('_head: ;') or { return '<no head>' }
	for l in u[head..].split_into_lines()[1..] {
		if l.trim_space() != '' {
			return l.trim_space()
		}
	}
	return '<no line>'
}

fn nlc_run(cx string, prog string, home string, env string) os.Result {
	return os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(home)} ${env} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} 60")
}

fn test_a_loop_bounded_by_its_own_counter_makes_no_poll() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'nlc_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'p.cx')
	os.write_file(prog, nlc_prog) or { panic(err) }
	w := nlc_run(cx, prog, os.join_path(dir, 'hw'), 'CX_NATIVE=0')
	assert w.exit_code == 0, 'walker: ${w.output}'
	want := w.output.trim_space()
	assert want.starts_with('1424 '), 'walker: ${w.output}'
	poll := 'if (*ctx->sig) return 1;'
	for arm in ['1', '0'] {
		em := os.join_path(dir, 'em${arm}')
		home := os.join_path(dir, 'h${arm}')
		os.mkdir_all(home) or { panic(err) }
		// CX_NATIVE=sync builds each unit on the calling thread, before its call goes on
		e := nlc_run(cx, prog, home, 'CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(em)} CX_NATIVE_STRICT=1 CX_NATIVE_COUNTED_LOOP=${arm}')
		assert e.output.split_into_lines()[0] or { '' } == want, 'native (emitting, counted loops ${arm}): ${e.output} — the walker answers ${want}'
		r := nlc_run(cx, prog, home, 'CX_NATIVE_COUNTED_LOOP=${arm}')
		assert r.exit_code == 0 && r.output.trim_space() == want, 'native (counted loops ${arm}): ${r.output} — the walker answers ${want}'
		units := nlc_units(em)
		// each loop is found by a constant of its body alone: the escape bound 4.0, upto's
		// 0.25, below's 0.0625, loose's 3.0
		mut seen := map[string]int{}
		for u in units {
			for name, mark in {
				'inside': '0x4010000000000000ULL'
				'upto':   '0x3fd0000000000000ULL'
				'below':  '0x3fb0000000000000ULL'
				'loose':  '0x4008000000000000ULL'
			} {
				i := u.index(mark) or { continue }
				seen[name]++
				line := nlc_after_head(u, i)
				counted := name in ['inside', 'below'] && arm == '1'
				if counted {
					assert line != poll, '${name}: a loop bounded by its own counter still polls the signal word every round'
					assert line.contains('cxn counted loop'), '${name}: the line after the loop head is `${line}`'
				} else {
					assert line == poll, '${name} (counted loops ${arm}): the line after the loop head is `${line}`, not the poll — this loop is not bounded by a literal count'
				}
			}
		}
		for name in ['inside', 'upto', 'below', 'loose'] {
			assert seen[name] > 0, 'no unit holds ${name}\'s loop (${units.len} emitted in ${em})'
		}
	}
}
