module store

import os

// store.md §10.1 Lineage images (cx-platform-store#17): a lineage segment
// written since carries a Bloom filter over its stream keys, so the head
// lookup of a stream the segment never advanced (every new alias's first act)
// costs 7 filter probes per segment instead of a binary search through it.
// A filter never rules out a key its segment holds; an image without one
// opens as before and answers every head by search.

fn lft_heads(from int, n int) map[string]i64 {
	mut hd := map[string]i64{}
	for i in from .. from + n {
		hd[store_feed_stream_key('aliases', 'orders/o-${i}')] = i64(i + 1)
	}
	hd['docs'] = i64(from + n)
	return hd
}

fn lft_acts(from int, n int) []StoreAdvance {
	mut acts := []StoreAdvance{}
	for i in from .. from + n {
		acts << StoreAdvance{
			plane: 'aliases'
			kind:  'advance'
			name:  'orders/o-${i}'
			hash:  'h${i}'
			pos:   1
			ppos:  i64(i + 1)
		}
	}
	return acts
}

fn lft_seg(from int, n int) &LinCold {
	return lin_cold_mem(lin_encode(LinActs{ tail: lft_acts(from, n) }, lft_heads(from, n)), 'lin-${from}') or {
		panic(err)
	}
}

fn test_a_lineage_segment_filter_never_rules_out_a_stream_it_holds() {
	mut c := lft_seg(0, 5000)
	defer {
		c.close()
	}
	// CXLIN005 while CX_2037_KIDX is on (cx-private#2037 P9X)
	assert c.im.text(0, 8) == if kidx_on() { 'CXLIN005' } else { 'CXLIN004' }, 'a seal writes CXLIN004 / CXLIN005'
	assert c.fo > 0 && u64(c.im.u64(c.fo)) >= u64(c.nheads * cold_filter_bits_per_key), 'the image carries its stream-key filter'
	for i in 0 .. 5000 {
		k := store_feed_stream_key('aliases', 'orders/o-${i}')
		assert cold_filter_has(c.im, c.fo, cold_name_hash(k)), k
		assert c.head(k) == i64(i + 1), k
	}
	assert c.head('docs') == 5000
	assert c.act(17).name == 'orders/o-17' && c.act(17).ppos == 18
}

fn test_a_lineage_segment_filter_rules_out_the_streams_it_lacks() {
	mut c := lft_seg(0, 5000)
	defer {
		c.close()
	}
	mut passed := 0
	for i in 100_000 .. 120_000 {
		k := store_feed_stream_key('aliases', 'orders/o-${i}')
		if cold_filter_has(c.im, c.fo, cold_name_hash(k)) {
			passed++
		}
		assert c.head(k) == 0
	}
	assert passed < 400, '${passed} of 20000 absent streams passed the filter'
}

// a sealed lineage past the merge cap reads its segments newest first: every
// stream answers from the newest segment that advanced it, and a stream no
// segment advanced answers 0
fn test_a_stack_of_filtered_segments_answers_every_head_from_its_segment() {
	mut segs := []&LinCold{}
	mut names := []string{}
	mut sums := []string{}
	for s in 0 .. 6 {
		segs << lft_seg(s * 1000, 1000)
		names << 'lin-${s}'
		sums << '${s}'
	}
	mut st := lin_stack_of(segs, names, sums)
	for i in 0 .. 6000 {
		assert st.head(store_feed_stream_key('aliases', 'orders/o-${i}')) == i64(i + 1), 'orders/o-${i}'
	}
	assert st.head(store_feed_stream_key('aliases', 'orders/o-9999')) == 0
	assert st.head('docs') == 6000, 'the newest segment that advanced a stream answers it'
	for mut sg in segs {
		sg.close()
	}
}

