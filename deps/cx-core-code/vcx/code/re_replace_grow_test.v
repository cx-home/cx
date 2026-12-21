module code

import cx

// re_replace_grow_test.v — https://github.com/cx-home/cx-private/issues/2052 (regex-redux in5m,
// cx build --native: peak 346.8 MB against Go's 314.7 on box-p arm64, 1.10 — bar 1.05; box-2 arm64
// 338 MB against 293-307). The peak is one substitution: 'a[NSt]|BY' -> '<2>' makes the 50 MB
// sequence longer, and replace's answer — a list made as long as the subject — doubled to 100 MB
// at the first byte past it, then was copied once more to drop the unused half (VGC_GCTRACE:
// marked 287 MB at that step, 192-199 MB at the others). A replace that outgrows its subject now
// takes a block sized from what it has written so far over what it has read.

fn rrg_re(pattern string) cx.Node {
	return re_stdlib_builtin('re-compile', [cx.mk_string(pattern)]) or { panic('no compile') }
}

fn rrg_replace(re cx.Node, s string, to string) string {
	got := re_stdlib_builtin('re-replace', [re, cx.mk_string(s), cx.mk_string(to)]) or {
		panic('no answer')
	}
	return got.string_value()
}

// the bar: a replace that makes a 1 MiB text one eighth longer takes under 2.6x its answer for
// the text it writes (g_re_out_bytes: the block made the subject's length, each block it moves
// to, a last copy if it drops unused room). Before: the subject's length, twice that at the first
// byte past it, then the answer again — 3.6x.
fn test_a_growing_replace_does_not_double_its_answer() {
	line := 'acggtaaNtcaBYgtSacgtacgtaaggttaNacgtBYacgtacgatcgatcgatcgtaS\n'
	s := line.repeat(1024 * 1024 / line.len)
	re := rrg_re('a[NSt]|BY')
	want := s.replace_each(['aN', '<2>', 'aS', '<2>', 'at', '<2>', 'BY', '<2>'])
	assert want.len > s.len + s.len / 16
	before := g_re_out_bytes
	got := rrg_replace(re, s, '<2>')
	took := g_re_out_bytes - before
	assert got == want
	assert took < u64(want.len) * 26 / 10, 'a replace that grows ${s.len} bytes to ${want.len} took ${took} bytes of blocks'
	// a replace that does not grow takes its one block
	before2 := g_re_out_bytes
	same := rrg_replace(rrg_re('BY'), s, 'by')
	assert same == s.replace('BY', 'by')
	assert g_re_out_bytes - before2 <= u64(s.len) + 64
}

// the answers, where the growth sits anywhere in the text
fn test_a_growing_replace_keeps_its_answers() {
	re := rrg_re('x')
	for n in [0, 1, 7, 64, 1000, 70_000] {
		for shape in 0 .. 5 {
			mut b := []u8{len: n, init: `a`}
			for i in 0 .. n {
				hit := match shape {
					0 { false }
					1 { true }
					2 { i >= n - n / 4 }
					3 { i < n / 4 }
					else { i % 7 == 3 }
				}
				if hit {
					b[i] = `x`
				}
			}
			s := b.bytestr()
			for to in ['', 'y', 'longer', '0123456789abcdef0123456789abcdef'] {
				assert rrg_replace(re, s, to) == s.replace('x', to), 'n ${n} shape ${shape} to ${to}'
			}
		}
	}
	// groups in the template, a longer answer
	assert rrg_replace(rrg_re('(a)(b)'), 'ab-ab-ab'.repeat(2000), r'$2$1$2$1') == 'baba-baba-baba'.repeat(2000)
	first := re_stdlib_builtin('re-replace-first', [re, cx.mk_string('axbxc'), cx.mk_string('long text')]) or {
		panic('no answer')
	}
	assert first.string_value() == 'along textbxc'
}

// https://github.com/cx-home/cx-private/issues/2052 (box-p 12-01, cell nz3B: regex-redux in5m, cx build
// --native, peak 307-328 MB against Go's 300-349, bar 1.05 of Go's middle): the growing step
// 'a[NSt]|BY' -> '<2>' still filled the block made the subject's length to 92 % of the subject and
// then copied those 48 MB into the block it moved to — both resident at the run's peak (the RSS
// went 258 -> 307 MB in one 13 ms sample there). A replace of a large subject that outgrows it
// takes its block from the rate of its first 64th: what it moves is that 64th's answer.
fn test_a_large_growing_replace_moves_little() {
	line := 'acggtaaNtcaBYgtSacgtacgtaaggttaNacgtBYacgtacgatcgatcgatcgtaS\n'
	s := line.repeat(8 * 1024 * 1024 / line.len)
	want := s.replace_each(['aN', '<2>', 'aS', '<2>', 'at', '<2>', 'BY', '<2>'])
	before := g_re_out_moved
	took0 := g_re_out_bytes
	got := rrg_replace(rrg_re('a[NSt]|BY'), s, '<2>')
	moved := g_re_out_moved - before
	took := g_re_out_bytes - took0
	assert got == want
	assert moved < u64(want.len) / 16, 'a replace that grows ${s.len} bytes to ${want.len} moved ${moved} bytes'
	// the blocks it takes are about its answer, not a block of the subject's length beside it
	// (box-p 12-01, cell nz3C: moving early from a block of the subject's length took 2.1x the
	// answer and left regex-redux's peak where it was — on 312-327 MB, off 318-321)
	assert took < u64(want.len) + u64(want.len) / 4, 'a replace that grows ${s.len} bytes to ${want.len} took ${took} bytes of blocks'
	// a large replace that shrinks its subject moves only its first 64th's answer and takes
	// about its answer
	before2 := g_re_out_moved
	took2 := g_re_out_bytes
	less := rrg_replace(rrg_re('BY'), s, 'b')
	assert less == s.replace('BY', 'b')
	assert g_re_out_moved - before2 < u64(s.len) / 32
	assert g_re_out_bytes - took2 < u64(less.len) + u64(less.len) / 4
}
