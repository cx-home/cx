module cx

// The emit of a conversion starts on a clean stack
// (https://github.com/cx-home/cx-core-code/issues/464). convert_by_name builds
// the whole source tree in one callee and emits it in the next, whose frames
// land on the same addresses. A frame slot the emit never writes keeps the
// parse's pointer, and the conservative collector marks what it reaches: one of
// five profile-guided builds of one tree kept 7 MB of a 19 MB JSON document's
// parse through its emit (6.9 MB more peak memory, 3 % more instructions).

const stale_word_464 = u64(0x5ca1ab1e0464c0de)

// the words of the parse's frame still readable below the emit's frame; -1 = the
// emit did not run
const stale_seen_464 = &StaleSeen464{}

struct StaleSeen464 {
mut:
	words int = -1
}

@[noinline]
fn stale_parse_464(src string) !ParseResult {
	mut buf := [512]u64{init: stale_word_464}
	mut n := 0
	for w in buf {
		if w == stale_word_464 {
			n++
		}
	}
	assert n == 512
	return ParseResult{
		single: Document{}
	}
}

@[noinline]
fn stale_emit_464(r ParseResult, lossless bool) !string {
	mut here := u64(0)
	mut n := 0
	unsafe {
		p := &u64(&here)
		for i in 1 .. 1024 {
			if *(p - i) == stale_word_464 {
				n++
			}
		}
		mut seen := &StaleSeen464(stale_seen_464)
		seen.words = n
	}
	return 'emitted'
}

fn test_the_emit_of_a_conversion_starts_on_a_clean_stack() {
	register_codec(Codec{
		name:  'stale464'
		parse: stale_parse_464
		emit:  stale_emit_464
	})
	assert convert_by_name('x', 'stale464', 'stale464', false)! == 'emitted'
	println('464 read: ${stale_seen_464.words} of the parse\'s 512 stack words readable under the emit')
	assert stale_seen_464.words == 0
}
