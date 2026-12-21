module main

import os
import testenv

// native_for_no_alloc_mark_test.v — cx-private#2052 (spectral-norm's ten-time
// row, 67 vs 61 ms on native-fable-k/nomark): a comprehension whose rounds
// allocate nothing has nothing to give back at a round's end. Its native unit
// took an arena mark at the first round's yield and measured the arena for a
// release every round — spectral-norm's rows sum
// [?for [in ($j, $uj) [?enumerate $u]] [yield [* [$a $i $j] $uj]]], arithmetic
// only, over 1,000 x 1,000 rounds a product. The rows: the unit of a summed
// row of arithmetic (CX_NATIVE_EMIT) holds no mark and no release measure in
// its loop, and answers as the walker does; a summed comprehension whose
// rounds build a string keeps both (its release still gives the strings back).

const nfm_prog = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/strings\' as=str]
[?def row (\$i \$u)
  [\$sum [?for [in (\$j, \$uj) [?enumerate \$u]] [yield [* [/ 3.25e0 [+ \$i \$j]] \$uj]]]]]
[?def spelt (\$n)
  [\$sum [?for [in \$k [\$range 1 \$n]] [yield [\$str:length [?str "{\$k}"]]]]]]
[?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]]
      [= \$u [?for-array [in \$_ [\$range 1 \$n]] [yield 1.0e0]]]
      [= \$t [\$sum [?for [in \$i [\$range 1 \$n]] [yield [\$row \$i \$u]]]]]
      [= \$w [\$sum [?for [in \$q [\$range 1 20]] [yield [\$spelt [* \$n \$q]]]]]]
  [?do [\$env:write-line [?str "{[\$str:format "{:.6f}" (\$t)]} {\$w}"]] [\$env:exit 0]]]
'

// nfm_round: the loop text of unit U from offset POS to its comprehension's
// end label ('F<k>_done: ;')
fn nfm_round(u string, pos int) string {
	rest := u[pos..]
	end := rest.index('_done: ;') or { rest.len }
	return rest[..end]
}

fn test_a_comprehension_whose_rounds_allocate_nothing_takes_no_mark_and_no_release() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'nfm_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'p.cx')
	os.write_file(prog, nfm_prog) or { panic(err) }
	em := os.join_path(dir, 'em')
	home := os.join_path(dir, 'h')
	os.mkdir_all(home) or { panic(err) }
	w := os.execute("perl -e 'alarm 600; exec @ARGV' env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} 60")
	assert w.exit_code == 0, 'walker: ${w.output}'
	assert w.output.trim_space() == '255.738835 36123', 'walker: ${w.output}'
	// CX_NATIVE=sync builds each unit on the calling thread, before its call goes on, so a short
	// run emits them all
	e :=
		os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(em)} CX_NATIVE_STRICT=1 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} 60")
	assert e.output.split_into_lines()[0] or { '' } == '255.738835 36123', 'native (emitting): ${e.output}'
	r := os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(home)} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} 60")
	assert r.exit_code == 0, 'native: ${r.output}'
	assert r.output.trim_space() == w.output.trim_space(), 'native ${r.output} vs walker ${w.output}'
	mut rows := 0
	mut spelt := 0
	for f in os.ls(em) or { []string{} } {
		if !f.ends_with('.c') {
			continue
		}
		u := os.read_file(os.join_path(em, f)) or { '' }
		// the row's divisor 3.25 marks its round; the mark and the measure
		// are written after the yield's value, before the round's end
		if i := u.index('0x400a000000000000ULL') {
			rows++
			rd := nfm_round(u, i)
			assert !rd.contains('ctx->mark(ctx->arena, rm'), 'the row allocates nothing yet its round takes an arena mark (${f})'
			assert !rd.contains('cxn_bump*'), 'the row allocates nothing yet its round measures the arena (${f})'
		}
		if i := u.index('cxn_i64_put(d_') {
			spelt++
			rd := nfm_round(u, i)
			assert rd.contains('ctx->mark(ctx->arena, rm'), 'a comprehension whose rounds build a string must keep its mark (${f})'
			assert rd.contains('ctx->release('), 'a comprehension whose rounds build a string must keep its release (${f})'
		}
	}
	assert rows > 0, 'no unit holds the row (emitted in ${em})'
	assert spelt > 0, 'no unit holds the string comprehension (emitted in ${em})'
}
