module store

// cx-private#2037 P7X-FIX2: a level's one-time builds (the doc / alias /
// head memos, the dead-docs / dead-alias filters) go to the first lookup that
// claims them; the others search without them meanwhile. The claim compared
// sync.stdatomic.add_u64's answer — a re-read of the counter after the add —
// with 1, so two lookups claiming together both read 2: neither built it, and
// the counter never comes back to 0, so the level goes without it for good
// (every later lookup of the level repeats the slower search). Here claimers
// start together on fresh counters, round after round: every round has ONE
// first claimer.
import sync.stdatomic

const ccl_claimers = 8
const ccl_rounds = 60000

struct CclRound {
mut:
	claim u64
	go    u64
	first u64
	done  u64
}

fn ccl_claimer(mut r CclRound) {
	for stdatomic.load_u64(&r.go) == 0 {
	}
	if cold_claim_first(&r.claim) {
		stdatomic.add_u64(&r.first, 1)
	}
	stdatomic.add_u64(&r.done, 1)
}

fn test_claimers_that_start_together_have_exactly_one_first_2037() {
	mut none_first := 0
	mut many_first := 0
	for _ in 0 .. ccl_rounds {
		mut r := &CclRound{}
		mut ths := []thread{}
		for _ in 0 .. ccl_claimers {
			ths << spawn ccl_claimer(mut r)
		}
		stdatomic.store_u64(&r.go, 1)
		ths.wait()
		f := stdatomic.load_u64(&r.first)
		if f == 0 {
			none_first++
		} else if f > 1 {
			many_first++
		}
	}
	println('P7X-FIX2 one-time claims: ${ccl_rounds} rounds of ${ccl_claimers} claimers, ${none_first} with no first claimer (the build lost), ${many_first} with more than one')
	assert none_first == 0, '${none_first} of ${ccl_rounds} rounds: no claimer was first — the one-time build is lost for good'
	assert many_first == 0
}
