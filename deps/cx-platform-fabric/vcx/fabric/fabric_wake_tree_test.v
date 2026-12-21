module fabric

// cx-platform-fabric#11 (fan-out to 100 subscribers, p50 0.49 / p99 1.30 ms
// against NATS core's 0.51 / 0.58, box-p r9x): one emit woke each parked
// subscriber writer in turn from the publisher's thread — a hundred
// pthread_cond_signal calls, ~5 us each, the last subscriber woken ~0.5 ms
// after the first. The wakes fan out as a tree: the poster posts
// fs_wake_fan writers itself and hands each of them a share of the rest
// (FsConn.wake_next), which that writer posts the same way when it wakes
// (fs_hand_on_wakes), before its own write. A writer that has ended
// (oq_gone) is handed nothing: its share is posted at once.

fn wt_conns(n int) []&FsConn {
	mut out := []&FsConn{}
	for i in 0 .. n {
		out << &FsConn{
			id:   i + 1
			open: true
		}
	}
	return out
}

fn wt_woken(mut cs []&FsConn) []int {
	mut out := []int{}
	for mut c in cs {
		if c.oq_sem.try_wait() {
			out << c.id
		}
	}
	return out
}

fn test_a_few_wakes_are_posted_by_the_poster() {
	mut cs := wt_conns(fs_wake_fan)
	mut w := cs.clone()
	fs_post_wakes(mut w)
	assert wt_woken(mut cs).len == fs_wake_fan
	for c in cs {
		assert c.wake_next.len == 0
	}
}

fn test_many_wakes_fan_out_as_a_tree_and_each_writer_is_woken_once() {
	n := 100
	mut cs := wt_conns(n)
	mut w := cs.clone()
	fs_post_wakes(mut w)
	heads := wt_woken(mut cs)
	assert heads.len == fs_wake_fan, 'the poster posts fs_wake_fan writers itself: ${heads}'
	mut handed := 0
	for c in cs {
		handed += c.wake_next.len
	}
	assert handed == n - fs_wake_fan, 'the rest are handed to the heads: ${handed}'
	// each woken writer hands its share on, level by level, until every
	// writer is woken
	mut woken := heads.clone()
	mut level := heads.clone()
	mut depth := 0
	for level.len > 0 {
		depth++
		for id in level {
			mut c := cs[id - 1]
			fs_hand_on_wakes(mut c)
		}
		level = wt_woken(mut cs)
		woken << level
	}
	woken.sort()
	assert woken == []int{len: n, init: index + 1}, 'every writer is woken once'
	assert depth <= 4, 'the tree is shallow: ${depth} levels for ${n}'
}

fn test_a_writer_that_has_ended_is_handed_nothing() {
	mut cs := wt_conns(20)
	cs[0].oq_gone = true
	mut w := cs.clone()
	fs_post_wakes(mut w)
	assert cs[0].wake_next.len == 0, 'an ended writer would never hand its share on'
	woken := wt_woken(mut cs)
	assert woken.len > fs_wake_fan, 'the ended head\'s share is posted at once: ${woken}'
	for id in woken {
		if id > 1 {
			mut c := cs[id - 1]
			fs_hand_on_wakes(mut c)
		}
	}
	assert wt_woken(mut cs).len + woken.len == 20
}
