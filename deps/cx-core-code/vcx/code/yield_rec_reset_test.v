module code

import cx

// yield_rec_reset_test.v — https://github.com/cx-home/cx-core-code/issues/443
// (DESIGN-443 S2). A walk keeps one run record for its items and clears it
// between them field by field (yield_rec_reset). A field added to CRun and left
// out of the reset would hand one item's state to the next, on the rare yield
// that sets it. So: every field of a record is filled with a pattern, the record
// is reset, and each field must read as a fresh record's, but the ones named here
// as the walk's own.

// the fields a reset leaves: the run's identity, its two slot arrays (their nodes
// are checked below), and what holds for every item of a walk. sok is read up to
// nsok only, which the reset clears.
const yrr_kept = ['slots', 'ds', 'hosted', 'kcd', 'eff_ok', 'cd', 'bok', 'dok', 'ndok', 'sok',
	'abuf', 'eok', 'neok', 'yc', 'cok', 'ncok', 'fs', 'fv', 'nf']

fn yrr_bytes(p voidptr, n int) []u8 {
	return unsafe { (&u8(p)).vbytes(n) }.clone()
}

fn test_a_reset_record_reads_as_a_fresh_one() {
	cd := &CompiledDef{
		nslots: 4
	}
	ds := &Scope{}
	mut yc := YieldLoopCache{}
	yc.rec_set(cd, unsafe { C.alloca(yield_rec_bytes(cd)) })
	yield_rec_build(cd, ds, 7, mut yc)
	mut r := unsafe { &CRun(yc.rec) }
	mut fresh := map[string][]u8{}
	$for f in CRun.fields {
		fresh[f.name] = yrr_bytes(voidptr(&r.$(f.name)), int(sizeof(r.$(f.name))))
	}
	$for f in CRun.fields {
		if f.name !in yrr_kept {
			unsafe { vmemset(voidptr(&r.$(f.name)), 0xA5, int(sizeof(r.$(f.name)))) }
		}
	}
	// the item used three argument slots and all its slots; slot 1 is a free name
	// read from the walk's frames
	r.aused = 3
	unsafe {
		vmemset(r.abuf.data, 0xA5, 3 * int(sizeof(cx.Node)))
		vmemset(r.slots.data, 0xA5, 4 * int(sizeof(cx.Node)))
	}
	r.nf = 1
	r.fs[0] = 1
	r.fv[0] = cx.mk_int(42)
	r.yield_rec_reset(7)
	mut n := 0
	$for f in CRun.fields {
		// fmask names the kept free slot; e0 holds padding, read by field below
		if f.name !in yrr_kept && f.name !in ['fmask', 'e0'] {
			got := yrr_bytes(voidptr(&r.$(f.name)), int(sizeof(r.$(f.name))))
			assert got == fresh[f.name] || got.all(it == 0), 'CRun.${f.name} is not cleared between two items of a walk: reset it in yield_rec_reset, or name it here as the walk\'s own'
			n++
		}
	}
	assert n > 40, '${n} fields read'
	assert r.e0.name == '' && r.e0.args.len == 0 && r.e0.args.cap == 0 && r.e0.attr == ''
		&& isnil(r.e0.cl) && r.e0.lab == '' && r.e0.raise == '' && r.e0.rg == 0
	assert yrr_bytes(voidptr(&r.e0.res), int(sizeof(cx.Node))).all(it == 0)
	assert r.fmask == 2
	assert r.slots.len == 4 && r.slots[1].int_value() == 42
	zero := []u8{len: int(sizeof(cx.Node))}
	for i in [0, 2, 3] {
		assert yrr_bytes(voidptr(&r.slots[i]), int(sizeof(cx.Node))) == zero, 'slot ${i}'
	}
	for i in 0 .. r.abuf.len {
		assert yrr_bytes(voidptr(&r.abuf[i]), int(sizeof(cx.Node))) == zero, 'argument slot ${i}'
	}
}
