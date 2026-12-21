module cx

// parse_long_run_budget_test.v — https://github.com/cx-home/cx-platform-fabric/issues/33 (DESIGN-33
// slice A, https://github.com/cx-home/cx-platform-fabric/issues/33#issuecomment-7801578866): a lone
// 1 KB text run, the body of every 1 KB event the fabric carries, was read about thirteen times by
// the data reader — the UTF-8 check, two body pre-scans, the postfix-type scan, the run's end, the
// cursor's line and column a byte at a time, the byte-order-mark check, and auto-typing twice (the
// byte face, then the string face, which had no early exit for a run that starts with a letter: an
// underscore strip and three `contains`) — beside two copies (onto the text stack, then the run's
// string). The reads are data_run_visits, the copies data_run_copies (lexical.v), both counted in a
// `v test` build only. A cost "a byte" here is the slope: the count for a 2 KB run less the count
// for a 1 KB run, over 1,024 — the element's head and the parse's constant cancel.

struct RunCost {
	visits f64
	copies f64
}

// run_cost answers the meters for one parse of `src` (after one warm parse)
fn run_cost(src string) RunCost {
	_ := parse(src) or { panic(err) }
	data_run_visits = 0
	data_run_copies = 0
	_ := parse(src) or { panic(err) }
	return RunCost{f64(data_run_visits), f64(data_run_copies)}
}

// slope answers the meters a byte of the run `mk(n)` carries: (cost at 2,048 - cost at 1,024) / 1,024
fn slope(label string, mk fn (int) string) RunCost {
	a := run_cost(mk(1024))
	b := run_cost(mk(2048))
	s := RunCost{(b.visits - a.visits) / 1024.0, (b.copies - a.copies) / 1024.0}
	println('PF33-VISITS ${label}: ${s.visits:.2f} reads and ${s.copies:.2f} copies a byte (1 KB parse: ${a.visits:.0f} reads, ${a.copies:.0f} copied bytes)')
	return s
}

fn long_run_x(n int) string {
	return 'x'.repeat(n)
}

fn lone_run_src(n int) string {
	return '[order k=17 ${long_run_x(n)}]'
}

// pf33_entry_text is an entry of the shape the fabric's pump pushes: nine head attributes, then the
// event (fabric 32's s4/s6 cells published `[order k='<n>' <payload>]`).
fn pf33_entry_text(n int) string {
	return "[entry seq=17 stream=sbig at=2026-12-17T07:40:00.123Z hash=9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60 prev=0c9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f6 tenant=tenant-17 by='did:key:z6MktwupdmLXVVqTzCw4i46r4uGyosGXRnR3XjN4Zq7oMMsw' kind=:publish attempts=0 [event [order k='17' ${long_run_x(n)}]]]"
}

// The fabric's 1 KB event body: `[order k=17 <1,024 x>]` is read at most 3 times a byte and copied
// at most twice.
fn test_a_lone_1_kb_run_is_read_at_most_3_times_a_byte() {
	s := slope('lone run', lone_run_src)
	assert s.visits <= 3.0, 'a lone run was read ${s.visits:.2f} times a byte (bar 3)'
	assert s.copies <= 2.0, 'a lone run was copied ${s.copies:.2f} times a byte (2 today)'
	// and it reads as it did: the element, its attribute, one text of the run
	doc := parse(lone_run_src(1024)) or { panic(err) }
	e := doc.elements[0].element()
	assert e.name == 'order'
	assert e.attrs.len == 1
	assert e.items.len == 1
	assert e.items[0].text_node().value == long_run_x(1024)
}

// The same run inside the fabric's pushed entry, the text the drain parses a row.
fn test_the_run_in_the_pushed_entry_is_read_at_most_3_times_a_byte() {
	s := slope('entry', pf33_entry_text)
	assert s.visits <= 3.0, 'the run in the pushed entry was read ${s.visits:.2f} times a byte (bar 3)'
	assert s.copies <= 2.0, 'the run in the pushed entry was copied ${s.copies:.2f} times a byte (2 today)'
}

// The design's other two shapes, counted and printed (DESIGN-33's first step): a body of words and a
// quoted attribute.
fn test_a_body_of_words_and_a_quoted_attribute_are_counted() {
	w := slope('words', fn (n int) string {
		return '[order k=17 ${'word '.repeat(n / 5)}w]'
	})
	q := slope('quoted attribute', fn (n int) string {
		return "[order k=17 v='${long_run_x(n)}']"
	})
	assert w.visits > 0.0 && q.visits > 0.0
}

// A 16 B run: its whole parse is counted and printed beside the slope (its time is held within 5 %
// of base by the timing read, not here).
fn test_a_16_b_run_is_counted() {
	c := run_cost(lone_run_src(16))
	e := run_cost(pf33_entry_text(16))
	println('PF33-VISITS 16 B: run ${c.visits:.0f} reads ${c.copies:.0f} copied; entry ${e.visits:.0f} reads ${e.copies:.0f} copied')
	assert c.visits > 0.0 && e.visits > 0.0
}
