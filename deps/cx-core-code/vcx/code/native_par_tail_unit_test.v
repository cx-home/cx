module code

// native_par_tail_unit_test.v — https://github.com/cx-home/cx-private/issues/2119
// T1 (row-grain tail): a host-path [par] call's claim (native_par_claim_host)
// hands its items out in chunks that shrink with the items left —
// min(chunk, left / 2W), at least one — so the last W claims are single items
// and the call does not end on one slow core's last full chunk. Read through
// NParClaim.take itself: the claims cover [0, n) in order, none is larger than
// the even chunk, they never grow, and the last W are one item each; the arm
// before (an unguided claim, CX_NATIVE_PAR_TAIL=0) ends on full chunks.

fn npt_sizes(mut c NParClaim) []i64 {
	mut sizes := []i64{}
	mut at := i64(0)
	for {
		lo, hi := c.take()
		if lo >= hi {
			break
		}
		assert lo == at, 'claim at ${lo}, expected ${at}'
		sizes << hi - lo
		at = hi
	}
	assert at == c.n, 'claims covered ${at} of ${c.n}'
	return sizes
}

fn test_the_last_w_host_claims_are_single_items() {
	if !native_par_tail_on {
		return
	}
	for nw in [[i64(2000), 18], [i64(16000), 18], [i64(64), 12],
		[i64(1000), 8]] {
		n, w := nw[0], nw[1]
		mut c := native_par_claim_host(n, w, native_par_host_chunk_div)
		sizes := npt_sizes(mut c)
		chunk := native_par_claim(n, w, native_par_host_chunk_div).chunk
		for k in 0 .. sizes.len {
			assert sizes[k] <= chunk, 'n=${n} w=${w}: claim ${k} took ${sizes[k]} > chunk ${chunk}'
			if k > 0 {
				assert sizes[k] <= sizes[k - 1], 'n=${n} w=${w}: claim ${k} grew ${sizes[k - 1]} -> ${sizes[k]}'
			}
		}
		assert sizes.len >= w, 'n=${n} w=${w}: ${sizes.len} claims'
		for k in sizes.len - int(w) .. sizes.len {
			assert sizes[k] == 1, 'n=${n} w=${w}: claim ${k} of the last ${w} took ${sizes[k]}'
		}
		println('native_par_tail: n=${n} w=${w}: ${sizes.len} claims, first ${sizes[0]}, chunk ${chunk}, last ${w} single')
	}
}

fn test_an_unguided_claim_ends_on_full_chunks() {
	mut c := native_par_claim(2000, 18, native_par_host_chunk_div)
	sizes := npt_sizes(mut c)
	assert sizes[sizes.len - 2] == c.chunk && c.chunk > 1, 'the arm before: ${sizes}'
}
