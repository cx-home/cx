module code

import cx
import math

// An emit writes into 64 KB pieces and copies them once into a result of the
// exact size (https://github.com/cx-home/cx-core-code/issues/466). One builder
// that doubled from 1 KB allocated 2 MB for a 1 MB document, half of it outgrown,
// beside the parse's own garbage, so the peak of a program that parses and then
// emits moved by a megabyte with where the last collection of the parse fell.

fn doc_466(n int) cx.Node {
	return json_do_parse(text_466(n), json_no_parse_opts)
}

fn text_466(n int) string {
	mut s := []string{cap: n}
	for i in 0 .. n {
		s << '{"id":${i},"name":"item \\"${i}\\" of the list, é"}'
	}
	return '[' + s.join(',') + ']'
}

fn emit_466(v cx.Node) string {
	return jstr(json_emit_with(v, 0, true, false, 'null'))
}

fn jstr(n cx.Node) string {
	return json_arg_str(n) or { panic('not a string') }
}

// Every size around the piece boundaries writes the same text, twice: the second
// emit reads the pieces the first one left.
fn test_an_emit_over_several_pieces_writes_the_same_text() {
	for n in [0, 1, 1000, 1280, 1281, 1282, 1283, 1400, 2600, 5000, 20_000] {
		v := doc_466(n)
		want := text_466(n)
		for _ in 0 .. 2 {
			got := emit_466(v)
			assert got.len == want.len, 'n=${n}'
			assert got == want, 'n=${n}'
		}
	}
	big := jnode_str('x'.repeat(300_000))
	got := emit_466(json_arr([big, jnode_str('a'), big, jnode_str('b')]))
	assert got == '["' + 'x'.repeat(300_000) + '","a","' + 'x'.repeat(300_000) + '","b"]'
	assert emit_466(doc_466(3)) == text_466(3)
}

// The first large emit of a thread allocates its pieces and its result, no more:
// at most 2.3 bytes a byte written (the doubling builder took 3.02 on this text).
fn test_the_first_large_emit_allocates_its_pieces_and_its_result() {
	v := doc_466(20_000)
	json_emit_buf_my_stripe = 0 // a stripe no emit has used
	unsafe {
		for k in 0 .. json_emit_buf_stripes {
			json_emit_buf_tab[k].n = 0
		}
	}
	before := gc_total_allocated()
	out := emit_466(v)
	took := gc_total_allocated() - before
	ratio := math.round_sig(f64(took) / f64(out.len), 2)
	println('466 read: the first emit of ${out.len} bytes allocated ${took} (${ratio} a byte)')
	assert ratio <= 2.3
}