// an image written before the filter (CXLIN003: the header's four offsets,
// no fifth) still opens and answers every head by search
fn test_a_lineage_image_without_a_filter_answers_by_search() {
	// a CXLIN004 image to cut down (the keyed form's switch off for it)
	g_kidx_mode = 2
	img := lin_encode(LinActs{ tail: lft_acts(0, 300) }, lft_heads(0, 300))
	kidx_switch_reset()
	mut old := []u8{}
	old << 'CXLIN003'.bytes()
	for _ in 0 .. 4 {
		cold_put_u64(mut old, 0)
	}
	// the v4 body without its filter: the records and indexes move up 8 bytes
	body := int(cold_u64(img, img.len - 16))
	fo := int(cold_u64(img, 40))
	old << img[lin_cold_head4..fo]
	shift := lin_cold_head4 - lin_cold_head
	ai := int(cold_u64(img, 24)) - shift
	hi := int(cold_u64(img, 32)) - shift
	cold_set_u64(mut old, 8, cold_u64(img, 8))
	cold_set_u64(mut old, 16, cold_u64(img, 16))
	cold_set_u64(mut old, 24, i64(ai))
	cold_set_u64(mut old, 32, i64(hi))
	for i in 0 .. int(cold_u64(img, 8)) + int(cold_u64(img, 16)) {
		at := ai + 8 * i
		cold_set_u64(mut old, at, cold_u64(old, at) - i64(shift))
	}
	assert body > fo
	cold_seal_image(mut old)
	path := os.join_path(os.temp_dir(), 'cx_lft_${os.getpid()}.img')
	defer {
		os.rm(path) or {}
	}
	os.write_file_array(path, old) or { panic(err) }
	mut c := lin_cold_open(path, ckpt_sum(old)) or { panic(err) }
	defer {
		c.close()
	}
	assert c.fo == 0
	for i in 0 .. 300 {
		assert c.head(store_feed_stream_key('aliases', 'orders/o-${i}')) == i64(i + 1)
	}
	assert c.head(store_feed_stream_key('aliases', 'orders/o-999')) == 0
	assert c.act(5).name == 'orders/o-5'
}

// store.md §10.1 "The stack filter", Memory (cx-platform-store#26): the
// lineage stack's doubling build, adopted, lets go of the words of the
// filter it replaces, as the refs stack's does — the words are held outside
// the collector's heap and freed only by their holders, so a replaced filter
// that kept its holder held its words for the process's life, one more set
// at every doubling. Red on 26-one before it: the replaced lineage filter
// still held its words after the adopt.
fn test_a_lineage_doubling_build_lets_go_of_the_filter_it_replaces_26() {
	// cx-private#2037 L2 (landing defaults): the Bloom words' doubling build;
	// pinned to CX_2037_SFPREC=0 (on by default since L2: the precise table
	// has no words or capacity to double — store_sfprec_2037_test counts its
	// bytes)
	envp := [os.getenv('CX_2037_SFPREC'), os.getenv('CX_2037_SFSMALL')]
	os.setenv('CX_2037_SFPREC', '0', true)
	os.setenv('CX_2037_SFSMALL', '0', true)
	defer {
		os.setenv('CX_2037_SFPREC', envp[0], true)
		os.setenv('CX_2037_SFSMALL', envp[1], true)
	}
	cap := 1000
	mut segs := []&LinCold{}
	mut names := []string{}
	mut sums := []string{}
	for s in 0 .. 14 {
		segs << lft_seg(s * 1000, 500)
		names << 'lin-${s}'
		sums << '${s}'
	}
	defer {
		for mut sg in segs {
			sg.close()
		}
	}
	mut st1 := lin_stack_of(segs[..4], names[..4], sums[..4])
	st1.sfilt_cover(cap)
	f1 := st1.sfilt
	assert f1 != unsafe { nil } && f1.nb > 0, 'four capped segments get a filter'
	// eight more capped segments pass its capacity: a doubling build starts
	mut st2 := lin_stack_of(segs[..12], names[..12], sums[..12])
	st2.sfilt = st1.sfilt
	st2.sfilt_cover(cap)
	assert voidptr(st2.sfilt) == voidptr(f1)
	assert f1.job != unsafe { nil }, 'past its capacity a background job builds the doubled filter'
	sfilt_job_wait(f1.job)
	// the next adopt takes the finished build and lets go of the old words
	mut st3 := lin_stack_of(segs, names, sums)
	st3.sfilt = st2.sfilt
	st3.sfilt_cover(cap)
	assert voidptr(st3.sfilt) != voidptr(f1), 'the finished build is adopted'
	assert f1.wb == unsafe { nil } && f1.words.len == 0 && f1.nb == 0, 'the replaced filter let go of its words'
	for i in 0 .. 14 {
		k := store_feed_stream_key('aliases', 'orders/o-${i * 1000 + 7}')
		assert st3.head(k) == i64(i * 1000 + 8), k
	}
}
