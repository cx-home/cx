module store

import os
import rand

// cx-private#2037 LEVERS P16X C5SF (design-private2037o's 16:02 ruling): a
// stream's first touch asks alias_maybe whether any level may hold its head
// alias; it probed every level's own alias filter and never the stack filter,
// and with P8X the covered levels' filters are unpinned — two cache blocks a
// level (READ 3 all4: 93 of 100 cache fetches an append). With C5SF it asks
// the stack filter first, as alias_lookup does. Red before: 160 covered
// levels, an absent name probed every level's filter (162 an ask).

fn c5sf_addr(i int) string {
	return 'sha2-256:' + '${u64(i) * 0x9e3779b97f4a7c15:016x}'.repeat(4)
}

fn c5sf_level(seed int, n int) &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	for i in 0 .. n {
		k := seed * 1_000_000 + i
		docs << ColdDoc{
			key:  c5sf_addr(k)
			root: []u8{len: 32, init: u8(k)}
		}
		if i % 3 == 0 {
			als << ColdAlias{
				name:  'a/${k}'
				value: c5sf_addr(k)
			}
		}
	}
	img := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{}, docs.len,
		als.len)
	return cold_refs_mem(img, 'c5sf-${seed}') or { panic(err) }
}

// `n` capped levels and two small ones above the cap
fn c5sf_stack(cap int, n int) &ColdStack {
	mut levels := []&ColdRefs{}
	mut names := []string{}
	mut sums := []string{}
	for l in 0 .. n + 2 {
		sz := if l < n { cap / 2 + (l % 5) } else { 30 }
		levels << c5sf_level(l, sz)
		names << 'c5sf-${l}'
		sums << '${l}'
	}
	return cold_stack_of(levels, names, sums)
}

struct C5sfRead {
	present_probes f64 // level filters probed an ask of a held name
	absent_probes  f64 // … of a name no level holds
	absent_maybe   f64 // share of absent names answered maybe
}

fn (r C5sfRead) str() string {
	return 'probes an ask: present ${r.present_probes:.2f} absent ${r.absent_probes:.2f}; absent answered maybe ${100.0 * r.absent_maybe:.1f} %'
}

fn c5sf_read(s &ColdStack, nl int) C5sfRead {
	mut rng := rand.new_default()
	rng.seed([u32(2037), 16])
	n := 2000
	_, p0 := amaybe_counts()
	for _ in 0 .. n {
		l := rng.intn(nl + 2) or { 0 }
		// held: the capped levels hold i < 128, the two above the cover
		// i < 30 (an i past a level's size is a name no level holds — the
		// filter rightly rules it out; cx-private#2037 L1-D)
		i := 3 * (rng.intn(if l < nl { 40 } else { 10 }) or { 0 })
		// a held name is never ruled out
		assert s.alias_maybe('a/${l * 1_000_000 + i}'), 'held name a/${l * 1_000_000 + i} ruled out'
	}
	_, p1 := amaybe_counts()
	mut maybe := 0
	for k in 0 .. n {
		if s.alias_maybe('a/none/${k}') {
			maybe++
		}
	}
	_, p2 := amaybe_counts()
	return C5sfRead{
		present_probes: f64(p1 - p0) / f64(n)
		absent_probes:  f64(p2 - p1) / f64(n)
		absent_maybe:   f64(maybe) / f64(n)
	}
}

fn test_a_first_touch_asks_the_stack_filter_before_any_level_filter_2037() {
	os.setenv('CX_2037_SFPREC', '1', true)
	defer {
		os.setenv('CX_2037_SFPREC', '0', true)
	}
	kidx_count_on(true)
	defer {
		kidx_count_on(false)
	}
	cap := 256
	nl := 160
	mut s := c5sf_stack(cap, nl)
	defer {
		s.close()
	}
	s.sfilt_cover(cap)
	assert s.sfilt_covered() == nl
	old := cold_c5sf_set(false)
	defer {
		cold_c5sf_set(old)
	}
	off := c5sf_read(s, nl)
	eprintln('C5SF off (${nl} covered levels): ${off}')
	cold_c5sf_set(true)
	on := c5sf_read(s, nl)
	eprintln('C5SF on: ${on}')
	// the two levels above the cover probe their own filters; no covered
	// level's filter is probed (the precise table answers for them)
	assert on.absent_probes <= 2.2, 'C5SF on, an absent name: ${on}'
	assert on.present_probes <= 2.2, 'C5SF on, a held name: ${on}'
	// and an absent name is still ruled out (the table is precise)
	assert on.absent_maybe <= 0.05, 'C5SF on: ${on}'
}
