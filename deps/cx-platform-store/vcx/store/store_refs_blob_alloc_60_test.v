module store

// cx-platform-store#60 (store-put12, 11-25): every put flushes, and the flush
// built its refs text twice: lines.join('\n') made one string and + '\n' copied
// it into a second. A put's two records are ~0.24 KB a copy. The text is built
// once, at its final length.

fn rb_lines(i int) []string {
	h := 'sha2-256:' + '0'.repeat(60) + '${1000 + i}'
	return ['D\t${h}\t${h[9..]}', 'A\t${h[9..]}\t${h}']
}

fn test_a_flush_builds_its_refs_text_once() {
	k := 2000
	mut puts := [][]string{cap: k}
	for i in 0 .. k {
		puts << rb_lines(i)
	}
	mut text := u64(0)
	mut spent := u64(0)
	for i in 0 .. k {
		ls := puts[i]
		a0 := gc_total_allocated()
		b := store_refs_blob(ls)
		a1 := gc_total_allocated()
		spent += a1 - a0
		assert b == ls[0] + '\n' + ls[1] + '\n'
		text += u64(b.len)
	}
	per := spent / u64(k)
	n := text / u64(k)
	// before: the joined text and its copy with the last newline (2 x ~260 B);
	// one allocation of the final text (plus its terminator) is the floor
	assert per <= n + 32, 'store_refs_blob of a put\'s two records allocated ${per} B for ${n} B of text'
	assert store_refs_blob([]string{}) == '\n'
}
