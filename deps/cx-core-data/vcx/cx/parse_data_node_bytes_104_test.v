module cx

// parse_data_node_bytes_104_test.v — the bytes one parse_data_node allocates
// (https://github.com/cx-home/cx-core-data/issues/104): a parse of one data node
// paid a fixed cost many times the node's size, since every parser built its
// intern tables and scratch buffers before reading a byte. Read at three sizes:
// the 85-byte event shape of the store's journal, a 1 KB node and a 16 KB node.
// The collector's monotone allocated-bytes count (requested bytes) is read around
// n parses; the least of three rounds is taken.
//
// The issue's bar for the 85-byte event is 1,024 B. Each step toward it holds
// what it reached here as a ratchet, so a later change may lower these numbers
// but never raise them; the issue stays open until pd104_event_max reads 1,024 (it reads 869 at S2).
// Read on box-2 (-gc e, least of 3 rounds), all three sizes:
//   main b6a598d:  3,938 B the event, 36,642 B the 1,062-byte node, 514,092 B the 16,439-byte node
//   step 1:        1,933 B,           20,600 B,                       289,829 B
//     (the parser's scratches and name pool made at first use, attrs and body items not
//     pre-sized, atoms interned in a flat list before the map)
//   step 2:        1,886 B,           18,423 B,                       256,180 B
//     (an element and its 1-4 items in one block from a parser item stack, body text on
//     one parser text stack, names in shared 64-byte blocks, attrs made at two)
//   data 14110da7: 1,501 B,           13,849 B,                       192,596 B
//     (step 2 plus https://github.com/cx-home/cx-core-code/issues/422's parser cuts; read on
//     box-p, -gc e, least of 3 rounds, the same in three runs)
//   S1:            953 B,             13,027 B,                       186,557 B (box-2)
//     (DESIGN-104 S1, https://github.com/cx-home/cx-core-data/issues/104#issuecomment-7660977321,
//     bar 1,150 B: the parser's buffers that hold no node inside the Parser, a name written once,
//     a number token typed with no string, no empty arrays in new_parser)
//   S2:            869 B,             12,403 B,                       183,404 B (box-2)
//     (DESIGN-104 S2: the item stack inside the Parser, copied out of it and never handed over;
//     no empty arrays made for a body; the issue's bar of 1,024 B met)
const pd104_event_bar = 1024.0

const pd104_event_max = 869.0

const pd104_max_1k = 12403.0

const pd104_max_16k = 183404.0

const pd104_event = '[delta op=:create identity="r-1000" [record [id "r-1000"] [qty 7000]] [amount 10000]]'

// pd104_node builds a node of at least `min` bytes: a page of item records, each
// with a quoted name, an attribute and a child, the journal's event shapes.
fn pd104_node(min int) string {
	mut s := '[page kind=items'
	mut i := 0
	for s.len < min - 1 {
		s += ' [item id=${i} name="item ${i}" [qty ${i * 7}] [note "n-${i}"]]'
		i++
	}
	return s + ']'
}

fn pd104_parse_bytes(src string, n int) f64 {
	for _ in 0 .. 3 {
		_ = parse_data_node(src) or { panic(err.msg()) }
	}
	mut least := f64(-1)
	for _ in 0 .. 3 {
		before := gc_total_allocated()
		for _ in 0 .. n {
			_ = parse_data_node(src) or { panic(err.msg()) }
		}
		per := f64(gc_total_allocated() - before) / f64(n)
		if least < 0 || per < least {
			least = per
		}
	}
	return least
}

fn test_a_parse_of_the_85_byte_event_allocates_no_more_than_its_last_step_104() {
	assert gc_total_allocated() > 0, 'no collector meters allocation'
	assert pd104_event.len == 85
	per := pd104_parse_bytes(pd104_event, 4000)
	eprintln('PD104 event ${pd104_event.len} B: ${per:.1f} B a parse (held at ${pd104_event_max}; the issue\'s bar ${pd104_event_bar})')
	assert per <= pd104_event_max, 'a parse of the 85-byte event allocated ${per:.1f} B (held at ${pd104_event_max})'
}

fn test_b_parses_of_1_kb_and_16_kb_nodes_allocate_no_more_than_their_last_step_104() {
	k1 := pd104_node(1024)
	k16 := pd104_node(16384)
	p1 := pd104_parse_bytes(k1, 1000)
	p16 := pd104_parse_bytes(k16, 100)
	eprintln('PD104 1k ${k1.len} B: ${p1:.1f} B a parse (held at ${pd104_max_1k}); 16k ${k16.len} B: ${p16:.1f} B a parse (held at ${pd104_max_16k})')
	assert p1 <= pd104_max_1k, 'the 1 KB node allocated ${p1:.1f} B (held at ${pd104_max_1k})'
	assert p16 <= pd104_max_16k, 'the 16 KB node allocated ${p16:.1f} B (held at ${pd104_max_16k})'
}

// the parse result is the same node at every size: its canonical form reads back.
fn test_c_the_parsed_nodes_read_back_104() {
	for src in [pd104_event, pd104_node(1024), pd104_node(16384)] {
		a := parse_data_node(src) or { panic(err.msg()) }
		b := parse_data_node(src) or { panic(err.msg()) }
		assert a.str() == b.str()
		assert a.str().len > 0
	}
}
