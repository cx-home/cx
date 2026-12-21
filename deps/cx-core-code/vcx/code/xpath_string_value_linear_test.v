module code

// xpath_string_value_linear_test.v — https://github.com/cx-home/cx-core-code/issues/408:
// [$string $e] cost time quadratic in the element's child count (133 us at 200
// children, 46 ms at 3,200 on core 04776a73b): xpath_string_value built the answer
// with one `out +=` a child, each a fresh string holding a copy of the whole prefix.
//   a — bar (operator's answer (b), 12-11): one cold call on a fresh page; the time
//       per answer byte at 3,200 children is at most 1.25x the time per answer byte
//       at 200 children ("linear in the length of its answer"), and 200 children
//       cost at most 30 us (best of 7 fresh pages a size, each page read once). The
//       16x whole-call ratio is no longer the bar: an exactly linear cost reads 16x here.
//   b — the answer is unchanged: the page's string value equals its rows' string
//       values joined, and each child kind keeps its own rule (a nested sequence
//       wrapper reads its first item, an attribute-shaped child its scalar, a
//       secret the redaction marker, a non-string scalar its lexical form, text
//       and raw text their value)
//   c — the answer is the call's one big allocation: a call on a 3,200-row page
//       allocates at most 1.25x the answer's length (core main b1374e0c3: 3.8x — the
//       builder's estimate, its doubling regrow and str()'s copy; on the issue's
//       program those bytes paid for the collections that read 3,200 children at
//       27x 200 children with the collector on and 12.8x with it off)
//   d — threads: four threads reading string values at once (one holds the scratch,
//       the others build their own) each get the answer a lone call gets
import cx
import time

fn xsv_page(rows int, salt int) cx.Node {
	mut items := []cx.Node{cap: rows}
	for i in 0 .. rows {
		items << cx.mk_element(cx.Element{
			name:  'row'
			items: [
				cx.mk_element(cx.Element{
					name:  'id'
					items: [cx.mk_string('o-${salt:03}-${i:05}')]
				}),
				cx.mk_element(cx.Element{
					name:  'at'
					items: [cx.mk_string('2026-09-13T09:00:00Z')]
				}),
			]
		})
	}
	return cx.mk_element(cx.Element{
		name:  'pg'
		items: items
	})
}

// xsv_cold_ns — best of `pages` fresh pages, one xpath_string_value call each (ns;
// every row's id has the same width, so 3,200 rows' answer is exactly 16x 200 rows')
fn xsv_cold_ns(rows int, pages int, salt int) (i64, int) {
	mut best := i64(-1)
	mut n := 0
	for p in 0 .. pages {
		page := xsv_page(rows, salt * 100 + p)
		// bring the core to its working clock first: on a quiet box a lone call of
		// tens of us starts on an idle core and reads up to 2x slow (box-p 12-10:
		// the same build read 15 us at load 3.5 and 36 us at load 2)
		spin := time.sys_mono_now()
		for time.sys_mono_now() - spin < 20_000_000 {}
		t0 := time.sys_mono_now()
		s := xpath_string_value(page)
		d := i64(time.sys_mono_now() - t0)
		n = s.len
		if best < 0 || d < best {
			best = d
		}
	}
	return best, n
}

fn test_a_string_value_is_linear_in_the_child_count() {
	xsv_cold_ns(200, 2, 1) // warm the code path once
	small, small_len := xsv_cold_ns(200, 7, 2)
	big, big_len := xsv_cold_ns(3200, 7, 3)
	floor_small := if small < 1 { i64(1) } else { small }
	ratio := f64(big) / f64(floor_small)
	per_byte := (f64(big) / f64(big_len)) / (f64(floor_small) / f64(small_len))
	green := per_byte <= 1.25 && small <= 30_000
	eprintln('XSV ROW a ${if green { 'GREEN' } else { 'RED' }} 200 children ${f64(small) / 1000.0:.2f} us (len ${small_len}, bar <= 30), 3200 children ${f64(big) / 1000.0:.2f} us (len ${big_len}), whole call ${ratio:.2f}x, per answer byte ${per_byte:.3f}x (bar <= 1.25)')
	assert green
}

fn test_b_string_value_answer_unchanged() {
	page := xsv_page(50, 9)
	mut want := ''
	for r in page.element().items {
		want += xpath_string_value(r)
	}
	assert xpath_string_value(page) == want
	assert want.starts_with('o-009-000002026-09-13T09:00:00Zo-009-00001')

	seq := cx.mk_element(cx.Element{
		name:  seq_marker_name
		items: [cx.mk_text('first'), cx.mk_text('second')]
	})
	attr_like := cx.mk_element(cx.Element{
		name:  'n'
		items: [cx.mk_int(42)]
	})
	secret := cx.mk_element(cx.Element{
		name:  secret_marker_name
		items: [cx.mk_string('hunter2')]
	})
	mixed := cx.mk_element(cx.Element{
		name:  'm'
		items: [
			cx.mk_text('t;'),
			cx.mk_int(7),
			cx.mk_bool(true),
			cx.mk_string(';s;'),
			seq,
			attr_like,
			secret,
			cx.mk_element(cx.Element{
				name:  'deep'
				items: [cx.mk_text('a'),
					cx.mk_element(cx.Element{
						name:  'deeper'
						items: [cx.mk_text('b'), cx.mk_float(1.5)]
					})]
			}),
		]
	})
	got := xpath_string_value(mixed)
	mut parts := ''
	for c in mixed.element().items {
		parts += xpath_string_value(c)
	}
	assert got == parts
	assert got.contains('first')
	assert !got.contains('second')
	assert got.contains('42')
	assert got.contains(redaction_marker)
	assert !got.contains('hunter2')
	assert got.starts_with('t;7')
	eprintln('XSV ROW b GREEN ${got}')
}

fn test_c_a_string_value_allocates_about_its_answer() {
	// one-time allocations: the code path's, and the scratch builder grown to a big page
	xpath_string_value(xsv_page(3200, 8))
	for rows in [200, 3200] {
		page := xsv_page(rows, 7)
		a0 := gc_thread_allocated()
		s := xpath_string_value(page)
		alloc := gc_thread_allocated() - a0
		if a0 == 0 && alloc == 0 {
			eprintln('XSV ROW c SKIP (no collector counter)')
			return
		}
		x := f64(alloc) / f64(s.len)
		green := alloc <= u64(s.len) * 5 / 4 + 256
		eprintln('XSV ROW c ${if green { 'GREEN' } else { 'RED' }} ${rows} children: ${alloc} bytes for a ${s.len}-byte answer (${x:.2f}x, bar <= 1.25x)')
		assert green
	}
}

fn xsv_reader(page cx.Node, want string, n int) bool {
	for _ in 0 .. n {
		if xpath_string_value(page) != want {
			return false
		}
	}
	return true
}

fn test_d_string_values_on_four_threads_at_once() {
	mut pages := []cx.Node{}
	mut wants := []string{}
	for t in 0 .. 4 {
		p := xsv_page(300 + 100 * t, 40 + t)
		mut w := ''
		for r in p.element().items {
			w += xpath_string_value(r)
		}
		pages << p
		wants << w
	}
	mut ths := []thread bool{}
	for t in 0 .. 4 {
		ths << spawn xsv_reader(pages[t], wants[t], 400)
	}
	oks := ths.wait()
	eprintln('XSV ROW d ${if oks.all(it) { 'GREEN' } else { 'RED' }} four threads x 400 reads: ${oks}')
	assert oks.all(it)
}
