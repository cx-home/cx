module store

import sync.stdatomic

// cx-platform-store#187: sfilt_bg_wait() is the store's "nothing of the filter
// runs in the background any more" (a clean close waits on it; the open tests
// read the keys an open hashed after it). A doubling / rebuild job
// (SfiltJob) is background work of the filter too: it walks the levels'
// records and counts them in g_sfp_key_scans. While sfilt_bg_wait() did not
// wait for it, a job left running by the adopts before a reopen went on
// counting during the reopen, and store_sfilt_open_2037's
// `scans == 0` read red whenever the box was busy enough for the job to
// outlive the adopts (box-p 12-11, in the test-v pool beside the long runners:
// the reopen itself hashed no key; the job did).

const sbw_levels = 24
const sbw_keys = 10_000

fn sbw_level(seed int) &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	for i in 0 .. sbw_keys {
		k := seed * 1_000_000 + i
		key := 'sha2-256:' + '${u64(k) * 0x9e3779b97f4a7c15:016x}'.repeat(4)
		docs << ColdDoc{
			key:  key
			root: []u8{len: 32, init: u8(k)}
		}
		if i % 3 == 0 {
			als << ColdAlias{
				name:  'a/${k}'
				value: key
			}
		}
	}
	img := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{}, docs.len,
		als.len)
	return cold_refs_mem(img, '.cxpack-refs-${seed:08}') or { panic(err) }
}

fn test_bg_wait_waits_for_a_running_rebuild_job_187() {
	mut levels := []&ColdRefs{}
	mut names := []string{}
	for sd in 0 .. sbw_levels {
		levels << sbw_level(sd)
		names << '.cxpack-refs-${sd:08}'
	}
	mut f := sfilt_new(64)
	sfilt_job_start(mut f, levels, []&LinCold{}, names)
	sfilt_bg_wait()
	// the job walks 24 levels of 13,334 keys (about 320,000): it cannot be
	// done the instant it was started unless the wait waited for it
	assert sfilt_job_done(f.job), 'sfilt_bg_wait() returned with the rebuild job still running'
	// nothing it counts arrives after the wait
	k0 := stdatomic.load_u64(&g_sfp_key_scans)
	sfilt_job_wait(f.job)
	assert stdatomic.load_u64(&g_sfp_key_scans) == k0, 'the job counted keys after sfilt_bg_wait()'
	nf := sfilt_take_job(mut f)
	assert nf != unsafe { nil } && nf.covered.len == sbw_levels
}
