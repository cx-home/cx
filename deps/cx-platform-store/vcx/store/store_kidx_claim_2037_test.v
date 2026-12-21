module store

// cx-private#2037 P7X-FIX2: on all5 (the 7X fix + the keyed index)
// store_cold_retire_2037_test hung (box-2 15:14, 10.5 CPU-min; pp2037-p7xd:
// 1 of 3 runs under a 120 s bound): six off-lock readers waited in
// kidx_pre_get for a run-prefix block nobody loaded (slot 0, claim 6, the
// image open) and the adopter waited for them. V's sync.stdatomic.add_u64
// adds and THEN re-reads the counter, so two askers that add before either
// re-reads both read 2 and neither is 'the first': no loader, every asker
// waits. Here askers start together on fresh slots, round after round: every
// round must end with ONE load and every asker holding the block, inside a
// bound (a stalled round is the hang).
import sync.stdatomic
import time

const kcl_askers = 8
const kcl_rounds = 20000
const kcl_block = u64(0x5eed)

struct KclRound {
mut:
	slot  u64
	claim u64
	go    u64
	loads u64
	got   u64
	wrong u64
}

fn kcl_asker(mut r KclRound) {
	for stdatomic.load_u64(&r.go) == 0 {
	}
	mut m := kidx_slot_claim(&r.slot, &r.claim)
	if m == 0 {
		stdatomic.add_u64(&r.loads, 1)
		time.sleep(20 * time.microsecond)
		m = kidx_slot_publish(&r.slot, kcl_block)
	}
	if m != kcl_block {
		stdatomic.add_u64(&r.wrong, 1)
	}
	stdatomic.add_u64(&r.got, 1)
}

fn test_askers_that_start_together_get_one_load_and_never_wait_for_ever_2037() {
	mut stalled := 0
	mut multi := 0
	mut wrong := u64(0)
	mut done := 0
	for _ in 0 .. kcl_rounds {
		mut r := &KclRound{}
		for _ in 0 .. kcl_askers {
			spawn kcl_asker(mut r)
		}
		stdatomic.store_u64(&r.go, 1)
		until := time.now().add(2 * time.second)
		for stdatomic.load_u64(&r.got) < kcl_askers && time.now() < until {
			time.sleep(50 * time.microsecond)
		}
		if stdatomic.load_u64(&r.got) < kcl_askers {
			// the askers left waiting are this round's; a stalled round is the hang
			stalled++
			break
		}
		if stdatomic.load_u64(&r.loads) != 1 {
			multi++
		}
		wrong += stdatomic.load_u64(&r.wrong)
		done++
	}
	println('P7X-FIX2 claim: ${done} rounds of ${kcl_askers} askers, ${stalled} stalled, ${multi} with more than one load, ${wrong} wrong blocks')
	assert stalled == 0, 'a round of ${kcl_askers} askers stalled: nobody loaded the block (round ${done + 1})'
	assert multi == 0, '${multi} rounds loaded the block more than once'
	assert wrong == 0
	assert stdatomic.load_u64(&g_kidx_bound_loads) == 0, 'a waiter passed its bound'
}

// a waiter whose loader never publishes (gone, or a level closed under it)
// leaves at its bound and loads the block itself — no wait without a bound
fn test_a_waiter_whose_loader_never_publishes_leaves_at_its_bound_2037() {
	mut r := &KclRound{}
	assert kidx_slot_claim(&r.slot, &r.claim) == 0 // the loader, which never publishes
	b0 := stdatomic.load_u64(&g_kidx_bound_loads)
	t0 := time.now()
	assert kidx_slot_claim(&r.slot, &r.claim) == 0 // the waiter: past its bound, it loads
	waited := time.since(t0)
	assert waited >= 900 * time.millisecond && waited < 10 * time.second, 'waited ${waited}'
	assert stdatomic.load_u64(&g_kidx_bound_loads) == b0 + 1
	assert kidx_slot_publish(&r.slot, kcl_block) == kcl_block
	assert kidx_slot_publish(&r.slot, kcl_block + 1) == kcl_block // the first publish wins
	assert kidx_slot_claim(&r.slot, &r.claim) == kcl_block
}
