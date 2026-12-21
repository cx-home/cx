module cxstore

// https://github.com/cx-home/cx-platform-store/issues/197: the staged runs a
// flush leaves staged keep their bodies, never a copy of them. A journal page's
// run record is the store layer's encoder bytes, handed over with no copy
// (run_put); the group-commit leader's settle publishes the deferred runs and
// keeps the page staged after them, and a refused commit's run_drop keeps the
// deferred ones. Before this fix both kept the rest by `.clone()`, which on a
// [][]u8 copies every body: on the journal append row that was the page's whole
// record again (about 200 B a record), each page.
//   (1) run_publish of the first n staged runs keeps the rest's bodies
//       (the same bytes, not a copy) and drops the published ones;
//   (2) run_drop under a deferred append keeps the deferred runs' bodies.

fn rnc_body(tag u8, n int) []u8 {
	mut b := []u8{cap: n}
	for k in 0 .. n {
		b << u8((int(tag) * 31 + k) & 0xff)
	}
	return b
}

fn test_run_publish_keeps_the_staged_bodies_197() {
	b0 := rnc_body(1, 300)
	b1 := rnc_body(2, 500)
	b2 := rnc_body(3, 700)
	mut be := &PackObjectBackend{}
	be.run_pending = [b0, b1, b2]
	be.run_publish(1000, [i64(0)], 1)
	assert be.active_runs.len == 1
	assert be.active_runs[0].off == 1000
	assert be.active_runs[0].len == 300
	assert be.run_pending.len == 2
	assert be.run_pending[0] == b1
	assert be.run_pending[1] == b2
	assert be.run_pending[0].data == b1.data, 'run_publish copied the staged body it kept'
	assert be.run_pending[1].data == b2.data, 'run_publish copied the staged body it kept'
	// all published: none staged
	be.run_publish(2000, [i64(0), i64(400)], 2)
	assert be.run_pending.len == 0
	assert be.active_runs.len == 3
	assert be.active_runs[2].off == 2400
}

fn test_run_drop_keeps_the_deferred_bodies_197() {
	b0 := rnc_body(4, 300)
	b1 := rnc_body(5, 500)
	mut be := &PackObjectBackend{}
	be.run_pending = [b0, b1]
	be.leadio = &LeadIo{
		nruns: 1
	}
	be.run_drop()
	be.leadio = unsafe { nil }
	assert be.run_pending.len == 1
	assert be.run_pending[0] == b0
	assert be.run_pending[0].data == b0.data, 'run_drop copied the deferred body it kept'
}
