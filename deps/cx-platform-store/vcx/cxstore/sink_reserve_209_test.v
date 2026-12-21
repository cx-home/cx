module cxstore

// https://github.com/cx-home/cx-platform-store/issues/209: a store's ObjectSink lives across
// puts until a flush releases it. A put of a large child list reserves the list's length
// (ObjectSink.reserve), and when most of those children are already in the sink only a few
// are added. Sized exactly, each such reserve copied the whole sink again, so the cost of a
// put grew with everything staged before it. Here 48 reserves of 250 each add 10 new objects
// to a sink of 12,000 that its own reserve sized: at most 2 of them may move the sink's runs,
// and the 48 together may allocate at most 4 MiB (a copy of the sink's runs is ~0.9 MB).

fn sr209_payload(i int) []u8 {
	return 'sr209-object-${i}'.bytes()
}

fn sr209_round(mut s ObjectSink, next int) int {
	s.reserve(250)
	for j in 0 .. 10 {
		s.put(sr209_payload(next + j))
	}
	return next + 10
}

fn test_a_sink_reserve_of_mostly_present_children_does_not_copy_the_sink_each_put_209() {
	mut s := ObjectSink{}
	s.reserve(12000)
	for i in 0 .. 12000 {
		s.put(sr209_payload(i))
	}
	mut next := 12000
	mut moves := 0
	a0 := gc_thread_allocated()
	for _ in 0 .. 48 {
		at := s.names.data
		next = sr209_round(mut s, next)
		if s.names.data != at {
			moves++
		}
	}
	used := gc_thread_allocated() - a0
	eprintln('  sr209: 48 reserves of 250 (10 new each) on a 12,000-object sink: ${moves} moved the names, ${used} B allocated')
	assert s.len() == 12480
	assert moves <= 2, '${moves} of 48 reserves moved the sink\'s names: a reserve copies the sink each put'
	assert used <= u64(4 * 1024 * 1024), 'the 48 reserves allocated ${used} B (bound 4 MiB): a reserve copies the sink each put'
}
