module cx

// program_token_cap_small_test.v — cx-private#2052: a small source's token
// array starts near its token count.
// tokenize sized the array from the source only at 4 KB and above
// (cx-core-data#71); below it the array started at 64 tokens — 3,080 bytes —
// whatever the source held. A module's [?const]s are each parsed from their
// own few bytes when the module loads: a built fasta (cx-stdlib/strings and
// env) made twelve such arrays at its start, 36,960 bytes for a few dozen
// tokens, and the collector does not run before a small program's first
// output — more than two 16 KB pages of a program whose whole peak is graded
// against Go's (fasta 25M peak 1.08 of Go, bar 1.05).

// the spare tokens a small source's array may start with
fn ptc_spare(n int) int {
	return n / 4 + 8
}

fn test_a_small_source_starts_its_token_array_near_its_token_count() {
	for src in ['[?const pi 3.14159]', "'a'", '[\$count \$xs]', '[?let [= \$a 1] [+ \$a 2]]', 'true',
		'[?const sep ", "]', '[?const limits {lo=1, hi=10}]'] {
		toks := tokenize(src) or { panic('${src}: ${err}') }
		assert toks.len >= 2 && toks.last().kind == .eof, '${src}: its tokens and the end'
		assert toks.cap <= toks.len + ptc_spare(toks.len), '`${src}`: ${toks.len} tokens in an array of ${toks.cap} — a small source starts its array near its token count'
	}
}

fn test_a_small_source_of_many_tokens_reads_as_before() {
	// 3,600 bytes, 1,801 tokens: under the 4 KB line, far over 64 tokens
	mut src := '['
	for src.len < 3599 {
		src += 'a '
	}
	src += ']'
	toks := tokenize(src) or { panic(err) }
	assert toks.len == 1802, 'the bracket pair, 1,799 words and the end (${toks.len})'
	assert toks[1].text == 'a' && toks[toks.len - 2].kind == .rbrack
	assert toks.cap <= toks.len + ptc_spare(toks.len), '${toks.len} tokens in an array of ${toks.cap}: the array was sized once'
	// punctuation inside a run is under-counted: the array grows, the tokens are the same
	dotted := '[\$f \$a.b.c.d.e.f.g.h \$x@y \$m.k1.k2.k3.k4]'
	dt := tokenize(dotted) or { panic(err) }
	assert dt.last().kind == .eof && dt.len > 6
	// a large source is sized by the same scan, as before
	big := src.repeat(3)
	bt := tokenize(big) or { panic(err) }
	assert bt.len == 3 * 1801 + 1
	assert bt.cap == program_token_cap_estimate(big)
}
