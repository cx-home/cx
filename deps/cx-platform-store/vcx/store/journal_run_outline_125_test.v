module store

// journal_run_outline_125_test.v — https://github.com/cx-home/v/issues/125 V11: the run
// directory's load walks a run record for its outline (jrn_run_outline) where it decoded it.
// The walk answers the decode's fields, and refuses exactly the records the decode refuses:
// on whole records of every form, on every cut of them, and on every byte changed.

fn jro_runs() []JrnRun {
	h := fn (algo string, i int) string {
		n := jrn_run_digest_len(algo)
		return jrn_run_tag(algo, []u8{len: n, init: u8(i * 7 + index)})
	}
	mut out := []JrnRun{}
	for algo in ['sha2-256', 'blake3', 'sha2-384', 'sha2-512'] {
		for form in 0 .. 4 {
			mut fs := []JrnRunFrame{}
			for i in 0 .. 5 {
				erased := form == 3 && i % 2 == 1
				fs << JrnRunFrame{
					actor:     'actor-${i % 3}'
					authority: if i % 2 == 0 { 'g' } else { 'actor-1' }
					ts:        match form {
						0 { '2026-12-15T16:0${i}:00Z' }
						1 { '2026-12-15T16:0${i}:00.12${i}Z' }
						else { 'at ${i}' }
					}
					payload:   if erased { '' } else { '[a ${i}]'.repeat(i * 20) }
					erased:    if erased { h('sha2-256', i + 50) } else { '' }
					hash:      h(algo, i)
				}
			}
			out << JrnRun{
				tenant:    if form == 1 { '' } else { 'acme' }
				stream:    if form == 2 { 'orders' } else { '' }
				algo:      algo
				first_seq: 1 + form * 100
				prev_hash: match form {
					0 { jrn_genesis_prev }
					1 { h(algo, 90) }
					else { 'some other text' }
				}
				frames:    fs
			}
		}
	}
	return out
}

fn jro_same(b []u8, mut h JrnRunHead, what string) bool {
	mut digs := []u8{}
	mut ok := true
	jrn_run_outline(b, mut h, &digs) or { ok = false }
	r := jrn_run_decode(b) or {
		assert !ok, '${what}: the decode refuses (${err.msg()}), the outline does not'
		return false
	}
	assert ok, '${what}: the outline refuses a record the decode reads'
	assert h.tenant == r.tenant && h.stream == r.stream && h.algo == r.algo, what
	assert h.first_seq == r.first_seq && h.count == r.frames.len && h.prev_hash == r.prev_hash, what
	assert h.head_hash(b) == r.head_hash(), what
	assert digs.len == h.count * h.dlen, what
	for i, f in r.frames {
		dg := digs[i * h.dlen..(i + 1) * h.dlen]
		assert jrn_run_tag_is(f.hash, h.algo, dg), '${what}: frame ${i}'
		assert jrun_frame_hash_is(b, r.first_seq + i, f.hash), '${what}: frame ${i} by its place'
		assert !jrn_run_tag_is(f.hash + '0', h.algo, dg)
	}
	return true
}

fn test_outline_is_the_decode() {
	mut h := JrnRunHead{} // one for them all, as the directory's load keeps it
	mut read, mut refused := 0, 0
	for n, r in jro_runs() {
		b := jrn_run_encode(&r) or { panic('run ${n}: ${err.msg()}') }
		assert jro_same(b, mut h, 'run ${n}')
		for cut in 0 .. b.len {
			if jro_same(b[..cut], mut h, 'run ${n} cut at ${cut}') {
				read++
			} else {
				refused++
			}
		}
		mut c := b.clone()
		for i in 0 .. c.len {
			for x in [u8(1), 0x80, 0xff] {
				c[i] = b[i] ^ x
				if jro_same(c, mut h, 'run ${n} byte ${i} ^ ${x}') {
					read++
				} else {
					refused++
				}
			}
			c[i] = b[i]
		}
	}
	println('OUTLINE-125: ${read} changed records read alike, ${refused} refused alike')
	assert read > 100 && refused > 100
}
