module main

import os
import testenv

// native_map_round_release_test.v — cx-private#2052 (mandelbrot 16000's peak,
// 2.21 of Go's on box-p): mandelbrot's rows are a bare [par] map
// [$bytes:concat ([?splice [?map [$range $from [- $to 1]] [using [$row $size _]] [par]]])]
// run as the serial native loop (a map run as a loop), and each row builds
// its packed array before $bytes:pack answers an opaque host value. A
// comprehension releases a round's garbage at its end (for_round_release); the
// map loop did not, so a 64-row block kept every row's array and its copies
// (32 arena chunks of 64 KB at its peak, box-2). The rows: the unit holding the
// map's loop (CX_NATIVE_EMIT) releases the arena between the push of a row's
// host answer and the loop's end, and answers as the walker does.

const nmr_prog = '[?lib \'cx-stdlib/bytes\' as=bytes]
[?lib \'cx-stdlib/env\' as=env]
[?def row (\$y)
  [?let [= \$p [?for [in \$j [\$range 0 511]] [yield \$y]]]
    [\$bytes:pack [?str "{[\$count \$p]}B"] \$p]]]
[?def rows (\$from \$to)
  [\$bytes:concat ([?splice [?map [\$range \$from [- \$to 1]] [using [\$row _]] [par]]])]]
[?let [= \$b [\$rows 0 64]]
  [?do [\$env:write-line [?str "{[\$bytes:length \$b]}"]] [\$env:exit 0]]]
'

fn test_a_map_loop_whose_items_are_host_answers_releases_its_rounds() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'nmr_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'p.cx')
	os.write_file(prog, nmr_prog) or { panic(err) }
	em := os.join_path(dir, 'em')
	home := os.join_path(dir, 'h')
	os.mkdir_all(home) or { panic(err) }
	w := os.execute("perl -e 'alarm 600; exec @ARGV' env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}")
	assert w.exit_code == 0, 'walker: ${w.output}'
	assert w.output.trim_space() == '32768', 'walker: ${w.output}'
	// CX_NATIVE=sync builds each unit on the calling thread, before its call goes on: the
	// run emits them all before it exits (a unit built on its own thread was still unwritten
	// when a short run ended on a loaded box: 'no unit holds the map loop', 1 run in 3)
	e :=
		os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(em)} CX_NATIVE_STRICT=1 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}")
	assert e.output.split_into_lines()[0] or { '' } == '32768', 'native (emitting): ${e.output}'
	r := os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(home)} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}")
	assert r.exit_code == 0, 'native: ${r.output}'
	assert r.output.trim_space() == w.output.trim_space(), 'native ${r.output} vs walker ${w.output}'
	mut loops := 0
	for f in os.ls(em) or { []string{} } {
		if !f.ends_with('.c') {
			continue
		}
		u := os.read_file(os.join_path(em, f)) or { '' }
		// the unit that inlines the row: its pack host call (the row's
		// array goes in, an opaque answer comes out), then the map's push
		// of that answer, then the map loop's end
		h := u.index('ctx->hcall(ctx->hctx, ') or { continue }
		if !u[..h].contains('cxn_push(ctx, o') {
			continue // the pack def's own unit, no map loop
		}
		rest := u[h..]
		p := rest.index('cxn_push(ctx, o') or { continue }
		d := rest[p..].index('_done: ;') or { continue }
		loops++
		round := rest[p..p + d]
		assert round.contains('ctx->release(ctx->arena, rm'), 'the map loop keeps every row (no release between the push of a host answer and its end) in ${f}'
	}
	assert loops > 0, 'no unit holds the map loop (emitted in ${em})'
}
