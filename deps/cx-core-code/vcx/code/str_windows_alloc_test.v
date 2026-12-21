module code

import cx

// str_windows_alloc_test.v — cx-home/cx-core-code#177: strings:windows of one
// code point over an ASCII string pulls each window as the one shared string of
// its byte (ascii_one_strs, as split '' gives its letters). It copied each
// one-byte window into a fresh string: at k-nucleotide's official size the
// 1-mer frequency table pulled 125 million of them.

fn windows_iter(s string, k int) cx.IteratorNode {
	return cx.IteratorNode{
		source_kind: .iter_host_pull
		source_args: [cx.mk_string(host_pull_str_windows), cx.mk_string(s), cx.mk_int(i64(k))]
	}
}

fn pull_all(s string, k int) []string {
	mut it := windows_iter(s, k)
	mut out := []string{}
	for {
		w := host_pull_next(mut it) or { break }
		out << w.scalar_value().string_value()
	}
	return out
}

fn test_windows_answer_as_before() {
	for s in ['', 'A', 'ACGT', 'GGTATTTTAATT', 'abc def'] {
		for k in [1, 2, 3] {
			mut want := []string{}
			for i := 0; i + k <= s.len; i++ {
				want << s[i..i + k]
			}
			assert pull_all(s, k) == want, 'windows(${s}, ${k})'
		}
	}
}

fn test_one_letter_windows_allocate_nothing_per_window() {
	text := 'ACGTTGCA'.repeat(125_000)
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	mut it := windows_iter(text, 1)
	mut n := 0
	for {
		w := host_pull_next(mut it) or { break }
		n += w.scalar_value().string_value().len
	}
	after := gc_heap_usage().bytes_since_gc
	assert n == 1_000_000
	// a fresh one-byte string per window was about 16 bytes each
	assert gc_cycles() == c0, 'pulling one-letter windows ran a collection'
	assert after - before < 64 * 1024, 'one-letter windows allocated ${after - before} bytes'
}

// cx-home/cx-examples#249: a window of two letters or more over an ASCII
// string is a view of the string's own bytes — k-nucleotide's five reports of
// k = 2..18 each pulled 125 million k-byte copies at the official size
fn test_longer_windows_allocate_nothing_per_window() {
	text := 'ACGTTGCA'.repeat(125_000)
	for k in [2, 4, 12, 18] {
		gc_collect()
		c0 := gc_cycles()
		before := gc_heap_usage().bytes_since_gc
		mut it := windows_iter(text, k)
		mut n := 0
		mut last := ''
		for {
			w := host_pull_next(mut it) or { break }
			last = w.scalar_value().string_value()
			n++
		}
		after := gc_heap_usage().bytes_since_gc
		assert n == 1_000_000 - k + 1
		assert last == text[text.len - k..], 'k=${k}: the last window ${last}'
		// a fresh copy per window was 16-32 bytes each
		assert gc_cycles() == c0, 'k=${k}: pulling the windows ran a collection'
		assert after - before < 64 * 1024, 'k=${k}: windows allocated ${after - before} bytes'
	}
}

fn test_a_held_window_reads_its_letters_after_its_string_is_dropped() {
	mut held := []string{}
	for r in 0 .. 4 {
		text := 'GGTATTTTAATTTATAGT'.repeat(1000) + r.str()
		mut it := windows_iter(text, 18)
		w := host_pull_next(mut it) or { panic('no window') }
		held << w.scalar_value().string_value()
	}
	gc_collect()
	_ := 'XXXXXXXXXXXXXXXXXX'.repeat(100_000)
	gc_collect()
	for h in held {
		assert h == 'GGTATTTTAATTTATAGT', 'a held window read ${h}'
		assert h.clone() == h
		assert h.len == 18
	}
}
