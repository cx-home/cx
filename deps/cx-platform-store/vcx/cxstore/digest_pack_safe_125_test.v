// vtest retry: 0
module cxstore

// digest_pack_safe_125_test.v — https://github.com/cx-home/v/issues/125 P4 (design-v125a,
// JUDGE-125 (9)): 118 + 48 of the row's 931 forced suspends found the fold worker and the
// seal thread inside digest_pack_into (pack_stage_entry -> pack_entry_body_into), a scan and
// copy that never reaches the collector's poll. The packing now runs in a GC-safe region,
// its output's room reserved before it, so the stop leaves the thread running.
//
// A thread packs a 64 KB payload of addresses and hex runs through pack_entry_body_into in a
// loop (one scratch, as a pack write does) while this thread collects 200 times, ~1 ms apart; the forced
// suspends (the collector's count, vgc_stat_mach_suspends) are read with the packer running and,
// first, with no packer. Red on store main (the packer suspended at most collections), green
// at <= 10 % of the collections. The packed bytes are checked against the plain pack.
import sync.stdatomic
import time

fn dps125_suspends() u64 {
	$if vgc ? {
		return vgc_stat_mach_suspends
	}
	return 0
}

fn dps125_payload() []u8 {
	mut b := []u8{cap: 70 * 1024}
	mut i := 0
	for b.len < 64 * 1024 {
		h := '${i:08x}'.repeat(8)
		if i % 2 == 0 {
			b << 'ref sha2-256:${h}\n'.bytes()
		} else {
			b << 'hex ${h} \xfe\n'.bytes()
		}
		i++
	}
	return b
}

struct Dps125 {
mut:
	stop  u64
	packs u64
	bad   u64
}

fn dps125_packer(mut st Dps125, payload []u8, want []u8) {
	mut scratch := []u8{}
	for stdatomic.load_u64(&st.stop) == 0 {
		body, flag := pack_entry_body_into(payload, false, mut scratch)
		if flag != pack_entry_packed || body.len != want.len {
			stdatomic.add_u64(&st.bad, 1)
		}
		stdatomic.add_u64(&st.packs, 1)
	}
	if scratch != want {
		stdatomic.add_u64(&st.bad, 1)
	}
}

fn test_the_packer_is_not_suspended_in_digest_pack_125() {
	$if !vgc ? {
		eprintln('digest-pack-safe 125: not the vgc collector, nothing to read')
		return
	}
	payload := dps125_payload()
	want := digest_pack(payload) or { panic('the payload does not pack') }
	b0 := dps125_suspends()
	for _ in 0 .. 50 {
		gc_collect()
		time.sleep(time.millisecond)
	}
	base := dps125_suspends() - b0
	mut st := &Dps125{}
	t := spawn dps125_packer(mut st, payload, want)
	for stdatomic.load_u64(&st.packs) < 2 {
	}
	s0 := dps125_suspends()
	colls := 200
	for _ in 0 .. colls {
		gc_collect()
		time.sleep(time.millisecond)
	}
	susp := dps125_suspends() - s0
	stdatomic.store_u64(&st.stop, 1)
	t.wait()
	other := f64(base) / 50.0 * f64(colls)
	packer := f64(susp) - other
	eprintln('digest-pack-safe 125: ${st.packs} packs of ${payload.len} B during ${colls} collections: ${susp} forced suspends (no packer: ${base} in 50 -> ${other:.1f}), the packer ${packer:.1f}')
	assert st.bad == 0, '${st.bad} packs differ from digest_pack'
	assert packer <= f64(colls) / 10.0, 'the packer was suspended ${packer:.1f} times in ${colls} collections (bar <= ${colls / 10})'
}
